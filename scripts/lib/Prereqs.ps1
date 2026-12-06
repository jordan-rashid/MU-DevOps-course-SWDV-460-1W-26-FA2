# SWDV 460 - makes sure the AWS CLI, Git and GitHub CLI are installed and signed in.

function Get-AwsCliVersion {
    if (-not (Get-Command aws -ErrorAction SilentlyContinue)) { return $null }
    $v = (Invoke-Native 'aws' @('--version') -AllowFail) -join ' '
    if ($v -match 'aws-cli/(\d+)\.(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2]).$($Matches[3])" }
    return $null
}

function Install-Prerequisites {
    Update-SessionPath
    $need = @()
    $awsVersion = Get-AwsCliVersion
    if (-not $awsVersion -or $awsVersion -lt [version]'2.32.0') { $need += 'aws' }   # 2.32 adds "aws login"
    if (-not (Get-Command git -ErrorAction SilentlyContinue)) { $need += 'git' }
    if (-not (Get-Command gh  -ErrorAction SilentlyContinue)) { $need += 'gh' }
    if ($need.Count -eq 0) { Note 'AWS CLI, Git and GitHub CLI are installed'; return }

    Info "Installing: $($need -join ', ')  (approve the Windows administrator prompt)"
    $log = Join-Path $env:TEMP 'swdv460-install-tools.log'
    $installer = Join-Path $LibDir 'install-tools.ps1'
    try {
        $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru -ArgumentList @(
            '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$installer`"",
            '-Tools', ($need -join ','), '-LogFile', "`"$log`"")
    } catch {
        Fail 'The administrator prompt was declined. Run deploy.bat again and choose Yes.'
    }
    if ($p.ExitCode -ne 0) { Fail "Installing tools failed. See $log" }
    Update-SessionPath
    foreach ($t in $need) {
        if (-not (Get-Command $t -ErrorAction SilentlyContinue)) { Fail "$t is still not available after installing. See $log" }
    }
    Note 'Tools installed'
}

function Connect-Aws {
    $null = Invoke-Native 'aws' @('configure', 'set', 'region', $C.AWS_REGION)
    $id = Invoke-Aws @('sts', 'get-caller-identity', '--query', 'Arn', '--output', 'text') -AllowFail
    if (-not $id) {
        Info 'Signing in to AWS - a browser window opens; sign in with your AWS console account'
        & aws login --region $C.AWS_REGION
        $id = Invoke-Aws @('sts', 'get-caller-identity', '--query', 'Arn', '--output', 'text') -AllowFail
        if (-not $id) { Fail "AWS sign-in did not complete. Run 'aws login' in a Command Prompt, then deploy.bat again." }
    }
    Note "AWS: $($id -join '')"
    Select-AllowedRegion
}

# Organization-managed accounts often allow only one region. Make sure AWS_REGION is one of them.
function Select-AllowedRegion {
    $probe = { param($r) Invoke-Native 'aws' @('ec2', 'describe-images', '--owners', 'self', '--region', $r,
                                              '--query', 'Images[0].ImageId', '--output', 'text') -AllowFail }
    if ($null -ne (& $probe $C.AWS_REGION)) { Note "Region: $($C.AWS_REGION)"; return }
    $first = $script:LastNativeError
    Warn "Region $($C.AWS_REGION) is not usable with this account - looking for one that is"
    foreach ($r in @('us-east-2', 'us-east-1', 'us-west-2', 'us-west-1', 'ca-central-1', 'eu-west-1')) {
        if ($r -eq $C.AWS_REGION) { continue }
        if ($null -ne (& $probe $r)) {
            Set-ConfigValue 'AWS_REGION' $r
            $null = Invoke-Native 'aws' @('configure', 'set', 'region', $r)
            Note "Using region $r (saved in swdv460.config)"
            return
        }
    }
    Fail "No usable AWS region found. Put your account's region in AWS_REGION in swdv460.config.`n$first"
}

function Connect-GitHub {
    $status = Invoke-Native 'gh' @('auth', 'status', '--hostname', 'github.com') -AllowFail
    if ($null -eq $status) {
        Info 'Signing in to GitHub - copy the one-time code shown below into the browser window that opens'
        & gh auth login --hostname github.com --git-protocol https --web --scopes 'admin:repo_hook,repo'
        if ($LASTEXITCODE -ne 0) { Fail 'GitHub sign-in did not complete. Run deploy.bat again.' }
    }
    # Webhooks need the admin:repo_hook scope
    $headers = (Invoke-Native 'gh' @('api', '-i', 'user')) -join "`n"
    if ($headers -notmatch '(?im)^x-oauth-scopes:.*admin:repo_hook') {
        Info 'Allowing the GitHub CLI to manage webhooks (approve in the browser)'
        & gh auth refresh --hostname github.com --scopes 'admin:repo_hook'
    }
    $null = Invoke-Native 'gh' @('auth', 'setup-git', '--hostname', 'github.com')
    $script:GitHubLogin = ((Invoke-Native 'gh' @('api', 'user')) -join "`n" | ConvertFrom-Json).login
    Note "GitHub: signed in as $GitHubLogin"
}
