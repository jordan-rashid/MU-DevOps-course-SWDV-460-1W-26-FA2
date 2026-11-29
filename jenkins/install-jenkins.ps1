$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Invoke-WebRequest is far faster without the progress bar
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12  # Server 2016 defaults to TLS 1.0

# ----------------------------- settings --------------------------------------
$JenkinsPort  = 8080
$JavaDir      = 'C:\Program Files\Temurin\jdk-21'
$GitExe       = 'C:\Program Files\Git\cmd\git.exe'
$CygwinRoot   = 'C:\cygwin64'
$CygwinMirror = 'https://mirrors.kernel.org/sourceware/cygwin/'
$CygwinPkgs   = 'gcc-g++,make,libxerces-c-devel'
$Work         = 'C:\jenkins-setup'
# -----------------------------------------------------------------------------

New-Item -ItemType Directory -Force -Path $Work | Out-Null

function Get-File([string]$Url, [string]$OutFile) {
    Write-Host "    downloading $Url"
    Invoke-WebRequest -Uri $Url -OutFile $OutFile -UseBasicParsing
}

function Invoke-Installer([string]$File, [string]$Arguments) {
    $p = Start-Process -FilePath $File -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {   # 3010 = success, reboot required
        throw "$File exited with code $($p.ExitCode)"
    }
}

# Jenkins on a 1 GiB t3.micro works, but slowly. Warn so it is not a surprise.
$ramGB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB, 1)
if ($ramGB -lt 1.5) {
    Write-Warning "This instance has $ramGB GB of RAM. Jenkins will be slow; consider t3.small while you do the lab."
}

# 1. Java 21 ------------------------------------------------------------------
Write-Host "[1/5] Java 21 (Eclipse Temurin)"
if (Test-Path "$JavaDir\bin\java.exe") {
    Write-Host "    already installed"
} else {
    $msi = Join-Path $Work 'temurin-21.msi'
    Get-File 'https://api.adoptium.net/v3/installer/latest/21/ga/windows/x64/jdk/hotspot/normal/eclipse' $msi
    Invoke-Installer 'msiexec.exe' "/i `"$msi`" ADDLOCAL=FeatureMain,FeatureEnvironment,FeatureJavaHome INSTALLDIR=`"$JavaDir`" /quiet /norestart"
}

# 2. Git for Windows ----------------------------------------------------------
Write-Host "[2/5] Git for Windows"
if (Test-Path $GitExe) {
    Write-Host "    already installed"
} else {
    $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/git-for-windows/git/releases/latest' -UseBasicParsing
    $asset   = $release.assets | Where-Object { $_.name -match '^Git-[\d.]+-64-bit\.exe$' } | Select-Object -First 1
    if (-not $asset) { throw 'Could not find the 64-bit Git for Windows installer in the latest release.' }
    $exe = Join-Path $Work $asset.name
    Get-File $asset.browser_download_url $exe
    Invoke-Installer $exe '/VERYSILENT /NORESTART /NOCANCEL /SP- /SUPPRESSMSGBOXES'
}

# 3. Cygwin build packages ----------------------------------------------------
Write-Host "[3/5] Cygwin packages: $CygwinPkgs"
$setup = Join-Path $Work 'setup-x86_64.exe'
Get-File 'https://cygwin.com/setup-x86_64.exe' $setup
Invoke-Installer $setup "--quiet-mode --no-shortcuts --root $CygwinRoot --site $CygwinMirror --local-package-dir $Work\cygwin-packages --packages $CygwinPkgs"
if (-not (Test-Path "$CygwinRoot\usr\include\xercesc\dom\DOM.hpp")) {
    throw "Xerces headers were not found under $CygwinRoot. Re-run Cygwin setup and select libxerces-c-devel."
}

# 4. Jenkins LTS --------------------------------------------------------------
Write-Host "[4/5] Jenkins LTS"
if (Get-Service -Name 'jenkins' -ErrorAction SilentlyContinue) {
    Write-Host "    Jenkins service already exists"
} else {
    $version = (New-Object Net.WebClient).DownloadString('https://updates.jenkins.io/stable/latestCore.txt').Trim()
    if ($version -notmatch '^\d+\.\d+\.\d+$') { throw "Unexpected Jenkins version string: '$version'" }
    Write-Host "    latest LTS is $version"
    $msi = Join-Path $Work "jenkins-$version.msi"
    Get-File "https://get.jenkins.io/windows-stable/$version/jenkins.msi" $msi
    # Silent install runs the service as LocalSystem, which is fine for a lab.
    Invoke-Installer 'msiexec.exe' "/i `"$msi`" /qn /norestart PORT=$JenkinsPort JAVA_HOME=`"$JavaDir`" /L*v `"$Work\jenkins-install.log`""
}

# 5. Windows Firewall ---------------------------------------------------------
Write-Host "[5/5] Windows Firewall rule for TCP $JenkinsPort"
$ruleName = "Jenkins $JenkinsPort"
if (Get-NetFirewallRule -DisplayName $ruleName -ErrorAction SilentlyContinue) {
    Write-Host "    rule already exists"
} else {
    New-NetFirewallRule -DisplayName $ruleName -Direction Inbound -Protocol TCP `
        -LocalPort $JenkinsPort -Action Allow | Out-Null
}

# Summary ---------------------------------------------------------------------
Write-Host ""
Write-Host "Waiting for Jenkins to write its first-login password (can take a few minutes)..."
$candidates = @(
    'C:\Program Files\Jenkins\secrets\initialAdminPassword',
    'C:\ProgramData\Jenkins\.jenkins\secrets\initialAdminPassword',
    "$env:windir\System32\config\systemprofile\AppData\Local\Jenkins\.jenkins\secrets\initialAdminPassword"
)
$passwordFile = $null
for ($i = 0; $i -lt 60 -and -not $passwordFile; $i++) {
    $passwordFile = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
    if (-not $passwordFile) { Start-Sleep -Seconds 5 }
}

Write-Host ""
Write-Host "================ JENKINS INSTALL SUMMARY ================"
Write-Host ("Git      : " + (& $GitExe --version))
Write-Host ("g++      : " + (& "$CygwinRoot\bin\bash.exe" -lc 'g++ --version | head -n 1'))
Write-Host ("make     : " + (& "$CygwinRoot\bin\bash.exe" -lc 'make --version | head -n 1'))
Write-Host ("Service  : " + (Get-Service jenkins).Status)
Write-Host "Local URL: http://localhost:$JenkinsPort/"
if ($passwordFile) {
    Write-Host "Unlock password ($passwordFile):"
    Write-Host ("    " + (Get-Content $passwordFile))
} else {
    Write-Warning "Password file not found yet. Look for 'initialAdminPassword' under the Jenkins home folder, or in jenkins.err.log."
}
Write-Host ""
Write-Host "Restart Windows once before creating jobs, so the Jenkins service"
Write-Host "picks up the new PATH (git.exe). Jenkins starts again automatically."
$answer = Read-Host "Restart now? (y/n)"
if ($answer -match '^[Yy]') { Restart-Computer -Force }
