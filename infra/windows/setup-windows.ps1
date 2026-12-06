<#
  SWDV 460 - Windows Server 2016 instance setup (EC2 user data runs it on first boot as SYSTEM).

    * Cygwin with gcc, g++, make, libxml2-devel        (GCC Part 1, steps 3-4)
    * Nexus Repository installed as a Windows service  (NexusOSS step 1)
    * Nexus admin password set, raw hosted repository "swdv460-raw" created,
      anonymous access turned off, EULA accepted only if -AcceptNexusEula true

  Log:    C:\swdv460\setup-windows.log
  Proof:  C:\swdv460\proof\   and "Verify gcc (Cygwin)" on the Public Desktop
#>
param(
    [Parameter(Mandatory = $true)] [string] $NexusAdminPassword,
    [string] $NexusDownloadUrl = 'https://download.sonatype.com/nexus/3/nexus-3.99.0-15-win-x86_64.zip',
    [string] $AcceptNexusEula  = 'false',
    [string] $WorkDir          = 'C:\swdv460',
    [string] $CygwinRoot       = 'C:\cygwin64',
    [string] $NexusRoot        = 'C:\nexus',
    [string] $NexusRepoName    = 'swdv460-raw'
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on PowerShell 5.1
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

New-Item -ItemType Directory -Force -Path $WorkDir, "$WorkDir\proof" | Out-Null
Start-Transcript -Path "$WorkDir\setup-windows.log" -Append | Out-Null

# The deploy script reads this file (through AWS Systems Manager) to follow progress
$StatusFile = Join-Path $WorkDir 'status.txt'
Set-Content -Path $StatusFile -Value 'RUNNING'
trap {
    Set-Content -Path $StatusFile -Value "FAILED: $($_.Exception.Message)"
    Write-Output "==== [swdv460] FAILED: $($_.Exception.Message)"
    Stop-Transcript | Out-Null
    break
}

function Write-Step([string] $Message) { Write-Output "==== [swdv460] $Message" }

function Write-LfFile([string] $Path, [string] $Content) {
    # bash in Cygwin needs LF line endings
    [IO.File]::WriteAllText($Path, $Content.Replace("`r`n", "`n"), (New-Object Text.UTF8Encoding($false)))
}

# ---------------------------------------------------------------------------- 1. Cygwin + gcc
Write-Step 'Installing Cygwin with gcc, g++, make, libxml2-devel'
$cygSetup = Join-Path $WorkDir 'setup-x86_64.exe'
Invoke-WebRequest -UseBasicParsing -Uri 'https://cygwin.com/setup-x86_64.exe' -OutFile $cygSetup
$cygArgs = @(
    '--quiet-mode', '--no-startmenu',
    '--root', $CygwinRoot,
    '--local-package-dir', (Join-Path $WorkDir 'cygwin-packages'),
    '--site', 'https://mirrors.kernel.org/sourceware/cygwin/',
    '--packages', 'gcc-core,gcc-g++,make,libxml2-devel,pkg-config,git,curl'
)
$proc = Start-Process -FilePath $cygSetup -ArgumentList $cygArgs -Wait -PassThru -NoNewWindow
if ($proc.ExitCode -ne 0) { throw "Cygwin setup failed with exit code $($proc.ExitCode)" }

$verifySh = @'
#!/bin/bash
echo "===== SWDV 460 - gcc in Cygwin on $(hostname) ($(date)) ====="
uname -a
echo
echo '$ which gcc g++ make'
which gcc g++ make
echo
echo '$ gcc --version'
gcc --version
echo '$ cygcheck -c gcc-core gcc-g++ make'
cygcheck -c gcc-core gcc-g++ make
printf '#include <stdio.h>\nint main(void){ puts("Hello from gcc in Cygwin on Windows Server 2016"); return 0; }\n' > /tmp/hello.c
echo
echo '$ gcc /tmp/hello.c -o /tmp/hello && /tmp/hello'
gcc /tmp/hello.c -o /tmp/hello && /tmp/hello
'@
Write-LfFile "$WorkDir\verify-gcc-cygwin.sh" $verifySh

$verifyBat = @"
@echo off
title SWDV 460 - gcc in Cygwin
"$CygwinRoot\bin\bash.exe" -l /cygdrive/c/swdv460/verify-gcc-cygwin.sh
echo.
pause
"@
Set-Content -Path "$WorkDir\verify-gcc-cygwin.bat" -Value $verifyBat -Encoding ASCII
Copy-Item "$WorkDir\verify-gcc-cygwin.bat" 'C:\Users\Public\Desktop\Verify gcc (Cygwin).bat' -Force
# Also run it at every sign-in, so an RDP session opens straight onto the gcc proof
Copy-Item "$WorkDir\verify-gcc-cygwin.bat" 'C:\ProgramData\Microsoft\Windows\Start Menu\Programs\StartUp\Verify gcc (Cygwin).bat' -Force

# Keep Server Manager from popping up over it at sign-in
# (New-Item -Force would try to replace the existing key, so only create it when missing)
$smKey = 'HKLM:\SOFTWARE\Microsoft\ServerManager'
if (-not (Test-Path $smKey)) { New-Item -Path $smKey | Out-Null }
Set-ItemProperty -Path $smKey -Name DoNotOpenServerManagerAtLogon -Value 1 -Type DWord
Get-ScheduledTask -TaskName ServerManager -ErrorAction SilentlyContinue | Disable-ScheduledTask -ErrorAction SilentlyContinue | Out-Null

# cmd.exe does the redirection: PowerShell 5.1 turns redirected native stderr into terminating errors
# (paths contain no spaces, so no inner quoting is needed)
cmd.exe /c "$CygwinRoot\bin\bash.exe -l /cygdrive/c/swdv460/verify-gcc-cygwin.sh > $WorkDir\proof\gcc-cygwin.txt 2>&1"
Get-Content "$WorkDir\proof\gcc-cygwin.txt"

# ---------------------------------------------------------------------------- 2. Nexus install
Write-Step "Downloading Nexus from $NexusDownloadUrl"
New-Item -ItemType Directory -Force -Path $NexusRoot | Out-Null
$appDir = Get-ChildItem $NexusRoot -Directory -ErrorAction SilentlyContinue |
          Where-Object { Test-Path (Join-Path $_.FullName 'bin\nexus.exe') } | Select-Object -First 1
if (-not $appDir) {
    $zip = Join-Path $WorkDir 'nexus.zip'
    Invoke-WebRequest -UseBasicParsing -Uri $NexusDownloadUrl -OutFile $zip
    Write-Step 'Extracting Nexus'
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($zip, $NexusRoot)
    $appDir = Get-ChildItem $NexusRoot -Directory |
              Where-Object { Test-Path (Join-Path $_.FullName 'bin\nexus.exe') } | Select-Object -First 1
}
if (-not $appDir) { throw "nexus.exe not found under $NexusRoot after extracting $NexusDownloadUrl" }
$bin = Join-Path $appDir.FullName 'bin'
Write-Step "Nexus application directory: $($appDir.FullName)"

# Size the Java heap to the instance (vmoptions are only read when the service is installed)
$ramMB  = [math]::Floor((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1MB)
$heapMB = if ($ramMB -ge 7000) { 2703 } elseif ($ramMB -ge 3500) { 1536 } else { 768 }
if ($ramMB -lt 3500) { Write-Step "WARNING: only $ramMB MB RAM. Nexus will start slowly; m7i-flex.large or c7i-flex.large is recommended." }
$vmFile = Join-Path $bin 'nexus.vmoptions'
(Get-Content $vmFile) `
    -replace '^-Xms\d+[mMgG]$', "-Xms${heapMB}m" `
    -replace '^-Xmx\d+[mMgG]$', "-Xmx${heapMB}m" `
    -replace '^-XX:MaxDirectMemorySize=\d+[mMgG]$', "-XX:MaxDirectMemorySize=${heapMB}m" |
    Set-Content $vmFile -Encoding ASCII
Write-Step "Nexus heap set to $heapMB MB (instance RAM $ramMB MB)"

$serviceName = $null
foreach ($name in 'SonatypeNexusRepository', 'nexus') {
    if (Get-Service -Name $name -ErrorAction SilentlyContinue) { $serviceName = $name }
}
if (-not $serviceName) {
    Write-Step 'Installing Nexus as a Windows service'
    Push-Location $bin
    if (Test-Path '.\install-nexus-service.bat') {
        cmd.exe /c "install-nexus-service.bat < NUL > $WorkDir\nexus-service-install.log 2>&1"
        $serviceName = 'SonatypeNexusRepository'
    } else {
        cmd.exe /c "nexus.exe /install nexus < NUL > $WorkDir\nexus-service-install.log 2>&1"   # releases before 3.78
        $serviceName = 'nexus'
    }
    Pop-Location
    Get-Content "$WorkDir\nexus-service-install.log" -ErrorAction SilentlyContinue
    if (-not (Get-Service -Name $serviceName -ErrorAction SilentlyContinue)) {
        throw "Nexus service '$serviceName' was not created; see $WorkDir\nexus-service-install.log"
    }
}
Set-Service -Name $serviceName -StartupType Automatic
Start-Service -Name $serviceName

New-NetFirewallRule -DisplayName 'Nexus Repository 8081' -Direction Inbound -Protocol TCP `
    -LocalPort 8081 -Action Allow -ErrorAction SilentlyContinue | Out-Null

# ---------------------------------------------------------------------------- 3. Nexus configuration
Write-Step 'Waiting for Nexus to start (up to 40 minutes on small instances)'
$base = 'http://localhost:8081'
$ready = $false
for ($i = 0; $i -lt 240 -and -not $ready; $i++) {
    try {
        $r = Invoke-WebRequest -UseBasicParsing -Uri "$base/service/rest/v1/status/writable" -TimeoutSec 10
        $ready = ($r.StatusCode -eq 200)
    } catch { Start-Sleep -Seconds 10 }
}
if (-not $ready) { throw 'Nexus did not become ready in time. Check the service and C:\nexus\sonatype-work\nexus3\log\nexus.log' }

function Get-AuthHeader([string] $Password) {
    $pair = [Text.Encoding]::ASCII.GetBytes("admin:$Password")
    @{ Authorization = 'Basic ' + [Convert]::ToBase64String($pair) }
}

# Sends UTF-8 bytes and decodes the reply as UTF-8 (PowerShell 5.1 defaults to Latin-1)
function Invoke-Nexus([string] $Method, [string] $Path, [string] $Password, $Body = $null,
                      [string] $ContentType = 'application/json; charset=utf-8') {
    $params = @{ UseBasicParsing = $true; Method = $Method; Uri = "$base$Path"; Headers = (Get-AuthHeader $Password) }
    if ($null -ne $Body) {
        $params.Body = [Text.Encoding]::UTF8.GetBytes([string] $Body)
        $params.ContentType = $ContentType
    }
    $resp = Invoke-WebRequest @params
    $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
    if ($text.Trim().StartsWith('{') -or $text.Trim().StartsWith('[')) { return ($text | ConvertFrom-Json) }
    return $text
}

$initialFile = Get-ChildItem $NexusRoot -Recurse -Filter admin.password -ErrorAction SilentlyContinue | Select-Object -First 1
if ($initialFile) {
    Write-Step 'Setting the Nexus admin password'
    $initial = (Get-Content $initialFile.FullName -Raw).Trim()
    Invoke-Nexus PUT '/service/rest/v1/security/users/admin/change-password' $initial $NexusAdminPassword 'text/plain' | Out-Null
} else {
    Write-Step 'No admin.password file - the admin password was already changed'
}

if ($AcceptNexusEula -eq 'true') {
    $eula = Invoke-Nexus GET '/service/rest/v1/system/eula' $NexusAdminPassword
    if (-not $eula.accepted) {
        Write-Step 'Accepting the Nexus Community Edition EULA (AcceptNexusEula=true)'
        $eula.accepted = $true
        Invoke-Nexus POST '/service/rest/v1/system/eula' $NexusAdminPassword ($eula | ConvertTo-Json -Compress) | Out-Null
    }
} else {
    Write-Step 'EULA NOT accepted. Sign in to Nexus as admin and accept it, or uploads will be refused.'
}

Write-Step 'Turning off anonymous access'
$anon = '{"enabled":false,"userId":"anonymous","realmName":"NexusAuthorizingRealm"}'
Invoke-Nexus PUT '/service/rest/v1/security/anonymous' $NexusAdminPassword $anon | Out-Null

$repos = Invoke-Nexus GET '/service/rest/v1/repositories' $NexusAdminPassword
if (-not ($repos | Where-Object { $_.name -eq $NexusRepoName })) {
    Write-Step "Creating raw hosted repository $NexusRepoName"
    $repoBody = @{
        name    = $NexusRepoName
        online  = $true
        storage = @{ blobStoreName = 'default'; strictContentTypeValidation = $false; writePolicy = 'allow' }
        raw     = @{ contentDisposition = 'ATTACHMENT' }
    } | ConvertTo-Json -Depth 5 -Compress
    Invoke-Nexus POST '/service/rest/v1/repositories/raw/hosted' $NexusAdminPassword $repoBody | Out-Null
}

$privateIp = (Get-NetIPAddress -AddressFamily IPv4 | Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' } |
              Select-Object -First 1).IPAddress
@(
    "Nexus Repository is running as Windows service '$serviceName'"
    "Local URL:         $base/"
    "URL inside VPC:    http://${privateIp}:8081/   (Jenkins uses this)"
    "Raw repository:    $base/#browse/browse:$NexusRepoName"
    "Heap:              $heapMB MB"
    "EULA accepted:     $AcceptNexusEula"
    ''
    'Repositories:'
    ((Invoke-Nexus GET '/service/rest/v1/repositories' $NexusAdminPassword) | ForEach-Object { "  $($_.name) ($($_.format) $($_.type))" })
) | Set-Content "$WorkDir\proof\nexus-status.txt"
Get-Content "$WorkDir\proof\nexus-status.txt"

Write-Step 'Windows setup complete'
Set-Content -Path $StatusFile -Value 'DONE'
Stop-Transcript | Out-Null
