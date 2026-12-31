#!/usr/bin/env python3
"""Exercise archive indexing, block boundaries, unsupported input and tracing."""
import contextlib
import importlib.util
import io
import json
from pathlib import Path
import sqlite3
import struct
import tempfile
import unittest
import zlib

spec=importlib.util.spec_from_file_location('catalog',Path(__file__).resolve().parents[3]/'scripts'/'mcsm_resource_catalog.py')
cat=importlib.util.module_from_spec(spec); spec.loader.exec_module(cat)


def archive(compressed):
    names=b'brick.d3dtx\0zero.prop\0'; payload=bytes(range(96)); symbol=0x123456789abcdef0
    entries=(struct.pack('<QQIIHH',symbol,0,len(payload),0,0,0)+
             struct.pack('<QQIIHH',0x99,len(payload),0,0,0,len(b'brick.d3dtx\0')))
    data=b'4ATT'+struct.pack('<II',len(names),2)+entries+names+payload
    if not compressed: return b'NCTT'+struct.pack('<Q',len(data))+data
    page=64; blocks=[]
    for i in range(0,len(data),page):
        c=zlib.compressobj(6,zlib.DEFLATED,-15); blocks.append(c.compress(data[i:i+page])+c.flush())
    offset=12+8*(len(blocks)+1); offsets=[offset]
    for b in blocks: offset+=len(b); offsets.append(offset)
    return b'ZCTT'+struct.pack('<II',page,len(blocks))+struct.pack(f'<{len(offsets)}Q',*offsets)+b''.join(blocks)


def image_file(path):
    files=[('a.ttarch2',archive(True)),('b.ttarch2',archive(False)),('unsupported.ttarch2',b'QQQQ'+bytes(20))]
    data=bytearray(32); rows=[]; names=bytearray()
    for name,content in files:
        base=len(data); data+=content; encoded=name.encode(); offset=len(names); names+=encoded
        rows.append(struct.pack('<QQIHBB',base,len(content),offset,len(encoded),1,0))
    index=len(data); idx=b''.join(rows)+names; data+=idx
    struct.pack_into('<8sQQQ',data,0,b'DMROMFS1',index,len(idx),len(rows)); path.write_bytes(data)


class CatalogTests(unittest.TestCase):
    def test_catalog_and_trace(self):
        with tempfile.TemporaryDirectory() as temp:
            p=Path(temp); image=p/'romfs.img'; db=p/'index.sqlite'; image_file(image)
            result=cat.build(image,db)
            self.assertEqual(result['counts']['archives'],2)
            self.assertEqual(result['counts']['resources'],4)
            self.assertEqual(len(result['skipped']),1)
            with sqlite3.connect(db) as con:
                rows=con.execute("SELECT a.name,r.logical_offset,r.length FROM resources r JOIN archives a ON a.id=r.archive_id WHERE r.name='brick.d3dtx' ORDER BY a.name").fetchall()
            self.assertEqual(rows,[('a.ttarch2',90,96),('b.ttarch2',90,96)])
            capture=io.StringIO()
            with contextlib.redirect_stdout(capture): cat.find(db,'brick',20)
            records=[json.loads(x) for x in capture.getvalue().splitlines()]
            self.assertEqual(len(records),2)
            z=next(x for x in records if x['container']=='ZCTT')
            self.assertEqual([x['number'] for x in z['chunks']],[1,2])
            n=next(x for x in records if x['container']=='NCTT'); self.assertGreater(n['image_offset'],0)
            log=p/'probe.log'; output=p/'trace.jsonl'
            log.write_text('[dm] PROBE main+0x8c15cc #1 [0.1000s] F=0 T=1001 x0=0x123 x1=0x456 x2=0 [x1+0]=f0debc9a785634120000000000000000\n')
            summary=cat.trace(db,log,output); self.assertEqual((summary['events'],summary['matched'],summary['ambiguous']),(1,1,1))
            self.assertEqual(len(json.loads(output.read_text())['candidates']),2)
            log.write_text('[dm] MCSM resource trace: enabled, maximum 1 events per point\n[dm] PROBE main+0x8c091c #1 [0.2000s] F=0 T=1001 x0=0x123 x1=0x456\n')
            life=cat.lifecycle(log,p/'life.jsonl'); self.assertEqual(life['activation_calls'],1); self.assertTrue(life['activation_may_be_truncated'])
            image.write_bytes(image.read_bytes()+b'x')
            with self.assertRaises(cat.FormatError): cat.find(db,'brick',20)

    def test_job_correlation_uses_predecessor_pointer(self):
        with tempfile.TemporaryDirectory() as temp:
            p=Path(temp); log=p/'jobs.log'; out=p/'jobs.jsonl'
            log.write_text(
                '[dm] PROBE main+0x340ce4 #1 [0.1000s] F=0 T=1001 x0=0 x22=0x123 x23=0x456 \n'
                '[dm] PROBE main+0x340ce4 #2 [0.1100s] F=0 T=1001 x0=0 x22=0x123 x23=0x789 \n'
                '[dm] PROBE main+0x3411a4 #1 [0.1200s] F=0 T=1001 x0=0 x19=0x222 x20=0x123 x21=0xaaa [x20+0]=56040000000000000000000000000000\n'
                '[dm] PROBE main+0x33ff3c #1 [0.1300s] F=0 T=1003 x0=0xaaa x1=0 \n')
            summary=cat.jobs(log,out); event=json.loads(out.read_text())
            self.assertEqual((summary['with_predecessor_job_pointer'],summary['with_read_candidates'],summary['with_execution_candidates']),(1,1,1))
            self.assertEqual(event['predecessor_job'],'0x456')
            self.assertEqual([x['job'] for x in event['candidate_prior_reads']],['0x456'])
            self.assertEqual(event['candidate_executions'][0]['thread'],'1003')
            with log.open('a') as f:
                f.write('[dm] MCSM GPU inflate trace: [0.1350s] T=1003 chunk=44 out=0xddd bytes=65536 in=0xeee in_bytes=6728\n')
                f.write('[dm] PROBE main+0x345bec #1 [0.1400s] F=0 T=1003 x0=0x111 x1=0xaaa x2=0\n')
            pages=p/'pages.jsonl'; result=cat.gpu_pages(log,out,pages)
            page=json.loads(pages.read_text())
            self.assertEqual((result['gpu_pages'],result['with_worker_candidate'],result['with_submission_candidate']),(1,1,1))
            self.assertEqual((page['chunk'],page['candidate_worker_job']['job'],page['candidate_submissions'][0]['predecessor_job']),(44,'0xaaa','0x456'))
            self.assertEqual(result['with_signal_candidate'],1); self.assertEqual(page['candidate_signals'][0]['job'],'0xaaa')
            with log.open('a') as f:
                f.write('[dm] PROBE main+0x340060 #1 [0.1380s] F=0 T=1003 x0=0 x19=0xaaa x22=0 [x19+0x10]=00000000000000000000000000000000\n')
                f.write('[dm] PROBE main+0x33fe74 #1 [0.1500s] F=0 T=1009 x0=0xaaa x1=0 [x0+0x80]=0000000000000000dd0d000000000000\n')
                f.write('[dm] PROBE main+0x33ff3c #2 [0.1600s] F=0 T=1004 x0=0xaaa x1=0 \n')
                f.write('[dm] PROBE main+0x33fe74 #2 [0.1700s] F=0 T=1009 x0=0xaaa x1=0 [x0+0x80]=0000000000000000dd0d000000000000\n')
            result=cat.job_results(log,p/'results.jsonl'); record=json.loads((p/'results.jsonl').read_text())
            self.assertEqual((result['with_consistent_zero_result'],result['with_signal_entry'],result['with_destructor_entry'],result['matching_destructor_null_allocator']),(1,1,1,1))
            self.assertEqual(len(record['destructor_entries']),1)
            with log.open('a') as f:
                f.write('[dm] MCSM injected page failure: [0.1650s] T=1004 chunk=44 out=0xddd\n')
                f.write('[dm] PROBE main+0x340060 #2 [0.1660s] F=0 T=1004 x0=0 x19=0xaaa x22=0x2 [x19+0x10]=02000000000000000000000000000000\n')
                f.write('[dm] PROBE main+0x345bec #2 [0.1670s] F=0 T=1004 x0=0x111 x1=0xaaa [x1+0x10]=02000000000000000000000000000000\n')
            failed=cat.job_results(log,p/'results2.jsonl'); records=[json.loads(x) for x in (p/'results2.jsonl').read_text().splitlines()]
            self.assertEqual((failed['gpu_pages'],failed['injected_failures'],failed['with_consistent_nonzero_result']),(1,1,1))
            self.assertEqual(records[1]['signals'][0]['result_at_entry'],2)

    def test_owner_reuse_and_free_order(self):
        with tempfile.TemporaryDirectory() as temp:
            p=Path(temp); cache=p/'cache.log'; heap=p/'heap.log'; output=p/'owner.json'
            pair=struct.pack('<QQ',0x1000,0x5000).hex(); region=struct.pack('<QI4x',0x4000,0x4000).hex()
            cache.write_text(
                '[dm] main: base 0x1000000 size 0x2000000\n'
                '[dm] PROBE main+0x33ff3c #1 [0.1000s] F=0 T=1001 x0=0xaaa x1=0 \n'
                '[dm] MCSM GPU inflate trace: [0.1100s] T=1001 chunk=44 out=0x5000 bytes=65536 in=0xbbb in_bytes=50\n'
                '[dm] PROBE main+0x33fe74 #1 [0.1200s] F=0 T=1001 x0=0xaaa x1=0 \n'
                f'[dm] PROBE main+0x33fea8 #1 [0.1210s] F=0 T=1001 x0=0x1000 x19=0xaaa x8=0x11396f8 [x19+0x80]={pair}\n'
                f'[dm] PROBE main+0x1396f8 #1 [0.1220s] F=0 T=1001 x0=0x1000 x1=0x5000 [x0+0x8]={region}\n'
                '[dm] PROBE main+0x33feb4 #1 [0.1230s] F=0 T=1001 x0=0 x19=0xaaa \n'
                '[dm] PROBE main+0x1396e8 #1 [0.1240s] F=0 T=1002 x0=0x5000 x19=0x1000 \n')
            heap.write_text(
                '[dm] MCSM GPU inflate trace: [0.2000s] T=1001 chunk=45 out=0x8526 bytes=65536 in=0xbbb in_bytes=50\n'
                '[dm] [nvn-mtl] MCSM GPU inflate texture source ser=5 linear=0x8000 pool=0x10000 bytes=1048576\n'
                '[dm] PROBE main+0xaa0 #1 [0.2100s] F=0 T=1001 x0=0x111 x1=0x8000 \n'
                '[dm] PROBE main+0xb7c #1 [0.2110s] F=0 T=1001 x0=0x111 x19=0x8000 \n'
                '[dm] PROBE main+0xb84 #1 [0.2120s] F=0 T=1001 x0=0x111 x19=0x8000 \n'
                '[dm] [nvn-mtl] MCSM direct GPU: verified GPU staging -> Metal texture ser=5\n')
            result=cat.owner_reuse(cache,heap,output); page=result['boundary_pages'][0]
            self.assertTrue(page['release_callee_matches_cache']);self.assertTrue(page['output_in_cache'])
            self.assertEqual(page['reallocated_seconds'],0.124)
            self.assertTrue(result['texture_source']['heap_free_return_before_upload'])
            self.assertEqual(json.loads(output.read_text()),result)

    def test_rejects_bad_ranges(self):
        with self.assertRaises(cat.FormatError): list(cat.image_entries(b'bad'))
        with self.assertRaises(cat.FormatError): cat.Container(b'ZCTT'+struct.pack('<IIQQ',64,1,28,999),0,28)


class MenuReturnTests(unittest.TestCase):
    def test_reused_parent_is_paired_per_submission(self):
        lines = [
            '[dm] DM_CTL: mcsm-menu-arm',
            '[dm] MCSM scene: submit parent=0xa texture=0xb [1.1000s]',
            '[dm] MCSM scene: signal parent=0xa texture=0xb result=0 [1.2000s]',
            '[dm] MCSM scene: submit parent=0xa texture=0xb [1.3000s]',
            '[dm] MCSM scene: signal parent=0xa texture=0xb result=0 [1.4000s]',
            '[dm] MCSM interrupt: input=0x1 npad sample [2.0000s]',
            '[dm] MCSM scene: submit parent=0xa texture=0xc [2.1000s]',
        ]
        result = cat.check_menu_return(lines, 2.0, True)
        self.assertEqual(result['status'], 'normal')
        self.assertEqual(result['pre_confirmation_requests'], 2)
        self.assertEqual(result['last_pre_confirmation_signal'], 1.4)
        self.assertEqual(result['first_post_confirmation_submit'], 2.1)

    def test_overlap_and_error_are_not_the_normal_baseline(self):
        m = '[dm] MCSM interrupt: input=0x1 npad sample [2.0000s]'
        prefix = ['[dm] DM_CTL: mcsm-menu-arm', '[dm] MCSM scene: submit parent=0xa texture=0xb [1.1000s]']
        suffix = ['[dm] MCSM scene: submit parent=0xa texture=0xc [2.3000s]']
        overlap = cat.check_menu_return(
            prefix + [m, '[dm] MCSM scene: signal parent=0xa texture=0xb result=0 [2.2000s]'] + suffix,
            2.0, True)
        self.assertEqual(overlap['status'], 'overlap')
        self.assertEqual(overlap['overlapping_requests'][0]['texture'], '0xb')
        failed = cat.check_menu_return(
            prefix + ['[dm] MCSM scene: signal parent=0xa texture=0xb result=2 [1.2000s]', m] + suffix,
            2.0, True)
        self.assertEqual(failed['status'], 'unexpected-result')
        self.assertEqual(failed['nonzero_results'][0]['result'], 2)

    def test_incomplete_or_ambiguous_evidence_is_inconclusive(self):
        lines = [
            '[dm] DM_CTL: mcsm-menu-arm',
            '[dm] MCSM scene: submit parent=0xa texture=0xb [1.1000s]',
            '[dm] MCSM scene: signal parent=0xa texture=0xb result=0 [1.2000s]',
            '[dm] MCSM interrupt: input=0x1 npad sample [2.0000s]',
            '[dm] MCSM scene: submit parent=0xa texture=0xc [2.1000s]',
        ]
        for label, trace, verified in (
            ('missing signal', lines[:2] + lines[3:], True),
            ('wrong texture', [line.replace('texture=0xb result=', 'texture=0xd result=') for line in lines], True),
            ('duplicate active identity', lines[:2] + lines[1:], True),
            ('dropped record', lines + ['[dm] MCSM scene: tracking table full, request skipped'], True),
            ('timestamp tie', [line.replace('1.2000s', '2.0000s') for line in lines], True),
            ('missing confirm sample', lines[:3] + lines[4:], True),
            ('missing return trace', lines[:-1], True),
            ('menu not verified', lines, False),
        ):
            with self.subTest(label=label):
                self.assertEqual(cat.check_menu_return(trace, 2.0, verified)['status'], 'inconclusive')


if __name__=='__main__': unittest.main()
