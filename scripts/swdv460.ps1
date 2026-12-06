<#
  SWDV 460 - fully automated build of the whole assignment (Windows PowerShell 5.1 or 7).
  Started from deploy.bat / status.bat / proof.bat / destroy.bat in the repo root.

    deploy   everything: tools, sign-ins, push to GitHub, AWS stack, keys, webhook,
             wait for both servers, Nexus EULA, ACCESS-INFO.md, and all proof + screenshots
    status   refresh server status and ACCESS-INFO.md
    proof    collect proof and screenshots again
    destroy  delete the whole AWS stack and the webhook (stops all charges)

  You are only asked to: approve one Windows administrator prompt (first run), sign in to AWS
  and GitHub in the browser (first run), and type "yes" to the Nexus license.
#>
param([ValidateSet('deploy', 'status', 'proof', 'destroy')] [string] $Command = 'deploy')

. (Join-Path $PSScriptRoot 'lib\Common.ps1')
. (Join-Path $PSScriptRoot 'lib\Prereqs.ps1')
. (Join-Path $PSScriptRoot 'lib\Settings.ps1')
. (Join-Path $PSScriptRoot 'lib\GitHub.ps1')
. (Join-Path $PSScriptRoot 'lib\Servers.ps1')
. (Join-Path $PSScriptRoot 'lib\Proof.ps1')

$script:C = Read-Config
$script:StartTime = Get-Date

function Invoke-StackDeploy {
    $stack = $C.STACK_NAME
    $status = (Invoke-Aws @('cloudformation', 'describe-stacks', '--stack-name', $stack,
                            '--query', 'Stacks[0].StackStatus', '--output', 'text') -AllowFail) -join ''
    if ($status -eq 'ROLLBACK_COMPLETE') {
        Warn "Stack $stack failed on an earlier first attempt - deleting it before trying again"
        $null = Invoke-Aws @('cloudformation', 'delete-stack', '--stack-name', $stack)
        $null = Invoke-Aws @('cloudformation', 'wait', 'stack-delete-complete', '--stack-name', $stack)
        $script:StackExists = $false
    }
    Info "Creating/updating AWS CloudFormation stack '$stack' (about 5 minutes)"
    & aws cloudformation deploy --region $C.AWS_REGION --stack-name $stack --template-file $Template `
        --capabilities CAPABILITY_IAM --no-fail-on-empty-changeset --parameter-overrides `
        "HomeIp=$($C.HOME_IP)" "InstructorIp=$($C.INSTRUCTOR_IP)" `
        "GitHubOwner=$($C.GITHUB_OWNER)" "GitHubRepo=$($C.GITHUB_REPO)" "GitHubBranch=$($C.GITHUB_BRANCH)" `
        "RedHatAmiId=$RedHatAmi" "AvailabilityZone=$($C.AVAILABILITY_ZONE)" `
        "RedHatInstanceType=$($C.REDHAT_INSTANCE_TYPE)" "WindowsInstanceType=$($C.WINDOWS_INSTANCE_TYPE)" `
        "JenkinsAdminPassword=$($C.JENKINS_ADMIN_PASSWORD)" "NexusAdminPassword=$($C.NEXUS_ADMIN_PASSWORD)" `
        "AcceptNexusEula=false" "StudentName=$($C.STUDENT_NAME)" "InstructorName=$($C.INSTRUCTOR_NAME)"
    if ($LASTEXITCODE -ne 0) {
        Write-Host ''
        & aws cloudformation describe-stack-events --region $C.AWS_REGION --stack-name $stack --max-items 40 `
            --query 'StackEvents[?contains(ResourceStatus, `FAILED`)].[LogicalResourceId,ResourceStatusReason]' --output table
        Fail 'The AWS stack could not be created/updated. The reasons are listed above.'
    }
    $script:StackOutputs = $null   # re-read outputs
}

function Write-AccessInfo([string] $WindowsPassword) {
    $o = { param($k) Get-StackOutput $k }
    $jenkins = & $o 'JenkinsUrl'; $nexus = & $o 'NexusUrl'
    $winPw = if ($WindowsPassword) { $WindowsPassword } else { 'not available yet - run status.bat' }
    $jStat = Get-HttpCode "${jenkins}login"; $nStat = Get-HttpCode $nexus
    $upper = $C.STUDENT_NAME.ToUpper()
    $text = @"
# SWDV 460 - access information ($(Get-Date))

> Contains passwords. Not pushed to GitHub (.gitignore). Share it privately with the instructor.

| Item | Value |
|---|---|
| AWS region / zone / stack | $($C.AWS_REGION) / $($C.AVAILABILITY_ZONE) / $($C.STACK_NAME) |
| VPC / public subnet / private subnet | $(& $o 'VpcId') / $(& $o 'PublicSubnetId') / $(& $o 'PrivateSubnetId') |
| Public route table / security group | $(& $o 'PublicRouteTableId') / $(& $o 'SecurityGroupId') |
| Allowed source IPs | home $($C.HOME_IP), instructor $($C.INSTRUCTOR_IP) |

## RedHat ($($C.REDHAT_INSTANCE_TYPE)) - gcc + Jenkins
- Public IP: **$(& $o 'RedHatPublicIp')**  (instance $(& $o 'RedHatInstanceId'))
- SSH: ``ssh -i keys/$($C.STACK_NAME)-redhat-key.pem ec2-user@$(& $o 'RedHatPublicIp')``  then ``./verify-gcc.sh``

## Windows Server 2016 ($($C.WINDOWS_INSTANCE_TYPE), 60 GB) - Cygwin gcc + Nexus
- Public IP: **$(& $o 'WindowsPublicIp')**   Private IP: $(& $o 'WindowsPrivateIp')
- RDP: ``mstsc /v:$(& $o 'WindowsPublicIp')``   user **Administrator**   password **$winPw**

## Jenkins
- URL: **$jenkins**   user **admin**   password **$($C.JENKINS_ADMIN_PASSWORD)**   (HTTP $jStat at last check)
- Jobs: "SWDV 460 Manual - $upper", "SWDV 460 Automated - $upper"
- GitHub webhook: $(& $o 'GitHubWebhookUrl')

## Nexus Repository
- URL: **$nexus**   user **admin**   password **$($C.NEXUS_ADMIN_PASSWORD)**   (HTTP $nStat at last check)
- Build output: ${nexus}#browse/browse:swdv460-raw

## GitHub
- https://github.com/$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)

## Files on this PC
- Key pairs: keys\$($C.STACK_NAME)-redhat-key.pem, keys\$($C.STACK_NAME)-windows-key.pem
- Proof and screenshots: proof\ (see proof\README.md)
"@
    Set-Content -Path $AccessFile -Value $text -Encoding UTF8
    Note "Wrote ACCESS-INFO.md  (Jenkins HTTP $jStat, Nexus HTTP $nStat)"
}

function Wait-WindowsPassword([int] $Minutes = 20) {
    for ($i = 0; $i -lt $Minutes * 2; $i++) {
        $pw = Get-WindowsPassword
        if ($pw) { return $pw }
        Start-Sleep -Seconds 30
    }
    return $null
}

switch ($Command) {
    'deploy' {
        Install-Prerequisites
        Connect-Aws
        Connect-GitHub
        Publish-KitToGitHub
        Info 'Working out settings'
        Resolve-Settings
        Invoke-StackDeploy
        Save-Keys
        Open-JenkinsToGitHub
        Set-GitHubWebhook (Get-StackOutput 'GitHubWebhookUrl')
        Wait-ForSetup
        $winPw = Wait-WindowsPassword
        Confirm-NexusEula
        Write-AccessInfo $winPw
        Invoke-ProofRun $winPw
        Write-AccessInfo $winPw
        Write-Host ''
        Info "All done in $(Format-Elapsed $StartTime) (mm:ss)."
        Note 'ACCESS-INFO.md has every link and password; proof\ has the screenshots and outputs for grading.'
        if ($C.INSTRUCTOR_IP -eq '203.0.113.10') { Warn 'Put the instructor''s real IP in swdv460.config and run deploy.bat again before grading.' }
        Start-Process explorer.exe $ProofDir
    }
    'status' {
        Install-Prerequisites; Connect-Aws
        Import-StackSettings
        Wait-ForSetup -Once
        Write-AccessInfo (Get-WindowsPassword)
    }
    'proof' {
        Install-Prerequisites; Connect-Aws; Connect-GitHub
        Publish-KitToGitHub
        Import-StackSettings
        Set-GitHubWebhook (Get-StackOutput 'GitHubWebhookUrl')
        $winPw = Get-WindowsPassword
        Confirm-NexusEula
        Invoke-ProofRun $winPw
        Write-AccessInfo $winPw
        Start-Process explorer.exe $ProofDir
    }
    'destroy' {
        $ok = Read-Host "Delete AWS stack '$($C.STACK_NAME)' and everything in it? Type yes"
        if ($ok -ne 'yes') { Write-Host 'Cancelled.'; exit 0 }
        Install-Prerequisites; Connect-Aws
        if (Get-Command gh -ErrorAction SilentlyContinue) { Remove-GitHubWebhooks }
        $null = Invoke-Aws @('cloudformation', 'delete-stack', '--stack-name', $C.STACK_NAME)
        Info 'Deleting the AWS stack (about 5-10 minutes)'
        $null = Invoke-Aws @('cloudformation', 'wait', 'stack-delete-complete', '--stack-name', $C.STACK_NAME)
        Remove-Item (Join-Path $KeysDir "$($C.STACK_NAME)-*-key.pem"), (Join-Path $KeysDir 'known_hosts') -Force -ErrorAction SilentlyContinue
        Info 'Stack deleted. Nothing is left running in AWS.'
    }
}
