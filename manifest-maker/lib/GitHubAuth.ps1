# GitHub CLI login helpers.

function Get-GhExe {
    $cmd = Get-Command gh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = [System.Collections.Generic.List[string]]::new()
    $candidates.Add((Join-Path $env:USERPROFILE 'scoop\shims\gh.exe'))
    if ($env:SCOOP) {
        $root = Split-Path -Parent $env:SCOOP
        if ($root) { $candidates.Add((Join-Path $root 'shims\gh.exe')) }
    }
    foreach ($p in $candidates) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $p }
    }
    return $null
}

function Get-GitHubAuthInfo {
    $gh = Get-GhExe
    if (-not $gh) { return $null }
    try {
        $json = & $gh auth status --json hosts 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $json) { return $null }
        $data = ($json -join "`n") | ConvertFrom-Json
        $hosts = $data.hosts.'github.com'
        if (-not $hosts) { return $null }
        $active = @($hosts | Where-Object { $_.active } | Select-Object -First 1)
        if ($active.Count -eq 0) { $active = @($hosts | Select-Object -First 1) }
        $info = $active[0]
        if ($info.state -ne 'success') { return $null }
        $scopes = @()
        if ($info.scopes) { $scopes = @(([string]$info.scopes) -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
        return [pscustomobject]@{
            Login       = [string]$info.login
            Scopes      = $scopes
            TokenSource = [string]$info.tokenSource
            GitProtocol = [string]$info.gitProtocol
            HasWorkflow = ($scopes -contains 'workflow')
        }
    }
    catch {
        return $null
    }
}

function Show-GitHubAuthStatus {
    $gh = Get-GhExe
    if (-not $gh) {
        Write-WarnMsg '未找到 GitHub CLI (gh)。请先安装: scoop install main/gh'
        return $false
    }
    $info = Get-GitHubAuthInfo
    if (-not $info) {
        Write-WarnMsg '尚未登录 GitHub。运行 "manifest-maker.ps1 login" 或在此菜单中选择登录。'
        return $false
    }
    Write-Ok "已登录 GitHub: $($info.Login)（令牌来源: $($info.TokenSource)，协议: $($info.GitProtocol)）"
    $scopeText = if ($info.Scopes.Count -gt 0) { $info.Scopes -join ', ' } else { '(无)' }
    Write-Info "Token scopes: $scopeText"
    if (-not $info.HasWorkflow) {
        Write-WarnMsg "当前令牌缺少 'workflow' scope，无法推送修改 .github/workflows 的提交。可运行 'manifest-maker.ps1 login' 刷新授权。"
    }
    return $true
}

function Invoke-GitHubLogin {
    param([switch]$ForceRefresh)
    $gh = Get-GhExe
    if (-not $gh) {
        Write-ErrorMsg '未找到 GitHub CLI (gh)。请先安装: scoop install main/gh'
        return $false
    }
    $info = Get-GitHubAuthInfo
    $needLogin = (-not $info) -or $ForceRefresh
    if ($info -and -not $info.HasWorkflow) {
        Write-Step "当前授权缺少 workflow scope，刷新 GitHub 授权（会打开浏览器）..."
        & $gh auth refresh --hostname github.com --scopes workflow
        if ($LASTEXITCODE -ne 0) {
            Write-WarnMsg '授权刷新失败或已取消，将保留现有授权。'
        }
    }
    elseif ($needLogin) {
        Write-Step '登录 GitHub（将打开浏览器完成授权）...'
        & $gh auth login --hostname github.com --git-protocol https --web --scopes workflow
        if ($LASTEXITCODE -ne 0) {
            Write-ErrorMsg 'GitHub 登录失败。'
            return $false
        }
    }
    else {
        Write-Ok "已登录 GitHub: $($info.Login)（已包含 workflow scope）"
    }

    Write-Step '配置 git 使用 GitHub CLI 作为 github.com 的凭据助手...'
    & $gh auth setup-git --hostname github.com
    if ($LASTEXITCODE -ne 0) {
        Write-WarnMsg 'gh auth setup-git 执行失败，git push 可能仍依赖系统凭据管理器。'
    }
    else {
        Write-Ok 'git 凭据助手已配置。'
    }
    $after = Get-GitHubAuthInfo
    if ($after) {
        Write-Ok "GitHub 登录状态正常: $($after.Login)"
        if (-not $after.HasWorkflow) {
            Write-WarnMsg "令牌仍缺少 workflow scope；仅推送清单文件（不涉及 .github/workflows）不受影响。"
        }
        return $true
    }
    return $false
}
