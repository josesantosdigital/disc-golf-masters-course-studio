[CmdletBinding()]
param(
    [string]$GameRoot,
    [string]$PackageRoot,
    [switch]$AllowDraft,
    [switch]$NoShortcut,
    [string]$BepInExArchive,
    [string]$NodeBinary
)

$ErrorActionPreference = 'Stop'
if ([string]::IsNullOrWhiteSpace($PackageRoot)) { $PackageRoot = $PSScriptRoot }
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$bepUrl = 'https://builds.bepinex.dev/projects/bepinex_be/794/BepInEx-Unity.IL2CPP-win-x64-6.0.0-be.794%2B54792c7.zip'
$bepHash = '0DB23E255F957D8C8E1EB5FA4C3A02487B14B9440EB2864ABF30E9EC76CA1F60'
$nodeUrl = 'https://nodejs.org/dist/v24.22.1/win-x64/node.exe'
$nodeHash = 'D702DAA815EABBFF763C7D3808E235CF031CF2CA70211B56847BC72F51E240E5'

function Find-SteamGame {
    $steam = (Get-ItemProperty -Path 'HKCU:\Software\Valve\Steam' -ErrorAction SilentlyContinue).SteamPath
    if ([string]::IsNullOrWhiteSpace($steam) -and ${env:ProgramFiles(x86)}) {
        $steam = Join-Path ${env:ProgramFiles(x86)} 'Steam'
    }
    if ([string]::IsNullOrWhiteSpace($steam)) { return $null }
    $libraries = @($steam)
    $vdf = Join-Path $steam 'steamapps\libraryfolders.vdf'
    if (Test-Path -LiteralPath $vdf -PathType Leaf) {
        $contents = Get-Content -LiteralPath $vdf -Raw
        foreach ($match in [regex]::Matches($contents, '(?m)"path"\s*"((?:\\\\|[^"\\])*)"')) {
            $libraries += $match.Groups[1].Value.Replace('\\', '\')
        }
    }
    foreach ($library in ($libraries | Select-Object -Unique)) {
        $manifest = Join-Path $library 'steamapps\appmanifest_2819400.acf'
        if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) { continue }
        $content = Get-Content -LiteralPath $manifest -Raw
        $match = [regex]::Match($content, '"installdir"\s*"([^"\\/]+)"')
        if (-not $match.Success) { continue }
        $candidate = Join-Path (Join-Path $library 'steamapps\common') $match.Groups[1].Value
        if (Test-Path -LiteralPath (Join-Path $candidate 'Disc Golf Masters.exe') -PathType Leaf) { return $candidate }
    }
    return $null
}

function Get-VerifiedFile([string]$Provided, [string]$Url, [string]$Target, [string]$Hash, [string]$Label) {
    if ($Provided) { Copy-Item -LiteralPath (Resolve-Path -LiteralPath $Provided).Path -Destination $Target }
    else { Write-Host "Downloading $Label..."; Invoke-WebRequest -Uri $Url -OutFile $Target -UseBasicParsing -TimeoutSec 180 }
    if ((Get-FileHash -LiteralPath $Target -Algorithm SHA256).Hash -ne $Hash) { throw "$Label checksum verification failed. Installation stopped." }
}

function Get-CoreFingerprint([string]$Folder) {
    $files = @(Get-ChildItem -LiteralPath $Folder -Force)
    if ($files | Where-Object { $_.PSIsContainer -or ($_.Attributes -band [IO.FileAttributes]::ReparsePoint) }) { return '' }
    [string[]]$names = $files.Name
    [Array]::Sort($names, [StringComparer]::Ordinal)
    $lines = foreach ($name in $names) { $name + '=' + (Get-FileHash -LiteralPath (Join-Path $Folder $name) -Algorithm SHA256).Hash }
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes(($lines -join "`n")))).Replace('-', '') }
    finally { $sha.Dispose() }
}

function Update-StockCore([string]$Root) {
    $old = Join-Path $Root 'core'
    if ($Root -ine (Join-Path $GameRoot 'BepInEx') -or (Get-CoreFingerprint $old) -ne '894CB6411ADB5C1A492F89543FA1A281944973DB5DBDAD1CC155EC14958D0C61') {
        throw 'This game update requires BepInEx IL2CPP build 794. Update the external or customized loader through its provider first. No loader files were changed.'
    }
    $archive = Join-Path $temp 'bepinex.zip'
    Get-VerifiedFile $BepInExArchive $bepUrl $archive $bepHash 'BepInEx'
    $stage = Join-Path $temp 'verified'
    Expand-Archive -LiteralPath $archive -DestinationPath $stage
    $next = Join-Path $Root ('core-new-' + [guid]::NewGuid().ToString('N'))
    $backup = Join-Path $Root ('core-791-backup-' + [guid]::NewGuid().ToString('N'))
    Copy-Item -LiteralPath (Join-Path $stage 'BepInEx\core') -Destination $next -Recurse
    [IO.Directory]::Move($old, $backup)
    try { [IO.Directory]::Move($next, $old) }
    catch { [IO.Directory]::Move($backup, $old); throw }
    Write-Host "Updated BepInEx 791 to 794. Previous core saved at $backup"
}

function Assert-UnlinkedPath([string]$Root, [string]$Target) {
    $rootFull = [IO.Path]::GetFullPath($Root).TrimEnd('\')
    $targetFull = [IO.Path]::GetFullPath($Target)
    if (-not $targetFull.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase)) { throw 'Setup path escapes the game folder.' }
    $current = $targetFull
    while ($current -and ($current -ieq $rootFull -or $current.StartsWith($rootFull + '\', [StringComparison]::OrdinalIgnoreCase))) {
        if ((Test-Path -LiteralPath $current) -and ((Get-Item -LiteralPath $current -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) { throw "A linked installation path was found: $current. No loader files were changed." }
        $current = Split-Path -Parent $current
    }
}

function Get-BepInExRoot([string]$Root) {
    $config = Join-Path $Root 'doorstop_config.ini'
    Assert-UnlinkedPath $Root $config
    if (-not (Test-Path -LiteralPath $config)) { return (Join-Path $Root 'BepInEx') }
    if (-not (Test-Path -LiteralPath $config -PathType Leaf)) { throw 'doorstop_config.ini is not a file. No loader files were changed.' }
    $section = ''
    $settings = @{}
    foreach ($line in Get-Content -LiteralPath $config) {
        if ($line -match '^\s*\[([^\]]+)\]\s*$') { $section = $Matches[1]; continue }
        if ($section -ieq 'General' -and $line -match '^\s*(enabled|target_assembly)\s*=\s*(.*?)\s*$') {
            $key = $Matches[1]; $value = $Matches[2]
            if ($settings.ContainsKey($key)) { throw "Duplicate $key in doorstop_config.ini. No loader files were changed." }
            $settings[$key] = $value
        }
    }
    $target = [string]$settings['target_assembly']
    $resolvedTarget = if (-not $target) { '' } elseif ([IO.Path]::IsPathRooted($target)) { [IO.Path]::GetFullPath($target) } else { [IO.Path]::GetFullPath((Join-Path $Root $target)) }
    if ($resolvedTarget -notmatch '[\\/]BepInEx[\\/]core[\\/]BepInEx\.Unity\.IL2CPP\.dll$') { throw "doorstop_config.ini starts '$target', not BepInEx 6 IL2CPP. Its configuration was preserved. Course Studio cannot automatically combine different Doorstop entry points; use a compatible BepInEx version of the other mod or contact its author. No loader files were changed." }
    if ($settings['enabled'] -ine 'true') { throw 'Doorstop is disabled in doorstop_config.ini. Re-enable your existing loader before running setup. Its configuration was preserved; no loader files were changed.' }
    $loaderRoot = Split-Path -Parent (Split-Path -Parent $resolvedTarget)
    Assert-UnlinkedPath ([IO.Path]::GetPathRoot($loaderRoot)) $resolvedTarget
    return $loaderRoot
}

if (-not $GameRoot) { $GameRoot = Find-SteamGame }
if (-not $GameRoot) {
    Add-Type -AssemblyName System.Windows.Forms
    $picker = [Windows.Forms.FolderBrowserDialog]::new()
    $picker.Description = 'Select the Disc Golf Masters game folder'
    if ($picker.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { throw 'No game folder was selected.' }
    $GameRoot = $picker.SelectedPath
}
$GameRoot = (Resolve-Path -LiteralPath $GameRoot).Path
$PackageRoot = (Resolve-Path -LiteralPath $PackageRoot).Path
if (-not (Test-Path -LiteralPath (Join-Path $GameRoot 'Disc Golf Masters.exe') -PathType Leaf)) { throw 'The selected folder does not contain Disc Golf Masters.exe.' }
if (@(Get-Process -Name 'Disc Golf Masters' -ErrorAction SilentlyContinue).Count) { throw 'Close Disc Golf Masters and run setup again.' }
$manifest = Get-Content -LiteralPath (Join-Path $PackageRoot 'package-manifest.json') -Raw | ConvertFrom-Json
if ($manifest.draft -and -not $AllowDraft) {
    Add-Type -AssemblyName System.Windows.Forms
    $answer = [Windows.Forms.MessageBox]::Show('This is a local review build. Continue with the test installation?', 'Course Studio test build', 'OKCancel', 'Warning')
    if ($answer -ne [Windows.Forms.DialogResult]::OK) { throw 'Test installation cancelled.' }
    $AllowDraft = $true
}

$temp = Join-Path ([IO.Path]::GetTempPath()) ('DgmCourseSetup-' + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $temp | Out-Null
try {
    $bepInExRoot = Get-BepInExRoot $GameRoot
    $core = Join-Path $bepInExRoot 'core\BepInEx.Core.dll'
    $il2cpp = Join-Path $bepInExRoot 'core\BepInEx.Unity.IL2CPP.dll'
    $hasCore = Test-Path -LiteralPath $core -PathType Leaf
    $hasIl2cpp = Test-Path -LiteralPath $il2cpp -PathType Leaf
    Assert-UnlinkedPath ([IO.Path]::GetPathRoot($bepInExRoot)) $core
    Assert-UnlinkedPath ([IO.Path]::GetPathRoot($bepInExRoot)) $il2cpp
    if ($hasCore -xor $hasIl2cpp) { throw 'An incomplete BepInEx installation was found. Please repair it before running setup.' }
    if (-not $hasCore -and $bepInExRoot -ine (Join-Path $GameRoot 'BepInEx')) { throw "Doorstop points to a missing external BepInEx installation at $bepInExRoot. Repair that mod's loader first. No loader files were changed." }
    if (-not $hasCore) {
        $archive = Join-Path $temp 'bepinex.zip'
        Get-VerifiedFile $BepInExArchive $bepUrl $archive $bepHash 'BepInEx'
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        $zip = [IO.Compression.ZipFile]::OpenRead($archive)
        try {
            $gamePrefix = [IO.Path]::GetFullPath($GameRoot).TrimEnd('\') + '\'
            $files = @($zip.Entries | Where-Object { $_.Name -and $_.FullName -ne 'changelog.txt' })
            $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $installFiles = [Collections.Generic.List[object]]::new()
            foreach ($entry in $files) {
                $relative = $entry.FullName.Replace('/', '\')
                if ([IO.Path]::IsPathRooted($relative) -or $relative.Split('\') -contains '..' -or -not $seen.Add($relative)) { throw 'Unsafe or duplicate path in BepInEx archive.' }
                $target = [IO.Path]::GetFullPath((Join-Path $GameRoot $relative))
                if (-not $target.StartsWith($gamePrefix, [StringComparison]::OrdinalIgnoreCase)) { throw 'BepInEx archive path escapes the game folder.' }
                Assert-UnlinkedPath $GameRoot $target
                if (Test-Path -LiteralPath $target) {
                    # Preserve a compatible configuration and byte-identical shared
                    # bootstrap/runtime files left by another BepInEx mod installer.
                    if ($relative -ieq 'doorstop_config.ini') { continue }
                    if (Test-Path -LiteralPath $target -PathType Leaf) {
                        $stream = $entry.Open()
                        $sha = [Security.Cryptography.SHA256]::Create()
                        try { $expectedHash = [BitConverter]::ToString($sha.ComputeHash($stream)).Replace('-', '') }
                        finally { $sha.Dispose(); $stream.Dispose() }
                        if ((Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash -eq $expectedHash) { continue }
                    }
                    throw "An existing file would be overwritten: $target. It differs from the required BepInEx file. Install or repair BepInEx separately; no loader files were changed."
                }
                $installFiles.Add($entry)
            }
            Write-Host 'Installing BepInEx...'
            foreach ($entry in $installFiles) {
                $target = Join-Path $GameRoot ($entry.FullName.Replace('/', '\'))
                New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target) | Out-Null
                [IO.Compression.ZipFileExtensions]::ExtractToFile($entry, $target, $false)
            }
        } finally { $zip.Dispose() }
    } else {
        foreach ($relative in @('doorstop_config.ini', 'winhttp.dll')) {
            $target = Join-Path $GameRoot $relative
            Assert-UnlinkedPath $GameRoot $target
            if (-not (Test-Path -LiteralPath $target -PathType Leaf)) { throw "BepInEx startup file is missing: $relative. Restore or re-enable your existing loader before running setup. No loader files were changed." }
        }
        $version = (Get-Item -LiteralPath $core).VersionInfo.ProductVersion
        if ($version -match '^6\.0\.0-be\.(\d+)' -and [int]$Matches[1] -lt 794) {
            Update-StockCore $bepInExRoot
        } else {
            Write-Host 'Existing BepInEx installation found; preserving its loader, configuration, and other plugins.'
        }
    }

    $existingNode = Get-Command node.exe -ErrorAction SilentlyContinue
    $portable = Join-Path $bepInExRoot 'plugins\CustomCourseLoader\CourseEditor\runtime\node.exe'
    $newNode = $null
    if ($NodeBinary -or (-not $existingNode -and -not (Test-Path -LiteralPath $portable -PathType Leaf))) {
        $newNode = Join-Path $temp 'node.exe'
        Get-VerifiedFile $NodeBinary $nodeUrl $newNode $nodeHash 'Node.js'
    }
    Write-Host 'Installing Course Studio and the custom map loader...'
    & (Join-Path $PackageRoot 'Install-CourseStudio.ps1') -GameRoot $GameRoot -BepInExRoot $bepInExRoot -AllowDraft:$AllowDraft
    $previousPlugin = Join-Path $GameRoot 'BepInEx\plugins\CustomCourseLoader'
    if ($bepInExRoot -ine (Join-Path $GameRoot 'BepInEx') -and (Test-Path -LiteralPath $previousPlugin -PathType Container)) {
        Write-Warning "An inactive Course Studio folder was preserved at $previousPlugin. Use the new desktop shortcut and import any courses/maps from that folder into the active plugin folder printed above."
    }
    if ($newNode) {
        New-Item -ItemType Directory -Force -Path (Split-Path -Parent $portable) | Out-Null
        Copy-Item -LiteralPath $newNode -Destination $portable
    }
    if (-not $NoShortcut) {
        $desktop = [Environment]::GetFolderPath('DesktopDirectory')
        $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path $desktop 'Disc Golf Course Studio.lnk'))
        $shortcut.TargetPath = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $launcher = Join-Path $bepInExRoot 'plugins\CustomCourseLoader\CourseEditor\Launch-Course-Editor.ps1'
        $shortcut.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $launcher + '"'
        $shortcut.WorkingDirectory = Split-Path -Parent $launcher
        $shortcut.Description = 'Open Disc Golf Course Studio'
        $shortcut.Save()
    }
    Write-Host 'Setup complete. Start the game once, open the offline course selector, then use the Course Studio desktop shortcut.'
} finally {
    $tempPrefix = [IO.Path]::GetFullPath([IO.Path]::GetTempPath()).TrimEnd('\') + '\'
    $tempFull = [IO.Path]::GetFullPath($temp)
    if (-not $tempFull.StartsWith($tempPrefix, [StringComparison]::OrdinalIgnoreCase) -or -not [IO.Path]::GetFileName($tempFull).StartsWith('DgmCourseSetup-')) { throw 'Refusing to clean an unexpected temporary path.' }
    if (Test-Path -LiteralPath $tempFull) { Remove-Item -LiteralPath $tempFull -Recurse -Force }
}
