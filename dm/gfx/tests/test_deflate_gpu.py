#!/usr/bin/env python3
"""Generate raw-deflate fixtures and, when provided, verify local game chunks."""
import argparse, hashlib, json, os, random, re, struct, subprocess, tempfile, zlib
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--romfs', type=Path)
parser.add_argument('--evidence', type=Path)
a = parser.parse_args()
here = Path(__file__).resolve().parent
rng = random.Random(1234)
cases = []
game_offsets = []
for strategy in (zlib.Z_DEFAULT_STRATEGY, zlib.Z_FIXED, zlib.Z_HUFFMAN_ONLY):
    for size in (1, 100, 65536):
        raw = bytes((rng.randrange(256) if i % 5 else 42) for i in range(size))
        c = zlib.compressobj(6, zlib.DEFLATED, -15, 8, strategy)
        cases.append((c.compress(raw)+c.flush(), raw, size))
c = zlib.compressobj(0, zlib.DEFLATED, -15)
raw = b'stored block' * 100
cases.append((c.compress(raw)+c.flush(), raw, len(raw)))
cases += [(b'\x07', None, 65536), (b'\x01\x01\x00\x00\x00x', None, 65536)]
# Deterministic varied corpora exercise dynamic/fixed trees, backreferences,
# overlapping copies, multiple blocks and output bounds.
for i in range(96):
    size = rng.randrange(1, 65537)
    kind = i % 4
    raw = (bytes([i]) * size if kind == 0 else (b'abcde' * ((size + 4)//5))[:size] if kind == 1
           else bytes(rng.randrange(256) if k % 3 else (k >> 5) & 255 for k in range(size)))
    c = zlib.compressobj(i % 10, zlib.DEFLATED, -15, 8, (zlib.Z_FIXED if kind == 3 else zlib.Z_DEFAULT_STRATEGY))
    compressed = c.compress(raw) + c.flush()
    cases.append((compressed, raw, size))
    if i % 12 == 0:
        cases.append((compressed[:-1], None, size))
        if size > 1: cases.append((compressed, None, size - 1))
game_start = None
if a.romfs:
    game_start = len(cases)
    if not a.evidence: parser.error('--evidence required with --romfs')
    evidence=json.loads(a.evidence.read_text())
    with a.romfs.open('rb') as f:
        for chunk in evidence['compressed_chunks']:
            absolute=evidence['archive_offset_in_romfs']+chunk['offset']
            game_offsets.append(absolute)
            f.seek(absolute)
            data=f.read(chunk['length'])
            raw=zlib.decompress(data,-15)
            assert len(raw)==65536
            cases.append((data,raw,65536))
    header=(here.parent/'tex/mcsm_deflate_allowlist.h').read_text()
    table = re.findall(r'\{(\d+), \{([^}]+)\}, \{([^}]+)\}\}, // archive block (\d+)', header)
    entries_by_chunk = {int(chunk): (index, length, src, dst)
                        for index, (length, src, dst, chunk) in enumerate(table)}
    assert len(entries_by_chunk) == len(table)
    selected=[entries_by_chunk[c['chunk']] for c in evidence['compressed_chunks']]
    first_page=selected[0][0]
    entries=[row[1:] for row in selected]
    assert [row[0] for row in selected]==list(range(first_page,first_page+len(selected)))
    assert len(entries)==len(game_offsets)==17
    for (length,src_hash,dst_hash),(data,raw,_) in zip(entries,cases[game_start:]):
        parse=lambda value: bytes(int(x.strip(),16) for x in value.split(','))
        assert int(length)==len(data) and parse(src_hash)==hashlib.sha256(data).digest()
        assert parse(dst_hash)==hashlib.sha256(raw).digest()
with tempfile.TemporaryDirectory(prefix='mcsm-gpu-deflate-') as tmp:
    tmp=Path(tmp); inputs=bytearray(); expected=bytearray(); jobs=bytearray(); statuses=bytearray()
    texture_offset = None
    for index, (data,raw,cap) in enumerate(cases):
        if index == game_start:
            pixel_offset = evidence['decoded_texture_offset'] % 65536
            expected += bytes((-len(expected) - pixel_offset) % 256)
            texture_offset = len(expected) + pixel_offset
        jobs += struct.pack('<4I',len(inputs),len(data),len(expected),cap)
        inputs += data; expected += (raw or b'') + bytes(cap-len(raw or b''))
        statuses += struct.pack('<i',len(raw) if raw is not None else -1)
    for name,blob in [('input',inputs),('jobs',jobs),('expected',expected),('status',statuses)]: (tmp/name).write_bytes(blob)
    binary=tmp/'test'
    subprocess.run(['clang','-O1','-Wall','-Werror','-fobjc-arc',str(here/'t_deflate_gpu.m'),'-framework','Foundation','-framework','Metal','-o',str(binary)],check=True)
    env=dict(os.environ,MTL_DEBUG_LAYER='1')
    args=[str(binary),str(here.parent/'msl/mcsm_deflate.metal'),*(str(tmp/name) for name in ('input','jobs','expected','status'))]
    if texture_offset is not None:
        args.extend([str(texture_offset), str(a.romfs), str(game_start), ','.join(map(str,game_offsets)), str(pixel_offset)])
    subprocess.run(args,check=True,env=env)
    if game_start is not None:
        pages=b''.join(raw for _,raw,_ in cases[game_start:]); texture=pages[pixel_offset:pixel_offset+1048576]
        assert hashlib.sha256(texture).hexdigest() == evidence['linear_sha256']
        (tmp/'pages').write_bytes(pages); (tmp/'texture').write_bytes(texture)
        chunks = evidence['compressed_chunks']
        physical = [c['offset'] for c in chunks] + [chunks[-1]['offset'] + chunks[-1]['length']]
        packed = b''.join(data for data, _, _ in cases[game_start:])
        assert physical[-1] - physical[0] == len(packed)
        (tmp/'batch').write_bytes(struct.pack('<18Q', *physical) + packed)
        lifetime=tmp/'lifetime'
        subprocess.run(['clang','-O1','-Wall','-Werror','-fobjc-arc','-DDM_MCSM_PAGE_CACHE_TEST',
                        '-I'+str(here.parent.parent/'host'),'-I'+str(here.parent/'nvn/include'),
                        str(here/'t_mcsm_page_lifetime.m'),str(here.parent/'tex/mcsm_gpu_deflate.m'),
                        str(here.parent/'tex/mcsm_tinfl115.c'),'-framework','Foundation','-framework','Metal','-lz','-o',str(lifetime)],check=True)
        subprocess.run([str(lifetime), str(here.parent/'msl/mcsm_deflate.metal'),
                        str(tmp/'pages'), str(tmp/'texture'), str(first_page),
                        str(tmp/'batch'), str(chunks[0]['chunk']), str(pixel_offset)], check=True, env=env)
