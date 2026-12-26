# Credits & Attribution

This repository is an unofficial community fork. It keeps the original upstream license file
(`LICENSE`) verbatim and does not grant any rights beyond the upstream terms.

## Upstream originator — UEVR

- **praydog** — original author and maintainer of **UEVR** (Universal Unreal Engine VR Mod)
  - https://github.com/praydog/UEVR
  - Copyright (c) 2022-2025 praydog. All rights reserved.
  - The `LICENSE` file in this repository is the upstream license, unchanged.

## Base fork — UE57 performance branch

- **joeyhodge** — UEVR performance/UE5.7 fork that this repository is based on
  - https://github.com/joeyhodge/UEVR (branch `ue57performance`)
  - UESDK fork used by the build: https://github.com/joeyhodge/UESDK (branch `ue57performance`)

## This fork — Silver Palace / SHf support

- **Indath** — maintainer of this fork
  - https://github.com/Indath
  - Fork: https://github.com/Indath/UEVR (branch `ue57performance`)
  - Silver Palace (`SilverPalaceClient-Win64-Shipping`) compatibility fixes, the Native Stereo Fix
    frozen-frame mirror for 2D UI screens, the OpenXR pose-prediction display-time alignment, the right-eye
    shadow/Lumen distance-field fix integration, build helper scripts, and the diagnostic write-up in
    `docs/silver-palace-left-eye-freeze.md`.

## Ported fixes from Remleo/UEVR

- **Remleo** — [Remleo/UEVR](https://github.com/Remleo/UEVR)
  - **Share Distance Field Between Eyes** (`VR_NativeStereoFixShareDistanceField`), commit `28a6d325`:
    fixes Lumen lighting/shadows differing between eyes when each eye renders as a separate view family
    (the right eye's persistent global distance field never heard about scene changes). Ported with CMake
    integration, the UI toggle, and the Silver Palace profile default enabled.
  - **Canted horizontal projection** (`Horizontal Projection: Canted`), commit `82fa0311` and follow-up:
    yaws each eye onto the middle of its own field with a symmetric projection to avoid asymmetric-projection
    shading differences on some titles. Kept as an available projection option (not needed for the Silver
    Palace shadow fix).

## UEVR-MCP integration

- **elliotttate** — author of **UEVR-MCP** (runtime MCP server + `uevr_mcp.dll` plugin)
  - https://github.com/elliotttate/uevr-mcp
  - Used by the optional tooling in `tools/install-uevr-mcp.ps1` and documented in
    `docs/silver-palace-mcp.md`.
  - `uevr_mcp.dll`, `UevrMcpServer.exe` and the UEVR-MCP sources are **not** part of this repository;
    they are installed separately from the UEVR-MCP release and remain under that project's terms.

## Other upstream components

- Unreal Engine SDK helpers and discovery code from the UEVR/UESDK projects
- ImGui (https://github.com/ocornut/imgui)
- GLM (https://github.com/g-truc/glm)
- spdlog / praydog's spdlog-uevr fork (https://github.com/praydog/spdlog-uevr)
- Flat2VR community and UEVR contributors

## Submodule patch

This fork depends on two small UESDK changes for Silver Palace (executable `MEM_MAPPED` pages and
`FSceneViewInitOptions` stereo-pass offset discovery). They are carried as
`patches/uesdk-silver-palace.patch`; apply it inside `dependencies/submodules/UESDK` when building
from a fresh clone:

```powershell
git -C dependencies/submodules/UESDK apply ..\..\..\patches\uesdk-silver-palace.patch
```

The changes are not pushed to the upstream `joeyhodge/UESDK` submodule repository.
