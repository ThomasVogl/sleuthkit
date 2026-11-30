<#
.SYNOPSIS
    Builds the sleuthkit-libtsk NuGet package (static libtsk.lib, x64).

.DESCRIPTION
    Restores the NuGet dependencies of libtsk, builds win32\libtsk\libtsk.vcxproj
    (Release|x64, /MD, without /GL) and packs the result into
    win32/nuget-local/sleuthkit-libtsk.<tsk version>.<revision>.nupkg.

    The package is self-contained: besides libtsk.lib and the TSK headers it
    contains the import libraries and DLLs of all libraries libtsk was built
    with (libewf, zlib, bzip2, libvhdi, libvmdk, OpenSSL libcrypto), so that
    non-MSBuild consumers such as the Rust crate tsk-sys can link against it
    without restoring further packages.

    Package layout:
        build/native/include/tsk/**        TSK headers (include as "tsk/libtsk.h")
        build/native/lib/x64/*.lib         libtsk.lib (static) and import libraries
        build/native/bin/x64/*.dll         runtime DLLs
        build/native/manifest.json         version, defines, libraries
        build/native/sleuthkit-libtsk.targets

    Requirements: Visual Studio 2026 with the v145 C++ toolset.

.EXAMPLE
    .\build-libtsk-nuget.ps1
#>
param(
    # Increase when repackaging the same TSK version
    [int]$PackageRevision = 2,
    [string]$OutputDir = (Join-Path $PSScriptRoot "..\nuget-local"),
    [switch]$SkipBuild
)

$ErrorActionPreference = "Stop"

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $ErrorActionPreference = "Continue"
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed with exit code $LASTEXITCODE" }
}

$Win32Dir = (Resolve-Path (Join-Path $PSScriptRoot "..")).Path
$RootDir = (Resolve-Path (Join-Path $Win32Dir "..")).Path
$PackagesDir = Join-Path $Win32Dir "packages"

$versionLine = Select-String -Path (Join-Path $RootDir "tsk\base\tsk_base.h") -Pattern '#define\s+TSK_VERSION_STR\s+"([^"]+)"'
if (-not $versionLine) { throw "TSK_VERSION_STR not found in tsk_base.h" }
$TskVersion = $versionLine.Matches[0].Groups[1].Value
$PackageVersion = "$TskVersion.$PackageRevision"

$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$msbuild = & $vswhere -products * -version "[18.0,19.0)" -requires Microsoft.Component.MSBuild `
    -find "MSBuild\**\Bin\MSBuild.exe" | Select-Object -First 1
if (-not $msbuild) { throw "Visual Studio 2026 MSBuild not found" }

$project = Join-Path $Win32Dir "libtsk\libtsk.vcxproj"
# NugetPackages.props resolves the dependencies relative to $(SolutionDir)
$commonArgs = @("/p:SolutionDir=$Win32Dir\", "/p:Configuration=Release", "/p:Platform=x64", "/nologo", "/v:m")

if (-not $SkipBuild) {
    Invoke-Native $msbuild (@($project, "/t:Restore", "/p:RestorePackagesConfig=true",
        "/p:RestorePackagesPath=$PackagesDir") + $commonArgs)
    Invoke-Native $msbuild (@($project, "/t:Build", "/m") + $commonArgs)
}

$BuildDir = Join-Path $Win32Dir "x64\Release"
$libtskLib = Join-Path $BuildDir "libtsk.lib"
if (-not (Test-Path $libtskLib)) { throw "$libtskLib not found" }

# Dependencies (must match win32\NugetPackages.props and libtsk\packages.config)
$libewfDir = Join-Path $PackagesDir "sleuthkit-libewf.20260924.2.0\build\native\msvscpp\x64\Release"
$libvhdiDir = Join-Path $PackagesDir "libvhdi.20240303.0.0\lib\native\lib\x64"
$libvmdkDir = Join-Path $PackagesDir "skl-libvmdk.20240828.0.0\lib\native\lib\x64"
$opensslDir = Join-Path $PackagesDir "openssl-vc140-vc141-x86_64.1.1.5\build\native\lib\vc140\x64"
$importLibs = @(
    (Join-Path $libewfDir "libewf.lib"),
    (Join-Path $libewfDir "zlib.lib"),
    (Join-Path $libvhdiDir "libvhdi.lib"),
    (Join-Path $libvmdkDir "libvmdk.lib"),
    (Join-Path $opensslDir "libcrypto.lib")
)
$dlls = @(
    (Join-Path $libewfDir "libewf.dll"),
    (Join-Path $libewfDir "zlib.dll"),
    (Join-Path $libewfDir "bzip2.dll"),
    (Join-Path $libvhdiDir "libvhdi.dll"),
    (Join-Path $libvmdkDir "libvmdk.dll"),
    (Join-Path $opensslDir "libcrypto-1_1-x64.dll")
)

$StageDir = Join-Path $Win32Dir "x64\libtsk-nuget-stage"
if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
$NativeDir = Join-Path $StageDir "build\native"
$IncludeDir = Join-Path $NativeDir "include"
$LibDir = Join-Path $NativeDir "lib\x64"
$BinDir = Join-Path $NativeDir "bin\x64"
New-Item -ItemType Directory -Force $IncludeDir, $LibDir, $BinDir | Out-Null

# Headers, keeping the tsk/ tree because they include each other as "tsk/base/..."
$tskSource = Join-Path $RootDir "tsk"
Get-ChildItem -Recurse -File -Path $tskSource -Include *.h, *.hpp | ForEach-Object {
    $relative = $_.FullName.Substring($RootDir.Length + 1)
    $target = Join-Path $IncludeDir $relative
    New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
    Copy-Item $_.FullName $target
}

Copy-Item $libtskLib $LibDir
foreach ($file in $importLibs) { Copy-Item $file $LibDir }
foreach ($file in $dlls) { Copy-Item $file $BinDir }
Copy-Item (Join-Path $PSScriptRoot "sleuthkit-libtsk.targets") $NativeDir

$manifest = [ordered]@{
    id = "sleuthkit-libtsk"
    version = $PackageVersion
    tsk_version = $TskVersion
    platform = "x64"
    runtime = "MD"
    defines = @("HAVE_LIBEWF", "HAVE_LIBEWF_HANDLE_READ_BUFFER_AT_OFFSET", "HAVE_LIBOPENSSL",
        "HAVE_LIBVMDK", "HAVE_LIBVHDI", "HAVE_LIBZ", "HAVE_LIBMBEDTLS")
    static_libs = @("libtsk")
    import_libs = @($importLibs | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_) })
    dlls = @($dlls | ForEach-Object { [IO.Path]::GetFileName($_) })
}
$manifest | ConvertTo-Json | Set-Content -Encoding utf8 -LiteralPath (Join-Path $NativeDir "manifest.json")

(Get-Content -Raw (Join-Path $PSScriptRoot "sleuthkit-libtsk.nuspec")) -replace '\$version\$', $PackageVersion |
    Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "sleuthkit-libtsk.nuspec")

$contentTypes = '<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml" />' +
    '<Default Extension="nuspec" ContentType="application/octet" />' +
    '<Default Extension="h" ContentType="application/octet" />' +
    '<Default Extension="hpp" ContentType="application/octet" />' +
    '<Default Extension="json" ContentType="application/octet" />' +
    '<Default Extension="targets" ContentType="application/octet" />' +
    '<Default Extension="dll" ContentType="application/octet" />' +
    '<Default Extension="lib" ContentType="application/octet" /></Types>'
$rels = '<?xml version="1.0" encoding="utf-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
    '<Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/sleuthkit-libtsk.nuspec" Id="R1" /></Relationships>'
Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "[Content_Types].xml") -Value $contentTypes
New-Item -ItemType Directory -Force (Join-Path $StageDir "_rels") | Out-Null
Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "_rels\.rels") -Value $rels

New-Item -ItemType Directory -Force $OutputDir | Out-Null
$nupkg = Join-Path (Resolve-Path $OutputDir).Path "sleuthkit-libtsk.$PackageVersion.nupkg"
if (Test-Path $nupkg) { Remove-Item -Force $nupkg }

# Write the zip entry by entry with "/" separators (ZipFile.CreateFromDirectory
# in .NET Framework uses "\", which non-Windows zip readers do not understand).
Add-Type -AssemblyName System.IO.Compression, System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($nupkg, [System.IO.Compression.ZipArchiveMode]::Create)
try {
    Get-ChildItem -Recurse -File -Force $StageDir | ForEach-Object {
        $entryName = $_.FullName.Substring($StageDir.Length + 1).Replace('\', '/')
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $_.FullName, $entryName,
            [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
    }
}
finally {
    $zip.Dispose()
}
Write-Host "Created $nupkg"
