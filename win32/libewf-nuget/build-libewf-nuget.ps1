<#
.SYNOPSIS
    Builds the sleuthkit-libewf NuGet package from libyal/libewf sources.

.DESCRIPTION
    Downloads the libewf release tarball plus zlib and bzip2 sources, converts
    the Visual Studio 2008 solution shipped with libewf to VS 2026 using
    libyal/vstools, builds libewf.dll for Win32 and x64 and packs the result
    into win32/nuget-local/sleuthkit-libewf.<version>.<revision>.0.nupkg, using the same
    layout as the original sleuthkit-libewf package so that
    sleuthkit-libewf.targets keeps working.

    Requirements: git, Python 3, Visual Studio 2026 with the v145 C++ toolset.

.EXAMPLE
    .\build-libewf-nuget.ps1 -WorkDir C:\temp\libewf-build
#>
param(
    [string]$LibewfVersion = "20260924",
    # Increase when repackaging the same libewf version (e.g. new toolset)
    [int]$PackageRevision = 2,
    [string]$ZlibTag = "v1.4",
    [string]$Bzip2Tag = "bzip2-1.0.8",
    [Parameter(Mandatory = $true)][string]$WorkDir,
    [string]$OutputDir = (Join-Path $PSScriptRoot "..\nuget-local")
)

$ErrorActionPreference = "Stop"

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    # Windows PowerShell turns stderr output (e.g. git warnings) into errors
    $ErrorActionPreference = "Continue"
    & $Exe @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Exe failed with exit code $LASTEXITCODE" }
}

New-Item -ItemType Directory -Force $WorkDir | Out-Null
$WorkDir = (Resolve-Path $WorkDir).Path
$SourceDir = Join-Path $WorkDir "libewf-$LibewfVersion"

# Sources: libewf expects zlib and bzip2 next to its own source directory.
if (-not (Test-Path $SourceDir)) {
    $tarball = Join-Path $WorkDir "libewf-experimental-$LibewfVersion.tar.gz"
    Invoke-WebRequest -UseBasicParsing -OutFile $tarball `
        "https://github.com/libyal/libewf/releases/download/$LibewfVersion/libewf-experimental-$LibewfVersion.tar.gz"
    Invoke-Native tar @("xzf", $tarball, "-C", $WorkDir)
}
if (-not (Test-Path (Join-Path $WorkDir "zlib"))) {
    Invoke-Native git @("clone", "-q", "--depth", "1", "--branch", $ZlibTag, "https://github.com/madler/zlib.git", (Join-Path $WorkDir "zlib"))
}
if (-not (Test-Path (Join-Path $WorkDir "bzip2"))) {
    Invoke-Native git @("clone", "-q", "--depth", "1", "--branch", $Bzip2Tag, "https://sourceware.org/git/bzip2.git", (Join-Path $WorkDir "bzip2"))
}
$VstoolsDir = Join-Path $WorkDir "vstools"
if (-not (Test-Path $VstoolsDir)) {
    Invoke-Native git @("clone", "-q", "--depth", "1", "https://github.com/libyal/vstools.git", $VstoolsDir)
}

# Convert the VS 2008 solution to VS 2026 (v145) including x64 configurations.
Push-Location $SourceDir
try {
    if (-not (Test-Path "vs2026\libewf.slnx")) {
        $convert = "import sys; sys.path.insert(0, sys.argv[1]); " +
            "sys.argv = ['msvscpp_convert', '--extend-with-x64', '--no-python-dll', '--output-format', '2026', 'msvscpp\\libewf.sln']; " +
            "from vstools.scripts import msvscpp_convert; sys.exit(msvscpp_convert.Main())"
        Invoke-Native python @("-I", "-c", $convert, $VstoolsDir)
    }

    # The bzip2 project builds a DLL without exports, so no import library is
    # created. Export the functions using bzip2's own .def file.
    $bzip2Def = Join-Path $WorkDir "bzip2\bzip2.def"
    (Get-Content (Join-Path $WorkDir "bzip2\libbz2.def")) -replace '^LIBRARY.*', "LIBRARY`tbzip2" |
        Set-Content -Encoding ascii -LiteralPath $bzip2Def
    $bzip2Project = "vs2026\bzip2\bzip2.vcxproj"
    $project = Get-Content -Raw $bzip2Project
    if ($project -notmatch "ModuleDefinitionFile") {
        $project = $project -replace '(\s*)(<ImportLibrary>\$\(OutDir\)\$\(ProjectName\)\.lib</ImportLibrary>)',
            "`$1`$2`$1<ModuleDefinitionFile>..\..\..\bzip2\bzip2.def</ModuleDefinitionFile>"
        Set-Content -Encoding utf8 -NoNewline -LiteralPath $bzip2Project -Value $project
    }

    $vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
    $msbuild = & $vswhere -products * -version "[18.0,19.0)" -requires Microsoft.Component.MSBuild `
        -find "MSBuild\**\Bin\MSBuild.exe" | Select-Object -First 1
    if (-not $msbuild) { throw "Visual Studio 2026 MSBuild not found" }

    foreach ($platform in "Win32", "x64") {
        Invoke-Native $msbuild @("vs2026\libewf.slnx", "/t:libewf", "/p:Configuration=Release",
            "/p:Platform=$platform", "/m", "/nologo", "/v:m")
    }
}
finally {
    Pop-Location
}

# Assemble the package in the layout of the original sleuthkit-libewf package.
$PackageVersion = "$LibewfVersion.$PackageRevision.0"
$StageDir = Join-Path $WorkDir "package"
if (Test-Path $StageDir) { Remove-Item -Recurse -Force $StageDir }
$NativeDir = Join-Path $StageDir "build\native"
New-Item -ItemType Directory -Force (Join-Path $NativeDir "include\libewf") | Out-Null
Copy-Item (Join-Path $SourceDir "include\libewf.h") (Join-Path $NativeDir "include")
Copy-Item (Join-Path $SourceDir "include\libewf\*.h") (Join-Path $NativeDir "include\libewf")
# TSK uses the zlib.dll built here as well, so ship the matching headers
Copy-Item (Join-Path $WorkDir "zlib\zlib.h"), (Join-Path $WorkDir "zlib\zconf.h") (Join-Path $NativeDir "include")
Copy-Item (Join-Path $PSScriptRoot "sleuthkit-libewf.targets") $NativeDir

$platformDirs = @{ "Win32" = "msvscpp\Release"; "x64" = "msvscpp\x64\Release" }
foreach ($platform in $platformDirs.Keys) {
    $target = Join-Path $NativeDir $platformDirs[$platform]
    New-Item -ItemType Directory -Force $target | Out-Null
    foreach ($file in "libewf.dll", "libewf.lib", "zlib.dll", "zlib.lib", "bzip2.dll") {
        Copy-Item (Join-Path $SourceDir "vs2026\Release\$platform\$file") $target
    }
}

(Get-Content -Raw (Join-Path $PSScriptRoot "sleuthkit-libewf.nuspec")) -replace '\$version\$', $PackageVersion |
    Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "sleuthkit-libewf.nuspec")

# A .nupkg is a zip file with a nuspec, [Content_Types].xml and _rels/.rels.
Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "[Content_Types].xml") -Value (
    '<?xml version="1.0" encoding="utf-8"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">' +
    '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml" />' +
    '<Default Extension="nuspec" ContentType="application/octet" />' +
    '<Default Extension="h" ContentType="application/octet" />' +
    '<Default Extension="targets" ContentType="application/octet" />' +
    '<Default Extension="dll" ContentType="application/octet" />' +
    '<Default Extension="lib" ContentType="application/octet" /></Types>')
New-Item -ItemType Directory -Force (Join-Path $StageDir "_rels") | Out-Null
Set-Content -Encoding utf8 -NoNewline -LiteralPath (Join-Path $StageDir "_rels\.rels") -Value (
    '<?xml version="1.0" encoding="utf-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
    '<Relationship Type="http://schemas.microsoft.com/packaging/2010/07/manifest" Target="/sleuthkit-libewf.nuspec" Id="R1" /></Relationships>')

New-Item -ItemType Directory -Force $OutputDir | Out-Null
$nupkg = Join-Path (Resolve-Path $OutputDir).Path "sleuthkit-libewf.$PackageVersion.nupkg"
if (Test-Path $nupkg) { Remove-Item -Force $nupkg }
Add-Type -AssemblyName System.IO.Compression.FileSystem
[System.IO.Compression.ZipFile]::CreateFromDirectory($StageDir, $nupkg)
Write-Host "Created $nupkg"
