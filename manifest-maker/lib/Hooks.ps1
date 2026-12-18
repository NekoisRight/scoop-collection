# abyss lifecycle hooks used by this bucket.

function Get-AbyssHooks {
    param(
        [bool]$UseHooks = $true,
        [string]$Kind = '',
        [string]$Uninstaller = ''
    )
    if (-not $UseHooks) { return [ordered]@{} }

    $preInstall = [System.Collections.Generic.List[string]]::new()
    $preInstall.Add("if (!`$bucket) { `$bucket = 'collection' }")
    $preInstall.Add('. $bucketsdir\$bucket\util\_.ps1')
    $preInstall.Add('A-Start-Install')
    $preUninstall = [System.Collections.Generic.List[string]]::new()
    $preUninstall.Add("if (!`$bucket) { `$bucket = 'collection' }")
    $preUninstall.Add('. $bucketsdir\$bucket\util\_.ps1')
    $preUninstall.Add('A-Start-Uninstall')
    $preUninstall.Add('A-Stop-Process')
    $preUninstall.Add('A-Remove-Link')

    switch ($Kind) {
        'inno' {
            $preInstall.Add('A-Install-Inno')
            $preUninstall.Add('A-Uninstall-Inno')
        }
        'burn' {
            $preInstall.Add('A-Install-Burn')
            $preUninstall.Add('A-Uninstall-Burn')
        }
        'nsis' {
            if ($Uninstaller) {
                $escaped = $Uninstaller.Replace("'", "''")
                $preInstall.Add("A-Install-App -Uninstaller '$escaped'")
            }
            else {
                $preInstall.Add('A-Install-App')
            }
            $preUninstall.Add('A-Uninstall-App')
        }
    }

    return [ordered]@{
        pre_install    = $preInstall.ToArray()
        post_install   = @(
            "if (!`$bucket) { `$bucket = 'collection' }"
            '. $bucketsdir\$bucket\util\_.ps1'
            'A-Complete-Install'
        )
        pre_uninstall  = $preUninstall.ToArray()
        post_uninstall = @(
            "if (!`$bucket) { `$bucket = 'collection' }"
            '. $bucketsdir\$bucket\util\_.ps1'
            'A-Complete-Uninstall'
        )
    }
}
