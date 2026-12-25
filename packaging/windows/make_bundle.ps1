[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
    [Parameter(Mandatory = $true)][string]$AppExe,
    [string]$ServoDll,
    [string[]]$Plugins = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

foreach ($inputFile in @($AppExe, $ServoDll) + $Plugins) {
    if ($inputFile -and -not (Test-Path -LiteralPath $inputFile -PathType Leaf)) {
        throw "missing input file: $inputFile"
    }
}

$releaseDir = Join-Path $OutDir 'Bloody-OBS'
$archive = Join-Path $OutDir 'Bloody-OBS-windows-x64.zip'

$releasePrefix = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($releaseDir).TrimEnd('\', '/') + [IO.Path]::DirectorySeparatorChar
foreach ($inputFile in @($AppExe, $ServoDll) + $Plugins) {
    if ($inputFile -and (Convert-Path -LiteralPath $inputFile).StartsWith($releasePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw "input file is inside the release directory: $inputFile"
    }
}

$pluginNames = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($plugin in $Plugins) {
    $pluginName = Split-Path -Path $plugin -Leaf
    if (-not $pluginNames.Add($pluginName)) {
        throw "duplicate plugin file name: $pluginName"
    }
}

if (Test-Path -LiteralPath $releaseDir) {
    Remove-Item -LiteralPath $releaseDir -Recurse -Force
}
New-Item -ItemType Directory -Path $releaseDir -Force | Out-Null

Copy-Item -LiteralPath $AppExe -Destination (Join-Path $releaseDir 'bloody-obs.exe')
Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'bloody-obs.manifest') -Destination (Join-Path $releaseDir 'bloody-obs.exe.manifest')

if ($ServoDll) {
    Copy-Item -LiteralPath $ServoDll -Destination (Join-Path $releaseDir 'bloody_servo_bridge.dll')
}

if ($Plugins.Count -gt 0) {
    $pluginDir = Join-Path $releaseDir 'plugins'
    New-Item -ItemType Directory -Path $pluginDir | Out-Null
    foreach ($plugin in $Plugins) {
        Copy-Item -LiteralPath $plugin -Destination $pluginDir
    }
}

Compress-Archive -LiteralPath $releaseDir -DestinationPath $archive -Force

$folderBytes = (Get-ChildItem -LiteralPath $releaseDir -Recurse -File | Measure-Object -Property Length -Sum).Sum
$archiveBytes = (Get-Item -LiteralPath $archive).Length

Write-Output "release_dir=$releaseDir"
Write-Output "size_bytes=$folderBytes"
Write-Output "archive=$archive"
Write-Output "archive_size_bytes=$archiveBytes"
