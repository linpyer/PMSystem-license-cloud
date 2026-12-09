$modulePath=Join-Path $PSScriptRoot '../../scripts/release/DDREC.Release.psm1'
Import-Module $modulePath -Force

Describe 'production SSH alias and error handling' {
    BeforeEach {
        $script:context=New-DDRECReleaseContext -WorkspaceRoot $TestDrive -Config ([pscustomobject]@{ServerHost='fixture';SshAttempts=3;SshRetrySeconds=0}) -SessionId 'ssh-host-fixture'
    }

    It 'defaults to ivrec and retains explicit config overrides' {
        foreach($name in @('production-config.json','production-config.example.json')) {
            $path=Join-Path $PSScriptRoot "../../scripts/release/$name"
            $config=Import-DDRECReleaseConfig -Path $path -WorkspaceRoot $TestDrive
            $config.ServerHost | Should Be 'ivrec'
            $config.ServerHost='custom-production'
            $temporary=Join-Path $TestDrive $name
            $config | ConvertTo-Json | Set-Content -LiteralPath $temporary -Encoding UTF8
            (Import-DDRECReleaseConfig -Path $temporary -WorkspaceRoot $TestDrive).ServerHost | Should Be 'custom-production'
        }
    }

    It 'stops hostname configuration errors immediately with actionable feedback' {
        $script:calls=0;$message=''
        try {
            Invoke-DDRECSsh -Context $script:context -Command status -NativeInvoker {
                $script:calls++;[pscustomobject]@{ExitCode=255;Output='ssh: Could not resolve hostname fixture: No such host'}
            } | Out-Null
        } catch {$message=$_.Exception.Message}
        $script:calls | Should Be 1
        $message | Should Match 'SSH主机配置无效：fixture'
        $message | Should Match 'SSH别名或服务器地址'
        $message | Should Not Match '远端发布执行器失败'
    }

    It 'does not retry authentication trust or unclassified SSH failures' {
        foreach($failure in @('Permission denied (publickey).','Host key verification failed.','unexpected SSH failure')) {
            $script:calls=0;$message=''
            try {
                Invoke-DDRECSsh -Context $script:context -Command status -NativeInvoker {
                    $script:calls++;[pscustomobject]@{ExitCode=255;Output=$failure}
                } | Out-Null
            } catch {$message=$_.Exception.Message}
            $script:calls | Should Be 1
            $message | Should Not BeNullOrEmpty
        }
    }

    It 'limits retries to recognized temporary transport failures' {
        $script:calls=0;$message=''
        try {
            Invoke-DDRECSsh -Context $script:context -Command status -NativeInvoker {
                $script:calls++;[pscustomobject]@{ExitCode=255;Output='Connection timed out'}
            } | Out-Null
        } catch {$message=$_.Exception.Message}
        $script:calls | Should Be 3
        $message | Should Match 'SSH transport failure'
    }

    It 'returns success after temporary connection recovery' {
        $script:calls=0
        $result=Invoke-DDRECSsh -Context $script:context -Command status -NativeInvoker {
            $script:calls++
            if($script:calls -eq 1){return [pscustomobject]@{ExitCode=255;Output='Connection reset by peer'}}
            return [pscustomobject]@{ExitCode=0;Output='healthy'}
        }
        $script:calls | Should Be 2
        $result.Output | Should Be 'healthy'
    }

    It 'keeps remote command failures separate and does not retry them' {
        $script:calls=0;$message=''
        try {
            Invoke-DDRECSsh -Context $script:context -Command status -NativeInvoker {
                $script:calls++;[pscustomobject]@{ExitCode=50;Output='remote executor failure'}
            } | Out-Null
        } catch {$message=$_.Exception.Message}
        $script:calls | Should Be 1
        $message | Should Match 'RemoteExitCode=50'
    }

    It 'returns UNKNOWN without claiming a service outage when initial SSH fails' {
        $overview=Get-DDRECMenuProductionOverview -Context $script:context -NativeInvoker {
            [pscustomobject]@{ExitCode=255;Output='Could not resolve hostname fixture'}
        }
        $overview.Api | Should Be 'UNKNOWN'
        $overview.Release | Should Be 'UNKNOWN'
        $overview.CheckedAt | Should Be $null
    }

    It 'clears stale menu status after a failed status task' {
        $child=Join-Path $TestDrive 'unknown-status.ps1'
        Set-Content -LiteralPath $child -Value "Write-Output 'Production API: UNKNOWN'; Write-Output 'Production Release: UNKNOWN'; exit 10" -Encoding UTF8
        $cache=[pscustomobject]@{ProductionApi='ok';ProductionRelease='old';LastProductionCheck=[DateTimeOffset]::Now}
        $code=0
        Invoke-DDRECConsoleTask -PwshPath (Join-Path $PSHOME 'pwsh.exe') -Arguments @('-NoProfile','-File',$child) -ExitCode ([ref]$code) -MenuCache $cache
        $code | Should Be 10
        $cache.ProductionApi | Should Be 'UNKNOWN'
        $cache.ProductionRelease | Should Be 'UNKNOWN'
        $cache.LastProductionCheck | Should Be $null
    }

    It 'uses one ServerHost configuration for all menu SSH and SCP routes' {
        $source=Get-Content -LiteralPath $modulePath -Raw
        $entry=Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../scripts/release/release-all.ps1') -Raw
        ($entry.Contains("'-ConfigPath'," + '$ConfigPath')) | Should Be $true
        $source | Should Not Match 'pmsystem-prod'
        $source | Should Match 'Context.Config.ServerHost'
        $expected=@('Standard','LicenseProduction','BothClients','Cloud','CloudStandard','CloudBoth','DryRun','Status','Resume')
        for($number=1;$number -le 9;$number++){
            (Get-DDRECMainMenuAction -InputText ([string]$number)) | Should Be $expected[$number-1]
        }
        foreach($line in ($source -split "`n" | Where-Object {$_ -match 'Invoke-DDRECNative (ssh|scp) '})) {
            ($line.Contains('Context.Config.ServerHost') -or $line.Contains('$destination')) | Should Be $true
        }
    }
}
