[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$OutDir,
    [string]$Version,
    [string]$BundleDir,
    [string]$AppExe,
    [string]$ServoDll,
    [string[]]$Plugins = @(),
    [switch]$Build,
    [string]$Makensis,
    [string]$BloodExe
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = $PSScriptRoot
$repoRoot = (Resolve-Path -LiteralPath (Join-Path $scriptDir '..\..')).Path
$baseBlood = Join-Path $repoRoot 'crates\base\src\base.blood'
if (-not (Test-Path -LiteralPath $baseBlood -PathType Leaf)) {
    throw "missing APP_VERSION source file: $baseBlood"
}
$baseContent = Get-Content -LiteralPath $baseBlood -Raw -Encoding UTF8
$versionMatch = [regex]::Match($baseContent, '(?m)^pub const APP_VERSION: str = "([0-9]+\.[0-9]+\.[0-9]+)"\r?$')
if (-not $versionMatch.Success) {
    throw "could not read valid APP_VERSION from $baseBlood"
}
$appVersion = $versionMatch.Groups[1].Value
if ([string]::IsNullOrEmpty($Version)) {
    $Version = $appVersion
} elseif ($Version -notmatch '^[0-9]+\.[0-9]+\.[0-9]+$') {
    throw "version must match MAJOR.MINOR.PATCH, got: $Version"
} elseif ($Version -ne $appVersion) {
    throw "version mismatch: requested $Version, but APP_VERSION in $baseBlood is $appVersion"
}

function Resolve-MakensisPath([string]$ExplicitPath) {
    if ($ExplicitPath) {
        if (-not (Test-Path -LiteralPath $ExplicitPath -PathType Leaf)) {
            throw "makensis not found at: $ExplicitPath"
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }
    $fromPath = Get-Command makensis -ErrorAction SilentlyContinue
    if ($fromPath) {
        return $fromPath.Source
    }
    $candidates = @(
        (Join-Path ${env:ProgramFiles(x86)} 'NSIS\makensis.exe'),
        (Join-Path $env:ProgramFiles 'NSIS\makensis.exe')
    )
    foreach ($candidate in $candidates) {
        if ($candidate -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return $candidate
        }
    }
    throw 'makensis.exe not found; install NSIS via: winget install NSIS.NSIS'
}

function Resolve-BloodExePath([string]$ExplicitPath) {
    if ($ExplicitPath) {
        if (-not (Test-Path -LiteralPath $ExplicitPath -PathType Leaf)) {
            throw "blood.exe not found at: $ExplicitPath"
        }
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }
    $fromPath = Get-Command blood.exe -ErrorAction SilentlyContinue
    if ($fromPath) {
        return $fromPath.Source
    }
    $defaultPath = Join-Path $env:USERPROFILE '.blood\toolchains\v0.0.22\bin\blood.exe'
    if (Test-Path -LiteralPath $defaultPath -PathType Leaf) {
        return $defaultPath
    }
    throw 'blood.exe not found on PATH or in standard Blood v0.0.22 toolchain path'
}

$assetsDir = Join-Path $scriptDir 'assets'
$nsiScript = Join-Path $scriptDir 'installer.nsi'
$manifestPath = Join-Path $scriptDir 'bloody-obs.manifest'

foreach ($requiredAsset in @('bloody-obs.ico', 'wizard_welcome.bmp', 'wizard_header.bmp')) {
    $assetFile = Join-Path $assetsDir $requiredAsset
    if (-not (Test-Path -LiteralPath $assetFile -PathType Leaf)) {
        throw "missing installer asset: $assetFile"
    }
}

$makensisPath = Resolve-MakensisPath $Makensis

if ($BundleDir -and ($AppExe -or $ServoDll -or $Plugins.Count -gt 0 -or $Build)) {
    throw 'pass either -BundleDir or (-AppExe/-Build with optional -ServoDll/-Plugins), not both'
}

if (-not $BundleDir -and -not $AppExe -and -not $Build) {
    throw 'provide -BundleDir, -AppExe, or -Build'
}

$stageRoot = Join-Path ([IO.Path]::GetTempPath()) ("bloody-obs-installer-" + [Guid]::NewGuid().ToString('N'))
$stageDir = Join-Path $stageRoot 'Bloody-OBS'
New-Item -ItemType Directory -Path $stageDir -Force | Out-Null

try {
    if ($Build) {
        $bloodPath = Resolve-BloodExePath $BloodExe
        if (-not $env:BLOOD_CC) {
            $clangDefault = 'C:\Program Files\LLVM\bin\clang.exe'
            if (Test-Path -LiteralPath $clangDefault -PathType Leaf) {
                $env:BLOOD_CC = $clangDefault
            }
        }
        $builtExe = Join-Path $stageRoot 'built-bloody-obs.exe'
        $builtPluginsDir = Join-Path $stageRoot 'built-plugins'
        Push-Location $repoRoot
        try {
            & $bloodPath build --opt s --lto full bobs.app.main -o $builtExe
            if ($LASTEXITCODE -ne 0) {
                throw "blood build failed with exit code $LASTEXITCODE"
            }
        } finally {
            Pop-Location
        }
        $vcamScript = Join-Path $repoRoot 'plugins\vcam_dshow\build_win.ps1'
        & $vcamScript -OutputDirectory $builtPluginsDir | Out-Null
        if ($LASTEXITCODE -ne 0) {
            throw "vcam_dshow build failed with exit code $LASTEXITCODE"
        }
        $AppExe = $builtExe
        $Plugins = @((Join-Path $builtPluginsDir 'bloody_vcam_dshow.dll')) + $Plugins
    }

    if ($BundleDir) {
        if (-not (Test-Path -LiteralPath $BundleDir -PathType Container)) {
            throw "missing bundle directory: $BundleDir"
        }
        $bundleExe = Join-Path $BundleDir 'bloody-obs.exe'
        if (-not (Test-Path -LiteralPath $bundleExe -PathType Leaf)) {
            throw "missing bloody-obs.exe in bundle directory: $BundleDir"
        }
        Copy-Item -LiteralPath $bundleExe -Destination (Join-Path $stageDir 'bloody-obs.exe')
        $bundleManifest = Join-Path $BundleDir 'bloody-obs.exe.manifest'
        if (Test-Path -LiteralPath $bundleManifest -PathType Leaf) {
            Copy-Item -LiteralPath $bundleManifest -Destination (Join-Path $stageDir 'bloody-obs.exe.manifest')
        } else {
            Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $stageDir 'bloody-obs.exe.manifest')
        }
        $bundleServo = Join-Path $BundleDir 'bloody_servo_bridge.dll'
        if (Test-Path -LiteralPath $bundleServo -PathType Leaf) {
            Copy-Item -LiteralPath $bundleServo -Destination (Join-Path $stageDir 'bloody_servo_bridge.dll')
        }
        $bundlePlugins = Join-Path $BundleDir 'plugins'
        if (Test-Path -LiteralPath $bundlePlugins -PathType Container) {
            $stagePlugins = Join-Path $stageDir 'plugins'
            New-Item -ItemType Directory -Path $stagePlugins -Force | Out-Null
            foreach ($dll in (Get-ChildItem -LiteralPath $bundlePlugins -Filter '*.dll' -File)) {
                Copy-Item -LiteralPath $dll.FullName -Destination $stagePlugins
            }
        }
    } else {
        foreach ($inputFile in @($AppExe, $ServoDll) + $Plugins) {
            if ($inputFile -and -not (Test-Path -LiteralPath $inputFile -PathType Leaf)) {
                throw "missing input file: $inputFile"
            }
        }
        Copy-Item -LiteralPath $AppExe -Destination (Join-Path $stageDir 'bloody-obs.exe')
        Copy-Item -LiteralPath $manifestPath -Destination (Join-Path $stageDir 'bloody-obs.exe.manifest')
        if ($ServoDll) {
            Copy-Item -LiteralPath $ServoDll -Destination (Join-Path $stageDir 'bloody_servo_bridge.dll')
        }
        if ($Plugins.Count -gt 0) {
            $seenPlugins = [Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
            $stagePlugins = Join-Path $stageDir 'plugins'
            New-Item -ItemType Directory -Path $stagePlugins -Force | Out-Null
            foreach ($plugin in $Plugins) {
                $pluginName = Split-Path -Path $plugin -Leaf
                if ($pluginName -notmatch '^[A-Za-z0-9._-]+\.[Dd][Ll][Ll]$') {
                    throw "plugin must be a .dll with safe characters, got: $pluginName"
                }
                if (-not $seenPlugins.Add($pluginName)) {
                    throw "duplicate plugin file name: $pluginName"
                }
                Copy-Item -LiteralPath $plugin -Destination $stagePlugins
            }
        }
    }

    New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
    $resolvedOutDir = (Resolve-Path -LiteralPath $OutDir).Path
    $installerName = "Bloody-OBS-Setup-$Version-x64.exe"
    $outFile = Join-Path $resolvedOutDir $installerName

    $vcamIncluded = Test-Path -LiteralPath (Join-Path $stageDir 'plugins\bloody_vcam_dshow.dll') -PathType Leaf
    $servoIncluded = Test-Path -LiteralPath (Join-Path $stageDir 'bloody_servo_bridge.dll') -PathType Leaf
    if (-not $vcamIncluded) {
        Write-Warning 'plugins\bloody_vcam_dshow.dll is not in the staged bundle; installer will omit Virtual Camera.'
    }

    $stagePluginsDir = Join-Path $stageDir 'plugins'
    if (Test-Path -LiteralPath $stagePluginsDir -PathType Container) {
        $extraPlugins = @(Get-ChildItem -LiteralPath $stagePluginsDir -Filter '*.dll' -File | Where-Object { $_.Name -ine 'bloody_vcam_dshow.dll' })
        if ($extraPlugins.Count -gt 0) {
            $installLines = [Collections.Generic.List[string]]::new()
            $uninstallLines = [Collections.Generic.List[string]]::new()
            $installLines.Add('SetOutPath "$INSTDIR\plugins"')
            foreach ($dll in $extraPlugins) {
                if ($dll.Name -notmatch '^[A-Za-z0-9._-]+\.dll$') {
                    throw "unsupported plugin file name for installer: $($dll.Name)"
                }
                $installLines.Add("File `"`${STAGE_DIR}\plugins\$($dll.Name)`"")
                $uninstallLines.Add("Delete `"`$INSTDIR\plugins\$($dll.Name)`"")
            }
            $installLines.Add('SetOutPath "$INSTDIR"')
            [IO.File]::WriteAllLines((Join-Path $stageDir 'extra_plugins_install.nsh'), $installLines, [Text.UTF8Encoding]::new($true))
            [IO.File]::WriteAllLines((Join-Path $stageDir 'extra_plugins_uninstall.nsh'), $uninstallLines, [Text.UTF8Encoding]::new($true))
        }
    }

    $nsisArgs = @(
        '/INPUTCHARSET',
        'UTF8',
        '/WX',
        '/V3',
        "/DAPP_VERSION=$Version",
        "/DSTAGE_DIR=$stageDir",
        "/DOUT_FILE=$outFile",
        "/DASSETS_DIR=$assetsDir",
        $nsiScript
    )

    & $makensisPath @nsisArgs
    if ($LASTEXITCODE -ne 0) {
        throw "makensis failed with exit code $LASTEXITCODE"
    }

    $hash = (Get-FileHash -LiteralPath $outFile -Algorithm SHA256).Hash.ToLowerInvariant()
    $shaFile = "$outFile.sha256"
    Set-Content -LiteralPath $shaFile -Value "$hash  $installerName" -Encoding ASCII
    $sizeBytes = (Get-Item -LiteralPath $outFile).Length

    Write-Output "installer=$outFile"
    Write-Output "size_bytes=$sizeBytes"
    Write-Output "sha256=$hash"
    Write-Output "sha256_file=$shaFile"
    Write-Output "vcam_included=$($vcamIncluded.ToString().ToLowerInvariant())"
    Write-Output "servo_included=$($servoIncluded.ToString().ToLowerInvariant())"
} finally {
    if (Test-Path -LiteralPath $stageRoot) {
        Remove-Item -LiteralPath $stageRoot -Recurse -Force
    }
}
