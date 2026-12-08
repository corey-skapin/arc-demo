# Lean base

The lean base is this repo's smallest estate: the Azure Monitor foundation with no
servers. Use it when you only want the
[Azure SRE Agent demo](https://github.com/corey-skapin/sre-agent-demo) and not the
Arc story. That repo builds on an arc-demo deployment and reads the estate's resource
groups, workspace and action group by name prefix. So you deploy arc-demo with the lean
preset (no VMs) instead of the full estate, under the **default `arc-demo` prefix**, and
attach the SRE demo to it. You do not create a second, differently named estate.

## What it creates

A skin with every workload toggle off (`deployArcOnPrem`, `deployAzureVMs`,
`deployContainerApps` and `deployAks` all `false`, nested SQL off) builds:

- the two resource groups, `rg-arc-demo` and `rg-arc-demo-infra`;
- the Log Analytics workspace, the action group and the missing-heartbeat alert;
- the three data collection rules;
- the six workbooks Deploy publishes;
- a virtual network with its network security group, a NAT gateway and its public IP;
- a Key Vault;
- the two policy assignments and a budget.

No VM, Arc machine, Container App or AKS cluster exists. Deploy enables Defender for
Servers Plan 2 on the subscription as it does for the full estate; that is a subscription
setting and stays after Remove unless you pass `-DisableDefender`. The NAT gateway and its
public IP are the always-on charges of this estate: see [cost.md](cost.md).

## Build it

It takes about 7 minutes, 4 of them the SKU and quota check. Copy
[`config/lean-base.demo-skin.example.json`](../config/lean-base.demo-skin.example.json) to your
[private folder](private-config.md), set `notifications.email` to your real address (Deploy rejects
the shipped `operator@example.com`), and run Deploy directly. The ordered build wrapper adds the
VM, SQL and SRE steps this estate does not have.

```powershell
$target = @{ SubscriptionId = '<SUB>'; TenantId = '<TENANT>'; SkinPath = '<PRIVATE>\lean-skin.json' }
.\scripts\Deploy-ArcDemo.ps1 @target -AdminPasswordPath <PRIVATE>\vm-admin-credential.clixml
.\scripts\Test-ArcDemoReadiness.ps1 @target -DesiredState Active -OutputFormat Json
.\scripts\Test-ArcDemoParity.ps1 @target
```

Keep `azure.namePrefix` at `arc-demo` (or whatever prefix the SRE demo's skin names; the two skins
must match). Readiness and parity know about a lean base: there is no machine to wait for, and
parity leaves out the rows that only a VM creates (shutdown schedules, the onboarding
application and the fleet manifest).

## If the workbooks cannot be published

Workbooks are presentation content, so a lean base does not need them to be usable. Phase 11
gives each workbook write 300 seconds and up to 3 tries, and reads the workbook back before it
replays a write (the PUT goes to a fixed id, so a replay is idempotent). If Azure still times out,
a lean Deploy finishes with exit code 0 and a warning that names the workbooks it did not publish
and prints the command to publish them later: rerun the same Deploy. `Test-ArcDemoReadiness.ps1`
reports the soft row `workbook` as `Workbooks not published` and still exits 0. A full estate
fails instead, because it is presented with its workbooks. See
[the troubleshooting entry](troubleshooting.md#deploy-stops-or-warns-in-phase-11-with-httpclienttimeout-of-60-seconds).

## Remove it

Preview first, show yourself the result, then remove:

```powershell
.\scripts\Remove-ArcDemo.ps1 @target -WhatIf
.\scripts\Remove-ArcDemo.ps1 @target -Confirm:$false
```

Remove deletes both groups, so the NAT gateway, public IP, virtual network, network security
group, Key Vault, workspace, alert and data collection rules go with them, and it deletes the two
policy assignments and the budget. It verifies the groups, policies and budget are gone. With no
Container Apps environment the group delete is much shorter than the 25 to 35 minutes of a full
estate. Two things remain, as the script says ("soft-deleted vaults remain unless separately
removed"):

- **The Key Vault is soft-deleted for 7 days.** A new Deploy picks a new vault name, so it does
  not collide. To free the name now: `az keyvault list-deleted --subscription <SUB> -o table`,
  then `az keyvault purge --subscription <SUB> --name <vault name> --location <region>`.
  Purge is permanent; run it only for the vault you mean.
- **The workspace is soft-deleted for 14 days**, and re-creating `law-arc-demo` recovers its old
  data. Pass `-ForceDeleteWorkspace` (irreversible) to Remove for a clean one.

Defender for Servers, the onboarding application (none exists on a lean base) and anything else
shared or subscription-wide stay, as in [lifecycle.md](lifecycle.md). If you have attached the SRE
demo, remove its resources first, with its own scripts.
