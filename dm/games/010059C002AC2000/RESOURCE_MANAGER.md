# MCSM resource manager: observed interfaces and local catalog

This work is scoped to main build `c030115577de4703e8bdcf85eccf440f`. The local Telltale-Editor implementation is a research reference, not the original game's source. The game exports identify these functions:

| main offset | Symbol | Role supported by name / observation |
| --- | --- | --- |
| `0x8b720c` | `ResourceFramer::Initialize` | Resource-system initialization; symbol only |
| `0x8c091c` | `TTArchive2::Activate` | Archive activation entry; return and success not observed |
| `0x8c19d0` | `TTArchive2::Deactivate` | Archive deactivation entry; return and success not observed |
| `0x8c15cc` | `TTArchive2::OpenResource` | Live resource open by `Symbol`; x0 archive object, x1 pointer to symbol |
| `0x138ca0` | `DataStreamContainer::Read` | Container reads; observed |
| `0x341030` | `JobIO::AsyncDecompress` | Asynchronous decompression scheduling; symbol only |
| `0x33ff3c` | `DecompressJob::PerformOperation` | Decompression job; observed |
| `0x8bdcd0` | `ResourceBundle::_OnAsyncCopyCompleteCallback` | Copy completion callback; symbol only |
| `0x8be144` | `ResourceBundle::_OnAsyncReadCompleteCallback` | Read completion callback; symbol only |

`scripts/mcsm_resource_catalog.py` builds a read-only SQLite index of resource names, symbols, logical ranges, and compressed-page physical ranges from the user's local DMROMFS1 image. It handles `NCTT`/`ZCTT` and `4ATT` only, rejects unsupported containers, and does not export payloads. Build uses a temporary file and atomic replacement; queries check image size, mtime and index digest and require a rebuild after a detected change. This is an on-disk catalog, not a live manager or proof that a resource is loaded.

Example commands from the repository root:

```sh
: "${MCSM_WORK:?Set MCSM_WORK to a local working directory}"
python3 scripts/mcsm_resource_catalog.py build \
  --image "$HOME/Applications/MCSM Metal IO Test.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img" \
  --output "$MCSM_WORK/resource-catalog.sqlite"

python3 scripts/mcsm_resource_catalog.py find \
  --catalog "$MCSM_WORK/resource-catalog.sqlite" \
  ui_boot_skydomeDayBlue.d3dtx

python3 scripts/mcsm_resource_catalog.py symbol \
  --catalog "$MCSM_WORK/resource-catalog.sqlite" \
  cd36bf9387ec9e1b
```

`DM_MCSM_RESOURCE_TRACE=1` enables bounded, build- and instruction-verified entry probes for `TTArchive2::OpenResource`, `Activate`, `Deactivate`, `DataStreamContainer::Read` and `DecompressJob::PerformOperation`. The default cap is 500 events **per probe**; `DM_PROBE_LIMIT` overrides it. This is diagnostics and can affect timing. It does not change resource priority, cancellation, loading, or ownership. Decode a captured host log with `trace` and `lifecycle` subcommands; duplicate symbols produce multiple candidates rather than a guessed binding. Activation/deactivation records are function entries, not successful transitions. In the captured sample repeated activation entries exceeded the cap, so lifetime and deactivation conclusions are not established.

On the local image, 84 archives / 184,092 resources / 88,397 compressed-page entries indexed without skips. An isolated-save boot produced 478 observed archive-open entries, all associated with catalog names; 22 had multiple candidates. The target `ui_boot_skydomeDayBlue.d3dtx` was observed at open event 407; its archive, logical range and 17 compressed chunks agree with the previous byte-verified texture capture. These figures are one bounded boot sample, not a complete inventory of runtime behavior.

The current [texture transfer](../../gfx/tex/DEFLATE_GPU.md) uses one compressed file job per eligible request and preserves the container handle and texture callback. The separate page-job observations below describe the original route and still apply to ordinary page loads.

## Read / decompress job correlation

Resource tracing also covers `JobIO::AsyncRead` (`0x340c94`), the read job's result-handle store (`0x340ce4`), `JobIO::AsyncDecompress` (`0x341030`), its job/handle store (`0x3411a4`), `JobScheduler::_Signal` (`0x345bec`), `_AsyncCancel` (`0x345b94`), and the ResourceBundle read callback and destruction entries. Instructions at each probe are checked against the known build; the signal probe filters to previously observed decompression job pointers and is still bounded. A signal entry is not proof of a successful result, and events may be missed before a pointer is registered or after the per-point limit.

Use `scripts/mcsm_resource_catalog.py jobs --log <host.log> --output <jobs.jsonl>` to preserve read, submission, and execution candidates. With `DM_MCSM_GPU_INFLATE_TRACE=1` enabled alongside resource tracing, `gpu-pages --log <host.log> --jobs <jobs.jsonl> --output <pages.jsonl>` adds verified page IDs and the latest preceding same-thread worker candidate. Matching uses handle-slot, observed predecessor job pointer, job address, thread and bounded time; it does not eliminate pointer reuse, nested execution, or missing samples.

The isolated-save `resource-jobs6-host.log` sample recorded 468 read submissions, 435 decompression submissions and 435 execution entries. Each decompression submission had both a read and execution candidate, but 126 had multiple candidates. All 17 GPU pages had worker, submission and scheduler-signal candidates; three had multiple submission candidates and four had multiple signal candidates. The sample did not record a ResourceBundle read-completion callback, cancellation entry or ResourceBundle destruction entry; this is not proof they never happen. The resource-name lookup for a page job, completion result, ownership release, and scene-transition lifetime remain open.

The TelltaleToolLib `T3Texture` research structure includes a `StreamHeader` and `RegionStreamHeader` with face, mip, count, size, pitch and slice pitch. These are helpful hints for future texture support but do not prove the live MCSM object layout. Do not infer a texture's format or GPU-upload range from archive file size alone.

## Result and output-buffer lifetime evidence

The resource trace additionally records `DecompressJob::PerformOperation` immediately after the result store (`main+0x340060`): `x19` is the job pointer, `x22` holds the stored result, and `[x19+0x10]` contains the same 32-bit result. `_Signal` entry records that result field; complete and deleting destructor entries record the allocator and output pointers at `job+0x80` and `job+0x88`. `_ReleaseJob` is filtered to previously observed job addresses, but no entry was captured in the sample; it may be inlined or otherwise outside the observed path.

The `job-results` subcommand correlates GPU pages, job result stores, signal entries, and destructor entries. It ends a candidate generation at the next *observed* execution using the same job address, but unobserved reuse and nesting remain possible. Destructor entry is not destructor completion or proof that output memory was freed.

In the isolated-save normal `resource-state-final-host.log` sample, all 17 target pages had result-store and signal candidates with stored result 0. Fifteen had a later deleting-destructor entry with `job+0x88` matching the GPU page's guest output and `job+0x80` equal to zero. Static disassembly shows the allocator-mediated release branch checks `job+0x80`; a zero value at entry is consistent with that branch being skipped, but does not establish the lifetime of the underlying output buffer. The two boundary pages had no destructor entry in this bounded capture.

A separate test-only build forced the known page 44's wrapper to return failure. Its candidate job stored result 2 and `_Signal` observed result 2. The isolated game later exited on `SIGTRAP`; the exact trap cause has not been established. No fault injection is compiled into the normal app build. This establishes the observed success/failure distinction only for the tested path; other JobResult meanings, cancel ordering, and scene-transition resource ownership remain unverified. The production GPU error path must continue to try the CPU decoder rather than directly inject a failed page.

## Cache reuse and GPU ownership boundary

The previously unobserved boundary pages were traced through a title-to-menu transition. For both blocks 44 and 60, the deleting destructor's output pointer and non-null allocator led to `DataStreamContainerCache::InternalFree` (`main+0x1396f8`); the output addresses fell inside the recorded cache allocation. The call returned, and `InternalAllocate` (`main+0x1396e8` return point) subsequently returned the same respective addresses approximately 3.8 ms and 4.5 ms later. This is direct evidence of cache reuse in that capture, not an OS-level deallocation. Addresses are process-local and must not be used as permanent resource identities.

For the target texture's linear guest source, a separate isolated-save boot observed `PlatformHeap::Free` followed by the `Heap::Free` call and its return for the exact source pointer before the corresponding GPU staging-to-texture upload was encoded. The resulting texture readback matched the baseline 1,048,576 bytes. This verifies that this GPU upload does not depend on the guest source allocation remaining alive after capture. `owner-reuse --cache-log <log> --heap-log <log> --output <json>` performs the address/thread/order correlation; it is specific to the verified target texture and its known page offset.

The host cache owns its Metal page buffers independently, copies the guest texture source into its own snapshot, verifies current NVN pool content before choosing the staged GPU result, and retains GPU staging through the Metal 4 upload-completion feedback. A GPU regression test frees the original CPU source allocations, clears the page cache from another thread after strong references are captured but before gather submission, then verifies GPU gather and Metal 4 BC3 upload/readback; missing and changed pages fall back. This models cache invalidation, not an actual in-game cancellation.

An isolated-save capture also transitioned title → menu → episode 5 → menu and observed 37 `TTArchive2::Deactivate` entries. No matching `DataStreamMemory` destructor or `JobScheduler::_AsyncCancel` entry was captured; activation and several other probes reached their caps, and the memory filter only covers recorded ranges. Therefore this does not establish that all resources were released, or solve the game's complete cancellation, unload and scene-transition semantics. The GPU cache ownership boundary is safe under the tested release/reuse conditions, but the overall game resource manager is not replaced.

## Cache replacement and cancellation research

The decoded-page cache has at most one entry for each verified chunk: publishing a replacement first searches the whole cache for that chunk, including past empty slots. A gather holds strong references to its captured buffers and retires an entry only if it still points to the captured generation. Tests cover an empty slot before a replacement and publication of a newer generation while an older gather is in flight. These are host-cache lifetime guarantees; they do not connect cache invalidation to a game cancellation event.

The independently developed Telltale-Editor `JobScheduler.hpp` describes cancellation as an attempt to cancel a job that has not started, with a separate choice for queued children. That is a hypothesis for investigating the game's scheduler, not verified behavior of this game's `_AsyncCancel`: the binary's return values, handle generation and reuse, completion signaling, child-job behavior and output ownership after cancellation still need direct observation. The current GPU page wrapper is synchronous and leaves job scheduling, cancellation and completion signaling to the guest; it does not claim to cancel an in-flight GPU command or to take over the resource manager.

For this build, static disassembly at `main+0x345b94` reads the handle word through `x1`, tests its low two bits, and, for the tag value 2, reads a 32-bit field at offset 4 of the untagged pointer. The resulting value controls whether the routine locks and immediately unlocks the mutex at `x0+8`. The PLT relocation symbols identify these calls as `nn::os::LockMutex` and `nn::os::UnlockMutex`. The `Job*` overload immediately returns. Neither overload writes a cancellation result.

Resource tracing now distinguishes entry at `main+0x345b94`, the handle predicate passing at `main+0x345bbc`, and return from the mutex lock at `main+0x345bd4`. These points record progress through the cancellation routine. A hit at any of them alone cannot establish a cancelled job or authorize releasing its output. An isolated-save boot reached frame 300 and reused all 17 verified GPU pages with the probes installed. This run did not reach the cancellation entry.

`JobCallbacks::Cancel` at `main+0x33f2e0` returns for a null handle and otherwise tail-calls `JobCallbacks::Wait`. `RenderFrameUpdateList::CancelTextureStreaming` at `main+0xe917c` searches for the requested texture, calls `T3Texture::ModifyStreamingRefCount(-1)` for a matching entry, then clears and unlinks that entry. The new probes record both entry points and the return from the refcount call before the list is modified. The list removal and callback wait are separate observations. Neither establishes when an asynchronous decompression output can be released.

The combined trace initially exhausted the 32-slot probe table before installing the deleting stream destructor probe. With 40 slots, an isolated-save launch installed the full set, reached frame 300, reused all 17 GPU pages, and closed the Metal I/O session on termination. No hit was recorded at the scheduler, callback, or texture streaming cancellation entries during startup or termination. In-game transitions were not exercised in this run because the test process lacked permission to post keyboard events.

A follow-up isolated-save run used the host's scripted virtual controller (`DM_KEYS=10:A,14:A,18:A,23:A,32:Plus,36:B,40:B,44:A`). All eight button presses were emitted, and the route produced 18 archive deactivation entries. The scheduler, callback, and texture-streaming cancellation probes recorded no hits on this route, and neither filtered stream destructor fired. The route establishes that the controller sequence exercised archive deactivation. It does not establish that an outstanding load was interrupted.

A second virtual-controller run attempted to interrupt loading by pressing B 0.35 s, 0.65 s, and 1.00 s after A. All twelve scheduled presses were emitted. Decompression submission and result probes reached their 2,000-event limits at 20.3502 s and 20.3530 s, respectively, between the A at 20.00 s and the B at 20.65 s. The signal probe had already reached its limit at 15.5857 s. The run observed 18 archive deactivation entries, with the last at 24.4549 s, but no hit at any of the three cancellation entries. The saturated trace cannot establish that a particular job was outstanding at the B press or that the subsequent archive deactivation cancelled it.

The [cancellation research plan](CANCELLATION_PLAN.md) defines the separate follow-up goal, controls and acceptance criteria.
