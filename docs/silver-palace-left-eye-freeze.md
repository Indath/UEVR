# Silver Palace — Frozen Left Eye During 2D UI / Cutscene Screens

Status: resolved (frozen-frame mirror + OpenXR left-view pose alignment for the right eye).
Last updated: 2026-12-23.

## Symptom

During certain full-screen 2D UI / cutscene screens in Silver Palace (character select, "ultimate animation"
screens, etc.):

- the UI is submitted as a floating OpenXR quad layer (visible in both eyes as expected);
- the **left eye** shows a static, head-locked image — the last normal stereo frame from before the screen opened;
- the **right eye** kept rendering the live, head-tracked game world (from the Native Stereo Fix right-eye capture target);
- when the UI/cutscene screen closed, normal stereo resumed on its own.

The mismatch was visually distracting: one frozen eye and one live eye. The game itself effectively pauses the
3D scene behind these screens; the intended look is a frozen background with the 2D UI on top.

## Root-cause findings (what the diagnostics proved)

All observations were made with GPU readback dumps of the two Native Stereo Fix sources every 2 s
(`%APPDATA%\UnrealVRMod\SilverPalaceClient-Win64-Shipping\eye_debug\left.raw` / `right.raw`)
and throttled transaction logging in `FFakeStereoRenderingHook.cpp` / `D3D12Component.cpp`.

1. **CPU-side pipeline is healthy.** The main family is selected every frame, the Native Stereo Fix state stays
   `active`, packets are published/consumed every frame, and the adopted scene target never changes
   (`match=true`, `live_tex == adopted_tex`).
2. **The left scene target is genuinely not being written.** Two dumps 3.2 s apart were byte-identical in the
   left eye's source (`6268x3134` / `5156x3050` / etc. engine target left half, 0.0 diff), while the right-eye
   capture source changed every frame. The frozen image is the last normal gameplay frame.
3. **The engine render target did not switch.** `FRenderTarget::get_render_target_texture()` (virtual), the raw
   `+0x08` field and the `+0x2e0` field all returned the same adopted wrapper before, during and after the menu.
4. **The engine renders only the last view-family submission of the frame in this state.** This was proven by
   several independent experiments:
   - Original two-call transaction (left -> viewport target, right -> capture): left frozen, right live.
   - Order swapped (right -> capture first, left -> viewport second): freeze moved to the capture/right eye;
     the viewport target updated. (Also broke the overall image while the probe was active.)
   - Single `BeginRenderingViewFamilies` call with a two-family array `[left family, right family]`: only the
     second family rendered (capture live, viewport target untouched).
   - A 20 ms sleep after the first call did not change anything, so this is not a simple render-thread backlog
     race; the first submission is discarded, not merely delayed.
   - Frame-count pre-decrement before the first call (`predec=true`) did not help either; the scene frame-counter
     field is not the gate.
5. **The engine does not render a 2-view family into the viewport target in this state.** With secondary view
   rects offset by one eye width (packed native stereo layout) and one unmodified two-view family call, neither
   half of the scene target was written (left frozen, right black). This is why the packed-native fallback was
   abandoned.
6. **The auxiliary UI family is separate.** A mono pass-0 `FSceneView` family (3840x2160 HDR/R16G16B16A16_FLOAT
   target, different constructor callsite and scene state) is constructed every frame while the menu/cutscene is
   open. It is not in the main `view_families` array (`families=1`, `tarray=true`); it is rendered through its own
   path. Its construction is a reliable signal for "we are in one of these frozen UI screens".
7. **The slight doubling in the mirrored image** was caused by submitting the left-eye-rendered frame into the
   right half while OpenXR still used the right eye's pose/FOV for the projection layer view (IPD-sized parallax
   mismatch). That is fixed by using the left view's pose/FOV for the right eye while the freeze mirror is active.

## What was tried and rejected

| Attempt | Result |
| --- | --- |
| Treat the auxiliary pass-0 family as the cause / suppress its metadata | It is unrelated to the main family; its construction is only used as the UI-screen signal. |
| Re-adopt the live `FSceneViewport` target every frame for Silver Palace | Target never changed; the probe crashed on a non-`FViewport` UI-family target until restricted. Reverted; per-frame revalidation was unnecessary overhead. |
| Divergence flag (`live_tex != adopted_tex`) to trigger fallback | Flag never fired (`match=true`), because the target pointer does not change. Kept only as an internal safety check. |
| Pre-decrement scene frame counter before the first call | No effect on the frozen left source. Removed. |
| Timing probes (3 ms, then 20 ms sleep after first call) | No effect. The first submission is discarded regardless of timing. Removed. |
| Swap render order (right/capture first, left/viewport second) | Freeze moved to the other eye and overall rendering broke; confirms "last submission wins" in this state. Reverted. |
| Single call with two cloned families `[left, right]` | Only the last family rendered. Also later produced a GPU crash/TDR while active at very high resolution; experiment removed completely. |
| Packed native stereo (secondary rect offset, one 2-view family call, D3D12 right eye from viewport right half) | Engine wrote nothing to the viewport target in this state (left frozen, right black). Reverted. |
| Two-call transaction with per-call immutable cloned families | Still only the last call took effect; caused jumpiness/lag. Removed completely. |
| Mirror the live right-eye capture into the left eye (`left_source_matches_adopted=false`) | Never triggered; the left source pointer stays valid, only its contents are stale. |

## Final implementation

### 1. Frozen-frame mirror (D3D12 pre-render)

- Hook (`FFakeStereoRenderingHook.cpp`):
  - `g_native_aux_scene_view_last_ns` is updated whenever a non-PRIMARY/SECONDARY `FSceneView` constructor is
    observed (the pass-0 auxiliary UI/cutscene family).
  - `silver_palace_aux_ui_family_active()` reports true for 500 ms after the last such observation.
  - Each published `NativeStereoFramePacket` carries `silver_aux_ui_family_active`, gated on:
    Silver Palace executable + Native Stereo Fix enabled + Use Same Stereo Pass enabled +
    `NativeStereoFixMirrorFrozenUI` enabled.
- Compose (`D3D12Component.cpp`, `pre_render`):
  - When `freeze_mirror` is active and the adopted left source matches, both destination eye regions copy the
    **left source's left half**: left eye at x=0 and right eye at x=left_width, from the same source box.
    `CommandContext::copy_region_stereo` deduplicates barriers when both copies share the same source resource.
  - The right-eye capture is ignored in that state. Both eyes show the same frozen frame behind the UI quad.
  - When the UI screen closes, the aux flag expires after 500 ms and the normal path resumes
    (left = engine viewport left half, right = capture target).
- The UI quad layer itself is untouched (still `XR_EYE_VISIBILITY_BOTH`).

### 2. Right-eye pose/FOV alignment (removes the slight doubled image)

- `OpenXR::mirror_right_view_to_left` (`OpenXR.hpp` / `OpenXR.cpp`).
- While freeze mirror is active, `D3D12Component.cpp` sets it before `xrEndFrame`; in the projection-layer view
  loop the right-eye `XrCompositionLayerProjectionView` copies the left view's `pose` and `fov`.
- Both eyes therefore present the same viewpoint for the duplicated frozen frame; the residual parallax/ghosting
  from using the right-eye pose with a left-eye image is gone. The flag is reset after submit.

### 3. Toggle

- UI: `Native Stereo Fix` section -> **"Mirror Frozen Frame During UI Screens (Silver Palace)"** (right below
  `Use Same Stereo Pass`).
- Config key: `NativeStereoFixMirrorFrozenUI` (default `true`).
- Only active when Native Stereo Fix and Use Same Stereo Pass are both enabled. Setting it off restores the
  previous behavior (left frozen, right live capture).

### 4. Cleanup / performance

The temporary diagnostic scaffolding was removed from the shipping build:

- removed the 2 s GPU readback eye dumps (`left.raw`/`right.raw`);
- removed the 3 s `publish` / `transaction` / `compose` diagnostic lines (including per-frame virtual/texture
  field probing and `fmt::format` family summaries);
- removed per-frame engine-owned target revalidation (restored the original early return once a target is
  adopted), and restored the original post-Draw/SceneViewExtension adoption calls;
- removed the unused packed/clone experiment code paths.

Only the frozen-frame mirror (gated on the 500 ms aux-family timestamp) and a throttled (10 s) info line remain.

## Files touched

- `src/mods/vr/FFakeStereoRenderingHook.cpp` / `.hpp` — aux UI family detection, packet flag, cleanup of probes.
- `src/mods/vr/D3D12Component.cpp` — frozen-frame mirror in `pre_render`, OpenXR submit flag, toggle gating/log.
- `src/mods/vr/d3d12/CommandContext.cpp` — `copy_region_stereo` supports a shared source resource (used by
  both the mirror and any future same-source copies).
- `src/mods/vr/runtimes/OpenXR.cpp` / `.hpp` — `mirror_right_view_to_left` projection view pose/FOV override.
- `src/mods/VR.cpp` / `VR.hpp` — `NativeStereoFixMirrorFrozenUI` toggle, UI, config serialization, diagnostics.

## Related issues investigated during this work

- **Cutscene camera-transition crash (`UECC-Windows-9052...`)** — CPU exception on the GameThread: `RIP=0`,
  null indirect call (`rcx=0x1ac8a2380`, `rdx=0`) at `SilverPalaceClient-Win64-Shipping.exe+0x3eb0535`, reached
  through the original `UGameViewportClient::Draw` call from UEVR's Draw hook. The UEVR log ends mid `publish`
  line on the render thread with Native Fix still `active`; no state/capture churn preceded it. The earlier
  5:44 crash (`FFakeStereoRenderingHook.cpp:21630`, `try_adopt` desc read on a UI-family target) was our own
  diagnostic bug and was fixed by restricting revalidation to the main viewport + guarded desc parsing.
- **GPU crash (`UECC-Windows-C5C6..._0001`)** — `CrashType=GPUCrash` / "GPU Crash dump Triggered" with an
  NV GPU dump, observed while the dual-family clone experiment was active at `6406x3790` total. The clone
  experiment has been removed; extreme HMD resolutions (`3203x3790` per eye and similar) are a known TDR/stutter
  risk on their own during camera pans. Prefer a sane per-eye resolution while testing.

## Diagnostics that were used (temporary, removed from the build)

- `eye_debug/left.raw` (`2*eye_width x height`, BGRA) and `eye_debug/right.raw` (capture) written every 2 s;
  diffed byte-wise and with `.tmp/diff_dumps.py`.
- `.tmp/raw_to_jpg.ps1` to convert raw BGRA (alpha forced to 0xFF) to JPEG for inspection.
- `.tmp/summarize_crashes.py`, `.tmp/scan_crash.py`, `.tmp/walk_stack.py`, `.tmp/map_old_symbols.py` for crash
  dump triage and old-build symbol recovery.
- `.tmp/parse_ue_dump.py` for UE minidump basic parsing.

## Pimax OpenXR timing observations (stutter / lag spikes)

While running on Pimax Crystal OpenXR (90 Hz), the log shows:

- `[OpenXR] Retiming xrEndFrame displayTime from pipelined X to current wait frame Y (delta=...)` every 2 s with
  deltas that are multiples of ~11.1 ms, commonly 11-66 ms (sometimes negative). Poses are located against the
  pipelined `pipeline_state.frame_state.predictedDisplayTime`, while `end_frame` retimes the submitted display
  time to `last_wait_display_time`; up to ~6 display periods of mismatch causes reprojection judder and the
  repeated log write every 2 s.
- Post-fix publish-serial rate at `2578x3050` per eye was roughly 45-56 fps while the display runs at 90 Hz,
  with `VR_UncapFramerate=true` and `OpenXR_ResolutionScale=0.598`; larger maps drop lower. Uneven render cadence
  against a 90 Hz compositor produces the "every few seconds" hitch pattern and makes the pose-prediction
  mismatch more visible.
- One `[OpenXR][stale-pose] suppressed repeated older-frame refresh skips ... pose_age_ms=72 threshold_ms=66`
  warning was seen on Pimax.

### Pose prediction optimization (implemented, general OpenXR)

`OpenXR::update_poses` previously located views against
`pipeline_state.frame_state.predictedDisplayTime + prediction_scale * period`, which can be many display periods
behind the current wait frame on Pimax (the `Retiming xrEndFrame` deltas, multiples of the 11.1 ms period). The
submit path already retimes to `last_wait_display_time`.

Change: when the frame is already synced (`frame_synced`), a wait completed recently (<= 250 ms), the current
wait frame display time is sane, and its distance from the pipelined display time is within 16 display periods,
`update_poses` now:

- copies the current wait `frame_state` and sets `predictedDisplayTime = last_wait_display_time`,
- stores that state back into the pipeline slot,
- uses `last_wait_display_time + prediction_scale * period` for `xrLocateViews`,
- skips the pre-emptive `+1 period` adjustment for that frame,
- logs `[OpenXR] Predicting poses against the current wait frame displayTime ... (delta=...)` every 10 s.

The `Retiming xrEndFrame` log was reduced from every 2 s to every 10 s. Everspace2 coherent submit is excluded.

Remaining Pimax suggestions (still user-side): try `VR_UncapFramerate=false` (or lower per-eye resolution /
resolution scale) so the game can hold a steady cadence near 90 Hz instead of 45-56 fps.

## Right-eye shadows / Lumen lighting darker in small rooms (resolved)

### Symptom

In small interior rooms and some darkened cutscene scenes the right eye was noticeably darker than the left:
lamps' light did not reach the floor/character properly in the right eye, and shadows around characters/edges
differed between eyes. Outside/bright maps looked almost identical, so it only became obvious where Lumen
indirect lighting dominated.

### Evidence gathered

- GPU readback of both sources in a dark room: left eye mean luminance `26.0` vs right `10.9` (95% dark pixels
  on the right vs 79% left). The right capture kept emissive fixtures but lost most indirect/local lighting.
- `swap_views=1` (right view rendered into the engine viewport target and left view into the capture target,
  keeping pass order) moved the dark image to the left eye -> the problem followed the **right `FSceneView`**,
  not the capture target or pass order.
- `swap_eye_order=1` broke the image with no lighting change; `no_decrement=1` (skip the scene frame-count
  decrement before the right pass) changed nothing.
- The two views already use **separate `FSceneViewState` instances** (`same=false`, `known=2`); forcing the
  right view onto the left state only made Native Stereo Fix reject the pair for sharing state.
- Ruled out individually with live cvar toggles and measurements: VSM on/off (`r.Shadow.Virtual.Enable`),
  VSM cache (`r.Shadow.Virtual.Cache`), contact shadows, AO/GTAO, Lumen GI/reflections, Lumen temporal filters,
  Lumen screen traces, Lumen hardware ray tracing, MegaLights, Cartoon offset/per-object/AverageMainLightShadow
  cvars, shadow batch spot lights/per-object projection, point-light whole-scene shadows, shadow resolution
  scale and denoiser. `r.ShadowQuality=0` removed the darkening (`ratio ~1.0`) and restoring `3` brought it
  back (`ratio ~0.4-0.6`) - confirming the shadowed/indirect lighting path was the difference.
- Toggling `r.Lumen.DiffuseIndirect.Allow` off/on temporarily cleared it, as did resetting other lighting
  cvars. This is the signature of a **Lumen rebuild**: it agrees again until the next incremental mismatch.
- `r.HorizontalProjectionOverride=Canted` (ported from Remleo/UEVR `82fa0311`, kept as an option) did **not**
  fix this particular per-eye darkness, though it remains available for other titles that shade differently
  from asymmetric eye projections.

### Root cause

Each eye's `FSceneViewState` owns its own `FPersistentGlobalDistanceFieldData` (the engine's `ShareOrigin`
would have shared it, but `ULocalPlayer` allocates one state per eye without it). The global distance field is
updated incrementally from the scene's list of modified primitives, and the engine **resets that list after
every view family**. Native Stereo Fix renders each eye as a separate view family, so the eye rendered second
(the right eye) never hears about scene changes; its distance field goes stale and Lumen's lighting/shadowing
differs between the eyes until a full rebuild (save load or Lumen cvar reset).

Note: UE 5.4.0/5.4.1 also shipped an engine VR shadow bug (`ShadowProjectionPixelShader.usf` using
`MobileMultiviewShadowTransform` whenever `INSTANCED_STEREO` is enabled without the `SHADING_PATH_MOBILE`
guard, fixed in 5.4.2/5.4.3). Silver Palace is UE 5.4.1, but that shader path was not what made our right-eye
GI differ in this two-pass setup; the per-eye distance field was.

### Fix

Ported Remleo/UEVR's **Share Distance Field Between Eyes** (`Remleo/UEVR` commit `28a6d325`):
`src/mods/vr/SharedDistanceField.cpp/.hpp` + CMake entry + UI toggle in `Native Stereo Fix`
(`VR_NativeStereoFixShareDistanceField`, default off; enabled in the Silver Palace profile config).

- On `FSceneView` construction (eye 0/1) it records each eye's view state and discovers the offset of
  `FSceneView::State` by scanning the constructed view for its passed view state.
- On `PreRenderViewFamily_RenderThread`, before the family renders, it repoints the right eye's
  `FSceneViewState::GlobalDistanceFieldData` ref-counted pointer to the left eye's field (AddRef/Release
  balanced; the right field is kept referenced and restored when disabled). The renderer then updates one
  field per frame and both views read it.
- Nothing is hard-coded: the field offset is derived from the code that writes the view-state vtable's
  `ShareOrigin` branch (inline AddRef path for 5.5, `TRefCountPtr::operator=` path for 5.4); it is only used if
  both states hold a live ref-counted object of the same class at exactly one candidate offset. Otherwise it
  logs and touches nothing.
- Verified in the dark room: log lines
  `[SharedDistanceField] FSceneView::State at ...`, `FSceneViewState::GlobalDistanceFieldData at ...`,
  `Right eye's view state ... now uses the left eye's distance field ...`; shadows and lighting match in both
  eyes (left/right brightness ratio ~1.0), user-confirmed fixed.

All temporary shadow/diagnostic probes (live flag file parsing, reset-Lumen auto-toggle, trigger-based GPU eye
dumps, scene-state/ctor-relabel live experiments, packed-right-half/decrement probes) were removed before the
release build so they consume no CPU/GPU/disk time in normal play.

## Test status

- Worked with the user: in the problematic UI/cutscene screens both eyes show the same static frame with the
  UI quad on top; normal stereo resumes when the screen closes.
- Toggle is visible under Native Stereo Fix and defaults on.
- Right-eye shadows/Lumen lighting now match the left eye in small dark rooms with
  `VR_NativeStereoFixShareDistanceField=true`.
- The cutscene camera-pan CPU crash remains a separate game-thread issue that was not reproduced after the
  diagnostic/probe builds were removed; the GPU TDR was tied to the removed clone experiment / very high
  resolution.

