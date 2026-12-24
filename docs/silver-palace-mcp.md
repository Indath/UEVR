# Silver Palace + UEVR-MCP

How to build `UEVRBackend.dll` from this fork and drive Silver Palace
(`SilverPalaceClient-Win64-Shipping.exe`) with the UEVR-MCP server.

UEVR-MCP is a separate project by **elliotttate**: <https://github.com/elliotttate/uevr-mcp>
(`uevr_mcp.dll` / `UevrMcpServer.exe` are not included in this repository). See `CREDITS.md` for
full upstream attribution (praydog, joeyhodge, elliotttate, Indath).

Two scripts do all of the work:

| Script | Purpose |
| --- | --- |
| `tools/build-uevr-backend.ps1` | Configure + build `UEVRBackend.dll` (cmkr/CMake, VS toolchain) and stage the runtime files |
| `tools/install-uevr-mcp.ps1` | Install `uevr_mcp.dll` for the game, register the MCP server, write `.mcp.json` |

Both are Windows PowerShell 5.1 compatible (no `pwsh` required).

## 1. Prerequisites

* Visual Studio 2022 **or** 2026 with:
  * "Desktop development with C++" (MSVC x64 toolset)
  * "C++ CMake tools for Windows" (this provides `cmake.exe`; it does not have to be on `PATH`)
* Windows 10/11 SDK 10.0.22621 or newer (supplies `dxc.exe`/`fxc.exe` for the VR shaders)
* Network access on the *first* configure only - CMake FetchContent clones
  `openxr-sdk`, `DirectXTK(12)`, `asmjit`, `tracy`, `nlohmann/json`, `bddisasm`,
  `kananlib`, `sdkgenny` and `zydis`
* `dependencies/submodules/UESDK` checked out (Epic fork; already populated here)

```
git submodule update --init --recursive
```

## 2. Build the backend

```powershell
# From the repo root
.\tools\build-uevr-backend.ps1 -StageDir .\dist\uevr-jhsp
```

Defaults: `Release`, VS generator auto-detected, builds the `uevr` target,
log written to `build\build.log`.

Artefacts:

```
build\bin\uevr\UEVRBackend.dll          main payload (this is what MCP injects)
build\bin\vr-plugin-nullifier\UEVRPluginNullifier.dll
build\bin\LuaVR\LuaVR.dll               only if you build that target
build\bin\...\openxr_loader.dll / openvr_api.dll
dist\uevr-jhsp\                         staged copies of all of the above
```

Other useful invocations:

```powershell
# Debug symbols + faster incremental builds (what the VS "Open Folder" presets use)
.\tools\build-uevr-backend.ps1 -Configuration RelWithDebInfo -StageDir .\dist\uevr-jhsp

# Build the whole runtime set
.\tools\build-uevr-backend.ps1 -Targets uevr,LuaVR,vr-plugin-nullifier

# Same artefacts straight into an existing UEVR-MCP install
.\tools\build-uevr-backend.ps1 -McpBinDir C:\tools\UevrMcp\bin

# Nuke the tree and start over (re-clones deps)
.\tools\build-uevr-backend.ps1 -Clean
```

`cmkr` regeneration is skipped by default (`-DCMKR_SKIP_GENERATION=ON`) so the
checked-in `CMakeLists.txt` is used as-is and nothing is cloned from the cmkr
repo. Pass `-RegenerateCmake` after editing `cmake.toml`.

Equivalently, by hand:

```powershell
cmake -S . -B build -G "Visual Studio 17 2022" -A x64 `
      -DCMAKE_GENERATOR_INSTANCE="C:/Program Files/Microsoft Visual Studio/18/Community" `
      -DCMKR_SKIP_GENERATION=ON
cmake --build build --config Release --target uevr
```

## 3. Wire up the MCP server

```powershell
.\tools\install-uevr-mcp.ps1
```

What it does:

1. Copies `uevr_mcp.dll` from the newest UEVR-MCP install
   (`C:\tools\UevrMcp` or `%USERPROFILE%\Downloads\UevrMcp-v*`) into
   `%APPDATA%\UnrealVRMod\SilverPalaceClient-Win64-Shipping\plugins\`.
   UEVR loads every DLL from that folder at injection time.
2. Makes sure `openvr_api.dll` and `openxr_loader.dll` sit next to
   `UEVRBackend.dll` (UEVR delay-loads them from its own directory).
3. Adds/refreshes an MCP entry named `uevr-sp` in Cline's
   `cline_mcp_settings.json` (backup written next to it) with
   `UEVR_BACKEND_DLL` pointing at the backend built in step 2. The existing
   `uevr` entry is left untouched, so other games keep their backend.
4. Writes a workspace `.mcp.json` (both `mcpServers` and `servers` keys, so
   Claude Code and VS Code both pick it up).

Useful switches: `-GameExe <path>`, `-ServerName uevr-sp`, `-McpRoot <dir>`,
`-BackendDll <path>`, `-ResetProfile` (deletes the per-game UEVR profile first),
`-SkipCline` (only touch the game + `.mcp.json`), `-DumperMode`.

After running it, reload MCP servers in Cline (MCP Servers pane -> Restart).

## 4. Runtime flow

```powershell
# 1. Launch Silver Palace normally (launcher / Epic) and reach the main menu.
# 2. Inject the backend built from this fork and confirm both modules are loaded:
C:\tools\UevrMcp\bin\UevrMcpServer.exe attach "F:\SilverPalaceLauncherEpic\epic\Game\Silver Palace Epic\SilverPalace\Binaries\Win64\SilverPalaceClient-Win64-Shipping.exe"

# 3. Wait for the plugin's HTTP bridge (one engine tick must have run):
C:\tools\UevrMcp\bin\UevrMcpServer.exe wait-plugin 30000
```

The plugin then answers on `http://127.0.0.1:8899/api/status`, and the MCP tools
(`uevr_get_status`, `uevr_get_player`, `uevr_search_objects`, `uevr_summary`,
`uevr_lua_exec`, ...) work against the game. See the UEVR-MCP `AGENT.md` for the
full tool list.

`attach` is preferred over `setup-game` for launcher-driven titles: the launcher
stub spawns a child process and exits, which `setup-game` reports as
"game process exited before we could inject".

### Manual injection instead of the MCP injector

`UEVRInjector.exe` (from a normal UEVR release) loads `UEVRBackend.dll`,
`openvr_api.dll` and `openxr_loader.dll` from its **own** folder. To use it with
this fork, copy `dist\uevr-jhsp\*` over the files in your UEVR folder, keep
`UEVRInjector.exe`, then run the injector against
`SilverPalaceClient-Win64-Shipping.exe`. The per-game plugin folder is the same
either way, so `uevr_mcp.dll` still loads.

## 5. Caveats for this title

* **AntiCheatExpert (ACE).** `SilverPalace...\Binaries\Win64\AntiCheatExpert`
  ships with the client. ACE can block `CreateRemoteThread`/module injection or
  flag it as tampering. Try it offline / on a throwaway account; a protected
  online session is the wrong place to discover this.
* **Dumper mode is not implemented in this fork.** The UEVR-MCP installer writes
  a `dumper_mode` sentinel to skip VR render hooks; praydog/UEVR (and this fork)
  do not read it, so `-DumperMode` only keeps the MCP tooling from complaining.
  If you only need reflection data, inject normally and leave VR disabled in the
  UEVR menu, or use `dumper7.dll` from the UEVR-MCP bundle.
* **Backend/plugin pairing.** The MCP server injects whatever `UEVR_BACKEND_DLL`
  points at. If the game was previously modded with a released UEVR build, keep
  the two MCP entries (`uevr` vs `uevr-sp`) separate rather than editing one in
  place.
* Per-game UEVR state (config, log, plugins) lives in
  `%APPDATA%\UnrealVRMod\SilverPalaceClient-Win64-Shipping\`; the host log is
  `log.txt` there. Delete the folder (or use `-ResetProfile`) for a clean slate.

## 6. Troubleshooting

| Symptom | Check |
| --- | --- |
| Configure fails immediately | `build\build.log`; usually a missing MSVC toolset or no network for FetchContent |
| `dxc`/`fxc` not found during build | Windows SDK >= 10.0.22621 must be installed |
| `attach` succeeds but `wait-plugin` times out | `%APPDATA%\UnrealVRMod\<Game>\log.txt`; the plugin folder must contain `uevr_mcp.dll`; the engine tick hook needs the game to actually be running (past the anti-cheat/launcher boot) |
| Plugin loads, tools return no objects | Backend vs. engine version mismatch - rebuild this fork and re-run `install-uevr-mcp.ps1` so `UEVR_BACKEND_DLL` points at the fresh DLL |
| Cline does not see `uevr-sp` | Restart the MCP server from the MCP Servers pane, or reload the VS Code window |
