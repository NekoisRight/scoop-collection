#Requires -Version 7.0
<#
.SYNOPSIS
    根据 GitHub Release 或 winget 源自动生成符合本仓库规则的 Scoop manifest，并可登录 GitHub 后提交/推送/发起 PR。

.DESCRIPTION
    用法:
      manifest-maker.ps1                              交互式菜单
      manifest-maker.ps1 github <owner/repo> [选项]   从 GitHub Release 生成
      manifest-maker.ps1 winget <PackageId> [选项]    从 winget-pkgs 生成
      manifest-maker.ps1 login                        登录 GitHub（并配置 git 凭据）
      manifest-maker.ps1 submit <manifest文件> [选项] 提交已生成的 manifest
      manifest-maker.ps1 check <manifest文件>         校验 manifest（JSON/字段/checkver）
      manifest-maker.ps1 list [关键词]                查看 / 搜索 bucket 中的应用
      manifest-maker.ps1 remove [应用名或编号...] [选项] 删除应用并提交（不带参数时进入搜索选择）

    常用选项:
      -AppName <Publisher.Name>   -Publisher <目录名>   -Description <文本>   -Homepage <URL>
      -License <SPDX>             -Tag <tag>            -Version <ver>        -Asset <选择>
      -Bin <路径>                 -Shortcuts <列表>     -ExtractDir <目录>    -ExtractTo <目录>
      -Uninstaller <路径>         -Ext <exe|msi|...>    -NoHooks              -Yes
      -DryRun                     -NoSubmit             -Mode auto|direct|pr
#>

param(
    [Parameter(Position = 0)]
    [string]$Command = '',
    [Parameter(Position = 1)]
    [string]$Target = '',
    [Parameter(ValueFromRemainingArguments)]
    [string[]]$Rest,
    [string]$AppName,
    [string]$Publisher,
    [string]$Description,
    [string]$Homepage,
    [string]$License,
    [string]$Tag,
    [string]$Version,
    [string]$Asset,
    [string]$Bin,
    [string]$Shortcuts,
    [string]$ExtractDir,
    [string]$ExtractTo,
    [string]$Uninstaller,
    [string]$Ext,
    [string]$InstallerType,
    [string]$Output,
    [switch]$NoHooks,
    [switch]$Yes,
    [switch]$DryRun,
    [switch]$NoSubmit,
    [ValidateSet('auto', 'direct', 'pr')]
    [string]$Mode = 'auto',
    [switch]$ForceRefresh,
    [switch]$Help
)

$ErrorActionPreference = 'Stop'
[Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
$OutputEncoding = [System.Text.UTF8Encoding]::new($false)

. "$PSScriptRoot\lib\Common.ps1"
. "$PSScriptRoot\lib\Hooks.ps1"
. "$PSScriptRoot\lib\GitHubSource.ps1"
. "$PSScriptRoot\lib\WingetSource.ps1"
. "$PSScriptRoot\lib\GitHubAuth.ps1"
. "$PSScriptRoot\lib\Submit.ps1"

$script:AutoYes = [bool]$Yes
$script:IsDryRun = [bool]$DryRun

function Show-Help {
    Write-Host @'
manifest-maker - Scoop manifest 自动生成工具

用法:
  manifest-maker.ps1                               交互式菜单
  manifest-maker.ps1 github <owner/repo> [选项]    从 GitHub Release 生成
  manifest-maker.ps1 winget <PackageId> [选项]     从 winget-pkgs 生成
  manifest-maker.ps1 login                         登录 GitHub 并配置 git 凭据
  manifest-maker.ps1 submit <manifest文件> [选项]  提交已生成的 manifest
  manifest-maker.ps1 check <manifest文件>          校验 manifest
  manifest-maker.ps1 list [关键词]                 查看 / 搜索 bucket 中的应用
  manifest-maker.ps1 remove [应用名或编号...] [选项] 删除应用并提交（不带参数时交互搜索选择）

选项:
  -AppName <Publisher.Name>  应用名（也是文件名）
  -Publisher <目录名>        bucket/<首字母>/<Publisher>/ 中的目录名
  -Description <文本>        description 字段
  -Homepage <URL>            homepage 字段
  -License <SPDX>            许可证标识
  -Tag <tag>                 GitHub 指定 release 标签（默认 latest）
  -Version <ver>             winget 指定版本（默认最新）
  -Asset <选择>              GitHub 资源选择：编号、文件名或通配符，逗号分隔；可写 64bit=2,arm64=3
  -Bin <路径>                bin 字段（如 app\foo.exe）
  -Shortcuts <列表>          快捷方式：路径=名称，多个用逗号分隔
  -ExtractDir <目录>         extract_dir 字段
  -ExtractTo <目录>          extract_to 字段（默认 app）
  -Uninstaller <路径>        NSIS 卸载程序相对路径
  -Ext <exe|msi|...>         winget 安装程序扩展名
  -InstallerType <类型>      覆盖自动探测的安装包类型（inno/nsis/portable/msi/...）
  -NoHooks                   不写入 abyss 生命周期钩子
  -Yes                       非交互模式，使用默认值
  -DryRun                    只演示提交动作，不真正提交/推送
  -NoSubmit                  只生成文件，不提交
  -Mode auto|direct|pr       提交模式（默认 auto：有写权限直接推送，否则 Fork + PR）
  -ForceRefresh              login 时强制重新登录
'@
}

function New-GenerationOptions {
    $o = @{}
    foreach ($name in 'AppName', 'Publisher', 'Description', 'Homepage', 'License', 'Tag', 'Version', 'Asset', 'Bin', 'Shortcuts', 'ExtractDir', 'ExtractTo', 'Uninstaller', 'Ext', 'InstallerType') {
        $v = Get-Variable -Name $name -ValueOnly -ErrorAction SilentlyContinue
        if ($null -ne $v -and "$v" -ne '') { $o[$name] = [string]$v }
    }
    $o['NoHooks'] = $NoHooks
    return $o
}

function Save-GeneratedManifest {
    param(
        $Result,
        [string]$OutputPath = ''
    )
    $root = $script:RepoRoot
    $path = if ($OutputPath) {
        [System.IO.Path]::GetFullPath($OutputPath)
    }
    else {
        Get-ManifestFullPath -Root $root -Publisher $Result.Publisher -AppName $Result.AppName
    }
    $rel = $path
    $rootFull = [System.IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
    if ($path.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
        $rel = $path.Substring($rootFull.Length) -replace '\\', '/'
    }
    $exists = Test-Path -LiteralPath $path
    if ($exists) {
        try {
            $old = [System.IO.File]::ReadAllText($path) | ConvertFrom-Json
            Write-WarnMsg "目标文件已存在，将被覆盖: $rel（当前版本: $($old.version)）"
        }
        catch {
            Write-WarnMsg "目标文件已存在，将被覆盖: $rel"
        }
        if (-not $script:AutoYes) {
            if (-not (Read-Confirm -Prompt '确认覆盖？' -Default $false)) {
                Write-Info '已取消。'
                return $null
            }
        }
    }
    if ($script:IsDryRun) {
        Write-Info "[DryRun] 将写入: $rel"
        Write-Host ''
        Write-Host (ConvertTo-ManifestJson -Value $Result.Manifest -Level 0)
    }
    else {
        Write-ManifestFile -Path $path -Manifest $Result.Manifest
        Write-Ok "已写入: $rel"
    }
    return $path
}

function Invoke-ValidateAndSubmit {
    param(
        [string]$ManifestPath,
        $Result,
        [switch]$SkipSubmit,
        [switch]$CheckOnly,
        [string]$SubmitPath = ''
    )
    Write-Title '校验'
    $validation = Test-ManifestFile -Path $ManifestPath
    if (-not $validation.Valid) {
        foreach ($e in $validation.Errors) { Write-ErrorMsg $e }
        Write-WarnMsg '清单未通过基础校验，请修正后再提交。'
        return $false
    }
    Write-Ok 'JSON 解析与字段检查通过'

    if ($CheckOnly) { return $true }

    Write-Step '运行 checkver 校验（只读，不修改文件）...'
    $cv = Test-ManifestCheckver -ManifestPath $ManifestPath -ExpectedVersion $Result.Version
    if (-not $cv.Ran) {
        Write-WarnMsg "checkver 未运行: $($cv.Output)"
    }
    elseif ($cv.Passed) {
        Write-Ok "checkver 校验通过: $($cv.Output)"
    }
    else {
        Write-WarnMsg "checkver 输出异常:`n$($cv.Output)"
        if (-not $script:AutoYes) {
            if (-not (Read-Confirm -Prompt 'checkver 未通过，仍要继续吗？' -Default $false)) {
                return $false
            }
        }
    }

    if ($SkipSubmit) {
        Write-Info '已跳过提交（-NoSubmit）。'
        return $true
    }
    Write-Title '提交'
    $target = if ($SubmitPath) { $SubmitPath } else { $ManifestPath }
    $submitted = Invoke-SubmitManifest -ManifestPath $target -AppName $Result.AppName -Version $Result.Version -Source $Result.Source -Mode $Mode -DryRun:$script:IsDryRun
    return [bool]$submitted
}

function Invoke-Generate {
    param(
        [string]$Source,
        [string]$Target,
        [string]$OutputPath = ''
    )
    if ($Source -eq 'github') {
        $opts = New-GenerationOptions
        $result = New-GitHubManifest -Repo $Target -Options $opts
    }
    elseif ($Source -eq 'winget') {
        $opts = New-GenerationOptions
        $result = New-WingetManifest -PackageId $Target -Options $opts
    }
    else {
        throw "未知来源: $Source"
    }
    $path = Save-GeneratedManifest -Result $result -OutputPath $OutputPath
    if (-not $path) { return $false }
    if ($script:IsDryRun -and -not (Test-Path -LiteralPath $path)) {
        # DryRun does not write the real file; validate a temp copy and simulate the commit on the intended path.
        $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("manifest-maker-" + [guid]::NewGuid().ToString('N') + ".json")
        Write-ManifestFile -Path $tmp -Manifest $result.Manifest
        try {
            return Invoke-ValidateAndSubmit -ManifestPath $tmp -Result $result -SkipSubmit:$NoSubmit -SubmitPath $path
        }
        finally {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
    return Invoke-ValidateAndSubmit -ManifestPath $path -Result $result -SkipSubmit:$NoSubmit
}

function Invoke-SubmitCommand {
    param([string]$ManifestPath)
    if (-not $ManifestPath) { throw '请提供 manifest 文件路径' }
    $full = [System.IO.Path]::GetFullPath($ManifestPath)
    if (-not (Test-Path -LiteralPath $full)) { throw "文件不存在: $full" }
    $json = [System.IO.File]::ReadAllText($full) | ConvertFrom-Json
    $appName = [System.IO.Path]::GetFileNameWithoutExtension($full)
    $result = [pscustomobject]@{
        AppName   = $appName
        Version   = [string]$json.version
        Source    = if ($json.checkver.winget) { 'winget' } elseif ($json.checkver.github) { 'github' } else { 'manual' }
        Manifest  = $json
    }
    $ok = Invoke-ValidateAndSubmit -ManifestPath $full -Result $result
    if ($ok) { exit 0 } else { exit 1 }
}

function Show-BucketAppTable {
    param([object[]]$Apps)
    if ($Apps.Count -eq 0) {
        Write-WarnMsg '没有匹配的应用。'
        return
    }
    $width = [Math]::Max(4, (($Apps | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum))
    Write-Host ''
    Write-Host ("{0}  {1}  {2}  {3}  {4}" -f '#'.PadLeft(3), '应用'.PadRight($width), '版本'.PadRight(14), '来源'.PadRight(7), '说明') -ForegroundColor Cyan
    Write-Host ('-' * 60) -ForegroundColor DarkGray
    for ($i = 0; $i -lt $Apps.Count; $i++) {
        $app = $Apps[$i]
        $desc = $app.Description
        if ($desc.Length -gt 60) { $desc = $desc.Substring(0, 57) + '...' }
        Write-Host ("{0}  {1}  {2}  {3}  {4}" -f ($i + 1).ToString().PadLeft(3), $app.Name.PadRight($width), $app.Version.PadRight(14), $app.Source.PadRight(7), $desc)
    }
}

function Invoke-DeleteCommand {
    param(
        [string[]]$Targets,
        [switch]$FromMenu
    )
    $apps = Get-BucketApps
    if ($apps.Count -eq 0) {
        Write-WarnMsg 'bucket/ 下没有 manifest。'
        return $false
    }

    $selected = [System.Collections.Generic.List[object]]::new()
    if ($Targets -and $Targets.Count -gt 0) {
        foreach ($t in $Targets) {
            foreach ($part in ($t -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                $num = 0
                if ([int]::TryParse($part, [ref]$num) -and $num -ge 1 -and $num -le $apps.Count) {
                    $selected.Add($apps[$num - 1])
                    continue
                }
                $match = @($apps | Where-Object { $_.Name -ieq $part })
                if ($match.Count -eq 0) { $match = @($apps | Where-Object { $_.Name -like $part }) }
                if ($match.Count -eq 0) {
                    Write-WarnMsg "未找到应用: $part"
                    continue
                }
                foreach ($m in $match) { if (-not ($selected | Where-Object { $_.Name -eq $m.Name })) { $selected.Add($m) } }
            }
        }
        if ($selected.Count -eq 0) {
            Write-WarnMsg '没有选中任何应用。'
            return $false
        }
    }
    else {
        $query = ''
        $filtered = $apps
        while ($true) {
            if ($query) {
                $filtered = Find-BucketApps -Apps $apps -Query $query
                Write-Info "搜索: $query（匹配 $($filtered.Count) 个）"
            }
            else {
                $filtered = $apps
                Write-Info "共 $($apps.Count) 个应用"
            }
            Show-BucketAppTable -Apps $filtered
            Write-Host ''
            Write-Host '输入编号删除（多个用逗号分隔），输入文字搜索，输入 * 清除搜索，直接回车返回。' -ForegroundColor DarkGray
            $input = Read-Host '选择'
            if ($null -eq $input) { return $false }
            $input = $input.Trim()
            if ($input -eq '') { return $false }
            if ($input -eq '*') { $query = ''; continue }
            $nums = @($input -split '[,，\s]+' | Where-Object { $_ })
            $allNumeric = $nums.Count -gt 0 -and (@($nums | Where-Object { $_ -notmatch '^\d+$' }).Count -eq 0)
            if ($allNumeric) {
                foreach ($n in $nums) {
                    $idx = [int]$n
                    if ($idx -lt 1 -or $idx -gt $filtered.Count) {
                        Write-WarnMsg "编号超出范围: $n"
                        continue
                    }
                    $app = $filtered[$idx - 1]
                    if (-not ($selected | Where-Object { $_.Name -eq $app.Name })) { $selected.Add($app) }
                }
                if ($selected.Count -gt 0) { break }
                continue
            }
            $query = $input
        }
    }

    Write-Title '将要删除'
    foreach ($app in $selected) {
        Write-Host ("  {0}  ({1})  {2}" -f $app.Name, $app.Version, $app.RelativePath)
    }
    if (-not $script:AutoYes) {
        if (-not (Read-Confirm -Prompt "确认删除以上 $($selected.Count) 个应用并提交？" -Default $false)) {
            Write-Info '已取消。'
            return $false
        }
    }

    if ($script:IsDryRun) {
        $ok = Invoke-SubmitDelete -RelativePaths @($selected | ForEach-Object { $_.FullPath }) -Mode $Mode -DryRun
        return [bool]$ok
    }

    foreach ($app in $selected) {
        if (Test-Path -LiteralPath $app.FullPath) {
            Remove-Item -LiteralPath $app.FullPath -Force
            Write-Ok "已删除文件: $($app.RelativePath)"
        }
        Remove-EmptyParentDirectories -Path $app.FullPath
    }
    if ($NoSubmit) {
        Write-Info '已跳过提交（-NoSubmit）。'
        return $true
    }
    $ok = Invoke-SubmitDelete -RelativePaths @($selected | ForEach-Object { $_.FullPath }) -Mode $Mode
    return [bool]$ok
}

function Invoke-AppListCommand {
    param([string]$Query = '')
    $apps = Get-BucketApps
    $filtered = Find-BucketApps -Apps $apps -Query $Query
    Show-BucketAppTable -Apps $filtered
    Write-Info "共 $($apps.Count) 个应用，匹配 $($filtered.Count) 个。"
}

function Invoke-InteractiveMenu {
    while ($true) {
        Write-Host ''
        Write-Host '================ manifest-maker ================' -ForegroundColor Cyan
        Write-Host '  1. 从 GitHub Release 生成 manifest'
        Write-Host '  2. 从 winget 生成 manifest'
        Write-Host '  3. 登录 / 刷新 GitHub 授权'
        Write-Host '  4. 校验已有 manifest'
        Write-Host '  5. 提交已有 manifest（推送或 PR）'
        Write-Host '  6. 查看 / 搜索 / 删除应用'
        Write-Host '  0. 退出'
        Write-Host '================================================' -ForegroundColor Cyan
        $choice = Read-Host '请选择'
        if ($null -eq $choice) { return }
        switch ($choice.Trim()) {
            '1' {
                $repo = Read-Input -Prompt 'GitHub 仓库 (owner/repo 或 URL)' -Default ''
                if ($repo) { try { Invoke-Generate -Source github -Target $repo | Out-Null } catch { Write-ErrorMsg $_.Exception.Message } }
            }
            '2' {
                $id = Read-Input -Prompt 'winget PackageIdentifier（如 Publisher.App）' -Default ''
                if ($id) { try { Invoke-Generate -Source winget -Target $id | Out-Null } catch { Write-ErrorMsg $_.Exception.Message } }
            }
            '3' {
                try { Invoke-GitHubLogin -ForceRefresh:$ForceRefresh | Out-Null } catch { Write-ErrorMsg $_.Exception.Message }
            }
            '4' {
                $p = Read-Input -Prompt 'manifest 文件路径' -Default ''
                if ($p) {
                    try {
                        $full = [System.IO.Path]::GetFullPath($p)
                        $v = Test-ManifestFile -Path $full
                        if ($v.Valid) { Write-Ok '基础校验通过' } else { $v.Errors | ForEach-Object { Write-ErrorMsg $_ } }
                        $json = [System.IO.File]::ReadAllText($full) | ConvertFrom-Json
                        $cv = Test-ManifestCheckver -ManifestPath $full -ExpectedVersion ([string]$json.version)
                        if ($cv.Ran -and $cv.Passed) { Write-Ok "checkver: $($cv.Output)" } else { Write-WarnMsg "checkver: $($cv.Output)" }
                    }
                    catch { Write-ErrorMsg $_.Exception.Message }
                }
            }
            '5' {
                $p = Read-Input -Prompt 'manifest 文件路径' -Default ''
                if ($p) {
                    try {
                        $full = [System.IO.Path]::GetFullPath($p)
                        $json = [System.IO.File]::ReadAllText($full) | ConvertFrom-Json
                        $result = [pscustomobject]@{ AppName = [System.IO.Path]::GetFileNameWithoutExtension($full); Version = [string]$json.version; Source = if ($json.checkver.winget) { 'winget' } elseif ($json.checkver.github) { 'github' } else { 'manual' }; Manifest = $json }
                        Invoke-ValidateAndSubmit -ManifestPath $full -Result $result | Out-Null
                    }
                    catch { Write-ErrorMsg $_.Exception.Message }
                }
            }
            '6' {
                try { Invoke-DeleteCommand -FromMenu | Out-Null } catch { Write-ErrorMsg $_.Exception.Message }
            }
            '0' { return }
            default { Write-WarnMsg '无效选项' }
        }
    }
}

try {
    if ($Help -or $Command -in 'help', '-h', '--help') {
        Show-Help
        exit 0
    }
    if (-not $Command) {
        Invoke-InteractiveMenu
        exit 0
    }
    switch ($Command.ToLowerInvariant()) {
        'github' {
            if (-not $Target) { $Target = Read-Input -Prompt 'GitHub 仓库 (owner/repo 或 URL)' -Default '' }
            if (-not $Target) { throw '缺少仓库参数' }
            $ok = Invoke-Generate -Source github -Target $Target -OutputPath $Output
            if (-not $ok) { exit 1 }
        }
        'winget' {
            if (-not $Target) { $Target = Read-Input -Prompt 'winget PackageIdentifier' -Default '' }
            if (-not $Target) { throw '缺少 PackageIdentifier 参数' }
            $ok = Invoke-Generate -Source winget -Target $Target -OutputPath $Output
            if (-not $ok) { exit 1 }
        }
        'login' {
            $ok = Invoke-GitHubLogin -ForceRefresh:$ForceRefresh
            if (-not $ok) { exit 1 }
        }
        'check' {
            if (-not $Target) { throw '请提供 manifest 文件路径' }
            $full = [System.IO.Path]::GetFullPath($Target)
            $v = Test-ManifestFile -Path $full
            if ($v.Valid) { Write-Ok '基础校验通过' } else { $v.Errors | ForEach-Object { Write-ErrorMsg $_ } }
            $json = [System.IO.File]::ReadAllText($full) | ConvertFrom-Json
            $cv = Test-ManifestCheckver -ManifestPath $full -ExpectedVersion ([string]$json.version)
            if ($cv.Ran -and $cv.Passed) { Write-Ok "checkver: $($cv.Output)"; if (-not $v.Valid) { exit 1 } }
            else { Write-WarnMsg "checkver: $($cv.Output)"; exit 1 }
        }
        'submit' {
            if (-not $Target) { throw '请提供 manifest 文件路径' }
            Invoke-SubmitCommand -ManifestPath $Target
        }
        'list' {
            $query = if ($Target) { $Target } else { '' }
            if ($Rest) { $query = (@($Target) + @($Rest) | Where-Object { $_ }) -join ' ' }
            Invoke-AppListCommand -Query $query
        }
        'remove' {
            $targets = @()
            if ($Target) { $targets += $Target }
            if ($Rest) { $targets += $Rest }
            if ($targets.Count -eq 0) {
                $ok = Invoke-DeleteCommand
            }
            else {
                $ok = Invoke-DeleteCommand -Targets $targets
            }
            if (-not $ok) { exit 1 }
        }
        default {
            Write-ErrorMsg "未知命令: $Command"
            Show-Help
            exit 1
        }
    }
}
catch {
    Write-ErrorMsg $_.Exception.Message
    if ($env:MANIFEST_MAKER_DEBUG) { Write-Host $_.ScriptStackTrace -ForegroundColor DarkGray }
    exit 1
}
