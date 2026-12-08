<#
.SYNOPSIS
    Deploys the Azure Arc + Azure Monitor demo end-to-end.

.DESCRIPTION
    Runs the following phases. Each phase is idempotent — re-running the script
    after a partial failure picks up where it left off.

      1. Pre-flight checks (PS, az, bicep, CLI extensions, signed-in tenant, RBAC)
      2. Bicep main.bicep deployment (RGs, network, KV, LAW, VMs,
         alerts, Defender, policies, budget)
      2.5 Data Collection Rules after Log Analytics table readiness
      2.6 Azure-native VM DCR associations (only with -DeployAzureVMs)
      3. Verify explicit NAT outbound before guest onboarding
      4. Arc onboarding service principal (a one-day credential, removed afterwards)
      5. Arc onboarding of machines not yet Connected, through VM Run Command
         (Linux also gets the MSFT_ARC_TEST service environment)
      5.5 Update Manager periodic assessment
      6. AMA install + DCR associations for Monitor-supported fleet entries
         only (DCRA against the Arc resource ID — see "Preserve platform
         workarounds" in AGENTS.md)
      7. Dependency Agent for VM Insights-supported Windows entries only
      8. Change Tracking extension for Change Tracking-supported entries only
      9. SQL engine preparation is a separate, optional operation
         (see docs/nested-sql-demo.md and Prepare-NestedSqlParent.ps1)
     11. Workbooks (six published here; the two capacity/optimisation workbooks
         are published by Set-OperationalWorkbook.ps1, steps P6.2/P6.3 of the
         ordered build wrapper, or by hand). Each PUT has a 300 second timeout and
         up to 3 tries, reading the workbook back before any replay. If they still
         fail, a full estate fails the deploy; a lean base (every workload toggle
         off, see docs/lean-base.md) warns, names the unpublished workbooks and
         finishes, and Test-ArcDemoReadiness.ps1 reports them as a soft row.
     12. Post-deploy validation (heartbeat, alert rule, workbook URL)

.PARAMETER SubscriptionId
    The Azure subscription to deploy into.

.PARAMETER TenantId
    The Entra tenant ID.

.PARAMETER DeployerPrincipalId
    Optional Entra object ID for the deploying user/service principal (your own). Use this when
    ARM access works but Graph signed-in-user lookup is blocked by CAE. It replaces only that
    lookup: the same RBAC check still runs against it. The scripts also retry a Graph call that fails
    with the CAE challenge once with AZURE_IDENTITY_DISABLE_CP1=1; see docs/troubleshooting.md.

.PARAMETER AdminEmail
    Email address for budget + alert notifications. Defaults from config\demo-skin.json when omitted.

.PARAMETER SkinPath
    Optional path to a demo skin variables JSON file. Defaults to config\demo-skin.json.

.PARAMETER AdminPassword
    Current VM admin password as a SecureString for existing labs without the
    saved Key Vault secret. Never pass a new password for routine reconciliation.

.PARAMETER AdminPasswordPath
    Optional file (outside the git worktree, in an existing folder) that keeps the VM admin password for
    reruns. A fresh build saves the generated password there, protected for the current Windows user and PC,
    before any Azure write, so a Deploy that fails part way can be rerun with the password its VMs were created
    with. A later run falls back to it when the Key Vault cannot be read from this workstation (a tenant policy
    can make new vaults private-only) or never received the secret. -AdminPassword and a readable vault win over
    it. The build wrapper passes vm-admin-credential.clixml from its private folder.

.PARAMETER OsDiskStorageAccountType
    StandardSSD_LRS for new OS disks; Standard_LRS is an explicit retained-lab
    choice. Existing disk tiers must already match; deployment never performs
    an incidental conversion. HDD OS disks retire on 8 September 2028.
    A tenant governance automation can convert a parked estate's disks to
    Standard HDD on its own; the next Deploy then refuses until the private skin
    declares what exists: compute.osDiskStorageAccountType (or this switch) and,
    for a nested SQL parent, nestedSqlGuest.parentDataDiskStorageAccountType.

.PARAMETER OnboardingSecret
    Optional existing onboarding SP secret as a SecureString. Normally omit it:
    when machines need onboarding, Deploy ensures the SP's Arc resource group role,
    mints a one-day credential on the existing SP through Graph and removes it
    afterwards (a first creation of the SP removes the one-year credential that
    creation adds, after it has been used). Existing credentials are never read,
    reset or changed. Supply it
    only if you cannot manage the application's credentials.

.PARAMETER Location
    Azure region. Default: australiaeast.

.PARAMETER NamePrefix
    Used to derive resource group and resource names. Default: arc-demo.
    Two RGs will be created: rg-<prefix> and rg-<prefix>-infra.

.PARAMETER DeployArcOnPrem
    Deploy the on-premises-simulated Azure VMs and Arc-enable them. Default true.

.PARAMETER DeployAzureVMs
    Deploy a monitored Azure-native VM workload (not Arc-enabled). Default false.

.PARAMETER DeployContainerApps
    Deploy the optional Container App workload with a SIMULATE_CRASH fault
    switch and RestartCount alert. Default false.

.PARAMETER DeployAks
    Deploy the optional AKS workload. Default false. Routine redeploys of
    existing clusters preserve the sample workload/fault state.

.PARAMETER OnPremFleetPath
    Optional path to a JSON file containing the on-prem simulated fleet array.
    See docs/legacy-os-fleet.md for the schema. If omitted, main.bicep uses
    its default mixed WS2016/2019/2022 + Ubuntu fleet.

.PARAMETER WindowsVmCount
    Deprecated compatibility input. If supplied without OnPremFleetPath, the
    script generates a count-based WS2022 fleet. Prefer OnPremFleetPath.

.PARAMETER LinuxVmCount
    Deprecated compatibility input. If supplied without OnPremFleetPath, the
    script generates a count-based Ubuntu 22.04 fleet. Prefer OnPremFleetPath.

.PARAMETER VmSize
    VM SKU. Default Standard_B2as_v2 (2 vCPU / 8 GiB AMD burstable). Check
    regional restrictions/quota; listings and ARM validation do not guarantee
    physical capacity. Do not create probe resources to test capacity.

.PARAMETER AutoShutdownTime
    HHmm in AutoShutdownTimezone. Default 1900.

.PARAMETER AutoShutdownTimezone
    .NET timezone ID. Default 'Cen. Australia Standard Time'.

.PARAMETER BudgetAmount
    Monthly budget threshold in subscription currency. Default 200.

.PARAMETER WhatIf
    Show the Bicep what-if output and stop.

.EXAMPLE
    .\Deploy-ArcDemo.ps1 -SubscriptionId <SUB> -TenantId <TENANT> `
        -AdminEmail demo@contoso.com
#>
#Requires -Version 7.4
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'AdminPasswordPath', Justification = 'It is a file path, not a password: the file holds a protected SecureString export.')]
[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$TenantId,
    [string]$DeployerPrincipalId = '',
    [string]$AdminEmail = '',
    [string]$Location = 'australiaeast',
    [string]$NamePrefix = 'arc-demo',
    [bool]$DeployArcOnPrem = $true,
    [bool]$DeployAzureVMs = $false,
    [bool]$DeployContainerApps = $false,
    [bool]$DeployAks = $false,
    [string]$OnPremFleetPath = '',
    [ValidateRange(1, 20)][int]$WindowsVmCount = 5,
    [ValidateRange(0, 20)][int]$LinuxVmCount = 3,
    [string]$VmSize = 'Standard_B2as_v2',
    [ValidateSet('Standard_LRS', 'StandardSSD_LRS')][string]$OsDiskStorageAccountType = 'StandardSSD_LRS',
    [string]$AutoShutdownTime = '1900',
    [string]$AutoShutdownTimezone = 'Cen. Australia Standard Time',
    [int]$BudgetAmount = 200,
    [string]$SkinPath = '',
    [securestring]$AdminPassword,
    [string]$AdminPasswordPath = '',
    [securestring]$OnboardingSecret
)

$ErrorActionPreference = 'Stop'
$repoRoot = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $PSScriptRoot 'lib/Common.psm1') -Force
# Preserve existing CLI call syntax while enforcing one checked, explicit target.
function Invoke-DeploymentAz { Invoke-DemoAz -Arguments $args }
Set-Alias -Name az -Value Invoke-DeploymentAz -Scope Script -WhatIf:$false

$skin = Get-DemoSkin -Path $SkinPath -RepoRoot $repoRoot
if (-not $PSBoundParameters.ContainsKey('Location')) { $Location = Get-DemoSkinValue -Skin $skin -Path 'azure.location' -Default $Location }
if (-not $PSBoundParameters.ContainsKey('NamePrefix')) { $NamePrefix = Get-DemoSkinValue -Skin $skin -Path 'azure.namePrefix' -Default $NamePrefix }
if (-not $PSBoundParameters.ContainsKey('AdminEmail')) { $AdminEmail = Get-DemoSkinValue -Skin $skin -Path 'notifications.email' -Default $AdminEmail }
if (-not $PSBoundParameters.ContainsKey('DeployArcOnPrem')) { $DeployArcOnPrem = [bool](Get-DemoSkinValue -Skin $skin -Path 'workloads.deployArcOnPrem' -Default $DeployArcOnPrem) }
if (-not $PSBoundParameters.ContainsKey('DeployAzureVMs')) { $DeployAzureVMs = [bool](Get-DemoSkinValue -Skin $skin -Path 'workloads.deployAzureVMs' -Default $DeployAzureVMs) }
if (-not $PSBoundParameters.ContainsKey('DeployContainerApps')) { $DeployContainerApps = [bool](Get-DemoSkinValue -Skin $skin -Path 'workloads.deployContainerApps' -Default $DeployContainerApps) }
if (-not $PSBoundParameters.ContainsKey('DeployAks')) { $DeployAks = [bool](Get-DemoSkinValue -Skin $skin -Path 'workloads.deployAks' -Default $DeployAks) }
if (-not $PSBoundParameters.ContainsKey('OnPremFleetPath')) { $OnPremFleetPath = Get-DemoSkinValue -Skin $skin -Path 'workloads.onPremFleetPath' -Default $OnPremFleetPath }
if (-not $PSBoundParameters.ContainsKey('VmSize')) { $VmSize = Get-DemoSkinValue -Skin $skin -Path 'compute.vmSize' -Default $VmSize }
if (-not $PSBoundParameters.ContainsKey('OsDiskStorageAccountType')) { $OsDiskStorageAccountType = Get-DemoSkinValue -Skin $skin -Path 'compute.osDiskStorageAccountType' -Default $OsDiskStorageAccountType }
if (-not $PSBoundParameters.ContainsKey('AutoShutdownTime')) { $AutoShutdownTime = Get-DemoSkinValue -Skin $skin -Path 'operations.autoShutdownTime' -Default $AutoShutdownTime }
if (-not $PSBoundParameters.ContainsKey('AutoShutdownTimezone')) { $AutoShutdownTimezone = Get-DemoSkinValue -Skin $skin -Path 'operations.autoShutdownTimezone' -Default $AutoShutdownTimezone }
if (-not $PSBoundParameters.ContainsKey('BudgetAmount')) { $BudgetAmount = [int](Get-DemoSkinValue -Skin $skin -Path 'cost.monthlyBudgetAmount' -Default $BudgetAmount) }
Assert-DemoName $NamePrefix
if ($Location -notmatch '^[a-z0-9]+$') { throw 'Location must be an Azure region name.' }
if ($AutoShutdownTime -notmatch '^([01][0-9]|2[0-3])[0-5][0-9]$') { throw 'AutoShutdownTime must be HHmm.' }
if ($BudgetAmount -lt 1) { throw 'BudgetAmount must be positive.' }
if ($AdminPasswordPath) {
    $AdminPasswordPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($AdminPasswordPath)
    if ($AdminPasswordPath.StartsWith($repoRoot.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw 'AdminPasswordPath must be outside the git worktree: keep it in the private build folder.'
    }
}
if ([string]::IsNullOrWhiteSpace($AdminEmail)) {
    throw 'AdminEmail is required. Pass -AdminEmail or set notifications.email in config\demo-skin.json.'
}
if ($AdminEmail -in @('you@contoso.com', 'operator@example.com')) {
    throw "AdminEmail is still the placeholder '$AdminEmail'. Pass -AdminEmail with your real email address or update notifications.email in the skin file before deploying."
}

$demoTags = Get-DemoResourceTags -Skin $skin
$arcOnboardingTags = ConvertTo-DemoTagString -Tags $demoTags
$demoTitle = Get-DemoSkinValue -Skin $skin -Path 'labels.demoTitle' -Default 'Arc Demo'
$workbookTitle = Get-DemoSkinValue -Skin $skin -Path 'labels.workbookTitle' -Default "$demoTitle — Estate Overview"

function New-CountBasedOnPremFleet {
    param(
        [int]$WindowsVmCount,
        [int]$LinuxVmCount
    )

    $fleet = @()
    for ($i = 0; $i -lt $WindowsVmCount; $i++) {
        $isSql = $i -lt 2
        $fleet += @{
            name                   = if ($isSql) { 'win-sql-0{0}' -f ($i + 1) } else { 'win-app-0{0}' -f ($i - 1) }
            role                   = if ($isSql) { 'sql' } else { 'app' }
            osType                 = 'Windows'
            osTier                 = 'WS2022'
            imagePublisher         = 'MicrosoftWindowsServer'
            imageOffer             = 'WindowsServer'
            imageSku               = '2022-datacenter-azure-edition'
            imageVersion           = 'latest'
            deploymentMode         = 'azure-vm'
            monitorTier            = 'full-monitor'
            supportsAzureMonitor   = $true
            supportsVmInsights     = $true
            supportsChangeTracking = $true
            supportsSql            = $isSql
            esuEligible            = $false
        }
    }

    for ($i = 0; $i -lt $LinuxVmCount; $i++) {
        $fleet += @{
            name                   = 'lnx-app-0{0}' -f ($i + 1)
            role                   = 'app'
            osType                 = 'Linux'
            osTier                 = 'Ubuntu22.04'
            imagePublisher         = 'Canonical'
            imageOffer             = '0001-com-ubuntu-server-jammy'
            imageSku               = '22_04-lts-gen2'
            imageVersion           = 'latest'
            deploymentMode         = 'azure-vm'
            monitorTier            = 'full-monitor-no-vmi-map'
            supportsAzureMonitor   = $true
            supportsVmInsights     = $false
            supportsChangeTracking = $true
            supportsSql            = $false
            esuEligible            = $false
        }
    }

    return $fleet
}

function Get-ArcMachineTags {
    param(
        [Parameter(Mandatory)]$Machine,
        [System.Collections.IDictionary]$BaseTags = @{}
    )

    $tags = [ordered]@{}
    foreach ($key in $BaseTags.Keys) {
        $tags[$key] = $BaseTags[$key]
    }
    $tags['role'] = $Machine.role
    $tags['osType'] = $Machine.osType
    $tags['osTier'] = $Machine.osTier
    $tags['monitorTier'] = $Machine.monitorTier
    $tags['esuEligible'] = ([string]$Machine.esuEligible).ToLowerInvariant()
    $tags['updateManager'] = 'assessment'
    $tags['defender'] = 'plan2'
    $tags['machineConfig'] = 'enabled'
    $tags['inventory'] = 'arc'

    return $tags
}

function Get-LogAnalyticsTableNames {
    [CmdletBinding()]
    param([Parameter(Mandatory)][string]$WorkspaceId)

    $names = @()
    $url = "https://management.azure.com${WorkspaceId}/tables?api-version=2022-10-01"
    do {
        $response = Invoke-AzRest -Method Get -Url $url
        $names += @($response.value | ForEach-Object { $_.name } | Where-Object { $_ })
        $url = $response.nextLink
    } while ($url)

    return @($names | Sort-Object -Unique)
}

function Wait-LogAnalyticsTables {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string[]]$TableNames,
        [Parameter(Mandatory)][string]$Label,
        [int]$TimeoutSeconds = 300
    )

    $script:MissingLawTables = @($TableNames)
    $workspaceResource = $WorkspaceId
    $ready = Wait-Until -TimeoutSeconds $TimeoutSeconds -IntervalSeconds 30 -Message "$Label tables" -Condition {
        $tables = @(Get-LogAnalyticsTableNames -WorkspaceId $workspaceResource)
        $script:MissingLawTables = @($TableNames | Where-Object { $_ -notin $tables })
        return $script:MissingLawTables.Count -eq 0
    }

    if ($ready) {
        Write-Ok "$Label tables ready: $($TableNames -join ', ')"
    } else {
        Write-Warn "$Label tables not all visible yet after $TimeoutSeconds seconds: $($script:MissingLawTables -join ', ')"
    }

    return $ready
}

function Invoke-DcrPutWithRetry {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$DisplayName,
        [Parameter(Mandatory)][string]$DcrId,
        [Parameter(Mandatory)][hashtable]$Body,
        [Parameter(Mandatory)][string]$WorkspaceId,
        [string[]]$RequiredTables = @(),
        [int]$TableTimeoutSeconds = 300,
        [int]$PutTimeoutSeconds = 1200
    )

    if ($RequiredTables.Count -gt 0) {
        Wait-LogAnalyticsTables -WorkspaceId $WorkspaceId -TableNames $RequiredTables -Label $DisplayName -TimeoutSeconds $TableTimeoutSeconds | Out-Null
    }

    $deadline = (Get-Date).AddSeconds($PutTimeoutSeconds)
    $attempt = 0
    do {
        $attempt++
        try {
            $null = Invoke-AzRest -Method Put `
                -Url "https://management.azure.com${DcrId}?api-version=2023-03-11" `
                -Body $Body
            Write-Ok "$DisplayName DCR upserted"
            return
        } catch {
            $detail = @($_.ErrorDetails.Message, $_.Exception.Message) |
                Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
                Select-Object -First 1
            if ((Get-Date) -ge $deadline) {
                throw "Timed out creating $DisplayName DCR after $attempt attempts. Last error: $detail"
            }
            $sleepSeconds = [Math]::Min(60, 10 * $attempt)
            Write-Warn "$DisplayName DCR PUT attempt $attempt failed; retrying in $sleepSeconds seconds. Last error: $detail"
            Start-Sleep -Seconds $sleepSeconds
        }
    } while ((Get-Date) -lt $deadline)
}

function Set-DataCollectionRuleAssociation {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$ScopeResourceId,
        [Parameter(Mandatory)][string]$AssociationName,
        [Parameter(Mandatory)][string]$DcrId,
        [string]$Description = ''
    )

    $properties = @{ dataCollectionRuleId = $DcrId }
    if ($Description) {
        $properties.description = $Description
    }
    $body = @{ properties = $properties }
    Invoke-AzRest -Method Put `
        -Url "https://management.azure.com$ScopeResourceId/providers/Microsoft.Insights/dataCollectionRuleAssociations/${AssociationName}?api-version=2022-06-01" `
        -Body $body | Out-Null
}

function New-CoreDcrBody {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Location,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tags,
        [Parameter(Mandatory)][string]$WorkspaceId,
        [Parameter(Mandatory)][string]$WorkspaceName
    )

    return @{
        location = $Location
        tags = $Tags
        properties = @{
            description = 'Core perf + events + syslog for the Arc demo fleet'
            dataSources = @{
                performanceCounters = @(
                    @{
                        name = 'perfCounters'
                        streams = @('Microsoft-Perf')
                        samplingFrequencyInSeconds = 60
                        counterSpecifiers = @(
                            '\Processor Information(_Total)\% Processor Time'
                            '\Memory\% Committed Bytes In Use'
                            '\Memory\Available MBytes'
                            '\LogicalDisk(_Total)\% Free Space'
                            '\Network Interface(*)\Bytes Total/sec'
                            '\Processor(*)\% Processor Time'
                            # Linux AMA names (Learn: metrics-guest-reference); Windows ignores them. Land in Perf.
                            'Memory(*)\Available MBytes Memory'
                            'Memory(*)\% Used Memory'
                            'Logical Disk(*)\% Free Space'
                            'Logical Disk(*)\Free Megabytes'
                            '\Network(*)\TotalBytesTransmitted'
                            '\Network(*)\TotalBytesReceived'
                        )
                    }
                )
                windowsEventLogs = @(
                    @{
                        name = 'winEvents'
                        streams = @('Microsoft-Event')
                        xPathQueries = @(
                            'Application!*[System[(Level=1 or Level=2 or Level=3)]]'
                            'System!*[System[(Level=1 or Level=2 or Level=3)]]'
                            'Security!*[System[(band(Keywords,4503599627370496))]]'
                            "Application!*[System[Provider[@Name='ArcLobBridgeApp'] and (EventID=4000) and (Level=4)]]"
                            "Application!*[System[Provider[@Name='ArcSqlEngineDemo'] and (EventID=6000) and (Level=4)]]"
                            "Application!*[System[Provider[@Name='ArcSqlEngineDemo'] and (EventID=6001) and (Level=4)]]"
                        )
                    }
                )
                syslog = @(
                    @{
                        name = 'linuxSyslog'
                        streams = @('Microsoft-Syslog')
                        facilityNames = @('auth', 'authpriv', 'cron', 'daemon', 'kern', 'syslog', 'user')
                        logLevels = @('Info', 'Notice', 'Warning', 'Error', 'Critical', 'Alert', 'Emergency')
                    }
                )
            }
            destinations = @{
                logAnalytics = @(
                    @{
                        name = $WorkspaceName
                        workspaceResourceId = $WorkspaceId
                    }
                )
            }
            dataFlows = @(
                @{ streams = @('Microsoft-Perf'); destinations = @($WorkspaceName) }
                @{ streams = @('Microsoft-Event'); destinations = @($WorkspaceName) }
                @{ streams = @('Microsoft-Syslog'); destinations = @($WorkspaceName) }
            )
        }
    }
}

function New-VmInsightsDcrBody {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Location,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tags,
        [Parameter(Mandatory)][string]$WorkspaceId
    )

    return @{
        location = $Location
        tags = $Tags
        properties = @{
            description = 'VM Insights DCR (perf + map)'
            dataSources = @{
                performanceCounters = @(
                    @{
                        name = 'VMInsightsPerfCounters'
                        streams = @('Microsoft-InsightsMetrics')
                        samplingFrequencyInSeconds = 60
                        counterSpecifiers = @('\VmInsights\DetailedMetrics')
                    }
                )
                extensions = @(
                    @{
                        name = 'DependencyAgentDataSource'
                        streams = @('Microsoft-ServiceMap')
                        extensionName = 'DependencyAgent'
                    }
                )
            }
            destinations = @{
                logAnalytics = @(
                    @{
                        name = 'VMInsightsPerf-Logs-Dest'
                        workspaceResourceId = $WorkspaceId
                    }
                )
            }
            dataFlows = @(
                @{ streams = @('Microsoft-InsightsMetrics'); destinations = @('VMInsightsPerf-Logs-Dest') }
                @{ streams = @('Microsoft-ServiceMap'); destinations = @('VMInsightsPerf-Logs-Dest') }
            )
        }
    }
}

function New-ChangeTrackingDcrBody {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Location,
        [Parameter(Mandatory)][System.Collections.IDictionary]$Tags,
        [Parameter(Mandatory)][string]$WorkspaceId
    )

    return @{
        location = $Location
        tags = $Tags
        properties = @{
            description = 'Change Tracking & Inventory DCR'
            dataSources = @{
                extensions = @(
                    @{
                        name = 'CTDataSource-Windows'
                        streams = @('Microsoft-ConfigurationChange', 'Microsoft-ConfigurationChangeV2', 'Microsoft-ConfigurationData')
                        extensionName = 'ChangeTracking-Windows'
                        extensionSettings = @{
                            enableFiles = $true; enableSoftware = $true; enableRegistry = $true
                            enableServices = $true; enableInventory = $true
                            registrySettings = @{ registryCollectionFrequency = 3000; registryInfo = @() }
                            fileSettings = @{ fileCollectionFrequency = 2700 }
                            softwareSettings = @{ softwareCollectionFrequency = 1800 }
                            inventorySettings = @{ inventoryCollectionFrequency = 36000 }
                            servicesSettings = @{ serviceCollectionFrequency = 1800 }
                        }
                    }
                    @{
                        name = 'CTDataSource-Linux'
                        streams = @('Microsoft-ConfigurationChange', 'Microsoft-ConfigurationChangeV2', 'Microsoft-ConfigurationData')
                        extensionName = 'ChangeTracking-Linux'
                        extensionSettings = @{
                            enableFiles = $true; enableSoftware = $true; enableRegistry = $false
                            enableServices = $true; enableInventory = $true
                            fileSettings = @{ fileCollectionFrequency = 900; fileInfo = @() }
                            softwareSettings = @{ softwareCollectionFrequency = 300 }
                            inventorySettings = @{ inventoryCollectionFrequency = 36000 }
                            servicesSettings = @{ serviceCollectionFrequency = 300 }
                        }
                    }
                )
            }
            destinations = @{
                logAnalytics = @(@{ name = 'Microsoft-CT-Dest'; workspaceResourceId = $WorkspaceId })
            }
            dataFlows = @(@{
                streams = @('Microsoft-ConfigurationChange', 'Microsoft-ConfigurationChangeV2', 'Microsoft-ConfigurationData')
                destinations = @('Microsoft-CT-Dest')
            })
        }
    }
}

# Phase 1: pre-flight
$prerequisites = Get-DemoPrerequisiteSet -ContainerApps:$DeployContainerApps -Aks:$DeployAks `
    -StandardSecurityType:($DeployArcOnPrem -and (Test-DemoStandardSecurityTypeRequired -Skin $skin -FleetPath $OnPremFleetPath -RepoRoot $repoRoot))
$principalId = Test-Prerequisites -SubscriptionId $SubscriptionId -TenantId $TenantId -DeployerPrincipalId $DeployerPrincipalId -Providers $prerequisites.Providers -RequiredExtensions $prerequisites.Extensions -Features $prerequisites.Features

$arcRg   = "rg-$NamePrefix"
$infraRg = "rg-$NamePrefix-infra"
$kvPrefix = "kv-$($NamePrefix -replace '-','')"
$vaultOutput = Invoke-DemoAz -Arguments @('keyvault', 'list', '-g', $infraRg, '-o', 'json') -AllowNotFound
$vaultRecords = @(if ($null -ne $vaultOutput) { $vaultOutput | ConvertFrom-Json })
$subscriptionDeployments = @(Invoke-DemoAz -Arguments @('deployment', 'sub', 'list', '-o', 'json') | ConvertFrom-Json)
$vaultManifests = @($subscriptionDeployments |
    Where-Object { $_.properties.provisioningState -eq 'Succeeded' -and $_.properties.outputs.arcResourceGroup.value -eq $arcRg -and $_.properties.outputs.keyVaultName.value } |
    Sort-Object { $_.properties.timestamp } -Descending)
if ($vaultManifests.Count -and -not (Invoke-DemoAz -Arguments @('group', 'exists', '-n', $infraRg, '-o', 'json') | ConvertFrom-Json)) {
    Write-Step "Ignoring $($vaultManifests.Count) retained deployment manifest(s) for ${arcRg}: $infraRg no longer exists, so this is a fresh build with a new Key Vault. Remove-ArcDemo -PruneDeploymentHistory deletes such stale records."
    $vaultManifests = @()
}
$runningDeployments = @($subscriptionDeployments | Where-Object {
    $_.name -cmatch '^arc-demo-\d{8}-\d{6}$' -and $_.properties.provisioningState -in @('Accepted', 'Running') -and $_.properties.parameters.arcResourceGroup.value -eq $arcRg })
if ($runningDeployments.Count -and -not $WhatIfPreference) {
    throw "Deployment $($runningDeployments[0].name) for $arcRg is still $($runningDeployments[0].properties.provisioningState). A second deployment over it would race its VM and vault creation: wait until 'az deployment sub show --name $($runningDeployments[0].name) --query properties.provisioningState -o tsv' is Succeeded or Failed, then rerun this command."
}
$kvName = if ($vaultManifests.Count) { $vaultManifests[0].properties.outputs.keyVaultName.value } else { '' }
$resumedBuild = $null
if (-not $kvName -and $vaultRecords.Count) {
    # A fresh build that stopped part way leaves its vault behind and has no Succeeded manifest. The vault named by this
    # demo's own Failed/Canceled deployment record is that build's own: an exact match, never a prefix guess.
    foreach ($record in @(Get-DemoStaleManifestDeployments -Deployments $subscriptionDeployments -ArcResourceGroup $arcRg |
            Where-Object { $_.properties.provisioningState -in @('Failed', 'Canceled') -and $_.properties.parameters.keyVaultName.value } |
            Sort-Object { $_.properties.timestamp } -Descending)) {
        $candidate = [string]$record.properties.parameters.keyVaultName.value
        if (@($vaultRecords | Where-Object name -eq $candidate).Count -eq 1) { $resumedBuild = $record; $kvName = $candidate; break }
    }
}
$freshVault = -not $kvName -and -not $vaultRecords.Count
$vaultPublicAccess = 'Enabled'
if ($kvName) {
    $selectedVaults = @($vaultRecords | Where-Object name -eq $kvName)
    if ($selectedVaults.Count -ne 1) { throw 'Canonical deployment-output vault is absent/ambiguous; never substitute a prefix match.' }
    $selectedVault = Invoke-DemoAz -Arguments @('keyvault', 'show', '-g', $infraRg, '-n', $kvName, '-o', 'json') | ConvertFrom-Json
    if ($selectedVault.id -ne "/subscriptions/$SubscriptionId/resourceGroups/$infraRg/providers/Microsoft.KeyVault/vaults/$kvName" -or
        $selectedVault.properties.publicNetworkAccess -notin @('Enabled', 'Disabled')) { throw 'Retained vault identity/network mode is unknown.' }
    $vaultPublicAccess = $selectedVault.properties.publicNetworkAccess
    if ($resumedBuild) { Write-Step "Resuming the unfinished build $($resumedBuild.name): preserving its Key Vault $kvName" }
    else { Write-Step "Found existing Key Vault $kvName — preserving for idempotent redeploy" }
} else {
    if ($vaultRecords.Count) { throw 'Existing vaults have no canonical retained deployment output; explicit ownership review is required, not first-prefix selection.' }
    $kvName  = New-KeyVaultName -Prefix $kvPrefix
    $kvName  = $kvName.Substring(0, [Math]::Min(24, $kvName.Length))
}

# Phase 2: resolve the admin password, deploy Bicep
Write-Header 'Deploying main.bicep'
$vmOutput = Invoke-DemoAz -Arguments @('vm', 'list', '-g', $infraRg, '-o', 'json') -AllowNotFound
$existingVms = @(if ($null -ne $vmOutput) { $vmOutput | ConvertFrom-Json })
# Deploy owns the VM auto-shutdown schedule: every run sets it to the requested time, per VM as each VM module finishes,
# so a time changed by hand does not survive a rerun. Say what is about to change instead of reverting it silently.
if ($existingVms.Count) {
    try {
        $liveSchedules = @((Invoke-AzRest -Method Get -Url "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$infraRg/providers/Microsoft.DevTestLab/schedules?api-version=2018-09-15").value)
        $changing = @($liveSchedules | Where-Object { $_.properties.dailyRecurrence.time -and ($_.properties.dailyRecurrence.time -ne $AutoShutdownTime -or $_.properties.timeZoneId -ne $AutoShutdownTimezone) })
        if ($changing.Count) {
            Write-Warn "$($changing.Count) VM auto-shutdown schedule(s) differ from the requested $AutoShutdownTime ($AutoShutdownTimezone) and this Deploy sets them to it: $((($changing | ForEach-Object { "$($_.name) $($_.properties.dailyRecurrence.time)" }) | Select-Object -First 4) -join ', ')$(if ($changing.Count -gt 4) { ', ...' }). To keep a different time, set operations.autoShutdownTime in the skin (or autoShutdownTime in the build config) and rerun; a change made by hand, or while a deployment runs, is reverted."
        }
    } catch {
        Write-Warn "Could not read the existing VM auto-shutdown schedules ($($_.Exception.Message)); this Deploy sets them to $AutoShutdownTime ($AutoShutdownTimezone)."
    }
}
# A VM that is already Updating holds this deployment's own write to it for as long as the platform keeps the earlier
# operation open: about 90 minutes behind a Defender MDE.Linux install lock on a healthy Linux guest. Say so now.
foreach ($busyVm in @($existingVms | Where-Object { $_.provisioningState -and $_.provisioningState -ne 'Succeeded' })) {
    Write-Warn "VM $($busyVm.name) is $($busyVm.provisioningState). This deployment's write to it waits behind the earlier operation, which can take about 90 minutes when it is a Defender MDE.Linux install lock on a healthy Linux guest. The deployment is polled with progress below. Do not cancel it, reapply the VM or send it a Run Command to speed it up (docs/troubleshooting.md, A Linux VM stays Updating behind a Defender MDE.Linux install lock)."
}
# The password saved by an earlier run (-AdminPasswordPath) is the way back in when the vault cannot be read from here,
# for example a vault that a tenant policy made private-only, or a build that stopped before the vault copy was written.
# A brand-new build (no vault and no VM) never reads it: nothing exists that an older password could still protect, so a
# stale or unreadable file left by an earlier estate neither supplies the password nor blocks the build, and the new
# password replaces the file below.
$savedPassword = if ($AdminPasswordPath -and -not $AdminPassword -and (-not $freshVault -or $existingVms.Count)) { Read-DemoSecretFile -Path $AdminPasswordPath }
if (-not $freshVault -and -not $existingVms.Count -and -not $AdminPassword -and -not $savedPassword -and -not $WhatIfPreference) {
    throw 'Retained vault without current compute: supply the retained CURRENT AdminPassword (or the saved -AdminPasswordPath file); do not generate or overwrite a retained administrator credential.'
}
if ($vaultPublicAccess -eq 'Disabled' -and -not $AdminPassword -and -not $savedPassword -and -not $WhatIfPreference) {
    throw 'Retained vault is private-only (a tenant policy can force that; see docs/troubleshooting.md). Supply the CURRENT AdminPassword as SecureString, or the file an earlier run saved with -AdminPasswordPath; no workstation secret read, public access change or credential rotation.'
}
$existingSecret = if ($existingVms.Count -and -not $AdminPassword -and $vaultPublicAccess -eq 'Enabled' -and -not $WhatIfPreference) {
    Invoke-DemoAz -Arguments @('keyvault', 'secret', 'show', '--vault-name', $kvName, '-n', 'vm-admin-password', '--query', 'value', '-o', 'tsv') -AllowNotFound
}
$passwordSource = 'generated'
if ($AdminPassword) {
    $adminPwd = [System.Net.NetworkCredential]::new('', $AdminPassword).Password
    $passwordSource = 'supplied'
} elseif ($existingSecret) {
    $adminPwd = $existingSecret
    $passwordSource = 'vault'
} elseif ($savedPassword) {
    $adminPwd = [System.Net.NetworkCredential]::new('', $savedPassword).Password
    $passwordSource = 'saved file'
} elseif ($existingVms.Count -gt 0 -and -not $WhatIfPreference) {
    throw 'Existing VMs found but no saved admin credential. Supply the CURRENT password as -AdminPassword (SecureString) or as the file saved with -AdminPasswordPath; routine redeploy must not generate or rotate it.'
} else {
    $adminPwd = New-StrongPassword -Length 24
}
Write-Step "VM admin password: $passwordSource"
if ($AdminPasswordPath -and $freshVault -and -not $existingVms.Count -and -not $WhatIfPreference) {
    # Saved before any Azure write, so a build that fails part way can be rerun with the password its VMs were created with.
    Save-DemoSecretFile -Path $AdminPasswordPath -Value $adminPwd
    Write-Ok "Saved the VM admin password to $AdminPasswordPath (protected for this user on this PC); it is never printed."
}
$storeAdminSecret = ($freshVault -and -not $existingVms.Count) -or ($resumedBuild -and $passwordSource -eq 'saved file')

$paramFile = Join-Path ([System.IO.Path]::GetTempPath()) "arc-demo-params-$(Get-Random).json"

# Idempotency: if Activate-ArcDemo previously created a NAT Gateway, look it up
# and pass the ID through to the network module so the subnet's natGateway
# attachment is preserved on this redeploy. Without this, ARM strips the attach.
$existingNatGwId = Invoke-DemoAz -Arguments @('network', 'nat', 'gateway', 'show', '-g', $infraRg, '-n', "natgw-$NamePrefix", '--query', 'id', '-o', 'tsv') -AllowNotFound
if ($existingNatGwId) {
    Write-Step "Found existing NAT Gateway natgw-$NamePrefix — will preserve subnet attachment"
} else {
    $existingNatGwId = ''
}

# Idempotency: preserve the existing budget start date. Azure refuses to change
# the start date of an existing budget; without this guard, redeploys would fail.
$existingBudgetStart = Invoke-DemoAz -Arguments @('consumption', 'budget', 'show', '--budget-name', "budget-$NamePrefix", '--query', 'timePeriod.startDate', '-o', 'tsv') -AllowNotFound
if ($existingBudgetStart) {
    # Normalise to YYYY-MM-01 (Azure returns full ISO timestamp)
    $existingBudgetStart = $existingBudgetStart.Substring(0, 7) + '-01'
    Write-Step "Found existing budget budget-$NamePrefix (start $existingBudgetStart) — preserving"
} else {
    $existingBudgetStart = (Get-Date).ToUniversalTime().ToString('yyyy-MM-01')
}

$onPremFleet = $null
if ($OnPremFleetPath) {
    if (-not [System.IO.Path]::IsPathRooted($OnPremFleetPath)) {
        $OnPremFleetPath = Join-Path $repoRoot $OnPremFleetPath
    }
    $resolvedFleetPath = (Resolve-Path -Path $OnPremFleetPath).Path
    $fleetDocument = Get-Content -LiteralPath $resolvedFleetPath -Raw | ConvertFrom-Json -Depth 20 -NoEnumerate
    if ($fleetDocument -isnot [array]) { throw 'OnPremFleetPath must contain a JSON array, not an object.' }
    $onPremFleet = @($fleetDocument)
    Write-Step "Using on-prem fleet config from $resolvedFleetPath ($($onPremFleet.Count) entries)"
} elseif ($PSBoundParameters.ContainsKey('WindowsVmCount') -or $PSBoundParameters.ContainsKey('LinuxVmCount')) {
    Write-Warn 'WindowsVmCount/LinuxVmCount are deprecated; generating a count-based WS2022/Ubuntu fleet. Prefer -OnPremFleetPath for OS-mix demos.'
    $onPremFleet = @(New-CountBasedOnPremFleet -WindowsVmCount $WindowsVmCount -LinuxVmCount $LinuxVmCount)
}
if ($null -eq $onPremFleet) {
    $template = Invoke-DemoAz -Arguments @('bicep', 'build', '--file', (Join-Path $repoRoot 'bicep\main.bicep'), '--stdout') | ConvertFrom-Json -Depth 100
    $onPremFleet = @($template.parameters.onPremFleet.defaultValue)
}
$nestedSqlGuest = Get-DemoNestedSqlGuestConfig -Skin $skin
$onPremFleet = @(Get-DemoFleetWithNestedParent -Fleet $onPremFleet -NestedSqlGuest $nestedSqlGuest)
# Compute rejects a repeated securityType on a VM that exists, so only a VM being created declares it.
$onPremFleet = @(Get-DemoFleetWithoutRetainedSecurityType -Fleet $onPremFleet -ExistingVmName @($existingVms | ForEach-Object { $_.name }))
Test-DemoFleet -Fleet $onPremFleet
$nativePrefix = $NamePrefix.Replace('-', '')
$expectedNativeVmName = "az-$($nativePrefix.Substring(0, [Math]::Min(9, $nativePrefix.Length)))-01"
$diskTierTargets = @($existingVms | Where-Object {
    ($DeployArcOnPrem -and $_.name -in @($onPremFleet | Where-Object deploymentMode -eq 'azure-vm').name) -or
    ($DeployAzureVMs -and $_.name -eq $expectedNativeVmName)
})
Assert-DemoOsDiskStorageAccountType -Machines $diskTierTargets -StorageAccountType $OsDiskStorageAccountType
$managedVms = @()
if ($DeployArcOnPrem) { $managedVms += @($onPremFleet | Where-Object deploymentMode -eq 'azure-vm') }
if ($DeployAzureVMs) { $managedVms += [pscustomobject]@{ name = $expectedNativeVmName } }
Assert-DemoRetainedVmShape -Machines $managedVms -ExistingVms $existingVms -DefaultVmSize $VmSize
Test-DemoComputeCapacity -Location $Location -Requirements @(Get-DemoVmSizeDemand -Machines $managedVms -ExistingVms $existingVms -DefaultVmSize $VmSize -Location $Location)
$initializeAksWorkload = $true
if ($DeployAks) {
    $clusterOutput = Invoke-DemoAz -Arguments @('aks', 'show', '-g', $infraRg, '-n', "$NamePrefix-aks", '-o', 'json') -AllowNotFound
    $existingCluster = if ($null -ne $clusterOutput) { $clusterOutput | ConvertFrom-Json }
    if ($existingCluster) {
        if ($existingCluster.powerState.code -ne 'Running' -or $existingCluster.provisioningState -ne 'Succeeded') { throw 'Existing AKS must be Running/Succeeded before deployment. Run Activate first; deploy never starts a parked cluster incidentally.' }
        $initializeAksWorkload = $false
    }
    Test-DemoComputeCapacity -Location $Location -VmSize 'Standard_B2as_v2' -AdditionalVmCount $(if ($existingCluster) { 0 } else { 1 })
}
$containerAppSimulateCrash = $false
if ($DeployContainerApps) {
    $appOutput = Invoke-DemoAz -Arguments @('containerapp', 'show', '-g', $infraRg, '-n', "ca-$NamePrefix-fault", '-o', 'json') -AllowNotFound
    $existingApp = if ($null -ne $appOutput) { $appOutput | ConvertFrom-Json }
    if ($existingApp) {
        $flag = @($existingApp.properties.template.containers.env | Where-Object name -eq 'SIMULATE_CRASH')
        if ($flag.Count -ne 1 -or $flag[0].value -notin @('true', 'false')) { throw 'Cannot preserve existing Container App SIMULATE_CRASH flag; inspect configuration before redeployment.' }
        $containerAppSimulateCrash = [bool]::Parse($flag[0].value)
    }
}

# Idempotency: leave an enabled Defender for Servers plan alone. Re-PUTting it without its
# extensions strips settings such as AgentlessVmScanning, so only a plan that is not
# Standard yet is enabled (fresh subscriptions and plans disabled by Remove -DisableDefender).
$defenderOutput = Invoke-DemoAz -Arguments @('security', 'pricing', 'show', '--name', 'VirtualMachines', '-o', 'json')
$defenderPlan = if ($null -ne $defenderOutput) { $defenderOutput | ConvertFrom-Json }
if ($defenderPlan.pricingTier -notin @('Free', 'Standard')) {
    throw "Cannot read the Defender for Servers plan tier (got '$($defenderPlan.pricingTier)'). Inspect it with: az security pricing show --name VirtualMachines"
}
$deployDefenderVmPlan = $defenderPlan.pricingTier -ne 'Standard'
if (-not $deployDefenderVmPlan) {
    $defenderLabel = "$($defenderPlan.pricingTier) $($defenderPlan.subPlan)".Trim()
    Write-Step "Found enabled Defender for Servers plan ($defenderLabel) — leaving the plan and its extensions untouched"
}

$templateParameters = @{
    location                = @{ value = $Location }
    arcResourceGroup        = @{ value = $arcRg }
    infraResourceGroup      = @{ value = $infraRg }
    namePrefix              = @{ value = $NamePrefix }
    tags                    = @{ value = $demoTags }
    demoTitle               = @{ value = $demoTitle }
    deployArcOnPrem         = @{ value = $DeployArcOnPrem }
    deployAzureVMs          = @{ value = $DeployAzureVMs }
    deployContainerApps     = @{ value = $DeployContainerApps }
    deployAks               = @{ value = $DeployAks }
    initializeAksWorkload   = @{ value = $initializeAksWorkload }
    containerAppSimulateCrash = @{ value = $containerAppSimulateCrash }
    existingNatGatewayId    = @{ value = $existingNatGwId }
    existingBudgetStartDate = @{ value = $existingBudgetStart }
    deployDefenderVmPlan    = @{ value = $deployDefenderVmPlan }
    tenantId                = @{ value = $TenantId }
    deployerPrincipalId     = @{ value = $principalId }
    keyVaultName            = @{ value = $kvName }
    keyVaultPublicNetworkAccess = @{ value = $vaultPublicAccess }
    adminUsername           = @{ value = 'azureuser' }
    adminPassword           = @{ value = $adminPwd }
    vmSize                  = @{ value = $VmSize }
    osDiskStorageAccountType = @{ value = $OsDiskStorageAccountType }
    autoShutdownTime        = @{ value = $AutoShutdownTime }
    autoShutdownTimezone    = @{ value = $AutoShutdownTimezone }
    adminEmail              = @{ value = $AdminEmail }
    budgetAmount            = @{ value = $BudgetAmount }
}
if ($null -ne $onPremFleet) {
    $templateParameters.onPremFleet = @{ value = $onPremFleet }
}

@{
    '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
    contentVersion = '1.0.0.0'
    parameters = $templateParameters
} | ConvertTo-Json -Depth 12 | ForEach-Object {
    # Use raw .NET write so the file is created even when the script is invoked with
    # -WhatIf. Set-Content respects ShouldProcess (because CmdletBinding declares
    # SupportsShouldProcess), which would otherwise skip the write and break the
    # subsequent `az deployment sub what-if` call that consumes this file.
    [System.IO.File]::WriteAllText($paramFile, $_, [System.Text.UTF8Encoding]::new($false))
}

$deploymentName = "arc-demo-$(Get-Date -Format yyyyMMdd-HHmmss)"
$bicepFile = Join-Path $repoRoot 'bicep\main.bicep'

try {
if ($WhatIfPreference) {
    Write-Step 'Running Bicep what-if...'
    az deployment sub what-if --name $deploymentName --location $Location `
        --template-file $bicepFile --parameters @$paramFile --only-show-errors
    return
}

if (-not $PSCmdlet.ShouldProcess("$SubscriptionId / $NamePrefix", 'Deploy infrastructure and reconcile Arc monitoring (preserving credentials)')) {
    return
}
Write-Step "Deploying main.bicep (deployment: $deploymentName)..."
try {
    Invoke-DemoSubscriptionDeployment -Name $deploymentName -Location $Location -TemplateFile $bicepFile -ParametersFile $paramFile -RemoveParametersFileWhenAccepted
} catch {
    $allocationGuidance = Get-DemoAllocationGuidance -ErrorText $_.Exception.Message -Location $Location -VmSize $VmSize -SubscriptionId $SubscriptionId
    if ($allocationGuidance) { throw $allocationGuidance }
    throw
}
$outputs = az deployment sub show --name $deploymentName --query properties.outputs -o json | ConvertFrom-Json
} finally {
    [System.IO.File]::Delete($paramFile)
}
Write-Ok 'Bicep deployment complete'
if ($storeAdminSecret) {
    $liveAccess = Invoke-DemoAz -Arguments @('keyvault', 'show', '-g', $infraRg, '-n', $kvName, '--query', 'properties.publicNetworkAccess', '-o', 'tsv') -AllowNotFound
    if ($liveAccess -eq 'Disabled' -and $vaultPublicAccess -ne 'Disabled') {
        Write-Warn "Key Vault $kvName reads publicNetworkAccess=Disabled although this deployment asked for Enabled: a tenant or subscription policy changed it after creation (see the vault's activity log: Microsoft.Authorization/policies/modify/action). That is not a role-propagation delay and cannot be fixed from here. The password is saved through Azure Resource Manager, which that setting does not block; reading it back from a workstation will keep failing, so reruns use the file saved with -AdminPasswordPath, or -AdminPassword."
    }
    Set-DemoKeyVaultSecret -ResourceGroup $infraRg -VaultName $kvName -Name 'vm-admin-password' -Value $adminPwd
    Write-Ok "VM admin password saved to Key Vault $kvName"
}

$workspaceId = $outputs.workspaceId.value
$workspaceName = ($workspaceId -split '/')[-1]
$deployedFleet = @(@($outputs.vmFleet.value) | Where-Object { $_ -and $_.deployed -eq $true })
$vmNames     = @($deployedFleet | Select-Object -ExpandProperty name)
$azureVmNames = @($outputs.azureVmNames.value | Where-Object { $_ })
$azureVmResourceIds = @($outputs.azureVmResourceIds.value | Where-Object { $_ })
$dcrCoreId   = $outputs.dcrCoreId.value
$dcrVmiId    = $outputs.dcrVmiId.value
$dcrCtId     = $outputs.dcrCtId.value
$monitorFleet = @($deployedFleet | Where-Object { $_.supportsAzureMonitor -eq $true })
$monitorVms = @($monitorFleet | Select-Object -ExpandProperty name)
$monitorWindowsVms = @($monitorFleet | Where-Object { $_.osType -eq 'Windows' } | Select-Object -ExpandProperty name)
$monitorLinuxVms = @($monitorFleet | Where-Object { $_.osType -eq 'Linux' } | Select-Object -ExpandProperty name)
$vmInsightsFleet = @($deployedFleet | Where-Object { $_.supportsVmInsights -eq $true })
$vmInsightsWindowsVms = @($vmInsightsFleet | Where-Object { $_.osType -eq 'Windows' } | Select-Object -ExpandProperty name)
$changeTrackingFleet = @($deployedFleet | Where-Object { $_.supportsChangeTracking -eq $true })
$changeTrackingWindowsVms = @($changeTrackingFleet | Where-Object { $_.osType -eq 'Windows' } | Select-Object -ExpandProperty name)
$changeTrackingLinuxVms = @($changeTrackingFleet | Where-Object { $_.osType -eq 'Linux' } | Select-Object -ExpandProperty name)
$arcOnlyVms = @($deployedFleet | Where-Object { $_.supportsAzureMonitor -ne $true } | Select-Object -ExpandProperty name)

if ($deployedFleet.Count -gt 0) {
    $fleetSummary = $deployedFleet | Group-Object osTier | ForEach-Object { '{0}={1}' -f $_.Name, $_.Count }
    Write-Step "On-prem fleet: $($deployedFleet.Count) deployed entries ($($fleetSummary -join ', ')); $($monitorVms.Count) Monitor-supported, $($arcOnlyVms.Count) Arc-control-plane-only"
}

# Phase 2.5: Create all DCRs after Log Analytics/solution tables are ready.
Write-Header 'Phase 2.5 — Data Collection Rules (post-Bicep)'
$coreDcrBody = New-CoreDcrBody -Location $Location -Tags $demoTags -WorkspaceId $workspaceId -WorkspaceName $workspaceName
$vmiDcrBody = New-VmInsightsDcrBody -Location $Location -Tags $demoTags -WorkspaceId $workspaceId
$ctDcrBody = New-ChangeTrackingDcrBody -Location $Location -Tags $demoTags -WorkspaceId $workspaceId

Invoke-DcrPutWithRetry -DisplayName 'Core' -DcrId $dcrCoreId -Body $coreDcrBody -WorkspaceId $workspaceId -RequiredTables @('Perf', 'Event', 'Syslog')
Invoke-DcrPutWithRetry -DisplayName 'VM Insights' -DcrId $dcrVmiId -Body $vmiDcrBody -WorkspaceId $workspaceId -RequiredTables @('InsightsMetrics')
Invoke-DcrPutWithRetry -DisplayName 'Change Tracking' -DcrId $dcrCtId -Body $ctDcrBody -WorkspaceId $workspaceId -RequiredTables @('ConfigurationData')

if ($DeployAzureVMs -and $azureVmResourceIds.Count -gt 0) {
    Write-Header 'Phase 2.6 — Azure-native VM DCR associations'
    for ($i = 0; $i -lt $azureVmResourceIds.Count; $i++) {
        $nativeVmName = $azureVmNames[$i]
        $nativeVmId = $azureVmResourceIds[$i]
        Set-DataCollectionRuleAssociation `
            -ScopeResourceId $nativeVmId `
            -AssociationName "dcra-core-$nativeVmName" `
            -DcrId $dcrCoreId `
            -Description "Core Arc demo logs and performance for Azure-native VM $nativeVmName."
        Set-DataCollectionRuleAssociation `
            -ScopeResourceId $nativeVmId `
            -AssociationName "dcra-vmi-$nativeVmName" `
            -DcrId $dcrVmiId `
            -Description "VM Insights data for Azure-native VM $nativeVmName."
    }
    Write-Ok "Azure-native VM DCRAs created: $($azureVmResourceIds.Count * 2)"
}

# Phase 3: verify outbound before guest onboarding
Write-Header 'Phase 3 — NAT Gateway'
$natId = "/subscriptions/$SubscriptionId/resourceGroups/$infraRg/providers/Microsoft.Network/natGateways/natgw-$NamePrefix"
$attached = az network vnet subnet show -g $infraRg --vnet-name "vnet-$NamePrefix" -n snet-vms --query 'natGateway.id' -o tsv
if ($attached -ne $natId) { throw 'Expected demo NAT is not attached after infrastructure deployment. Inspect the subnet before guest onboarding.' }
Write-Ok 'Expected NAT Gateway attached to subnet'

if ($DeployArcOnPrem -and $vmNames.Count -gt 0) {
# Phase 4: Arc onboarding SPN (idempotent)
Write-Header 'Phase 4 — Arc onboarding service principal'
$alreadyArc = @(az connectedmachine list -g $arcRg --query "[].name" -o tsv)
$toOnboardFleet = @($deployedFleet | Where-Object { $_.name -notin $alreadyArc })

# Onboarding and the steps after it run in this block so the onboarding credential only exists while it runs.
$onboardArcMachines = {
param([string]$spnAppId, [securestring]$OnboardingCredential)
$spnSecret = if ($OnboardingCredential) { [System.Net.NetworkCredential]::new('', $OnboardingCredential).Password } else { '' }

# Helper script files
$libDir   = Join-Path ([System.IO.Path]::GetTempPath()) "arc-demo-onboard-$(Get-Random)"
New-Item -ItemType Directory -Path $libDir -Force | Out-Null
try {
$winOnboard = @"
`$ErrorActionPreference = 'Stop'
`$env:MSFT_ARC_TEST = 'true'
[Environment]::SetEnvironmentVariable('MSFT_ARC_TEST','true','Machine')
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Invoke-WebRequest -Uri https://aka.ms/AzureConnectedMachineAgent -OutFile `$env:TEMP\acm.msi -UseBasicParsing
Start-Process msiexec.exe -Wait -ArgumentList "/i `$env:TEMP\acm.msi /qn"
& "`$env:ProgramW6432\AzureConnectedMachineAgent\azcmagent.exe" connect ``
  --service-principal-id $spnAppId --service-principal-secret '$spnSecret' ``
  --resource-group $arcRg --tenant-id $TenantId --location $Location ``
  --subscription-id $SubscriptionId ``
  --tags "$arcOnboardingTags"
if (`$LASTEXITCODE -ne 0) { throw 'Arc onboarding failed' }
'ARC_DEMO_OK'
"@
$lnxOnboard = New-DemoArcLinuxOnboardScript -ServicePrincipalId $spnAppId -ServicePrincipalSecret $spnSecret `
    -ResourceGroup $arcRg -TenantId $TenantId -Location $Location -SubscriptionId $SubscriptionId -Tags $arcOnboardingTags
$winFile = Join-Path $libDir 'arc-win.ps1'
$lnxFile = Join-Path $libDir 'arc-lnx.sh'
[System.IO.File]::WriteAllText($winFile, $winOnboard, [System.Text.UTF8Encoding]::new($false))
[System.IO.File]::WriteAllText($lnxFile, $lnxOnboard, [System.Text.UTF8Encoding]::new($false))

# Phase 5: Arc onboarding (parallel, skips already-Connected machines)
Write-Header 'Phase 5 — Arc onboarding (parallel)'
if (-not $toOnboardFleet) {
    Write-Ok 'All VMs already Arc-onboarded — skipping'
} else {
    Write-Step "Onboarding $($toOnboardFleet.Count) of $($vmNames.Count) VMs in parallel..."
    # Submit every guest command first, then wait for all of them together: serial onboarding took 2-4 minutes per VM.
    $submitted = [System.Collections.Generic.List[object]]::new()
    try {
        foreach ($machine in $toOnboardFleet) {
            $vm = $machine.name
            $isWin = $machine.osType -eq 'Windows'
            $target = [pscustomobject]@{ Name = $vm; OsType = $machine.osType; Id = "/subscriptions/$SubscriptionId/resourceGroups/$infraRg/providers/Microsoft.Compute/virtualMachines/$vm" }
            $submitted.Add([pscustomobject]@{ Machine = $target; Job = (Invoke-DemoGuestCommand -Machine $target -Script ($(if ($isWin) { "@$winFile" } else { "@$lnxFile" })) -AsJob) })
        }
        Wait-DemoJobs -Jobs @($submitted.Job) -TimeoutSeconds 900
        $onboardFailures = @()
        foreach ($entry in $submitted) {
            # A job still running at the deadline gets one short extra wait inside the receive, then is stopped.
            try { Invoke-DemoGuestCommand -Machine $entry.Machine -Job $entry.Job -TimeoutSeconds 30 }
            catch { $onboardFailures += "$($entry.Machine.Name): $($_.Exception.Message)" }
        }
        if ($onboardFailures.Count) { throw "Arc onboarding failed on $($onboardFailures.Count) of $($submitted.Count) VM(s): $($onboardFailures -join ' | ')" }
    } catch {
        foreach ($entry in $submitted) {
            if ($entry.Job -is [System.Management.Automation.Job]) {
                Stop-Job -Job $entry.Job -ErrorAction SilentlyContinue
                Remove-Job -Job $entry.Job -Force -ErrorAction SilentlyContinue
            }
        }
        throw
    }
}
Write-Step 'Waiting for all Arc machines to report Connected...'
$ok = Wait-Until -TimeoutSeconds 600 -IntervalSeconds 30 -Message 'Arc Connected' -Condition {
    $connected = (az connectedmachine list -g $arcRg --query "[?status=='Connected'].name" -o tsv 2>$null) -split "`n" | Where-Object { $_ }
    return @($vmNames | Where-Object { $_ -notin $connected }).Count -eq 0
}
if (-not $ok) { throw 'Timed out waiting for all Arc machines to be Connected' }
Write-Ok 'All Arc machines Connected'

Write-Step 'Tagging Arc machines with OS, monitoring, and control-plane metadata...'
# Merged through the ARM tags API and skipped when the tags already match: `az connectedmachine update --tags k=v k=v`
# folds every pair after the first into the first key's value, and every write to a Linux host risks a Defender stall.
$tagsWritten = 0
foreach ($machine in $deployedFleet) {
    $machineId = "/subscriptions/$SubscriptionId/resourceGroups/$arcRg/providers/Microsoft.HybridCompute/machines/$($machine.name)"
    if (Set-DemoResourceTags -ResourceId $machineId -Tags (Get-ArcMachineTags -Machine $machine -BaseTags $demoTags)) { $tagsWritten++ }
}
Write-Ok "Arc machine tags: $tagsWritten written, $(@($deployedFleet).Count - $tagsWritten) already correct"

Write-Header 'Phase 5.5 — Update Manager periodic assessment'
foreach ($machine in $deployedFleet) {
    $vm = $machine.name
    $osType = [string]$machine.osType
    $profilePath = if ($osType -eq 'Windows') {
        'windows-configuration.patch-settings.assessment-mode=AutomaticByPlatform'
    } elseif ($osType -eq 'Linux') {
        'linux-configuration.patch-settings.assessment-mode=AutomaticByPlatform'
    } else {
        ''
    }

    if (-not $profilePath) {
        Write-Warn "Skipping periodic assessment for $vm — unsupported OS type '$osType'"
        continue
    }

    az connectedmachine update -g $arcRg -n $vm `
        --os-profile $profilePath `
        --only-show-errors -o none
}
Write-Ok "Periodic assessment enabled on $($deployedFleet.Count) Arc machines"

} finally {
    Remove-Item -LiteralPath $libDir -Recurse -Force
}
}
if ($toOnboardFleet.Count) {
    Initialize-DemoOnboardingIdentity -NamePrefix $NamePrefix -ResourceGroup $arcRg -ExistingSecret $OnboardingSecret -Action $onboardArcMachines
} else {
    & $onboardArcMachines '' $null
}

# Phase 6: AMA (Windows via Arc, Linux via Azure VM) + DCR associations to Arc resource
Write-Header 'Phase 6 — Azure Monitor Agent + DCR associations'

$jobs = @()
foreach ($vm in $monitorWindowsVms) {
    $jobs += Start-DemoAzJob -Arguments @('connectedmachine', 'extension', 'create', '-g', $arcRg, '--machine-name', $vm,
        '-n', 'AzureMonitorWindowsAgent', '--publisher', 'Microsoft.Azure.Monitor', '--type', 'AzureMonitorWindowsAgent', '--enable-auto-upgrade', 'true', '-o', 'none')
}
foreach ($vm in $monitorLinuxVms) {
    $jobs += Start-DemoAzJob -Arguments @('vm', 'extension', 'set', '-g', $infraRg, '--vm-name', $vm, '-n', 'AzureMonitorLinuxAgent',
        '--publisher', 'Microsoft.Azure.Monitor', '--enable-auto-upgrade', 'true', '-o', 'none')
}
if ($jobs.Count -gt 0) {
    Write-Step "Installing AMA on $($monitorVms.Count) Monitor-supported machines (parallel)..."
    Receive-DemoJobs -Jobs $jobs
    Write-Ok 'AMA installs completed'
} else {
    Write-Warn 'No Monitor-supported machines in the deployed fleet — skipping AMA installs'
}

$dcraCount = 0
Write-Step 'Associating DCRs only with Monitor-supported Arc resources...'
foreach ($machine in $monitorFleet) {
    $vm = $machine.name
    $resId = "/subscriptions/$SubscriptionId/resourceGroups/$arcRg/providers/Microsoft.HybridCompute/machines/$vm"
    foreach ($pair in @(
        @{ name = "dcra-core-$vm"; id = $dcrCoreId; enabled = $machine.supportsAzureMonitor }
        @{ name = "dcra-vmi-$vm";  id = $dcrVmiId; enabled = $machine.supportsVmInsights }
        @{ name = "dcra-ct-$vm";   id = $dcrCtId; enabled = $machine.supportsChangeTracking }
    ) | Where-Object { $_.enabled -eq $true }) {
        $body = @{ properties = @{ dataCollectionRuleId = $pair.id } }
        Invoke-AzRest -Method Put `
            -Url "https://management.azure.com$resId/providers/Microsoft.Insights/dataCollectionRuleAssociations/$($pair.name)?api-version=2022-06-01" `
            -Body $body | Out-Null
        $dcraCount++
    }
}
Write-Ok "DCRAs created: $dcraCount associations across $($monitorVms.Count) Monitor-supported machines"
if ($arcOnlyVms.Count -gt 0) {
    Write-Ok "Arc-control-plane-only machines skipped for AMA/DCR/VM Insights/Change Tracking: $($arcOnlyVms -join ', ')"
}

# Phase 7: Dependency Agent (Windows VM Insights-supported only)
Write-Header 'Phase 7 — Dependency Agent (VM Insights-supported Windows only)'
$jobs = @()
foreach ($vm in $vmInsightsWindowsVms) {
    $jobs += Start-DemoAzJob -Arguments @('connectedmachine', 'extension', 'create', '-g', $arcRg, '--machine-name', $vm,
        '-n', 'DependencyAgentWindows', '--publisher', 'Microsoft.Azure.Monitoring.DependencyAgent', '--type', 'DependencyAgentWindows', '--enable-auto-upgrade', 'true', '-o', 'none')
}
if ($jobs.Count -gt 0) {
    Receive-DemoJobs -Jobs $jobs
    Write-Ok 'Dependency Agent installed on VM Insights-supported Windows VMs'
} else {
    Write-Warn 'No VM Insights-supported Windows machines — skipping Dependency Agent'
}

# Phase 8: Change Tracking extension (supported OSes only)
Write-Header 'Phase 8 — Change Tracking extension'
$jobs = @()
foreach ($vm in $changeTrackingWindowsVms) {
    $jobs += Start-DemoAzJob -Arguments @('connectedmachine', 'extension', 'create', '-g', $arcRg, '--machine-name', $vm,
        '-n', 'ChangeTracking-Windows', '--publisher', 'Microsoft.Azure.ChangeTrackingAndInventory', '--type', 'ChangeTracking-Windows', '--enable-auto-upgrade', 'true', '-o', 'none')
}
foreach ($vm in $changeTrackingLinuxVms) {
    $jobs += Start-DemoAzJob -Arguments @('vm', 'extension', 'set', '-g', $infraRg, '--vm-name', $vm,
        '-n', 'ChangeTracking-Linux', '--publisher', 'Microsoft.Azure.ChangeTrackingAndInventory', '--enable-auto-upgrade', 'true', '-o', 'none')
}
if ($jobs.Count -gt 0) {
    Receive-DemoJobs -Jobs $jobs
    Write-Ok 'Change Tracking extension installed on supported machines'
} else {
    Write-Warn 'No Change Tracking-supported machines — skipping extension'
}

Write-Warn 'SQL engine/workload preparation is separate and skipped by deployment; see docs/sql-engine-workload.md. This script does not install Arc SQL extension/BPA.'
} else {
    Write-Header 'Phases 4-10 — Arc server workload'
    Write-Warn 'DeployArcOnPrem is false or no VM outputs were returned — skipping Arc onboarding, Arc agent extensions, DCR associations, Dependency Agent, Change Tracking extension, and SQL phases'
}

# Phase 11: Workbooks (custom + Nic's library)
Write-Header 'Phase 11 — Workbooks'

function Set-WorkbookWorkspaceDefaults {
    param(
        [Parameter(Mandatory)]
        [string]$SerializedData,

        [Parameter(Mandatory)]
        [string]$DefaultWorkspaceId
    )

    $workbook = $SerializedData | ConvertFrom-Json -Depth 100
    foreach ($item in @($workbook.items)) {
        if ($item.type -ne 9 -or -not $item.content -or -not $item.content.parameters) {
            continue
        }

        foreach ($parameter in @($item.content.parameters)) {
            $name = [string]$parameter.name
            $label = [string]$parameter.label
            $isWorkspaceParameter = $parameter.type -eq 5 -and (
                $name -in @('LogAnalyticsWorkspace', 'p_ws') -or
                $label -like '*Log Analytics Workspace*'
            )
            if (-not $isWorkspaceParameter) {
                continue
            }

            if (-not $parameter.typeSettings) {
                $parameter | Add-Member -NotePropertyName typeSettings -NotePropertyValue ([pscustomobject]@{}) -Force
            }
            $parameter.typeSettings | Add-Member -NotePropertyName showDefault -NotePropertyValue $true -Force
            $parameter | Add-Member -NotePropertyName defaultValue -NotePropertyValue $DefaultWorkspaceId -Force
            $parameter | Add-Member -NotePropertyName value -NotePropertyValue $DefaultWorkspaceId -Force
        }
    }

    # Pin every Log Analytics query (items and LA-backed parameters, groups included) to the one deployment workspace.
    # A picker or subscription scope can resolve to a second workspace in the subscription, which has none of these tables.
    $pinned = [string[]]@($DefaultWorkspaceId)
    $isWorkspaceQuery = {
        param($Node)
        $resourceType = [string]$Node.resourceType
        $Node.queryType -eq 0 -and (-not $resourceType -or $resourceType -eq 'microsoft.operationalinsights/workspaces')
    }
    $pinWorkspaceScope = {
        param($Items)
        foreach ($entry in @($Items)) {
            if (-not $entry.content) { continue }
            if ($entry.type -eq 12 -and $entry.content.items) {
                & $pinWorkspaceScope $entry.content.items
                continue
            }
            if ($entry.type -in 3, 9 -and (& $isWorkspaceQuery $entry.content)) {
                $entry.content | Add-Member -NotePropertyName crossComponentResources -NotePropertyValue $pinned -Force
            }
            if ($entry.type -eq 9) {
                foreach ($parameter in @($entry.content.parameters)) {
                    if (& $isWorkspaceQuery $parameter) {
                        $parameter | Add-Member -NotePropertyName crossComponentResources -NotePropertyValue $pinned -Force
                    }
                }
            }
        }
    }
    & $pinWorkspaceScope $workbook.items
    $workbook | Add-Member -NotePropertyName fallbackResourceIds -NotePropertyValue $pinned -Force

    return ($workbook | ConvertTo-Json -Depth 100)
}

function Publish-Workbook {
    param(
        [string]$FilePath,
        [string]$DisplayName,
        [string]$Category = 'workbook'
    )
    if (-not (Test-Path $FilePath)) {
        Write-Warn "Skipping $DisplayName — file not found: $FilePath"
        return
    }
    $wbContent = Get-Content $FilePath -Raw
    # Strip any incoming $schema-incompatible chars
    $wbContent = $wbContent.TrimStart([char]0xFEFF)
    $wbContent = Set-WorkbookWorkspaceDefaults -SerializedData $wbContent -DefaultWorkspaceId $workspaceId.ToLower()
    $tag = ($DisplayName -replace '[^A-Za-z0-9]', '-').ToLower()
    # Look for an existing workbook with this tag. Re-runs update the workbook
    # content so fixed queries and story changes reach existing demo labs.
    $existing = az resource list -g $arcRg --resource-type Microsoft.Insights/workbooks `
        --query "[?tags.workbookTag=='$tag'].id" -o tsv 2>$null
    $workbookId = if ($existing) {
        (($existing -split "`n") | Where-Object { $_ } | Select-Object -First 1)
    } else {
        "/subscriptions/$SubscriptionId/resourceGroups/$arcRg/providers/Microsoft.Insights/workbooks/$([guid]::NewGuid().ToString())"
    }
    $wbBody = @{
        location = $Location
        tags = Merge-DemoHashtable -Defaults $demoTags -Overrides @{ workbookTag = $tag }
        kind = 'shared'
        properties = @{
            displayName    = $DisplayName
            serializedData = $wbContent
            version        = 'Notebook/1.0'
            category       = $Category
            sourceId       = $workspaceId.ToLower()
        }
    }
    # The id is fixed above, before the first attempt, so the PUT is idempotent: a retry after a timeout rewrites the
    # same workbook and can never create a second one. The read-back lets a timed-out PUT that Azure did apply count as done.
    $expectedSource = $workspaceId.ToLower()
    $landed = { param($remote) ($remote.properties.serializedData -ceq $wbContent) -and ($remote.properties.sourceId -eq $expectedSource) }.GetNewClosure()
    $r = Invoke-AzRestWithRetry -Method Put `
        -Url "https://management.azure.com${workbookId}?api-version=2023-06-01" `
        -Body $wbBody -TimeoutSeconds 300 `
        -ReadbackUrl "https://management.azure.com${workbookId}?api-version=2023-06-01&canFetchContent=true" `
        -Landed $landed
    $action = if ($existing) { 'updated' } else { 'created' }
    Write-Ok "Workbook ${action}: $($r.properties.displayName)"
    return $r.id
}

# The six workbooks this phase publishes. They are presentation content: a lean base (no workload) stays usable without them.
$workbookSet = @(
    @{ Path = (Join-Path $repoRoot 'workbooks\arc-demo-overview.workbook.json'); Name = $workbookTitle; Overview = $true }
    # Asset inventory rebuilt for this lab (queries adapted from the vendored upstream workbook)
    @{ Path = (Join-Path $repoRoot 'workbooks\arc-asset-inventory.workbook.json'); Name = 'Arc — Asset Inventory' }
    # Compliance, security and governance rebuilt for this lab (queries adapted from the vendored upstream workbook)
    @{ Path = (Join-Path $repoRoot 'workbooks\arc-compliance.workbook.json'); Name = 'Arc — Compliance, Security & Governance' }
    # Governance and compliance (experimental) rebuilt for this lab (queries adapted from the vendored upstream workbook)
    @{ Path = (Join-Path $repoRoot 'workbooks\arc-governance.workbook.json'); Name = 'Arc — Governance & Compliance (experimental)' }
    # Nic Seilaz's workbook collection (vendored snapshot)
    @{ Path = (Join-Path $repoRoot 'workbooks\nseilaz\ArcMachineIntelligenceCenter.json'); Name = 'Arc — Machine Intelligence Center' }
    @{ Path = (Join-Path $repoRoot 'workbooks\nseilaz\SQL_Estate_Dashboard.json'); Name = 'Arc — SQL Estate Dashboard' }
)
$leanEstate = Test-DemoLeanEstate -DeployArcOnPrem $DeployArcOnPrem -DeployAzureVMs $DeployAzureVMs -DeployContainerApps $DeployContainerApps -DeployAks $DeployAks
$unpublishedWorkbooks = [System.Collections.Generic.List[string]]::new()
$workbookProblem = ''
$workbookServiceDown = $false
$wbId = $null
foreach ($workbook in $workbookSet) {
    if ($workbookServiceDown) { $unpublishedWorkbooks.Add($workbook.Name); continue }
    try {
        $publishedId = Publish-Workbook -FilePath $workbook.Path -DisplayName $workbook.Name
        if ($workbook.Overview) { $wbId = $publishedId }
    } catch {
        # A full estate is presented with these workbooks, so it still fails loudly. A lean base needs none of them.
        if (-not $leanEstate) { throw }
        $unpublishedWorkbooks.Add($workbook.Name)
        $workbookProblem = $_.Exception.Message
        Write-Warn "Workbook '$($workbook.Name)' was not published: $workbookProblem"
        # A timeout or throttling that survived the retries will repeat for the rest: stop spending minutes on each one.
        if (Test-DemoTransientRestError $workbookProblem) { $workbookServiceDown = $true }
    }
}
if ($unpublishedWorkbooks.Count) {
    $rerun = ".\scripts\Deploy-ArcDemo.ps1 -SubscriptionId $SubscriptionId -TenantId $TenantId" +
        $(if ($SkinPath) { " -SkinPath `"$SkinPath`"" } else { '' }) + $(if ($AdminEmail) { " -AdminEmail $AdminEmail" } else { '' }) +
        $(if ($AdminPasswordPath) { " -AdminPasswordPath `"$AdminPasswordPath`"" } else { '' })
    Write-Warn "LEAN BASE: $($unpublishedWorkbooks.Count) of $($workbookSet.Count) workbooks were NOT published: $($unpublishedWorkbooks -join '; ')."
    Write-Warn "Last error: $workbookProblem"
    Write-Warn "Nothing else is affected. To publish them later, rerun Deploy (it changes nothing that exists and publishes what is missing): $rerun"
    Write-Warn 'Test-ArcDemoReadiness.ps1 reports the same as the soft row "workbook" (workbooks not published); it does not fail a lean base.'
}

# Phase 12: validation
Write-Header 'Phase 12 — Validation'
# Windows Heartbeats can arrive about 8 minutes after Arc connects, so poll (read-only) for up to 20 minutes.
# The nested guest is built after Deploy (wrapper step P4), so its Arc row is left out here.
$readinessText = & (Join-Path $PSScriptRoot 'Test-ArcDemoReadiness.ps1') -SubscriptionId $SubscriptionId -TenantId $TenantId -NamePrefix $NamePrefix -SkinPath $SkinPath -TimeoutSeconds 1200 -SkipNestedGuest -OutputFormat Json
$readinessExit = $LASTEXITCODE
$readiness = try { ($readinessText | Out-String) | ConvertFrom-Json } catch { $null }
$openRows = @($readiness.checks | Where-Object { $_.required -and $_.status -ne 'pass' })
foreach ($row in $openRows) { Write-Warn "$($row.id): $($row.status) (observed: $($row.observed))$(if ($row.message) { " $($row.message)" })" }
if ($readinessExit -ne 0) {
    $named = if ($openRows) { ": $(($openRows | ForEach-Object { "$($_.id) ($($_.status))" }) -join ', ')" } else { ' (no readable result; run Test-ArcDemoReadiness.ps1 for the reason)' }
    throw "Deployment finished, but required infrastructure/monitor readiness rows did not pass$named. Re-run Test-ArcDemoReadiness.ps1 (read-only) rather than redeploying; no faults were reset."
}
Write-Ok "Readiness passed: $(@($readiness.checks | Where-Object { $_.required }).Count) required rows, $(@($readiness.checks | Where-Object { -not $_.required -and $_.status -ne 'pass' }).Count) soft warning(s)"

Write-Header '🎉 Deploy complete'
if ($unpublishedWorkbooks.Count) { Write-Warn "Deploy is complete, but $($unpublishedWorkbooks.Count) workbook(s) were not published (lean base). See the Phase 11 warnings for the rerun command." }
Write-Host ''
Write-Host "  Workbook:  $(if ($wbId) { "https://portal.azure.com/#@$TenantId/resource$wbId" } else { 'not published (see the warning above)' })"
Write-Host "  Arc RG:    https://portal.azure.com/#@$TenantId/resource/subscriptions/$SubscriptionId/resourceGroups/$arcRg/overview"
Write-Host "  Infra RG:  https://portal.azure.com/#@$TenantId/resource/subscriptions/$SubscriptionId/resourceGroups/$infraRg/overview"
Write-Host ''
Write-Host "  Next steps:"
Write-Host "    - Wait ~12h for MCSB/NIST compliance scores to populate."
Write-Host "    - Optional nested SQL guest: docs/nested-sql-demo.md (Prepare-NestedSqlParent.ps1, then New-NestedSqlDemo.ps1). Real SQL: Invoke-SqlEngineOnArc.ps1, once you accept the licence terms and have the media staged. No Arc SQL/BPA on the base simulation."
Write-Host "    - Presenter guide: docs/runbook.md#prepare-the-local-presenter-guide (offline; not a health check)."
Write-Host "    - When you are finished, use Hibernate-ArcDemo.ps1 with the same subscription, tenant and skin; retained services still incur costs."
Write-Host ''
