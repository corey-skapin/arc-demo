BeforeDiscovery {
    Import-Module (Join-Path (Split-Path $PSScriptRoot) 'scripts\lib\Common.psm1') -Force
}

BeforeAll {
    $script:Repo = Split-Path $PSScriptRoot
    Import-Module (Join-Path $script:Repo 'scripts\lib\Common.psm1') -Force
    $script:DeployPath = Join-Path $script:Repo 'scripts\Deploy-ArcDemo.ps1'
    $script:Timeout = 'The request was canceled due to the configured HttpClient.Timeout of 60 seconds elapsing.'
}

Describe 'Invoke-AzRestWithRetry' {
    InModuleScope Common {
        BeforeEach {
            $script:puts = [System.Collections.Generic.List[object]]::new()
            $script:gets = 0
            Mock Write-Warn {}
            Mock Start-Sleep {}
            $script:landed = { param($remote) $remote.properties.serializedData -ceq 'wanted' }
        }

        It 'retries a PUT after a timeout, keeping the same URL and body, when the read-back finds nothing' {
            Mock Invoke-AzRest {
                if ($Method -eq 'Get') { $script:gets++; throw 'Response status code does not indicate success: 404 (Not Found).' }
                $script:puts.Add(@{ Url = $Url; Body = $Body; Timeout = $TimeoutSeconds })
                if ($script:puts.Count -eq 1) { throw 'The request was canceled due to the configured HttpClient.Timeout of 60 seconds elapsing.' }
                [pscustomobject]@{ id = 'ok' }
            }
            $result = Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' -ReadbackUrl 'https://example.test/wb/1?read' -Landed $script:landed
            $result.id | Should -Be 'ok'
            $script:puts.Count | Should -Be 2
            $script:puts[1].Url | Should -Be $script:puts[0].Url
            $script:puts[1].Body | Should -Be 'payload'
            $script:puts[0].Timeout | Should -Be 300
            $script:gets | Should -Be 1
            Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 15 }
        }

        It 'reads the resource back before replaying and does not write again when the timed-out PUT had landed' {
            Mock Invoke-AzRest {
                if ($Method -eq 'Get') { return [pscustomobject]@{ properties = [pscustomobject]@{ serializedData = 'wanted' } } }
                $script:puts.Add(@{ Url = $Url })
                throw 'The request was canceled due to the configured HttpClient.Timeout of 60 seconds elapsing.'
            }
            $result = Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' -ReadbackUrl 'https://example.test/wb/1?read' -Landed $script:landed
            $result.properties.serializedData | Should -Be 'wanted'
            $script:puts.Count | Should -Be 1
        }

        It 'replays when the read-back holds different content' {
            Mock Invoke-AzRest {
                if ($Method -eq 'Get') { return [pscustomobject]@{ properties = [pscustomobject]@{ serializedData = 'older' } } }
                $script:puts.Add(@{ Url = $Url })
                if ($script:puts.Count -eq 1) { throw 'Response status code does not indicate success: 503 (Service Unavailable).' }
                [pscustomobject]@{ id = 'ok' }
            }
            (Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' -ReadbackUrl 'https://example.test/wb/1?read' -Landed $script:landed).id | Should -Be 'ok'
            $script:puts.Count | Should -Be 2
        }

        It 'gives up after three tries on a persistent timeout' {
            Mock Invoke-AzRest {
                if ($Method -eq 'Get') { throw 'Response status code does not indicate success: 404 (Not Found).' }
                $script:puts.Add(@{ Url = $Url })
                throw 'The request was canceled due to the configured HttpClient.Timeout of 60 seconds elapsing.'
            }
            { Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' -ReadbackUrl 'https://example.test/wb/1?read' -Landed $script:landed } |
                Should -Throw '*failed after 3 attempt(s)*HttpClient.Timeout*'
            $script:puts.Count | Should -Be 3
        }

        It 'does not retry a refusal that will not clear by itself' {
            Mock Invoke-AzRest { $script:puts.Add(@{ Url = $Url }); throw 'Response status code does not indicate success: 403 (Forbidden).' }
            { Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' -ReadbackUrl 'https://example.test/wb/1?read' -Landed $script:landed } | Should -Throw '*403*'
            $script:puts.Count | Should -Be 1
            Should -Invoke Start-Sleep -Times 0
        }

        It 'writes only once when the caller gave no way to read the resource back' {
            Mock Invoke-AzRest { $script:puts.Add(@{ Url = $Url }); throw 'The request was canceled due to the configured HttpClient.Timeout of 60 seconds elapsing.' }
            { Invoke-AzRestWithRetry -Method Put -Url 'https://example.test/wb/1' -Body 'payload' } | Should -Throw
            $script:puts.Count | Should -Be 1
            Should -Invoke Start-Sleep -Times 0
        }

        It 'simply retries a read' {
            Mock Invoke-AzRest {
                $script:gets++
                if ($script:gets -lt 3) { throw 'Response status code does not indicate success: 429 (Too Many Requests).' }
                'body'
            }
            Invoke-AzRestWithRetry -Method Get -Url 'https://example.test/wb/1' | Should -Be 'body'
            $script:gets | Should -Be 3
        }
    }
}

Describe 'Deploy Phase 11 when workbooks cannot be published' {
    BeforeAll {
        $text = Get-Content -LiteralPath $script:DeployPath -Raw
        $ast = [Management.Automation.Language.Parser]::ParseInput($text, [ref]$null, [ref]$null)
        $first = $ast.Find({ param($n) $n -is [Management.Automation.Language.AssignmentStatementAst] -and $n.Left.Extent.Text -eq '$workbookSet' }, $true)
        $last = @($ast.FindAll({ param($n) $n -is [Management.Automation.Language.IfStatementAst] -and $n.Clauses[0].Item1.Extent.Text -eq '$unpublishedWorkbooks.Count' }, $true)) |
            Sort-Object { $_.Extent.StartOffset } | Select-Object -First 1
        if (-not $first -or -not $last) { throw 'Phase 11 could not be located in Deploy-ArcDemo.ps1.' }
        $script:Phase11 = $text.Substring($first.Extent.StartOffset, $last.Extent.EndOffset - $first.Extent.StartOffset)
    }
    BeforeEach {
        $global:WarnLog = [System.Collections.Generic.List[string]]::new()
        $global:PublishLog = [System.Collections.Generic.List[string]]::new()
        $global:PublishFail = @{}
        function global:Write-Warn { param([string]$Message) $global:WarnLog.Add($Message) }
        function global:Publish-Workbook {
            param($FilePath, $DisplayName, $Category)
            $global:PublishLog.Add($DisplayName)
            if ($global:PublishFail.ContainsKey($DisplayName)) { throw $global:PublishFail[$DisplayName] }
            "/subscriptions/x/workbooks/$($global:PublishLog.Count)"
        }
        $repoRoot = 'C:\fixture'
        $workbookTitle = 'Estate Overview'
        $SubscriptionId = '11111111-1111-1111-1111-111111111111'
        $TenantId = '22222222-2222-2222-2222-222222222222'
        $SkinPath = 'C:\private\arc-skin.json'
        $AdminEmail = 'a@example.com'
        $AdminPasswordPath = ''
        $DeployArcOnPrem = $false; $DeployAzureVMs = $false; $DeployContainerApps = $false; $DeployAks = $false
    }
    AfterEach {
        Remove-Item Function:\global:Write-Warn, Function:\global:Publish-Workbook -ErrorAction SilentlyContinue
        Remove-Variable WarnLog, PublishLog, PublishFail -Scope Global -ErrorAction SilentlyContinue
    }

    It 'publishes all six and warns about nothing when Azure answers' {
        . ([scriptblock]::Create($script:Phase11))
        $global:PublishLog.Count | Should -Be 6
        $unpublishedWorkbooks.Count | Should -Be 0
        $global:WarnLog.Count | Should -Be 0
        $wbId | Should -Be '/subscriptions/x/workbooks/1'
    }

    It 'warns, names every unpublished workbook with the rerun command, and carries on in a lean base after a persistent timeout' {
        $global:PublishFail['Estate Overview'] = $script:Timeout
        $thrown = $null
        try { . ([scriptblock]::Create($script:Phase11)) } catch { $thrown = $_ }
        $thrown | Should -BeNullOrEmpty
        $unpublishedWorkbooks.Count | Should -Be 6
        $global:PublishLog.Count | Should -Be 1 -Because 'after a timeout that survived the retries the rest are not tried'
        $global:WarnLog -join "`n" | Should -Match 'LEAN BASE: 6 of 6 workbooks were NOT published'
        $global:WarnLog -join "`n" | Should -Match 'SQL Estate Dashboard'
        $global:WarnLog -join "`n" | Should -Match 'Deploy-ArcDemo\.ps1 -SubscriptionId 11111111-1111-1111-1111-111111111111 -TenantId 22222222-2222-2222-2222-222222222222 -SkinPath "C:\\private\\arc-skin\.json"'
        $wbId | Should -BeNullOrEmpty
    }

    It 'keeps publishing the others in a lean base when one fails for a reason that will not clear by itself' {
        $global:PublishFail["Arc $([char]0x2014) Asset Inventory"] = 'Response status code does not indicate success: 400 (Bad Request).'
        . ([scriptblock]::Create($script:Phase11))
        $global:PublishLog.Count | Should -Be 6
        @($unpublishedWorkbooks) | Should -Be @("Arc $([char]0x2014) Asset Inventory")
    }

    It 'still fails loudly for a full estate' -TestCases @(
        @{ Flag = 'DeployArcOnPrem' }, @{ Flag = 'DeployAzureVMs' }, @{ Flag = 'DeployContainerApps' }, @{ Flag = 'DeployAks' }
    ) {
        param($Flag)
        Set-Variable -Name $Flag -Value $true
        $global:PublishFail['Estate Overview'] = $script:Timeout
        { . ([scriptblock]::Create($script:Phase11)) } | Should -Throw '*HttpClient.Timeout*'
    }
}

Describe 'Lean estate and readiness' {
    It 'ships a lean preset with every workload off, the default prefix, fictional values and a small budget' {
        $path = Join-Path $script:Repo 'config\lean-base.demo-skin.example.json'
        $skin = Get-DemoSkin -Path $path
        foreach ($flag in 'deployArcOnPrem', 'deployAzureVMs', 'deployContainerApps', 'deployAks') { $skin.workloads[$flag] | Should -BeFalse -Because $flag }
        Get-DemoNestedSqlGuestConfig -Skin $skin | Should -BeNullOrEmpty
        Test-DemoLeanEstate -DeployArcOnPrem $skin.workloads.deployArcOnPrem -DeployAzureVMs $skin.workloads.deployAzureVMs `
            -DeployContainerApps $skin.workloads.deployContainerApps -DeployAks $skin.workloads.deployAks | Should -BeTrue
        $skin.azure.namePrefix | Should -Be 'arc-demo'
        $skin.notifications.email | Should -Be 'operator@example.com'
        [int]$skin.cost.monthlyBudgetAmount | Should -BeLessOrEqual 100
        $raw = Get-Content -LiteralPath $path -Raw
        $raw | Should -Not -Match '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'
        $raw | Should -Not -Match "[$([char]0x2014)]"
    }

    It 'is lean only when every workload toggle is off' {
        Test-DemoLeanEstate -DeployArcOnPrem $false -DeployAzureVMs $false -DeployContainerApps $false -DeployAks $false | Should -BeTrue
        Test-DemoLeanEstate -DeployArcOnPrem $false -DeployAzureVMs $false -DeployContainerApps $true -DeployAks $false | Should -BeFalse
    }

    It 'reports missing workbooks as a soft row on a lean estate and a required failure otherwise' {
        InModuleScope Common {
            Mock Invoke-DemoAz {
                param($Arguments)
                if ($Arguments[0] -eq 'resource') { return '[]' }
                if ($Arguments[0] -eq 'group') { return '{"properties":{"provisioningState":"Succeeded"}}' }
                '[]'
            }
            Mock Get-DemoNetworkState { [pscustomobject]@{ NatId = 'nat'; PublicIpId = 'pip'; Nat = @{}; PublicIp = @{}; Subnet = [pscustomobject]@{ id = 's'; natGateway = [pscustomobject]@{ id = 'nat' } }; ConflictMessage = '' } }
            $script:DemoSubscription = '11111111-1111-1111-1111-111111111111'
            $lean = [pscustomobject]@{ Machines = @(); ParkedMachines = @(); AksClusterIds = @(); ContainerAppIds = @(); ArcRg = 'rg-t'; InfraRg = 'rg-t-infra' }
            $row = @(Get-DemoReadinessChecks -Inventory $lean -NamePrefix t -DesiredState Active) | Where-Object id -eq 'workbook'
            $row.required | Should -BeFalse
            $row.status | Should -Be 'fail'
            $row.message | Should -Match 'Workbooks not published'
            $full = [pscustomobject]@{ Machines = @(); ParkedMachines = @(); AksClusterIds = @(); ContainerAppIds = @('/x/ca'); ArcRg = 'rg-t'; InfraRg = 'rg-t-infra' }
            Mock Invoke-DemoAz {
                param($Arguments)
                if ($Arguments[0] -eq 'containerapp') { return '[]' }
                if ($Arguments[0] -eq 'resource') { return '[]' }
                if ($Arguments[0] -eq 'group') { return '{"properties":{"provisioningState":"Succeeded"}}' }
                '[]'
            }
            $row = @(Get-DemoReadinessChecks -Inventory $full -NamePrefix t -DesiredState Active) | Where-Object id -eq 'workbook'
            $row.required | Should -BeTrue
        }
    }
}
