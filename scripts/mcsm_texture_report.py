#!/usr/bin/env python3
"""Correlate one MCSM run's texture writes, draw references, staging and readbacks."""

import argparse
from collections import Counter, defaultdict
import hashlib
import json
from pathlib import Path
import re
from statistics import median

from mcsm_texture_manifest import FORMATS, generate


SCENE = re.compile(r'MCSM scene trace: ns=(\d+) event=(scene_registered|scene_deactivating) frame=(\d+) scene="([^"]+)"$')
WRITE = re.compile(
    r'MCSM subresource: serial=(\d+) fmt=(0x[0-9a-f]+) levels=(\d+) mip=(\d+) layer=(\d+) '
    r'(\d+)x(\d+) bytes=(\d+) sha256=([0-9a-f]{64}) src=\S+ call=(\S+) ns=(\d+)$')
UPLOAD = re.compile(r'MCSM direct GPU: verified (?:single-level BC1 staging|GPU staging) -> '
                    r'Metal texture ser=(\d+)(?: bytes=(\d+)| source=(\w+) offset=(\d+))$')
ASYNC = re.compile(r'MCSM async BC1 (queued|ready): ser=(\d+) bytes=(\d+)(?: result=(gpu_verified|cpu_snapshot))?$')
READBACK = re.compile(r'\[texraw\] ser=(\d+) level (\d+) (\d+)x(\d+) format (\d+) type \d+ → (.+); first bytes ')
PASS = re.compile(r'^\[pass\] F(\d+) ([RD]) (\d+)(?: st(\d+) ser=(\d+))?(?: |$)')
# MTLPixelFormat values for the compressed formats tracked by the manifest.
METAL_FORMAT = {0x42: 130, 0x43: 132, 0x44: 134, 0x46: 131, 0x47: 133, 0x48: 135}
BLOCK_BYTES = {code: size for code, size in FORMATS.values()}

TIMING = re.compile(r'MCSM (page|texture) timing: ((?:[a-z_]+=[a-z_0-9]+ ?)+)$')


def parse_timing(match, line):
    kind, fields = match.groups()
    event = {'line': line}
    for field in fields.split():
        name, value = field.split('=', 1)
        event[name] = int(value) if value.isdecimal() else value
    return kind, event


def timing_summary(events):
    by_result = defaultdict(list)
    for event in events:
        by_result[event['result']].append(event)
    return {
        outcome: {
            'count': len(samples),
            'stages_ns': {
                key: {'median': median(values), 'max': max(values)}
                for key in samples[0] if key.endswith('_ns')
                if (values := [sample[key] for sample in samples if key in sample])
            },
        }
        for outcome, samples in sorted(by_result.items())
    }


def manifest_key(row):
    return (FORMATS[row.get('format', 'BC3')][0], row.get('levels', 1), row.get('mip', 0),
            row.get('layer', 0), row['width'], row['height'], row['sha256'])


def verify_readback(directory, name, texture, fmt):
    result = {'file': Path(name).name}
    if directory is None:
        return dict(result, status='logged_only')
    path = directory / result['file']
    if not path.is_file() or not path.resolve().is_relative_to(directory.resolve()):
        return dict(result, status='unavailable')
    try:
        with path.open('rb') as stream:
            header = stream.readline(256)
            fields = tuple(map(int, header.split()))
            if len(fields) not in (4, 5) or not header.endswith(b'\n'):
                raise ValueError('invalid header')
            width, height, metal, pitch = fields[:4]
            slices = fields[4] if len(fields) == 5 else 1
            row = ((width + 3) // 4) * BLOCK_BYTES[fmt]
            rows = (height + 3) // 4
            if ((width, height, metal) != (texture['width'], texture['height'], METAL_FORMAT[fmt])
                    or slices != 1 or texture['layer'] != 0 or not row <= pitch <= 65536):
                raise ValueError('unsupported or mismatched readback geometry')
            digest = hashlib.sha256()
            for _ in range(rows):
                data = stream.read(pitch)
                if len(data) != pitch:
                    raise ValueError('short row')
                digest.update(data[:row])
            # texraw writes pitch * height bytes even for block compression.
            # Rows after the compressed block rows are allocation padding.
            payload_start = stream.tell() - pitch * rows
            stream.seek(0, 2)
            if stream.tell() != payload_start + pitch * height:
                raise ValueError('unexpected allocation size')
        actual = digest.hexdigest()
        return dict(result, status='matches_write' if actual == texture['sha256'] else 'mismatch', sha256=actual)
    except (OSError, ValueError) as error:
        return dict(result, status='invalid', reason=str(error))


def build_report(lines, manifests=(), readback_dir=None, scene_filter=None, archive_verified=False):
    known = defaultdict(list)
    for row in manifests:
        key = manifest_key(row)
        size = ((row['width'] + 3) // 4) * ((row['height'] + 3) // 4) * BLOCK_BYTES[key[0]]
        offset = row['logical_offset']
        record = {'name': row['name'], 'archive': row.get('archive', 'MCSM_nx_Boot_txmesh.ttarch2'),
                  'logical_start': offset, 'logical_end_exclusive': offset + size,
                  'pages': list(range(offset // 65536, (offset + size - 1) // 65536 + 1))}
        if record not in known[key]:
            known[key].append(record)

    active, textures = {}, {}
    scenes, uploads, references = [], [], []
    timings = {'page': [], 'texture': []}
    async_events = []
    writes_by_serial = defaultdict(dict)
    draws = set()
    for number, line in enumerate(lines, 1):
        line = line.rstrip()
        if match := SCENE.search(line):
            ns, event, frame, name = match.groups()
            if event == 'scene_registered':
                if name in active:
                    active[name]['overlapping_registration'] = True
                else:
                    active[name] = {'name': name, 'start_ns': int(ns), 'start_frame': int(frame),
                                    'end_ns': None, 'end_frame': None, 'line': number}
                    scenes.append(active[name])
            elif name in active:
                scene = active.pop(name)
                scene.update(end_ns=int(ns), end_frame=int(frame))
        elif match := WRITE.search(line):
            serial, fmt, levels, mip, layer, width, height, size, digest, caller, ns = match.groups()
            serial, levels, mip, layer, width, height, size, ns = map(
                int, (serial, levels, mip, layer, width, height, size, ns))
            fmt = int(fmt, 16)
            if (fmt not in BLOCK_BYTES or min(width, height, levels) < 1 or mip >= levels
                    or size != ((width + 3) // 4) * ((height + 3) // 4) * BLOCK_BYTES[fmt]):
                continue
            texture = {'serial': serial, 'format': f'0x{fmt:x}', 'levels': levels, 'mip': mip, 'layer': layer,
                       'width': width, 'height': height, 'bytes': size, 'sha256': digest, 'time_ns': ns,
                       'line': number, 'caller': caller,
                       'archives': known[fmt, levels, mip, layer, width, height, digest],
                       'draw_references': [], 'readbacks': []}
            textures[number] = texture
            writes_by_serial[serial][mip, layer] = number
        elif match := UPLOAD.search(line):
            serial, size, source, offset = match.groups()
            serial = int(serial)
            write_line = writes_by_serial[serial].get((0, 0))
            uploads.append({'serial': serial, 'line': number, 'write_line': write_line,
                            'source': source or 'single_level_bc1_gather',
                            'bytes': int(size) if size else None, 'staging_offset': int(offset) if offset else None})
        elif match := ASYNC.search(line):
            event, serial, size, result = match.groups()
            serial = int(serial)
            async_events.append({'event': event, 'result': result, 'line': number, 'serial': serial,
                                 'bytes': int(size), 'write_line': writes_by_serial[serial].get((0, 0))})
        elif match := READBACK.search(line):
            serial, mip, width, height, fmt, path = match.groups()
            key = writes_by_serial[int(serial)].get((int(mip), 0))
            if key is not None:
                texture = textures[key]
                record = verify_readback(readback_dir, path, texture, int(texture['format'], 16))
                if (int(width), int(height), int(fmt)) != (texture['width'], texture['height'], METAL_FORMAT[int(texture['format'], 16)]):
                    record.update(status='invalid', reason='readback log geometry differs from the write')
                texture['readbacks'].append(dict(record, line=number))
        elif match := TIMING.search(line):
            kind, event = parse_timing(match, number)
            identity = 'page' if kind == 'page' else 'ser'
            if identity in event and 'result' in event and 'ns' in event:
                if kind == 'texture':
                    event['write_line'] = writes_by_serial[event['ser']].get((0, 0))
                timings[kind].append(event)
        elif match := PASS.match(line):
            frame, event, pass_id, stage, serial = match.groups()
            key = int(frame), int(pass_id)
            if event == 'D':
                draws.add(key)
            elif stage == '1':
                references.append((key, tuple(writes_by_serial[int(serial)].values())))

    selected_scenes = [s for s in scenes if scene_filter is None or s['name'] == scene_filter]
    seen = set()
    for (frame, pass_id), write_lines in references:
        if (frame, pass_id) not in draws:
            continue
        containing = [s['line'] for s in selected_scenes if not s.get('overlapping_registration')
                      and s['start_frame'] <= frame and (s['end_frame'] is None or frame < s['end_frame'])]
        if scene_filter is not None and not containing:
            continue
        for write_line in write_lines:
            key = write_line, frame, pass_id
            if key not in seen:
                seen.add(key)
                textures[write_line]['draw_references'].append({'frame': frame, 'pass': pass_id, 'scene_lines': containing})

    for texture in textures.values():
        timestamp = texture['time_ns']
        texture['write_scene_lines'] = [s['line'] for s in selected_scenes if not s.get('overlapping_registration')
                                        and s['start_ns'] <= timestamp and (s['end_ns'] is None or timestamp < s['end_ns'])]

    selected = [t for t in textures.values() if scene_filter is None or t['draw_references'] or t['write_scene_lines']]
    selected_lines = {t['line'] for t in selected}
    if scene_filter is not None:
        def in_scene(event):
            return any(not s.get('overlapping_registration') and s['start_ns'] <= event['ns']
                       and (s['end_ns'] is None or event['ns'] < s['end_ns']) for s in selected_scenes)
        timings = {kind: [event for event in events if in_scene(event)] for kind, events in timings.items()}
    pages = Counter(e['manifest_index'] for e in timings['page'] if 'manifest_index' in e)

    return {'scene_filter': scene_filter, 'archive_manifest_verified': archive_verified,
            'notes': ['Input must contain one run. NVN serials are process-local.',
                      'A draw reference identifies a fragment texture in a pass with a draw. It does not identify a sampled mip or the first use outside the captured window.',
                      'Registered scenes can coexist. Scene membership is bounded by the logged lifecycle, and an open interval has no observed end.',
                      'An archive hash match identifies matching bytes. Multiple locations are retained.',
                      'The absence of a staging or readback event means that evidence was not observed.',
                      'Page timing measures known decoder calls, not filesystem reads. Texture enqueue is CPU time, not GPU blit duration.'],

            'scenes': selected_scenes, 'textures': selected,
            'timing': {
                'page_events': timings['page'], 'texture_events': timings['texture'],
                'pages_by_result': timing_summary(timings['page']),
                'textures_by_result': timing_summary(timings['texture']),
                'repeated_page_attempts_by_manifest_index': {key: n for key, n in sorted(pages.items()) if n > 1},
            },
            'gpu_uploads': [u for u in uploads if scene_filter is None or u['write_line'] in selected_lines],
            'async_upload_events': [e for e in async_events if scene_filter is None or e['write_line'] in selected_lines],
            'unpaired_gpu_uploads': sum(u['write_line'] is None for u in uploads)}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--log', required=True, type=Path)
    parser.add_argument('--manifest', action='append', default=[], type=Path)
    parser.add_argument('--romfs', type=Path, help='verify the supplied manifest ranges against this local image')
    parser.add_argument('--readback-dir', type=Path, help='explicit directory containing recorded raw readbacks')
    parser.add_argument('--scene', help='limit the report to an exact guest scene name')
    parser.add_argument('--output', type=Path, help='write JSON here instead of standard output')
    args = parser.parse_args()
    manifest = [row for path in args.manifest for row in json.loads(path.read_text())]
    if args.romfs and not manifest:
        parser.error('--romfs requires at least one --manifest')
    if args.romfs:
        generate(args.romfs, manifest)
    with args.log.open(encoding='utf-8', errors='replace') as log:
        report = build_report(log, manifest, args.readback_dir, args.scene, args.romfs is not None)
    output = json.dumps(report, ensure_ascii=False, indent=2) + '\n'
    if args.output:
        args.output.write_text(output)
    else:
        print(output, end='')


if __name__ == '__main__':
    main()
