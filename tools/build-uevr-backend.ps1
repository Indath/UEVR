<#
.SYNOPSIS
    Configures and builds UEVRBackend.dll from this repo (no CMake on PATH required).

.DESCRIPTION
    This repo is a cmkr project: cmake.toml generates CMakeLists.txt, and the `uevr`
    target produces UEVRBackend.dll (plus LuaVR.dll and UEVRPluginNullifier.dll).

    The script locates a CMake.exe that ships with Visual Studio, configures a
    multi-config build tree and builds the requested targets, then reports and
    (optionally) stages the runtime artefacts:

        <BuildDir>\bin\uevr\UEVRBackend.dll
        <BuildDir>\bin\vr-plugin-nullifier\UEVRPluginNullifier.dll
        <BuildDir>\bin\LuaVR\LuaVR.dll
        <BuildDir>\...\openxr_loader.dll / openvr_api.dll

    FetchContent dependencies (openxr-sdk, DirectXTK, asmjit, tracy, nlohmann json,
    kananlib, sdkgenny, bddisasm) are cloned on the first configure, so the first
    run needs network access and takes a while. Later runs are incremental.

    cmkr generation is skipped by default (`-DCMKR_SKIP_GENERATION=ON`) so the
    checked-in CMakeLists.txt is used as-is and nothing is downloaded from the
    cmkr repo. Use -RegenerateCmake if you edited cmake.toml.

.PARAMETER Configuration
    Build configuration: Release (default, matches upstream UEVR releases),
    RelWithDebInfo (same as the VS "Open Folder" presets) or Debug.

.PARAMETER BuildDir
    Build tree. Default: <repo>\build (git-ignored).

.PARAMETER Generator
    Auto (default) tries the "Visual Studio 17 2022" generator pointed at the
    installed VS instance and falls back to "Visual Studio 18 2026". Force one
    with vs17 / vs18.

.PARAMETER Targets
    Comma separated CMake targets. Default: uevr.

.PARAMETER Clean
    Empty the build tree before configuring.

.PARAMETER StageDir
    Optional folder that receives the runtime files (backend + openvr_api.dll +
    openxr_loader.dll + LuaVR.dll + UEVRPluginNullifier.dll) so UEVRInjector.exe
    or the MCP server can load them from one place.

.PARAMETER McpBinDir
    Optional folder of a UEVR-MCP install (e.g. C:\tools\UevrMcp\bin). The freshly
    built UEVRBackend.dll is copied there so UevrMcpServer.exe picks it up.

.PARAMETER Jobs
    Parallel MSBuild processes. 0 (default) lets MSBuild decide.

.PARAMETER LogFile
    Full build log. Default: <BuildDir>\build.log

.EXAMPLE
    .\tools\build-uevr-backend.ps1

.EXAMPLE
    .\tools\build-uevr-backend.ps1 -Configuration RelWithDebInfo -StageDir C:\tools\UEVR-JHSP

.EXAMPLE
    .\tools\build-uevr-backend.ps1 -RegenerateCmake -Clean -Targets uevr,LuaVR,vr-plugin-nullifier
#>
[CmdletBinding()]
param(
    [ValidateSet('Release', 'RelWithDebInfo', 'Debug')]
    [string]$Configuration = 'Release',

    [string]$BuildDir,

    [ValidateSet('Auto', 'vs17', 'vs18')]
    [string]$Generator = 'Auto',

    [string]$Targets = 'uevr',

    [switch]$Clean,

    [switch]$SkipConfigure,

    [switch]$RegenerateCmake,

    [string]$StageDir,

    [string]$McpBinDir,

    [ValidateRange(0, 128)]
    [int]$Jobs = 0,

    [string]$LogFile
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
if (-not $BuildDir) { $BuildDir = Join-Path $RepoRoot 'build' }
if (-not $LogFile) { $LogFile = Join-Path $BuildDir 'build.log' }

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "=== $Message ===" -ForegroundColor Cyan
}

function Write-Log([string]$Message) {
    Write-Host $Message
    Add-Content -LiteralPath $LogFile -Value $Message -Encoding UTF8
}

# Windows PowerShell 5.1 turns native stderr writes into terminating errors when
# $ErrorActionPreference is Stop, and CMake/MSBuild emit plenty of warnings on
# stderr. Run native tools with a relaxed preference and return the exit code.
function Invoke-Native([string]$FilePath, [string[]]$Arguments) {
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $FilePath @Arguments 2>&1 | Tee-Object -FilePath $LogFile -Append | ForEach-Object { Write-Host ([string]$_) }
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $previous
    }
}

# ---------------------------------------------------------------- CMake lookup
function Find-CMake {
    if ($env:UEVR_CMAKE -and (Test-Path -LiteralPath $env:UEVR_CMAKE)) { return $env:UEVR_CMAKE }

    $onPath = Get-Command 'cmake.exe' -ErrorAction SilentlyContinue
    if ($onPath) { return $onPath.Source }

    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $found = & $vswhere -latest -prerelease -products * -find '**\CMake\bin\cmake.exe' 2>$null | Select-Object -First 1
        if ($found -and (Test-Path -LiteralPath $found)) { return $found }
    }

    foreach ($guess in @((Join-Path $env:ProgramFiles 'CMake\bin\cmake.exe'))) {
        if (Test-Path -LiteralPath $guess) { return $guess }
    }

    throw 'cmake.exe not found. Install the "C++ CMake tools for Windows" component in Visual Studio, or set UEVR_CMAKE.'
}

# ---------------------------------------------------------- VS instance lookup
function Find-VSInstance {
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (Test-Path -LiteralPath $vswhere) {
        $path = & $vswhere -latest -prerelease -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null |
            Select-Object -First 1
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
        $path = & $vswhere -latest -prerelease -products * -property installationPath 2>$null | Select-Object -First 1
        if ($path -and (Test-Path -LiteralPath $path)) { return $path }
    }
    throw 'No Visual Studio installation was found (vswhere reported nothing).'
}

$CMake = Find-CMake
$VSInstance = Find-VSInstance
$CMakeVersion = (& $CMake --version | Select-Object -First 1)

if (-not (Test-Path -LiteralPath $BuildDir)) { New-Item -ItemType Directory -Path $BuildDir -Force | Out-Null }
Set-Content -LiteralPath $LogFile -Value ("UEVR backend build  $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')") -Encoding UTF8
Write-Log ("Repo        : $RepoRoot")
Write-Log ("CMake       : $CMake ($CMakeVersion)")
Write-Log ("VS instance : $VSInstance")
Write-Log ("Build dir   : $BuildDir")
Write-Log ("Config      : $Configuration")
Write-Log ("Targets     : $Targets")

if ($Clean) {
    Write-Step 'Cleaning build tree'
    $resolved = (Resolve-Path -LiteralPath $BuildDir).Path
    if ((Split-Path -Leaf $resolved) -ne 'build' -or $resolved -notlike "$RepoRoot*") {
        throw "Refusing to delete '$resolved' because it is not <repo>\build. Pass -BuildDir <repo>\build explicitly."
    }
    Get-ChildItem -LiteralPath $resolved -Force | Remove-Item -Recurse -Force
    Write-Log 'Build tree emptied.'
}

# ---------------------------------------------------------------- generator(s)
function Get-GeneratorCandidates {
    switch ($Generator) {
        'vs17' { return @(@{ Name = 'Visual Studio 17 2022'; Instance = $VSInstance }) }
        'vs18' { return @(@{ Name = 'Visual Studio 18 2026'; Instance = $VSInstance }) }
        default {
            return @(
                @{ Name = 'Visual Studio 17 2022'; Instance = $VSInstance },
                @{ Name = 'Visual Studio 18 2026'; Instance = $VSInstance }
            )
        }
    }
}

$cacheFile = Join-Path $BuildDir 'CMakeCache.txt'
$configured = $false

if ($SkipConfigure) {
    if (-not (Test-Path -LiteralPath $cacheFile)) { throw "-SkipConfigure was passed but $cacheFile does not exist." }
    $configured = $true
}
else {
    $cmakeArgs = @(
        '-S', $RepoRoot,
        '-B', $BuildDir,
        '-A', 'x64',
        "-DCMAKE_CONFIGURATION_TYPES=$Configuration"
    )
    if (-not $RegenerateCmake) { $cmakeArgs += '-DCMKR_SKIP_GENERATION=ON' }

    foreach ($candidate in (Get-GeneratorCandidates)) {
        Write-Step "Configuring with generator '$($candidate.Name)'"
        $genArgs = @('-G', $candidate.Name) + $cmakeArgs
        if ($candidate.Instance) { $genArgs += "-DCMAKE_GENERATOR_INSTANCE=$($candidate.Instance -replace '\\', '/')" }

        Write-Log ("& `"$CMake`" " + ($genArgs -join ' '))
        $configureExit = Invoke-Native $CMake $genArgs
        if ($configureExit -eq 0) {
            $configured = $true
            Write-Log "Configure OK ($($candidate.Name))."
            break
        }
        Write-Warning "Configure failed with generator '$($candidate.Name)' (exit $configureExit)."
        # A failed configure leaves a poisoned cache behind; drop it before retrying.
        foreach ($f in @('CMakeCache.txt', 'CMakeFiles')) {
            $p = Join-Path $BuildDir $f
            if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Recurse -Force -ErrorAction SilentlyContinue }
        }
        if ($Generator -ne 'Auto') { break }
    }
    if (-not $configured) { throw "CMake configure failed. See $LogFile" }
}

# --------------------------------------------------------------------- build
Write-Step "Building '$Targets' ($Configuration)"
$buildArgs = @('--build', $BuildDir, '--config', $Configuration, '--target') + ($Targets -split '\s*,\s*') + @('--')
if ($Jobs -gt 0) { $buildArgs += "/m:$Jobs" } else { $buildArgs += '/m' }
$buildArgs += '/p:CL_MPCount=8'

Write-Log ("& `"$CMake`" " + ($buildArgs -join ' '))
$buildExit = Invoke-Native $CMake $buildArgs
if ($buildExit -ne 0) { throw "Build failed (exit $buildExit). See $LogFile" }

# -------------------------------------------------------------------- verify
Write-Step 'Artefacts'

function Find-Artefact([string]$FileName) {
    $binDir = Join-Path $BuildDir 'bin'
    if (-not (Test-Path -LiteralPath $binDir)) { return $null }
    return Get-ChildItem -LiteralPath $binDir -Recurse -Filter $FileName -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -eq $FileName } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
}

$runtimeNames = @('UEVRBackend.dll', 'UEVRPluginNullifier.dll', 'LuaVR.dll', 'openvr_api.dll', 'openxr_loader.dll')
$found = @{}
foreach ($name in $runtimeNames) {
    $hit = Find-Artefact $name
    if (-not $hit) { continue }
    $found[$name] = $hit
    Write-Log ("  {0,-26} {1,8:N0} KB  {2}" -f $name, ($hit.Length / 1KB), $hit.FullName.Replace($RepoRoot + '\', ''))
}

if (-not $found.ContainsKey('UEVRBackend.dll')) {
    throw "UEVRBackend.dll was not produced under $BuildDir\bin. See $LogFile"
}
$backend = $found['UEVRBackend.dll']
if ($backend.LastWriteTime -lt (Get-Date).AddMinutes(-90)) {
    Write-Warning "UEVRBackend.dll is older than this run - the build may have been a no-op."
}

# ------------------------------------------------------------------- staging
if ($StageDir) {
    Write-Step "Staging runtime files -> $StageDir"
    New-Item -ItemType Directory -Path $StageDir -Force | Out-Null
    foreach ($name in $runtimeNames) {
        if (-not $found.ContainsKey($name)) { continue }
        Copy-Item -LiteralPath $found[$name].FullName -Destination (Join-Path $StageDir $name) -Force
        $pdb = [IO.Path]::ChangeExtension($found[$name].FullName, '.pdb')
        if (Test-Path -LiteralPath $pdb) {
            Copy-Item -LiteralPath $pdb -Destination (Join-Path $StageDir ([IO.Path]::GetFileName($pdb))) -Force
        }
        Write-Log ("  staged $name")
    }
}

if ($McpBinDir) {
    Write-Step "Copying UEVRBackend.dll -> $McpBinDir"
    if (-not (Test-Path -LiteralPath $McpBinDir)) { throw "McpBinDir not found: $McpBinDir" }
    Copy-Item -LiteralPath $backend.FullName -Destination (Join-Path $McpBinDir 'UEVRBackend.dll') -Force
    Write-Log ("  UEVRBackend.dll -> " + (Join-Path $McpBinDir 'UEVRBackend.dll'))
}

Write-Step 'Done'
Write-Log ("  UEVRBackend.dll : " + $backend.FullName)
Write-Log ("  Log             : " + $LogFile)
if ($StageDir) { Write-Log ("  Staged runtime  : " + $StageDir) }
