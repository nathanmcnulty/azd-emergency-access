"""Generate the solution GUI release asset for a verified existing tag."""
import json
import os
import re
import subprocess
import sys


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


NUMBER = r"(?:0|[1-9][0-9]*)"
CORE_VERSION = rf"{NUMBER}\.{NUMBER}\.{NUMBER}"
IDENTIFIER = rf"(?:{NUMBER}|[0-9]*[A-Za-z-][0-9A-Za-z-]*)"
VERSION = rf"{CORE_VERSION}(?:-{IDENTIFIER}(?:\.{IDENTIFIER})*)?"


def semver(value):
    if not re.fullmatch(VERSION, value):
        raise ValueError("Expected a semantic version")
    return tuple(map(int, value.split("-", 1)[0].split(".")))


def template_at(revision, version):
    matches = re.findall(r"^  template: ([A-Za-z0-9_-]+)@([^\s]+)[ \t]*$",
                         git("show", f"{revision}:azure.yaml"), re.M)
    if len(matches) != 1 or matches[0][1] != version:
        raise ValueError("The tag version must match metadata.template in azure.yaml")
    return matches[0][0]


def release(version, revision, impact, notes):
    target = semver(version)
    if not notes.strip() or impact not in {"routine", "configuration", "permissions", "both", "review"}:
        raise ValueError("Describe the changes and select their impact")
    target_tag = f"v{version}"
    tag_ref = f"refs/tags/{target_tag}"
    if not re.fullmatch(r"[0-9a-f]{40}", revision) or git("rev-parse", "--verify", "HEAD^{commit}") != revision:
        raise ValueError("Expected the exact checked-out commit")
    if git("rev-parse", "--verify", f"{tag_ref}^{{commit}}") != revision:
        raise ValueError("The release tag must point to the checked-out commit")
    template = template_at(revision, version)

    tags = [tag for tag in git("tag", "--list", "v*").splitlines()
            if tag != target_tag and re.fullmatch(rf"v{CORE_VERSION}", tag)]
    transitions = []
    if tags:
        previous = max(tags, key=lambda tag: semver(tag[1:]))
        base = semver(previous[1:])
        if base >= target:
            raise ValueError("Select a version newer than the previous stable tag")
        previous_ref = f"refs/tags/{previous}"
        git("merge-base", "--is-ancestor", previous_ref, revision)
        if template_at(previous_ref, previous[1:]) != template:
            raise ValueError("The previous stable tag must belong to the same template")
        changed = set(git("diff", "--no-renames", "--name-only", "-z", previous_ref, revision).split("\0"))
        transitions.append({
            "from": previous[1:],
            "breaking": impact == "review" or target[0] != base[0],
            "permissionsChanged": impact in {"permissions", "both"} or "azd-permissions.json" in changed,
            "configurationChanged": impact in {"configuration", "both"} or any(
                path == "azd-gui.json" or path.startswith(("infra/", "config/")) for path in changed),
            "notes": notes,
        })
    # Earlier versions have no declared direct transition and require manual review.
    return {"schemaVersion": 1, "version": version, "transitions": transitions}


def release_from_tag(tag, revision):
    if not re.fullmatch(rf"v{CORE_VERSION}", tag):
        return None
    ref = f"refs/tags/{tag}"
    if git("cat-file", "-t", ref) != "tag":
        raise ValueError("An annotated release tag is required")
    impact = git("for-each-ref", "--format=%(trailers:key=Azd-Impact,valueonly)", ref)
    if not impact:
        return None
    annotation = git("for-each-ref", "--format=%(contents:subject)%0a%0a%(contents:body)", ref)
    notes = re.sub(r"^Azd-Impact:[^\n]*(?:\n|$)", "", annotation, flags=re.I | re.M).strip()
    return release(tag[1:], revision, impact, notes)


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "--from-tag":
        notice = release_from_tag(*sys.argv[2:])
        if notice is not None:
            print(json.dumps(notice))
    else:
        print(json.dumps(release(*sys.argv[1:], os.environ["NOTES"])))
