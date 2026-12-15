# Emergency Access release provenance

The historical v1.0.0 release was published on August 22, 2026 with zero
uploaded assets. GitHub reported its annotated tag object
`e414a2ff1bfa59c4c65ab352c22aee596e07c717` as unsigned. It points directly to
`93d49d5ef3cde666ee6f80ef2c7bb608db3b4f93`. Preserve the historical tag
and release as recorded in [issue #36](https://github.com/nathanmcnulty/azd-emergency-access/issues/36).
GitHub's generated source links for that version have no provenance from this
workflow. Start with a new version after the release freeze is lifted and the
owner separately authorizes the release.

## Release preflight

- Record the reviewed full commit on the current default branch and confirm it
  contains the reviewed workflow. Select an unused top-level version tag
  starting with `v` and a digit. Confirm the owner-approved signer and publisher.
- Inspect effective rules for the exact tag before release. Require protection
  against creation by unauthorized actors, updates and deletion, with bypass
  scope reviewed. Record the rules, approved signer, and signed annotated tag
  object's full SHA. Verify the tag locally using `git tag -v "$tag"` and
  confirm that its direct target is the reviewed commit.
- The workflow accepts a newly created tag push for a protected ref. It compares
  the API tag ref and verified signed tag object with the checkout, push commit,
  and default-branch ancestry. GitHub's protected-ref signal does not specify
  which rules apply. The push SHA binds the commit, so the operator's tag-object
  record and immutable tag protection are required to detect replacement of an
  annotation on the same commit.

## Verify and distribute the source archive

Set `tag`, `commit` (full SHA), and `run_id` in Bash using the recorded release
input. Confirm that the exact remote tag and signed annotation still match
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
