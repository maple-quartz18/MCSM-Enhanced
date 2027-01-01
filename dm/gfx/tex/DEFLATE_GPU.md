# MCSM raw-DEFLATE GPU page takeover

For Minecraft: Story Mode build `c030115577de4703e8bdcf85eccf440f`, the host intercepts the game's complete-page wrapper at `main+0x8de1c0`, only after validating its build ID and eight entry instructions. The low-level tinfl entry is also intercepted after verifying its build ID and first eight instructions. A bundled miniz 1.15 state machine independently handles its streaming calls after a startup differential test against the guest implementation. The wrapper calls tinfl with a fresh state and raw, non-wrapping output; it returns success only for a complete page.

Five single-level BC3 resources in `MCSM_nx_Boot_txmesh.ttarch2` are supported. `ui_boot_skydomeDayBlue.d3dtx` uses blocks 44–60 and `ui_boot_title.d3dtx` uses blocks 174–190. `ui_boot_landscape.d3dtx` uses blocks 13–29. The 512×512 Telltale logo uses blocks 33–37 and the 256×256 autosave icon uses blocks 1–2. The allowlist stores compressed and decoded SHA-256 digests for the 58 archive pages. It embeds no game asset bytes. The guest complete-page wrapper retains its existing behavior: GPU-decode eligible complete 64 KiB pages to guest memory or fall back to the host/guest CPU decoder, so the game's CPU-visible data remains valid.

## Direct asynchronous texture reads

The Mac host checks the title, build ID, instruction layout and live task methods before installing the adapter in the mapped module. Only the single-level texture lock submitted by `T3Texture::_BeginAsyncRead` at `main+0xf33b4` qualifies. The observed upload caller is `T3Texture::_OnAsyncReadComplete` at `main+0xf37a0`. The separate serializer call at `main+0xf3fd4` keeps its original behavior.

| Payload | Logical start | First page offset | Compressed file offset | Read length | Metal blit offset |
| --- | ---: | ---: | ---: | ---: | ---: |
| Day sky | 2,947,802 | 64,218 | 439,619 | 105,662 | 64,256 |
| Title | 11,435,658 | 32,394 | 1,084,678 | 66,285 | 32,512 |

1. The [job adapter](../../host/hle_mcsm_texture.c) checks the texture lock, NVN descriptor, logical range, compression layout, every page boundary and the actual mounted RomFS file handle. Loose files and unmatched requests follow the saved `_ReadHelper` entry. The four reservation slots never evict a pending request.
2. The original `DataStream_Container::AsyncRead` creates the aggregate task. For a matching request, its child vector receives one real `DataStreamFile_NX::AsyncRead` job covering the contiguous compressed range. The guest combines the child handle, enqueues the parent and registers its waitable callback as usual. Other reads can overlap the same boundary blocks.
3. The container worker validates the compressed bytes and dispatches the required independent raw-DEFLATE jobs in one Metal command buffer. It waits for this batch, checks the output lengths, decoded page digests and full BC3 digest, then publishes the logical byte count and status. Padding before the first decoded page aligns the payload to 256 bytes, so the same Metal buffer can be used directly as the upload source. The original game lock is still allocated and released by the game.
4. `WriteTexels` claims the result once using the NVN object, initialization serial and original destination. The host still maintains the block-linear NVN pool for aliases and later re-uploads. First upload rechecks the descriptor and pool, then keeps the Metal staging allocation resident until upload completion. The container destructor releases any unclaimed result.
5. GPU failure uses the same compressed input and the original guest page wrapper. All pages must succeed in scratch space before the host copies the payload to the game lock. A short read, decode failure or stale completion cannot publish a partial texture. The original scheduler handles notification and cleanup.

The isolated-save Mac run recorded one matching full-range file request per texture and unchanged lock hashes from submission to NVN consumption. The two live Metal textures were read with `DM_CTL` using `texraw <serial> <path>`. After removing row padding, the 256 BC3 block rows of 4,096 bytes each matched independent CPU inflation byte for byte. Both textures also matched with forced GPU failure. A separate isolated-save run verified the landscape texture with unchanged guest lock contents on the GPU path and byte-identical Metal readback on both the GPU and forced CPU recovery paths. CPU work still includes compressed-input staging, verification, and NVN pool maintenance.

## Other requests and diagnostics

For other eligible 64 KiB reads the complete-page wrapper supplies CPU-visible results. Known pages can also feed the existing asynchronous gathering path when the texture adapter declines a request. That path compares against a CPU snapshot, submits at most four gathers and falls back to the snapshot if the first upload arrives before a gather finishes.

The tinfl takeover defaults on for that build and uses a fixed backend for the whole process, so it never moves an in-progress coroutine between implementations. Before guest execution, it compares the host and guest decoders on 96 synthetic streaming scenarios (including zlib, raw DEFLATE, fragmented buffers, output exhaustion and malformed data). The startup run compares bounded prefixes for malformed streams; if it fails, all low-level calls forward to the original guest decoder. The exhaustive diagnostic (`DM_MCSM_TINFL_VERIFY=1`) compared 216 scenarios and 321,225 calls, including entire state, status, consumed/produced sizes and output. The non-wrapping live game path and startup/GPU-failure fallbacks have also been checked with an isolated save and a full target texture readback. These tests do not prove equivalence for all streams.

`DM_MCSM_TINFL_TAKEOVER=0` disables low-level interception; `DM_MCSM_TINFL_HOST=0` retains interception but forwards to the guest. `DM_MCSM_TINFL_TRACE=1` logs call counts, `DM_MCSM_TINFL_TEST_FAIL=1` injects preflight failure, and `DM_MCSM_GPU_PAGE_DISABLE=1` tests the tinfl path without the complete-page GPU shortcut. The entry interception uses a breakpoint trap and a host stack switch per call; its performance has not been measured.

The direct texture path defaults on for the supported build; `DM_MCSM_DIRECT_GPU=0` disables it, and `DM_MCSM_DIRECT_GPU_TEST_FAIL=1` tests fallback. If `DM_METAL_IO` is unset, read-ahead is automatically enabled for this build; an explicit `DM_METAL_IO=0` disables read-ahead. The shared-page path itself does not issue another file read. The page-wrapper takeover defaults on for that game build; `DM_MCSM_GPU_INFLATE=0` disables it. `DM_MCSM_GPU_INFLATE_TRACE=1` logs the output addresses, and `DM_MCSM_GPU_INFLATE_TEST_FAIL=1` injects a GPU failure for testing fallback. Unsupported builds leave the original code untouched.

The Metal decoder itself is tested independently with:

```sh
make -C dm/gfx/tests check_t_deflate_gpu
```

To check all five local ROMFS payloads and the transfer path from the repository root, run the following commands.

```sh
romfs="$HOME/Applications/MCSM Metal IO Test.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img"
for texture in texture25 title landscape ui_boot_logoTTG ui_boot_autoSaving; do
    make -C dm/gfx/tests check_t_deflate_gpu ROMFS="$romfs" \
        EVIDENCE="$PWD/dm/games/010059C002AC2000/research/$texture-correspondence.json" || exit 1
done
```

The transfer tests use a protected guest lock, check identity and short reads, exercise reuse during a pending fallback, and reject a corrupt final page. The GPU tests also cover stored blocks, fixed and dynamic Huffman tables, overlapping copies and output bounds.

Use `DM_MCSM_TEXTURE_TRACE=1` for request and upload probes and a diagnostic comparison of the lock hashes. On a successful run look for `GPU batch verified`, `guest lock unchanged` and `source=container` with the same serial. With `DM_MCSM_DIRECT_GPU_TEST_FAIL=1`, look for `CPU fallback complete` followed by the snapshot upload for that serial. The extended probes affect timings.


The [texture manifest](../../games/010059C002AC2000/research/texture-manifest.json) records verified full BC3 payload offsets and live texture digests. Generate the combined table with both manifests using the command below. The generator checks the archive layout, page boundaries, and the final texture digest before writing the header. Overlapping ranges use the same verified page bytes. The per-texture table lists each range independently, including any shared boundary page.

## Episode 1 BC1 mip evidence

The subresource manifest accepts an archive path, BC format, level count, mip index and layer. It derives each compressed range using the selected archive's own ZCTT table. The read-job adapter enables only the verified single-level BC3 path. The chapter upload path uses separate checks.

An isolated-save Episode 1 run matched all five full NVN writes of [the Order of the Stone painting](../../games/010059C002AC2000/research/episode1-bc1-mip-evidence.json) against the same local archive resource. The game submitted mips 4 through 0, spanning 4×4 through 64×64. Their combined 2,728 bytes fit in archive page 3854. An independent Metal validation test decoded that page on GPU, padded the BC1 rows, uploaded each mip, and compared every readback against CPU zlib. That run did not find a live Metal object for the painting serial. The chapter upload integration below subsequently verified the chicken texture.

A follow-up saved-game trace tied the painting's NVN serial to one async read with a null caller destination. The completion at `main+0xf34b0` handled all five levels. For each level, the contiguous-copy branch at `main+0xf368c` used the same destination and advanced the source by the preceding level's length. The lengths were 8, 32, 128, 512 and 2,048 bytes. Each copy was followed by an NVN write from `main+0x356fe8`. The chicken texture showed the same NVN call site and reused one source address across its five writes. The multi-level handoff must identify the texture and mip as well as the address because the scratch pointer is reused.

The independent readback can be repeated with the local image. The test checks the archive and all five mip digests, then removes its temporary files.

```sh
python3 dm/gfx/tests/test_mcsm_mip_upload.py "$romfs"
```

The NVN packaged upload can now try the verified chapter BC1 mip chains. It deswizzles the current pool bytes to validate the complete chain, selects matching cached GPU pages, and gathers all five levels into one padded Metal buffer. The upload batch writes each mip from that buffer. A modified or missing page, a mismatched mip, or a failed gather leaves the existing pool upload available. This optimization preserves the game's original read callback.

The Episode 5 single-level BC1 path uses the same verified-page cache and
GPU gather. On first upload it deswizzles the current pool contents for a
full-byte check against the manifest and the cached page. The retained
gather buffer feeds the existing Metal upload batch. The page cache keys
refer to manifest entries, so equal block numbers in separate archives
do not identify the same page. An absent page, changed pool content,
disabled path, or failed gather leaves the normal NVN upload available.
See the [torch](../../games/010059C002AC2000/research/episode5-torch-mip-evidence.json)
and [foliage](../../games/010059C002AC2000/research/episode5-foliage-mip-evidence.json)
metadata for the narrow Episode 5 cohort.

Regenerate the combined table with the additional manifest arguments.

```sh
python3 scripts/mcsm_texture_manifest.py "$romfs" \
    dm/games/010059C002AC2000/research/texture-manifest.json \
    dm/gfx/tex/mcsm_deflate_allowlist.h \
    --additional dm/games/010059C002AC2000/research/episode1-bc1-mip-evidence.json \
    --additional dm/games/010059C002AC2000/research/episode5-torch-mip-evidence.json \
    --additional dm/games/010059C002AC2000/research/episode5-foliage-mip-evidence.json \
    --additional dm/games/010059C002AC2000/research/episode5-next-bc1-candidates.json
```

The readback test uses the production page decoder and chapter gather. Run it once for the painting and once with `--texture skM0_chicken`. It also checks that a changed mip and a forced GPU failure reject the cached upload.

On M6, an isolated-save Episode 1 run logged the chapter mip upload for `skM0_chicken`. Reading back its live Metal texture returned the expected bytes on levels 0–4. A second isolated run forced the gather to decline and read back the same bytes through the existing pool path. The painting did not produce a live gather hit on this route. The host still maintains the NVN pool.

The verified contiguous copy at `main+0xf3690` can now pass matching GPU page bytes directly to the immediately following NVN write. The handoff is scoped to the current thread, NVN texture object, initialization serial, mip index and scratch address. Hash and byte checks precede the bypass. The existing copy runs on a miss or during forced failure. The chapter read still produces its original aggregate CPU-visible output. This bypass removes the later per-mip scratch writes while preserving the game's scheduler and pool contents.

In the isolated-save run, the painting and chicken each consumed five scratch bypasses. The chicken also used the chapter Metal upload. All five actual Metal levels matched the local archive. The independent tests check scratch preservation, wrong serial and level, one-shot claim, and reuse of the scratch and object addresses with a new serial.

The forced-failure run also verified all five live chicken mip readbacks with the original scratch copies and pool upload. The protected handoff tests cover reuse with a new serial. The aggregate read can retain and verify a new texture initialization after a scene transition.

For the two verified Episode 1 chains, the manifest generator also derives an aggregate record when all five mip ranges are contiguous in one page. The aggregate read adapter checks the chapter archive handle, request range, NVN format and level count. The native task still owns its original allocation. The verified texture callback can receive a descriptor backed by the GPU result, and CPU recovery can fill the original allocation if the GPU path fails. The independent tests run the aggregate transfer with the original output protected against reads and writes.

On M6, the two Episode 1 groups completed through the original callback with their original aggregate buffers unchanged. The chicken's live Metal texture matched all five mip digests. In the same process, entering Episode 1 and then returning to the main menu triggered new reads for both resources. The painting changed serial from 181 to 1158 and the chicken from 594 to 1487. Both new reads delivered a verified GPU aggregate and the second chicken texture matched all five digests again.

A forced recovery run used the same compressed reads and restored the original aggregate buffers. The game's original callback copied the recovered bytes, and the five live chicken mip levels matched again. Texture tracing records submission-to-worker, decode/validation, gather and the enclosing Metal upload batch timing.


The six additional Episode 5 textures have a separate offline Metal suite. It builds a
temporary manifest, decodes the supplied archive pages with the production
decoder, and compares private-texture readback with CPU-decoded payloads.
It exercises missing pages, a stale replacement, and shared-page retirement.

```sh
python3 dm/gfx/tests/test_mcsm_mip_upload.py "$romfs" --candidate-suite
```

For a live capture, use the [texture report tool](../../../scripts/mcsm_texture_report.py)
to join one run's scene lifecycle, texture writes, fragment references in
draw passes, direct staging, and optional `texraw` results. Supply the local
image to verify the manifest ranges independently.

```sh
python3 scripts/mcsm_texture_report.py --log "$game_log" \
    --manifest dm/games/010059C002AC2000/research/episode5-torch-mip-evidence.json \
    --manifest dm/games/010059C002AC2000/research/episode5-foliage-mip-evidence.json \
    --romfs "$romfs" --readback-dir "$readbacks" \
    --scene adv_jungleFortressNight.scene --output report.json
```

For a paired run, set `DM_MCSM_TEXTURE_TIMING=1` in both launches and
toggle `DM_MCSM_DIRECT_GPU` between them. Known-page timings record
decode elapsed time, GPU execution time, byte verification, copying
back to guest memory, and elapsed guest fallback if invoked. Single-level
BC1 stages record pool wait, snapshot, manifest match, matched cache pages,
gather encoding, GPU execution, completion wait, verification, and blit
enqueue. A rejected gather records the reason and returns to the
ordinary upload path. Enqueue is host time. It does not measure GPU
blit completion, and decoder attempts do not count physical file reads.

### Metal 4 compute validation

Set `DM_MCSM_GATHER_BACKEND=metal4` for the single-level BC1 gather and
`DM_MCSM_DEFLATE_BACKEND=metal4` for the page decoder and verified
container batches. Each switch is independent. The command encoder
consumes C records with GPU addresses and dispatch sizes. Metal 4 reserves one gather
slot and three decoder slots, each with a reusable allocator, command
buffer, argument table and parameter buffer. Each command makes its
input and output buffers resident until completion. Contention or failed verification uses the
existing fallback. Completion still precedes CPU verification and any
data consumed by the game, and the existing NVN Metal 4 batch owns the
final copy into the texture.

```sh
DM_MCSM_DEFLATE_BACKEND=metal4 DM_MCSM_GATHER_BACKEND=metal4 \
    python3 dm/gfx/tests/test_mcsm_mip_upload.py "$romfs" --candidate-suite
```

### Experimental asynchronous torch handoff

Set `DM_MCSM_ASYNC_GATHER=1` together with
`DM_MCSM_GATHER_BACKEND=metal4` to enable the Episode 5 torch prototype.
The exact archive layout, dimensions and digest gate the producer.
The existing synchronous paths remain available when submission cannot
reserve the asynchronous slot or locate the cached page.

The producer owns the decoded page and a copy of the verified linear
snapshot through compute completion. Its feedback handler validates
the GPU staging bytes and copies the snapshot into the same shared
buffer if compute failed or produced different bytes. Only then does
it signal the shared event. The NVN upload queue waits on that event
immediately before committing the dependent batch. The upload retains
its own staging reference and event through completion. The submission
thread does not wait for the gather in this path. The CPU feedback
verification remains, and guest-visible reads still wait for their data.

```sh
python3 dm/gfx/tests/test_mcsm_mip_upload.py "$romfs" --async-torch
```

The test holds the event before publication, verifies the independent
Metal 4 upload cannot finish, and checks private texture readback for
both successful GPU gather and CPU snapshot recovery. The
`DM_MCSM_ASYNC_GATHER_TEST_FAIL=1` diagnostic selects recovery without
changing the source or uploading bytes before the event.
