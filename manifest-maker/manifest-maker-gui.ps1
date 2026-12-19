#Requires -Version 7.0
<#
.SYNOPSIS
    manifest-maker 图形界面 (PowerShell 7 + WPF)。
    复用 lib/*.ps1 全部逻辑，提供可视化生成、校验、应用管理与 GitHub 登录/一键推送。
#>

$ErrorActionPreference = 'Stop'

if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $pwsh = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwsh)) { $pwsh = 'pwsh' }
    Start-Process -FilePath $pwsh -ArgumentList @('-STA', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$PSCommandPath`"")
    exit 0
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

$script:GuiRoot = $PSScriptRoot
. "$PSScriptRoot\lib\Common.ps1"
. "$PSScriptRoot\lib\Hooks.ps1"
. "$PSScriptRoot\lib\GitHubSource.ps1"
. "$PSScriptRoot\lib\WingetSource.ps1"
. "$PSScriptRoot\lib\GitHubAuth.ps1"
. "$PSScriptRoot\lib\Submit.ps1"

$script:AutoYes = $true
$script:IsDryRun = $false

# Load XAML
$xamlPath = Join-Path $PSScriptRoot 'gui\MainWindow.xaml'
if (-not (Test-Path -LiteralPath $xamlPath)) {
    [System.Windows.MessageBox]::Show("找不到界面文件: $xamlPath", 'manifest-maker GUI', 'OK', 'Error') | Out-Null
    exit 1
}
$xamlText = [System.IO.File]::ReadAllText($xamlPath, [System.Text.UTF8Encoding]::new($false))
$reader = [System.Xml.XmlNodeReader]::new([xml]$xamlText)
$window = [Windows.Markup.XamlReader]::Load($reader)

# Grab named controls
$controls = @{}
$xmlDoc = [xml]$xamlText
$nsMgr = [System.Xml.XmlNamespaceManager]::new($xmlDoc.NameTable)
$nsMgr.AddNamespace('x', 'http://schemas.microsoft.com/winfx/2006/xaml')
foreach ($node in $xmlDoc.SelectNodes('//*[@x:Name]', $nsMgr)) {
    $name = $node.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
    $controls[$name] = $window.FindName($name)
}

# State
$script:LastGeneratedItems = [System.Collections.Generic.List[object]]::new()
$script:SubmitFiles = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$script:AllBucketApps = [System.Collections.Generic.List[object]]::new()
$script:FilteredBucketApps = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$script:IsBusy = $false
$script:ActiveJob = $null
$script:LogQueue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()

$controls['DgSubmitFiles'].ItemsSource = $script:SubmitFiles
$controls['DgBucketApps'].ItemsSource = $script:FilteredBucketApps

function Add-GuiLog {
    param(
        [string]$Level,
        [string]$Text
    )
    $prefix = switch ($Level) {
        'title' { '==' }
        'step'  { '->' }
        'ok'    { '[OK]' }
        'warn'  { '[!]' }
        'error' { '[x]' }
        default { '   ' }
    }
    $stamp = Get-Date -Format 'HH:mm:ss'
    $script:LogQueue.Enqueue("[$stamp] $prefix $Text")
}

$script:LogCallback = {
    param($level, $text)
    Add-GuiLog -Level $level -Text $text
}

function Flush-LogQueue {
    $sb = [System.Text.StringBuilder]::new()
    $line = $null
    while ($script:LogQueue.TryDequeue([ref]$line)) {
        [void]$sb.AppendLine($line)
    }
    if ($sb.Length -gt 0) {
        $box = $controls['TxtLog']
        $box.AppendText($sb.ToString())
        $box.ScrollToEnd()
    }
}

$logTimer = [System.Windows.Threading.DispatcherTimer]::new()
$logTimer.Interval = [TimeSpan]::FromMilliseconds(120)
$logTimer.Add_Tick({ Flush-LogQueue })
$logTimer.Start()

function Set-BusyState {
    param(
        [bool]$Busy,
        [string]$StatusText = ''
    )
    $script:IsBusy = $Busy
    $controls['PbBusy'].Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    if ($StatusText) {
        $controls['TxtFooterStatus'].Text = $StatusText
    }
    elseif (-not $Busy) {
        $controls['TxtFooterStatus'].Text = '就绪'
    }
    foreach ($btnName in 'BtnGitHubLogin', 'BtnGitHubLogout', 'BtnRefreshStatus',
        'BtnGeneratePreview', 'BtnSaveOnly', 'BtnGenerateAndSubmit',
        'BtnCheckSelected', 'BtnSubmitSelected', 'BtnRefreshApps', 'BtnDeleteApps') {
        $controls[$btnName].IsEnabled = (-not $Busy)
    }
}

function Start-GuiWork {
    param(
        [string]$StatusText,
        [scriptblock]$Work,
        [hashtable]$Arguments = @{},
        [scriptblock]$OnComplete
    )
    if ($script:IsBusy) {
        Add-GuiLog 'warn' '当前有任务正在执行，请稍候...'
        return
    }
    Set-BusyState -Busy $true -StatusText $StatusText

    $rs = [runspacefactory]::CreateRunspace()
    $rs.ApartmentState = 'MTA'
    $rs.Open()
    $rs.SessionStateProxy.SetVariable('GuiRoot', $script:GuiRoot)
    $rs.SessionStateProxy.SetVariable('LogQueue', $script:LogQueue)
    $rs.SessionStateProxy.SetVariable('WorkArgs', $Arguments)

    $ps = [powershell]::Create()
    $ps.Runspace = $rs

    $bootstrap = @'
param($WorkScriptText)
$ErrorActionPreference = 'Stop'
. "$GuiRoot\lib\Common.ps1"
. "$GuiRoot\lib\Hooks.ps1"
. "$GuiRoot\lib\GitHubSource.ps1"
. "$GuiRoot\lib\WingetSource.ps1"
. "$GuiRoot\lib\GitHubAuth.ps1"
. "$GuiRoot\lib\Submit.ps1"

$script:AutoYes = $true
$script:LogCallback = {
    param($level, $text)
    $prefix = switch ($level) {
        'title' { '==' }
        'step'  { '->' }
        'ok'    { '[OK]' }
        'warn'  { '[!]' }
        'error' { '[x]' }
        default { '   ' }
    }
    $stamp = Get-Date -Format 'HH:mm:ss'
    $LogQueue.Enqueue("[$stamp] $prefix $text")
}

$workSb = [scriptblock]::Create($WorkScriptText)
& $workSb $WorkArgs
'@

    [void]$ps.AddScript($bootstrap).AddArgument($Work.ToString())
    $async = $ps.BeginInvoke()

    $script:ActiveJob = @{
        PowerShell = $ps
        Runspace   = $rs
        Async      = $async
        OnComplete = $OnComplete
    }
}

$jobTimer = [System.Windows.Threading.DispatcherTimer]::new()
$jobTimer.Interval = [TimeSpan]::FromMilliseconds(150)
$jobTimer.Add_Tick({
    if (-not $script:ActiveJob) { return }
    $job = $script:ActiveJob
    if (-not $job.Async.IsCompleted) { return }

    $script:ActiveJob = $null
    $result = $null
    $errMsg = $null
    try {
        $result = $job.PowerShell.EndInvoke($job.Async)
        if ($job.PowerShell.Streams.Error.Count -gt 0) {
            $errMsg = ($job.PowerShell.Streams.Error | ForEach-Object { $_.Exception.Message }) -join "`n"
        }
    }
    catch {
        $errMsg = $_.Exception.Message
    }
    finally {
        $job.PowerShell.Dispose()
        $job.Runspace.Dispose()
    }

    Flush-LogQueue
    Set-BusyState -Busy $false

    if ($job.OnComplete) {
        try {
            & $job.OnComplete $result $errMsg
        }
        catch {
            Add-GuiLog 'error' "回调处理失败: $($_.Exception.Message)"
        }
    }
    Flush-LogQueue
})
$jobTimer.Start()

function ConvertTo-Brush {
    param([string]$Hex)
    return [System.Windows.Media.BrushConverter]::new().ConvertFromString($Hex)
}

function Set-PreviewBadge {
    param(
        [string]$Text,
        [ValidateSet('idle', 'ok', 'warn', 'error')]
        [string]$Kind = 'idle'
    )
    $controls['TxtPreviewStatus'].Text = $Text
    switch ($Kind) {
        'ok' {
            $controls['PreviewStatusBadge'].Background = ConvertTo-Brush '#DAFBE1'
            $controls['TxtPreviewStatus'].Foreground = ConvertTo-Brush '#1A7F37'
        }
        'warn' {
            $controls['PreviewStatusBadge'].Background = ConvertTo-Brush '#FFF8C5'
            $controls['TxtPreviewStatus'].Foreground = ConvertTo-Brush '#7D4E00'
        }
        'error' {
            $controls['PreviewStatusBadge'].Background = ConvertTo-Brush '#FFEBE9'
            $controls['TxtPreviewStatus'].Foreground = ConvertTo-Brush '#CF222E'
        }
        default {
            $controls['PreviewStatusBadge'].Background = ConvertTo-Brush '#EAEEF2'
            $controls['TxtPreviewStatus'].Foreground = ConvertTo-Brush '#57606A'
        }
    }
}

function Update-HeaderBadgeUI {
    param($info)
    if ($info.Origin -and $info.Origin.Slug) {
        $controls['TxtRepoBadge'].Text = "$($info.Origin.Slug) ($($info.Origin.Branch))"
    }
    else {
        $controls['TxtRepoBadge'].Text = '未检测到 GitHub origin'
    }

    if (-not $info.HasGh) {
        $controls['TxtAuthStatus'].Text = '未安装 gh CLI'
        $controls['AuthBadgeBorder'].Background = ConvertTo-Brush '#FFEBE9'
        $controls['AuthBadgeBorder'].BorderBrush = ConvertTo-Brush '#CF222E'
        $controls['TxtAuthStatus'].Foreground = ConvertTo-Brush '#CF222E'
        $controls['BtnGitHubLogout'].IsEnabled = $false
    }
    elseif (-not $info.Auth) {
        $controls['TxtAuthStatus'].Text = 'GitHub: 未登录'
        $controls['AuthBadgeBorder'].Background = ConvertTo-Brush '#FFF8C5'
        $controls['AuthBadgeBorder'].BorderBrush = ConvertTo-Brush '#D4A72C'
        $controls['TxtAuthStatus'].Foreground = ConvertTo-Brush '#7D4E00'
        $controls['BtnGitHubLogout'].IsEnabled = $false
    }
    else {
        $permLabel = if ($info.Perms -and $info.Perms.CanPush) { '可直推' } else { 'Fork+PR' }
        $controls['TxtAuthStatus'].Text = "@$($info.Auth.Login)（$permLabel）"
        $controls['AuthBadgeBorder'].Background = ConvertTo-Brush '#DAFBE1'
        $controls['AuthBadgeBorder'].BorderBrush = ConvertTo-Brush '#2DA44E'
        $controls['TxtAuthStatus'].Foreground = ConvertTo-Brush '#1A7F37'
        $controls['BtnGitHubLogout'].IsEnabled = $true
    }
}

function Update-HeaderStatus {
    Start-GuiWork -StatusText '正在检测仓库与 GitHub 登录状态...' -Work {
        $origin = Get-OriginInfo
        $gh = Get-GhExe
        $auth = Get-GitHubAuthInfo
        $perms = $null
        if ($origin -and $origin.Slug -and $auth) {
            $perms = Get-GitHubRepoPermissions -Slug $origin.Slug
        }
        return [pscustomobject]@{
            Origin = $origin
            HasGh  = [bool]$gh
            Auth   = $auth
            Perms  = $perms
        }
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Add-GuiLog 'warn' "状态检测失败: $err"
            return
        }
        $info = $res | Select-Object -Last 1
        Update-HeaderBadgeUI -info $info
    }
}

function Load-InitialData {
    Start-GuiWork -StatusText '正在加载应用列表与 GitHub 状态...' -Work {
        $apps = Get-BucketApps
        $wrapped = @(foreach ($a in $apps) {
            [pscustomobject]@{
                Selected     = $false
                Name         = $a.Name
                Version      = $a.Version
                Source       = $a.Source
                Publisher    = $a.Publisher
                Description  = $a.Description
                RelativePath = $a.RelativePath
                FullPath     = $a.FullPath
            }
        })
        $origin = Get-OriginInfo
        $gh = Get-GhExe
        $auth = Get-GitHubAuthInfo
        $perms = $null
        if ($origin -and $origin.Slug -and $auth) {
            $perms = Get-GitHubRepoPermissions -Slug $origin.Slug
        }
        return [pscustomobject]@{
            Apps   = $wrapped
            Origin = $origin
            HasGh  = [bool]$gh
            Auth   = $auth
            Perms  = $perms
        }
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Add-GuiLog 'warn' "初始化加载失败: $err"
            return
        }
        $data = $res | Select-Object -Last 1
        $script:AllBucketApps.Clear()
        foreach ($a in @($data.Apps)) {
            if ($null -ne $a) { $script:AllBucketApps.Add($a) }
        }
        Apply-BucketAppFilter
        Update-HeaderBadgeUI -info $data
    }
}

function Get-GuiGenerationOptions {
    $opts = @{}
    $map = @{
        AppName       = 'OptAppName'
        Publisher     = 'OptPublisher'
        Description   = 'OptDescription'
        Homepage      = 'OptHomepage'
        License       = 'OptLicense'
        Tag           = 'OptTag'
        Version       = 'OptVersion'
        Asset         = 'OptAsset'
        Ext           = 'OptExt'
        Bin           = 'OptBin'
        Shortcuts     = 'OptShortcuts'
        ExtractDir    = 'OptExtractDir'
        ExtractTo     = 'OptExtractTo'
        Uninstaller   = 'OptUninstaller'
    }
    foreach ($k in $map.Keys) {
        $v = [string]$controls[$map[$k]].Text
        if (-not [string]::IsNullOrWhiteSpace($v)) {
            $opts[$k] = $v.Trim()
        }
    }
    $selType = $controls['OptInstallerType'].SelectedItem
    if ($selType -and $selType.Content) {
        $opts['InstallerType'] = [string]$selType.Content
    }
    $opts['NoHooks'] = [bool]$controls['ChkNoHooks'].IsChecked
    return $opts
}

function Get-SelectedMode {
    $item = $controls['CmbMode'].SelectedItem
    if ($item -and $item.Tag) { return [string]$item.Tag }
    return 'auto'
}

function Split-GuiTargets {
    param([string]$Text)
    $list = [System.Collections.Generic.List[string]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($part in ($Text -split '[,，\r\n\s]+')) {
        $p = $part.Trim()
        if ($p -and $seen.Add($p)) { $list.Add($p) }
    }
    return @($list)
}

function Invoke-GuiGenerateAction {
    param(
        [switch]$SaveFiles,
        [switch]$SubmitAfter
    )
    $rawTargets = [string]$controls['TxtTargets'].Text
    $targets = Split-GuiTargets -Text $rawTargets
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先输入至少一个 GitHub 仓库或 winget 包 ID。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $source = if ($controls['RbGitHub'].IsChecked) { 'github' } else { 'winget' }
    $opts = Get-GuiGenerationOptions
    $mode = Get-SelectedMode
    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    $noSubmit = [bool]$controls['ChkNoSubmit'].IsChecked
    if ($SubmitAfter -and $noSubmit) {
        $noSubmit = $false
    }

    $statusText = if ($SubmitAfter) { "正在生成并提交 $($targets.Count) 个目标..." }
                  elseif ($SaveFiles) { "正在生成并写入 $($targets.Count) 个目标..." }
                  else { "正在生成并校验 $($targets.Count) 个目标..." }

    Set-PreviewBadge -Text '生成中...' -Kind 'idle'

    Start-GuiWork -StatusText $statusText -Arguments @{
        Source      = $source
        Targets     = $targets
        Options     = $opts
        SaveFiles   = [bool]$SaveFiles
        SubmitAfter = [bool]$SubmitAfter
        Mode        = $mode
        DryRun      = $dryRun
        NoSubmit    = $noSubmit
    } -Work {
        param($a)
        $isBatch = $a.Targets.Count -gt 1
        $generated = [System.Collections.Generic.List[object]]::new()
        $failed = [System.Collections.Generic.List[object]]::new()
        $submitItems = [System.Collections.Generic.List[object]]::new()
        $usedPaths = @{}

        foreach ($target in $a.Targets) {
            $tmp = $null
            try {
                Write-Title "生成: $target"
                $runOpts = if ($isBatch) { @{ NoHooks = [bool]$a.Options['NoHooks'] } } else { $a.Options }
                $res = if ($a.Source -eq 'github') {
                    New-GitHubManifest -Repo $target -Options $runOpts
                }
                else {
                    New-WingetManifest -PackageId $target -Options $runOpts
                }
                $destPath = Get-ManifestFullPath -Root $script:RepoRoot -Publisher $res.Publisher -AppName $res.AppName
                if ($usedPaths.ContainsKey($destPath)) {
                    Write-WarnMsg "输出路径与 $($usedPaths[$destPath]) 重复，已跳过: $target"
                    continue
                }
                $usedPaths[$destPath] = $target

                $jsonText = (ConvertTo-ManifestJson -Value $res.Manifest -Level 0) + "`n"
                $tmp = Join-Path ([System.IO.Path]::GetTempPath()) ("manifest-maker-gui-" + [guid]::NewGuid().ToString('N') + '.json')
                [System.IO.File]::WriteAllText($tmp, $jsonText, [System.Text.UTF8Encoding]::new($false))

                $val = Test-ManifestFile -Path $tmp
                $cv = if ($val.Valid) {
                    Test-ManifestCheckver -ManifestPath $tmp -ExpectedVersion $res.Version
                }
                else {
                    [pscustomobject]@{ Ran = $false; Passed = $false; Output = ($val.Errors -join '; ') }
                }

                if (-not $val.Valid) {
                    foreach ($e in $val.Errors) { Write-ErrorMsg $e }
                }
                elseif ($cv.Ran -and $cv.Passed) {
                    Write-Ok "checkver 通过: $($cv.Output)"
                }
                elseif ($cv.Ran) {
                    Write-WarnMsg "checkver 异常: $($cv.Output)"
                }
                else {
                    Write-WarnMsg "checkver 未运行: $($cv.Output)"
                }

                $savedPath = $null
                if ($a.SaveFiles -or $a.SubmitAfter) {
                    if (-not $val.Valid) {
                        Write-ErrorMsg "校验未通过，跳过写入: $target"
                        $failed.Add([pscustomobject]@{ Target = $target; Reason = ($val.Errors -join '; ') })
                        continue
                    }
                    if ($a.DryRun) {
                        Write-Info "[DryRun] 将写入: $destPath"
                        $savedPath = $destPath
                    }
                    else {
                        Write-ManifestFile -Path $destPath -Manifest $res.Manifest
                        Write-Ok "已写入: $destPath"
                        $savedPath = $destPath
                    }
                    $submitItems.Add([pscustomobject]@{
                        Path    = $savedPath
                        AppName = $res.AppName
                        Version = $res.Version
                        Source  = $res.Source
                        Kind    = 'upsert'
                    })
                }

                $generated.Add([pscustomobject]@{
                    Target    = $target
                    AppName   = $res.AppName
                    Version   = $res.Version
                    Source    = $res.Source
                    DestPath  = $destPath
                    Json      = $jsonText
                    Valid     = $val.Valid
                    Checkver  = $cv
                    Saved     = [bool]$savedPath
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

        $submittedOk = $null
        if ($a.SubmitAfter -and -not $a.NoSubmit -and $submitItems.Count -gt 0) {
            Write-Title '提交并推送'
            $submittedOk = Invoke-SubmitChanges -Items $submitItems.ToArray() -Mode $a.Mode -DryRun:$a.DryRun
        }

        return [pscustomobject]@{
            Generated   = $generated.ToArray()
            Failed      = $failed.ToArray()
            SubmittedOk = $submittedOk
            SavedCount  = $submitItems.Count
        }
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Set-PreviewBadge -Text '执行出错' -Kind 'error'
            Add-GuiLog 'error' $err
            return
        }
        $data = $res | Select-Object -Last 1
        $script:LastGeneratedItems.Clear()
        foreach ($g in $data.Generated) { $script:LastGeneratedItems.Add($g) }

        if ($data.Generated.Count -eq 1) {
            $g = $data.Generated[0]
            $controls['TxtManifestPreview'].Text = $g.Json
            if (-not $g.Valid) {
                Set-PreviewBadge -Text "基础校验未通过 ($($g.AppName))" -Kind 'error'
            }
            elseif ($g.Checkver.Ran -and $g.Checkver.Passed) {
                Set-PreviewBadge -Text "校验通过 · $($g.AppName) $($g.Version)" -Kind 'ok'
            }
            else {
                Set-PreviewBadge -Text "基础通过 · checkver 需确认" -Kind 'warn'
            }
        }
        elseif ($data.Generated.Count -gt 1) {
            $previewSb = [System.Text.StringBuilder]::new()
            [void]$previewSb.AppendLine("// 批量完成: 成功 $($data.Generated.Count) 个，失败 $($data.Failed.Count) 个")
            [void]$previewSb.AppendLine()
            foreach ($g in $data.Generated) {
                $st = if ($g.Valid -and $g.Checkver.Passed) { 'OK' } elseif ($g.Valid) { 'WARN' } else { 'FAIL' }
                [void]$previewSb.AppendLine("[$st] $($g.AppName) $($g.Version) -> $($g.DestPath)")
            }
            foreach ($f in $data.Failed) {
                [void]$previewSb.AppendLine("[FAIL] $($f.Target): $($f.Reason)")
            }
            $controls['TxtManifestPreview'].Text = $previewSb.ToString()
            $kind = if ($data.Failed.Count -eq 0) { 'ok' } else { 'warn' }
            Set-PreviewBadge -Text "批量: $($data.Generated.Count) 成功 / $($data.Failed.Count) 失败" -Kind $kind
        }
        else {
            $controls['TxtManifestPreview'].Text = "// 生成失败，请查看下方日志详情。"
            Set-PreviewBadge -Text '全部失败' -Kind 'error'
        }

        if ($null -ne $data.SubmittedOk) {
            if ($data.SubmittedOk) {
                Add-GuiLog 'ok' '提交/推送流程已完成。'
            }
            else {
                Add-GuiLog 'warn' '提交/推送未完成，请查看日志。'
            }
        }
    }
}

function Apply-BucketAppFilter {
    $query = [string]$controls['TxtAppSearch'].Text
    $script:FilteredBucketApps.Clear()
    $matched = Find-BucketApps -Apps $script:AllBucketApps.ToArray() -Query $query
    foreach ($app in $matched) {
        $script:FilteredBucketApps.Add($app)
    }
    $controls['TxtAppCount'].Text = "显示 $($script:FilteredBucketApps.Count) / 共 $($script:AllBucketApps.Count) 个应用"
}

function Load-BucketApps {
    Start-GuiWork -StatusText '正在读取 bucket 应用列表...' -Work {
        $apps = Get-BucketApps
        $wrapped = foreach ($a in $apps) {
            [pscustomobject]@{
                Selected     = $false
                Name         = $a.Name
                Version      = $a.Version
                Source       = $a.Source
                Publisher    = $a.Publisher
                Description  = $a.Description
                RelativePath = $a.RelativePath
                FullPath     = $a.FullPath
            }
        }
        return @($wrapped)
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Add-GuiLog 'error' "加载应用列表失败: $err"
            return
        }
        $script:AllBucketApps.Clear()
        foreach ($a in @($res)) {
            if ($null -ne $a) { $script:AllBucketApps.Add($a) }
        }
        Apply-BucketAppFilter
    }
}

# Event bindings
$controls['RbGitHub'].Add_Checked({
    $controls['LblTargetHint'].Text = '2. 输入 GitHub 仓库（owner/repo 或 URL，支持多行/逗号批量）'
})
$controls['RbWinget'].Add_Checked({
    $controls['LblTargetHint'].Text = '2. 输入 winget PackageIdentifier（支持多行/逗号批量）'
})

$controls['BtnRefreshStatus'].Add_Click({ Update-HeaderStatus })

$controls['BtnGitHubLogin'].Add_Click({
    $gh = Get-GhExe
    if (-not $gh) {
        [System.Windows.MessageBox]::Show("未找到 GitHub CLI (gh)。`n请先安装: scoop install main/gh", '缺少依赖', 'OK', 'Warning') | Out-Null
        return
    }
    $pwsh = Join-Path $PSHOME 'pwsh.exe'
    if (-not (Test-Path -LiteralPath $pwsh)) { $pwsh = 'pwsh' }
    Add-GuiLog 'step' '正在打开授权终端窗口，请在浏览器中完成 GitHub 登录...'
    $loginCmd = ". '$($script:GuiRoot.Replace("'", "''"))\lib\Common.ps1'; . '$($script:GuiRoot.Replace("'", "''"))\lib\GitHubAuth.ps1'; Invoke-GitHubLogin -ForceRefresh; Write-Host ''; Read-Host '完成后按回车关闭此窗口'"
    try {
        Start-Process -FilePath $pwsh -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $loginCmd) -Wait
        Reset-GitHubTokenCache
        Update-HeaderStatus
    }
    catch {
        Add-GuiLog 'error' "启动登录窗口失败: $($_.Exception.Message)"
    }
})

$controls['BtnGitHubLogout'].Add_Click({
    $ans = [System.Windows.MessageBox]::Show('确认退出当前 GitHub CLI 登录账号？', '确认', 'YesNo', 'Question')
    if ($ans -ne 'Yes') { return }
    Start-GuiWork -StatusText '正在退出 GitHub 登录...' -Work {
        return (Invoke-GitHubLogout)
    } -OnComplete {
        param($res, $err)
        Reset-GitHubTokenCache
        Update-HeaderStatus
    }
})

$controls['BtnGeneratePreview'].Add_Click({ Invoke-GuiGenerateAction })
$controls['BtnSaveOnly'].Add_Click({ Invoke-GuiGenerateAction -SaveFiles })
$controls['BtnGenerateAndSubmit'].Add_Click({ Invoke-GuiGenerateAction -SaveFiles -SubmitAfter })

$controls['BtnCopyPreview'].Add_Click({
    if ($controls['TxtManifestPreview'].Text) {
        [System.Windows.Clipboard]::SetText($controls['TxtManifestPreview'].Text)
        Add-GuiLog 'ok' '已复制 manifest JSON 到剪贴板。'
    }
})

# Tab 2: Check & Submit
$controls['BtnAddManifestFiles'].Add_Click({
    $dlg = [System.Windows.Forms.OpenFileDialog]::new()
    $dlg.Filter = 'Scoop Manifest (*.json)|*.json|所有文件 (*.*)|*.*'
    $dlg.Multiselect = $true
    $bucketDir = Join-Path $script:RepoRoot 'bucket'
    if (Test-Path -LiteralPath $bucketDir) { $dlg.InitialDirectory = $bucketDir }
    if ($dlg.ShowDialog() -ne [System.Windows.Forms.DialogResult]::OK) { return }
    foreach ($f in $dlg.FileNames) {
        if ($script:SubmitFiles | Where-Object { $_.Path -ieq $f }) { continue }
        $appName = [System.IO.Path]::GetFileNameWithoutExtension($f)
        $version = ''
        $source = ''
        try {
            $j = [System.IO.File]::ReadAllText($f) | ConvertFrom-Json
            $version = [string]$j.version
            $source = if ($j.checkver.winget) { 'winget' } elseif ($j.checkver.github) { 'github' } else { 'manual' }
        }
        catch { }
        $script:SubmitFiles.Add([pscustomobject]@{
            AppName = $appName
            Version = $version
            Source  = $source
            Status  = '待校验'
            Path    = $f
        })
    }
})

$controls['BtnRemoveSelectedFiles'].Add_Click({
    $selected = @($controls['DgSubmitFiles'].SelectedItems)
    foreach ($item in $selected) { [void]$script:SubmitFiles.Remove($item) }
})

$controls['BtnClearManifestFiles'].Add_Click({
    $script:SubmitFiles.Clear()
    $controls['TxtCheckDetails'].Text = ''
})

$controls['BtnCheckSelected'].Add_Click({
    if ($script:SubmitFiles.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先添加至少一个 manifest 文件。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $paths = @($script:SubmitFiles | ForEach-Object { $_.Path })
    Start-GuiWork -StatusText "正在校验 $($paths.Count) 个 manifest..." -Arguments @{ Paths = $paths } -Work {
        param($a)
        $results = @()
        foreach ($p in $a.Paths) {
            $val = Test-ManifestFile -Path $p
            $ver = ''
            try { $ver = [string](([System.IO.File]::ReadAllText($p) | ConvertFrom-Json).version) } catch { }
            $cv = if ($val.Valid) { Test-ManifestCheckver -ManifestPath $p -ExpectedVersion $ver } else { $null }
            $results += [pscustomobject]@{
                Path     = $p
                Valid    = $val.Valid
                Errors   = $val.Errors.ToArray()
                Checkver = $cv
            }
        }
        return $results
    } -OnComplete {
        param($res, $err)
        if ($err) { Add-GuiLog 'error' $err; return }
        $sb = [System.Text.StringBuilder]::new()
        foreach ($r in @($res)) {
            $row = $script:SubmitFiles | Where-Object { $_.Path -ieq $r.Path } | Select-Object -First 1
            if ($row) {
                $status = if (-not $r.Valid) { '基础校验失败' }
                          elseif ($r.Checkver -and $r.Checkver.Ran -and $r.Checkver.Passed) { '通过' }
                          elseif ($r.Checkver -and $r.Checkver.Ran) { 'checkver 异常' }
                          else { '基础通过' }
                $idx = $script:SubmitFiles.IndexOf($row)
                if ($idx -ge 0) {
                    $script:SubmitFiles[$idx] = [pscustomobject]@{
                        AppName = $row.AppName
                        Version = $row.Version
                        Source  = $row.Source
                        Status  = $status
                        Path    = $row.Path
                    }
                }
            }
            [void]$sb.AppendLine("=== $($r.Path) ===")
            if (-not $r.Valid) {
                foreach ($e in $r.Errors) { [void]$sb.AppendLine("  [x] $e") }
            }
            else {
                [void]$sb.AppendLine('  [OK] JSON 与基础字段校验通过')
                if ($r.Checkver) {
                    [void]$sb.AppendLine("  checkver: $($r.Checkver.Output)")
                }
            }
            [void]$sb.AppendLine()
        }
        $controls['TxtCheckDetails'].Text = $sb.ToString()
    }
})

$controls['BtnSubmitSelected'].Add_Click({
    if ($script:SubmitFiles.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先添加至少一个 manifest 文件。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $items = @($script:SubmitFiles | ForEach-Object {
        [pscustomobject]@{
            Path    = $_.Path
            AppName = $_.AppName
            Version = $_.Version
            Source  = $_.Source
            Kind    = 'upsert'
        }
    })
    $mode = Get-SelectedMode
    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    Start-GuiWork -StatusText "正在提交 $($items.Count) 个 manifest..." -Arguments @{
        Items  = $items
        Mode   = $mode
        DryRun = $dryRun
    } -Work {
        param($a)
        return (Invoke-SubmitChanges -Items $a.Items -Mode $a.Mode -DryRun:$a.DryRun)
    } -OnComplete {
        param($res, $err)
        if ($err) { Add-GuiLog 'error' $err; return }
        if ($res | Select-Object -Last 1) {
            Add-GuiLog 'ok' '提交完成。'
            Load-BucketApps
        }
        else {
            Add-GuiLog 'warn' '提交未完成，请查看日志。'
        }
    }
})

# Tab 3: Manage Apps
$controls['TxtAppSearch'].Add_TextChanged({ Apply-BucketAppFilter })
$controls['BtnRefreshApps'].Add_Click({ Load-BucketApps })
$controls['BtnSelectAllApps'].Add_Click({
    foreach ($a in $script:FilteredBucketApps) { $a.Selected = $true }
    $controls['DgBucketApps'].Items.Refresh()
})
$controls['BtnUnselectAllApps'].Add_Click({
    foreach ($a in $script:FilteredBucketApps) { $a.Selected = $false }
    $controls['DgBucketApps'].Items.Refresh()
})

$controls['BtnDeleteApps'].Add_Click({
    $selected = @($script:AllBucketApps | Where-Object { $_.Selected })
    if ($selected.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先勾选要删除的应用。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $names = ($selected | ForEach-Object { $_.Name }) -join "`n  - "
    $msg = "确认删除以下 $($selected.Count) 个应用？`n  - $names"
    $ans = [System.Windows.MessageBox]::Show($msg, '确认删除', 'YesNo', 'Warning')
    if ($ans -ne 'Yes') { return }

    $mode = Get-SelectedMode
    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    $noSubmit = [bool]$controls['ChkNoSubmit'].IsChecked
    $paths = @($selected | ForEach-Object { $_.FullPath })

    Start-GuiWork -StatusText "正在删除 $($selected.Count) 个应用..." -Arguments @{
        Paths    = $paths
        Mode     = $mode
        DryRun   = $dryRun
        NoSubmit = $noSubmit
    } -Work {
        param($a)
        if ($a.NoSubmit -and -not $a.DryRun) {
            foreach ($p in $a.Paths) {
                if (Test-Path -LiteralPath $p) {
                    Remove-Item -LiteralPath $p -Force
                    Write-Ok "已删除文件: $p"
                }
                Remove-EmptyParentDirectories -Path $p
            }
            return $true
        }
        return (Invoke-SubmitDelete -RelativePaths $a.Paths -Mode $a.Mode -DryRun:$a.DryRun)
    } -OnComplete {
        param($res, $err)
        if ($err) { Add-GuiLog 'error' $err; return }
        Load-BucketApps
    }
})

# Log buttons
$controls['BtnCopyLog'].Add_Click({
    if ($controls['TxtLog'].Text) {
        [System.Windows.Clipboard]::SetText($controls['TxtLog'].Text)
    }
})
$controls['BtnClearLog'].Add_Click({ $controls['TxtLog'].Clear() })

# Load initial data once window opens
$window.Add_ContentRendered({
    Add-GuiLog 'info' "仓库根目录: $script:RepoRoot"
    Load-InitialData
})

$window.Add_Closed({
    $logTimer.Stop()
    $jobTimer.Stop()
    if ($script:ActiveJob) {
        $script:ActiveJob = $null
        [Environment]::Exit(0)
    }
})

[void]$window.ShowDialog()
