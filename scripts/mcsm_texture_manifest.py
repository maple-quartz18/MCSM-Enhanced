#!/usr/bin/env python3
"""Generate the host tables from verified texture subresources and a local RomFS image."""
import argparse
import hashlib
import json
import struct
import zlib
from pathlib import Path

PAGE = 65536
ARCHIVE = 'MCSM_nx_Boot_txmesh.ttarch2'
FORMATS = {'BC1': (0x42, 8), 'BC2': (0x43, 16), 'BC3': (0x44, 16),
           'BC1_SRGB': (0x46, 8), 'BC2_SRGB': (0x47, 16), 'BC3_SRGB': (0x48, 16)}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def c_bytes(value):
    return '{' + ','.join('0x'+value[i:i+2] for i in range(0, 64, 2)) + '}'


def generate(image, manifest):
    with image.open('rb') as f:
        return generate_table(f, manifest)


def generate_table(f, manifest):
    magic, index, length, count = struct.unpack('<8sQQQ', f.read(32))
    if magic != b'DMROMFS1':
        raise ValueError('expected DMROMFS1')
    f.seek(index)
    table = f.read(length)
    if len(table) != length or 24*count > length:
        raise ValueError('invalid image index')
    first, children, _, _, _, _ = struct.unpack_from('<QQIHBB', table)
    if not 1 <= first <= count or children > count-first:
        raise ValueError('invalid root directory')
    files = {}
    for i in range(first, first + children):
        off, size, name, length, kind, flags = struct.unpack_from('<QQIHBB', table, 24*i)
        start = 24*count + name
        if kind == 1 and not flags and start+length <= len(table) and off+size <= index:
            files[table[start:start+length]] = (off, size)

    rows, layouts, keys, archives = [], [], set(), {}
    # Emit a separate aggregate record when all five observed BC1 mips
    # share one contiguous page. The original task exposes this byte range.
    manifest = list(manifest)
    for archive, name in sorted({(row.get('archive', ARCHIVE), row['name'])
                                 for row in manifest if row.get('levels') == 5}):
        group = sorted((row for row in manifest if row['name'] == name and
                        row.get('archive', ARCHIVE) == archive), key=lambda row: -row['mip'])
        if len(group) != 5 or [row['mip'] for row in group] != [4,3,2,1,0]:
            continue
        start = group[0]['logical_offset']
        cursor = start
        for row in group:
            if row['archive'] != group[0]['archive'] or row['format'] != 'BC1' or row['layer'] or row['logical_offset'] != cursor:
                break
            cursor += row['width']*row['height']//2
        else:
            if cursor-start == 2728 and start//PAGE == (cursor-1)//PAGE:
                manifest.append(dict(group[-1], logical_offset=start, mip=255, group=group))
    for resource in manifest:
        archive = resource.get('archive', ARCHIVE)
        if archive not in archives:
            base, archive_size = files[archive.encode()]
            f.seek(base)
            magic, page_size, page_count = struct.unpack('<4sII', f.read(12))
            if magic != b'ZCTT' or page_size != PAGE or not 0 < page_count <= (archive_size-20)//8:
                raise ValueError(f'invalid ZCTT header for {archive}')
            offsets = struct.unpack(f'<{page_count+1}Q', f.read(8*(page_count+1)))
            archives[archive] = base, archive_size, page_count, offsets
        base, archive_size, page_count, offsets = archives[archive]
        start = resource['logical_offset']
        block, offset = divmod(start, PAGE)
        name = resource['name']
        expected = resource['sha256']
        width, height = resource['width'], resource['height']
        if not all(isinstance(x, int) and 0 < x <= 1024 for x in (width, height)):
            raise ValueError(f'invalid dimensions for {name}')
        format_code, block_bytes = FORMATS[resource.get('format', 'BC3')]
        levels, mip, layer = (resource.get(k, default) for k, default in [('levels', 1), ('mip', 0), ('layer', 0)])
        if not 1 <= levels <= 11 or not (0 <= mip < levels or 'group' in resource) or not 0 <= layer < 2048:
            raise ValueError(f'invalid subresource for {name}')
        row = ((width + 3)//4) * block_bytes
        size = 2728 if 'group' in resource else row * ((height + 3)//4)
        pages_count = (offset + size + PAGE - 1)//PAGE
        if not 0 <= offset < PAGE or not 0 <= block <= page_count-pages_count or (archive, block, offset, size) in keys:
            raise ValueError(f'invalid or duplicate range for {name}')
        keys.add((archive, block, offset, size))
        pages, pending = [], []
        for k in range(block, block+pages_count):
            lo, hi = offsets[k:k+2]
            if not 12+8*(page_count+1) <= lo < hi <= archive_size:
                raise ValueError(f'invalid block {k}')
            f.seek(base+lo)
            inp = f.read(hi-lo)
            decoder = zlib.decompressobj(-15)
            out = decoder.decompress(inp, PAGE+1)
            if len(out) != PAGE or not decoder.eof or decoder.unused_data:
                raise ValueError(f'invalid DEFLATE page {k}')
            h = digest(inp)
            pending.append(f'    {{{len(inp)}, {c_bytes(h)}, {c_bytes(digest(out))}, {k}}}, // archive block {k}')
            pages.append(out)
        actual = digest(b''.join(pages)[offset:offset+size])
        if 'group' in resource:
            position = offset
            for part in resource['group']:
                length = part['width']*part['height']//2
                if digest(pages[0][position:position+length]) != part['sha256']:
                    raise ValueError(f'grouped mip digest mismatch for {name}')
                position += length
            expected = actual
        if actual != expected:
            raise ValueError(f'texture digest mismatch for {name}')
        layouts.append(f'    {{{json.dumps(name)}, {len(rows)}, {offset}, {block}, {offsets[block]}, {width}, {height}, {size}, {pages_count}, {c_bytes(actual)}, {json.dumps(archive)}, {archive_size}, {page_count}, {format_code}, {levels}, {mip}, {layer}}},')
        rows.extend(pending)
    return '\n'.join([
        '// Generated by scripts/mcsm_texture_manifest.py. Contains metadata only.',
        '#pragma once', '#include <stdint.h>',
        'typedef struct { uint32_t len; uint8_t compressed[32], decoded[32]; unsigned block; } mcsm_deflate_known;',
        'static const mcsm_deflate_known mcsm_deflate_pages[] = {', *rows, '};',
        'static const struct {',
        '    const char *name;',
        '    unsigned first_page, first_offset, archive_block, physical_start;',
        '    unsigned width, height, bytes, pages;',
        '    uint8_t digest[32];',
        '    const char *archive;',
        '    unsigned archive_size, archive_pages, format, levels, mip, layer;',
        '} texture_layouts[] = {', *layouts, '};', '',
    ])


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('romfs', type=Path)
    parser.add_argument('manifest', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--additional', type=Path, action='append', default=[])
    args = parser.parse_args()
    manifest = json.loads(args.manifest.read_text())
    for path in args.additional:
        manifest.extend(json.loads(path.read_text()))
    args.output.write_text(generate(args.romfs, manifest))


if __name__ == '__main__':
    main()
