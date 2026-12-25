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
$script:LastSavedItems = [System.Collections.Generic.List[object]]::new()
$script:CanCreateManifest = $false
$script:CanWriteLocal = $false
$script:CanPushGenerated = $false
$script:ProbedResults = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$script:ProbedByKey = @{}
$script:AllBucketApps = [System.Collections.Generic.List[object]]::new()
$script:FilteredBucketApps = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
$script:IsBusy = $false
$script:ActiveJob = $null
$script:LogQueue = [System.Collections.Concurrent.ConcurrentQueue[string]]::new()

$controls['LbProbedTargets'].ItemsSource = $script:ProbedResults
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

function Update-StepButtons {
    $controls['BtnCreateManifest'].IsEnabled = (-not $script:IsBusy) -and $script:CanCreateManifest
    $controls['BtnWriteLocal'].IsEnabled = (-not $script:IsBusy) -and $script:CanWriteLocal
    $controls['BtnPushGenerated'].IsEnabled = (-not $script:IsBusy) -and $script:CanPushGenerated
}

function Reset-GeneratePipeline {
    $script:LastGeneratedItems.Clear()
    $script:LastSavedItems.Clear()
    $script:CanWriteLocal = $false
    $script:CanPushGenerated = $false
    Update-StepButtons
}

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
        'BtnProbeAssets', 'BtnRefreshApps', 'BtnDeleteLocalApps', 'BtnDeleteApps') {
        $controls[$btnName].IsEnabled = (-not $Busy)
    }
    Update-StepButtons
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
        $controls['BtnGitHubLogin'].Visibility = 'Visible'
        $controls['BtnGitHubLogout'].Visibility = 'Collapsed'
    }
    elseif (-not $info.Auth) {
        $controls['TxtAuthStatus'].Text = 'GitHub: 未登录'
        $controls['AuthBadgeBorder'].Background = ConvertTo-Brush '#FFF8C5'
        $controls['AuthBadgeBorder'].BorderBrush = ConvertTo-Brush '#D4A72C'
        $controls['TxtAuthStatus'].Foreground = ConvertTo-Brush '#7D4E00'
        $controls['BtnGitHubLogin'].Visibility = 'Visible'
        $controls['BtnGitHubLogout'].Visibility = 'Collapsed'
    }
    else {
        $permLabel = if ($info.Perms -and $info.Perms.CanPush) { '可直推' } else { 'Fork+PR' }
        $controls['TxtAuthStatus'].Text = "@$($info.Auth.Login)（$permLabel）"
        $controls['AuthBadgeBorder'].Background = ConvertTo-Brush '#DAFBE1'
        $controls['AuthBadgeBorder'].BorderBrush = ConvertTo-Brush '#2DA44E'
        $controls['TxtAuthStatus'].Foreground = ConvertTo-Brush '#1A7F37'
        $controls['BtnGitHubLogin'].Visibility = 'Collapsed'
        $controls['BtnGitHubLogout'].Visibility = 'Visible'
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

function Get-SelectedPrefer {
    $item = $controls['CmbPrefer'].SelectedItem
    if ($item -and $item.Tag) { return [string]$item.Tag }
    return 'portable'
}

function Clear-ProbeAssetsPanel {
    $script:ProbedResults.Clear()
    $script:ProbedByKey = @{}
    $script:CanCreateManifest = $false
    $controls['DgProbeAssets'].ItemsSource = $null
    $controls['TxtProbeInfo'].Text = ''
    $controls['LbProbedTargets'].Visibility = 'Collapsed'
    $controls['ColProbeTargets'].Width = [System.Windows.GridLength]::new(0)
    $controls['PanelProbeAssets'].Visibility = 'Collapsed'
    Reset-GeneratePipeline
}

function Show-ProbedTargetEntry {
    param($Entry)
    if ($null -eq $Entry) { return }
    try { [void]$controls['DgProbeAssets'].CommitEdit() } catch { }
    $controls['DgProbeAssets'].ItemsSource = $Entry.Items
    $controls['TxtProbeInfo'].Text = "$($Entry.Target) · $($Entry.Version)（共 $($Entry.Items.Count) 项）"
}

function Get-GuiGenerationOptions {
    $opts = @{}
    $map = @{
        AppName     = 'OptAppName'
        Description = 'OptDescription'
        Homepage    = 'OptHomepage'
        License     = 'OptLicense'
        Bin         = 'OptBin'
        Shortcuts   = 'OptShortcuts'
        Link        = 'OptLink'
        Cleanup     = 'OptCleanup'
        Persist     = 'OptPersist'
        Uninstaller = 'OptUninstaller'
    }
    foreach ($k in $map.Keys) {
        $v = [string]$controls[$map[$k]].Text
        if (-not [string]::IsNullOrWhiteSpace($v)) {
            $opts[$k] = $v.Trim()
        }
    }
    $opts['NoHooks'] = [bool]$controls['ChkNoHooks'].IsChecked
    $opts['Prefer'] = Get-SelectedPrefer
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
    return $list.ToArray()
}

function Invoke-GuiPushStep {
    if ($script:LastSavedItems.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先完成「3. 写入本地」，再执行提交并推送。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $items = @($script:LastSavedItems)
    $mode = Get-SelectedMode
    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    Set-PreviewBadge -Text '正在提交推送...' -Kind 'idle'

    Start-GuiWork -StatusText "正在提交并推送 $($items.Count) 个 manifest..." -Arguments @{
        Items  = $items
        Mode   = $mode
        DryRun = $dryRun
    } -Work {
        param($a)
        Write-Title '提交并推送'
        return (Invoke-SubmitChanges -Items $a.Items -Mode $a.Mode -DryRun:$a.DryRun)
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Set-PreviewBadge -Text '提交失败' -Kind 'error'
            Add-GuiLog 'error' "提交失败: $err"
            return
        }
        $ok = [bool]($res | Select-Object -Last 1)
        if ($ok) {
            $script:CanPushGenerated = $false
            Update-StepButtons
            $label = if ([bool]$controls['ChkDryRun'].IsChecked) { '演练提交完成' } else { '已提交并推送' }
            Set-PreviewBadge -Text $label -Kind 'ok'
            Add-GuiLog 'ok' '提交/推送流程已完成。'
            if (-not [bool]$controls['ChkDryRun'].IsChecked) { Load-BucketApps }
        }
        else {
            Set-PreviewBadge -Text '提交未完成' -Kind 'warn'
            Add-GuiLog 'warn' '提交/推送未完成，请查看日志。'
        }
    }
}

function Invoke-GuiWriteLocalStep {
    param([switch]$AutoPush)
    $validItems = @($script:LastGeneratedItems | Where-Object { $_.Valid })
    if ($validItems.Count -eq 0) {
        [System.Windows.MessageBox]::Show('没有通过基础校验的 manifest，请先执行「2. 创建并校验」。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $warnItems = @($validItems | Where-Object { $_.Checkver -and $_.Checkver.Ran -and -not $_.Checkver.Passed })
    if ($warnItems.Count -gt 0 -and -not $AutoPush) {
        $names = ($warnItems | ForEach-Object { $_.AppName }) -join ', '
        $ans = [System.Windows.MessageBox]::Show("以下应用 checkver 校验存在异常，仍要写入本地吗？`n$names", '确认写入', 'YesNo', 'Warning')
        if ($ans -ne 'Yes') { return }
    }

    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    $script:LastSavedItems.Clear()
    $written = 0
    foreach ($it in $validItems) {
        try {
            if ($dryRun) {
                Add-GuiLog 'info' "[DryRun] 将写入: $($it.DestPath)"
            }
            else {
                $dir = Split-Path -Parent $it.DestPath
                if ($dir -and -not (Test-Path -LiteralPath $dir)) {
                    New-Item -ItemType Directory -Path $dir -Force | Out-Null
                }
                [System.IO.File]::WriteAllText($it.DestPath, $it.Json, [System.Text.UTF8Encoding]::new($false))
                Add-GuiLog 'ok' "已写入本地: $($it.DestPath)"
            }
            $script:LastSavedItems.Add([pscustomobject]@{
                    Path    = $it.DestPath
                    AppName = $it.AppName
                    Version = $it.Version
                    Source  = $it.Source
                    Kind    = 'upsert'
                })
            $written++
        }
        catch {
            Add-GuiLog 'error' "写入 $($it.AppName) 失败: $($_.Exception.Message)"
        }
    }
    Flush-LogQueue

    if ($written -eq 0) {
        Set-PreviewBadge -Text '写入本地失败' -Kind 'error'
        return
    }

    $script:CanWriteLocal = $false
    $script:CanPushGenerated = $true
    Update-StepButtons
    $badgePrefix = if ($dryRun) { '[DryRun] 准备推送' } else { "已写入本地 $written 个 · 待推送" }
    Set-PreviewBadge -Text $badgePrefix -Kind 'ok'

    if ($AutoPush) {
        Invoke-GuiPushStep
    }
    elseif (-not $dryRun) {
        Load-BucketApps
    }
}

function Invoke-GuiCreateStep {
    $rawTargets = [string]$controls['TxtTargets'].Text
    $targets = @(Split-GuiTargets -Text $rawTargets)
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先输入至少一个 GitHub 仓库或 winget 包 ID。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $source = if ($controls['RbGitHub'].IsChecked) { 'github' } else { 'winget' }
    if ($script:ProbedResults.Count -eq 0 -or $controls['PanelProbeAssets'].Visibility -ne 'Visible') {
        [System.Windows.MessageBox]::Show('请先点击「1. 探测资源」查看并确认包类型，再进行创建和校验。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $opts = Get-GuiGenerationOptions

    # Require every probed target to have at least one checked package
    $targetOverrides = @{}
    $effectiveTargets = [System.Collections.Generic.List[string]]::new()
    try { [void]$controls['DgProbeAssets'].CommitEdit() } catch { }
    foreach ($t in $targets) {
        $key = "$source|$t"
        if (-not $script:ProbedByKey.ContainsKey($key)) {
            Add-GuiLog 'warn' "跳过未探测的目标: $t"
            continue
        }
        $entry = $script:ProbedByKey[$key]
        $checked = @($entry.Items | Where-Object { $_.Selected })
        if ($checked.Count -eq 0) {
            [System.Windows.MessageBox]::Show("目标 $($entry.Target) 没有勾选任何资源，请至少勾选一项。", '提示', 'OK', 'Warning') | Out-Null
            return
        }
        $ov = @{}
        if ($source -eq 'github') {
            $specs = foreach ($c in $checked) {
                if ($c.Arch -in '64bit', '32bit', 'arm64') { "$($c.Arch)=$($c.Name)" } else { $c.Name }
            }
            $ov['Asset'] = ($specs -join ',')
        }
        elseif ($source -eq 'winget') {
            $exts = @($checked | ForEach-Object { $_.Ext } | Where-Object { $_ } | Select-Object -Unique)
            if ($exts.Count -gt 1) {
                Add-GuiLog 'warn' "$($entry.Target): winget 每次只能使用一种扩展名（已勾选: $($exts -join ', ')），将使用 .$($exts[0])。"
            }
            if ($exts.Count -gt 0) { $ov['Ext'] = $exts[0] }
        }
        if ($ov.Count -gt 0 -or $entry.Prefetched) {
            if ($entry.Prefetched) { $ov['Prefetched'] = $entry.Prefetched }
            $targetOverrides[$t] = $ov
        }
        $effectiveTargets.Add($t)
    }
    if ($effectiveTargets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('当前输入与已探测目标不匹配，请重新点击「1. 探测资源」。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $targets = $effectiveTargets.ToArray()

    Reset-GeneratePipeline
    Set-PreviewBadge -Text '正在创建并校验...' -Kind 'idle'

    Start-GuiWork -StatusText "正在创建并校验 $($targets.Count) 个目标..." -Arguments @{
        Source          = $source
        Targets         = $targets
        Options         = $opts
        TargetOverrides = $targetOverrides
    } -Work {
        param($a)
        $isBatch = $a.Targets.Count -gt 1
        $generated = [System.Collections.Generic.List[object]]::new()
        $failed = [System.Collections.Generic.List[object]]::new()
        $usedPaths = @{}

        foreach ($target in $a.Targets) {
            $tmp = $null
            try {
                Write-Title "创建: $target"
                $runOpts = if ($isBatch) { @{ NoHooks = [bool]$a.Options['NoHooks']; Prefer = [string]$a.Options['Prefer'] } } else { $a.Options.Clone() }
                if ($a.TargetOverrides -and $a.TargetOverrides.ContainsKey($target)) {
                    $ov = $a.TargetOverrides[$target]
                    foreach ($ok in $ov.Keys) {
                        if (-not $runOpts.ContainsKey($ok) -or [string]::IsNullOrWhiteSpace([string]$runOpts[$ok])) {
                            $runOpts[$ok] = $ov[$ok]
                        }
                    }
                }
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

                $generated.Add([pscustomobject]@{
                    Target   = $target
                    AppName  = $res.AppName
                    Version  = $res.Version
                    Source   = $res.Source
                    DestPath = $destPath
                    Json     = $jsonText
                    Valid    = $val.Valid
                    Checkver = $cv
                })
            }
            catch {
                Write-ErrorMsg "创建 $target 失败: $($_.Exception.Message)"
                $failed.Add([pscustomobject]@{ Target = $target; Reason = $_.Exception.Message })
            }
            finally {
                if ($tmp) { Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue }
            }
        }

        return [pscustomobject]@{
            Generated = $generated.ToArray()
            Failed    = $failed.ToArray()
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
                Set-PreviewBadge -Text "校验通过 · $($g.AppName) $($g.Version)（可写入本地）" -Kind 'ok'
            }
            else {
                Set-PreviewBadge -Text "基础通过 · checkver 需确认" -Kind 'warn'
            }
        }
        elseif ($data.Generated.Count -gt 1) {
            $previewSb = [System.Text.StringBuilder]::new()
            [void]$previewSb.AppendLine("// 批量校验完成: 成功 $($data.Generated.Count) 个，失败 $($data.Failed.Count) 个")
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
            Set-PreviewBadge -Text "批量: $($data.Generated.Count) 成功 / $($data.Failed.Count) 失败（可写入本地）" -Kind $kind
        }
        else {
            $controls['TxtManifestPreview'].Text = "// 创建失败，请查看下方日志详情。"
            Set-PreviewBadge -Text '全部失败' -Kind 'error'
        }

        $validCount = @($data.Generated | Where-Object { $_.Valid }).Count
        $script:CanWriteLocal = ($validCount -gt 0)
        $script:CanPushGenerated = $false
        Update-StepButtons

        $allPassed = ($data.Failed.Count -eq 0) -and ($data.Generated.Count -gt 0) -and (@($data.Generated | Where-Object { -not $_.Valid -or ($_.Checkver.Ran -and -not $_.Checkver.Passed) }).Count -eq 0)
        $autoSave = [bool]$controls['ChkAutoSave'].IsChecked
        $autoPush = [bool]$controls['ChkAutoPush'].IsChecked
        if ($autoSave) {
            if ($allPassed) {
                Add-GuiLog 'step' '校验全部通过，自动执行下一步：写入本地...'
                Invoke-GuiWriteLocalStep -AutoPush:$autoPush
            }
            else {
                Add-GuiLog 'warn' '存在失败或 checkver 异常项，已暂停在预览阶段，请检查后再决定是否点击「3. 写入本地」。'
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
    $controls['LblTargetHint'].Text = '2. 输入仓库（可换行批量添加）'
    Clear-ProbeAssetsPanel
})
$controls['RbWinget'].Add_Checked({
    $controls['LblTargetHint'].Text = '2. 输入包名（可换行批量添加）'
    Clear-ProbeAssetsPanel
})
$controls['TxtTargets'].Add_TextChanged({
    Clear-ProbeAssetsPanel
})
$controls['ChkAutoPush'].Add_Checked({
    $controls['ChkAutoSave'].IsChecked = $true
})
$controls['ChkAutoSave'].Add_Unchecked({
    $controls['ChkAutoPush'].IsChecked = $false
})
$controls['BtnClearProbe'].Add_Click({ Clear-ProbeAssetsPanel })
$controls['LbProbedTargets'].Add_SelectionChanged({
    $sel = $controls['LbProbedTargets'].SelectedItem
    if ($sel) { Show-ProbedTargetEntry -Entry $sel }
})

$controls['BtnProbeAssets'].Add_Click({
    $targets = @(Split-GuiTargets -Text ([string]$controls['TxtTargets'].Text))
    if ($targets.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先输入至少一个 GitHub 仓库或 winget 包 ID。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $source = if ($controls['RbGitHub'].IsChecked) { 'github' } else { 'winget' }
    $prefer = Get-SelectedPrefer

    Start-GuiWork -StatusText "正在探测 $($targets.Count) 个目标的可用资源..." -Arguments @{
        Source  = $source
        Targets = $targets
        Prefer  = $prefer
        Tag     = ''
        Version = ''
    } -Work {
        param($a)
        $results = [System.Collections.Generic.List[object]]::new()
        $failed = [System.Collections.Generic.List[object]]::new()
        $idx = 0
        foreach ($t in $a.Targets) {
            $idx++
            try {
                if ($a.Targets.Count -gt 1) { Write-Title "探测 $idx/$($a.Targets.Count): $t" }
                $probe = if ($a.Source -eq 'github') {
                    Get-GitHubReleaseProbe -Repo $t -Tag $a.Tag -Prefer $a.Prefer
                }
                else {
                    Get-WingetPackageProbe -PackageId $t -Version $a.Version -Prefer $a.Prefer
                }
                $results.Add([pscustomobject]@{
                        RawTarget = $t
                        Probe     = $probe
                    })
            }
            catch {
                Write-ErrorMsg "探测 $t 失败: $($_.Exception.Message)"
                $failed.Add([pscustomobject]@{ Target = $t; Reason = $_.Exception.Message })
            }
        }
        return [pscustomobject]@{
            Results = $results.ToArray()
            Failed  = $failed.ToArray()
        }
    } -OnComplete {
        param($res, $err)
        if ($err) {
            Add-GuiLog 'error' "探测资源失败: $err"
            return
        }
        $data = $res | Select-Object -Last 1
        Clear-ProbeAssetsPanel
        foreach ($r in @($data.Results)) {
            $probe = $r.Probe
            $obsItems = [System.Collections.ObjectModel.ObservableCollection[object]]::new()
            foreach ($it in @($probe.Items)) { $obsItems.Add($it) }
            $entry = [pscustomobject]@{
                RawTarget    = $r.RawTarget
                Source       = $probe.Source
                Target       = $probe.Target
                Version      = $probe.Version
                DisplayLabel = "$($probe.Target) ($($probe.Version))"
                Items        = $obsItems
                Prefetched   = $probe.Prefetched
            }
            $script:ProbedResults.Add($entry)
            $script:ProbedByKey["$($probe.Source)|$($r.RawTarget)"] = $entry
        }
        if ($script:ProbedResults.Count -eq 0) {
            Add-GuiLog 'warn' '没有探测到任何可用资源。'
            return
        }
        if ($script:ProbedResults.Count -gt 1) {
            $controls['ColProbeTargets'].Width = [System.Windows.GridLength]::new(185)
            $controls['LbProbedTargets'].Visibility = 'Visible'
        }
        else {
            $controls['ColProbeTargets'].Width = [System.Windows.GridLength]::new(0)
            $controls['LbProbedTargets'].Visibility = 'Collapsed'
        }
        $controls['PanelProbeAssets'].Visibility = 'Visible'
        $controls['LbProbedTargets'].SelectedIndex = 0
        Show-ProbedTargetEntry -Entry $script:ProbedResults[0]
        $script:CanCreateManifest = $true
        Update-StepButtons

        $failText = if ($data.Failed.Count -gt 0) { "，失败 $($data.Failed.Count) 个" } else { '' }
        Add-GuiLog 'ok' "探测完成: 成功 $($script:ProbedResults.Count) 个$failText。确认勾选后点击「2. 创建并校验」。"
    }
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

$controls['BtnCreateManifest'].Add_Click({ Invoke-GuiCreateStep })
$controls['BtnWriteLocal'].Add_Click({ Invoke-GuiWriteLocalStep })
$controls['BtnPushGenerated'].Add_Click({ Invoke-GuiPushStep })

$controls['BtnCopyPreview'].Add_Click({
    if ($controls['TxtManifestPreview'].Text) {
        [System.Windows.Clipboard]::SetText($controls['TxtManifestPreview'].Text)
        Add-GuiLog 'ok' '已复制 manifest JSON 到剪贴板。'
    }
})

# Tab 2: Manage Apps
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

function Invoke-GuiDeleteApps {
    param([switch]$LocalOnly)
    [void]$controls['DgBucketApps'].CommitEdit()
    $selected = @($script:AllBucketApps | Where-Object { $_.Selected })
    if ($selected.Count -eq 0) {
        [System.Windows.MessageBox]::Show('请先勾选要删除的应用。', '提示', 'OK', 'Warning') | Out-Null
        return
    }
    $names = ($selected | ForEach-Object { $_.Name }) -join "`n  - "
    $msg = if ($LocalOnly) {
        "确认仅从本地删除以下 $($selected.Count) 个应用？（不会执行 git 提交或推送）`n  - $names"
    }
    else {
        "确认删除以下 $($selected.Count) 个应用并提交推送？`n  - $names"
    }
    $ans = [System.Windows.MessageBox]::Show($msg, '确认删除', 'YesNo', 'Warning')
    if ($ans -ne 'Yes') { return }

    $mode = Get-SelectedMode
    $dryRun = [bool]$controls['ChkDryRun'].IsChecked
    $paths = @($selected | ForEach-Object { $_.FullPath })
    $statusText = if ($LocalOnly) { "正在从本地删除 $($selected.Count) 个应用..." } else { "正在删除并提交 $($selected.Count) 个应用..." }

    Start-GuiWork -StatusText $statusText -Arguments @{
        Paths     = $paths
        Mode      = $mode
        DryRun    = $dryRun
        LocalOnly = [bool]$LocalOnly
    } -Work {
        param($a)
        if ($a.LocalOnly) {
            foreach ($p in $a.Paths) {
                if (Test-Path -LiteralPath $p) {
                    Remove-Item -LiteralPath $p -Force
                    Write-Ok "已仅从本地删除: $p"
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
}

$controls['BtnDeleteLocalApps'].Add_Click({ Invoke-GuiDeleteApps -LocalOnly })
$controls['BtnDeleteApps'].Add_Click({ Invoke-GuiDeleteApps })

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
