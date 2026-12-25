# Common helpers for manifest-maker

$script:AppDir = Split-Path -Parent $PSScriptRoot
$script:RepoRoot = Split-Path -Parent $script:AppDir
$script:AutoYes = $false
$script:IsDryRun = $false
$script:CachedGitHubToken = $null
$script:GitHubTokenLoaded = $false
$script:LogCallback = $null
$script:SharedHttpClient = $null

function Invoke-LogCallback {
    param(
        [string]$Level,
        [string]$Text
    )
    if ($script:LogCallback) {
        try { & $script:LogCallback $Level $Text } catch { }
    }
}

function Write-Title {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text ==" -ForegroundColor Cyan
    Invoke-LogCallback 'title' $Text
}

function Write-Step {
    param([string]$Text)
    Write-Host "-> $Text" -ForegroundColor Cyan
    Invoke-LogCallback 'step' $Text
}

function Write-Info {
    param([string]$Text)
    Write-Host $Text -ForegroundColor Gray
    Invoke-LogCallback 'info' $Text
}

function Write-Ok {
    param([string]$Text)
    Write-Host "[OK] $Text" -ForegroundColor Green
    Invoke-LogCallback 'ok' $Text
}

function Write-WarnMsg {
    param([string]$Text)
    Write-Host "[!] $Text" -ForegroundColor Yellow
    Invoke-LogCallback 'warn' $Text
}

function Write-ErrorMsg {
    param([string]$Text)
    Write-Host "[x] $Text" -ForegroundColor Red
    Invoke-LogCallback 'error' $Text
}

function Format-Size {
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N2} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N1} KB' -f ($Bytes / 1KB) }
    return "$Bytes B"
}

function Read-Input {
    param(
        [string]$Prompt,
        [string]$Default = '',
        [switch]$AllowEmpty
    )
    if ($script:AutoYes) { return $Default }
    while ($true) {
        $suffix = if ($Default -ne '') { " [$Default]" } else { '' }
        $v = Read-Host "$Prompt$suffix"
        if ($null -eq $v) { $v = '' }
        $v = $v.Trim()
        if ($v -eq '') { $v = $Default }
        if ($v -ne '' -or $AllowEmpty -or $Default -ne '') { return $v }
        Write-WarnMsg '输入不能为空，请重试。'
    }
}

function Read-Choice {
    param(
        [string]$Prompt,
        [string[]]$Choices,
        [string]$Default = ''
    )
    if ($script:AutoYes) { return $Default }
    while ($true) {
        $d = if ($Default -ne '') { " [$Default]" } else { '' }
        $v = Read-Host "$Prompt ($($Choices -join '/'))$d"
        if ([string]::IsNullOrWhiteSpace($v)) { $v = $Default }
        $v = $v.Trim()
        if ($Choices -contains $v) { return $v }
        Write-WarnMsg "无效选项: $v"
    }
}

function Read-Confirm {
    param(
        [string]$Prompt,
        [bool]$Default = $false
    )
    if ($script:AutoYes) { return $Default }
    $d = if ($Default) { 'Y/n' } else { 'y/N' }
    while ($true) {
        $v = Read-Host "$Prompt [$d]"
        if ($null -eq $v -or [string]::IsNullOrWhiteSpace($v)) { return $Default }
        switch -Regex ($v.Trim()) {
            '^(y|yes)$' { return $true }
            '^(n|no)$' { return $false }
        }
        Write-WarnMsg '请输入 y 或 n。'
    }
}

function ConvertTo-JsonString {
    param([string]$Value)
    $enc = [System.Text.Encodings.Web.JavaScriptEncoder]::UnsafeRelaxedJsonEscaping
    $encoded = [System.Text.Json.JsonEncodedText]::Encode($Value, $enc).ToString()
    return '"' + $encoded + '"'
}

function ConvertTo-ManifestJson {
    param(
        $Value,
        [int]$Level = 0
    )
    $indent = '    ' * $Level
    $childIndent = '    ' * ($Level + 1)
    if ($null -eq $Value) { return 'null' }
    if ($Value -is [string]) { return ConvertTo-JsonString $Value }
    if ($Value -is [bool]) { if ($Value) { return 'true' } else { return 'false' } }
    if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) {
        return [Convert]::ToString($Value, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Value -is [System.Collections.IDictionary]) {
        if ($Value.Count -eq 0) { return '{}' }
        $parts = [System.Collections.Generic.List[string]]::new()
        foreach ($key in $Value.Keys) {
            $keyJson = ConvertTo-JsonString ([string]$key)
            $valJson = ConvertTo-ManifestJson -Value $Value[$key] -Level ($Level + 1)
            $parts.Add("${childIndent}${keyJson}: ${valJson}")
        }
        return "{`n" + ($parts -join ",`n") + "`n${indent}}"
    }
    if ($Value -is [System.Collections.IEnumerable]) {
        $items = @($Value)
        if ($items.Count -eq 0) { return '[]' }
        $parts = [System.Collections.Generic.List[string]]::new()
        foreach ($item in $items) {
            $valJson = ConvertTo-ManifestJson -Value $item -Level ($Level + 1)
            $parts.Add("${childIndent}${valJson}")
        }
        return "[`n" + ($parts -join ",`n") + "`n${indent}]"
    }
    return ($Value | ConvertTo-Json -Compress -Depth 100)
}

function Write-ManifestFile {
    param(
        [string]$Path,
        $Manifest
    )
    $dir = Split-Path -Parent $Path
    if ($dir -and -not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $json = (ConvertTo-ManifestJson -Value $Manifest -Level 0) + "`n"
    [System.IO.File]::WriteAllText($Path, $json, [System.Text.UTF8Encoding]::new($false))
}

function Get-BucketRelativePath {
    param(
        [string]$Publisher,
        [string]$AppName
    )
    $first = $AppName.Substring(0, 1).ToLowerInvariant()
    if ($first -notmatch '^[a-z0-9]$') { $first = '#' }
    return "bucket/$first/$Publisher/$AppName.json"
}

function Get-ManifestFullPath {
    param(
        [string]$Root,
        [string]$Publisher,
        [string]$AppName
    )
    $rel = Get-BucketRelativePath -Publisher $Publisher -AppName $AppName
    return (Join-Path $Root ($rel -replace '/', '\'))
}

function ConvertTo-CleanVersion {
    param([string]$Version)
    if ([string]::IsNullOrEmpty($Version)) { return $Version }
    return ($Version -replace '[vV](?=\d+\.)', '')
}

function ConvertTo-VersionKey {
    param([string]$Version)
    if ([string]::IsNullOrEmpty($Version)) { return $null }
    $clean = ConvertTo-CleanVersion $Version
    $m = [regex]::Match($clean, '^(\d+(?:[.\-+_]\d+)*)(.*)$')
    if (-not $m.Success) { return $null }
    $nums = $m.Groups[1].Value -split '[.\-+_]'
    $suffix = $m.Groups[2].Value
    $sb = [System.Text.StringBuilder]::new()
    for ($i = 0; $i -lt 4; $i++) {
        $num = 0
        if ($i -lt $nums.Count) { [void][int]::TryParse($nums[$i], [ref]$num) }
        [void]$sb.Append($num.ToString().PadLeft(10, '0'))
    }
    if ($suffix) {
        [void]$sb.Append('~')
        [void]$sb.Append($suffix)
    }
    else {
        [void]$sb.Append([char]0xFFFF)
    }
    return $sb.ToString()
}

function Select-LatestVersion {
    param([string[]]$Versions)
    $best = $null
    $bestKey = $null
    foreach ($v in $Versions) {
        if ([string]::IsNullOrWhiteSpace($v)) { continue }
        $key = ConvertTo-VersionKey $v
        if ($null -eq $key) { continue }
        if ($null -eq $bestKey -or [string]::CompareOrdinal($key, $bestKey) -gt 0) {
            $best = $v
            $bestKey = $key
        }
    }
    return $best
}

function Test-VersionString {
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $false }
    return ($Version -match '^[A-Za-z0-9_.+\-]+$') -and ($Version -match '\d')
}

function ConvertTo-PascalName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $Name }
    $parts = $Name -split '[-_\s]+' | Where-Object { $_ }
    $sb = [System.Text.StringBuilder]::new()
    foreach ($p in $parts) {
        if ($p.Length -gt 0) {
            [void]$sb.Append([char]::ToUpperInvariant($p[0]))
            if ($p.Length -gt 1) { [void]$sb.Append($p.Substring(1)) }
        }
    }
    return $sb.ToString()
}

function ConvertTo-SpdxLicense {
    param([string]$Raw)
    if ([string]::IsNullOrWhiteSpace($Raw)) { return 'Unknown' }
    $s = $Raw.Trim()
    $map = @{
        'MIT'                     = 'MIT'
        'MIT License'             = 'MIT'
        'The MIT License'         = 'MIT'
        'Apache-2.0'              = 'Apache-2.0'
        'Apache 2.0'              = 'Apache-2.0'
        'Apache License 2.0'      = 'Apache-2.0'
        'Apache-2.0 License'      = 'Apache-2.0'
        'GPL-3.0'                 = 'GPL-3.0-only'
        'GPL-3.0-only'            = 'GPL-3.0-only'
        'GPL-3.0-or-later'        = 'GPL-3.0-or-later'
        'GPLv3'                   = 'GPL-3.0-only'
        'GPL-3.0 License'         = 'GPL-3.0-only'
        'GPL-2.0'                 = 'GPL-2.0-only'
        'GPL-2.0-only'            = 'GPL-2.0-only'
        'GPL-2.0-or-later'        = 'GPL-2.0-or-later'
        'GPLv2'                   = 'GPL-2.0-only'
        'LGPL-3.0'                = 'LGPL-3.0-only'
        'LGPL-3.0-only'           = 'LGPL-3.0-only'
        'LGPL-3.0-or-later'       = 'LGPL-3.0-or-later'
        'LGPL-2.1'                = 'LGPL-2.1-only'
        'LGPL-2.1-only'           = 'LGPL-2.1-only'
        'LGPL-2.1-or-later'       = 'LGPL-2.1-or-later'
        'AGPL-3.0'                = 'AGPL-3.0-only'
        'AGPL-3.0-only'           = 'AGPL-3.0-only'
        'AGPL-3.0-or-later'       = 'AGPL-3.0-or-later'
        'BSD-3-Clause'            = 'BSD-3-Clause'
        'BSD 3-Clause'            = 'BSD-3-Clause'
        'BSD-2-Clause'            = 'BSD-2-Clause'
        'BSD 2-Clause'            = 'BSD-2-Clause'
        'ISC'                     = 'ISC'
        'MPL-2.0'                 = 'MPL-2.0'
        'Artistic-2.0'            = 'Artistic-2.0'
        'CC-BY-4.0'               = 'CC-BY-4.0'
        'Unlicense'               = 'Unlicense'
        'The Unlicense'           = 'Unlicense'
        'Public Domain'           = 'Public Domain'
        'Freeware'                = 'Freeware'
        'Shareware'               = 'Shareware'
        'Proprietary'             = 'Proprietary'
        'Commercial'              = 'Proprietary'
        '专有软件'                = 'Proprietary'
        'Unknown'                 = 'Unknown'
        'NOASSERTION'             = 'Unknown'
        'Other'                   = 'Unknown'
    }
    if ($map.ContainsKey($s)) { return $map[$s] }
    if ($s -match '^[A-Za-z0-9.+\-]+$') { return $s }
    return 'Unknown'
}

function Reset-GitHubTokenCache {
    $script:CachedGitHubToken = $null
    $script:GitHubTokenLoaded = $false
}

function Get-GitHubToken {
    if ($script:GitHubTokenLoaded) { return $script:CachedGitHubToken }
    $script:GitHubTokenLoaded = $true
    foreach ($name in 'GH_TOKEN', 'GITHUB_TOKEN') {
        $v = [Environment]::GetEnvironmentVariable($name)
        if ($v) {
            $script:CachedGitHubToken = $v
            return $script:CachedGitHubToken
        }
    }
    $ghPath = $null
    if (Get-Command Get-GhExe -ErrorAction SilentlyContinue) {
        $ghPath = Get-GhExe
    }
    else {
        $gh = Get-Command gh -ErrorAction SilentlyContinue
        if ($gh) { $ghPath = $gh.Source }
    }
    if ($ghPath) {
        try {
            $out = & $ghPath auth token 2>$null
            if ($LASTEXITCODE -eq 0 -and $out) {
                $script:CachedGitHubToken = (($out | Select-Object -First 1) -as [string]).Trim()
            }
        }
        catch { }
    }
    return $script:CachedGitHubToken
}

function Invoke-HttpText {
    param(
        [string]$Uri,
        [hashtable]$Headers = @{},
        [int]$TimeoutSec = 60
    )
    $h = @{ 'User-Agent' = 'manifest-maker/1.0' }
    foreach ($k in $Headers.Keys) { $h[$k] = $Headers[$k] }
    $resp = Invoke-WebRequest -Uri $Uri -Headers $h -SkipHttpErrorCheck -TimeoutSec $TimeoutSec -MaximumRedirection 5
    $content = $resp.Content
    if ($content -is [byte[]]) {
        $content = [System.Text.Encoding]::UTF8.GetString($content)
    }
    elseif ($content -is [array]) {
        $content = [System.Text.Encoding]::UTF8.GetString([byte[]]$content)
    }
    return [pscustomobject]@{
        StatusCode = [int]$resp.StatusCode
        Content    = [string]$content
    }
}

function Invoke-GitHubRest {
    param(
        [string]$Endpoint,
        [switch]$Raw,
        [switch]$AllowNotFound,
        [switch]$NoAuth
    )
    if ($Endpoint -match '^https?://') {
        $uri = $Endpoint
    }
    else {
        $uri = 'https://api.github.com/' + $Endpoint.TrimStart('/')
    }
    $headers = @{
        'Accept'               = if ($Raw) { 'application/vnd.github.raw' } else { 'application/vnd.github+json' }
        'X-GitHub-Api-Version' = '2022-11-28'
    }
    if (-not $NoAuth) {
        $token = Get-GitHubToken
        if ($token) { $headers['Authorization'] = "Bearer $token" }
    }
    $r = Invoke-HttpText -Uri $uri -Headers $headers
    if ($r.StatusCode -eq 404 -and $AllowNotFound) { return $null }
    if ($r.StatusCode -lt 200 -or $r.StatusCode -ge 300) {
        $msg = $r.Content
        try {
            $j = $r.Content | ConvertFrom-Json
            if ($j.message) { $msg = $j.message }
        }
        catch { }
        throw "GitHub API 请求失败 (HTTP $($r.StatusCode)): $uri`n$msg"
    }
    if ($Raw) { return $r.Content }
    return ($r.Content | ConvertFrom-Json)
}

function Get-SharedHttpClient {
    if (-not $script:SharedHttpClient) {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $true
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(45)
        $script:SharedHttpClient = $client
    }
    return $script:SharedHttpClient
}

function Get-UrlRangeBytes {
    param(
        [string]$Url,
        [int]$MaxBytes = 1048576,
        [switch]$FromEnd,
        [long]$TotalSize = 0
    )
    $resp = $null
    $stream = $null
    $ms = $null
    try {
        $client = Get-SharedHttpClient
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        if ($FromEnd) {
            # GitHub's asset CDN rejects suffix ranges ("bytes=-N" -> 501), so ask for an explicit range when size is known.
            $range = if ($TotalSize -gt 0) { "bytes=$([Math]::Max(0, $TotalSize - $MaxBytes))-$($TotalSize - 1)" } else { "bytes=-$MaxBytes" }
            [void]$req.Headers.TryAddWithoutValidation('Range', $range)
        }
        else {
            $req.Headers.Range = [System.Net.Http.Headers.RangeHeaderValue]::new(0, $MaxBytes - 1)
        }
        [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'manifest-maker/1.0')
        $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ($FromEnd) {
            if ([int]$resp.StatusCode -ne 206) { return $null }
        }
        else {
            if (-not $resp.IsSuccessStatusCode) { return $null }
        }
        $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
        $ms = [System.IO.MemoryStream]::new()
        $buffer = [byte[]]::new(65536)
        $total = 0
        while ($total -lt $MaxBytes) {
            $read = $stream.Read($buffer, 0, [Math]::Min($buffer.Length, $MaxBytes - $total))
            if ($read -le 0) { break }
            $ms.Write($buffer, 0, $read)
            $total += $read
        }
        return , $ms.ToArray()
    }
    catch {
        return $null
    }
    finally {
        if ($stream) { $stream.Dispose() }
        if ($resp) { $resp.Dispose() }
        if ($ms) { $ms.Dispose() }
    }
}

function Get-UrlPrefixBytes {
    param(
        [string]$Url,
        [int]$MaxBytes = 1048576
    )
    return Get-UrlRangeBytes -Url $Url -MaxBytes $MaxBytes
}

function ConvertTo-ManifestStringOrArray {
    param([string]$Spec)
    if ([string]::IsNullOrWhiteSpace($Spec)) { return $null }
    $items = @($Spec -split '[,;\r\n]+' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    if ($items.Count -eq 0) { return $null }
    if ($items.Count -eq 1) { return [string]$items[0] }
    return [string[]]$items
}

function ConvertTo-ManifestShortcuts {
    param(
        [string]$Spec,
        $DefaultBin = $null
    )
    $shortcuts = [System.Collections.Generic.List[object]]::new()
    if ([string]::IsNullOrWhiteSpace($Spec)) { return $shortcuts }
    foreach ($item in ($Spec -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
        if ($item -match '^(.+?)=(.+)$') {
            $shortcuts.Add([object[]]@($Matches[1].Trim(), $Matches[2].Trim()))
        }
        elseif ($DefaultBin -is [string] -and $DefaultBin) {
            $shortcuts.Add([object[]]@($DefaultBin, $item))
        }
        else {
            Write-WarnMsg "快捷方式 '$item' 缺少路径（格式 路径=名称），已跳过。"
        }
    }
    return $shortcuts
}

function Get-RemoteFileName {
    param([string]$Url)
    $u = $Url
    $hashIdx = $u.IndexOf('#')
    if ($hashIdx -ge 0) { $u = $u.Substring(0, $hashIdx) }
    $qIdx = $u.IndexOf('?')
    if ($qIdx -ge 0) { $u = $u.Substring(0, $qIdx) }
    $u = $u.TrimEnd('/')
    $leaf = $u.Substring($u.LastIndexOf('/') + 1)
    try { $leaf = [uri]::UnescapeDataString($leaf) } catch { }
    return $leaf
}

function Get-LocalFileName {
    param([string]$Url)
    if ($Url -match '#/(.+)$') {
        $frag = $Matches[1]
        if ($frag -match '/') { return $frag.Substring($frag.LastIndexOf('/') + 1) }
        return $frag
    }
    return Get-RemoteFileName $Url
}

function Get-FileSha256 {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Invoke-AssetDownload {
    param(
        [string]$Url,
        [string]$OutFile
    )
    $headers = @{ 'User-Agent' = 'manifest-maker/1.0' }
    $token = Get-GitHubToken
    if ($token -and $Url -like 'https://api.github.com/*') { $headers['Authorization'] = "Bearer $token" }
    Invoke-WebRequest -Uri $Url -Headers $headers -OutFile $OutFile -TimeoutSec 600 -MaximumRedirection 10
}

function Get-PwshPath {
    $candidate = Join-Path $PSHOME 'pwsh.exe'
    if (Test-Path -LiteralPath $candidate) { return $candidate }
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Update-ReadmeAppList {
    $updater = Join-Path $script:RepoRoot 'script\update-readme.ps1'
    if (-not (Test-Path -LiteralPath $updater)) { return $false }
    $pwsh = Get-PwshPath
    if (-not $pwsh) { return $false }
    $docs = @('README.md', 'APPS.md')
    $hashDocs = {
        $parts = foreach ($d in $docs) {
            $p = Join-Path $script:RepoRoot $d
            if (Test-Path -LiteralPath $p) { "$d=$(Get-FileSha256 $p)" } else { "$d=" }
        }
        return ($parts -join ';')
    }
    $before = & $hashDocs
    try {
        $out = & $pwsh -NoProfile -File $updater 2>&1 | Out-String
        if ($out.Trim()) { Write-Info $out.Trim() }
    }
    catch {
        Write-WarnMsg "应用列表更新失败: $($_.Exception.Message)"
        return $false
    }
    $after = & $hashDocs
    return ($before -ne $after)
}

function Get-ScoopPath {
    $cmd = Get-Command scoop -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

function Get-BucketApps {
    param([string]$RepoRoot = $script:RepoRoot)
    $bucketDir = Join-Path $RepoRoot 'bucket'
    if (-not (Test-Path -LiteralPath $bucketDir)) { return @() }
    $rootFull = [System.IO.Path]::GetFullPath($RepoRoot).TrimEnd('\') + '\'
    $apps = foreach ($file in Get-ChildItem -LiteralPath $bucketDir -Recurse -Filter '*.json' -File) {
        $json = $null
        try {
            $json = [System.IO.File]::ReadAllText($file.FullName) | ConvertFrom-Json -ErrorAction Stop
        }
        catch {
            Write-WarnMsg "跳过无法解析的 manifest: $($file.FullName)"
            continue
        }
        $source = if ($json.checkver -and $json.checkver.winget) { 'winget' }
        elseif ($json.checkver -and $json.checkver.github) { 'github' }
        elseif ($json.checkver) { 'other' }
        else { 'unknown' }
        $full = [System.IO.Path]::GetFullPath($file.FullName)
        $rel = if ($full.StartsWith($rootFull, [System.StringComparison]::OrdinalIgnoreCase)) {
            $full.Substring($rootFull.Length) -replace '\\', '/'
        }
        else { $file.FullName }
        [pscustomobject]@{
            Name         = $file.BaseName
            Version      = [string]$json.version
            Description  = (([string]$json.description) -replace '\r?\n', ' ').Trim()
            Source       = $source
            Publisher    = $file.Directory.Name
            RelativePath = $rel
            FullPath     = $full
        }
    }
    return @($apps | Sort-Object -Property @{ Expression = { $_.Name.ToLowerInvariant() } })
}

function Find-BucketApps {
    param(
        [object[]]$Apps,
        [string]$Query = ''
    )
    if ([string]::IsNullOrWhiteSpace($Query)) { return @($Apps) }
    $terms = @($Query.Trim() -split '\s+' | Where-Object { $_ })
    $result = foreach ($app in $Apps) {
        $haystack = "$($app.Name) $($app.Publisher) $($app.Version) $($app.Source) $($app.Description)"
        $matched = $true
        foreach ($term in $terms) {
            if ($haystack -notlike "*$term*") { $matched = $false; break }
        }
        if ($matched) { $app }
    }
    return @($result)
}

function Remove-EmptyParentDirectories {
    param(
        [string]$Path,
        [string]$RepoRoot = $script:RepoRoot
    )
    $bucketRoot = [System.IO.Path]::GetFullPath((Join-Path $RepoRoot 'bucket')).TrimEnd('\')
    $dir = Split-Path -Parent ([System.IO.Path]::GetFullPath($Path))
    while ($dir) {
        $dirTrim = $dir.TrimEnd('\')
        if ($dirTrim.Equals($bucketRoot, [System.StringComparison]::OrdinalIgnoreCase)) { break }
        if (-not ($dirTrim + '\').StartsWith($bucketRoot + '\', [System.StringComparison]::OrdinalIgnoreCase)) { break }
        if (-not (Test-Path -LiteralPath $dirTrim)) { break }
        $hasChild = @(Get-ChildItem -LiteralPath $dirTrim -Force -ErrorAction SilentlyContinue | Select-Object -First 1).Count -gt 0
        if ($hasChild) { break }
        Remove-Item -LiteralPath $dirTrim -Force -ErrorAction SilentlyContinue
        $parent = Split-Path -Parent $dirTrim
        if (-not $parent -or $parent -eq $dirTrim) { break }
        $dir = $parent
    }
}
