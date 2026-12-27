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


TEMPLATE = r"(?:[A-Za-z0-9_.-]+/)?[A-Za-z0-9_.-]+"
# Only these exact v1 tags used the older template version in azure.yaml.
LEGACY_V1 = {
    "azd-pim": "8b6d957a51d2f7df64b2d940d89bd2bf24bc049c",
    "azd-device-notifications": "deb7732055f619217f6a953c7d0113621cc4edc1",
}


def template_at(revision, *, optional=False):
    matches = re.findall(rf"^  template: ({TEMPLATE})@([^\s]+)[ \t]*$",
                         git("show", f"{revision}:azure.yaml"), re.M)
    if len(matches) != 1:
        if optional:
            return None
        raise ValueError("Expected one metadata.template in azure.yaml")
    return matches[0]


def verify_previous_template(ref, version, template):
    previous_template, declared_version = template_at(ref)
    if previous_template != template:
        raise ValueError("The previous stable tag must belong to the same template")
    if declared_version == version:
        return
    if (version == "1.0.0" and declared_version == "0.1.0"
            and template in LEGACY_V1
            and git("rev-parse", "--verify", f"{ref}^{{commit}}") == LEGACY_V1[template]):
        return
    raise ValueError("The previous stable tag version must match metadata.template in azure.yaml")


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
    template, declared_version = template_at(revision)
    # Package prerelease tags can qualify a checkout that still declares its
    # stable template version. Published stable notices must match exactly.
    if declared_version != version and not (
            "-" in version and re.fullmatch(CORE_VERSION, declared_version)):
        raise ValueError("The tag version must match metadata.template in azure.yaml")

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
        verify_previous_template(previous_ref, previous[1:], template)
        changed = set(git("diff", "--no-renames", "--name-only", "-z", previous_ref, revision).split("\0"))
        transitions.append({
            "from": previous[1:],
            "breaking": impact == "review" or target[0] != base[0],
            "permissionsChanged": impact in {"permissions", "both"} or "azd-permissions.json" in changed,
            "configurationChanged": impact in {"configuration", "both"} or any(
                path in {"azd-gui.json", "scripts/Configuration.Validation.psm1"}
                or path.startswith(("infra/", "config/")) for path in changed),
            "notes": notes,
        })
    # Earlier versions have no declared direct transition and require manual review.
    return {"schemaVersion": 1, "version": version, "transitions": transitions}


def release_from_tag(tag, revision, verified_tag_object=None):
    if not re.fullmatch(rf"v{CORE_VERSION}", tag):
        return None
    ref = f"refs/tags/{tag}"
    rendered = git("for-each-ref", "--format=%(objectname)%00%(objecttype)%00"
                   "%(*objecttype)%00%(*objectname)%00"
                   "%(trailers:key=Azd-Impact,valueonly)%00%(contents:subject)%0a%0a%(contents:body)", ref)
    fields = rendered.split("\0", 5)
    if len(fields) != 6 or fields[1:3] != ["tag", "commit"]:
        raise ValueError("An annotated release tag targeting a commit is required")
    tag_object, _, _, tag_revision, impact, annotation = fields
    if verified_tag_object is not None and verified_tag_object != tag_object:
        raise ValueError("The annotation must come from the verified tag object")
    if tag_revision != revision:
        raise ValueError("The annotated tag must target the selected revision")
    if not impact.strip():
        return None
    notes = re.sub(r"^Azd-Impact:[^\n]*(?:\n|$)", "", annotation, flags=re.I | re.M).strip()
    notice = release(tag[1:], revision, impact.strip(), notes)
    if git("rev-parse", "--verify", ref) != tag_object:
        raise ValueError("The verified tag object changed while generating the notice")
    return notice


def template_notice(version, revision, impact="review"):
    # A publisher can still build historical releases and prereleases outside
    # the version declared by the installed template.
    if not re.fullmatch(CORE_VERSION, version):
        return None
    if not re.fullmatch(r"[0-9a-f]{40}", revision):
        raise ValueError("Expected the exact checked-out commit")
    declared = template_at(revision, optional=True)
    if not declared or declared[1] != version:
        return None
    return release(
        version, revision, impact,
        "Review the release notes, configuration, and permissions before applying this update.",
    )


if __name__ == "__main__":
    args = sys.argv[1:]
    if len(args) in {3, 4} and args[0] == "--from-tag":
        result = release_from_tag(*args[1:])
    elif len(args) in {3, 4} and args[0] == "--template-notice":
        result = template_notice(*args[1:])
    elif len(args) == 3 and not args[0].startswith("--"):
        result = release(*args, os.environ.get("NOTES", ""))
    else:
        sys.exit("Expected VERSION COMMIT IMPACT, --from-tag TAG COMMIT [TAG_OBJECT], "
                 "or --template-notice VERSION COMMIT [IMPACT]")
    if result is not None:
        print(json.dumps(result))
