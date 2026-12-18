# GitHub Release source: build a manifest from a GitHub repository's latest release.

function ConvertTo-GitHubRepoSlug {
    param([string]$InputText)
    if ([string]::IsNullOrWhiteSpace($InputText)) { throw '请输入 GitHub 仓库，例如 owner/repo' }
    $s = $InputText.Trim()
    $s = $s -replace '^https?://', ''
    $s = $s -replace '^www\.', ''
    $s = $s -replace '^github\.com/', ''
    $s = $s -replace '\.git$', ''
    $s = $s.Trim('/')
    if ($s -match '^([^/\s]+)/([^/\s]+)$') {
        return "$($Matches[1])/$($Matches[2])"
    }
    throw "无法识别的 GitHub 仓库: $InputText（应为 owner/repo 或 https://github.com/owner/repo）"
}

function Get-GitHubAssetArch {
    param([string]$Name)
    if ($Name -match '(?i)(arm64|aarch64|win-?arm|windows-?arm)') { return 'arm64' }
    if ($Name -match '(?i)(x86_64|amd64|x64|win64|64-?bit)') { return '64bit' }
    if ($Name -match '(?i)(x86(?!_64)|win32|i[3-6]86|ia32|32-?bit)') { return '32bit' }
    return '64bit'
}

function Test-GitHubWindowsAsset {
    param([string]$Name)
    if ($Name -match '(?i)(darwin|macos|mac[-_.]|osx|\.dmg$|linux|\.deb$|\.rpm$|\.apk$|\.ipa$|\.pkg$|android|\bios\b|freebsd|\.tar\.(gz|xz|bz2|zst)$|\.tgz$|\.appimage$|checksums?|\.sha\d*$|\.sig$|\.asc$|\.txt$|\.ya?ml$|\.json$|blockmap|\.appinstaller$|\.nupkg$|\.vsix$|\.sbom|\.spdx|\.pdb$|\.debug$|\.symbols?$|\.msi\.sha)') {
        return $false
    }
    if ($Name -match '(?i)(windows|win(32|64|-)|\.exe$|\.msi$|\.msix(bundle)?$|\.appx(bundle)?$|\.zip$|\.7z$|\.ps1$|\.bat$|\.cmd$)') {
        return $true
    }
    return $false
}

function Get-GitHubAssetPriority {
    param([string]$Name)
    $ext = [System.IO.Path]::GetExtension(($Name -replace '#/.*$', '')).ToLowerInvariant()
    switch ($ext) {
        '.exe' { return 1 }
        '.msi' { return 2 }
        '.zip' { return 3 }
        '.7z' { return 4 }
        '.msix' { return 5 }
        '.msixbundle' { return 5 }
        '.appx' { return 5 }
        '.appxbundle' { return 5 }
        '.ps1' { return 6 }
        default { return 9 }
    }
}

function Get-GitHubRecommendedAssets {
    param([object[]]$Assets)
    $groups = [ordered]@{
        '64bit' = [System.Collections.Generic.List[object]]::new()
        '32bit' = [System.Collections.Generic.List[object]]::new()
        'arm64' = [System.Collections.Generic.List[object]]::new()
    }
    foreach ($a in $Assets) {
        if (-not (Test-GitHubWindowsAsset $a.name)) { continue }
        $arch = Get-GitHubAssetArch $a.name
        $groups[$arch].Add($a)
    }
    $selected = [System.Collections.Generic.List[object]]::new()
    foreach ($arch in '64bit', '32bit', 'arm64') {
        $list = $groups[$arch]
        if ($list.Count -eq 0) { continue }
        $best = $list | Sort-Object @{ Expression = { Get-GitHubAssetPriority $_.name } }, @{ Expression = { $_.name } } | Select-Object -First 1
        $selected.Add($best)
    }
    return $selected.ToArray()
}

function Get-AssetBySelector {
    param(
        [object[]]$Assets,
        [string]$Selector
    )
    $sel = $Selector.Trim()
    $fragment = ''
    $hashIdx = $sel.IndexOf('#/')
    if ($hashIdx -ge 0) {
        $fragment = $sel.Substring($hashIdx)
        $sel = $sel.Substring(0, $hashIdx)
    }
    $matches_ = @()
    if ($sel -match '^\d+$') {
        $idx = [int]$sel
        if ($idx -lt 1 -or $idx -gt $Assets.Count) { throw "资源编号超出范围: $sel" }
        $matches_ = @($Assets[$idx - 1])
    }
    else {
        $matches_ = @($Assets | Where-Object { $_.name -ieq $sel })
        if ($matches_.Count -eq 0) {
            $matches_ = @($Assets | Where-Object { $_.name -like $sel })
        }
    }
    if ($matches_.Count -eq 0) {
        throw "找不到资源: $Selector（可使用编号、完整文件名或通配符）"
    }
    if ($fragment) {
        $localName = $fragment.TrimStart('#', '/')
        if ($localName -match '/') { $localName = $localName.Substring($localName.LastIndexOf('/') + 1) }
        return @($matches_ | ForEach-Object {
                [pscustomobject]@{
                    name                 = $localName
                    size                 = $_.size
                    digest               = $_.digest
                    browser_download_url = ([string]$_.browser_download_url) + $fragment
                }
            })
    }
    return $matches_
}

function Select-GitHubAssets {
    param(
        [object[]]$Assets,
        [string]$Spec
    )
    $result = [ordered]@{
        '64bit' = [System.Collections.Generic.List[object]]::new()
        '32bit' = [System.Collections.Generic.List[object]]::new()
        'arm64' = [System.Collections.Generic.List[object]]::new()
    }
    $add = {
        param($arch, $asset)
        if ($arch -notin '64bit', '32bit', 'arm64') { throw "未知架构: $arch" }
        if (-not ($result[$arch] | Where-Object { $_.name -eq $asset.name })) {
            $result[$arch].Add($asset)
        }
    }
    $tokens = @($Spec -split '[,;]' | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    foreach ($token in $tokens) {
        $arch = $null
        $value = $token
        if ($token -match '^(64bit|32bit|arm64|x64|x86|arm)=(.*)$') {
            $archRaw = $Matches[1]
            $value = $Matches[2].Trim()
            switch ($archRaw) {
                '64bit' { $arch = '64bit' }
                'x64' { $arch = '64bit' }
                '32bit' { $arch = '32bit' }
                'x86' { $arch = '32bit' }
                'arm64' { $arch = 'arm64' }
                'arm' { $arch = 'arm64' }
            }
        }
        foreach ($asset in (Get-AssetBySelector -Assets $Assets -Selector $value)) {
            $targetArch = if ($arch) { $arch } else { Get-GitHubAssetArch $asset.name }
            & $add $targetArch $asset
        }
    }
    if ($tokens.Count -eq 0) {
        foreach ($asset in (Get-GitHubRecommendedAssets $Assets)) {
            & $add (Get-GitHubAssetArch $asset.name) $asset
        }
    }
    if ($result['64bit'].Count + $result['32bit'].Count + $result['arm64'].Count -eq 0) {
        throw '没有选择任何资源'
    }
    return $result
}

function Show-GitHubAssets {
    param([object[]]$Assets)
    Write-Host ''
    Write-Host ('{0,3}  {1,-52} {2,10}  {3,-7} {4}' -f '#', '名称', '大小', '架构', 'Windows') -ForegroundColor DarkGray
    for ($i = 0; $i -lt $Assets.Count; $i++) {
        $a = $Assets[$i]
        $arch = Get-GitHubAssetArch $a.name
        $win = if (Test-GitHubWindowsAsset $a.name) { 'yes' } else { '-' }
        $name = $a.name
        if ($name.Length -gt 52) { $name = $name.Substring(0, 49) + '...' }
        $line = '{0,3}  {1,-52} {2,10}  {3,-7} {4}' -f ($i + 1), $name, (Format-Size ([long]$a.size)), $arch, $win
        if ($win -eq 'yes') { Write-Host $line } else { Write-Host $line -ForegroundColor DarkGray }
    }
}

function Get-GitHubUrlTemplate {
    param(
        [string]$Url,
        [string]$Tag,
        [string]$Version
    )
    $prefix = ''
    if ($Tag -ne $Version -and $Tag.EndsWith($Version)) {
        $prefix = $Tag.Substring(0, $Tag.Length - $Version.Length)
    }
    $fragment = ''
    $base = $Url
    $hashIdx = $base.IndexOf('#')
    if ($hashIdx -ge 0) {
        $fragment = $base.Substring($hashIdx)
        $base = $base.Substring(0, $hashIdx)
    }
    $queryIdx = $base.IndexOf('?')
    $query = ''
    if ($queryIdx -ge 0) {
        $query = $base.Substring($queryIdx)
        $base = $base.Substring(0, $queryIdx)
    }
    $downloadOld = "/download/$Tag/"
    if ($base.Contains($downloadOld)) {
        $base = $base.Replace($downloadOld, "/download/${prefix}`$version/")
    }
    $slashIdx = $base.LastIndexOf('/')
    if ($slashIdx -ge 0 -and $Version) {
        $dirPart = $base.Substring(0, $slashIdx + 1)
        $leaf = $base.Substring($slashIdx + 1)
        $leaf = $leaf.Replace($Version, '$version')
        $base = $dirPart + $leaf
    }
    return $base + $query + $fragment
}

function Get-UrlSuffixBytes {
    param(
        [string]$Url,
        [long]$Size = 0,
        [int]$MaxBytes = 524288
    )
    $client = $null
    try {
        $handler = [System.Net.Http.HttpClientHandler]::new()
        $handler.AllowAutoRedirect = $true
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(45)
        $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Get, $Url)
        # GitHub's asset CDN rejects suffix ranges ("bytes=-N" -> 501), so ask for an explicit range when the size is known.
        $range = if ($Size -gt 0) { "bytes=$([Math]::Max(0, $Size - $MaxBytes))-$($Size - 1)" } else { "bytes=-$MaxBytes" }
        [void]$req.Headers.TryAddWithoutValidation('Range', $range)
        [void]$req.Headers.TryAddWithoutValidation('User-Agent', 'manifest-maker/1.0')
        $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
        if ([int]$resp.StatusCode -ne 206) { return $null }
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
        $stream.Dispose()
        return , $ms.ToArray()
    }
    catch {
        return $null
    }
    finally {
        if ($client) { $client.Dispose() }
    }
}

function Get-ExeInstallerKind {
    param(
        [string]$Url,
        [long]$Size = 0
    )
    $check = {
        param([byte[]]$bytes)
        if (-not $bytes -or $bytes.Length -eq 0) { return $null }
        $text = [System.Text.Encoding]::ASCII.GetString($bytes)
        if ($text -match 'Nullsoft\.NSIS|NullsoftInst|Nullsoft Install System') { return 'nsis' }
        if ($text -match 'Inno Setup Setup Data|JR\.Inno\.Setup|Inno Setup') { return 'inno' }
        return $null
    }
    $first = Get-UrlPrefixBytes -Url $Url -MaxBytes 262144
    $k = & $check $first
    if ($k) { return $k }
    $tail = Get-UrlSuffixBytes -Url $Url -Size $Size
    $k = & $check $tail
    if ($k) { return $k }
    return 'portable'
}

function Get-ManifestHashForAsset {
    param(
        $Asset,
        [string]$TempDir
    )
    $digest = [string]$Asset.digest
    if ($digest -match '^sha256:([0-9a-fA-F]{64})$') {
        return $Matches[1].ToLowerInvariant()
    }
    $outFile = Join-Path $TempDir ("asset-" + [guid]::NewGuid().ToString('N') + ".bin")
    Write-Step "资源未提供 digest，下载以计算 SHA256: $($Asset.name)"
    Invoke-AssetDownload -Url $Asset.browser_download_url -OutFile $outFile
    try {
        return Get-FileSha256 $outFile
    }
    finally {
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
    }
}

function New-GitHubManifest {
    param(
        [string]$Repo,
        [hashtable]$Options
    )
    $repoSlug = ConvertTo-GitHubRepoSlug $Repo
    Write-Step "获取仓库信息: $repoSlug"
    $repoInfo = Invoke-GitHubRest -Endpoint "repos/$repoSlug"
    Write-Step '获取 Release 信息'
    $tag = [string]$Options.Tag
    if ($tag) {
        $release = Invoke-GitHubRest -Endpoint ("repos/{0}/releases/tags/{1}" -f $repoSlug, [uri]::EscapeDataString($tag))
    }
    else {
        try {
            $release = Invoke-GitHubRest -Endpoint "repos/$repoSlug/releases/latest"
        }
        catch {
            throw "无法获取 $repoSlug 的最新 Release（可能尚未发布正式版本）。可使用 -Tag <tag> 指定标签。`n$($_.Exception.Message)"
        }
    }
    $tag = [string]$release.tag_name
    $version = ConvertTo-CleanVersion $tag
    if ([string]::IsNullOrWhiteSpace($version)) { $version = $tag }
    if (-not (Test-VersionString $version)) {
        throw "Release 标签 '$tag' 无法转换为合法版本号"
    }
    $assets = @($release.assets)
    if ($assets.Count -eq 0) { throw "Release $tag 不包含任何资源文件" }

    $owner = $repoSlug.Split('/')[0]
    $repoName = $repoSlug.Split('/')[1]
    $defaultPublisher = ConvertTo-PascalName $owner
    $defaultAppName = "$defaultPublisher.$(ConvertTo-PascalName $repoName)"
    if ($Options.AppName) { $defaultAppName = [string]$Options.AppName }
    $defaultDescription = [string]$repoInfo.description
    if ([string]::IsNullOrWhiteSpace($defaultDescription)) { $defaultDescription = $defaultAppName }
    $defaultHomepage = [string]$repoInfo.homepage
    if ([string]::IsNullOrWhiteSpace($defaultHomepage)) { $defaultHomepage = [string]$repoInfo.html_url }
    $spdx = ''
    if ($repoInfo.license -and $repoInfo.license.spdx_id) { $spdx = [string]$repoInfo.license.spdx_id }
    $defaultLicense = ConvertTo-SpdxLicense $spdx

    $interactive = -not $script:AutoYes
    if ($interactive) {
        Write-Host ''
        Write-Host "仓库: $($repoInfo.full_name)  最新版本: $version (tag: $tag)" -ForegroundColor White
    }
    $appName = if ($Options.AppName) { [string]$Options.AppName } elseif ($interactive) { Read-Input -Prompt '应用名 (Publisher.Name)' -Default $defaultAppName } else { $defaultAppName }
    if ([string]::IsNullOrWhiteSpace($appName)) { $appName = $defaultAppName }
    $publisher = if ($Options.Publisher) { [string]$Options.Publisher } elseif ($appName -match '^([^.]+)\.') { $Matches[1] } elseif ($interactive) { Read-Input -Prompt '发布者目录名' -Default $defaultPublisher } else { $defaultPublisher }
    $description = if ($Options.Description) { [string]$Options.Description } elseif ($interactive) { Read-Input -Prompt '描述' -Default $defaultDescription } else { $defaultDescription }
    $homepage = if ($Options.Homepage) { [string]$Options.Homepage } elseif ($interactive) { Read-Input -Prompt '主页' -Default $defaultHomepage } else { $defaultHomepage }
    $license = if ($Options.License) { ConvertTo-SpdxLicense ([string]$Options.License) } elseif ($interactive) { ConvertTo-SpdxLicense (Read-Input -Prompt '许可证 (SPDX)' -Default $defaultLicense) } else { $defaultLicense }

    if ($interactive) { Show-GitHubAssets -Assets $assets }
    $assetSpec = [string]$Options.Asset
    if (-not $assetSpec) {
        if ($interactive) {
            $recommended = Get-GitHubRecommendedAssets $assets
            $recNames = @()
            foreach ($a in $recommended) {
                $recNames += [string]([array]::IndexOf($assets, $a) + 1)
            }
            $defaultSel = $recNames -join ','
            if (-not $defaultSel) { $defaultSel = '1' }
            Write-Host ''
            Write-Info '输入资源编号/文件名（逗号分隔；可用 架构=编号/文件名 指定架构，例如 64bit=2,3,arm64=4）'
            $assetSpec = Read-Input -Prompt '选择资源' -Default $defaultSel
        }
        else {
            $recommended = Get-GitHubRecommendedAssets $assets
            $recNames = @()
            foreach ($a in $recommended) { $recNames += $a.name }
            $assetSpec = $recNames -join ','
            if (-not $assetSpec) { $assetSpec = $assets[0].name }
        }
    }
    $selected = Select-GitHubAssets -Assets $assets -Spec $assetSpec

    $useHooks = -not $Options.NoHooks
    $extractDir = if ($Options.ContainsKey('ExtractDir')) { [string]$Options.ExtractDir } else { '' }
    $bin = if ($Options.ContainsKey('Bin')) { [string]$Options.Bin } else { '' }
    $shortcutSpec = if ($Options.ContainsKey('Shortcuts')) { [string]$Options.Shortcuts } else { '' }
    $uninstaller = if ($Options.ContainsKey('Uninstaller')) { [string]$Options.Uninstaller } else { '' }
    $installerKindOverride = if ($Options.ContainsKey('InstallerType')) { [string]$Options.InstallerType } else { '' }
    $extractTo = if ($Options.ContainsKey('ExtractTo') -and $Options.ExtractTo -ne $null) { [string]$Options.ExtractTo } else { 'app' }

    $allSelected = @()
    foreach ($arch in '64bit', '32bit', 'arm64') { $allSelected += $selected[$arch] }
    $extensions = @($allSelected | ForEach-Object { [System.IO.Path]::GetExtension(($_.name -replace '#/.*$', '')).ToLowerInvariant() } | Select-Object -Unique)
    $primaryExt = $extensions | Select-Object -First 1
    if ($extensions -contains '.exe') { $primaryExt = '.exe' }

    $kind = 'archive'
    if ($installerKindOverride) {
        $kind = $installerKindOverride.ToLowerInvariant()
    }
    elseif ($primaryExt -eq '.msi') { $kind = 'msi' }
    elseif ($primaryExt -in '.msix', '.msixbundle', '.appx', '.appxbundle') { $kind = 'msix' }
    elseif ($primaryExt -eq '.exe') {
        $probeAsset = $allSelected | Where-Object { $_.name -match '\.exe$' } | Select-Object -First 1
        if ($probeAsset) {
            Write-Step "探测安装包类型: $($probeAsset.name)"
            $kind = Get-ExeInstallerKind -Url $probeAsset.browser_download_url -Size ([long]$probeAsset.size)
        }
        else { $kind = 'portable' }
    }
    elseif ($primaryExt -in '.zip', '.7z', '.tar', '.gz', '.xz', '.bz2', '.nupkg') { $kind = 'archive' }
    elseif ($primaryExt -in '.ps1', '.bat', '.cmd') { $kind = 'script' }
    else { $kind = 'archive' }

    $isInno = ($kind -eq 'inno')
    if ($kind -eq 'msix') {
        Write-WarnMsg 'MSIX/AppX 包无法由 Scoop 直接解压安装，生成的清单需要手动补充 msix (PackageFamilyName) 或改用其他资源。'
    }

    $totalAssets = $selected['64bit'].Count + $selected['32bit'].Count + $selected['arm64'].Count
    $singleExe = ($totalAssets -eq 1 -and $kind -eq 'portable' -and $primaryExt -eq '.exe')
    $movesToApp = $useHooks -and ($kind -in 'archive', 'portable', 'msi', 'script')
    if (-not $bin -and $singleExe) {
        $fileName = $allSelected[0].name
        $bin = if ($movesToApp) { "$extractTo\$fileName" } else { $fileName }
    }

    if ($interactive -and -not $Options.NoHooks -and -not ($Options.ContainsKey('Bin') -or $Options.ContainsKey('Shortcuts') -or $Options.ContainsKey('ExtractDir') -or $Options.ContainsKey('Uninstaller'))) {
        Write-Host ''
        Write-Info "安装方式: $kind"
        if (Read-Confirm -Prompt '是否自定义 bin / 快捷方式 / 解压路径 / 卸载程序？' -Default $false) {
            if ($kind -in 'nsis', 'burn') {
                $uninstaller = Read-Input -Prompt '卸载程序相对路径（可留空，如 app\Uninstall Foo.exe）' -Default $uninstaller -AllowEmpty
            }
            $binText = Read-Input -Prompt 'bin 相对路径（可留空，如 app\foo.exe）' -Default '' -AllowEmpty
            if ($binText) { $bin = $binText }
            $shortcutSpec = Read-Input -Prompt '快捷方式（格式 路径=名称，多个用逗号分隔，可留空）' -Default $shortcutSpec -AllowEmpty
            $extractDir = Read-Input -Prompt 'extract_dir（压缩包内顶层目录，可留空）' -Default $extractDir -AllowEmpty
            $extractTo = Read-Input -Prompt 'extract_to' -Default $extractTo -AllowEmpty
        }
    }

    $tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("manifest-maker-" + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tempDir -Force | Out-Null
    try {
        $manifest = [ordered]@{
            version     = $version
            description = $description
            homepage    = $homepage
            license     = [ordered]@{ identifier = $license }
        }
        $archObj = [ordered]@{}
        $autoArchObj = [ordered]@{}
        foreach ($arch in '64bit', '32bit', 'arm64') {
            $list = @($selected[$arch])
            if ($list.Count -eq 0) { continue }
            $urls = @()
            $hashes = @()
            $templates = @()
            foreach ($asset in $list) {
                $urls += [string]$asset.browser_download_url
                $hashes += Get-ManifestHashForAsset -Asset $asset -TempDir $tempDir
                $templates += Get-GitHubUrlTemplate -Url ([string]$asset.browser_download_url) -Tag $tag -Version $version
            }
            $entry = [ordered]@{}
            if ($urls.Count -eq 1) {
                $entry.url = $urls[0]
                $entry.hash = $hashes[0]
            }
            else {
                $entry.url = [string[]]$urls
                $entry.hash = [string[]]$hashes
            }
            $archObj[$arch] = $entry
            $autoEntry = [ordered]@{}
            if ($templates.Count -eq 1) { $autoEntry.url = $templates[0] } else { $autoEntry.url = [string[]]$templates }
            $autoArchObj[$arch] = $autoEntry
        }
        $manifest.architecture = $archObj

        if ($isInno) { $manifest.innosetup = $true }
        if ($extractDir) { $manifest.extract_dir = $extractDir }
        if ($extractTo -and $movesToApp) { $manifest.extract_to = $extractTo }
        if ($bin) { $manifest.bin = $bin }
        if ($shortcutSpec) {
            $shortcuts = [System.Collections.Generic.List[object]]::new()
            foreach ($item in ($shortcutSpec -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ })) {
                if ($item -match '^(.+?)=(.+)$') {
                    $shortcuts.Add([object[]]@($Matches[1].Trim(), $Matches[2].Trim()))
                }
                elseif ($bin) {
                    $shortcuts.Add([object[]]@($bin, $item))
                }
                else {
                    Write-WarnMsg "快捷方式 '$item' 缺少路径（格式 路径=名称），已跳过。"
                }
            }
            if ($shortcuts.Count -gt 0) { $manifest.shortcuts = $shortcuts }
        }

        $hooks = Get-AbyssHooks -UseHooks $useHooks -Kind $kind -Uninstaller $uninstaller
        foreach ($k in $hooks.Keys) { $manifest[$k] = $hooks[$k] }

        $manifest.checkver = [ordered]@{ github = [ordered]@{ channel = 'latest' } }
        $manifest.autoupdate = [ordered]@{ architecture = $autoArchObj }

        return [pscustomobject]@{
            Manifest  = $manifest
            AppName   = $appName
            Publisher = $publisher
            Version   = $version
            Source    = 'github'
            Kind      = $kind
            Repo      = $repoSlug
            Tag       = $tag
        }
    }
    finally {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}
