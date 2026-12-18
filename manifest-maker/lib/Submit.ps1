# Validation and submission (git/gh) helpers.

function Test-ManifestFile {
    param(
        [string]$Path,
        [string]$AppName = ''
    )
    $result = [pscustomobject]@{
        Valid   = $false
        Errors  = [System.Collections.Generic.List[string]]::new()
        Checkver = $null
    }
    if (-not (Test-Path -LiteralPath $Path)) {
        $result.Errors.Add("文件不存在: $Path")
        return $result
    }
    try {
        $raw = [System.IO.File]::ReadAllText($Path)
        $json = $raw | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        $result.Errors.Add("JSON 解析失败: $($_.Exception.Message)")
        return $result
    }
    foreach ($req in 'version', 'homepage', 'license') {
        if (-not $json.PSObject.Properties[$req] -or [string]::IsNullOrWhiteSpace([string]$json.$req)) {
            $result.Errors.Add("缺少必填字段: $req")
        }
    }
    if ($json.license -and $json.license -is [string] -and -not $json.license.identifier) {
        # string license is valid per schema
    }
    if ($json.version -and ([string]$json.version -notmatch '^[A-Za-z0-9_.+\-]+$')) {
        $result.Errors.Add("version 包含非法字符: $($json.version)")
    }
    if ($json.architecture) {
        $hasUrl = $false
        foreach ($p in $json.architecture.PSObject.Properties) {
            if ($p.Value.url) { $hasUrl = $true }
        }
        if (-not $hasUrl -and -not $json.url) { $result.Errors.Add('没有 url') }
    }
    elseif (-not $json.url) {
        $result.Errors.Add('缺少 url')
    }
    if ($json.autoupdate) {
        $auArch = $json.autoupdate.architecture
        $hasAuUrl = $false
        if ($auArch) {
            foreach ($p in $auArch.PSObject.Properties) {
                if ($p.Value.url) { $hasAuUrl = $true }
            }
        }
        if (-not $hasAuUrl -and -not $json.autoupdate.url) { $result.Errors.Add('autoupdate 缺少 url') }
    }
    if ($json.checkver) {
        $cv = $json.checkver
        $known = @('github', 'commit', 'winget', 'psgallery', 'url', 'dynamic', 'redirect', 'from_installer', 'script', 'jsonpath', 'regex', 'xpath', 'max', 'reverse', 'replace', 'note')
        $hasSource = $false
        foreach ($k in 'github', 'commit', 'winget', 'psgallery', 'from_installer', 'dynamic', 'redirect', 'url', 'script') {
            if ($cv.PSObject.Properties[$k]) { $hasSource = $true }
        }
        if (-not $hasSource) { $result.Errors.Add('checkver 缺少有效的检查源') }
        if ($cv.winget) {
            if (-not $cv.winget.id) { $result.Errors.Add('checkver.winget 缺少 id') }
            if (-not $cv.winget.ext) { $result.Errors.Add('checkver.winget 缺少 ext') }
        }
    }
    else {
        $result.Errors.Add('缺少 checkver，CI 无法自动更新')
    }
    if ($json.autoupdate -and $json.checkver -and $json.checkver.winget) {
        $auArch = $json.autoupdate.architecture
        if ($auArch) {
            foreach ($p in $auArch.PSObject.Properties) {
                $h = $p.Value.hash
                if ($h -and $h.jsonpath -and $h.jsonpath -notmatch '^\$\.(x64|x86|arm64)_(machine|user)') {
                    $result.Errors.Add("$($p.Name) 的 autoupdate.hash.jsonpath 与 winget checkver 不兼容: $($h.jsonpath)")
                }
            }
        }
    }
    $result.Valid = ($result.Errors.Count -eq 0)
    return $result
}

function Test-ManifestCheckver {
    param(
        [string]$ManifestPath,
        [string]$ExpectedVersion = ''
    )
    $repoRoot = $script:RepoRoot
    $checkver = Join-Path $repoRoot 'bin\checkver.ps1'
    $pwsh = Get-PwshPath
    if (-not (Test-Path -LiteralPath $checkver) -or -not $pwsh) {
        return [pscustomobject]@{ Ran = $false; Passed = $false; Output = '找不到 bin/checkver.ps1 或 pwsh' }
    }
    $scoop = Get-ScoopPath
    if (-not $scoop) {
        return [pscustomobject]@{ Ran = $false; Passed = $false; Output = '找不到 scoop 命令，跳过 checkver 校验' }
    }
    $env:SCOOP_HOME = (& $scoop prefix scoop 2>$null | Select-Object -First 1)
    Push-Location $repoRoot
    try {
        $out = & $pwsh -NoProfile -File $checkver -App $ManifestPath 2>&1 | Out-String
        $code = $LASTEXITCODE
    }
    finally {
        Pop-Location
    }
    $passed = ($code -eq 0)
    if ($passed -and $ExpectedVersion) {
        if ($out -notmatch [regex]::Escape($ExpectedVersion)) {
            $passed = $false
        }
    }
    if ($out -match '(?im)^\s*\S+:\s+.*(timed out|not valid|couldn''t|failed|error|invalid)') {
        $passed = $false
    }
    return [pscustomobject]@{
        Ran    = $true
        Passed = $passed
        Output = $out.Trim()
        Exit   = $code
    }
}

function Invoke-Git {
    param(
        [string[]]$Arguments,
        [string]$WorkingDirectory = $script:RepoRoot,
        [switch]$AllowFail
    )
    $out = & git -C $WorkingDirectory @Arguments 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($code -ne 0 -and -not $AllowFail) {
        throw "git $($Arguments -join ' ') 失败 (exit $code):`n$($out.Trim())"
    }
    return [pscustomobject]@{ Exit = $code; Output = $out.Trim() }
}

function Get-OriginInfo {
    param([string]$RepoRoot = $script:RepoRoot)
    $urlResult = Invoke-Git -Arguments @('remote', 'get-url', 'origin') -WorkingDirectory $RepoRoot -AllowFail
    if ($urlResult.Exit -ne 0 -or -not $urlResult.Output) {
        return $null
    }
    $url = ($urlResult.Output -split "`n" | Select-Object -First 1).Trim()
    $slug = $null
    if ($url -match 'github\.com[:/]([^/\s]+)/([^/\s]+?)(?:\.git)?$') {
        $slug = "$($Matches[1])/$($Matches[2])"
    }
    $branchResult = Invoke-Git -Arguments @('rev-parse', '--abbrev-ref', 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
    $branch = if ($branchResult.Exit -eq 0) { ($branchResult.Output -split "`n" | Select-Object -First 1).Trim() } else { 'main' }
    if ($branch -eq 'HEAD') { $branch = 'main' }
    return [pscustomobject]@{
        Url    = $url
        Slug   = $slug
        Branch = $branch
    }
}

function Ensure-GitIdentity {
    param([string]$RepoRoot = $script:RepoRoot)
    $name = Invoke-Git -Arguments @('config', 'user.name') -WorkingDirectory $RepoRoot -AllowFail
    $email = Invoke-Git -Arguments @('config', 'user.email') -WorkingDirectory $RepoRoot -AllowFail
    if ($name.Exit -eq 0 -and $name.Output -and $email.Exit -eq 0 -and $email.Output) {
        return [pscustomobject]@{ Name = $name.Output; Email = $email.Output }
    }
    $auth = Get-GitHubAuthInfo
    if (-not $auth) {
        throw '未配置 git 身份且未登录 GitHub，无法提交。请运行 login 或设置 git config user.name/user.email。'
    }
    $login = $auth.Login
    $emailValue = "$login@users.noreply.github.com"
    try {
        $user = Invoke-GitHubRest -Endpoint "users/$login"
        if ($user -and $user.id) { $emailValue = "$($user.id)+$login@users.noreply.github.com" }
    }
    catch { }
    if (-not ($name.Exit -eq 0 -and $name.Output)) {
        Invoke-Git -Arguments @('config', 'user.name', $login) -WorkingDirectory $RepoRoot | Out-Null
    }
    else {
        $login = $name.Output
    }
    if (-not ($email.Exit -eq 0 -and $email.Output)) {
        Invoke-Git -Arguments @('config', 'user.email', $emailValue) -WorkingDirectory $RepoRoot | Out-Null
    }
    return [pscustomobject]@{ Name = $login; Email = $emailValue }
}

function Get-GitHubRepoPermissions {
    param([string]$Slug)
    $auth = Get-GitHubAuthInfo
    if (-not $auth) { return $null }
    try {
        $repo = Invoke-GitHubRest -Endpoint "repos/$Slug"
        if (-not $repo) { return $null }
        $perm = $repo.permissions
        $canPush = $false
        if ($perm -and ($perm.push -eq $true -or $perm.maintain -eq $true -or $perm.admin -eq $true)) { $canPush = $true }
        return [pscustomobject]@{
            CanPush   = $canPush
            Login     = $auth.Login
            FullName  = [string]$repo.full_name
            DefaultBranch = [string]$repo.default_branch
        }
    }
    catch {
        return $null
    }
}

function Test-WorkflowFilesTouched {
    param([string[]]$Paths)
    foreach ($p in $Paths) {
        $norm = $p -replace '\\', '/'
        if ($norm -match '(^|/)\.github/workflows/') { return $true }
    }
    return $false
}

function Invoke-SubmitManifest {
    param(
        [string]$ManifestPath,
        [string]$AppName,
        [string]$Version,
        [string]$Source,
        [string]$RepoRoot = $script:RepoRoot,
        [ValidateSet('auto', 'direct', 'pr')]
        [string]$Mode = 'auto',
        [switch]$DryRun,
        [switch]$NoCommit
    )
    $relPath = $ManifestPath
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\') + '\'
    $full = [System.IO.Path]::GetFullPath($ManifestPath)
    if ($full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $relPath = $full.Substring($rootFull.Length) -replace '\\', '/'
    }
    else {
        Write-WarnMsg "清单不在当前仓库内，无法直接提交: $ManifestPath"
        return $false
    }

    $origin = Get-OriginInfo -RepoRoot $RepoRoot
    if (-not $origin -or -not $origin.Slug) {
        Write-WarnMsg '当前目录不是 GitHub 仓库或未配置 origin remote，跳过提交。'
        return $false
    }
    $upstreamSlug = $origin.Slug
    $baseBranch = $origin.Branch

    if (-not (Show-GitHubAuthStatus)) {
        Write-WarnMsg '未登录 GitHub，跳过提交。可先运行 login 子命令。'
        return $false
    }
    $auth = Get-GitHubAuthInfo
    $identity = Ensure-GitIdentity -RepoRoot $RepoRoot
    Write-Info "Git 提交身份: $($identity.Name) <$($identity.Email)>"

    $readmeChanged = $false
    if (-not $DryRun -and -not $NoCommit) {
        $readmeBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'README.md') -WorkingDirectory $RepoRoot -AllowFail
        $appsBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'APPS.md') -WorkingDirectory $RepoRoot -AllowFail
        $readmeCleanBefore = (-not $readmeBefore.Output) -and (-not $appsBefore.Output)
        if (Update-ReadmeAppList) {
            $readmeChanged = $readmeCleanBefore
            if (-not $readmeCleanBefore) {
                Write-WarnMsg 'README.md / APPS.md 已有未提交改动，应用列表已更新但不会包含在本次提交中。'
            }
        }
    }

    $status = Invoke-Git -Arguments @('status', '--porcelain') -WorkingDirectory $RepoRoot
    if ($status.Output) {
        $dirty = @($status.Output -split "`n" | Where-Object { $_ -and ($_ -notmatch '^\?\? ') -and ($_ -notmatch '^\s*\S+\s+(README|APPS)\.md$') })
        if ($dirty.Count -gt 0) {
            Write-WarnMsg '仓库存在未提交的改动：'
            $dirty | ForEach-Object { Write-Info "  $_" }
            if (-not (Read-Confirm -Prompt '是否继续？未提交的改动不会被包含在本次提交中' -Default $true)) {
                return $false
            }
        }
    }

    $existing = $false
    $tracked = Invoke-Git -Arguments @('ls-files', '--error-unmatch', '--', $relPath) -WorkingDirectory $RepoRoot -AllowFail
    if ($tracked.Exit -eq 0) { $existing = $true }

    $commitMsg = if ($existing) { "${AppName}: update to version $Version" } else { "${AppName}: add version $Version" }

    if ($DryRun) {
        Write-Info "[DryRun] 将执行: git add $relPath && git commit -m `"$commitMsg`""
        Write-Info "[DryRun] 目标仓库: $upstreamSlug (分支 $baseBranch)，模式: $Mode"
        return $true
    }
    if ($NoCommit) {
        Write-Info "已跳过提交。清单文件: $full"
        return $true
    }

    $perms = Get-GitHubRepoPermissions -Slug $upstreamSlug
    $canPush = $perms -and $perms.CanPush
    $chosenMode = $Mode
    if ($Mode -eq 'auto') {
        $chosenMode = if ($canPush) { 'direct' } else { 'pr' }
    }
    if ($chosenMode -eq 'direct' -and -not $canPush) {
        Write-WarnMsg "当前账号 $($auth.Login) 对 $upstreamSlug 没有写权限，改用 Fork + Pull Request 模式。"
        $chosenMode = 'pr'
    }
    if ($chosenMode -eq 'pr') {
        if (Test-WorkflowFilesTouched -Paths @($relPath)) {
            Write-ErrorMsg 'Pull Request 模式不用于修改 .github/workflows 下的文件。'
            return $false
        }
    }

    $touchedWorkflow = Test-WorkflowFilesTouched -Paths @($relPath)
    if ($touchedWorkflow -and -not $auth.HasWorkflow) {
        Write-ErrorMsg "当前 GitHub 授权缺少 workflow scope，无法推送 $relPath。请先运行 login 刷新授权。"
        return $false
    }

    # Sync with upstream before committing.
    Write-Step '同步远端分支...'
    $fetch = Invoke-Git -Arguments @('fetch', 'origin') -WorkingDirectory $RepoRoot -AllowFail
    if ($fetch.Exit -ne 0) {
        Write-WarnMsg "git fetch 失败，将尝试继续: $($fetch.Output)"
    }
    $behind = Invoke-Git -Arguments @('rev-list', '--count', "HEAD..origin/$baseBranch") -WorkingDirectory $RepoRoot -AllowFail
    if ($behind.Exit -eq 0 -and [int]($behind.Output -replace '\D', '0') -gt 0) {
        $pull = Invoke-Git -Arguments @('pull', '--ff-only', 'origin', $baseBranch) -WorkingDirectory $RepoRoot -AllowFail
        if ($pull.Exit -ne 0) {
            Write-WarnMsg "无法快进到 origin/$baseBranch，请手动处理后再提交: $($pull.Output)"
            return $false
        }
    }

    Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '--', $relPath) -WorkingDirectory $RepoRoot | Out-Null
    $commitPaths = @($relPath)
    if ($readmeChanged) {
        foreach ($docRel in 'README.md', 'APPS.md') {
            $docFull = Join-Path $RepoRoot $docRel
            if (-not (Test-Path -LiteralPath $docFull)) { continue }
            $docDiff = Invoke-Git -Arguments @('status', '--porcelain', '--', $docRel) -WorkingDirectory $RepoRoot -AllowFail
            if ($docDiff.Output) {
                Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '--', $docRel) -WorkingDirectory $RepoRoot | Out-Null
                $commitPaths += $docRel
            }
        }
    }
    $staged = Invoke-Git -Arguments @('diff', '--cached', '--name-only') -WorkingDirectory $RepoRoot
    if (-not $staged.Output) {
        Write-WarnMsg '没有可提交的改动。'
        return $true
    }

    $bodyLines = @(
        "Automated manifest generation via manifest-maker ($Source)."
        ''
        "- App: $AppName"
        "- Version: $Version"
        "- Source: $Source"
    )
    $body = $bodyLines -join "`n"
    $commitArgs = @('-c', 'core.safecrlf=false', 'commit', '-m', $commitMsg, '-m', ($body + "`n`nCo-Authored-By: Claude Code <noreply@anthropic.com>"), '--') + $commitPaths
    $commit = Invoke-Git -Arguments $commitArgs -WorkingDirectory $RepoRoot
    Write-Ok "已提交: $commitMsg"

    if ($chosenMode -eq 'direct') {
        Write-Step "推送至 origin/$baseBranch ..."
        $push = Invoke-Git -Arguments @('push', 'origin', "HEAD:$baseBranch") -WorkingDirectory $RepoRoot -AllowFail
        if ($push.Exit -ne 0) {
            Write-ErrorMsg "推送失败: $($push.Output)"
            Write-Info '提交已在本地完成，可稍后手动执行 git push。'
            return $false
        }
        Write-Ok "已推送到 https://github.com/$upstreamSlug"
        return $true
    }

    # Fork + PR mode
    $gh = Get-GhExe
    if (-not $gh) {
        Write-ErrorMsg 'PR 模式需要 GitHub CLI (gh)。'
        return $false
    }
    $login = $auth.Login
    $forkSlug = "$login/$($upstreamSlug.Split('/')[1])"
    $branchName = "manifest-maker/" + ($AppName -replace '[^A-Za-z0-9._\-]', '-') + "-$Version"
    if ($branchName.Length -gt 90) { $branchName = $branchName.Substring(0, 90) }
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $branchName = "$branchName-$stamp"

    $currentBranch = $origin.Branch
    Invoke-Git -Arguments @('checkout', '-b', $branchName) -WorkingDirectory $RepoRoot | Out-Null

    Write-Step "检查 Fork: $forkSlug"
    $forkExists = $true
    $forkCheck = Invoke-Git -Arguments @('ls-remote', '--exit-code', "https://github.com/$forkSlug.git", 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
    if ($forkCheck.Exit -ne 0) {
        $forkExists = $false
        Write-Step "创建 Fork: $forkSlug ..."
        $forkOut = & $gh repo fork $upstreamSlug --clone=false --remote=false 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-ErrorMsg "创建 Fork 失败: $($forkOut.Trim())"
            return $false
        }
        # Fork creation can take a moment to become available.
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Seconds 2
            $chk = Invoke-Git -Arguments @('ls-remote', '--exit-code', "https://github.com/$forkSlug.git", 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
            if ($chk.Exit -eq 0) { $forkExists = $true; break }
        }
        if (-not $forkExists) {
            Write-WarnMsg "Fork $forkSlug 尚未就绪，请稍后重试。"
            return $false
        }
    }

    Write-Step "推送分支到 Fork: $branchName ..."
    $pushUrl = "https://github.com/$forkSlug.git"
    $push = Invoke-Git -Arguments @('push', $pushUrl, "${branchName}:refs/heads/$branchName") -WorkingDirectory $RepoRoot -AllowFail
    if ($push.Exit -ne 0) {
        Write-ErrorMsg "推送到 Fork 失败: $($push.Output)"
        Write-Info "当前位于分支 $branchName，可修复后手动推送并创建 PR。"
        return $false
    }
    Write-Ok "分支已推送到 $forkSlug"

    $prTitle = $commitMsg
    $prBody = @(
        $body
        ''
        "Branch: ``$branchName``"
        ''
        'Generated with [manifest-maker](https://github.com/' + $upstreamSlug + '/tree/' + $baseBranch + '/manifest-maker).'
        ''
        '🤖 Generated with [Claude Code](https://claude.com/claude-code)'
    ) -join "`n"
    Write-Step '创建 Pull Request ...'
    $prOut = & $gh pr create --repo $upstreamSlug --base $baseBranch --head "${login}:$branchName" --title $prTitle --body $prBody 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-ErrorMsg "创建 PR 失败: $($prOut.Trim())"
        Write-Info "分支已推送，可访问 https://github.com/$forkSlug 手动创建 PR。"
        return $false
    }
    $prUrl = ($prOut -split "`n" | Where-Object { $_ -match 'https://github\.com/' } | Select-Object -Last 1)
    if (-not $prUrl) { $prUrl = $prOut.Trim() }
    Write-Ok "Pull Request 已创建: $prUrl"
    # Return to the original branch for local convenience.
    Invoke-Git -Arguments @('checkout', $currentBranch) -WorkingDirectory $RepoRoot -AllowFail | Out-Null
    return $true
}

function Invoke-SubmitDelete {
    param(
        [string[]]$RelativePaths,
        [string]$RepoRoot = $script:RepoRoot,
        [ValidateSet('auto', 'direct', 'pr')]
        [string]$Mode = 'auto',
        [switch]$DryRun,
        [switch]$NoCommit
    )
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\') + '\'
    $paths = [System.Collections.Generic.List[string]]::new()
    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($p in $RelativePaths) {
        $full = [System.IO.Path]::GetFullPath($p)
        if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-WarnMsg "路径不在当前仓库内，无法提交: $p"
            return $false
        }
        $rel = $full.Substring($rootFull.Length) -replace '\\', '/'
        if ($rel -notmatch '^bucket/.+\.json$') {
            Write-WarnMsg "只能删除 bucket/ 下的 manifest 文件: $rel"
            return $false
        }
        if (-not $paths.Contains($rel)) {
            $paths.Add($rel)
            $names.Add([System.IO.Path]::GetFileNameWithoutExtension($rel))
        }
    }
    if ($paths.Count -eq 0) {
        Write-WarnMsg '没有要删除的文件。'
        return $false
    }

    $origin = Get-OriginInfo -RepoRoot $RepoRoot
    if (-not $origin -or -not $origin.Slug) {
        Write-WarnMsg '当前目录不是 GitHub 仓库或未配置 origin remote，跳过提交。'
        return $false
    }
    $upstreamSlug = $origin.Slug
    $baseBranch = $origin.Branch

    if (-not (Show-GitHubAuthStatus)) {
        Write-WarnMsg '未登录 GitHub，跳过提交。可先运行 login 子命令。'
        return $false
    }
    $auth = Get-GitHubAuthInfo
    $identity = Ensure-GitIdentity -RepoRoot $RepoRoot
    Write-Info "Git 提交身份: $($identity.Name) <$($identity.Email)>"

    $readmeCleanBefore = $false
    if (-not $DryRun -and -not $NoCommit) {
        $readmeBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'README.md') -WorkingDirectory $RepoRoot -AllowFail
        $appsBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'APPS.md') -WorkingDirectory $RepoRoot -AllowFail
        $readmeCleanBefore = (-not $readmeBefore.Output) -and (-not $appsBefore.Output)
    }

    $status = Invoke-Git -Arguments @('status', '--porcelain') -WorkingDirectory $RepoRoot
    if ($status.Output -and -not $DryRun) {
        $dirty = @($status.Output -split "`n" | Where-Object { $_ -and ($_ -notmatch '^\?\? ') -and ($_ -notmatch '^\s*\S+\s+(README|APPS)\.md$') })
        if ($dirty.Count -gt 0) {
            Write-WarnMsg '仓库存在未提交的改动：'
            $dirty | ForEach-Object { Write-Info "  $_" }
            if (-not (Read-Confirm -Prompt '是否继续？未提交的改动不会被包含在本次提交中' -Default $true)) {
                return $false
            }
        }
    }

    $commitMsg = if ($names.Count -eq 1) { "$($names[0]): remove" } else { "Remove $($names.Count) manifests" }
    $bodyLines = @(
        'Automated manifest removal via manifest-maker.'
        ''
        '- Removed: ' + ($names -join ', ')
    )
    $body = $bodyLines -join "`n"

    if ($DryRun) {
        foreach ($rel in $paths) { Write-Info "[DryRun] 将删除: $rel" }
        Write-Info "[DryRun] 将执行: git rm $($paths -join ' ') && git commit -m `"$commitMsg`""
        Write-Info "[DryRun] 目标仓库: $upstreamSlug (分支 $baseBranch)，模式: $Mode"
        return $true
    }
    if ($NoCommit) {
        Write-Info '已跳过提交。'
        return $true
    }

    $perms = Get-GitHubRepoPermissions -Slug $upstreamSlug
    $canPush = $perms -and $perms.CanPush
    $chosenMode = $Mode
    if ($Mode -eq 'auto') {
        $chosenMode = if ($canPush) { 'direct' } else { 'pr' }
    }
    if ($chosenMode -eq 'direct' -and -not $canPush) {
        Write-WarnMsg "当前账号 $($auth.Login) 对 $upstreamSlug 没有写权限，改用 Fork + Pull Request 模式。"
        $chosenMode = 'pr'
    }

    # Sync with upstream before committing.
    Write-Step '同步远端分支...'
    $fetch = Invoke-Git -Arguments @('fetch', 'origin') -WorkingDirectory $RepoRoot -AllowFail
    if ($fetch.Exit -ne 0) {
        Write-WarnMsg "git fetch 失败，将尝试继续: $($fetch.Output)"
    }
    $behind = Invoke-Git -Arguments @('rev-list', '--count', "HEAD..origin/$baseBranch") -WorkingDirectory $RepoRoot -AllowFail
    if ($behind.Exit -eq 0 -and [int]($behind.Output -replace '\D', '0') -gt 0) {
        $pull = Invoke-Git -Arguments @('pull', '--ff-only', 'origin', $baseBranch) -WorkingDirectory $RepoRoot -AllowFail
        if ($pull.Exit -ne 0) {
            Write-WarnMsg "无法快进到 origin/$baseBranch，请手动处理后再提交: $($pull.Output)"
            return $false
        }
    }

    $existing = [System.Collections.Generic.List[string]]::new()
    foreach ($rel in $paths) {
        $tracked = Invoke-Git -Arguments @('ls-files', '--error-unmatch', '--', $rel) -WorkingDirectory $RepoRoot -AllowFail
        if ($tracked.Exit -eq 0) {
            $existing.Add($rel)
            Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'rm', '--', $rel) -WorkingDirectory $RepoRoot | Out-Null
        }
        else {
            $full = Join-Path $RepoRoot ($rel -replace '/', '\')
            if (Test-Path -LiteralPath $full) { Remove-Item -LiteralPath $full -Force }
        }
    }
    if ($existing.Count -eq 0) {
        Write-WarnMsg '这些文件未被 git 跟踪，没有可提交的改动。'
        return $true
    }
    foreach ($rel in $paths) {
        $full = Join-Path $RepoRoot ($rel -replace '/', '\')
        Remove-EmptyParentDirectories -Path $full -RepoRoot $RepoRoot
    }
    $readmeChanged = $false
    if (Update-ReadmeAppList) {
        $readmeChanged = $readmeCleanBefore
        if (-not $readmeCleanBefore) {
            Write-WarnMsg 'README.md 已有未提交改动，应用列表已更新但不会包含在本次提交中。'
        }
    }
    $commitPaths = @($existing.ToArray())
    if ($readmeChanged) {
        foreach ($docRel in 'README.md', 'APPS.md') {
            $docFull = Join-Path $RepoRoot $docRel
            if (-not (Test-Path -LiteralPath $docFull)) { continue }
            $docDiff = Invoke-Git -Arguments @('status', '--porcelain', '--', $docRel) -WorkingDirectory $RepoRoot -AllowFail
            if ($docDiff.Output) {
                Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '--', $docRel) -WorkingDirectory $RepoRoot | Out-Null
                $commitPaths += $docRel
            }
        }
    }
    $staged = Invoke-Git -Arguments @('diff', '--cached', '--name-only') -WorkingDirectory $RepoRoot
    if (-not $staged.Output) {
        Write-WarnMsg '没有可提交的改动。'
        return $true
    }

    $commitArgs = @('-c', 'core.safecrlf=false', 'commit', '-m', $commitMsg, '-m', ($body + "`n`nCo-Authored-By: Claude Code <noreply@anthropic.com>"), '--') + $commitPaths
    Invoke-Git -Arguments $commitArgs -WorkingDirectory $RepoRoot | Out-Null
    Write-Ok "已提交: $commitMsg"

    if ($chosenMode -eq 'direct') {
        Write-Step "推送至 origin/$baseBranch ..."
        $push = Invoke-Git -Arguments @('push', 'origin', "HEAD:$baseBranch") -WorkingDirectory $RepoRoot -AllowFail
        if ($push.Exit -ne 0) {
            Write-ErrorMsg "推送失败: $($push.Output)"
            Write-Info '提交已在本地完成，可稍后手动执行 git push。'
            return $false
        }
        Write-Ok "已推送到 https://github.com/$upstreamSlug"
        return $true
    }

    # Fork + PR mode
    $gh = Get-GhExe
    if (-not $gh) {
        Write-ErrorMsg 'PR 模式需要 GitHub CLI (gh)。'
        return $false
    }
    $login = $auth.Login
    $forkSlug = "$login/$($upstreamSlug.Split('/')[1])"
    $branchSlug = if ($names.Count -eq 1) { $names[0] } else { "remove-$($names.Count)-manifests" }
    $branchName = "manifest-maker/" + ($branchSlug -replace '[^A-Za-z0-9._\-]', '-') + "-" + (Get-Date -Format 'yyyyMMdd-HHmmss')
    if ($branchName.Length -gt 90) { $branchName = $branchName.Substring(0, 90) }

    $currentBranch = $origin.Branch
    Invoke-Git -Arguments @('checkout', '-b', $branchName) -WorkingDirectory $RepoRoot | Out-Null

    Write-Step "检查 Fork: $forkSlug"
    $forkExists = $true
    $forkCheck = Invoke-Git -Arguments @('ls-remote', '--exit-code', "https://github.com/$forkSlug.git", 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
    if ($forkCheck.Exit -ne 0) {
        $forkExists = $false
        Write-Step "创建 Fork: $forkSlug ..."
        $forkOut = & $gh repo fork $upstreamSlug --clone=false --remote=false 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) {
            Write-ErrorMsg "创建 Fork 失败: $($forkOut.Trim())"
            return $false
        }
        for ($i = 0; $i -lt 10; $i++) {
            Start-Sleep -Seconds 2
            $chk = Invoke-Git -Arguments @('ls-remote', '--exit-code', "https://github.com/$forkSlug.git", 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
            if ($chk.Exit -eq 0) { $forkExists = $true; break }
        }
        if (-not $forkExists) {
            Write-WarnMsg "Fork $forkSlug 尚未就绪，请稍后重试。"
            return $false
        }
    }

    Write-Step "推送分支到 Fork: $branchName ..."
    $pushUrl = "https://github.com/$forkSlug.git"
    $push = Invoke-Git -Arguments @('push', $pushUrl, "${branchName}:refs/heads/$branchName") -WorkingDirectory $RepoRoot -AllowFail
    if ($push.Exit -ne 0) {
        Write-ErrorMsg "推送到 Fork 失败: $($push.Output)"
        Write-Info "当前位于分支 $branchName，可修复后手动推送并创建 PR。"
        return $false
    }
    Write-Ok "分支已推送到 $forkSlug"

    $prBody = @(
        $body
        ''
        "Branch: ``$branchName``"
        ''
        'Generated with [manifest-maker](https://github.com/' + $upstreamSlug + '/tree/' + $baseBranch + '/manifest-maker).'
        ''
        '🤖 Generated with [Claude Code](https://claude.com/claude-code)'
    ) -join "`n"
    Write-Step '创建 Pull Request ...'
    $prOut = & $gh pr create --repo $upstreamSlug --base $baseBranch --head "${login}:$branchName" --title $commitMsg --body $prBody 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-ErrorMsg "创建 PR 失败: $($prOut.Trim())"
        Write-Info "分支已推送，可访问 https://github.com/$forkSlug 手动创建 PR。"
        return $false
    }
    $prUrl = ($prOut -split "`n" | Where-Object { $_ -match 'https://github\.com/' } | Select-Object -Last 1)
    if (-not $prUrl) { $prUrl = $prOut.Trim() }
    Write-Ok "Pull Request 已创建: $prUrl"
    Invoke-Git -Arguments @('checkout', $currentBranch) -WorkingDirectory $RepoRoot -AllowFail | Out-Null
    return $true
}
