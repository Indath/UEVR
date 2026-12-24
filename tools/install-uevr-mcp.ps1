<#
.SYNOPSIS
    Wires this UEVR fork (UEVRBackend.dll) up to a UEVR-MCP install for one game.

.DESCRIPTION
    Does three things:

      1. Installs the UEVR-MCP plugin (uevr_mcp.dll) into
         %APPDATA%\UnrealVRMod\<GameExeName>\plugins\ so UEVR loads it in-game.
      2. Registers an MCP server entry (default name "uevr-sp") in Cline's
         cline_mcp_settings.json that points at
         <McpRoot>\bin\UevrMcpServer.exe with UEVR_BACKEND_DLL set to the
         backend built by tools\build-uevr-backend.ps1.
      3. Writes a workspace .mcp.json for Claude-Code/VS-Code style clients.

    Defaults target Silver Palace (SilverPalaceClient-Win64-Shipping.exe).

.PARAMETER GameExe
    Path to the shipping exe. Default: the Silver Palace install on F:.

.PARAMETER BackendDll
    UEVRBackend.dll to inject. Default: dist\uevr-jhsp\UEVRBackend.dll if present,
    otherwise the newest build\bin\**\UEVRBackend.dll.

.PARAMETER McpRoot
    UEVR-MCP install (folder containing bin\UevrMcpServer.exe). Default: newest of
    C:\tools\UevrMcp and %USERPROFILE%\Downloads\UevrMcp-v*.

.PARAMETER ServerName
    Name of the MCP server entry written to Cline / .mcp.json. Default: uevr-sp.

.PARAMETER DumperMode
    Also write the "dumper_mode" sentinel the UEVR-MCP release installer uses.
    NOTE: praydog/UEVR and this fork do not read that sentinel, so it only keeps
    the MCP tooling happy. Harmless.

.PARAMETER ResetProfile
    Delete the per-game UEVR config folder before installing (fresh profile).

.PARAMETER SkipCline
    Do not touch cline_mcp_settings.json.

.EXAMPLE
    .\tools\install-uevr-mcp.ps1

.EXAMPLE
    .\tools\install-uevr-mcp.ps1 -GameExe "D:\Games\Foo\Binaries\Win64\Foo-Win64-Shipping.exe" -ServerName uevr-foo
#>
[CmdletBinding()]
param(
    [string]$GameExe,
    [string]$BackendDll,
    [string]$McpRoot,
    [string]$ServerName = 'uevr-sp',
    [switch]$DumperMode,
    [switch]$ResetProfile,
    [switch]$SkipCline
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$DefaultGameExe = 'F:\SilverPalaceLauncherEpic\epic\Game\Silver Palace Epic\SilverPalace\Binaries\Win64\SilverPalaceClient-Win64-Shipping.exe'

function Write-Step([string]$Message) {
    Write-Host ""
    Write-Host "=== $Message ===" -ForegroundColor Cyan
}

# ----------------------------------------------------------------- resolution
if (-not $GameExe) { $GameExe = $DefaultGameExe }
if (-not (Test-Path -LiteralPath $GameExe)) { throw "GameExe not found: $GameExe" }
$GameExe = (Resolve-Path -LiteralPath $GameExe).Path
$GameStem = [IO.Path]::GetFileNameWithoutExtension($GameExe)

if (-not $BackendDll) {
    $staged = Join-Path $RepoRoot 'dist\uevr-jhsp\UEVRBackend.dll'
    if (Test-Path -LiteralPath $staged) {
        $BackendDll = $staged
    }
    elseif ($env:UEVR_BACKEND_DLL -and (Test-Path -LiteralPath $env:UEVR_BACKEND_DLL)) {
        $BackendDll = $env:UEVR_BACKEND_DLL
    }
    else {
        $built = Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'build\bin') -Recurse -Filter 'UEVRBackend.dll' -ErrorAction SilentlyContinue |
            Sort-Object LastWriteTime -Descending | Select-Object -First 1
        if ($built) { $BackendDll = $built.FullName }
    }
}
if (-not $BackendDll -or -not (Test-Path -LiteralPath $BackendDll)) {
    throw "UEVRBackend.dll not found. Build it first:  .\tools\build-uevr-backend.ps1 -StageDir `"$RepoRoot\dist\uevr-jhsp`""
}
$BackendDll = (Resolve-Path -LiteralPath $BackendDll).Path
$BackendDir = Split-Path -Parent $BackendDll

if (-not $McpRoot) {
    $candidates = New-Object System.Collections.Generic.List[object]
    $tools = 'C:\tools\UevrMcp'
    if (Test-Path -LiteralPath (Join-Path $tools 'bin\uevr_mcp.dll')) { $candidates.Add((Get-Item -LiteralPath $tools)) }
    Get-ChildItem -LiteralPath (Join-Path $env:USERPROFILE 'Downloads') -Directory -Filter 'UevrMcp*' -ErrorAction SilentlyContinue | ForEach-Object {
        $dll = Join-Path $_.FullName 'bin\uevr_mcp.dll'
        if (Test-Path -LiteralPath $dll) { $candidates.Add((Get-Item -LiteralPath $dll)) }
    }
    $picked = $candidates | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $picked) { throw 'No UEVR-MCP install found. Pass -McpRoot <folder with bin\UevrMcpServer.exe>.' }
    $McpRoot = if ($picked.PSIsContainer) { $picked.FullName } else { Split-Path -Parent (Split-Path -Parent $picked.FullName) }
}
$McpServer = Join-Path $McpRoot 'bin\UevrMcpServer.exe'
$McpPlugin = Join-Path $McpRoot 'bin\uevr_mcp.dll'
if (-not (Test-Path -LiteralPath $McpServer)) { throw "UevrMcpServer.exe not found under $McpRoot\bin" }
if (-not (Test-Path -LiteralPath $McpPlugin)) { throw "uevr_mcp.dll not found under $McpRoot\bin" }

Write-Step 'Resolved inputs'
Write-Host "  Game exe    : $GameExe"
Write-Host "  Backend dll : $BackendDll"
Write-Host "  MCP root    : $McpRoot"
Write-Host "  Server name : $ServerName"

# ------------------------------------------------------- per-game plugin dir
Write-Step "Installing uevr_mcp.dll for $GameStem"
$configDir = Join-Path (Join-Path $env:APPDATA 'UnrealVRMod') $GameStem
if ($ResetProfile -and (Test-Path -LiteralPath $configDir)) {
    Write-Host "  removing existing profile $configDir" -ForegroundColor Yellow
    Remove-Item -LiteralPath $configDir -Recurse -Force
}
$pluginDir = Join-Path $configDir 'plugins'
New-Item -ItemType Directory -Path $pluginDir -Force | Out-Null
$pluginDest = Join-Path $pluginDir 'uevr_mcp.dll'
Copy-Item -LiteralPath $McpPlugin -Destination $pluginDest -Force
Write-Host ("  plugin -> " + $pluginDest) -ForegroundColor Green

if ($DumperMode) {
    New-Item -ItemType File -Path (Join-Path $configDir 'dumper_mode') -Force | Out-Null
    Write-Host '  wrote dumper_mode sentinel (informational only for this fork)'
}

# Backend prerequisites: UEVR delay-loads openvr_api.dll from its own folder.
# openxr_loader is linked statically by this from-source build, so the loader DLL
# is optional here (release zips ship it because their loader is shared).
foreach ($sibling in @('openvr_api.dll', 'openxr_loader.dll')) {
    if (Test-Path -LiteralPath (Join-Path $BackendDir $sibling)) { continue }
    $alt = Get-ChildItem -LiteralPath (Join-Path $RepoRoot 'build') -Recurse -Filter $sibling -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($alt) {
        Copy-Item -LiteralPath $alt.FullName -Destination (Join-Path $BackendDir $sibling) -Force
        Write-Host ("  staged {0} next to the backend ({1})" -f $sibling, $alt.FullName.Replace($RepoRoot + '\', ''))
    }
    elseif ($sibling -eq 'openvr_api.dll') {
        Write-Warning "openvr_api.dll is missing next to $BackendDll - UEVR will fail to load. Re-run the build with -StageDir `"$RepoRoot\dist\uevr-jhsp`"."
    }
    else {
        Write-Host "  note: $sibling not present (linked statically in this build) - that is expected"
    }
}

# ------------------------------------------------------------ MCP registration
function Register-McpEntry([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return 'missing' }
    $backup = "$Path.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -LiteralPath $Path -Destination $backup -Force
    $json = Get-Content -LiteralPath $Path -Raw | ConvertFrom-Json
    if (-not $json.mcpServers) {
        $json | Add-Member -MemberType NoteProperty -Name mcpServers -Value (New-Object psobject) -Force
    }
    $entry = [pscustomobject]@{
        type       = 'stdio'
        command    = $McpServer
        args       = @()
        env        = [pscustomobject]@{ UEVR_BACKEND_DLL = $BackendDll }
        disabled   = $false
        autoApprove = @()
    }
    $json.mcpServers | Add-Member -MemberType NoteProperty -Name $ServerName -Value $entry -Force
    $json | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $Path -Encoding UTF8
    return $backup
}

if (-not $SkipCline) {
    Write-Step 'Registering MCP server with Cline'
    $clineSettings = Join-Path $env:APPDATA 'Code\User\globalStorage\saoudrizwan.claude-dev\settings\cline_mcp_settings.json'
    if (Test-Path -LiteralPath $clineSettings) {
        $backup = Register-McpEntry $clineSettings
        Write-Host ("  '$ServerName' -> " + $McpServer) -ForegroundColor Green
        Write-Host ("  UEVR_BACKEND_DLL = " + $BackendDll)
        Write-Host ("  backup: " + $backup)
        Write-Host '  Reload MCP servers in Cline (MCP Servers -> Restart) to pick it up.' -ForegroundColor Yellow
    }
    else {
        Write-Warning "Cline settings not found at $clineSettings - skipping."
    }
}

# --------------------------------------------------------- workspace .mcp.json
Write-Step 'Writing workspace .mcp.json'
$mcpJson = [ordered]@{
    mcpServers = [ordered]@{
        $ServerName = [ordered]@{
            type    = 'stdio'
            command = $McpServer
            args    = @()
            env     = @{ UEVR_BACKEND_DLL = $BackendDll }
        }
    }
    servers    = [ordered]@{
        $ServerName = [ordered]@{
            type    = 'stdio'
            command = $McpServer
            args    = @()
            env     = @{ UEVR_BACKEND_DLL = $BackendDll }
        }
    }
}
$mcpJsonPath = Join-Path $RepoRoot '.mcp.json'
$mcpJson | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $mcpJsonPath -Encoding UTF8
Write-Host ("  wrote " + $mcpJsonPath) -ForegroundColor Green

Write-Step 'Next steps'
Write-Host "  1. Launch Silver Palace normally (launcher/Epic) and wait for the main menu."
Write-Host "  2. Attach + inject the backend:"
Write-Host ('       "{0}" attach "{1}"' -f $McpServer, $GameExe)
Write-Host "  3. Wait for the plugin HTTP bridge on 127.0.0.1:8899:"
Write-Host ('       "{0}" wait-plugin 30000' -f $McpServer)
Write-Host "  4. In Cline, ask the agent for 'uevr_get_status' or 'uevr_get_player'."
Write-Host ""
Write-Host "  Logs: $configDir\log.txt" -ForegroundColor DarkGray
Write-Host "  NOTE: this game ships AntiCheatExpert (ACE). Injecting into a protected"
Write-Host "        process may be blocked or may be treated as cheating. Test offline," 
Write-Host "        on a throwaway account, at your own risk." -ForegroundColor Yellow
