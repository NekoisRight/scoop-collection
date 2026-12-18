#Requires -Version 7.0
<#
.SYNOPSIS
    Regenerate the app list in README.md and the full app table in APPS.md from the manifests under bucket/.

.DESCRIPTION
    README.md keeps a compact block between <!-- apps:start --> and <!-- apps:end -->
    (app count, link to APPS.md, and a collapsed list of app names).
    APPS.md is regenerated in full with the app table (descriptions are truncated to keep the file small).
#>

param(
    [string]$ReadmePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'README.md'),
    [string]$AppsPath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'APPS.md'),
    [string]$BucketDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bucket'),
    [int]$MaxDescriptionLength = 120
)

$ErrorActionPreference = 'Stop'

$startMarker = '<!-- apps:start -->'
$endMarker = '<!-- apps:end -->'

if (-not (Test-Path -LiteralPath $BucketDir)) {
    throw "Bucket directory not found: $BucketDir"
}
if (-not (Test-Path -LiteralPath $ReadmePath)) {
    throw "README not found: $ReadmePath"
}

function Format-Description {
    param([string]$Text, [int]$MaxLength)
    $desc = ($Text -replace '\r?\n', ' ').Trim()
    if (-not $desc) { return '-' }
    if ($MaxLength -gt 0 -and $desc.Length -gt $MaxLength) {
        $desc = $desc.Substring(0, $MaxLength - 1).TrimEnd() + '…'
    }
    return ($desc -replace '\|', '\|')
}

$apps = foreach ($file in Get-ChildItem -LiteralPath $BucketDir -Recurse -Filter '*.json' -File) {
    $json = $null
    try {
        $json = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-Warning "Skipping invalid manifest $($file.FullName): $($_.Exception.Message)"
        continue
    }
    [pscustomobject]@{
        Name        = $file.BaseName
        Description = Format-Description -Text ([string]$json.description) -MaxLength $MaxDescriptionLength
    }
}
$apps = @($apps | Sort-Object -Property @{ Expression = { $_.Name.ToLowerInvariant() } })

# APPS.md: full table
$tableLines = [System.Collections.Generic.List[string]]::new()
$tableLines.Add('| 应用 | 说明 |')
$tableLines.Add('| --- | --- |')
foreach ($app in $apps) {
    $tableLines.Add("| ``$($app.Name)`` | $($app.Description) |")
}
$appsContent = (@(
    '# collection 应用列表'
    ''
    '> 本文件由 [`script/update-readme.ps1`](script/update-readme.ps1) 根据 `bucket/` 下的清单自动生成，请勿手动修改。'
    ''
    "共 **$($apps.Count)** 个应用。"
    ''
) + $tableLines -join "`n") + "`n"
if (-not (Test-Path -LiteralPath $AppsPath) -or ([System.IO.File]::ReadAllText($AppsPath) -ne $appsContent)) {
    [System.IO.File]::WriteAllText($AppsPath, $appsContent, [System.Text.UTF8Encoding]::new($false))
    Write-Host "APPS.md updated with $($apps.Count) app(s)."
}
else {
    Write-Host "APPS.md is already up to date ($($apps.Count) app(s))."
}

# README.md: compact block
$readmeLines = [System.Collections.Generic.List[string]]::new()
$readmeLines.Add("共 **$($apps.Count)** 个应用，完整列表与说明见 [APPS.md](APPS.md)。")
if ($apps.Count -gt 0) {
    $readmeLines.Add('')
    $readmeLines.Add('<details>')
    $readmeLines.Add('<summary>应用名称列表</summary>')
    $readmeLines.Add('')
    $readmeLines.Add((($apps | ForEach-Object { "``$($_.Name)``" }) -join ' · '))
    $readmeLines.Add('')
    $readmeLines.Add('</details>')
}
$block = $readmeLines -join "`n"

$content = [System.IO.File]::ReadAllText($ReadmePath) -replace "`r`n", "`n"
$startIdx = $content.IndexOf($startMarker, [System.StringComparison]::Ordinal)
$endIdx = $content.IndexOf($endMarker, [System.StringComparison]::Ordinal)
if ($startIdx -lt 0 -or $endIdx -lt 0 -or $endIdx -lt $startIdx) {
    throw "Markers not found in README.md: $startMarker / $endMarker"
}

$before = $content.Substring(0, $startIdx)
$after = $content.Substring($endIdx + $endMarker.Length)
$updated = $before + $startMarker + "`n" + $block + "`n" + $endMarker + $after

if ($updated -ne $content) {
    [System.IO.File]::WriteAllText($ReadmePath, $updated, [System.Text.UTF8Encoding]::new($false))
    Write-Host "README updated with $($apps.Count) app(s)."
}
else {
    Write-Host "README app list is already up to date ($($apps.Count) app(s))."
}
