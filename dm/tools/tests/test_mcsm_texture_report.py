#!/usr/bin/env python3
"""Check scene attribution, GPU staging and padded BC1 readback reporting."""

import hashlib
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'scripts'))
from mcsm_texture_report import build_report


class TextureReportTest(unittest.TestCase):
    def test_timing_summary_preserves_scope_and_fallback(self):
        digest = 'a' * 64
        lines = [
            'MCSM scene trace: ns=10 event=scene_registered frame=1 scene="world.scene"',
            f'MCSM subresource: serial=9 fmt=0x42 levels=1 mip=0 layer=0 8x8 bytes=32 sha256={digest} src=0x4 call=main+0x1 ns=11',
            'MCSM page timing: ns=12 page=31 manifest_index=2 in_bytes=100 result=gpu_decode decode_ns=12 gpu_ns=8 verify_ns=2 copy_ns=1 fallback_ns=0',
            'MCSM page timing: ns=13 page=31 manifest_index=2 in_bytes=100 result=gpu_decode decode_ns=16 gpu_ns=9 verify_ns=3 copy_ns=1 fallback_ns=0',
            'MCSM texture timing: ns=17 ser=9 bytes=32 result=cache_miss pages_needed=2 pages_reused=1 cache_ns=20',
            'MCSM scene trace: ns=18 event=scene_deactivating frame=4 scene="world.scene"',
            'MCSM page timing: ns=19 page=31 manifest_index=2 in_bytes=100 result=gpu_decode decode_ns=100',
        ]
        timing = build_report(lines, scene_filter='world.scene')['timing']
        self.assertEqual(timing['repeated_page_attempts_by_manifest_index'], {2: 2})
        self.assertEqual(timing['pages_by_result']['gpu_decode']['stages_ns']['decode_ns'],
                         {'median': 14, 'max': 16})
        self.assertEqual(timing['textures_by_result']['cache_miss']['count'], 1)
        self.assertEqual(timing['texture_events'][0]['write_line'], 2)

    def test_joins_draw_and_padded_readback_with_archive_ambiguity(self):
        pixels = bytes(range(32))
        digest = hashlib.sha256(pixels).hexdigest()
        row = dict(format='BC1', name='example', archive='first.ttarch2',
                   width=8, height=8, logical_offset=65530, sha256=digest)
        lines = [
            'MCSM scene trace: ns=10 event=scene_registered frame=1 scene="world.scene"',
            f'MCSM subresource: serial=9 fmt=0x42 levels=1 mip=0 layer=0 8x8 bytes=32 sha256={digest} src=0x4 call=main+0x1 ns=20',
            'MCSM direct GPU: verified single-level BC1 staging -> Metal texture ser=9 bytes=32',
            'MCSM async BC1 ready: ser=9 bytes=32 result=cpu_snapshot',
            'MCSM async BC1 queued: ser=9 bytes=32',
            '[pass] F2 R 30 st1 ser=9',
            '[pass] F2 R 30 st1 ser=9',
            '[pass] F2 D 30 prim=4',
            '[pass] F3 R 31 st1 ser=9',
            '[pass] F4 R 32 st0 ser=9',
            '[pass] F4 D 32 prim=4',
            'MCSM scene trace: ns=40 event=scene_deactivating frame=5 scene="world.scene"',
            '[pass] F5 R 33 st1 ser=9',
            '[pass] F5 D 33 prim=4',
            '[texraw] ser=9 level 0 8x8 format 130 type 2 → /example/sample.raw; first bytes 00',
        ]
        stride = 128
        padding = bytes(stride - 16)
        payload = pixels[:16] + padding + pixels[16:] + padding + bytes(6 * stride)
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / 'sample.raw'
            path.write_bytes(b'8 8 130 128\n' + payload)
            report = build_report(lines, [row, dict(row, archive='second.ttarch2')], path.parent, 'world.scene')
            texture, = report['textures']
            self.assertEqual(texture['draw_references'], [{'frame': 2, 'pass': 30, 'scene_lines': [1]}])
            self.assertEqual(texture['readbacks'][0]['status'], 'matches_write')
            self.assertEqual([a['pages'] for a in texture['archives']], [[0, 1], [0, 1]])
            self.assertEqual(report['gpu_uploads'][0]['write_line'], texture['line'])
            async_ready, async_queued = report['async_upload_events']
            self.assertEqual((async_ready['result'], async_queued['event']), ('cpu_snapshot', 'queued'))
            self.assertEqual(async_ready['write_line'], texture['line'])
            path.write_bytes(b'8 8 130 128\n' + bytes([255]) + payload[1:])
            changed = build_report(lines, [row], path.parent)['textures'][0]
            self.assertEqual(changed['readbacks'][0]['status'], 'mismatch')
            path.write_bytes(b'8 8 130 128\n' + payload[:-1])
            truncated = build_report(lines, [row], path.parent)['textures'][0]
            self.assertEqual(truncated['readbacks'][0]['status'], 'invalid')


if __name__ == '__main__':
    unittest.main()
