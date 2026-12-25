param(
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'build'),
    [string]$Compiler = 'C:\Program Files\LLVM\bin\clang++.exe'
)
$ErrorActionPreference = 'Stop'
$repository = (Resolve-Path (Join-Path $PSScriptRoot '..\..')).Path
New-Item -ItemType Directory -Force -Path $OutputDirectory | Out-Null
$library = Join-Path $OutputDirectory 'bloody_vcam_dshow.dll'
$arguments = @(
    '-std=c++17', '-O2', '-Wall', '-Wextra', '-Werror', '-shared', '-fuse-ld=lld',
    '-DWIN32_LEAN_AND_MEAN', '-DNOMINMAX', '-DUNICODE', '-D_UNICODE',
    '-I', (Join-Path $repository 'host\include'),
    '-I', (Join-Path $repository 'host\native\windows'),
    (Join-Path $PSScriptRoot 'vcam_dshow.cpp'),
    '-o', $library,
    "-Wl,/DEF:$(Join-Path $PSScriptRoot 'vcam_dshow.def')",
    '-lole32', '-loleaut32', '-ladvapi32', '-luser32', '-lstrmiids', '-luuid'
)
& $Compiler @arguments
if ($LASTEXITCODE -ne 0) {
    exit $LASTEXITCODE
}
Write-Output $library
