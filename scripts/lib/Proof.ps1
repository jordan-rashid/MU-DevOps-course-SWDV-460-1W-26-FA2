# SWDV 460 - collects proof for every assignment part into .\proof\
#   * text output from the real servers (gcc, app, Jenkins builds, webhook, Nexus, AWS resources)
#   * real screenshots: an SSH console window, a Remote Desktop window, and Jenkins/Nexus pages
#     loaded in a headless Microsoft Edge that signs in for you

# ------------------------------------------------------------------ window screenshots
function Initialize-ScreenTools {
    if (-not ('SwdvWin2' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class SwdvWin2 {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT rect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowText(IntPtr hWnd, System.Text.StringBuilder text, int max);
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
    // First visible top-level window whose title contains the text (console, Windows Terminal, any app)
    public static IntPtr FindWindowByTitle(string part) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate(IntPtr h, IntPtr l) {
            if (!IsWindowVisible(h)) return true;
            var sb = new System.Text.StringBuilder(512);
            GetWindowText(h, sb, 512);
            if (sb.ToString().IndexOf(part, StringComparison.OrdinalIgnoreCase) >= 0) { found = h; return false; }
            return true;
        }, IntPtr.Zero);
        return found;
    }
}
'@
    }
    Add-Type -AssemblyName System.Drawing
    $null = [SwdvWin2]::SetProcessDPIAware()
}

function Wait-WindowHandle([System.Diagnostics.Process] $Process, [int] $Seconds = 60) {
    for ($i = 0; $i -lt $Seconds; $i++) {
        $Process.Refresh()
        if ($Process.HasExited) { return [IntPtr]::Zero }
        if ($Process.MainWindowHandle -ne [IntPtr]::Zero) { return $Process.MainWindowHandle }
        Start-Sleep -Seconds 1
    }
    return [IntPtr]::Zero
}

function Save-WindowScreenshot([IntPtr] $Handle, [string] $Path) {
    if ($Handle -eq [IntPtr]::Zero) { return $false }
    $null = [SwdvWin2]::ShowWindow($Handle, 9)        # restore if minimized
    $null = [SwdvWin2]::BringWindowToTop($Handle)
    $null = [SwdvWin2]::SetForegroundWindow($Handle)
    Start-Sleep -Seconds 2
    $r = New-Object SwdvWin2+RECT
    $null = [SwdvWin2]::GetWindowRect($Handle, [ref] $r)
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    if ($w -le 0 -or $h -le 0) { return $false }
    $bmp = New-Object Drawing.Bitmap $w, $h
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($r.Left, $r.Top, 0, 0, $bmp.Size)
    $bmp.Save($Path, [Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    return $true
}

# ------------------------------------------------------------------ headless Edge (DevTools protocol)
function Write-BrowserLog([string] $Message) {
    Add-Content -Path (Join-Path $ProofDir 'browser-debug.log') -Value "$(Get-Date -Format 'HH:mm:ss') $Message"
}

function Start-Browser {
    $edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") |
            Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $edge) { Warn 'Microsoft Edge not found - skipping browser screenshots'; return $false }
    $port = Get-Random -Minimum 9300 -Maximum 9400
    $dir = Join-Path $env:TEMP 'swdv460-edge'
    Remove-Item $dir -Recurse -Force -ErrorAction SilentlyContinue
    $proc = Start-Process -FilePath $edge -PassThru -ArgumentList @('--headless=new', '--disable-gpu', '--no-first-run',
        '--no-default-browser-check', '--hide-scrollbars', '--remote-allow-origins=*', "--remote-debugging-port=$port", "--user-data-dir=`"$dir`"",
        '--window-size=1440,960', 'about:blank')
    $page = $null
    for ($i = 0; $i -lt 30 -and -not $page; $i++) {
        try {
            $targets = Invoke-RestMethod -UseBasicParsing -Uri "http://127.0.0.1:$port/json/list"
            $page = $null
            foreach ($t in $targets) { if (-not $page -and $t.type -eq 'page' -and $t.webSocketDebuggerUrl) { $page = $t } }
        } catch { }
        if (-not $page) { Start-Sleep -Seconds 1 }
    }
    Write-BrowserLog "Edge: $edge  port $port  page: $(if ($page) { $page.webSocketDebuggerUrl } else { 'none' })"
    if (-not $page) { Warn 'Headless Edge did not start - skipping browser screenshots'; return $false }
    $ws = New-Object System.Net.WebSockets.ClientWebSocket
    $ws.ConnectAsync([uri] ([string] $page.webSocketDebuggerUrl), [Threading.CancellationToken]::None).GetAwaiter().GetResult()
    Write-BrowserLog "WebSocket state: $($ws.State)"
    $script:Cdp = @{ Proc = $proc; Ws = $ws; Id = 0 }
    return $true
}

function Invoke-Cdp([string] $Method, [hashtable] $Params = @{}, [switch] $Raw) {
    $Cdp.Id = $Cdp.Id + 1
    $id = $Cdp.Id
    $json = @{ id = $id; method = $Method; params = $Params } | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    $cts = New-Object Threading.CancellationTokenSource 90000
    $Cdp.Ws.SendAsync([System.ArraySegment[byte]]::new($bytes), [System.Net.WebSockets.WebSocketMessageType]::Text, $true, $cts.Token).GetAwaiter().GetResult()
    $buffer = New-Object byte[] 1048576
    while ($true) {
        $ms = New-Object IO.MemoryStream
        do {
            $r = $Cdp.Ws.ReceiveAsync([System.ArraySegment[byte]]::new($buffer), $cts.Token).GetAwaiter().GetResult()
            $ms.Write($buffer, 0, $r.Count)
        } while (-not $r.EndOfMessage)
        $text = [Text.Encoding]::UTF8.GetString($ms.ToArray())
        if ($text -notmatch ('^\{"id":' + $id + '[,}]')) { continue }   # skip events / other replies
        if ($text -match '^\{"id":\d+,"error"') { Write-BrowserLog "$Method error: $text"; throw "Browser command $Method failed: $text" }
        if ($Raw) { return [string] $text }
        return ($text | ConvertFrom-Json).result
    }
}

function Invoke-PageScript([string] $Js) {
    (Invoke-Cdp 'Runtime.evaluate' @{ expression = $Js; returnByValue = $true; awaitPromise = $true }).result.value
}

function Show-Page([string] $Url, [int] $Settle = 3) {
    Write-BrowserLog "Navigate $Url"
    $null = Invoke-Cdp 'Page.navigate' @{ url = $Url }
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 750
        if ((Invoke-PageScript 'document.readyState') -eq 'complete') { break }
    }
    Start-Sleep -Seconds $Settle
}

function Save-PageScreenshot([string] $Path, [switch] $FullPage) {
    if ($FullPage) {
        $h = [int](Invoke-PageScript 'Math.min(Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0), 5000)')
        if ($h -lt 960) { $h = 960 }
        $null = Invoke-Cdp 'Emulation.setDeviceMetricsOverride' @{ width = 1440; height = $h; deviceScaleFactor = 1; mobile = $false }
        Start-Sleep -Seconds 1
    }
    # Join whatever comes back into one string (PowerShell 5.1 can hand back a list), then pull out the image
    $raw = (@(Invoke-Cdp 'Page.captureScreenshot' @{ format = 'png' } -Raw) | ForEach-Object { [string] $_ }) -join ''
    if ($FullPage) { $null = Invoke-Cdp 'Emulation.clearDeviceMetricsOverride' }
    $m = [regex]::Match($raw, '"data":"([^"]+)"')
    if ($m.Success) {
        [IO.File]::WriteAllBytes($Path, [Convert]::FromBase64String($m.Groups[1].Value))
        Note "Screenshot: $(Split-Path $Path -Leaf)"
        return $true
    }
    Warn "Screenshot failed: $Path"
    Write-BrowserLog "Screenshot failed for $Path; reply started: $($raw.Substring(0, [math]::Min(200, $raw.Length)))"
    return $false
}

function Stop-Browser {
    if (-not $script:Cdp) { return }
    try { $null = Invoke-Cdp 'Browser.close' } catch { }
    Start-Sleep -Seconds 1
    if (-not $Cdp.Proc.HasExited) { Stop-Process -Id $Cdp.Proc.Id -Force -ErrorAction SilentlyContinue }
    $script:Cdp = $null
}

# ------------------------------------------------------------------ Jenkins API
function Get-JobUrl([string] $Name) { (Get-StackOutput 'JenkinsUrl') + 'job/' + [uri]::EscapeDataString($Name) + '/' }

function New-JenkinsSession {
    $s = New-Object Microsoft.PowerShell.Commands.WebRequestSession
    $h = Get-BasicAuthHeader 'admin' $C.JENKINS_ADMIN_PASSWORD
    $crumb = Invoke-Http -Uri ((Get-StackOutput 'JenkinsUrl') + 'crumbIssuer/api/json') -Headers $h -WebSession $s
    $h[$crumb.crumbRequestField] = $crumb.crumb
    return @{ Session = $s; Headers = $h }
}

function Get-NextBuildNumber($Js, [string] $Name) {
    (Invoke-Http -Uri ((Get-JobUrl $Name) + 'api/json?tree=nextBuildNumber') -Headers $Js.Headers -WebSession $Js.Session).nextBuildNumber
}

function Wait-JenkinsBuild($Js, [string] $Name, [int] $Number, [int] $Minutes = 15) {
    $deadline = (Get-Date).AddMinutes($Minutes)
    while ((Get-Date) -lt $deadline) {
        try {
            $b = Invoke-Http -Uri ((Get-JobUrl $Name) + "$Number/api/json") -Headers $Js.Headers -WebSession $Js.Session
            if (-not $b.building) { return $b }
        } catch { }
        Start-Sleep -Seconds 10
    }
    return $null
}

function Get-BuildCauses($Build) {
    @($Build.actions | Where-Object { $_.causes } | ForEach-Object { $_.causes } | ForEach-Object { $_.shortDescription })
}

# ------------------------------------------------------------------ the proof run
function Save-Text([string] $Name, [string] $Title, [string[]] $Lines) {
    $path = Join-Path $ProofDir $Name
    $header = @("SWDV 460 - $Title", "Student: $($C.STUDENT_NAME)   Captured: $(Get-Date)", ('=' * 78), '')
    Set-Content -Path $path -Value ($header + $Lines) -Encoding UTF8
    Note "Saved: $Name"
}

function Save-AwsEnvironmentProof {
    $vpc = Get-StackOutput 'VpcId'; $sg = Get-StackOutput 'SecurityGroupId'
    $q = @(
        @('VPC',              @('ec2', 'describe-vpcs', '--vpc-ids', $vpc, '--query', 'Vpcs[].[VpcId,CidrBlock,State]')),
        @('Subnets',          @('ec2', 'describe-subnets', '--filters', "Name=vpc-id,Values=$vpc", '--query', 'Subnets[].[Tags[?Key==`Name`]|[0].Value,SubnetId,CidrBlock,AvailabilityZone,MapPublicIpOnLaunch]')),
        @('Route tables',     @('ec2', 'describe-route-tables', '--filters', "Name=vpc-id,Values=$vpc", '--query', 'RouteTables[].[Tags[?Key==`Name`]|[0].Value,RouteTableId,Associations[].SubnetId|join(`, `,@),Routes[].DestinationCidrBlock|join(`, `,@),Routes[].GatewayId|join(`, `,@)]')),
        @('Internet gateway', @('ec2', 'describe-internet-gateways', '--filters', "Name=attachment.vpc-id,Values=$vpc", '--query', 'InternetGateways[].[InternetGatewayId,Attachments[0].State]')),
        @('Security group inbound rules', @('ec2', 'describe-security-groups', '--group-ids', $sg, '--query', 'SecurityGroups[0].IpPermissions[].[IpProtocol,FromPort,ToPort,IpRanges[].CidrIp|join(`, `,@)]')),
        @('Instances',        @('ec2', 'describe-instances', '--filters', "Name=vpc-id,Values=$vpc", '--query', 'Reservations[].Instances[].[Tags[?Key==`Name`]|[0].Value,InstanceId,InstanceType,PublicIpAddress,PrivateIpAddress,State.Name,KeyName]')),
        @('Windows disk',     @('ec2', 'describe-volumes', '--filters', "Name=attachment.instance-id,Values=$(Get-StackOutput 'WindowsInstanceId')", '--query', 'Volumes[].[VolumeId,Size,VolumeType]')),
        @('Key pairs',        @('ec2', 'describe-key-pairs', '--key-names', "$($C.STACK_NAME)-redhat-key", "$($C.STACK_NAME)-windows-key", '--query', 'KeyPairs[].[KeyName,KeyPairId,KeyType]'))
    )
    $lines = @()
    foreach ($item in $q) {
        $lines += "---- $($item[0])"
        $lines += @(Invoke-Aws ($item[1] + @('--output', 'table')) -AllowFail)
        $lines += ''
    }
    Save-Text '00-aws-environment.txt' 'AWS environment (VPC, subnets, route tables, security group, instances, key pairs)' $lines
}

function Save-LinuxGccProof {
    $out = Invoke-Ssh './verify-gcc.sh' -AllowFail
    Save-Text '01-linux-gcc-and-app.txt' 'gcc on the RedHat instance + xmlbooks built with the makefile' @($out)

    # Real screenshot: a console window running the same check over SSH
    $ssh = Get-SshExe; $key = Get-KeyFile 'redhat'; $known = Join-Path $KeysDir 'known_hosts'
    $ip = Get-StackOutput 'RedHatPublicIp'
    $title = "SWDV460-gcc-on-RedHat-$ip"
    # The window closes itself after 60 seconds; it may open as a console or as a Windows Terminal tab
    $cmd = "mode con: cols=120 lines=60 & title $title & `"$ssh`" -i `"$key`" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=`"$known`" ec2-user@$ip ./verify-gcc.sh & title $title & timeout /t 60 /nobreak >nul"
    $p = Start-Process cmd.exe -ArgumentList "/c $cmd" -PassThru -WindowStyle Normal
    Start-Sleep -Seconds 25
    $hWnd = [IntPtr]::Zero
    for ($i = 0; $i -lt 10 -and $hWnd -eq [IntPtr]::Zero; $i++) {
        $hWnd = [SwdvWin2]::FindWindowByTitle($title)
        if ($hWnd -eq [IntPtr]::Zero) { Start-Sleep -Seconds 2 }
    }
    if (Save-WindowScreenshot $hWnd (Join-Path $ProofDir '01-linux-gcc-and-app.png')) { Note 'Screenshot: 01-linux-gcc-and-app.png' }
    else { Warn 'Could not capture the SSH window' }
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
}

function Save-WindowsGccProof([string] $WindowsPassword) {
    if ($C.ENABLE_SSM -eq 'true') {
        $winId = Get-StackOutput 'WindowsInstanceId'
        $inv = Invoke-SsmPowerShell $winId @('& C:\cygwin64\bin\bash.exe -l /cygdrive/c/swdv460/verify-gcc-cygwin.sh 2>&1') 300
        $text = if ($inv) { $inv.StandardOutputContent } else { 'Systems Manager did not return output.' }
        Save-Text '02-windows-cygwin-gcc.txt' 'Cygwin gcc on the Windows Server 2016 instance' @($text -split "`r?`n")
    } else {
        Note 'This AWS account has no Systems Manager role, so the Windows gcc proof is the Remote Desktop screenshot only'
    }

    if (-not $WindowsPassword) { Warn 'No Windows password yet - skipping the Remote Desktop screenshot'; return }
    # Real screenshot: a Remote Desktop session; the gcc check opens automatically at sign-in
    $ip = Get-StackOutput 'WindowsPublicIp'
    $reg = 'HKCU:\Software\Microsoft\Terminal Server Client'
    if (-not (Test-Path $reg)) { $null = New-Item -Path $reg }
    $old = (Get-ItemProperty -Path $reg -Name AuthenticationLevelOverride -ErrorAction SilentlyContinue).AuthenticationLevelOverride
    $null = & cmdkey.exe "/generic:TERMSRV/$ip" "/user:$ip\Administrator" "/pass:$WindowsPassword"
    Set-ItemProperty -Path $reg -Name AuthenticationLevelOverride -Value 0 -Type DWord   # skip the certificate prompt for this one connection
    try {
        Note 'Opening Remote Desktop to the Windows server for the gcc screenshot (about 4 minutes - please leave it alone)'
        $p = Start-Process mstsc.exe -ArgumentList "/v:$ip", '/w:1280', '/h:900' -PassThru
        $null = Wait-WindowHandle $p 60
        Start-Sleep -Seconds 150
        $p.Refresh(); $null = Save-WindowScreenshot $p.MainWindowHandle (Join-Path $ProofDir '02-windows-cygwin-gcc-early.png')
        Start-Sleep -Seconds 75
        $p.Refresh()
        if (Save-WindowScreenshot $p.MainWindowHandle (Join-Path $ProofDir '02-windows-cygwin-gcc.png')) { Note 'Screenshot: 02-windows-cygwin-gcc.png' }
        else { Warn 'Could not capture the Remote Desktop window' }
        Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
    } finally {
        $null = & cmdkey.exe "/delete:TERMSRV/$ip"
        if ($null -eq $old) { Remove-ItemProperty -Path $reg -Name AuthenticationLevelOverride -ErrorAction SilentlyContinue }
        else { Set-ItemProperty -Path $reg -Name AuthenticationLevelOverride -Value $old -Type DWord }
    }
}

function Save-JenkinsProof {
    $manual = "SWDV 460 Manual - $($C.STUDENT_NAME.ToUpper())"
    $auto   = "SWDV 460 Automated - $($C.STUDENT_NAME.ToUpper())"
    $js = New-JenkinsSession
    $result = @{}

    Info "Running the manual job '$manual'"
    $n = Get-NextBuildNumber $js $manual
    $null = Invoke-Http -Method POST -Uri ((Get-JobUrl $manual) + 'build') -Headers $js.Headers -WebSession $js.Session -Body ''
    $b = Wait-JenkinsBuild $js $manual $n
    $console = if ($b) { Invoke-Http -Uri ((Get-JobUrl $manual) + "$n/consoleText") -Headers $js.Headers -WebSession $js.Session -Raw } else { 'Build did not finish in time.' }
    Save-Text '03-jenkins-manual-build.txt' "Jenkins job '$manual' build #$n - result: $(if ($b) { $b.result } else { 'TIMEOUT' })" @($console -split "`r?`n")
    Note "Manual build #${n}: $(if ($b) { $b.result } else { 'did not finish' })"
    $result.ManualBuild = $n

    Info "Pushing a commit to GitHub to fire the webhook -> '$auto'"
    $n2 = Get-NextBuildNumber $js $auto
    Push-TriggerCommit
    $b2 = Wait-JenkinsBuild $js $auto $n2 20
    $causes = if ($b2) { (Get-BuildCauses $b2) -join '; ' } else { '' }
    $console2 = if ($b2) { Invoke-Http -Uri ((Get-JobUrl $auto) + "$n2/consoleText") -Headers $js.Headers -WebSession $js.Session -Raw } else { 'No build started within 20 minutes of the push - check the webhook deliveries.' }
    Save-Text '04-jenkins-automated-build.txt' "Jenkins job '$auto' build #$n2 - result: $(if ($b2) { $b2.result } else { 'NOT TRIGGERED' }) - cause: $causes" @($console2 -split "`r?`n")
    Note "Automated build #${n2}: $(if ($b2) { "$($b2.result) ($causes)" } else { 'not triggered' })"
    $result.AutoBuild = $n2

    $deliveries = Get-WebhookDeliveries | Select-Object -First 10
    $lines = @("Webhook URL: $(Get-StackOutput 'GitHubWebhookUrl')", '', ('{0,-22} {1,-8} {2,-6} {3}' -f 'Delivered', 'Event', 'HTTP', 'Status'))
    foreach ($d in $deliveries) { $lines += ('{0,-22} {1,-8} {2,-6} {3}' -f $d.delivered_at, $d.event, $d.status_code, $d.status) }
    Save-Text '05-github-webhook-deliveries.txt' 'GitHub webhook deliveries to Jenkins' $lines
    return $result
}

function Save-NexusProof {
    $nexus = Get-StackOutput 'NexusUrl'
    $h = Get-BasicAuthHeader 'admin' $C.NEXUS_ADMIN_PASSWORD
    try {
        $assets = Invoke-Http -Uri "${nexus}service/rest/v1/search/assets?repository=swdv460-raw" -Headers $h
        $lines = @("Repository: ${nexus}#browse/browse:swdv460-raw", '')
        foreach ($a in $assets.items) { $lines += "$($a.path)    $($a.downloadUrl)    $($a.lastModified)" }
        if (-not $assets.items) { $lines += '(no files yet)' }
    } catch { $lines = @("Could not query Nexus: $($_.Exception.Message)") }
    Save-Text '06-nexus-artifacts.txt' 'Compiled xmlbooks executables stored in NexusOSS by Jenkins' $lines
}

function Save-Shot([string] $Url, [string] $File, [int] $Settle = 3, [switch] $FullPage) {
    try {
        Show-Page $Url $Settle
        $null = Save-PageScreenshot (Join-Path $ProofDir $File) -FullPage:$FullPage
    } catch {
        Warn "Screenshot $File failed: $($_.Exception.Message)"
        Write-BrowserLog "Shot $File FAILED: $($_.Exception.ToString()) $($_.InvocationInfo.PositionMessage)"
    }
}

function Save-BrowserScreenshots($Builds) {
    if (-not (Start-Browser)) { return }
    try {
        $jenkins = Get-StackOutput 'JenkinsUrl'
        $manual = "SWDV 460 Manual - $($C.STUDENT_NAME.ToUpper())"
        $auto   = "SWDV 460 Automated - $($C.STUDENT_NAME.ToUpper())"
        Show-Page "${jenkins}login"
        $pw = $C.JENKINS_ADMIN_PASSWORD
        $null = Invoke-PageScript "(function(){var u=document.querySelector('input[name=j_username]');var p=document.querySelector('input[name=j_password]');if(!u||!p){return 'no-form';}u.value='admin';p.value='$pw';p.form.submit();return 'ok';})()"
        Start-Sleep -Seconds 5
        Save-Shot $jenkins '10-jenkins-dashboard.png'
        Save-Shot (Get-JobUrl $manual) '11-jenkins-manual-job.png'
        if ($Builds.ManualBuild) { Save-Shot ((Get-JobUrl $manual) + "$($Builds.ManualBuild)/console") '12-jenkins-manual-console.png' -FullPage }
        Save-Shot (Get-JobUrl $auto) '13-jenkins-automated-job.png'
        if ($Builds.AutoBuild) { Save-Shot ((Get-JobUrl $auto) + "$($Builds.AutoBuild)/console") '14-jenkins-automated-console.png' -FullPage }
        Save-Shot ((Get-JobUrl $auto) + 'configure') '15-jenkins-automated-job-config.png' 5 -FullPage
        Save-Shot "${jenkins}manage/credentials/" '16-jenkins-nexus-credentials.png'

        # Nexus: send the admin credentials with every request, and also open a UI session
        $nexus = Get-StackOutput 'NexusUrl'
        $auth = (Get-BasicAuthHeader 'admin' $C.NEXUS_ADMIN_PASSWORD).Authorization
        $null = Invoke-Cdp 'Network.enable'
        $null = Invoke-Cdp 'Network.setExtraHTTPHeaders' @{ headers = @{ Authorization = $auth } }
        Show-Page $nexus 6
        $npw = $C.NEXUS_ADMIN_PASSWORD
        $null = Invoke-PageScript "fetch('/service/rapture/session',{method:'POST',credentials:'same-origin',headers:{'Content-Type':'application/x-www-form-urlencoded','X-Nexus-UI':'true','X-Requested-With':'XMLHttpRequest'},body:'username='+encodeURIComponent(btoa('admin'))+'&password='+encodeURIComponent(btoa('$npw'))}).then(function(r){return r.status;}).catch(function(e){return String(e);})"
        Save-Shot "${nexus}#browse/browse:swdv460-raw" '17-nexus-swdv460-raw.png' 8
        Save-Shot "${nexus}service/rest/v1/search/assets?repository=swdv460-raw" '18-nexus-artifacts-api.png' 2 -FullPage
    } catch {
        Warn "Browser screenshots stopped early: $($_.Exception.Message)"
        Write-BrowserLog "FAILED: $($_.Exception.ToString())"
        Write-BrowserLog "At: $($_.InvocationInfo.PositionMessage)"
    } finally {
        Stop-Browser
    }
    # The two screenshots Canvas asks for; if either is missing, open the pages so they can be captured by hand
    $needed = @('14-jenkins-automated-console.png', '17-nexus-swdv460-raw.png')
    $missing = @($needed | Where-Object { -not (Test-Path (Join-Path $ProofDir $_)) })
    if ($missing.Count -gt 0) {
        Warn "Missing $($missing -join ', ') - opening the pages in your browser so you can capture them with Win+Shift+S"
        Note "(details for me are in proof\browser-debug.log)"
        if ($Builds.AutoBuild) { Start-Process ((Get-JobUrl "SWDV 460 Automated - $($C.STUDENT_NAME.ToUpper())") + "$($Builds.AutoBuild)/console") }
        Start-Process ((Get-StackOutput 'NexusUrl') + '#browse/browse:swdv460-raw')
    }
}

function Write-ProofIndex {
    $index = @"
# SWDV 460 - proof index ($(Get-Date))

| Assignment part | Files |
|---|---|
| AWS: VPC, public + private subnet, IGW, public route table, security group, key pairs, RedHat + Windows 2016 (60 GB) | 00-aws-environment.txt |
| GCC Part 1: gcc on Linux (screenshot) | 01-linux-gcc-and-app.png, 01-linux-gcc-and-app.txt |
| GCC Part 1: Cygwin gcc on Windows (screenshot) | 02-windows-cygwin-gcc.png, 02-windows-cygwin-gcc.txt |
| GCC Parts 2-3: XML app + makefile | 01-linux-gcc-and-app.*, 03-jenkins-manual-build.txt |
| Jenkins Part 1: GitHub integration (webhook) | 05-github-webhook-deliveries.txt |
| Jenkins Part 2: manual job | 11-jenkins-manual-job.png, 12-jenkins-manual-console.png, 03-jenkins-manual-build.txt |
| Jenkins Part 3: GitHub-triggered job | 13-jenkins-automated-job.png, 14-jenkins-automated-console.png, 15-jenkins-automated-job-config.png, 04-jenkins-automated-build.txt |
| Nexus 1-3: installed, connected to Jenkins, executable stored | 16-jenkins-nexus-credentials.png, 17-nexus-swdv460-raw.png, 18-nexus-artifacts-api.png, 06-nexus-artifacts.txt, 14-jenkins-automated-console.png |
| Access and links | ..\ACCESS-INFO.md |
"@
    Set-Content -Path (Join-Path $ProofDir 'README.md') -Value $index -Encoding UTF8
}

function Invoke-ProofRun([string] $WindowsPassword) {
    New-Item -ItemType Directory -Force -Path $ProofDir | Out-Null
    Initialize-ScreenTools
    Info "Collecting proof into $ProofDir"
    Save-AwsEnvironmentProof
    Save-LinuxGccProof
    Save-WindowsGccProof $WindowsPassword
    $builds = Save-JenkinsProof
    Save-NexusProof
    Info 'Taking Jenkins and Nexus screenshots (headless Edge)'
    Save-BrowserScreenshots $builds
    Write-ProofIndex
}
