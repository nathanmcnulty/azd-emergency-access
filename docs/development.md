# Development and publishing

[Back to the quickstart](../README.md)

## Validate a change

Use PowerShell 7.6 or later and Pester 6.2.0 or later for offline validation.
GitHub Actions pins Pester 6.2.0. To match CI locally, install the test
dependencies and Bicep once, then run the maintained validator:

```powershell
Install-Module Microsoft.Graph.Authentication -RequiredVersion 2.38.0 -Scope CurrentUser -Force
Install-Module Pester -RequiredVersion 6.2.0 -Scope CurrentUser -Force
az bicep install --version v0.42.1
./scripts/Test-Repository.ps1
```

The validator reports the selected PowerShell and Pester versions, runs the
test suite, parses source and metadata, and checks compiled ARM parity.
GitHub validation also checks the generated ARM file byte for byte.

The repository's [`.gitattributes`](../.gitattributes) keeps Bicep and embedded PowerShell inputs on LF endings so Windows and Linux produce the same ARM template hash.

Also parse all PowerShell files and JSON metadata before publishing. The `Validate template` workflow performs these checks on pull requests and `main`.

## Generated ARM template

[`infra/main.bicep`](../infra/main.bicep) is the source of truth and [`infra/main.json`](../infra/main.json) is its checked-in generated form. Always regenerate and review both together after changing Bicep. Do not hand-edit the generated JSON.

## Azure Automation runtime

In Automation scheduled mode the runbook binds to PowerShell 7.6 on .NET 10,
with Az 15.1.0 selected as the default runtime package.
See [Azure Automation runbook support](https://learn.microsoft.com/en-us/azure/automation/automation-runbook-types#powershell-runbooks).

## Catalog metadata

Public catalog metadata is stored in [`.azd/catalog.json`](../.azd/catalog.json). Keep its quickstart synchronized with the root README and test the real public-template initialization path before release.

Changes to catalog inputs on `main` trigger [the publishing workflow](../.github/workflows/publish-azd-catalog.yml). It sends an `azd-catalog-updated` repository dispatch to `nathanmcnulty/azd-website`.

`AZD_CATALOG_TOKEN` should be a fine-grained repository secret able to send repository dispatches to `nathanmcnulty/azd-website` with repository Contents read/write access. When the secret is absent, the workflow reports that publishing was skipped without failing template validation.

## Pull-request expectations

- Keep GitHub Actions pinned by full commit SHA.
- Preserve generated ARM parity.
- Pin PowerShell modules and Bicep versions exactly, and validate dependency updates before merging them.
- Add focused tests for lifecycle, ownership, authentication, and administrator-facing contract changes.
- Never introduce device-code authentication or stored credentials.
- Do not weaken exact-ownership teardown guards to make cleanup more convenient.

Protect `main` with required pull requests and the `validate` status check. Create releases only from a verified, GitHub-signed commit on protected `main`, and enable immutable GitHub releases. Follow the [release attestation procedure](release-attestation.md) to verify the protected annotated tag, then verify the exact release tarball and its attestation before making the release public. Download the public release asset and verify the tarball and its attestation again. Direct production consumers to a protected versioned tag or immutable commit rather than floating `main`.

## Flex Function runtime

The Flex Function worker uses PowerShell 7.6 on .NET 10 LTS. See the
[Functions runtime contract](https://learn.microsoft.com/en-us/azure/azure-functions/functions-reference-powershell#powershell-versions).
