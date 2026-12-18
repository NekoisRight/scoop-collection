#Requires -Version 7.0
<#
.SYNOPSIS
    根据 GitHub Release 或 winget 源自动生成符合本仓库规则的 Scoop manifest，并可登录 GitHub 后提交/推送/发起 PR。

.DESCRIPTION
    用法:
      manifest-maker.ps1                              交互式菜单
      manifest-maker.ps1 github <owner/repo>... [选项] 从 GitHub Release 生成（可多个，逗号分隔）
      manifest-maker.ps1 winget <PackageId>... [选项]  从 winget-pkgs 生成（可多个，逗号分隔）
      manifest-maker.ps1 login                        登录 GitHub（并配置 git 凭据）
      manifest-maker.ps1 submit <manifest文件>... [选项] 提交已生成的 manifest（可多个）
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
  manifest-maker.ps1 github <owner/repo>... [选项] 从 GitHub Release 生成（多个用逗号分隔）
  manifest-maker.ps1 winget <PackageId>... [选项]  从 winget-pkgs 生成（多个用逗号分隔）
  manifest-maker.ps1 login                         登录 GitHub 并配置 git 凭据
  manifest-maker.ps1 submit <manifest文件>... [选项] 提交已生成的 manifest（可多个）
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

function Split-TargetList {
    param(
        [string[]]$Values,
        [switch]$AllowWhitespace
    )
    $result = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $pattern = if ($AllowWhitespace) { '[,，\s]+' } else { '[,，\r\n]+' }
    foreach ($v in $Values) {
        if ($null -eq $v) { continue }
        foreach ($part in ($v -split $pattern)) {
            $p = $part.Trim()
            if (-not $p) { continue }
            if ($seen.Add($p)) { $result.Add($p) }
        }
    }
    return @($result)
}

function Test-ManifestForSubmit {
    param(
        [string]$ManifestPath,
        [string]$ExpectedVersion = '',
        [switch]$CheckOnly
    )
    Write-Title '校验'
    $validation = Test-ManifestFile -Path $ManifestPath
    if (-not $validation.Valid) {
        foreach ($e in $validation.Errors) { Write-ErrorMsg $e }
        Write-WarnMsg '清单未通过基础校验。'
        return $false
    }
    Write-Ok 'JSON 解析与字段检查通过'

    if ($CheckOnly) { return $true }

    Write-Step '运行 checkver 校验（只读，不修改文件）...'
    $cv = Test-ManifestCheckver -ManifestPath $ManifestPath -ExpectedVersion $ExpectedVersion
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
    return $true
}

function Invoke-Generate {
    param(
        [string]$Source,
        [string[]]$Targets,
        [string]$OutputPath = ''
    )
    $list = Split-TargetList -Values $Targets -AllowWhitespace
    if ($list.Count -eq 0) { throw '缺少生成目标' }
    if ($Source -notin 'github', 'winget') { throw "未知来源: $Source" }
    $isBatch = $list.Count -gt 1
    if ($isBatch -and $OutputPath) {
        throw '批量生成时不支持 -Output，请让每个应用按 bucket 规则写入各自路径。'
    }
    if ($isBatch) {
        $ignored = @()
        foreach ($name in 'AppName', 'Publisher', 'Description', 'Homepage', 'License', 'Tag', 'Version', 'Asset', 'Bin', 'Shortcuts', 'ExtractDir', 'ExtractTo', 'Uninstaller', 'Ext', 'InstallerType') {
            $v = Get-Variable -Name $name -ValueOnly -ErrorAction SilentlyContinue
            if ($null -ne $v -and "$v" -ne '') { $ignored += "-$name" }
        }
        if ($ignored.Count -gt 0) {
            Write-WarnMsg "批量模式下已忽略单项选项: $($ignored -join ', ')（可先单项生成调整后再提交）"
        }
    }

    $items = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    $usedPaths = @{}
    $index = 0
    foreach ($target in $list) {
        $index++
        if ($isBatch) { Write-Title "生成 $index/$($list.Count): $target" }
        $tmp = $null
        try {
            $opts = if ($isBatch) { @{ NoHooks = [bool]$NoHooks } } else { New-GenerationOptions }
            $result = if ($Source -eq 'github') {
                New-GitHubManifest -Repo $target -Options $opts
            }
            else {
                New-WingetManifest -PackageId $target -Options $opts
            }
            $path = if ($OutputPath) {
                [System.IO.Path]::GetFullPath($OutputPath)
            }
            else {
                Get-ManifestFullPath -Root $script:RepoRoot -Publisher $result.Publisher -AppName $result.AppName
            }
            if ($usedPaths.ContainsKey($path)) {
                Write-WarnMsg "输出路径与本次批量中的 $($usedPaths[$path]) 相同，已跳过: $target"
                continue
            }
            $usedPaths[$path] = $target

            # Validate a temp copy first so invalid manifests are never written into the repo.
            $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("manifest-maker-" + [guid]::NewGuid().ToString('N') + ".json")
            Write-ManifestFile -Path $tmp -Manifest $result.Manifest
            if (-not (Test-ManifestForSubmit -ManifestPath $tmp -ExpectedVersion $result.Version)) {
                $failed.Add([pscustomobject]@{ Target = $target; Reason = '校验未通过' })
                continue
            }
            $saved = Save-GeneratedManifest -Result $result -OutputPath $path
            if (-not $saved) {
                $failed.Add([pscustomobject]@{ Target = $target; Reason = '已取消保存' })
                continue
            }
            $items.Add([pscustomobject]@{
                    Path    = $saved
                    AppName = $result.AppName
                    Version = $result.Version
                    Source  = $result.Source
                    Kind    = 'upsert'
                })
        }
        catch {
            Write-ErrorMsg "生成 $target 失败: $($_.Exception.Message)"
            $failed.Add([pscustomobject]@{ Target = $target; Reason = $_.Exception.Message })
        }
        finally {
            if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
        }
    }

    if ($isBatch) {
        Write-Title '批量结果'
        Write-Info "成功: $($items.Count) 个，失败: $($failed.Count) 个"
        foreach ($f in $failed) { Write-WarnMsg "失败 $($f.Target): $($f.Reason)" }
    }
    if ($items.Count -eq 0) {
        Write-WarnMsg '没有可提交的 manifest。'
        return $false
    }
    if ($NoSubmit) {
        Write-Info '已跳过提交（-NoSubmit）。'
        return ($failed.Count -eq 0)
    }
    if ($items.Count -gt 1 -and -not $script:AutoYes) {
        Write-Title '将要提交'
        foreach ($it in $items) { Write-Host ("  {0} {1}  ({2})" -f $it.AppName, $it.Version, $it.Source) }
        if (-not (Read-Confirm -Prompt "确认将以上 $($items.Count) 个 manifest 合并为一次提交？" -Default $true)) {
            Write-Info '已取消提交（文件已保存）。'
            return $false
        }
    }
    Write-Title '提交'
    $submitted = Invoke-SubmitChanges -Items $items.ToArray() -Mode $Mode -DryRun:$script:IsDryRun
    if (-not $submitted) { return $false }
    return ($failed.Count -eq 0)
}

function Invoke-SubmitCommand {
    param([string[]]$ManifestPaths)
    $paths = Split-TargetList -Values $ManifestPaths
    if ($paths.Count -eq 0) { throw '请提供 manifest 文件路径' }
    $items = [System.Collections.Generic.List[object]]::new()
    $failed = [System.Collections.Generic.List[object]]::new()
    foreach ($p in $paths) {
        try {
            $full = [System.IO.Path]::GetFullPath($p)
            if (-not (Test-Path -LiteralPath $full)) { throw "文件不存在: $full" }
            $json = [System.IO.File]::ReadAllText($full) | ConvertFrom-Json
            $appName = [System.IO.Path]::GetFileNameWithoutExtension($full)
            $version = [string]$json.version
            if (-not (Test-ManifestForSubmit -ManifestPath $full -ExpectedVersion $version)) {
                $failed.Add([pscustomobject]@{ Target = $p; Reason = '校验未通过' })
                continue
            }
            $source = if ($json.checkver.winget) { 'winget' } elseif ($json.checkver.github) { 'github' } else { 'manual' }
            $items.Add([pscustomobject]@{
                    Path    = $full
                    AppName = $appName
                    Version = $version
                    Source  = $source
                    Kind    = 'upsert'
                })
        }
        catch {
            Write-ErrorMsg "无法提交 $p`: $($_.Exception.Message)"
            $failed.Add([pscustomobject]@{ Target = $p; Reason = $_.Exception.Message })
        }
    }
    if ($items.Count -eq 0) { return $false }
    if ($items.Count -gt 1 -and -not $script:AutoYes) {
        Write-Title '将要提交'
        foreach ($it in $items) { Write-Host ("  {0} {1}  ({2})" -f $it.AppName, $it.Version, $it.Source) }
        if (-not (Read-Confirm -Prompt "确认将以上 $($items.Count) 个 manifest 合并为一次提交？" -Default $true)) {
            Write-Info '已取消提交。'
            return $false
        }
    }
    $ok = Invoke-SubmitChanges -Items $items.ToArray() -Mode $Mode -DryRun:$script:IsDryRun
    if (-not $ok) { return $false }
    return ($failed.Count -eq 0)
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
        Write-Host '  1. 从 GitHub Release 生成 manifest（支持批量）'
        Write-Host '  2. 从 winget 生成 manifest（支持批量）'
        Write-Host '  3. 登录 / 刷新 GitHub 授权'
        Write-Host '  4. 校验已有 manifest'
        Write-Host '  5. 提交已有 manifest（推送或 PR，支持批量）'
        Write-Host '  6. 查看 / 搜索 / 删除应用（支持批量）'
        Write-Host '  0. 退出'
        Write-Host '================================================' -ForegroundColor Cyan
        $choice = Read-Host '请选择'
        if ($null -eq $choice) { return }
        switch ($choice.Trim()) {
            '1' {
                $repo = Read-Input -Prompt 'GitHub 仓库 (owner/repo 或 URL，多个用逗号分隔)' -Default ''
                if ($repo) { try { Invoke-Generate -Source github -Targets @($repo) | Out-Null } catch { Write-ErrorMsg $_.Exception.Message } }
            }
            '2' {
                $id = Read-Input -Prompt 'winget PackageIdentifier（多个用逗号分隔）' -Default ''
                if ($id) { try { Invoke-Generate -Source winget -Targets @($id) | Out-Null } catch { Write-ErrorMsg $_.Exception.Message } }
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
                $p = Read-Input -Prompt 'manifest 文件路径（多个用逗号分隔）' -Default ''
                if ($p) {
                    try { Invoke-SubmitCommand -ManifestPaths @($p) | Out-Null }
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
            if (-not $Target) { $Target = Read-Input -Prompt 'GitHub 仓库 (owner/repo 或 URL，多个用逗号分隔)' -Default '' }
            if (-not $Target) { throw '缺少仓库参数' }
            $targets = @($Target) + @($Rest | Where-Object { $_ })
            $ok = Invoke-Generate -Source github -Targets $targets -OutputPath $Output
            if (-not $ok) { exit 1 }
        }
        'winget' {
            if (-not $Target) { $Target = Read-Input -Prompt 'winget PackageIdentifier（多个用逗号分隔）' -Default '' }
            if (-not $Target) { throw '缺少 PackageIdentifier 参数' }
            $targets = @($Target) + @($Rest | Where-Object { $_ })
            $ok = Invoke-Generate -Source winget -Targets $targets -OutputPath $Output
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
            $paths = @($Target) + @($Rest | Where-Object { $_ })
            $ok = Invoke-SubmitCommand -ManifestPaths $paths
            if (-not $ok) { exit 1 }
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
