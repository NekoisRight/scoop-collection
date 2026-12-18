#Requires -Version 7.0
<#
.SYNOPSIS
    Regenerate the app list in README.md from the manifests under bucket/.

.DESCRIPTION
    Replaces the block between <!-- apps:start --> and <!-- apps:end --> in README.md
    with a Markdown table built from every bucket/**/*.json manifest.
#>

param(
    [string]$ReadmePath = (Join-Path (Split-Path -Parent $PSScriptRoot) 'README.md'),
    [string]$BucketDir = (Join-Path (Split-Path -Parent $PSScriptRoot) 'bucket')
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

$apps = foreach ($file in Get-ChildItem -LiteralPath $BucketDir -Recurse -Filter '*.json' -File | Sort-Object Name) {
    $json = $null
    try {
        $json = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
    }
    catch {
        Write-Warning "Skipping invalid manifest $($file.FullName): $($_.Exception.Message)"
        continue
    }
    $desc = [string]$json.description
    $desc = ($desc -replace '\r?\n', ' ').Trim()
    $desc = $desc -replace '\|', '\|'
    if (-not $desc) { $desc = '-' }
    [pscustomobject]@{
        Name        = $file.BaseName
        Description = $desc
    }
}

$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('| 应用 | 说明 |')
$lines.Add('| --- | --- |')
foreach ($app in ($apps | Sort-Object -Property @{ Expression = { $_.Name.ToLowerInvariant() } })) {
    $lines.Add("| ``$($app.Name)`` | $($app.Description) |")
}
$block = $lines -join "`n"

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
