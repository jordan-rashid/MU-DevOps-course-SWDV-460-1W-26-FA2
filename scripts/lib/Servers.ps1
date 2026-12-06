# SWDV 460 - talks to the two servers: keys, SSH, Systems Manager, setup progress, Nexus EULA.

function Get-KeyFile([string] $Kind) { Join-Path $KeysDir "$($C.STACK_NAME)-$Kind-key.pem" }

function Save-Keys {
    New-Item -ItemType Directory -Force -Path $KeysDir | Out-Null
    foreach ($kind in 'redhat', 'windows') {
        $id   = if ($kind -eq 'redhat') { Get-StackOutput 'RedHatKeyPairId' } else { Get-StackOutput 'WindowsKeyPairId' }
        $file = Get-KeyFile $kind
        if (-not (Test-Path $file)) {
            $pem = (Invoke-Aws @('ssm', 'get-parameter', '--name', "/ec2/keypair/$id", '--with-decryption',
                    '--query', 'Parameter.Value', '--output', 'text')) -join "`n"
            [IO.File]::WriteAllText($file, $pem + "`n", (New-Object Text.ASCIIEncoding))
            $null = & icacls.exe $file /inheritance:r /grant:r "$($env:USERNAME):R"   # OpenSSH refuses shared keys
            Note "Saved key pair: $file"
        }
    }
}

function Open-JenkinsToGitHub {
    $sg = Get-StackOutput 'SecurityGroupId'
    $cidrs = (Invoke-RestMethod -UseBasicParsing -Uri 'https://api.github.com/meta').hooks | Where-Object { $_ -notmatch ':' }
    $added = 0
    foreach ($cidr in $cidrs) {
        $r = Invoke-Aws @('ec2', 'authorize-security-group-ingress', '--group-id', $sg, '--protocol', 'tcp',
                          '--port', '8080', '--cidr', $cidr) -AllowFail
        if ($null -ne $r) { $added++ }
    }
    Note "GitHub webhook servers allowed to reach Jenkins ($added new rule(s))"
}

function Get-WindowsPassword {
    $pw = (Invoke-Aws @('ec2', 'get-password-data', '--instance-id', (Get-StackOutput 'WindowsInstanceId'),
                        '--priv-launch-key', (Get-KeyFile 'windows'), '--query', 'PasswordData', '--output', 'text') -AllowFail) -join ''
    if ($pw -and $pw -ne 'None') { return $pw }
    return $null
}

function Get-SshExe {
    $cmd = Get-Command ssh.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $git = Join-Path $env:ProgramFiles 'Git\usr\bin\ssh.exe'
    if (Test-Path $git) { return $git }
    Fail 'No ssh.exe found (Windows OpenSSH client or Git for Windows).'
}

# Remote command must not contain double quotes (PowerShell 5.1 passes them to ssh.exe badly)
function Invoke-Ssh([string] $Command, [switch] $AllowFail) {
    Invoke-Native (Get-SshExe) @('-i', (Get-KeyFile 'redhat'), '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=10',
        '-o', 'StrictHostKeyChecking=accept-new', '-o', "UserKnownHostsFile=$(Join-Path $KeysDir 'known_hosts')",
        "ec2-user@$(Get-StackOutput 'RedHatPublicIp')", $Command) -AllowFail:$AllowFail
}

function Test-SsmOnline([string] $InstanceId) {
    $s = (Invoke-Aws @('ssm', 'describe-instance-information', '--filters', "Key=InstanceIds,Values=$InstanceId",
                       '--query', 'InstanceInformationList[0].PingStatus', '--output', 'text') -AllowFail) -join ''
    return ($s -eq 'Online')
}

# Runs PowerShell on the Windows server through Systems Manager; returns the invocation (or the command id with -NoWait)
function Invoke-SsmPowerShell([string] $InstanceId, [string[]] $Commands, [int] $TimeoutSec = 300, [switch] $NoWait) {
    $file = Join-Path $env:TEMP "swdv460-ssm-$([guid]::NewGuid().ToString('N')).json"
    $doc = @{ InstanceIds = @($InstanceId); DocumentName = 'AWS-RunPowerShellScript'
              Parameters = @{ commands = $Commands; executionTimeout = @("$TimeoutSec") } }
    [IO.File]::WriteAllText($file, ($doc | ConvertTo-Json -Depth 6), (New-Object Text.UTF8Encoding($false)))
    $cmdId = (Invoke-Aws @('ssm', 'send-command', '--cli-input-json', "file://$file", '--query', 'Command.CommandId', '--output', 'text') -AllowFail) -join ''
    Remove-Item $file -ErrorAction SilentlyContinue
    if (-not $cmdId) { return $null }
    if ($NoWait) { return $cmdId }
    $deadline = (Get-Date).AddSeconds($TimeoutSec + 60)
    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Seconds 3
        $json = Invoke-Aws @('ssm', 'get-command-invocation', '--command-id', $cmdId, '--instance-id', $InstanceId, '--output', 'json') -AllowFail
        if (-not $json) { continue }
        $inv = ($json -join "`n") | ConvertFrom-Json
        if ($inv.Status -in 'Pending', 'InProgress', 'Delayed') { continue }
        return $inv
    }
    return $null
}

function Start-WindowsSetupAgain([string] $InstanceId) {
    # Fetch the newest setup script first (pinned to the pushed commit, so no stale cache), then run it
    $ref = $C.GITHUB_BRANCH
    if ($script:WorkTree) {
        $sha = (Invoke-Native 'git' @('-C', $WorkTree, 'rev-parse', 'HEAD') -AllowFail) -join ''
        if ($sha -match '^[0-9a-f]{40}$') { $ref = $sha }
    }
    $url = "https://raw.githubusercontent.com/$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)/$ref/infra/windows/setup-windows.ps1"
    $null = Invoke-SsmPowerShell $InstanceId @(
        '[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12',
        "Invoke-WebRequest -UseBasicParsing -Uri '$url' -OutFile C:\swdv460\setup-windows.ps1",
        "& C:\swdv460\setup-windows.ps1 -NexusAdminPassword '$($C.NEXUS_ADMIN_PASSWORD)'") 7200 -NoWait
}

function Wait-ForSetup([int] $MaxMinutes = 100, [switch] $Once) {
    if ($Once) { Info 'Server setup status' } else { Info 'Waiting for both servers to finish installing (RedHat ~10 min, Windows 20-45 min)' }
    $winId = Get-StackOutput 'WindowsInstanceId'
    $start = Get-Date
    $rh = 'STARTING'; $rhLine = ''; $rhRetried = $false
    $win = 'STARTING'; $winLine = ''; $winRetried = $false; $lastWin = [datetime]::MinValue
    while ($true) {
        if ($rh -ne 'DONE') {
            $out = @(Invoke-Ssh 'cat /var/lib/swdv460-status 2>/dev/null; sudo tail -n 1 /var/log/swdv460-setup.log 2>/dev/null' -AllowFail)
            if ($out.Count -gt 0 -and $out[0]) {
                $rh = $out[0].Trim(); $rhLine = if ($out.Count -gt 1) { $out[-1] } else { '' }
            }
            if ($rh -eq 'FAILED' -and -not $Once) {
                $tail = (Invoke-Ssh 'sudo tail -n 25 /var/log/swdv460-setup.log' -AllowFail) -join "`n"
                if ($rhRetried) { Fail "RedHat setup failed twice. Last log lines:`n$tail" }
                Warn "RedHat setup failed - running it again automatically. Last log lines:`n$tail"
                $null = Invoke-Ssh 'sudo /usr/local/sbin/swdv460-rerun' -AllowFail
                $rhRetried = $true; $rh = 'RUNNING'
            }
        }
        if ($win -ne 'DONE' -and ((Get-Date) - $lastWin).TotalSeconds -ge 55 -and $C.ENABLE_SSM -ne 'true') {
            # No Systems Manager on this account: judge progress from Nexus itself
            $lastWin = Get-Date
            $nexus = Get-StackOutput 'NexusUrl'
            if ((Get-HttpCode "${nexus}service/rest/v1/status") -ne 200) {
                $win = 'RUNNING'; $winLine = 'installing Cygwin and Nexus (Nexus not answering yet)'
            } else {
                try {
                    $null = Invoke-Http -Uri "${nexus}service/rest/v1/repositories/swdv460-raw" -Headers (Get-BasicAuthHeader 'admin' $C.NEXUS_ADMIN_PASSWORD)
                    $win = 'DONE'; $winLine = 'Nexus configured'
                } catch { $win = 'RUNNING'; $winLine = 'Nexus started, being configured' }
            }
        }
        if ($win -ne 'DONE' -and ((Get-Date) - $lastWin).TotalSeconds -ge 55 -and $C.ENABLE_SSM -eq 'true') {
            $lastWin = Get-Date
            if (Test-SsmOnline $winId) {
                $inv = Invoke-SsmPowerShell $winId @(
                    'if (Test-Path C:\swdv460\status.txt) { Get-Content C:\swdv460\status.txt } else { "STARTING" }',
                    'Get-Content C:\swdv460\setup-windows.log -Tail 60 -ErrorAction SilentlyContinue | Where-Object { $_ -like "==== *" } | Select-Object -Last 1') 120
                if ($inv -and $inv.StandardOutputContent) {
                    $lines = @($inv.StandardOutputContent -split "`r?`n" | Where-Object { $_ })
                    $win = $lines[0].Trim(); $winLine = if ($lines.Count -gt 1) { $lines[-1] } else { '' }
                }
                if ($win -like 'FAILED*' -and -not $Once) {
                    $tailInv = Invoke-SsmPowerShell $winId @('Get-Content C:\swdv460\setup-windows.log -Tail 30') 120
                    $tail = if ($tailInv) { $tailInv.StandardOutputContent } else { '' }
                    if ($winRetried) { Fail "Windows setup failed twice ($win). Last log lines:`n$tail" }
                    Warn "Windows setup failed ($win) - running it again automatically."
                    Start-WindowsSetupAgain $winId
                    $winRetried = $true; $win = 'RUNNING'
                }
            } else { $winLine = 'booting (waiting for Systems Manager agent)' }
        }
        $short = { param($s) if ($s.Length -gt 55) { $s.Substring(0, 55) + '...' } else { $s } }
        Write-Host ("    [{0}] RedHat: {1,-8} {2}" -f (Format-Elapsed $start), $rh, (& $short ($rhLine -replace '^==== \[swdv460\] ', '')))
        Write-Host ("            Windows: {0,-8} {1}" -f $win, (& $short ($winLine -replace '^==== \[swdv460\] ', '')))
        if ($rh -eq 'DONE' -and $win -eq 'DONE') { Note 'Both servers are ready'; return }
        if ($Once) { return }
        if (((Get-Date) - $start).TotalMinutes -gt $MaxMinutes) { Fail "Setup is still not finished after $MaxMinutes minutes. Run status.bat later to check again." }
        Start-Sleep -Seconds 30
    }
}

function Confirm-NexusEula {
    $nexus = Get-StackOutput 'NexusUrl'
    $h = Get-BasicAuthHeader 'admin' $C.NEXUS_ADMIN_PASSWORD
    try { $eula = Invoke-Http -Uri "${nexus}service/rest/v1/system/eula" -Headers $h }
    catch { Warn "Could not read the Nexus EULA status: $($_.Exception.Message)"; return }
    if ($eula.accepted) { Note 'Nexus EULA already accepted'; return }
    if ($C.ACCEPT_NEXUS_EULA -ne 'true') {
        Write-Host ''
        Write-Host '    Nexus Repository Community Edition needs its license (EULA) accepted before it stores files:' -ForegroundColor Yellow
        Write-Host "    $($eula.disclaimer)"
        $a = Read-Host '    Type yes to accept it'
        if ($a -ne 'yes') { Warn 'EULA not accepted - the Nexus upload step of the automated job will fail until you accept it in Nexus.'; return }
        Set-ConfigValue 'ACCEPT_NEXUS_EULA' 'true'
    }
    $eula.accepted = $true
    $null = Invoke-Http -Method POST -Uri "${nexus}service/rest/v1/system/eula" -Headers $h -Body ($eula | ConvertTo-Json -Compress)
    Note 'Nexus EULA accepted'
}
