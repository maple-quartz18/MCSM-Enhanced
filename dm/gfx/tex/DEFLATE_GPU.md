# MCSM raw-DEFLATE GPU page takeover

For Minecraft: Story Mode build `c030115577de4703e8bdcf85eccf440f`, the host intercepts the game's complete-page wrapper at `main+0x8de1c0`, only after validating its build ID and eight entry instructions. The low-level tinfl entry is also intercepted after verifying its build ID and first eight instructions. A bundled miniz 1.15 state machine independently handles its streaming calls after a startup differential test against the guest implementation. The wrapper calls tinfl with a fresh state and raw, non-wrapping output; it returns success only for a complete page.

Two 1024×1024 single-level BC3 resources in `MCSM_nx_Boot_txmesh.ttarch2` are supported. `ui_boot_skydomeDayBlue.d3dtx` uses blocks 44–60 and `ui_boot_title.d3dtx` uses blocks 174–190. The allowlist stores compressed and decoded SHA-256 digests for the 34 independent pages. It embeds no game asset bytes. The guest complete-page wrapper retains its existing behavior: GPU-decode eligible complete 64 KiB pages to guest memory or fall back to the host/guest CPU decoder, so the game's CPU-visible data remains valid.

## Direct asynchronous texture reads

The Mac host checks the title, build ID, instruction layout and live task methods before installing the adapter in the mapped module. Only the single-level texture lock submitted by `T3Texture::_BeginAsyncRead` at `main+0xf33b4` qualifies. The observed upload caller is `T3Texture::_OnAsyncReadComplete` at `main+0xf37a0`. The separate serializer call at `main+0xf3fd4` keeps its original behavior.

| Payload | Logical start | First page offset | Compressed file offset | Read length | Metal blit offset |
| --- | ---: | ---: | ---: | ---: | ---: |
| Day sky | 2,947,802 | 64,218 | 439,619 | 105,662 | 64,256 |
| Title | 11,435,658 | 32,394 | 1,084,678 | 66,285 | 32,512 |

1. The [job adapter](../../host/hle_mcsm_texture.c) checks the texture lock, NVN descriptor, logical range, compression layout, every page boundary and the actual mounted RomFS file handle. Loose files and unmatched requests follow the saved `_ReadHelper` entry. The four reservation slots never evict a pending request.
2. The original `DataStream_Container::AsyncRead` creates the aggregate task. For a matching request, its child vector receives one real `DataStreamFile_NX::AsyncRead` job covering the contiguous compressed range. The guest combines the child handle, enqueues the parent and registers its waitable callback as usual. Other reads can overlap the same boundary blocks.
3. The container worker validates the compressed bytes and dispatches 17 independent raw-DEFLATE jobs in one Metal command buffer. It waits for this batch, checks the output lengths, decoded page digests and full BC3 digest, then publishes the logical byte count and status. Padding before the first decoded page aligns the payload to 256 bytes, so the same Metal buffer can be used directly as the upload source. The original game lock is still allocated and released by the game.
4. `WriteTexels` claims the result once using the NVN object, initialization serial and original destination. The host still maintains the block-linear NVN pool for aliases and later re-uploads. First upload rechecks the descriptor and pool, then keeps the Metal staging allocation resident until upload completion. The container destructor releases any unclaimed result.
5. GPU failure uses the same compressed input and the original guest page wrapper. All 17 pages must succeed in scratch space before the host copies the payload to the game lock. A short read, decode failure or stale completion cannot publish a partial texture. The original scheduler handles notification and cleanup.

The isolated-save Mac run recorded one matching full-range file request per texture and unchanged lock hashes from submission to NVN consumption. The two live Metal textures were read with `DM_CTL` using `texraw <serial> <path>`. After removing row padding, the 256 BC3 block rows of 4,096 bytes each matched independent CPU inflation byte for byte. Both textures also matched with forced GPU failure. The readback covers the two boot uploads. CPU work still includes compressed-input staging, verification, and NVN pool maintenance.

## Other requests and diagnostics

For other eligible 64 KiB reads the complete-page wrapper supplies CPU-visible results. Known pages can also feed the existing asynchronous gathering path when the texture adapter declines a request. That path compares against a CPU snapshot, submits at most four gathers and falls back to the snapshot if the first upload arrives before a gather finishes.

The tinfl takeover defaults on for that build and uses a fixed backend for the whole process, so it never moves an in-progress coroutine between implementations. Before guest execution, it compares the host and guest decoders on 96 synthetic streaming scenarios (including zlib, raw DEFLATE, fragmented buffers, output exhaustion and malformed data). The startup run compares bounded prefixes for malformed streams; if it fails, all low-level calls forward to the original guest decoder. The exhaustive diagnostic (`DM_MCSM_TINFL_VERIFY=1`) compared 216 scenarios and 321,225 calls, including entire state, status, consumed/produced sizes and output. The non-wrapping live game path and startup/GPU-failure fallbacks have also been checked with an isolated save and a full target texture readback. These tests do not prove equivalence for all streams.

`DM_MCSM_TINFL_TAKEOVER=0` disables low-level interception; `DM_MCSM_TINFL_HOST=0` retains interception but forwards to the guest. `DM_MCSM_TINFL_TRACE=1` logs call counts, `DM_MCSM_TINFL_TEST_FAIL=1` injects preflight failure, and `DM_MCSM_GPU_PAGE_DISABLE=1` tests the tinfl path without the complete-page GPU shortcut. The entry interception uses a breakpoint trap and a host stack switch per call; its performance has not been measured.

The direct texture path defaults on for the supported build; `DM_MCSM_DIRECT_GPU=0` disables it, and `DM_MCSM_DIRECT_GPU_TEST_FAIL=1` tests fallback. If `DM_METAL_IO` is unset, read-ahead is automatically enabled for this build; an explicit `DM_METAL_IO=0` disables read-ahead. The shared-page path itself does not issue another file read. The page-wrapper takeover defaults on for that game build; `DM_MCSM_GPU_INFLATE=0` disables it. `DM_MCSM_GPU_INFLATE_TRACE=1` logs the output addresses, and `DM_MCSM_GPU_INFLATE_TEST_FAIL=1` injects a GPU failure for testing fallback. Unsupported builds leave the original code untouched.

The Metal decoder itself is tested independently with:

```sh
make -C dm/gfx/tests check_t_deflate_gpu
```

To check both local ROMFS payloads and the transfer path from the repository root, run the following commands.

```sh
romfs="$HOME/Applications/MCSM Metal IO Test.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img"
for texture in texture25 title; do
    make -C dm/gfx/tests check_t_deflate_gpu ROMFS="$romfs" \
        EVIDENCE="$PWD/dm/games/010059C002AC2000/research/$texture-correspondence.json" || exit 1
done
```

The transfer tests use a protected guest lock, check identity and short reads, exercise reuse during a pending fallback, and reject a corrupt final page. The GPU tests also cover stored blocks, fixed and dynamic Huffman tables, overlapping copies and output bounds.

Use `DM_MCSM_TEXTURE_TRACE=1` for request and upload probes and a diagnostic comparison of the lock hashes. On a successful run look for `GPU batch verified`, `guest lock unchanged` and `source=container` with the same serial. With `DM_MCSM_DIRECT_GPU_TEST_FAIL=1`, look for `CPU fallback complete` followed by the snapshot upload for that serial. The extended probes affect timings.
