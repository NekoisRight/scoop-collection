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
        if (-not $json.PSObject.Properties[$req] -or $null -eq $json.$req) {
            $result.Errors.Add("缺少必填字段: $req")
            continue
        }
        if ($req -eq 'license') {
            if ($json.license -is [string]) {
                if ([string]::IsNullOrWhiteSpace($json.license)) { $result.Errors.Add('缺少必填字段: license') }
            }
            elseif ([string]::IsNullOrWhiteSpace([string]$json.license.identifier) -and [string]::IsNullOrWhiteSpace([string]$json.license.url)) {
                $result.Errors.Add('license 缺少 identifier 或 url')
            }
        }
        elseif ([string]::IsNullOrWhiteSpace([string]$json.$req)) {
            $result.Errors.Add("缺少必填字段: $req")
        }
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

function Publish-PullRequest {
    param(
        [string]$UpstreamSlug,
        [string]$BaseBranch,
        [string]$BranchName,
        [string]$CommitMsg,
        [string]$Body,
        [string]$RepoRoot = $script:RepoRoot
    )
    $gh = Get-GhExe
    if (-not $gh) {
        Write-ErrorMsg 'PR 模式需要 GitHub CLI (gh)。'
        return $false
    }
    $auth = Get-GitHubAuthInfo
    if (-not $auth) {
        Write-ErrorMsg '未登录 GitHub。'
        return $false
    }
    $login = $auth.Login
    $forkSlug = "$login/$($UpstreamSlug.Split('/')[1])"
    Write-Step "检查 Fork: $forkSlug"
    $forkExists = $true
    $forkCheck = Invoke-Git -Arguments @('ls-remote', '--exit-code', "https://github.com/$forkSlug.git", 'HEAD') -WorkingDirectory $RepoRoot -AllowFail
    if ($forkCheck.Exit -ne 0) {
        $forkExists = $false
        Write-Step "创建 Fork: $forkSlug ..."
        $forkOut = & $gh repo fork $UpstreamSlug --clone=false --remote=false 2>&1 | Out-String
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

    Write-Step "推送分支到 Fork: $BranchName ..."
    $pushUrl = "https://github.com/$forkSlug.git"
    $push = Invoke-Git -Arguments @('push', $pushUrl, "${BranchName}:refs/heads/$BranchName") -WorkingDirectory $RepoRoot -AllowFail
    if ($push.Exit -ne 0) {
        Write-ErrorMsg "推送到 Fork 失败: $($push.Output)"
        Write-Info "当前位于分支 $BranchName，可修复后手动推送并创建 PR。"
        return $false
    }
    Write-Ok "分支已推送到 $forkSlug"

    $prBody = @(
        $Body
        ''
        "Branch: ``$BranchName``"
        ''
        'Generated with [manifest-maker](https://github.com/' + $UpstreamSlug + '/tree/' + $BaseBranch + '/manifest-maker).'
    ) -join "`n"
    Write-Step '创建 Pull Request ...'
    $prOut = & $gh pr create --repo $UpstreamSlug --base $BaseBranch --head "${login}:$BranchName" --title $CommitMsg --body $prBody 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) {
        Write-ErrorMsg "创建 PR 失败: $($prOut.Trim())"
        Write-Info "分支已推送，可访问 https://github.com/$forkSlug 手动创建 PR。"
        return $false
    }
    $prUrl = ($prOut -split "`n" | Where-Object { $_ -match 'https://github\.com/' } | Select-Object -Last 1)
    if (-not $prUrl) { $prUrl = $prOut.Trim() }
    Write-Ok "Pull Request 已创建: $prUrl"
    return $true
}

function Invoke-SubmitChanges {
    param(
        [object[]]$Items,
        [string]$RepoRoot = $script:RepoRoot,
        [ValidateSet('auto', 'direct', 'pr')]
        [string]$Mode = 'auto',
        [switch]$DryRun,
        [switch]$NoCommit
    )
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\') + '\'
    $norm = [System.Collections.Generic.List[object]]::new()
    $seen = @{}
    foreach ($it in $Items) {
        $rawPath = if ($it.Path) { $it.Path } elseif ($it.ManifestPath) { $it.ManifestPath } else { $it.FullPath }
        if (-not $rawPath) { continue }
        $full = [System.IO.Path]::GetFullPath([string]$rawPath)
        if (-not $full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            Write-WarnMsg "路径不在当前仓库内，无法提交: $rawPath"
            return $false
        }
        $rel = $full.Substring($rootFull.Length) -replace '\\', '/'
        if ($rel -notmatch '^bucket/.+\.json$') {
            Write-WarnMsg "只能提交 bucket/ 下的 manifest 文件: $rel"
            return $false
        }
        if ($seen.ContainsKey($rel)) { continue }
        $seen[$rel] = $true
        $kind = if ($it.Kind -eq 'delete') { 'delete' } else { 'upsert' }
        $name = if ($it.AppName) { [string]$it.AppName } else { [System.IO.Path]::GetFileNameWithoutExtension($rel) }
        $norm.Add([pscustomobject]@{
                RelativePath = $rel
                FullPath     = $full
                AppName      = $name
                Version      = [string]$it.Version
                Source       = [string]$it.Source
                Kind         = $kind
            })
    }
    if ($norm.Count -eq 0) {
        Write-WarnMsg '没有要提交的文件。'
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

    # Determine add / update / delete for each item.
    $adds = [System.Collections.Generic.List[object]]::new()
    $updates = [System.Collections.Generic.List[object]]::new()
    $removes = [System.Collections.Generic.List[object]]::new()
    foreach ($item in $norm) {
        if ($item.Kind -eq 'delete') {
            $removes.Add($item)
            continue
        }
        $tracked = Invoke-Git -Arguments @('ls-files', '--error-unmatch', '--', $item.RelativePath) -WorkingDirectory $RepoRoot -AllowFail
        if ($tracked.Exit -eq 0) {
            $item.Kind = 'update'
            $updates.Add($item)
        }
        else {
            $item.Kind = 'add'
            $adds.Add($item)
        }
    }

    $readmeCleanBefore = $false
    if (-not $DryRun -and -not $NoCommit) {
        $readmeBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'README.md') -WorkingDirectory $RepoRoot -AllowFail
        $appsBefore = Invoke-Git -Arguments @('status', '--porcelain', '--', 'APPS.md') -WorkingDirectory $RepoRoot -AllowFail
        $readmeCleanBefore = (-not $readmeBefore.Output) -and (-not $appsBefore.Output)
    }

    $status = Invoke-Git -Arguments @('status', '--porcelain', '-uall') -WorkingDirectory $RepoRoot
    if ($status.Output -and -not $DryRun) {
        $dirty = @()
        foreach ($line in ($status.Output -split "`n")) {
            if (-not $line -or $line.Length -lt 4) { continue }
            $p = $line.Substring(3).Trim().Trim('"') -replace '\\', '/'
            if ($p -match '^(README|APPS)\.md$') { continue }
            if ($seen.ContainsKey($p)) { continue }
            $dirty += $line
        }
        if ($dirty.Count -gt 0) {
            Write-WarnMsg '仓库存在未提交的改动：'
            $dirty | ForEach-Object { Write-Info "  $_" }
            if (-not (Read-Confirm -Prompt '是否继续？未提交的改动不会被包含在本次提交中' -Default $true)) {
                return $false
            }
        }
    }

    # Commit message and body.
    $commitMsg = ''
    $body = ''
    $isSingleUpsert = ($norm.Count -eq 1 -and $norm[0].Kind -ne 'delete')
    $isSingleDelete = ($norm.Count -eq 1 -and $norm[0].Kind -eq 'delete')
    if ($isSingleUpsert) {
        $item = $norm[0]
        $commitMsg = if ($item.Kind -eq 'update') { "$($item.AppName): update to version $($item.Version)" } else { "$($item.AppName): add version $($item.Version)" }
        $body = @(
            "Automated manifest generation via manifest-maker ($($item.Source))."
            ''
            "- App: $($item.AppName)"
            "- Version: $($item.Version)"
            "- Source: $($item.Source)"
        ) -join "`n"
    }
    elseif ($isSingleDelete) {
        $item = $norm[0]
        $commitMsg = "$($item.AppName): remove"
        $body = @(
            'Automated manifest removal via manifest-maker.'
            ''
            "- Removed: $($item.AppName)"
        ) -join "`n"
    }
    else {
        $parts = @()
        if ($adds.Count -gt 0) { $parts += "add $($adds.Count)" }
        if ($updates.Count -gt 0) { $parts += "update $($updates.Count)" }
        if ($removes.Count -gt 0) { $parts += "remove $($removes.Count)" }
        if ($adds.Count -gt 0 -and $updates.Count -eq 0 -and $removes.Count -eq 0) {
            $commitMsg = "Add $($adds.Count) manifests"
        }
        elseif ($updates.Count -gt 0 -and $adds.Count -eq 0 -and $removes.Count -eq 0) {
            $commitMsg = "Update $($updates.Count) manifests"
        }
        elseif ($removes.Count -gt 0 -and $adds.Count -eq 0 -and $updates.Count -eq 0) {
            $commitMsg = "Remove $($removes.Count) manifests"
        }
        else {
            $commitMsg = "Update manifests ($($parts -join ', '))"
        }
        $bodyLines = [System.Collections.Generic.List[string]]::new()
        $bodyLines.Add('Automated manifest update via manifest-maker.')
        $bodyLines.Add('')
        foreach ($item in $adds) { $bodyLines.Add("- App: $($item.AppName) $($item.Version) ($($item.Source), add)") }
        foreach ($item in $updates) { $bodyLines.Add("- App: $($item.AppName) $($item.Version) ($($item.Source), update)") }
        foreach ($item in $removes) { $bodyLines.Add("- Removed: $($item.AppName)") }
        $body = $bodyLines -join "`n"
    }

    if ($DryRun) {
        foreach ($item in $norm) {
            if ($item.Kind -eq 'delete') { Write-Info "[DryRun] 将删除: $($item.RelativePath)" }
            else { Write-Info "[DryRun] 将写入并提交: $($item.RelativePath)" }
        }
        Write-Info "[DryRun] 将执行: git commit -m `"$commitMsg`""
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
    $relPaths = @($norm | ForEach-Object { $_.RelativePath })
    if ($chosenMode -eq 'pr') {
        if (Test-WorkflowFilesTouched -Paths $relPaths) {
            Write-ErrorMsg 'Pull Request 模式不用于修改 .github/workflows 下的文件。'
            return $false
        }
    }
    $touchedWorkflow = Test-WorkflowFilesTouched -Paths $relPaths
    if ($touchedWorkflow -and -not $auth.HasWorkflow) {
        Write-ErrorMsg "当前 GitHub 授权缺少 workflow scope，无法推送 $($relPaths -join ', ')。请先运行 login 刷新授权。"
        return $false
    }

    # Sync with upstream before committing.
    Write-Step '同步远端分支...'
    $fetch = Invoke-Git -Arguments @('fetch', 'origin') -WorkingDirectory $RepoRoot -AllowFail
    if ($fetch.Exit -ne 0) {
        Write-WarnMsg "git fetch 失败，将尝试继续: $($fetch.Output)"
    }
    $behind = Invoke-Git -Arguments @('rev-list', '--count', "HEAD..origin/$baseBranch") -WorkingDirectory $RepoRoot -AllowFail
    if ($behind.Exit -eq 0 -and [int]($behind.Output -replace '\D', '') -gt 0) {
        $pull = Invoke-Git -Arguments @('pull', '--ff-only', 'origin', $baseBranch) -WorkingDirectory $RepoRoot -AllowFail
        if ($pull.Exit -ne 0) {
            Write-WarnMsg "无法快进到 origin/$baseBranch，请手动处理后再提交: $($pull.Output)"
            return $false
        }
    }

    $currentBranch = $origin.Branch
    $branchName = ''
    $createdPrBranch = $false
    try {
        if ($chosenMode -eq 'pr') {
            $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
            if ($isSingleUpsert) {
                $item = $norm[0]
                $branchSlug = "$($item.AppName)-$($item.Version)"
            }
            elseif ($isSingleDelete) {
                $branchSlug = "$($norm[0].AppName)-remove"
            }
            else {
                $branchSlug = "batch-$($norm.Count)"
            }
            $branchName = "manifest-maker/" + ($branchSlug -replace '[^A-Za-z0-9._\-]', '-') + "-$stamp"
            if ($branchName.Length -gt 90) { $branchName = $branchName.Substring(0, 90) }
            Invoke-Git -Arguments @('checkout', '-b', $branchName) -WorkingDirectory $RepoRoot | Out-Null
            $createdPrBranch = $true
        }

        $commitPaths = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $norm) {
            if ($item.Kind -eq 'delete') {
                $tracked = Invoke-Git -Arguments @('ls-files', '--error-unmatch', '--', $item.RelativePath) -WorkingDirectory $RepoRoot -AllowFail
                if (Test-Path -LiteralPath $item.FullPath) { Remove-Item -LiteralPath $item.FullPath -Force }
                if ($tracked.Exit -eq 0) {
                    Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '-A', '--', $item.RelativePath) -WorkingDirectory $RepoRoot | Out-Null
                    $commitPaths.Add($item.RelativePath)
                }
            }
            else {
                Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '--', $item.RelativePath) -WorkingDirectory $RepoRoot | Out-Null
                $commitPaths.Add($item.RelativePath)
            }
        }
        foreach ($item in $removes) {
            Remove-EmptyParentDirectories -Path $item.FullPath -RepoRoot $RepoRoot
        }
        $readmeChanged = $false
        if (Update-ReadmeAppList) {
            $readmeChanged = $readmeCleanBefore
            if (-not $readmeCleanBefore) {
                Write-WarnMsg 'README.md / APPS.md 已有未提交改动，应用列表已更新但不会包含在本次提交中。'
            }
        }
        if ($readmeChanged) {
            foreach ($docRel in 'README.md', 'APPS.md') {
                $docFull = Join-Path $RepoRoot $docRel
                if (-not (Test-Path -LiteralPath $docFull)) { continue }
                $docDiff = Invoke-Git -Arguments @('status', '--porcelain', '--', $docRel) -WorkingDirectory $RepoRoot -AllowFail
                if ($docDiff.Output) {
                    Invoke-Git -Arguments @('-c', 'core.safecrlf=false', 'add', '--', $docRel) -WorkingDirectory $RepoRoot | Out-Null
                    $commitPaths.Add($docRel)
                }
            }
        }
        $staged = Invoke-Git -Arguments @('diff', '--cached', '--name-only') -WorkingDirectory $RepoRoot
        if (-not $staged.Output) {
            Write-WarnMsg '没有可提交的改动。'
            return $true
        }

        $commitArgs = @('-c', 'core.safecrlf=false', 'commit', '-m', $commitMsg, '-m', $body, '--') + $commitPaths.ToArray()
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

        $ok = Publish-PullRequest -UpstreamSlug $upstreamSlug -BaseBranch $baseBranch -BranchName $branchName -CommitMsg $commitMsg -Body $body -RepoRoot $RepoRoot
        return [bool]$ok
    }
    finally {
        if ($createdPrBranch -and $currentBranch) {
            Invoke-Git -Arguments @('checkout', $currentBranch) -WorkingDirectory $RepoRoot -AllowFail | Out-Null
        }
    }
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
    $item = [pscustomobject]@{
        Path     = $ManifestPath
        AppName  = $AppName
        Version  = $Version
        Source   = $Source
        Kind     = 'upsert'
    }
    return Invoke-SubmitChanges -Items @($item) -RepoRoot $RepoRoot -Mode $Mode -DryRun:$DryRun -NoCommit:$NoCommit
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
    $items = @()
    foreach ($p in $RelativePaths) {
        $items += [pscustomobject]@{
            Path = $p
            Kind = 'delete'
        }
    }
    return Invoke-SubmitChanges -Items $items -RepoRoot $RepoRoot -Mode $Mode -DryRun:$DryRun -NoCommit:$NoCommit
}
