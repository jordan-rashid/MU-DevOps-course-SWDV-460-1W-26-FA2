# SWDV 460 - pushes this kit to the GitHub repo, manages the webhook, pushes a trigger commit.

function Get-GitHubRepoInfo {
    $json = Invoke-Native 'gh' @('api', "repos/$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)") -AllowFail
    if ($null -eq $json) { return $null }
    return (($json -join "`n") | ConvertFrom-Json)
}

function Invoke-Git([string[]] $Arguments, [switch] $AllowFail) {
    Invoke-Native 'git' (@('-C', $script:WorkTree) + $Arguments) -AllowFail:$AllowFail
}

function Publish-KitToGitHub {
    $repo = "$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)"
    Info "Publishing this kit to https://github.com/$repo"
    $info = Get-GitHubRepoInfo
    if (-not $info) {
        if ($GitHubLogin -ne $C.GITHUB_OWNER) { Fail "Repo $repo was not found, or $GitHubLogin cannot see it." }
        Note "Creating public repo $repo"
        $null = Invoke-Native 'gh' @('repo', 'create', $repo, '--public', '--description', 'SWDV 460 - AWS, gcc, Jenkins and NexusOSS')
        $info = Get-GitHubRepoInfo
    }
    if ($info.private) {
        Warn "$repo is private. The servers and Jenkins download from it without a password, so it must be public."
        $answer = Read-Host '    Make it public now? Type yes or no'
        if ($answer -ne 'yes') { Fail 'The repo must be public for this kit. Nothing was changed.' }
        $null = Invoke-Native 'gh' @('repo', 'edit', $repo, '--visibility', 'public', '--accept-visibility-change-consequences')
        Note 'Repo is now public'
    }
    if (-not $info.permissions.push) { Fail "$GitHubLogin cannot push to $repo." }
    $script:CanManageHooks = [bool] $info.permissions.admin

    $branches = ((Invoke-Native 'gh' @('api', "repos/$repo/branches")) -join "`n") | ConvertFrom-Json
    $isEmpty  = (@($branches).Count -eq 0)
    if (-not $isEmpty -and $info.default_branch -and $info.default_branch -ne $C.GITHUB_BRANCH) {
        Note "Using the repo's default branch '$($info.default_branch)'"
        Set-ConfigValue 'GITHUB_BRANCH' $info.default_branch
    }
    $branch = $C.GITHUB_BRANCH

    # Work in this folder if it already is a clone of the repo; otherwise in a private clone
    $script:WorkTree = $Root
    $remote = Invoke-Native 'git' @('-C', $Root, 'remote', 'get-url', 'origin') -AllowFail
    $inRepo = ($remote -and (($remote -join '') -match [regex]::Escape("$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)")))
    if (-not $inRepo) {
        $script:WorkTree = Join-Path $env:LOCALAPPDATA 'swdv460\repo'
        if (Test-Path (Join-Path $WorkTree '.git')) {
            $null = Invoke-Git @('fetch', 'origin') -AllowFail
            if (-not $isEmpty) { $null = Invoke-Git @('reset', '--hard', "origin/$branch") }
        } else {
            if (Test-Path $WorkTree) { Remove-Item $WorkTree -Recurse -Force }
            New-Item -ItemType Directory -Force -Path (Split-Path $WorkTree) | Out-Null
            $null = Invoke-Native 'git' @('clone', "https://github.com/$repo.git", $WorkTree)
        }
        if ($isEmpty) { $null = Invoke-Git @('checkout', '-B', $branch) }
        # Copy the kit, leaving out secrets and local output
        $null = & robocopy.exe $Root $WorkTree /E /NFL /NDL /NJH /NJS /NP `
                  /XD (Join-Path $Root '.git') (Join-Path $Root 'keys') (Join-Path $Root 'proof') (Join-Path $Root 'build') `
                  /XF swdv460.config swdv460.config.txt ACCESS-INFO.md *.pem
        if ($LASTEXITCODE -ge 8) { Fail "Copying the kit into $WorkTree failed (robocopy $LASTEXITCODE)" }
    }

    $email = Invoke-Git @('config', 'user.email') -AllowFail
    if (-not $email) {
        $me = ((Invoke-Native 'gh' @('api', 'user')) -join "`n") | ConvertFrom-Json
        $null = Invoke-Git @('config', 'user.name', $(if ($me.name) { $me.name } else { $me.login }))
        $null = Invoke-Git @('config', 'user.email', "$($me.id)+$($me.login)@users.noreply.github.com")
    }

    $null = Invoke-Git @('add', '-A')
    $changes = Invoke-Git @('status', '--porcelain')
    if ($changes) {
        $null = Invoke-Git @('commit', '-m', 'SWDV 460 automation kit: AWS, gcc, Jenkins, NexusOSS')
    }
    $ahead = $isEmpty -or (Invoke-Git @('rev-list', "origin/$branch..HEAD") -AllowFail)
    if ($ahead) {
        $pushed = Invoke-Git @('push', 'origin', "HEAD:refs/heads/$branch") -AllowFail
        if ($null -eq $pushed) {
            $null = Invoke-Git @('pull', '--rebase', 'origin', $branch)
            $null = Invoke-Git @('push', 'origin', "HEAD:refs/heads/$branch")
        }
        Note "Pushed to $branch"
    } else {
        Note 'GitHub already has the latest kit'
    }
}

function Set-GitHubWebhook([string] $HookUrl) {
    $repo = "$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)"
    if (-not $CanManageHooks) { Warn "You are not an admin of $repo; ask the owner to add a push webhook to $HookUrl"; return }
    $hooks = @(((Invoke-Native 'gh' @('api', "repos/$repo/hooks")) -join "`n") | ConvertFrom-Json)
    # Remove webhooks left over from earlier deployments (old IP addresses)
    foreach ($h in $hooks) {
        if ($h.config.url -like '*:8080/github-webhook/' -and $h.config.url -ne $HookUrl) {
            $null = Invoke-Native 'gh' @('api', '-X', 'DELETE', "repos/$repo/hooks/$($h.id)")
            Note "Removed old webhook $($h.config.url)"
        }
    }
    $existing = $hooks | Where-Object { $_.config.url -eq $HookUrl } | Select-Object -First 1
    if ($existing) { $script:HookId = $existing.id; Note "Webhook already set: $HookUrl"; return }
    $created = ((Invoke-Native 'gh' @('api', "repos/$repo/hooks", '-f', 'name=web', '-F', 'active=true',
                 '-f', 'events[]=push', '-f', "config[url]=$HookUrl", '-f', 'config[content_type]=json',
                 '-f', 'config[insecure_ssl]=0')) -join "`n") | ConvertFrom-Json
    $script:HookId = $created.id
    Note "Created push webhook -> $HookUrl"
}

function Remove-GitHubWebhooks {
    $repo = "$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)"
    $json = Invoke-Native 'gh' @('api', "repos/$repo/hooks") -AllowFail
    if ($null -eq $json) { return }
    foreach ($h in @(($json -join "`n") | ConvertFrom-Json)) {
        if ($h.config.url -like '*:8080/github-webhook/') {
            $null = Invoke-Native 'gh' @('api', '-X', 'DELETE', "repos/$repo/hooks/$($h.id)") -AllowFail
            Note "Removed webhook $($h.config.url)"
        }
    }
}

function Push-TriggerCommit {
    $null = Invoke-Git @('commit', '--allow-empty', '-m', "Trigger SWDV 460 automated Jenkins build ($(Get-Date -Format s))")
    $null = Invoke-Git @('push', 'origin', "HEAD:refs/heads/$($C.GITHUB_BRANCH)")
}

function Get-WebhookDeliveries {
    if (-not $script:HookId) { return @() }
    $json = Invoke-Native 'gh' @('api', "repos/$($C.GITHUB_OWNER)/$($C.GITHUB_REPO)/hooks/$HookId/deliveries") -AllowFail
    if ($null -eq $json) { return @() }
    return @(($json -join "`n") | ConvertFrom-Json)
}
