# MCSM raw-DEFLATE GPU page takeover

For Minecraft: Story Mode build `c030115577de4703e8bdcf85eccf440f`, the host intercepts the game's complete-page wrapper at `main+0x8de1c0`, only after validating its build ID and eight entry instructions. The low-level tinfl entry is also intercepted after verifying its build ID and first eight instructions. A bundled miniz 1.15 state machine independently handles its streaming calls after a startup differential test against the guest implementation. The wrapper calls tinfl with a fresh state and raw, non-wrapping output; it returns success only for a complete page.

The first supported resource is `ui_boot_skydomeDayBlue.d3dtx`. Seventeen independent 64 KiB blocks have compressed and decoded SHA-256 digests in `mcsm_deflate_allowlist.h`; no game asset bytes are embedded. The guest complete-page wrapper retains its existing behavior: GPU-decode verified blocks to guest memory or fall back to the host/guest CPU decoder, so the game's CPU-visible data remains valid.

The game reads the compressed blocks through its existing RomFS path, including Metal I/O read-ahead when enabled. The page wrapper submits those same already-read bytes to the GPU decoder once. The decoded shared Metal buffer supplies the guest's required CPU-visible page and is retained in a bounded cache keyed by verified archive chunk identity. For the texture upload, `dm_mcsm_direct_texture` checks the cached page contents against the game's texture snapshot and gathers those same GPU page buffers on the GPU into an aligned staging buffer. The first and last pages may have been copied through guest temporaries, so matching uses their verified chunk identity and bytes rather than guest pointer equality. After validation, the upload batch makes the GPU-generated staging buffer resident and directly blits it into the actual private Metal texture. CPU validation reads the output but does not create its staging contents. The cached page buffers are released after the completed GPU gather; the texture staging buffer remains resident until upload completion.

For the supported target this removes the direct path's extra archive read and second decode. It still copies the existing compressed bytes into a Metal buffer, waits for GPU decoding and gathering, and copies decoded bytes to guest memory because the game requires them. The GPU gathering and verification have not been benchmarked. The path is limited to one verified texture and 17 known pages; missing, stale, changed, or failed pages safely fall back to the existing CPU staging path. Other textures use existing paths.

The tinfl takeover defaults on for that build and uses a fixed backend for the whole process, so it never moves an in-progress coroutine between implementations. Before guest execution, it compares the host and guest decoders on 96 synthetic streaming scenarios (including zlib, raw DEFLATE, fragmented buffers, output exhaustion and malformed data). The startup run compares bounded prefixes for malformed streams; if it fails, all low-level calls forward to the original guest decoder. The exhaustive diagnostic (`DM_MCSM_TINFL_VERIFY=1`) compared 216 scenarios and 321,225 calls, including entire state, status, consumed/produced sizes and output. The non-wrapping live game path and startup/GPU-failure fallbacks have also been checked with an isolated save and a full target texture readback. These tests do not prove equivalence for all streams.

`DM_MCSM_TINFL_TAKEOVER=0` disables low-level interception; `DM_MCSM_TINFL_HOST=0` retains interception but forwards to the guest. `DM_MCSM_TINFL_TRACE=1` logs call counts, `DM_MCSM_TINFL_TEST_FAIL=1` injects preflight failure, and `DM_MCSM_GPU_PAGE_DISABLE=1` tests the tinfl path without the complete-page GPU shortcut. The entry interception uses a breakpoint trap and a host stack switch per call; its performance has not been measured.

The direct texture path defaults on for the supported build; `DM_MCSM_DIRECT_GPU=0` disables it, and `DM_MCSM_DIRECT_GPU_TEST_FAIL=1` tests fallback. If `DM_METAL_IO` is unset, read-ahead is automatically enabled for this build; an explicit `DM_METAL_IO=0` disables read-ahead. The shared-page path itself does not issue another file read. The page-wrapper takeover defaults on for that game build; `DM_MCSM_GPU_INFLATE=0` disables it. `DM_MCSM_GPU_INFLATE_TRACE=1` logs the output addresses, and `DM_MCSM_GPU_INFLATE_TEST_FAIL=1` injects a GPU failure for testing fallback. Unsupported builds leave the original code untouched.

The Metal decoder itself is tested independently with:

```sh
make -C dm/gfx/tests check_t_deflate_gpu
```

To additionally load the 17 local game blocks directly from ROMFS using Metal I/O and compare them to independent CPU DEFLATE and BC3 texture readback:

```sh
: "${MCSM_TRACE:?Set MCSM_TRACE to the local capture directory}"
make -C dm/gfx/tests check_t_deflate_gpu \
  ROMFS="$HOME/Applications/MCSM Metal IO Test.app/Contents/PlugIns/GameData.bundle/Contents/Resources/romfs.img" \
  EVIDENCE="$MCSM_TRACE/texture25-correspondence.json"
```

The test validates the allowlist against the actual local archive and checks synthetic fixed/dynamic Huffman, stored blocks, overlapping copies, truncated streams, invalid blocks and output bounds. It does not establish general DEFLATE conformance or performance. The game's texture and the forced CPU-fallback result have also been checked by GPU readback in isolated-save boots; a complete game playthrough has not been tested.
