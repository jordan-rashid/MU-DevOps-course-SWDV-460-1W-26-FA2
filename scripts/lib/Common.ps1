# SWDV 460 - shared helpers for swdv460.ps1 (PowerShell 5.1 compatible).

$ErrorActionPreference = 'Continue'   # native stderr must not abort; exit codes are checked instead
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$script:Root       = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)   # scripts\lib -> repo root
$script:LibDir     = $PSScriptRoot
$script:ConfigFile = Join-Path $Root 'swdv460.config'
$script:Template   = Join-Path $Root 'infra\aws\swdv460-stack.yaml'
$script:KeysDir    = Join-Path $Root 'keys'
$script:ProofDir   = Join-Path $Root 'proof'
$script:AccessFile = Join-Path $Root 'ACCESS-INFO.md'
$script:PwPattern  = '^[A-Za-z0-9@#*_+=.-]{8,64}$'

function Fail([string] $Message) { Write-Host "ERROR: $Message" -ForegroundColor Red; exit 1 }
function Info([string] $Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Note([string] $Message) { Write-Host "    $Message" }
function Warn([string] $Message) { Write-Host "    WARNING: $Message" -ForegroundColor Yellow }

# ------------------------------------------------------------------ config file
function Read-Config {
    if (-not (Test-Path $ConfigFile)) {
        if (Test-Path "$ConfigFile.txt") { Rename-Item "$ConfigFile.txt" 'swdv460.config' }
        else { Copy-Item (Join-Path $Root 'swdv460.config.example') $ConfigFile }
        Info 'Created swdv460.config from the example'
    }
    $c = @{}
    foreach ($line in Get-Content $ConfigFile) {
        if ($line -match '^\s*([A-Z_]+)\s*=\s*"([^"]*)"') { $c[$Matches[1]] = $Matches[2] }
    }
    $defaults = @{
        AWS_REGION = 'us-east-2'; STACK_NAME = 'swdv460'; HOME_IP = 'auto'; INSTRUCTOR_IP = '203.0.113.10'
        GITHUB_OWNER = 'jordan-rashid'; GITHUB_REPO = 'MU-DevOps-course-SWDV-460-1W-26-FA2'; GITHUB_BRANCH = 'main'
        STUDENT_NAME = 'Jordan Rashid'; INSTRUCTOR_NAME = 'Joseph Gradecki'
        REDHAT_INSTANCE_TYPE = 'auto'; WINDOWS_INSTANCE_TYPE = 'auto'; AVAILABILITY_ZONE = 'auto'
        ACCEPT_NEXUS_EULA = 'ask'; ENABLE_SSM = 'true'
    }
    foreach ($k in $defaults.Keys) { if (-not $c[$k]) { $c[$k] = $defaults[$k] } }
    return $c
}

# Rewrites KEY="value" in swdv460.config (adds the line if it is missing)
function Set-ConfigValue([string] $Key, [string] $Value) {
    $lines = @(Get-Content $ConfigFile)
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match "^\s*$Key\s*=") { $lines[$i] = "$Key=""$Value"""; $found = $true }
    }
    if (-not $found) { $lines += "$Key=""$Value""" }
    Set-Content -Path $ConfigFile -Value $lines -Encoding ASCII
    $script:C[$Key] = $Value
}

function New-Password {
    $chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789'
    $bytes = New-Object byte[] 18
    (New-Object Security.Cryptography.RNGCryptoServiceProvider).GetBytes($bytes)
    $pw = -join ($bytes | ForEach-Object { $chars[$_ % $chars.Length] })
    return ($pw.Substring(0, 8) + '-' + $pw.Substring(8, 8) + '.' + ($bytes[17] % 10))
}

# ------------------------------------------------------------------ running programs
# Runs a program; returns stdout lines. Stops on failure unless -AllowFail (then returns $null).
function Invoke-Native {
    param([string] $Exe, [string[]] $Arguments, [switch] $AllowFail)
    $all = & $Exe @Arguments 2>&1
    $code = $LASTEXITCODE
    $out = @($all | Where-Object { $_ -isnot [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" })
    $err = @($all | Where-Object { $_ -is   [System.Management.Automation.ErrorRecord] } | ForEach-Object { "$_" } |
             Where-Object { $_ -and $_ -ne 'System.Management.Automation.RemoteException' })
    $script:LastNativeError = ($err -join "`n")
    if ($code -ne 0) {
        if ($AllowFail) { return $null }
        Fail ("$Exe $($Arguments[0..1] -join ' ') failed (exit $code):`n" + ($err + $out -join "`n"))
    }
    return $out
}

function Invoke-Aws {
    param([string[]] $Arguments, [switch] $AllowFail)
    Invoke-Native 'aws' ($Arguments + @('--region', $C.AWS_REGION)) -AllowFail:$AllowFail
}

function Get-StackOutput([string] $Key) {
    if (-not $script:StackOutputs) {
        $json = (Invoke-Aws @('cloudformation', 'describe-stacks', '--stack-name', $C.STACK_NAME,
                 '--query', 'Stacks[0].Outputs', '--output', 'json')) -join "`n"
        $script:StackOutputs = @{}
        foreach ($o in ($json | ConvertFrom-Json)) { $script:StackOutputs[$o.OutputKey] = $o.OutputValue }
    }
    return $script:StackOutputs[$Key]
}

function Get-HttpCode([string] $Url) {
    try { return [int](Invoke-WebRequest -UseBasicParsing -Uri $Url -TimeoutSec 10).StatusCode }
    catch {
        if ($_.Exception.Response) { return [int] $_.Exception.Response.StatusCode }
        return 0
    }
}

function Get-BasicAuthHeader([string] $User, [string] $Password) {
    @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes("${User}:$Password")) }
}

# Web request that sends/receives UTF-8 (PowerShell 5.1 otherwise mangles non-ASCII text)
function Invoke-Http {
    param([string] $Method = 'GET', [string] $Uri, [hashtable] $Headers = @{}, $Body = $null,
          [string] $ContentType = 'application/json; charset=utf-8', $WebSession = $null, [switch] $Raw)
    $p = @{ UseBasicParsing = $true; Method = $Method; Uri = $Uri; Headers = $Headers; TimeoutSec = 60 }
    if ($WebSession) { $p.WebSession = $WebSession }
    if ($null -ne $Body) { $p.Body = [Text.Encoding]::UTF8.GetBytes([string] $Body); $p.ContentType = $ContentType }
    $resp = Invoke-WebRequest @p
    $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
    if ($Raw) { return $text }
    $t = $text.Trim()
    if ($t.StartsWith('{') -or $t.StartsWith('[')) { return ($t | ConvertFrom-Json) }
    return $text
}

function Update-SessionPath {
    $paths = @([Environment]::GetEnvironmentVariable('Path', 'Machine'), [Environment]::GetEnvironmentVariable('Path', 'User'),
               (Join-Path $env:ProgramFiles 'Amazon\AWSCLIV2'), (Join-Path $env:ProgramFiles 'Git\cmd'),
               (Join-Path $env:ProgramFiles 'GitHub CLI'))
    $env:Path = ($paths | Where-Object { $_ }) -join ';'
}

function Format-Elapsed([datetime] $Start) {
    $t = (Get-Date) - $Start
    return ('{0:00}:{1:00}' -f [math]::Floor($t.TotalMinutes), $t.Seconds)
}

# Parses JSON text; arrays come back as flat lists (PowerShell 5.1 returns them as one nested object)
function ConvertFrom-JsonList($Text) {
    if ($Text -is [array]) { $Text = $Text -join "`n" }
    $parsed = $Text | ConvertFrom-Json
    $list = @()
    foreach ($item in $parsed) { $list += $item }
    return ,$list
}
