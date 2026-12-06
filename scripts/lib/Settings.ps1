# SWDV 460 - fills in every "auto" setting: home IP, passwords, instance types, availability zone, AMI.

function Get-ExistingStackParameters {
    $json = Invoke-Aws @('cloudformation', 'describe-stacks', '--stack-name', $C.STACK_NAME,
                         '--query', 'Stacks[0].Parameters', '--output', 'json') -AllowFail
    $p = @{}
    if ($json) { foreach ($x in (($json -join "`n") | ConvertFrom-Json)) { $p[$x.ParameterKey] = $x.ParameterValue } }
    return $p
}

function Resolve-Settings {
    $existing = Get-ExistingStackParameters
    $script:StackExists = ($existing.Count -gt 0)

    # Home IP: the address this PC is using right now
    try { $ip = ([string](Invoke-RestMethod -UseBasicParsing -Uri 'https://checkip.amazonaws.com' -TimeoutSec 15)).Trim() } catch { $ip = '' }
    if ($ip -match '^(\d{1,3}\.){3}\d{1,3}$') {
        if ($C.HOME_IP -ne $ip) {
            if ($C.HOME_IP -ne 'auto') { Warn "HOME_IP was $($C.HOME_IP) but this PC is using $ip right now - using $ip" }
            Set-ConfigValue 'HOME_IP' $ip
        }
    } elseif ($C.HOME_IP -eq 'auto') { Fail 'Could not detect your public IP. Put it in HOME_IP in swdv460.config.' }
    Note "Home IP: $($C.HOME_IP)   Instructor IP: $($C.INSTRUCTOR_IP)"
    if ($C.INSTRUCTOR_IP -eq '203.0.113.10') { Warn 'INSTRUCTOR_IP is the sample address 203.0.113.10 - put the real one in swdv460.config before grading' }

    # Passwords: recover them from the running servers, or generate and save new ones for a new stack
    if ($StackExists -and ($C.JENKINS_ADMIN_PASSWORD -notmatch $PwPattern -or $C.NEXUS_ADMIN_PASSWORD -notmatch $PwPattern)) {
        Restore-StackPasswords
    }
    foreach ($k in 'JENKINS_ADMIN_PASSWORD', 'NEXUS_ADMIN_PASSWORD') {
        if ($C[$k] -notmatch $PwPattern) {
            if ($StackExists) { Fail "$k could not be recovered from the servers. Run destroy.bat, then deploy.bat to start fresh." }
            Set-ConfigValue $k (New-Password)
            Note "Generated $k (saved in swdv460.config)"
        }
    }

    # Instance types and AZ: keep what an existing stack uses (changing them would restart or replace servers)
    if ($StackExists) {
        foreach ($pair in @(@('REDHAT_INSTANCE_TYPE', 'RedHatInstanceType'), @('WINDOWS_INSTANCE_TYPE', 'WindowsInstanceType'), @('AVAILABILITY_ZONE', 'AvailabilityZone'))) {
            if ($C[$pair[0]] -eq 'auto' -and $existing[$pair[1]]) { $C[$pair[0]] = $existing[$pair[1]] }
        }
        if ($existing['EnableSsm']) { $C.ENABLE_SSM = $existing['EnableSsm'] }
        $script:RedHatAmi = $existing['RedHatAmiId']
    }
    if ($C.REDHAT_INSTANCE_TYPE -eq 'auto' -or $C.WINDOWS_INSTANCE_TYPE -eq 'auto') {
        $list = Invoke-Aws @('ec2', 'describe-instance-types', '--filters', 'Name=free-tier-eligible,Values=true',
                             '--query', 'InstanceTypes[].InstanceType', '--output', 'text') -AllowFail
        $eligible = @(($list -join ' ') -split '\s+' | Where-Object { $_ })
        if ($null -eq $list) { Note 'This account does not allow listing instance types - starting with t3.micro (stepped down automatically if refused)' }
        elseif ($eligible.Count -eq 0) { Warn 'No free-tier instance types reported for this account - using t3.micro (may cost money)' }
        $pick = {
            param($prefs)
            foreach ($t in $prefs) { if ($eligible -contains $t) { return $t } }
            return 't3.micro'
        }
        if ($C.WINDOWS_INSTANCE_TYPE -eq 'auto') { $C.WINDOWS_INSTANCE_TYPE = & $pick @('m7i-flex.large', 'c7i-flex.large', 't3.small', 't3.micro', 't2.micro') }
        if ($C.REDHAT_INSTANCE_TYPE  -eq 'auto') { $C.REDHAT_INSTANCE_TYPE  = & $pick @('t3.small', 't3.micro', 't2.micro') }
    }
    if (-not $C.AVAILABILITY_ZONE -or $C.AVAILABILITY_ZONE -eq 'auto') {
        $types = @($C.WINDOWS_INSTANCE_TYPE, $C.REDHAT_INSTANCE_TYPE) | Select-Object -Unique
        $rows = Invoke-Aws @('ec2', 'describe-instance-type-offerings', '--location-type', 'availability-zone',
                             '--filters', "Name=instance-type,Values=$($types -join ',')",
                             '--query', 'InstanceTypeOfferings[].[InstanceType,Location]', '--output', 'text') -AllowFail
        $byAz = @{}
        foreach ($r in $rows) {
            $f = $r -split '\s+'
            if ($f.Count -lt 2) { continue }
            if (-not $byAz.ContainsKey($f[1])) { $byAz[$f[1]] = @() }
            $byAz[$f[1]] += $f[0]
        }
        $az = $byAz.Keys | Sort-Object | Where-Object { (@($byAz[$_] | Select-Object -Unique)).Count -ge $types.Count } | Select-Object -First 1
        if (-not $az -and $null -eq $rows) {
            # Lookup blocked: let CloudFormation use the region's first zone
            $az = 'auto'
        } elseif (-not $az) { Fail "No availability zone in $($C.AWS_REGION) offers $($types -join ' and ')." }
        $C.AVAILABILITY_ZONE = $az
    }
    Note "RedHat: $($C.REDHAT_INSTANCE_TYPE)   Windows: $($C.WINDOWS_INSTANCE_TYPE)   Zone: $($C.AVAILABILITY_ZONE)"

    if (-not $script:RedHatAmi) {
        $script:RedHatAmi = (Invoke-Aws @('ec2', 'describe-images', '--owners', '309956199498',
            '--filters', 'Name=name,Values=RHEL-9.*_HVM-*-x86_64-*-Hourly2-GP3', 'Name=architecture,Values=x86_64', 'Name=state,Values=available',
            '--query', 'sort_by(Images,&CreationDate)[-1].ImageId', '--output', 'text')) -join ''
        if ($RedHatAmi -notlike 'ami-*') { Fail "No RHEL 9 AMI found in $($C.AWS_REGION)." }
    }
    Note "RHEL AMI: $RedHatAmi"
}

# For status/proof runs: show what the existing stack uses instead of re-deciding anything
function Import-StackSettings {
    $existing = Get-ExistingStackParameters
    if ($existing.Count -eq 0) { Fail "Stack '$($C.STACK_NAME)' does not exist yet. Run deploy.bat first." }
    $map = @{ REDHAT_INSTANCE_TYPE = 'RedHatInstanceType'; WINDOWS_INSTANCE_TYPE = 'WindowsInstanceType'
              AVAILABILITY_ZONE = 'AvailabilityZone'; HOME_IP = 'HomeIp'; INSTRUCTOR_IP = 'InstructorIp'; ENABLE_SSM = 'EnableSsm' }
    foreach ($k in $map.Keys) { if ($existing[$map[$k]]) { $C[$k] = $existing[$map[$k]] } }
    foreach ($k in 'JENKINS_ADMIN_PASSWORD', 'NEXUS_ADMIN_PASSWORD') {
        if ($C[$k] -notmatch $PwPattern) { Fail "$k is missing from swdv460.config; put the password used for this stack back." }
    }
}

# The passwords are part of the RedHat server's start-up script (and Jenkins' settings file); read them back
function Restore-StackPasswords {
    Info 'Passwords missing from swdv460.config - recovering them from the running servers'
    $text = ''
    $id = Get-StackOutput 'RedHatInstanceId'
    $b64 = (Invoke-Aws @('ec2', 'describe-instance-attribute', '--instance-id', $id, '--attribute', 'userData',
                         '--query', 'UserData.Value', '--output', 'text') -AllowFail) -join ''
    if ($b64 -and $b64 -ne 'None') {
        try { $text = [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($b64)) } catch { $text = '' }
    }
    if ($text -notmatch 'JENKINS_ADMIN_PASSWORD=') {
        if (-not (Test-Path (Get-KeyFile 'redhat'))) { Save-Keys }
        $text = (Invoke-Ssh 'sudo cat /var/lib/jenkins/swdv460.properties' -AllowFail) -join "`n"
    }
    $found = @{}
    if ($text -match "JENKINS_ADMIN_PASSWORD='([^']+)'")   { $found.JENKINS_ADMIN_PASSWORD = $Matches[1] }
    elseif ($text -match '(?m)^jenkins\.admin\.password=(\S+)') { $found.JENKINS_ADMIN_PASSWORD = $Matches[1] }
    if ($text -match "NEXUS_ADMIN_PASSWORD='([^']+)'")     { $found.NEXUS_ADMIN_PASSWORD = $Matches[1] }
    elseif ($text -match '(?m)^nexus\.password=(\S+)')        { $found.NEXUS_ADMIN_PASSWORD = $Matches[1] }
    foreach ($k in $found.Keys) {
        Set-ConfigValue $k $found[$k]
        Note "Recovered $k (saved in swdv460.config)"
    }
}
