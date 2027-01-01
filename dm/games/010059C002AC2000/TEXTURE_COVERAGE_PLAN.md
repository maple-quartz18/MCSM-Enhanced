# Extend direct GPU uploads to gameplay textures

Use the verified Season One Mac build `c030115577de4703e8bdcf85eccf440f`.
The first milestone is one new texture first consumed by an actual gameplay
draw, read from a local archive, and verified end to end. Start with a
payload that fits an existing decoder and upload layout. Changes to the
adapter should follow the layout and ownership evidence for that candidate.

## Current TODO

- [x] Add a shared host-relative clock to episode archive opens, camera
  events, and BC1/BC3 subresource writes. Install the trace-enabled host
  in the enhanced Mac app.
- [x] Review the WWDC26 StateReporting workflow and confirm the local
  Objective-C SDK headers and `metalperftrace` options.
- [x] Identify the first-season guest scene lifecycle and instrument it.
  In build `c030115577de4703e8bdcf85eccf440f`, `Scene::_InitializeEnd`
  inserts the object into the active list and reaches `main+0x1896a0`.
  `Scene::Shutdown` clears the active byte at `main+0x186fe4`.
  Both sites hold the object in x19. `Scene::GetName` returns the string
  at object offset 0xe0, and `Scene::IsActiveScene` uses that same name
  for identity. The diagnostics require matching instructions.
- [x] Verify the guest lifecycle in Episode 5 on the enhanced Mac app.
  With an isolated save and the DM_CTL virtual controller, Continue
  registered `adv_jungleFortressNight.scene` at frame 2644. Camera cuts
  at 3148, 3364, and 3866 did not register or deactivate that scene.
  Returning to the main menu deactivated it at 4920; Continue
  registered the same name at 6250. The log also records independent
  `logic.scene` and `ui_*.scene` lifecycles. The run initialized
  2560×1440 Temporal and presented Apple-generated frames.
- [x] Connect native StateReporting for the verified Episode 5 scene in
  the Mac game host. Report the scene and confirmed episode in independent
  domains for the verified interval, with explicit exit labels so the
  system trace can close each interval on deactivation.
  A nonblocking pipe forwards the guest probe event to the main queue.
  A virtual-controller replay with an isolated save reported the native
  scene interval from 11:49:42.342Z to 11:50:12.839Z (30.496 s).
  `metalperftrace` returned the scene ID, 100% overlap with Episode 5,
  and per-layer metrics scoped to the selected scene. The replay's
  frame-2237 camera cut did not create another transition.
- [x] Extend reporting to another verified scene and to effective
  graphics modes. The Episode 1 restart reached
  `adv_forestTreehouse.scene` at frame 12845. The system trace reports
  Forest Treehouse and Episode 1 separately from the Episode 5 interval.
  The graphics domain samples actual present submissions and reports a
  stable mode after two matching one-second observations. The trace
  confirmed standard presentation and 1440p Temporal. The covered-window
  display-link fallback prevented observation of the Apple-interpolated
  graphics state during these runs.
- [x] Validate state boundaries in the system trace from an enhanced-app
  virtual-controller run. `metalperftrace` lists the two scene states,
  the independent progress state, and the effective graphics domain.
- [x] Exercise both installed Metal 4 launcher entries with the shared
  LauncherModel and an isolated preferences suite. Separate processes
  saved and reopened each of the four backend combinations. Both choices
  resolve independently, and resetting them yields classic/classic.
- [x] Verify Apple interpolation and 1440p Temporal during Episode 5
  gameplay on the visible 120 Hz display. The system trace recorded the
  interpolated graphics state after Jungle Fortress at Night loaded.
  A separate 14-second gameplay sample averaged 115.8 FPS on the
  3840×2160 presentation layer and recorded 817 Temporal scaling and
  814 frame interpolation operations.
- [ ] Visually confirm both launcher switches and the state labels in the
  Metal Performance HUD and Instruments. The native UI connection failed
  to start, so the system trace was inspected with `metalperftrace`.
- [x] Confirm one new gameplay texture using a captured draw.
  `obj_torchesJungleFortressNight_000.d3dtx` matched NVN serial 1019 in
  the first Episode 5 run and 1024 after an isolated-save replay. In
  `adv_jungleFortressNight.scene`, frame 2319 pass 24624 bound serial
  1024 to fragment register 3 of shader `eae78d6db135924e_b` and drew
  288 indexed elements into a 1280×720 color target. Later draws still
  used that binding. GPU mip 0 matched all 4368 bytes at logical
  [255277366, 255281734) of `MCSM_nx_Minecraft105_txmesh.ttarch2`
  (ZCTT page 3895). See [the verified mip metadata](research/episode5-torch-mip-evidence.json).
  The captured draw is the first observed in the pass-dump window.
- [x] Verify the torch's GPU upload, then extend the same path to two
  single-level BC1 bush textures. The first live test uploaded the torch
  from a cached GPU-decoded page and matched all 4368 bytes on readback.
  The expanded run matched all 11352 bytes across torch and bushes,
  using serials 1022, 974, and 973. Frame 2263 pass 23156 referenced
  all three. Standalone Metal validation also checked the missing-page,
  changed-data, shape-mismatch, and forced-failure rejections.
  See [foliage metadata](research/episode5-foliage-mip-evidence.json).
- [x] Run a paired timing comparison for the Episode 5 cohort. Two fresh
  processes used copies of the same save, the same signed host and
  graphics settings, and `DM_MCSM_DIRECT_GPU=0` then `=1`. The chapter
  selection close to the first in-scene camera cut took 23.051 s and
  23.492 s. Scene registration to the same marker took 22.013 s and
  22.239 s. The path hit zero and three times respectively. These are
  fixed-order, single-pair observations, with no demonstrated speedup.
  The system trace had no usable presented-frame statistics for the
  selected scene intervals, so these timings use the local events.
- [x] Verify a second playable route before extending beyond the
  single-level BC1 cohort. Restart Episode 1 on the isolated copy,
  reach the Forest Treehouse dialogue, and capture its scene and draws.
  This is a route and scene-state check. The Episode 5 cohort remains
  the scope of the new texture upload path.

### Automated capture report

- [x] Correlate scene lifecycle, texture writes, fragment references in
  passes with a draw, direct GPU staging, and padded Metal readbacks.
  [The report tool](../../../scripts/mcsm_texture_report.py) consumes one
  run at a time and can verify the supplied manifest against the local
  RomFS. Its Episode 5 replay report matched nine manifest entries and
  corroborated all three production GPU uploads with draw references and
  byte-matched readback digests. Staging events with no corresponding
  write hash are counted separately.

### Stage timing for the next paired run

- [x] Add opt-in `DM_MCSM_TEXTURE_TIMING=1` for known compressed pages
  and single-level BC1 upload candidates. The report groups samples by
  outcome, with stage median and maximum in nanoseconds. It lists
  repeated decoder attempts by manifest page index. GPU duration and
  host wait have different meanings and may overlap.
- [ ] Take paired gameplay samples with timing enabled in both runs
  and keep the capture settings identical. Compare the same scene
  interval and inspect outcomes separately. Page attempts do not
  measure physical I/O, and Metal upload enqueue time does not measure
  GPU blit completion.

### Metal 4 compute backends

- [x] Implement independent opt-in Metal 4 submission for single-level
  BC1 gather and known-page plus container-batch DEFLATE. C dispatch
  records carry GPU addresses and grid sizes. The Objective-C encoder
  owns residency and keeps the reusable allocator and parameters
  reserved until completion. Classic Metal remains the default.
- [x] Compare classic and Metal 4 offline. Six BC1 candidates matched
  byte for byte under both. The installed torch layout, two five-mip
  chains, and the 17-page container transfer passed with the new
  decoder. Missing pages, stale entries, forced failure, and retry
  remain covered.
- [x] Replay Episode 5 with both Metal 4 backends enabled. The first run
  sent the torch to the ordinary upload while DEFLATE occupied the sole
  slot. A dedicated gather slot and three decoder slots resolved that
  contention in the replay. The torch and both bushes used Metal 4
  gather, appeared in draw references, and matched all 11352 bytes
  on GPU readback. Keep the two backends opt-in for paired measurement.
- [x] Sample all four backend combinations on the same Episode 5 route.
  Each fresh process used the same signed host, isolated save copy, and
  timing switches. Run order was classic/classic, Metal 4/Metal 4,
  Metal 4/classic, and classic/Metal 4. The menu exit to first
  in-scene camera cut measured 23.505, 23.404, 23.484, and 23.483 s.
  Each interval had 24 successful known-page calls and nine successful
  gathers for 325720 bytes, with no recorded fallback in that cohort.
  The display was asleep, so presented-frame metrics were excluded.
  There is one observation per combination, with caches left in place.
- [x] Prototype the event-gated gather-to-upload handoff on the
  verified torch. The compute completion verifies the staging buffer or
  populates it from the retained snapshot before signaling the event.
  The NVN upload batch waits on the queue. Metal API Validation
  confirmed that withholding the event blocked the consumer and that
  both normal and CPU-recovery readbacks matched. Two isolated-save
  gameplay runs also used the gated NVN batch: natural GPU verification
  and forced CPU snapshot recovery both uploaded serial 1022, appeared
  in fragment draw references, and matched the archive's 4368 bytes on
  readback. Neither gather recorded a submission-thread wait.
- [ ] Compare asynchronous and synchronous staging in paired gameplay
  before broadening the opt-in prototype beyond the verified torch.
  Guest-visible operations retain their existing waits.

### Next Episode 5 cohort

- [x] Shortlist six single-level BC1 textures from two captured runs of
  `adv_jungleFortressNight.scene`. Each candidate has fragment-stage
  usage in passes that issued draws, and an exact upload digest match
  against decoded bytes from the mounted Episode 5 archive. The
  [candidate metadata](research/episode5-next-bc1-candidates.json) records
  serials, frame and pass, archive offsets, and compressed page ranges.
- [x] Validate the cross-page gather and fallback offline with Metal API
  Validation. Six GPU uploads matched 314368 decoded bytes across ten
  physical pages. Tree B copied 1084 bytes from its first page. Ravine
  wall A included a complete middle page. Removing each required page
  rejected the gather and the reference buffer-to-texture fallback
  matched readback. An incorrect replacement page, changed input, and
  forced failure also rejected the gather. Republishing the correct page
  restored the path. A batch decoded shared page 4030 once, uploaded
  tree G first, and then uploaded tree H successfully.
- [x] Validate and promote the six Episode 5 textures. An isolated-save
  replay entered Jungle Fortress at Night and uploaded all six through
  Metal 4 gather without a candidate fallback. Frame 2306 pass 24399
  referenced all six. The GPU readbacks matched 314368 bytes from the
  mounted archive. Promote the exact manifest compiled into the tested host.

## 1. Capture a gameplay route and select one candidate

Use the enhanced Mac app for player-led discovery with MetalFX Temporal
and Apple interpolation selected. Enable `DM_MCSM_TEXTURE_TRACE=1`
before launch and use the normal play session to find a candidate. Note the
episode and loading boundary alongside the texture log. Use the shared
host-relative nanosecond clock on `MCSM scene trace` and `MCSM subresource`
lines to locate candidate windows. An episode archive open is a loading
hint, and a camera cut or resume is a render event. Confirm a semantic
scene ID from the guest's scene lifecycle before labeling any of them as
scene entry. Use an isolated
save for instrumented replays, draw confirmation and controlled comparisons.

- For discovery, continue from the player’s current save and capture a
  loading boundary into a playable area. Use the current Episode 5 progress
  if it can reach a new playable area. The two
  Look interactions and one visible scene change already tested in the
  temple are useful resident-resource controls. If no new texture is
  submitted, use another repeatable playable loading boundary or an
  available Episode 8 checkpoint. Keep the first successful route for an
  isolated-save replay.
- Capture a before and after frame, the accepted action, and the first
  draws in the new playable scene. Mark the phase as episode loading or
  already in play. Textures prepared during episode loading qualify if an
  actual gameplay draw consumes them. Keep title, pause-menu and UI-only
  textures out of this candidate list.
- Use `DM_MCSM_INTERRUPT_PHASE=scene-observe` and arm the scoped task
  trace before the boundary with `mcsm-menu-arm`. The existing
  `DM_MCSM_TEXTURE_TRACE=1` path provides subresource digests and upload
  evidence. If the trace budget or call-site coverage is insufficient,
  narrow the probe to the relevant texture submission and write sites.
  Trace a draw binding or capture the pass to establish actual scene use.
- Prefer an eligible 2D full-subresource BC3 upload or a BC1 chain that
  matches the existing proven layout. Order candidates by useful uploaded
  bytes, covered loading time, frequency and repeatability. Back the
  selection with the live texture serial, draw, shape, format, mip, layer,
  archive identity, logical range and observed job or callback association.
  If the route produces no such candidate, record the observation and
  change the gameplay route before editing the allowlist.

### StateReporting and performance traces

Follow the workflow in [Find and fix performance issues in your Metal
games](https://developer.apple.com/videos/play/wwdc2026/388/) and the
[StateReporting setup guide](https://developer.apple.com/documentation/StateReporting/getting-started-with-statereporting).
The installed macOS 27 SDK exposes the Objective-C reporter, and the local
`metalperftrace overview` supports transitions, aggregation, and JSON.

- Define independent domains under `org.nxnative.mcsm`. Use `progress`
  for confirmed episode and checkpoint changes, `scene` for the verified
  guest scene lifecycle, and `graphics` for effective Temporal output and
  interpolation configuration. Keep one active state per domain. Clear a
  domain when its state ends and there is no known successor.
- Use stable metadata for bounded identifiers such as episode, checkpoint,
  scene, and output-size mode. Use volatile metadata for occasional changes
  within an active state. Report transitions at gameplay-action cadence
  and deduplicate repeated notifications. Keep texture serials, hashes,
  frame-by-frame rendering activity, and camera cuts in the local event log.
- Emit state changes from the host process that owns the Metal layer. Use the
  same verified transition for StateReporting and the local event log, with
  the host-relative time and game frame for texture correlation. Identify
  scene entry from the active guest scene, then verify first use from a
  draw binding. Archive prefetch and texture upload are earlier evidence.
- First validate labels and metadata in the Metal Performance HUD. Use
  Instruments Game Performance Overview for live recording or
  `metalperftrace collect <directory> --last <duration>` after a normal
  session. Open the trace in Instruments and align the StateReporting
  tracks under Points of Interest with per-layer frame and GPU times.
- Check the transition list with `metalperftrace overview <trace>
  --include-state-transitions`. Add `--json` when processing the report
  programmatically. Use `--aggregate --domain org.nxnative.mcsm.scene`
  to compare scene intervals, or aggregate the graphics domain when
  comparing output modes. Select the game host and its display layer.
  Use Metal System Trace or an Xcode GPU capture to investigate the
  specific interval after identifying the regression.
- Accept the first instrumented replay when a real scene transition
  appears at the same boundary in the local log and the system trace and
  a subsequent draw binds the candidate texture. Check that a reload
  re-enters the same scene identity and that a camera-only cut does not
  change it. MetricKit is the release-stage source for per-state metrics
  and diagnostics. Local texture validation uses the playable-session trace.

## 2. Prove the archive correspondence

- Build a metadata catalog from the exact mounted local RomFS with
  [the catalog tool](../../../scripts/mcsm_resource_catalog.py). Use the
  resource name or symbol and the live subresource to narrow the result.
  Validate the resolved archive, physical compressed ranges and page
  boundaries. Read and inflate the pages independently on CPU and compare
  the tight block rows with live NVN evidence for each covered mip and layer.
  Record ambiguity when two records match the same hash and use the actual
  read's archive and logical offset to disambiguate.
- Run the route again in a fresh process. Confirm the same archive range
  and payload despite new job addresses or texture serials. Use
  [the manifest generator](../../../scripts/mcsm_texture_manifest.py)
  to emit local metadata and hashes. Keep raw readbacks and game data local.

## 3. Add the narrow GPU handoff

- First check whether the candidate already benefits from the shared-page
  gather. Choose it when the first upload receives the verified bytes from
  that path. Use the direct asynchronous adapter when the original read
  and lock can satisfy its checks and the change removes a measured copy
  or duplicate decode. The current BC3 direct lookup recognizes the boot
  archive, so a gameplay archive may need an explicit archive-aware
  matcher. Preserve the existing build and mounted-file checks.
- Keep the guest container and callback ownership, CPU-visible NVN pool
  contents, exact request and texture identity, and upload staging retained
  through GPU completion. A descriptor or range mismatch, short read,
  rejected decode, or unavailable slot should keep the existing safe
  recovery behavior. Add focused host coverage for any new layout or
  ownership boundary.

## 4. Verify correctness and measure the candidate

Run the same save and route under the verified GPU path,
`DM_MCSM_DIRECT_GPU=0`, and the forced-fallback diagnostic when applicable.
Use `DM_CTL texraw` on the live Metal texture and compare every affected
mip and layer byte for byte with the independent archive decode. Confirm
that a gameplay draw uses the texture, that callback and cleanup order
match the applicable baseline, and that a reload binds the new texture
serial correctly. Keep the existing boot and chapter paths in the
regression checks. The [normal return baseline](CANCELLATION_PLAN.md)
provides the existing lifecycle control.

Use comparable named scene-ready markers in alternating paired runs with
the same build, save, display settings and cache conditions. Record
compressed archive bytes, duplicate reads or decodes, worker decode and
validation time, upload time, staging high-water mark, and the time to a
common playable frame. Separate trace-enabled correctness captures from
the timing runs. Report an inconclusive performance difference when it
falls within run-to-run variation.

## 5. Scale within the verified layout

Once the first candidate passes, add a small cohort of similar textures
from the same route. Check partial versus full subresources, shared
boundary pages, archive identity, slot pressure, and new versus reused
NVN objects. Expand to a second gameplay route only after the cohort
passes the same byte, ownership and fallback checks. Review incompatible
formats or upload layouts as separate changes.

The first deliverable is a replayable route, one new draw-verified texture,
its metadata, and a compact correctness and timing comparison.
The current status is planned.
