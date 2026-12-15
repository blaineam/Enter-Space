# Lays out and packs Enter Space Light's Microsoft Store package for one architecture.
#   pack.ps1 -Arch x64 -BinDir dist/esl-0.3.0-windows-amd64 -OutDir msix-out -Version 0.3.0
# Writes <OutDir>/layout-<arch>/ (installable for testing with Add-AppxPackage -Register) and
# <OutDir>/EnterSpaceLight-<version>-<arch>.msix. The package is unsigned: the Store signs what it
# publishes. ESL_MSIX_NAME, ESL_MSIX_PUBLISHER and ESL_MSIX_PUBLISHER_DISPLAY carry the Partner
# Center identity (Product identity page).
param(
    [Parameter(Mandatory)][ValidateSet('x64', 'arm64')][string]$Arch,
    [Parameter(Mandatory)][string]$BinDir,
    [Parameter(Mandatory)][string]$OutDir,
    [Parameter(Mandatory)][string]$Version
)
$ErrorActionPreference = 'Stop'
$here = $PSScriptRoot
$root = Resolve-Path "$here/../../.."
$Version = $Version.TrimStart('v')
if ($Version -notmatch '^\d+\.\d+\.\d+$') { throw "the Store needs X.Y.Z, not '$Version'" }

function Setting($name, $default) {
    $value = [Environment]::GetEnvironmentVariable($name)
    if ($value) { return $value } else { return $default }
}
$values = @{
    IdentityName         = Setting 'ESL_MSIX_NAME' 'BlaineMiller.EnterSpaceLight.Dev'
    Publisher            = Setting 'ESL_MSIX_PUBLISHER' 'CN=Enter Space Light Development'
    PublisherDisplayName = Setting 'ESL_MSIX_PUBLISHER_DISPLAY' 'Blaine Miller'
    # The Store keeps the fourth number for itself: it must be 0.
    Version              = "$Version.0"
    Arch                 = $Arch
}

$layout = Join-Path $OutDir "layout-$Arch"
if (Test-Path $layout) { Remove-Item -Recurse -Force $layout }
New-Item -ItemType Directory -Force $layout | Out-Null
Copy-Item (Join-Path $BinDir 'EnterSpaceLight.exe'), (Join-Path $BinDir 'esl.exe') $layout
Copy-Item "$root/LICENSE", "$root/go/NOTICE", "$root/go/THIRD_PARTY_NOTICES.txt" $layout
Copy-Item -Recurse "$here/Assets" $layout

$manifest = Get-Content -Raw -Encoding utf8 "$here/AppxManifest.xml"
foreach ($key in $values.Keys) {
    $manifest = $manifest.Replace("{$key}", [Security.SecurityElement]::Escape($values[$key]))
}
Set-Content -Path (Join-Path $layout 'AppxManifest.xml') -Value $manifest -Encoding utf8

$kits = "${env:ProgramFiles(x86)}\Windows Kits\10\bin"
$makeappx = Get-ChildItem "$kits\10.*\x64\makeappx.exe" | Sort-Object { [version]$_.Directory.Parent.Name } | Select-Object -Last 1
if (-not $makeappx) { throw "makeappx.exe not found under $kits (install the Windows SDK)" }
$package = Join-Path $OutDir "EnterSpaceLight-$Version-$Arch.msix"
& $makeappx.FullName pack /o /d $layout /p $package
if ($LASTEXITCODE -ne 0) { throw "makeappx failed ($LASTEXITCODE)" }
Write-Host "packed $package as $($values.IdentityName) $($values.Version)"
