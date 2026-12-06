<#
  SWDV 460 - installs missing command-line tools. Runs elevated (one UAC prompt),
  started by swdv460.ps1. Tries winget first, then the vendor's own installer.
#>
param([string[]] $Tools = @(), [string] $LogFile = "$env:TEMP\swdv460-install-tools.log")

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
Start-Transcript -Path $LogFile -Append | Out-Null
$Tools = @($Tools | ForEach-Object { $_ -split ',' } | Where-Object { $_ })   # -File passes 'aws,git' as one string

function Install-WithWinget([string] $Id) {
    if (-not (Get-Command winget -ErrorAction SilentlyContinue)) { return $false }
    Write-Output "winget install $Id"
    $p = Start-Process winget -ArgumentList @('install', '--id', $Id, '-e', '--silent',
            '--accept-package-agreements', '--accept-source-agreements') -Wait -PassThru -NoNewWindow
    # 0 = installed; -1978335189 (0x8A15002B) = already installed / no newer version
    return ($p.ExitCode -eq 0 -or $p.ExitCode -eq -1978335189)
}

function Get-LatestReleaseAsset([string] $Repo, [string] $Pattern) {
    $rel = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$Repo/releases/latest" -Headers @{ 'User-Agent' = 'swdv460' }
    ($rel.assets | Where-Object { $_.name -match $Pattern } | Select-Object -First 1).browser_download_url
}

function Install-Msi([string] $Url) {
    $file = Join-Path $env:TEMP ([IO.Path]::GetFileName(([uri] $Url).AbsolutePath))
    Invoke-WebRequest -UseBasicParsing -Uri $Url -OutFile $file
    $p = Start-Process msiexec.exe -ArgumentList @('/i', "`"$file`"", '/qn', '/norestart') -Wait -PassThru
    if ($p.ExitCode -notin 0, 3010) { throw "msiexec failed for $Url (exit $($p.ExitCode))" }
}

foreach ($tool in $Tools) {
    Write-Output "==== Installing $tool"
    switch ($tool) {
        'aws' {
            # Always the vendor MSI: it also upgrades an old AWS CLI in place
            Install-Msi 'https://awscli.amazonaws.com/AWSCLIV2.msi'
        }
        'git' {
            if (-not (Install-WithWinget 'Git.Git')) {
                $url  = Get-LatestReleaseAsset 'git-for-windows/git' '^Git-[\d.]+-64-bit\.exe$'
                $file = Join-Path $env:TEMP 'git-installer.exe'
                Invoke-WebRequest -UseBasicParsing -Uri $url -OutFile $file
                $p = Start-Process $file -ArgumentList '/VERYSILENT', '/NORESTART', '/SUPPRESSMSGBOXES' -Wait -PassThru
                if ($p.ExitCode -ne 0) { throw "Git installer failed (exit $($p.ExitCode))" }
            }
        }
        'gh' {
            if (-not (Install-WithWinget 'GitHub.cli')) {
                Install-Msi (Get-LatestReleaseAsset 'cli/cli' '^gh_[\d.]+_windows_amd64\.msi$')
            }
        }
    }
}
Write-Output '==== Done'
Stop-Transcript | Out-Null
