# MCSM resource research archive

These files preserve the local investigation for game build
`c030115577de4703e8bdcf85eccf440f`:

- `capture-report.md` is the original chronological report, in Chinese. It
  describes historical experiments as well as later changes; see
  [the current resource manager notes](../RESOURCE_MANAGER.md) and
  [GPU DEFLATE notes](../../../gfx/tex/DEFLATE_GPU.md) for the current design.
  The individual capture logs, raw readbacks and helper files named in the
  report were cleaned up and are not included here.
- `texture25-correspondence.json` and `title-correspondence.json` record the day sky and title texture ranges. Each
  can be supplied as `EVIDENCE` to the local ROMFS integration test described
  in the GPU DEFLATE notes. Game data must be supplied separately.
- `resource-catalog.sqlite` is a historical metadata-only snapshot: it contains
  names, offsets, lengths and symbols, not resource payloads. Its original local
  image path has been replaced with a placeholder. It is not a portable live
  catalog; regenerate a catalog from your own image using the commands in the
  resource manager notes.

These artifacts document bounded observations, not a complete playthrough,
performance comparison, or proof of general resource-manager takeover.

## External research tools

The following independently maintained projects provide reference material for
Telltale archive and resource formats. They are research references, not the
source code of Minecraft: Story Mode; behavior and layouts must be verified
against the actual game build.

- [TelltaleToolLib](https://github.com/LucasSaragosa/TelltaleToolLib) — library
  and format definitions for Telltale resources.
- [Telltale-Editor](https://github.com/LucasSaragosa/Telltale-Editor) — editor
  and reference implementation for Telltale resources and data streams.
- [TelltaleInspector](https://github.com/LucasSaragosa/TelltaleInspector) —
  inspection tools for Telltale game data.
