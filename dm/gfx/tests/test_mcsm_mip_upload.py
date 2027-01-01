#!/usr/bin/env python3
"""Verify BC1 uploads from a local ROMFS image on Metal."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import zlib

HERE = Path(__file__).resolve().parent
EVIDENCE = HERE.parents[1] / 'games/010059C002AC2000/research/episode1-bc1-mip-evidence.json'
EPISODE5_EVIDENCE = tuple(EVIDENCE.parent.glob('episode5-*-mip-evidence.json'))
CANDIDATES = EVIDENCE.with_name('episode5-next-bc1-candidates.json')
PAGE = 65536


def archive_page(image, archive, page):
    with image.open('rb') as f:
        magic, index, length, count = struct.unpack('<8sQQQ', f.read(32))
        if magic != b'DMROMFS1':
            raise ValueError('expected DMROMFS1')
        f.seek(index)
        table = f.read(length)
        start, size, _, _, _, _ = struct.unpack_from('<QQIHBB', table)
        for i in range(start, start+size):
            base, size, name, nlen, kind, flags = struct.unpack_from('<QQIHBB', table, 24*i)
            n = count*24 + name
            if kind == 1 and not flags and table[n:n+nlen] == archive.encode():
                break
        else:
            raise ValueError(f'archive not found: {archive}')
        f.seek(base)
        magic, page_size, pages = struct.unpack('<4sII', f.read(12))
        if magic != b'ZCTT' or page_size != PAGE or not 0 <= page < pages or pages > (size-20)//8:
            raise ValueError('unsupported compressed archive')
        f.seek(base+12+8*page)
        lo, hi = struct.unpack('<QQ', f.read(16))
        if not 12+8*(pages+1) <= lo < hi <= size:
            raise ValueError('invalid compressed range')
        f.seek(base+lo)
        return f.read(hi-lo), lo


def compile_readback(output, decoder, options=()):
    tex = HERE.parent / 'tex'
    subprocess.run(['clang', '-O1', '-Wall', '-Werror', '-fobjc-arc', *options,
                    '-I'+str(HERE.parents[1]/'host'), '-I'+str(HERE.parent/'nvn/include'),
                    '-I'+str(tex), str(HERE/'t_mcsm_mip_upload.m'), str(decoder),
                    str(tex/'mcsm_tinfl115.c'), '-framework', 'Foundation',
                    '-framework', 'Metal', '-o', str(output)], check=True)


def verify_candidates(romfs):
    candidates = json.loads(CANDIDATES.read_text())
    with tempfile.TemporaryDirectory(prefix='mcsm-cross-page-test-') as testdir:
        tmp = Path(testdir)
        generator = HERE.parents[2] / 'scripts/mcsm_texture_manifest.py'
        subprocess.run(['python3', str(generator), str(romfs), str(CANDIDATES),
                        str(tmp/'mcsm_deflate_allowlist.h')], check=True)
        # Quoted includes resolve the temporary allowlist first. The
        # packaged host continues to use its own production allowlist.
        decoder = tmp/'mcsm_gpu_deflate.m'
        decoder.write_bytes((HERE.parent/'tex/mcsm_gpu_deflate.m').read_bytes())
        pages = {}
        fixture = []
        for row in candidates:
            archive = row['archive']
            first, inside = divmod(row['logical_offset'], PAGE)
            count = (inside + row['bytes'] + PAGE - 1) // PAGE
            selected = []
            for block in range(first, first+count):
                key = archive, block
                if key not in pages:
                    packed, _ = archive_page(romfs, archive, block)
                    plain = zlib.decompress(packed, -15)
                    if len(plain) != PAGE:
                        raise ValueError(f'invalid archive page: {archive}:{block}')
                    path = tmp/f'page-{len(pages)}'
                    path.write_bytes(packed)
                    pages[key] = path, plain
                selected.append(pages[key])
            expected = b''.join(data for _, data in selected)[inside:inside+row['bytes']]
            if hashlib.sha256(expected).hexdigest() != row['sha256']:
                raise ValueError(f"local archive differs for {row['name']}")
            payload = tmp/f"{row['name']}.expected"
            payload.write_bytes(expected)
            fixture.append(dict(name=row['name'], width=row['width'], height=row['height'],
                                expected=str(payload), pages=[str(path) for path, _ in selected]))
        manifest = tmp/'fixtures.json'
        manifest.write_text(json.dumps(fixture))
        exe = tmp/'readback'
        compile_readback(exe, decoder, ('-DDM_MCSM_PAGE_CACHE_TEST', '-I'+str(tmp)))
        subprocess.run([str(exe), str(HERE.parent/'msl/mcsm_deflate.metal'), '--candidate-suite', str(manifest)],
                       check=True, env=dict(os.environ, MTL_DEBUG_LAYER='1'))


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('romfs', type=Path)
    rows = [row for path in (EVIDENCE, *EPISODE5_EVIDENCE) for row in json.loads(path.read_text())]
    p.add_argument('--texture', default='obj_paintingOrderStoneA', choices=sorted({row['name'] for row in rows}))
    p.add_argument('--candidate-suite', action='store_true', help='test the offline Episode 5 shortlist')
    p.add_argument('--async-torch', action='store_true', help='verify the Metal 4 async torch handoff and recovery')
    args = p.parse_args()
    if args.async_torch and args.candidate_suite:
        p.error('--async-torch and --candidate-suite are separate tests')
    if args.async_torch:
        args.texture = 'obj_torchesJungleFortressNight_000'
    if args.candidate_suite:
        verify_candidates(args.romfs)
        return
    evidence = sorted((row for row in rows
                       if row['name'] == args.texture), key=lambda row: -row['mip'])
    archive = evidence[0]['archive']
    start = evidence[0]['logical_offset']
    packed, physical_offset = archive_page(args.romfs, archive, start//PAGE)
    dec = zlib.decompressobj(-15)
    data = dec.decompress(packed, PAGE+1)
    if len(data) != PAGE or not dec.eof or dec.unused_data:
        raise ValueError('invalid compressed page')
    expected = bytearray()
    for row in evidence:
        width, height = row['width'], row['height']
        size = ((width+3)//4)*((height+3)//4)*8
        if (row['format'] != 'BC1' or row['archive'] != archive or
                row['logical_offset'] != start+len(expected) or start%PAGE+len(expected)+size > PAGE):
            raise ValueError('unexpected mip range')
        offset = row['logical_offset']%PAGE
        subresource = data[offset:offset+size]
        if hashlib.sha256(subresource).hexdigest() != row['sha256']:
            raise ValueError(f"local archive differs at mip {row['mip']}")
        expected.extend(subresource)
    with tempfile.TemporaryDirectory(prefix='mcsm-mip-test-') as temp:
        tmp = Path(temp)
        (tmp/'page').write_bytes(packed)
        (tmp/'expected').write_bytes(expected)
        exe = tmp/'readback'
        options = ('-DDM_MCSM_PAGE_CACHE_TEST',) if args.async_torch else ()
        compile_readback(exe, HERE.parent/'tex/mcsm_gpu_deflate.m', options)
        env = dict(os.environ, MTL_DEBUG_LAYER='1')
        if args.async_torch:
            env.update(DM_MCSM_ASYNC_GATHER='1', DM_MCSM_DEFLATE_BACKEND='metal4', DM_MCSM_GATHER_BACKEND='metal4')
        dimensions = [str(evidence[0][axis]) for axis in ('width', 'height')] if len(evidence) == 1 else []
        subprocess.run([str(exe), str(HERE.parent/'msl/mcsm_deflate.metal'), str(tmp/'page'),
                        str(tmp/'expected'), str(start%PAGE), str(start//PAGE), str(physical_offset), *dimensions], check=True,
                       env=env)


if __name__ == '__main__':
    main()
