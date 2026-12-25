# winget source: build a manifest from a microsoft/winget-pkgs package.

$script:WingetDirCache = @{}

function Ensure-YamlModule {
    if (Get-Command ConvertFrom-Yaml -ErrorAction SilentlyContinue) { return }
    try { Import-Module powershell-yaml -ErrorAction Stop; return } catch { }
    try {
        $scoop = Get-Command scoop -ErrorAction SilentlyContinue
        if ($scoop) {
            $prefix = (& $scoop.Source prefix scoop 2>$null | Select-Object -First 1)
            if ($prefix) {
                $root = Split-Path (Split-Path $prefix -Parent) -Parent
                $modules = Join-Path $root 'modules'
                if (Test-Path -LiteralPath $modules) {
                    $env:PSModulePath = $modules + ';' + $env:PSModulePath
                    Import-Module powershell-yaml -ErrorAction Stop
                    return
                }
            }
        }
    }
    catch { }
    throw '缺少 YAML 解析模块，请先运行: scoop install main/powershell-yaml'
}

function Get-WingetDirEntries {
    param([string]$Path)
    if ($script:WingetDirCache.ContainsKey($Path)) { return $script:WingetDirCache[$Path] }
    $encoded = ($Path -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/'
    $result = $null
    try {
        $result = Invoke-GitHubRest -Endpoint "repos/microsoft/winget-pkgs/git/trees/master:$encoded" -AllowNotFound
    }
    catch {
        $result = $null
    }
    $list = @()
    if ($result -and $result.tree) {
        $list = @($result.tree | ForEach-Object {
                [pscustomobject]@{
                    name = [string]$_.path
                    type = if ($_.type -eq 'tree') { 'dir' } else { 'file' }
                }
            })
    }
    $script:WingetDirCache[$Path] = $list
    return $list
}

function Resolve-WingetPackagePath {
    param([string]$PackageId)
    $segments = $PackageId.Split('.')
    if ($segments.Count -lt 2) { throw "无效的 winget 包 ID: $PackageId（应类似 Publisher.App）" }
    $first = $segments[0].Substring(0, 1).ToLowerInvariant()
    $path = "manifests/$first"
    $resolved = @()
    for ($i = 0; $i -lt $segments.Count; $i++) {
        $seg = $segments[$i]
        $entries = Get-WingetDirEntries -Path $path
        if ($entries.Count -eq 0) { throw "在 winget-pkgs 中找不到包: $PackageId" }
        $match = $entries | Where-Object { $_.name -ieq $seg -and $_.type -eq 'dir' } | Select-Object -First 1
        if (-not $match) {
            $match = $entries | Where-Object { $_.name -ieq $seg } | Select-Object -First 1
        }
        if (-not $match) { throw "在 winget-pkgs 中找不到包: $PackageId（缺少 '$seg'）" }
        $resolved += $match.name
        $path = "$path/$($match.name)"
    }
    return [pscustomobject]@{
        Path             = $path
        CanonicalId      = ($resolved -join '.')
        PublisherSegment = $resolved[0]
    }
}

function Get-WingetInstallerKey {
    param(
        $InstallerInfo,
        $Installer
    )
    $scope = $InstallerInfo.Scope
    if (-not $scope) { $scope = $Installer.Scope }
    $locale = $InstallerInfo.InstallerLocale
    if (-not $locale) { $locale = $Installer.InstallerLocale }
    $arch = switch ([string]$Installer.Architecture) {
        'x64' { 'x64' }
        'x86' { 'x86' }
        'arm64' { 'arm64' }
        'arm' { 'arm' }
        'neutral' { 'neutral' }
        default { [string]$Installer.Architecture }
    }
    $key = $arch
    if ($scope) { $key += '_' + ([string]$scope).ToLowerInvariant() } else { $key += '_machine' }
    if ($locale) { $key += '_' + $locale }
    return [pscustomobject]@{
        Key    = $key
        Arch   = $arch
        Scope  = if ($scope) { ([string]$scope).ToLowerInvariant() } else { 'machine' }
        Locale = [string]$locale
    }
}

function Get-WingetUrlExt {
    param([string]$Url)
    $name = Get-RemoteFileName $Url
    $ext = [System.IO.Path]::GetExtension($name)
    if ($ext) { return $ext.TrimStart('.').ToLowerInvariant() }
    return ''
}

function Get-WingetYamlField {
    param($Table, [string]$Name)
    if ($null -eq $Table) { return $null }
    if ($Table -is [System.Collections.IDictionary]) {
        foreach ($k in $Table.Keys) {
            if ([string]$k -ieq $Name) { return $Table[$k] }
        }
        return $null
    }
    $prop = $Table.PSObject.Properties | Where-Object { $_.Name -ieq $Name } | Select-Object -First 1
    if ($prop) { return $prop.Value }
    return $null
}

function Get-WingetPackageProbe {
    param(
        [string]$PackageId,
        [string]$Version = '',
        [ValidateSet('portable', 'installer')]
        [string]$Prefer = 'portable'
    )
    Ensure-YamlModule
    $id = $PackageId.Trim()
    if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._\-]+$') { throw "无效的 winget 包 ID: $PackageId" }
    Write-Step "探测 winget 包资源: $id"
    $resolved = Resolve-WingetPackagePath -PackageId $id
    $canonicalId = $resolved.CanonicalId

    $versionEntries = Get-WingetDirEntries -Path $resolved.Path
    $versions = @($versionEntries | Where-Object { $_.type -eq 'dir' -and $_.name -match '^\d' } | ForEach-Object { $_.name })
    if ($versions.Count -eq 0) { throw "winget 包 $canonicalId 没有可用版本" }
    $ver = Select-LatestVersion -Versions $versions
    if ($Version) {
        if ($versions -notcontains $Version) { throw "winget 包 $canonicalId 不存在版本 $Version" }
        $ver = $Version
    }

    $versionPath = "$($resolved.Path)/$ver"
    $files = Get-WingetDirEntries -Path $versionPath
    $installerFile = $files | Where-Object { $_.name -ieq "$canonicalId.installer.yaml" } | Select-Object -First 1
    if (-not $installerFile) {
        $installerFile = $files | Where-Object { $_.name -match '\.installer\.ya?ml$' } | Select-Object -First 1
    }
    if (-not $installerFile) { throw "找不到 $canonicalId $ver 的 installer.yaml" }

    $installerYamlText = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($installerFile.name)") -Raw
    $installerInfo = ConvertFrom-Yaml $installerYamlText
    $installers = @(Get-WingetYamlField $installerInfo 'Installers' | Where-Object { $_ })
    if ($installers.Count -eq 0) { throw "$canonicalId $ver 的 installer.yaml 中没有安装程序" }

    # Prefetch zh-CN / en-US / default locale once during probe so Step 2 makes zero extra API calls
    $localeData = @{}
    $wantedLocales = @('zh-CN', 'en-US')
    foreach ($lf in ($files | Where-Object { $_.name -match '\.locale\.([A-Za-z0-9-]+)\.ya?ml$' })) {
        $lang = [regex]::Match($lf.name, '\.locale\.([A-Za-z0-9-]+)\.ya?ml$').Groups[1].Value
        if ($wantedLocales -notcontains $lang) { continue }
        try {
            $text = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($lf.name)") -Raw
            $localeData[$lang] = ConvertFrom-Yaml $text
        }
        catch { }
    }
    $defaultLocale = $null
    $defaultFile = $files | Where-Object { $_.name -ieq "$canonicalId.yaml" } | Select-Object -First 1
    if ($defaultFile) {
        try {
            $text = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($defaultFile.name)") -Raw
            $defaultLocale = ConvertFrom-Yaml $text
        }
        catch { }
    }

    $topType = [string](Get-WingetYamlField $installerInfo 'InstallerType')
    $extList = @($installers | ForEach-Object { Get-WingetUrlExt ([string](Get-WingetYamlField $_ 'InstallerUrl')) } | Where-Object { $_ } | Select-Object -Unique)
    $prefOrder = if ($Prefer -eq 'installer') { @('exe', 'msi', 'msixbundle', 'msix', 'appx', 'zip') } else { @('zip', 'exe', 'msi', 'msixbundle', 'msix', 'appx') }
    $recExt = ''
    foreach ($pref in $prefOrder) {
        if ($extList -contains $pref) { $recExt = $pref; break }
    }
    if (-not $recExt -and $extList.Count -gt 0) { $recExt = $extList[0] }

    $items = [System.Collections.Generic.List[object]]::new()
    foreach ($inst in $installers) {
        $url = [string](Get-WingetYamlField $inst 'InstallerUrl')
        $ext = Get-WingetUrlExt $url
        $instType = [string](Get-WingetYamlField $inst 'InstallerType')
        if (-not $instType) { $instType = $topType }
        $keyInfo = Get-WingetInstallerKey -InstallerInfo $installerInfo -Installer $inst
        $fileName = Get-RemoteFileName $url
        $isRec = ($ext -eq $recExt)
        $items.Add([pscustomobject]@{
                Selected    = $isRec
                Name        = $fileName
                Arch        = $keyInfo.Arch
                KindHint    = "$instType (.$ext / $($keyInfo.Scope))"
                SizeText    = '-'
                Recommended = if ($isRec) { '推荐' } else { '' }
                IsWindows   = $true
                Ext         = $ext
            })
    }
    return [pscustomobject]@{
        Source     = 'winget'
        Target     = $canonicalId
        Version    = $ver
        Tag        = $ver
        Items      = $items.ToArray()
        Prefetched = [pscustomobject]@{
            Resolved      = $resolved
            Version       = $ver
            InstallerInfo = $installerInfo
            LocaleData    = $localeData
            DefaultLocale = $defaultLocale
        }
    }
}

function New-WingetManifest {
    param(
        [string]$PackageId,
        [hashtable]$Options
    )
    $pre = if ($Options -and $Options.ContainsKey('Prefetched')) { $Options['Prefetched'] } else { $null }
    if ($pre -and $pre.Resolved -and $pre.InstallerInfo) {
        $resolved = $pre.Resolved
        $canonicalId = $resolved.CanonicalId
        $version = [string]$pre.Version
        $installerInfo = $pre.InstallerInfo
        $localeData = if ($pre.LocaleData) { $pre.LocaleData } else { @{} }
        $defaultLocale = $pre.DefaultLocale
        Write-Step "复用已探测信息生成 manifest: $canonicalId $version"
    }
    else {
        Ensure-YamlModule
        $id = $PackageId.Trim()
        if ($id -notmatch '^[A-Za-z0-9][A-Za-z0-9._\-]+$') { throw "无效的 winget 包 ID: $PackageId" }
        Write-Step "解析 winget 包: $id"
        $resolved = Resolve-WingetPackagePath -PackageId $id
        $canonicalId = $resolved.CanonicalId

        $versionEntries = Get-WingetDirEntries -Path $resolved.Path
        $versions = @($versionEntries | Where-Object { $_.type -eq 'dir' -and $_.name -match '^\d' } | ForEach-Object { $_.name })
        if ($versions.Count -eq 0) { throw "winget 包 $canonicalId 没有可用版本" }
        $version = Select-LatestVersion -Versions $versions
        if ($Options.Version) {
            $wanted = [string]$Options.Version
            if ($versions -notcontains $wanted) { throw "winget 包 $canonicalId 不存在版本 $wanted" }
            $version = $wanted
        }
        Write-Step "最新版本: $version"

        $versionPath = "$($resolved.Path)/$version"
        $files = Get-WingetDirEntries -Path $versionPath
        $installerFile = $files | Where-Object { $_.name -ieq "$canonicalId.installer.yaml" } | Select-Object -First 1
        if (-not $installerFile) {
            $installerFile = $files | Where-Object { $_.name -match '\.installer\.ya?ml$' } | Select-Object -First 1
        }
        if (-not $installerFile) { throw "找不到 $canonicalId $version 的 installer.yaml" }

        $installerYamlText = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($installerFile.name)") -Raw
        $installerInfo = ConvertFrom-Yaml $installerYamlText
        if (-not $installerInfo) { throw '解析 installer.yaml 失败' }

        # Locale files: only fetch zh-CN and en-US to avoid unnecessary GitHub API calls.
        $localeData = @{}
        $wantedLocales = @('zh-CN', 'en-US')
        foreach ($lf in ($files | Where-Object { $_.name -match '\.locale\.([A-Za-z0-9-]+)\.ya?ml$' })) {
            $lang = [regex]::Match($lf.name, '\.locale\.([A-Za-z0-9-]+)\.ya?ml$').Groups[1].Value
            if ($wantedLocales -notcontains $lang) { continue }
            try {
                $text = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($lf.name)") -Raw
                $localeData[$lang] = ConvertFrom-Yaml $text
            }
            catch { }
        }
        $defaultLocale = $null
        $defaultFile = $files | Where-Object { $_.name -ieq "$canonicalId.yaml" } | Select-Object -First 1
        if ($defaultFile) {
            try {
                $text = Invoke-GitHubRest -Endpoint ("repos/microsoft/winget-pkgs/contents/$versionPath/$($defaultFile.name)") -Raw
                $defaultLocale = ConvertFrom-Yaml $text
            }
            catch { }
        }
    }
    $zh = $localeData['zh-CN']
    $en = $localeData['en-US']
    if (-not $en -and $defaultLocale) { $en = $defaultLocale }
    $primaryLocale = if ($zh) { $zh } elseif ($en) { $en } else { $defaultLocale }

    $installers = @(Get-WingetYamlField $installerInfo 'Installers' | Where-Object { $_ })
    if ($installers.Count -eq 0) { throw "$canonicalId $version 的 installer.yaml 中没有安装程序" }

    $installerType = [string](Get-WingetYamlField $installerInfo 'InstallerType')
    if (-not $installerType) {
        $installerType = [string](Get-WingetYamlField $installers[0] 'InstallerType')
    }
    $installerType = $installerType.ToLowerInvariant()

    # Determine which extensions are available.
    $prefer = if ($Options.Prefer -in 'portable', 'installer') { [string]$Options.Prefer } else { 'portable' }
    $extList = @($installers | ForEach-Object { Get-WingetUrlExt ([string](Get-WingetYamlField $_ 'InstallerUrl')) } | Where-Object { $_ } | Select-Object -Unique)
    $ext = ''
    if ($Options.Ext) {
        $ext = ([string]$Options.Ext).Trim().TrimStart('.').ToLowerInvariant()
        if ($extList -notcontains $ext) { throw "该包没有扩展名为 .$ext 的安装程序（可用: $($extList -join ', ')）" }
    }
    else {
        $prefOrder = if ($prefer -eq 'installer') { @('exe', 'msi', 'msixbundle', 'msix', 'appx', 'zip') } else { @('zip', 'exe', 'msi', 'msixbundle', 'msix', 'appx') }
        foreach ($pref in $prefOrder) {
            if ($extList -contains $pref) { $ext = $pref; break }
        }
        if (-not $ext) { $ext = $extList[0] }
    }

    # Select installers: filter by ext, compute checkver keys.
    $candidates = [System.Collections.Generic.List[object]]::new()
    foreach ($inst in $installers) {
        $url = [string](Get-WingetYamlField $inst 'InstallerUrl')
        if ((Get-WingetUrlExt $url) -ne $ext) { continue }
        $keyInfo = Get-WingetInstallerKey -InstallerInfo $installerInfo -Installer $inst
        $candidates.Add([pscustomobject]@{
                Installer = $inst
                Url       = $url
                Sha256    = ([string](Get-WingetYamlField $inst 'InstallerSha256')).ToLowerInvariant()
                Key       = $keyInfo.Key
                Arch      = $keyInfo.Arch
                Scope     = $keyInfo.Scope
                Locale    = $keyInfo.Locale
            })
    }
    if ($candidates.Count -eq 0) { throw "没有匹配 .$ext 的安装程序" }

    # Prefer a consistent scope suffix across architectures (mirrors checkver's last-wins behavior).
    $scopeGroups = @($candidates | Group-Object { $_.Scope + '|' + $_.Locale })
    $chosenGroup = $scopeGroups | Sort-Object Count -Descending | Select-Object -First 1
    if ($scopeGroups.Count -gt 1) {
        $names = ($scopeGroups | ForEach-Object { $_.Name }) -join ', '
        Write-WarnMsg "该包包含多种安装范围 ($names)，将使用 '$($chosenGroup.Name)'。"
    }
    $chosen = @($chosenGroup.Group)
    if ($chosen[0].Locale) {
        Write-WarnMsg "该包带有 InstallerLocale ($($chosen[0].Locale))，内置 winget checkver 不支持带语言后缀的键，自动更新可能需要手动调整。"
    }

    # Mirror checkver: last matching installer per architecture key wins.
    $byKey = [ordered]@{}
    foreach ($c in $chosen) { $byKey[$c.Key] = $c }
    $archMap = [ordered]@{ '64bit' = 'x64'; '32bit' = 'x86'; 'arm64' = 'arm64' }
    $archEntries = [ordered]@{}
    $autoEntries = [ordered]@{}
    $hashArchName = @{ '64bit' = 'X64'; '32bit' = 'X86'; 'arm64' = 'Arm64' }
    foreach ($scoopArch in '64bit', '32bit', 'arm64') {
        $wingetArch = $archMap[$scoopArch]
        $match = $byKey.Values | Where-Object { $_.Arch -eq $wingetArch } | Select-Object -Last 1
        if (-not $match) { continue }
        $archEntries[$scoopArch] = [ordered]@{
            url  = $match.Url
            hash = $match.Sha256
        }
        $autoEntries[$scoopArch] = [ordered]@{
            url  = "`$match$($hashArchName[$scoopArch])"
            hash = [ordered]@{
                url      = '_.json'
                jsonpath = "`$.$($match.Key).InstallerSha256"
            }
        }
    }
    if ($archEntries.Count -eq 0) {
        # neutral installer: expose it as 64bit using the neutral key
        $neutral = $byKey.Values | Where-Object { $_.Arch -eq 'neutral' } | Select-Object -First 1
        if ($neutral) {
            $archEntries['64bit'] = [ordered]@{ url = $neutral.Url; hash = $neutral.Sha256 }
            $autoEntries['64bit'] = [ordered]@{
                url  = '$matchX64'
                hash = [ordered]@{ url = '_.json'; jsonpath = "`$.$($neutral.Key).InstallerSha256" }
            }
        }
    }
    if ($archEntries.Count -eq 0) { throw '没有可用的 Windows 安装程序架构' }

    $firstMatch = $byKey.Values | Select-Object -First 1
    $pkgName = [string](Get-WingetYamlField $primaryLocale 'PackageName')
    $shortZh = [string](Get-WingetYamlField $zh 'ShortDescription')
    $shortEn = [string](Get-WingetYamlField $en 'ShortDescription')
    if (-not $shortEn) { $shortEn = [string](Get-WingetYamlField $defaultLocale 'ShortDescription') }
    $defaultDesc = ''
    if ($shortZh -and $shortEn) { $defaultDesc = "$shortZh | $shortEn" }
    elseif ($shortZh) { $defaultDesc = $shortZh }
    elseif ($shortEn) { $defaultDesc = $shortEn }
    if (-not $defaultDesc) { $defaultDesc = $pkgName }
    $homepage = [string](Get-WingetYamlField $primaryLocale 'PackageUrl')
    if (-not $homepage) { $homepage = [string](Get-WingetYamlField $primaryLocale 'PublisherUrl') }
    if (-not $homepage) { $homepage = [string](Get-WingetYamlField $defaultLocale 'PackageUrl') }
    if (-not $homepage) { $homepage = [string](Get-WingetYamlField $en 'PackageUrl') }
    $rawLicense = [string](Get-WingetYamlField $en 'License')
    if (-not $rawLicense) { $rawLicense = [string](Get-WingetYamlField $primaryLocale 'License') }
    $defaultLicense = ConvertTo-SpdxLicense $rawLicense

    $defaultAppName = if ($Options.AppName) { [string]$Options.AppName } else { $canonicalId }
    $defaultPublisher = $resolved.PublisherSegment
    if ($defaultAppName -match '^([^.]+)\.') { $defaultPublisher = $Matches[1] }

    $interactive = -not $script:AutoYes
    if ($interactive) {
        Write-Host ''
        Write-Host "包: $canonicalId  版本: $version  类型: $installerType  扩展名: .$ext" -ForegroundColor White
    }
    $appName = if ($Options.AppName) { [string]$Options.AppName } elseif ($interactive) { Read-Input -Prompt '应用名 (Publisher.Name)' -Default $defaultAppName } else { $defaultAppName }
    $publisher = if ($Options.Publisher) { [string]$Options.Publisher } elseif ($appName -match '^([^.]+)\.') { $Matches[1] } elseif ($interactive) { Read-Input -Prompt '发布者目录名' -Default $defaultPublisher } else { $defaultPublisher }
    $description = if ($Options.Description) { [string]$Options.Description } elseif ($interactive) { Read-Input -Prompt '描述' -Default $defaultDesc } else { $defaultDesc }
    if ($Options.Homepage) {
        $homepage = [string]$Options.Homepage
    }
    elseif ($interactive) {
        $homepage = Read-Input -Prompt '主页' -Default $homepage
    }
    if ([string]::IsNullOrWhiteSpace($homepage)) {
        if ($interactive) {
            while ([string]::IsNullOrWhiteSpace($homepage)) {
                Write-WarnMsg '该包没有提供主页，必须填写 homepage。'
                $homepage = Read-Host '主页 (homepage)'
            }
        }
        else {
            throw "winget 包 $canonicalId 的元数据中没有主页 (PackageUrl/PublisherUrl)，请使用 -Homepage 指定。"
        }
    }
    $license = if ($Options.License) { ConvertTo-SpdxLicense ([string]$Options.License) } elseif ($interactive) { ConvertTo-SpdxLicense (Read-Input -Prompt '许可证 (SPDX)' -Default $defaultLicense) } else { $defaultLicense }

    $useHooks = -not $Options.NoHooks
    $extractTo = if ($Options.ContainsKey('ExtractTo') -and $Options.ExtractTo -ne $null) { [string]$Options.ExtractTo } else { 'app' }
    $extractDir = if ($Options.ContainsKey('ExtractDir')) { [string]$Options.ExtractDir } else { '' }
    $bin = if ($Options.ContainsKey('Bin')) { [string]$Options.Bin } else { '' }
    $shortcutSpec = if ($Options.ContainsKey('Shortcuts')) { [string]$Options.Shortcuts } else { '' }
    $linkSpec = if ($Options.ContainsKey('Link')) { [string]$Options.Link } else { '' }
    $cleanupSpec = if ($Options.ContainsKey('Cleanup')) { [string]$Options.Cleanup } else { '' }
    $persistSpec = if ($Options.ContainsKey('Persist')) { [string]$Options.Persist } else { '' }
    $uninstaller = if ($Options.ContainsKey('Uninstaller')) { [string]$Options.Uninstaller } else { '' }

    $kind = switch ($installerType) {
        'inno' { 'inno' }
        'nullsoft' { 'nsis' }
        'wix' { 'msi' }
        'msi' { 'msi' }
        'msix' { 'msix' }
        'appx' { 'msix' }
        'portable' { 'portable' }
        'zip' { 'archive' }
        'burn' { 'burn' }
        'exe' { 'portable' }
        default { 'portable' }
    }
    $isInno = ($kind -eq 'inno')

    # Portable: derive bin from Commands or URL filename.
    $commands = @(Get-WingetYamlField $installerInfo 'Commands' | Where-Object { $_ })
    if ($commands.Count -eq 0 -and $firstMatch) {
        $commands = @(Get-WingetYamlField $firstMatch.Installer 'Commands' | Where-Object { $_ })
    }
    if (-not $bin -and $kind -eq 'portable') {
        $firstArchEntry = $archEntries.Values | Select-Object -First 1
        $fileName = Get-LocalFileName ([string]$firstArchEntry.url)
        if (-not $fileName) { $fileName = Get-RemoteFileName ([string]$firstArchEntry.url) }
        $cmdName = if ($commands.Count -gt 0) { [string]$commands[0] } else { [System.IO.Path]::GetFileNameWithoutExtension($fileName) }
        $binFile = if ($useHooks -and $extractTo) { "$extractTo\$fileName" } else { $fileName }
        $defaultCmd = [System.IO.Path]::GetFileNameWithoutExtension($binFile)
        if ($cmdName -and $cmdName -ne $defaultCmd) {
            $bin = [object[]]@($binFile, $cmdName)
        }
        else {
            $bin = $binFile
        }
    }

    if ($interactive -and -not ($Options.ContainsKey('Bin') -or $Options.ContainsKey('Shortcuts') -or $Options.ContainsKey('ExtractDir') -or $Options.ContainsKey('Uninstaller'))) {
        Write-Host ''
        Write-Info "安装方式: $kind ($installerType)"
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

    if ($kind -eq 'msix') {
        $pfn = [string](Get-WingetYamlField $installerInfo 'PackageFamilyName')
        if ($pfn) {
            Write-WarnMsg "这是 MSIX 包，可在清单中设置 `"msix`": `"$pfn`" 以通过 abyss 的 A-Install-MsixPackage 安装。"
        }
        else {
            Write-WarnMsg '这是 MSIX 包，Scoop 无法直接解压安装，需要手动补充 msix 字段或改用其他安装程序。'
        }
    }
    if ($kind -in 'nsis', 'burn' -and -not $uninstaller) {
        Write-WarnMsg "该安装包为 $installerType 类型，卸载需要卸载程序路径；可使用 -Uninstaller 'app\Uninstall xxx.exe' 或手动补充 pre_install 中的 A-Install-App -Uninstaller。"
    }

    $manifest = [ordered]@{
        version     = $version
        description = $description
        homepage    = $homepage
        license     = [ordered]@{ identifier = $license }
        architecture = $archEntries
    }
    if ($isInno) { $manifest.innosetup = $true }
    if ($extractDir) { $manifest.extract_dir = $extractDir }
    $supportsExtractTo = $kind -in 'archive', 'portable', 'inno', 'msi', 'script'
    if ($extractTo -and $supportsExtractTo) { $manifest.extract_to = $extractTo }
    if ($bin) { $manifest.bin = $bin }
    if ($shortcutSpec) {
        $shortcuts = ConvertTo-ManifestShortcuts -Spec $shortcutSpec -DefaultBin $bin
        if ($shortcuts.Count -gt 0) { $manifest.shortcuts = $shortcuts }
    }
    $persistVal = ConvertTo-ManifestStringOrArray -Spec $persistSpec
    if ($null -ne $persistVal) { $manifest.persist = $persistVal }
    $linkVal = ConvertTo-ManifestStringOrArray -Spec $linkSpec
    if ($null -ne $linkVal) { $manifest.link = $linkVal }
    $cleanupVal = ConvertTo-ManifestStringOrArray -Spec $cleanupSpec
    if ($null -ne $cleanupVal) { $manifest.cleanup = $cleanupVal }

    $hooks = Get-AbyssHooks -UseHooks $useHooks -Kind $kind -Uninstaller $uninstaller
    foreach ($k in $hooks.Keys) { $manifest[$k] = $hooks[$k] }

    $manifest.checkver = [ordered]@{
        winget = [ordered]@{
            id  = $canonicalId
            ext = $ext
        }
    }
    $manifest.autoupdate = [ordered]@{ architecture = $autoEntries }

    return [pscustomobject]@{
        Manifest   = $manifest
        AppName    = $appName
        Publisher  = $publisher
        Version    = $version
        Source     = 'winget'
        Kind       = $kind
        Repo       = $canonicalId
        Tag        = $version
        CheckverOk = $null
    }
}
