# Operations

[Back to the quickstart](../README.md)

## Verify a deployment

Run the standard validation interface before the manual drills below:

```powershell
./scripts/Test-Deployment.ps1
./scripts/Test-Deployment.ps1 -TestDelivery
```

The first command performs read-only checks and bounded negative authentication
probes. The second explicitly authorizes one labeled Sentinel notification test.
Use `-Plan` to write the nine-check plan without authentication, cloud requests,
HTTP probes, or delivery. Reports are schema-validated, redacted, and written to
the ignored `reports/deployment-validation.json` path.

1. Confirm both emergency accounts can sign in with their registered passkeys.
2. Confirm the emergency group is excluded from every applicable Conditional Access policy.
3. Use an approved report-only test policy to prove remediation and idempotency.
4. Confirm Azure Monitor email for both a successful and failed test sign-in when enabled.
5. Confirm the Sentinel incident, Logic App run, Teams message, and optional email when enabled.
6. Perform an approved harmless directory change with a test emergency account and confirm the activity detection.
7. Record the drill results, custodians, recovery devices, and any remediation work.

Repository validation:

```powershell
Invoke-Pester ./tests
az bicep build --file ./infra/main.bicep
git diff --exit-code -- ./infra/main.json
```

## Plan an onboarding and recovery drill

For a tabletop review, run `./scripts/Test-Deployment.ps1 -Plan` and record the
intended tenant, disposable accounts and group, available recovery device and
keys, and the exact recovery action and cleanup boundary. The plan exercises
validation intent only. It cannot establish that a key works or that emergency
administration is usable.

For a separately approved native drill, use the maintained
[onboarding and physical-key checks](identity-and-authentication.md#tap-and-passkeys).
Confirm the exact accounts and group, both independently usable keys per managed
account, and the roles and exclusions needed for the intended recovery. Use the
existing authorized administrator for the drill. Independence means the
emergency account, keys, and recovery device work without relying on the normal
admin account, its current session, or its authentication dependencies. The
same authorized person may onboard and exercise the emergency access path.
Follow the existing secure-storage and authorized-custody procedures for the
keys. [Microsoft Entra emergency access guidance](https://learn.microsoft.com/en-us/entra/identity/role-based-access-control/security-emergency-access)

Record a fresh emergency-account sign-in with the existing approved recovery
setup and an exact administrative read suitable for the recovery scenario. A
read demonstrates access only. If a drill is approved to test restoration of
an owned disposable object, record its baseline, the scoped restoration,
its readback, and cleanup. Stop at the separately approved boundary and leave
standing tenant policies alone. Record opaque target and operation references,
timestamps, and outcomes. Keep credentials and recovery material out of the
receipt.

Track alert delivery separately. The named recipient confirms whether the
fired alert reached the approved route. Record registration, action invocation,
mail receipt, and quarantine as distinct outcomes. The delivery recipient has
no role in the recovery path unless they already hold its authorized access.
A completed synthetic route test can be retained as route evidence without
resending the alert during an offline review.

## Common problems

- **A prerequisite command is missing:** install the tool named by the error and rerun `azd up`; the deployment is idempotent.
- **Microsoft Graph returns HTTP 403:** confirm the tenant, activated Entra role, and delegated Graph consent. Azure Owner and the feature-operation roles do not grant Graph consent. If the failure occurs while assigning a Graph application permission to a managed identity, have a **Global Administrator or Privileged Role Administrator** perform or authorize that assignment, then rerun.
- **The proven Graph context lacks scopes:** rerun interactively so the shared authentication component can request the complete scope set once through the normal broker/browser path.
- **Function deployment fails:** confirm Azure CLI can access the Function App and rerun `azd deploy` or `azd up`. The template builds a ready-to-run ZIP locally and uploads it with Azure CLI.
- **Function returns 401 or 403:** confirm Easy Auth, its application audience, and the allowed playbook principal.
- **Sentinel automation does not run:** confirm `AuditLogs` ingestion, NRT rule health, Automation Contributor on the playbook resource group, and the automation-rule condition.
- **No Teams message arrives:** reauthorize the connection owner, verify team/channel membership, and inspect the failed Logic App action without printing secrets.
- **No sign-in email arrives:** confirm the email action group and that the `SigninLogs` record reached the selected workspace.
- **TAP returns HTTP 403:** grant the required authentication-method consent and rerun `azd up`. The deployment intentionally withholds privileged role assignments until onboarding completes.
- **Security-key verification fails:** register two physical FIDO2 security keys for every managed emergency account. Synced passkeys and typed confirmations do not satisfy the deployment gate.
- **Passkey policy verification fails:** enable the passkey (FIDO2) method, target the emergency group directly or target all users, remove direct or group-based exclusions affecting the accounts, and ensure the applicable profile permits both physical keys.
- **Reusable TAP validation fails:** the template does not override tenant-wide one-time-use or lifetime controls. Have an Authentication Policy Administrator deliberately permit reusable 60-minute TAPs, then rerun.
- **Existing-group adoption stops:** review every listed member. Type `adopt` interactively, or set `AZD_ADOPTED_EMERGENCY_GROUP_ID` to the exact group and copy the emitted fingerprint into `AZD_ADOPTED_EMERGENCY_GROUP_MEMBERSHIP_HASH` for a subsequent noninteractive run. No member is removed automatically.

## Routine maintenance

- Exercise both accounts, both sets of passkeys, and all notification paths on an approved schedule.
- Retest Teams after connection-owner, token, Conditional Access, or channel changes.
- Retest Sentinel after connector, analytics-rule, automation-rule, or Easy Auth changes.
- Review emergency-account sign-in and audit incidents even when a drill was expected.
- Review Azure API versions, Functions runtime support, Graph permissions, and pinned GitHub Actions dependencies during template updates.

## Remove Azure resources

```powershell
azd down --purge --force
```

The predown hook deletes only exact IDs recorded as owned by this environment, including external Sentinel rules and role assignments. If ownership cannot be proven, teardown stops instead of broadening deletion. Existing workspaces and supplied API connections are never deleted.

See the optional [HOL Guard review design](hol-guard-down-review-design.md) for an external, opt-in pre-tool review boundary. It does not replace these teardown checks or authorize deletion.

## Remove tenant identities

Normal Azure cleanup deliberately retains the emergency accounts and group. Only after explicit approval, delete exact-owned tenant objects with:

```powershell
./scripts/Remove-TenantObjects.ps1 -DeleteObjectsCreatedByThisEnvironment
```

The script requires confirmation and deletes only objects whose current IDs match the recorded ownership IDs. Before deleting an owned emergency group, it removes that exact ID from Conditional Access exclusions and inspects the TAP policy even if the current TAP option was later disabled. Supplied or mismatched objects are retained.

## Central monitoring and audit retention

See the bounded [workspace discovery and health design](workspace-discovery-and-health-design.md) for exact workspace identity, read-only refusal rules, compatible health signals, and unresolved permission and ownership gates.

For organization-wide coverage, use Azure Policy to route platform diagnostic settings and Azure Activity Logs into a central Log Analytics or Sentinel workspace. Configure Entra diagnostic settings once per tenant for `SigninLogs` and `AuditLogs`.

The playbook diagnostic settings in this template provide run data but do not create a separate health-alert stack. A central alert can monitor failed or disabled Logic App runs across deployments. Use a polling Function or the Microsoft 365 Management Activity API only when delayed aggregation, export, cross-tenant routing, or a destination outside Azure Monitor/Sentinel requires it.
