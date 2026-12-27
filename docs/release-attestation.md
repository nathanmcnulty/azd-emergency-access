# Emergency Access release provenance

The historical v1.0.0 release was published on August 22, 2026 with zero
uploaded assets. GitHub reported its annotated tag object
`e414a2ff1bfa59c4c65ab352c22aee596e07c717` as unsigned. It points directly to
`93d49d5ef3cde666ee6f80ef2c7bb608db3b4f93`. Preserve the historical tag
and release as recorded in [issue #36](https://github.com/nathanmcnulty/azd-emergency-access/issues/36).
GitHub's generated source links for that version have no provenance from this
workflow. The template declares `1.1.0` for the next release. Publish it only
after the release freeze is lifted and the owner separately authorizes it.

## Release preflight

- Record the reviewed full commit on the current default branch and confirm it
  contains the reviewed workflow. Select an unused top-level version tag
  starting with `v` and a digit.
- Inspect effective rules for the exact tag before release. Require protection
  against creation by unauthorized actors, updates and deletion, with bypass
  scope reviewed. Confirm that the tag points directly to the reviewed commit.
- The workflow accepts a newly created tag push for a protected ref. It compares
  the API tag ref and verified tag object with the checkout, push commit,
  and default-branch ancestry. GitHub's protected-ref signal does not specify
  which rules apply. The push SHA binds the commit, so the operator's tag-object
  record and immutable tag protection are required to detect replacement of an
  annotation on the same commit.

## Optional solution update notice

For a stable release, make `metadata.template` in the reviewed source match
the version tag. Add migration guidance to the annotated tag message and
include an `Azd-Impact` trailer after a blank line:

```text
Describe the permission or configuration changes operators need to review.

Azd-Impact: both
```

Use `routine`, `configuration`, `permissions`, `both`, or `review`. The
notice covers the immediately previous stable tag. Major version changes and
`review` mark the transition as breaking. The first stable release has no
previous transition.

The tag workflow produces the source bundle through the existing path. With
the trailer, it also generates and attests `azd-solution-update.json` as a
separate Actions artifact named `solution-update-notice`. To preview the
asset locally from a checkout of that exact tagged commit:

```bash
python3 -B scripts/solution_release.py --from-tag "$tag" "$commit"
```

For an already authorized release, attach the verified notice separately from
the existing source archive. Apply the same run, tag, and `verify_source`
checks to the downloaded notice and compare the published bytes.

## Verify and distribute the source archive

Set `tag`, `commit` (full SHA), and `run_id` in Bash using the recorded release
input. Confirm that the exact remote tag and annotation still match
the recorded object and commit. Check the run's workflow, push event, tag,
head SHA and successful conclusion before downloading.

```bash
set -euo pipefail
repo=nathanmcnulty/azd-emergency-access
artifact="azd-emergency-access-$tag"
asset="$artifact.tar.gz"

verify_source() {
  gh attestation verify "$1" --hostname github.com --repo "$repo" \
    --source-ref "refs/tags/$tag" --source-digest "$commit" \
    --signer-workflow "$repo/.github/workflows/release-attestation.yml" \
    --signer-digest "$commit" --predicate-type https://slsa.dev/provenance/v1 \
    --cert-oidc-issuer https://token.actions.githubusercontent.com \
    --deny-self-hosted-runners
}

download_dir="$(mktemp -d)"
gh run download "$run_id" --repo "$repo" --name "$artifact" --dir "$download_dir"
verify_source "$download_dir/$asset"
sha256sum "$download_dir/$asset"
```

The authorized publisher attaches that exact verified tarball as the named
GitHub Release asset. The workflow only produces an Actions artifact and the
associated attestation. For a release staged as a draft, verify the attached
asset before making it public. Download and verify the public asset again
before accepting the release.

```bash
release_dir="$(mktemp -d)"
gh release download "$tag" --repo "$repo" --pattern "$asset" --dir "$release_dir"
cmp "$download_dir/$asset" "$release_dir/$asset"
verify_source "$release_dir/$asset"
sha256sum "$release_dir/$asset"
```

Record the tag, full tag object, commit, successful run URL, asset name and
SHA-256, and both verification results. A missing asset, unavailable
attestation, mismatched identity or bytes, or failed verification blocks
acceptance. The evidence applies to the custom uploaded tarball. The Actions
artifact wrapper and GitHub-generated source archives are distinct files.
Every additional distributed artifact requires its own exact-byte provenance
and verification. Deployment approval is separate.
