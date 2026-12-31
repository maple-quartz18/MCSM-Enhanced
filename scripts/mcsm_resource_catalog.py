#!/usr/bin/env python3
"""Index unencrypted MCSM RomFS archives without exporting resource contents.

Only DMROMFS1 images, NCTT/ZCTT containers, and 4ATT tables are recognized.
The catalog describes on-disk ranges and logical resources; it does not replace
Telltale's runtime resource manager or infer load state, ownership or priority.
"""
import argparse
import collections
import contextlib
import hashlib
import json
import mmap
import os
import re
from pathlib import Path
import sqlite3
import struct
import tempfile
import zlib

MAX_INDEX = 64 << 20
MAX_ENTRIES = 1_000_000

class FormatError(ValueError):
    pass

class Container:
    def __init__(self, image, base, size):
        self.image, self.base, self.size = image, base, size
        self.cache = collections.OrderedDict()
        if base < 0 or size < 12 or base + size > len(image):
            raise FormatError('container outside image')
        self.kind = bytes(image[base:base+4])
        if self.kind == b'NCTT':
            self.logical_size = struct.unpack_from('<Q', image, base+4)[0]
            if self.logical_size > size-12:
                raise FormatError('uncompressed size outside container')
            self.page_size, self.offsets = 0, None
        elif self.kind == b'ZCTT':
            self.page_size, n = struct.unpack_from('<II', image, base+4)
            if not self.page_size or self.page_size > (1 << 20) or n > MAX_ENTRIES or 12 + (n+1)*8 > size:
                raise FormatError('invalid page table size')
            self.offsets = struct.unpack_from(f'<{n+1}Q', image, base+12)
            if self.offsets[0] < 12+(n+1)*8 or self.offsets[-1] > size or any(a>b for a,b in zip(self.offsets,self.offsets[1:])):
                raise FormatError('invalid page offsets')
            self.logical_size = n*self.page_size
        else:
            raise FormatError('unsupported container')

    def read(self, off, size):
        if off < 0 or size < 0 or off > self.logical_size or size > self.logical_size-off:
            raise FormatError('logical read outside container')
        if self.offsets is None:
            return bytes(self.image[self.base+12+off:self.base+12+off+size])
        parts=[]
        while size:
            page, inside = divmod(off, self.page_size)
            if page not in self.cache:
                a,b=self.offsets[page:page+2]
                dec=zlib.decompressobj(-15)
                data=dec.decompress(self.image[self.base+a:self.base+b],self.page_size+1)
                if len(data)>self.page_size or not dec.eof or dec.unconsumed_tail:
                    raise FormatError('invalid compressed page')
                self.cache[page]=data
                if len(self.cache)>16: self.cache.popitem(last=False)
            else: self.cache.move_to_end(page)
            data=self.cache[page]; n=min(size,len(data)-inside)
            if n<=0: raise FormatError('read beyond decoded final page')
            parts.append(data[inside:inside+n]); off+=n; size-=n
        return b''.join(parts)

    def resources(self):
        header=self.read(0,12)
        if header[:4] != b'4ATT': raise FormatError('unsupported archive table')
        names_size,count=struct.unpack_from('<II',header,4)
        if count>MAX_ENTRIES or names_size>MAX_INDEX: raise FormatError('archive table too large')
        table_end=12+28*count; data_start=table_end+names_size
        if data_start>MAX_INDEX or data_start>self.logical_size: raise FormatError('archive index outside container')
        index=self.read(0,data_start)
        for i in range(count):
            symbol,relative,length,_,page,name_off=struct.unpack_from('<QQIIHH',index,12+28*i)
            name_at=table_end+page*65536+name_off
            if not table_end<=name_at<data_start: raise FormatError('resource name outside table')
            end=index.find(b'\0',name_at,data_start)
            if end<0: raise FormatError('unterminated resource name')
            name=index[name_at:end].decode('utf-8','replace')
            logical=data_start+relative
            if logical>self.logical_size or length>self.logical_size-logical: raise FormatError('resource outside logical archive')
            yield (name,f'{symbol:016x}',logical,length)


def image_entries(image):
    if len(image)<32: raise FormatError('short image')
    magic,at,size,count=struct.unpack_from('<8sQQQ',image)
    if magic!=b'DMROMFS1' or count>MAX_ENTRIES or at>len(image) or size>len(image)-at or count*24>size:
        raise FormatError('invalid DMROMFS1 index')
    for i in range(count):
        base,length,name_off,name_len,kind,_=struct.unpack_from('<QQIHBB',image,at+i*24)
        name_at=at+count*24+name_off
        if name_at>at+size or name_len>at+size-name_at or base>len(image) or length>len(image)-base:
            raise FormatError('invalid image entry')
        yield image[name_at:name_at+name_len].decode('utf-8','replace'),base,length,kind


def build(image_path, output):
    if image_path.resolve()==output.resolve(): raise FormatError('catalog output must differ from source image')
    output.parent.mkdir(parents=True,exist_ok=True)
    fd,tmp=tempfile.mkstemp(prefix='.mcsm-catalog-',suffix='.sqlite',dir=output.parent); os.close(fd)
    errors=[]
    try:
        with image_path.open('rb') as f, contextlib.closing(mmap.mmap(f.fileno(),0,access=mmap.ACCESS_READ)) as image, sqlite3.connect(tmp) as db:
            stat=os.fstat(f.fileno()); _,index_at,index_len,_=struct.unpack_from('<8sQQQ',image)
            db.executescript('''CREATE TABLE metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL);
                CREATE TABLE archives(id INTEGER PRIMARY KEY,name TEXT NOT NULL,container TEXT NOT NULL,image_offset INTEGER NOT NULL,image_length INTEGER NOT NULL,page_size INTEGER NOT NULL,logical_size INTEGER NOT NULL);
                CREATE TABLE chunks(archive_id INTEGER NOT NULL,number INTEGER NOT NULL,image_offset INTEGER NOT NULL,compressed_length INTEGER NOT NULL,PRIMARY KEY(archive_id,number));
                CREATE TABLE resources(archive_id INTEGER NOT NULL,name TEXT NOT NULL,symbol TEXT NOT NULL,logical_offset INTEGER NOT NULL,length INTEGER NOT NULL);
                CREATE INDEX resource_name ON resources(name COLLATE NOCASE); CREATE INDEX resource_symbol ON resources(symbol);''')
            meta={'image_path':str(image_path.resolve()),'image_size':str(stat.st_size),'image_mtime_ns':str(stat.st_mtime_ns),
                  'image_index_sha256':hashlib.sha256(image[index_at:index_at+index_len]).hexdigest(),'catalog_version':'1'}
            db.executemany('INSERT INTO metadata VALUES (?,?)',meta.items())
            for name,base,length,kind in image_entries(image):
                if kind!=1 or not name.lower().endswith('.ttarch2'): continue
                try:
                    c=Container(image,base,length)
                    # A savepoint prevents partially indexed archives on malformed data.
                    db.execute('SAVEPOINT archive')
                    cur=db.execute('INSERT INTO archives(name,container,image_offset,image_length,page_size,logical_size) VALUES (?,?,?,?,?,?)',
                                   (name,c.kind.decode(),base,length,c.page_size,c.logical_size))
                    aid=cur.lastrowid
                    if c.offsets is not None:
                        db.executemany('INSERT INTO chunks VALUES (?,?,?,?)',((aid,i,base+a,b-a) for i,(a,b) in enumerate(zip(c.offsets,c.offsets[1:]))))
                    db.executemany('INSERT INTO resources VALUES (?,?,?,?,?)',((aid,*r) for r in c.resources()))
                    db.execute('RELEASE archive')
                except (FormatError,zlib.error,struct.error) as exc:
                    if db.in_transaction:
                        try: db.execute('ROLLBACK TO archive'); db.execute('RELEASE archive')
                        except sqlite3.OperationalError: pass
                    errors.append({'archive':name,'error':str(exc)})
            db.commit()
            counts={table:db.execute(f'SELECT count(*) FROM {table}').fetchone()[0] for table in ('archives','resources','chunks')}
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    return {'catalog':str(output),'counts':counts,'skipped':errors}


def verify_source(db):
    meta=dict(db.execute('SELECT key,value FROM metadata'))
    path=Path(meta['image_path'])
    with path.open('rb') as f:
        before=os.fstat(f.fileno())
        if before.st_size!=int(meta['image_size']) or before.st_mtime_ns!=int(meta['image_mtime_ns']):
            raise FormatError('source image changed; rebuild the catalog')
        header=f.read(32)
        if len(header)!=32: raise FormatError('source image header missing')
        magic,at,size,_=struct.unpack('<8sQQQ',header)
        if magic!=b'DMROMFS1' or at>before.st_size or size>before.st_size-at or size>MAX_INDEX:
            raise FormatError('source image index invalid')
        f.seek(at); digest=hashlib.sha256(f.read(size)).hexdigest()
        after=os.fstat(f.fileno())
        if digest!=meta['image_index_sha256'] or (before.st_size,before.st_mtime_ns)!=(after.st_size,after.st_mtime_ns):
            raise FormatError('source image index changed; rebuild the catalog')


def find(catalog, pattern, limit, symbol=None):
    with sqlite3.connect(f'file:{catalog.resolve()}?mode=ro',uri=True) as db:
        verify_source(db)
        columns='a.name,a.container,r.name,r.symbol,r.logical_offset,r.length,a.page_size,a.image_offset'
        if symbol is not None:
            if not re.fullmatch(r'[0-9a-fA-F]{16}',symbol): raise FormatError('symbol must be 16 hexadecimal digits')
            rows=db.execute(f'SELECT {columns} FROM resources r JOIN archives a ON a.id=r.archive_id WHERE r.symbol=? ORDER BY r.name,a.name LIMIT ?',
                            (symbol.lower(),limit)).fetchall()
        else:
            query="SELECT "+columns+" FROM resources r JOIN archives a ON a.id=r.archive_id WHERE r.name LIKE ? ESCAPE '\\' ORDER BY r.name,a.name LIMIT ?"
            rows=db.execute(query,('%'+pattern.replace('\\','\\\\').replace('%','\\%').replace('_','\\_')+'%',limit)).fetchall()
        for archive,kind,name,symbol,logical,length,page_size,image_offset in rows:
            result={'archive':archive,'container':kind,'resource':name,'symbol':symbol,'logical_offset':logical,'length':length}
            if kind=='NCTT': result['image_offset']=image_offset+12+logical
            elif length:
                first,last=logical//page_size,(logical+length-1)//page_size
                aid=db.execute('SELECT id FROM archives WHERE name=?',(archive,)).fetchone()[0]
                result['chunks']=[{'number':n,'image_offset':o,'compressed_length':l} for n,o,l in db.execute('SELECT number,image_offset,compressed_length FROM chunks WHERE archive_id=? AND number BETWEEN ? AND ? ORDER BY number',(aid,first,last))]
            print(json.dumps(result,ensure_ascii=False))


def trace(catalog, log, output):
    """Resolve observed TTArchive2::OpenResource symbols to catalog candidates."""
    rx=re.compile(r'PROBE main\+0x8c15cc #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+).*? x0=(?P<obj>0x[0-9a-f]+).*? x1=(?P<ptr>0x[0-9a-f]+).*?\[x1\+0\]=(?P<word>[0-9a-f]{16})')
    if output.resolve() in (catalog.resolve(),log.resolve()): raise FormatError('trace output must differ from inputs')
    output.parent.mkdir(parents=True,exist_ok=True)
    total=matched=ambiguous=0; unique=set()
    with sqlite3.connect(f'file:{catalog.resolve()}?mode=ro',uri=True) as db:
        verify_source(db)
        if output.resolve()==Path(dict(db.execute('SELECT key,value FROM metadata'))['image_path']).resolve():
            raise FormatError('trace output must differ from source image')
        return _trace_events(db,log,output,rx)


def _trace_events(db,log,output,rx):
    total=matched=ambiguous=0; unique=set()
    fd,tmp=tempfile.mkstemp(prefix='.mcsm-trace-',suffix='.jsonl',dir=output.parent); os.close(fd)
    try:
      with log.open(encoding='utf-8',errors='replace') as src, open(tmp,'w',encoding='utf-8') as out:
        for line in src:
            m=rx.search(line)
            if not m: continue
            symbol=f'{int.from_bytes(bytes.fromhex(m["word"]),"little"):016x}'
            rows=db.execute('''SELECT a.name,r.name,r.logical_offset,r.length FROM resources r JOIN archives a ON a.id=r.archive_id WHERE r.symbol=? ORDER BY a.name,r.name''',(symbol,)).fetchall()
            candidates=[{'archive':a,'resource':n,'logical_offset':o,'length':z} for a,n,o,z in rows]
            event={'sequence':int(m['seq']),'seconds':float(m['time']),'thread':m['thread'],'archive_object':m['obj'],
                   'symbol_address':m['ptr'],'symbol':symbol,'candidates':candidates}
            out.write(json.dumps(event,ensure_ascii=False)+'\n')
            total+=1; matched+=bool(rows); ambiguous+=len(rows)>1; unique.add(symbol)
      os.replace(tmp,output)
    finally:
      if os.path.exists(tmp): os.unlink(tmp)
    return {'output':str(output),'events':total,'matched':matched,'ambiguous':ambiguous,'unique_symbols':len(unique),
            'note':'Candidates are name-index matches; duplicate symbols require archive-object attribution.'}


def lifecycle(log, output):
    """Record lifecycle function entries; entry alone does not prove success."""
    if output.resolve()==log.resolve(): raise FormatError('lifecycle output must differ from log')
    rx=re.compile(r'PROBE main\+0x(?P<point>8c091c|8c19d0) #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+).*? x0=(?P<obj>0x[0-9a-f]+)')
    output.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.mcsm-life-',suffix='.jsonl',dir=output.parent); os.close(fd)
    counts=collections.Counter(); objects=set(); limit=None
    try:
        with log.open(encoding='utf-8',errors='replace') as src, open(tmp,'w',encoding='utf-8') as out:
            for line in src:
                cap=re.search(r'MCSM resource trace: enabled, maximum (\d+) events per point',line)
                if cap: limit=int(cap.group(1))
                m=rx.search(line)
                if not m: continue
                kind='activate' if m['point']=='8c091c' else 'deactivate'
                event={'event':kind,'sequence':int(m['seq']),'seconds':float(m['time']),'thread':m['thread'],'archive_object':m['obj'],'observed':'function entry'}
                out.write(json.dumps(event)+'\n'); counts[kind]+=1; objects.add(m['obj'])
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    return {'output':str(output),'activation_calls':counts['activate'],'deactivation_calls':counts['deactivate'],'objects':len(objects),
            'probe_limit':limit,'activation_may_be_truncated':bool(limit and counts['activate']>=limit),
            'deactivation_may_be_truncated':bool(limit and counts['deactivate']>=limit),
            'note':'Entries alone do not establish success or prove object lifetime; repeated activation calls are possible.'}


def jobs(log, output):
    """Correlate observed async read/decompress submissions and job entries."""
    if output.resolve()==log.resolve(): raise FormatError('job output must differ from log')
    header=re.compile(r'PROBE main\+0x(?P<point>340ce4|3411a4|33ff3c) #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+)')
    regs=re.compile(r'\b(x\d+)=(0x[0-9a-f]+|0)(?=\s|$)')
    found=[]
    with log.open(encoding='utf-8',errors='replace') as src:
        for line in src:
            m=header.search(line)
            if m:
                dump=re.search(r'\[x20\+0\]=([0-9a-f]{16})',line)
                value=hex(int.from_bytes(bytes.fromhex(dump[1]),'little')) if dump else None
                found.append({'point':m['point'],'sequence':int(m['seq']),'seconds':float(m['time']),
                              'thread':m['thread'],'regs':dict(regs.findall(line)),'predecessor_job':value})
    reads=[x for x in found if x['point']=='340ce4']; submits=[x for x in found if x['point']=='3411a4']; performs=[x for x in found if x['point']=='33ff3c']
    result=[]; with_read=with_run=ambiguous=with_job_pointer=0
    for e in submits:
        r=e['regs']; predecessor=r.get('x20'); predecessor_job=e['predecessor_job']; job=r.get('x21')
        prior=[{'sequence':x['sequence'],'seconds':x['seconds'],'job':x['regs'].get('x23'),'handle_slot':x['regs'].get('x22')}
               for x in reads if predecessor not in (None,'0') and x['thread']==e['thread'] and x['regs'].get('x22')==predecessor
               and (predecessor_job in (None,'0x0') or x['regs'].get('x23')==predecessor_job) and 0<=e['seconds']-x['seconds']<=0.1]
        runs=[{'sequence':x['sequence'],'seconds':x['seconds'],'thread':x['thread']}
              for x in performs if job not in (None,'0') and x['regs'].get('x0')==job and abs(x['seconds']-e['seconds'])<=0.2]
        prior.sort(key=lambda x:x['seconds'],reverse=True); runs.sort(key=lambda x:x['seconds'])
        result.append({'sequence':e['sequence'],'seconds':e['seconds'],'thread':e['thread'],'job':job,
                       'predecessor_handle_slot':predecessor,'predecessor_job':predecessor_job,'result_handle_slot':r.get('x19'),
                       'candidate_prior_reads':prior,'candidate_executions':runs})
        with_read+=bool(prior); with_run+=bool(runs); with_job_pointer+=predecessor_job not in (None,'0x0'); ambiguous+=len(prior)>1 or len(runs)>1
    output.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.mcsm-jobs-',suffix='.jsonl',dir=output.parent); os.close(fd)
    try:
        with open(tmp,'w',encoding='utf-8') as out:
            for x in result: out.write(json.dumps(x)+'\n')
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    return {'output':str(output),'read_submissions':len(reads),'decompress_submissions':len(submits),'job_executions':len(performs),
            'with_predecessor_job_pointer':with_job_pointer,'with_read_candidates':with_read,'with_execution_candidates':with_run,'ambiguous':ambiguous,
            'note':'Candidates use handle-slot and job-pointer equality plus bounded time; pointer reuse and sampling limits prevent proof of object generation or completion.'}


def gpu_pages(log, job_file, output):
    """Relate verified GPU pages to candidate same-worker decompression jobs."""
    if output.resolve() in (log.resolve(),job_file.resolve()): raise FormatError('GPU-page output must differ from inputs')
    run_re=re.compile(r'PROBE main\+0x33ff3c #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+).*? x0=(?P<job>0x[0-9a-f]+)')
    signal_re=re.compile(r'PROBE main\+0x345bec #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+).*? x0=(?:0x[0-9a-f]+|0).*? x1=(?P<job>0x[0-9a-f]+)')
    gpu_re=re.compile(r'MCSM GPU inflate trace: \[(?P<time>[0-9.]+)s\] T=(?P<thread>[0-9a-f]+) chunk=(?P<chunk>\d+) out=(?P<out>0x[0-9a-f]+) bytes=(?P<size>\d+) in=(?P<in>0x[0-9a-f]+) in_bytes=(?P<in_size>\d+)')
    with job_file.open(encoding='utf-8') as f: submissions=[json.loads(line) for line in f]
    last={}; events=[]; signals=[]
    with log.open(encoding='utf-8',errors='replace') as f:
        for line in f:
            signal=signal_re.search(line)
            if signal: signals.append({'sequence':int(signal['seq']),'seconds':float(signal['time']),'thread':signal['thread'],'job':signal['job']})
            run=run_re.search(line)
            if run: last[run['thread']]={'sequence':int(run['seq']),'seconds':float(run['time']),'job':run['job']}
            gpu=gpu_re.search(line)
            if not gpu: continue
            t=float(gpu['time']); prior=last.get(gpu['thread']); age=t-prior['seconds'] if prior else None
            if prior is not None and not 0<=age<=0.2: prior=None
            candidates=[{'sequence':x['sequence'],'seconds':x['seconds'],'predecessor_job':x['predecessor_job'],
                         'candidate_prior_reads':x['candidate_prior_reads']} for x in submissions
                        if prior and x['job']==prior['job'] and abs(x['seconds']-prior['seconds'])<=0.2]
            events.append({'chunk':int(gpu['chunk']),'seconds':t,'thread':gpu['thread'],'input':gpu['in'],
                           'compressed_length':int(gpu['in_size']),'output':gpu['out'],'output_length':int(gpu['size']),
                           'candidate_worker_job':prior,'candidate_submissions':candidates})
    for event in events:
        job=event['candidate_worker_job']
        event['candidate_signals']=[x for x in signals if job and x['job']==job['job'] and 0<=x['seconds']-event['seconds']<=0.2]
    output.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.mcsm-pages-',suffix='.jsonl',dir=output.parent); os.close(fd)
    try:
        with open(tmp,'w',encoding='utf-8') as out:
            for event in events: out.write(json.dumps(event)+'\n')
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    return {'output':str(output),'gpu_pages':len(events),'with_worker_candidate':sum(x['candidate_worker_job'] is not None for x in events),
            'with_submission_candidate':sum(bool(x['candidate_submissions']) for x in events),
            'ambiguous_submissions':sum(len(x['candidate_submissions'])>1 for x in events),
            'with_signal_candidate':sum(bool(x['candidate_signals']) for x in events),
            'ambiguous_signals':sum(len(x['candidate_signals'])>1 for x in events),
            'note':'Worker association uses the latest preceding observed job on the same thread; signal entry does not prove success, and pointer reuse or nested execution can create false matches.'}


def job_results(log,output):
    """Trace result stores and destructor entries for verified GPU page jobs."""
    if output.resolve()==log.resolve(): raise FormatError('result output must differ from log')
    header=re.compile(r'PROBE main\+0x(?P<point>33ff3c|340060|345bec|33fdac|33fe74|342010) #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+)')
    regs=re.compile(r'\b(x\d+)=(0x[0-9a-f]+|0)(?=\s|$)')
    gpu_re=re.compile(r'MCSM GPU inflate trace: \[(?P<time>[0-9.]+)s\] T=(?P<thread>[0-9a-f]+) chunk=(?P<chunk>\d+) out=(?P<out>0x[0-9a-f]+) bytes=(?P<size>\d+) in=(?P<in>0x[0-9a-f]+) in_bytes=(?P<in_size>\d+)')
    failure_re=re.compile(r'MCSM injected page failure: \[(?P<time>[0-9.]+)s\] T=(?P<thread>[0-9a-f]+) chunk=(?P<chunk>\d+) out=(?P<out>0x[0-9a-f]+)')
    observed=[]; pages=[]; last={}; counts=collections.Counter(); limit=None
    with log.open(encoding='utf-8',errors='replace') as src:
        for ordinal,line in enumerate(src):
            cap=re.search(r'MCSM resource trace: enabled, maximum (\d+) events per point',line)
            if cap: limit=int(cap.group(1))
            m=header.search(line)
            if m:
                dump=re.search(r'\[x(?:0\+0x80|19\+0x10|1\+0x10)\]=([0-9a-f]{32})',line)
                event={'line':ordinal,'point':m['point'],'sequence':int(m['seq']),'seconds':float(m['time']),
                       'thread':m['thread'],'regs':dict(regs.findall(line)),'dump':bytes.fromhex(dump[1]) if dump else None}
                observed.append(event); counts[m['point']]+=1
                if m['point']=='33ff3c': last[m['thread']]=event
            gpu=gpu_re.search(line); failed=failure_re.search(line); item=gpu or failed
            if item:
                worker=last.get(item['thread']); t=float(item['time'])
                if worker is not None and not 0<=t-worker['seconds']<=0.2: worker=None
                pages.append({'line':ordinal,'chunk':int(item['chunk']),'seconds':t,'thread':item['thread'],
                              'input':gpu['in'] if gpu else None,'output':item['out'],'worker':worker,
                              'outcome':'gpu_success' if gpu else 'injected_failure'})
    output.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.mcsm-results-',suffix='.jsonl',dir=output.parent); os.close(fd)
    total_result=total_zero=total_nonzero=total_signal=total_dtor=total_matching=total_borrowed=0
    try:
        with open(tmp,'w',encoding='utf-8') as out:
            for page in pages:
                worker=page['worker']; ptr=worker['regs'].get('x0') if worker else None
                # End a candidate generation at the next observed execution of
                # the same address. Unobserved reuse still cannot be excluded.
                reuse=[x['line'] for x in observed if worker and x['line']>worker['line'] and x['point']=='33ff3c' and x['regs'].get('x0')==ptr]
                boundary=min(reuse) if reuse else float('inf')
                result=[x for x in observed if page['line']<x['line']<boundary and x['point']=='340060' and x['thread']==page['thread'] and x['regs'].get('x19')==ptr]
                signals=[x for x in observed if page['line']<x['line']<boundary and x['point']=='345bec' and x['regs'].get('x1')==ptr]
                dtors=[x for x in observed if page['line']<x['line']<boundary and x['point'] in ('33fdac','33fe74') and x['regs'].get('x0')==ptr]
                rr=[]
                for x in result:
                    raw=int.from_bytes(x['dump'][:4],'little') if x['dump'] else None
                    reg=int(x['regs']['x22'],0)&0xffffffff if 'x22' in x['regs'] else None
                    rr.append({'sequence':x['sequence'],'seconds':x['seconds'],'stored_result':raw,'register_result':reg,'matches':raw==reg if raw is not None and reg is not None else None})
                ss=[{'sequence':x['sequence'],'seconds':x['seconds'],'thread':x['thread'],
                     'result_at_entry':int.from_bytes(x['dump'][:4],'little') if x['dump'] else None} for x in signals]
                dd=[]
                for x in dtors:
                    alloc,ptr_out=struct.unpack('<QQ',x['dump']) if x['dump'] else (None,None)
                    dd.append({'sequence':x['sequence'],'seconds':x['seconds'],'thread':x['thread'],'entry':x['point'],
                               'allocator':hex(alloc) if alloc is not None else None,'output':hex(ptr_out) if ptr_out is not None else None,
                               'output_matches_gpu_page':ptr_out==int(page['output'],16) if ptr_out is not None else None})
                event={'chunk':page['chunk'],'page_seconds':page['seconds'],'page_outcome':page['outcome'],'thread':page['thread'],'page_output':page['output'],
                       'candidate_job':ptr,'worker_entry_seconds':worker['seconds'] if worker else None,
                       'next_observed_reuse_line':None if boundary==float('inf') else boundary,
                       'result_stores':rr,'signals':ss,'destructor_entries':dd}
                out.write(json.dumps(event)+'\n')
                total_result+=bool(rr); total_zero+=bool(rr) and all(x['stored_result']==0 and x['matches'] for x in rr)
                total_nonzero+=bool(rr) and all(x['stored_result'] not in (None,0) and x['matches'] for x in rr)
                total_signal+=bool(ss); total_dtor+=bool(dd)
                total_matching+=any(x['output_matches_gpu_page'] for x in dd)
                total_borrowed+=any(x['output_matches_gpu_page'] and x['allocator']=='0x0' for x in dd)
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp): os.unlink(tmp)
    return {'output':str(output),'gpu_pages':sum(p['outcome']=='gpu_success' for p in pages),
            'injected_failures':sum(p['outcome']=='injected_failure' for p in pages),
            'with_result_store':total_result,'with_consistent_zero_result':total_zero,'with_consistent_nonzero_result':total_nonzero,
            'with_signal_entry':total_signal,'with_destructor_entry':total_dtor,'destructor_output_matches':total_matching,
            'matching_destructor_null_allocator':total_borrowed,'probe_limit':limit,
            'possibly_capped_tracked_points':[k for k,v in counts.items() if limit and v>=limit],
            'note':'Same-worker and address correlation is evidence, not proof against unobserved reuse or nesting; destructor entry is not completion or proof that the underlying buffer was freed.'}


def owner_reuse(cache_log,heap_log,output):
    """Correlate the known boundary-page cache and texture-source release."""
    if output.resolve() in (cache_log.resolve(),heap_log.resolve()): raise FormatError('owner output must differ from logs')
    h=re.compile(r'PROBE main\+0x(?P<point>33ff3c|33fe74|33fea8|33feb4|1396f8|1396e8|aa0|b7c|b84) #(?P<seq>\d+) \[(?P<time>[0-9.]+)s\].*? T=(?P<thread>[0-9a-f]+)')
    regs=re.compile(r'\b(x\d+)=(0x[0-9a-f]+|0)(?=\s|$)')
    gpu=re.compile(r'MCSM GPU inflate trace: \[(?P<time>[0-9.]+)s\] T=(?P<thread>[0-9a-f]+) chunk=(?P<chunk>\d+) out=(?P<out>0x[0-9a-f]+)')
    texture=re.compile(r'MCSM GPU inflate texture source ser=(?P<serial>\d+) linear=(?P<src>0x[0-9a-f]+)')
    upload=re.compile(r'MCSM direct GPU: verified GPU staging -> Metal texture ser=(?P<serial>\d+)')
    def parse(path):
        events=[];pages=[];sources=[];uploads=[];last={};module_base=None
        with path.open(encoding='utf-8',errors='replace') as f:
            for line_no,line in enumerate(f):
                base=re.search(r'main: base (0x[0-9a-f]+)',line)
                if base: module_base=int(base[1],16)
                m=h.search(line)
                if m:
                    raw=re.search(r'\[x(?:19\+0x80|0\+0x8|19\+0x8)\]=([0-9a-f]{32})',line)
                    e={'line':line_no,'point':m['point'],'sequence':int(m['seq']),'seconds':float(m['time']),
                       'thread':m['thread'],'registers':dict(regs.findall(line)),'dump':bytes.fromhex(raw[1]) if raw else None}
                    events.append(e)
                    if e['point']=='33ff3c':last[e['thread']]=e
                m=gpu.search(line)
                if m: pages.append({'line':line_no,'chunk':int(m['chunk']),'seconds':float(m['time']),
                                    'thread':m['thread'],'output':m['out'],'worker':last.get(m['thread'])})
                m=texture.search(line)
                if m:sources.append({'line':line_no,'serial':int(m['serial']),'source':m['src']})
                m=upload.search(line)
                if m:uploads.append({'line':line_no,'serial':int(m['serial'])})
        return events,pages,sources,uploads,module_base
    events,pages,_,_,base=parse(cache_log); boundary=[]
    for page in pages:
        if page['chunk'] not in (44,60) or not page['worker']: continue
        job=page['worker']['registers'].get('x0'); addr=page['output']; tid=page['thread']
        reuse=[e['line'] for e in events if e['point']=='33ff3c' and e['line']>page['worker']['line'] and e['registers'].get('x0')==job]
        end=min(reuse) if reuse else float('inf')
        ds=next((e for e in events if page['line']<e['line']<end and e['point']=='33fe74' and e['registers'].get('x0')==job),None)
        before=next((e for e in events if ds and ds['line']<e['line']<end and e['point']=='33fea8' and e['registers'].get('x19')==job and e['thread']==ds['thread']),None)
        alloc,out=struct.unpack('<QQ',before['dump']) if before and before['dump'] else (None,None)
        returned=next((e for e in events if before and before['line']<e['line']<end and e['point']=='33feb4' and e['registers'].get('x19')==job and e['thread']==before['thread']),None)
        free=next((e for e in events if before and returned and before['line']<e['line']<returned['line'] and e['point']=='1396f8' and e['thread']==before['thread'] and e['registers'].get('x0')==hex(alloc or 0) and e['registers'].get('x1')==addr),None)
        cache_base,cache_size=struct.unpack_from('<QI',free['dump']) if free and free['dump'] else (None,None)
        reused=next((e for e in events if returned and e['line']>returned['line'] and e['point']=='1396e8' and e['registers'].get('x0')==addr and e['registers'].get('x19')==hex(alloc or 0)),None)
        boundary.append({'chunk':page['chunk'],'output':addr,'candidate_job':job,'destructor_seconds':ds['seconds'] if ds else None,
                         'release_call_seconds':before['seconds'] if before else None,'release_callee_matches_cache':bool(before and base is not None and int(before['registers'].get('x8','0'),0)==base+0x1396f8),
                         'cache_free_seconds':free['seconds'] if free else None,'cache_base':hex(cache_base) if cache_base is not None else None,'cache_size':cache_size,
                         'output_in_cache':bool(cache_base is not None and cache_base<=int(addr,16)<cache_base+cache_size),
                         'release_return_seconds':returned['seconds'] if returned and free else None,'reallocated_seconds':reused['seconds'] if reused else None,
                         'job_output_matches':out==int(addr,16) if out is not None else None})
    events,pages,sources,uploads,_=parse(heap_log); source_result=None
    for page in pages:
        if page['chunk']!=45:continue
        src=hex(int(page['output'],16)-(65536-64218))
        for x in sources:
            if x['source']!=src or x['line']<=page['line']:continue
            entry=next((e for e in events if e['line']>x['line'] and e['point']=='aa0' and e['registers'].get('x1')==src),None)
            pre=next((e for e in events if entry and e['line']>entry['line'] and e['point']=='b7c' and e['registers'].get('x19')==src and e['thread']==entry['thread']),None)
            post=next((e for e in events if pre and e['line']>pre['line'] and e['point']=='b84' and e['registers'].get('x19')==src and e['thread']==pre['thread']),None)
            up=next((u for u in uploads if u['line']>x['line'] and u['serial']==x['serial']),None)
            source_result={'source':src,'serial':x['serial'],'snapshot_line':x['line'],'free_entry_seconds':entry['seconds'] if entry else None,
                           'heap_free_call_seconds':pre['seconds'] if pre else None,'heap_free_return_seconds':post['seconds'] if post else None,
                           'gpu_upload_line':up['line'] if up else None,'heap_free_return_before_upload':bool(post and up and post['line']<up['line'])}
            break
        if source_result:break
    result={'boundary_pages':boundary,'texture_source':source_result,
            'note':'Correlations use exact addresses, thread and observed ordering; absent probes or unobserved reuse can still limit interpretation. Heap/caching calls do not establish OS-level memory release.'}
    output.parent.mkdir(parents=True,exist_ok=True); fd,tmp=tempfile.mkstemp(prefix='.mcsm-owner-',suffix='.json',dir=output.parent); os.close(fd)
    try:
        with open(tmp,'w',encoding='utf-8') as f:json.dump(result,f,ensure_ascii=False,indent=2);f.write('\n')
        os.replace(tmp,output)
    finally:
        if os.path.exists(tmp):os.unlink(tmp)
    return result


def check_menu_return(lines, confirm_at, menu_verified):
    """Classify a scene-observe capture at the independently verified confirmation."""
    event = re.compile(
        r'^\[dm\] MCSM scene: (submit|signal) parent=(0x[0-9a-f]+) '
        r'texture=(0x[0-9a-f]+)(?: result=(\d+))? \[(\d+\.\d+)s\]$')
    sample = re.compile(r'^\[dm\] MCSM interrupt: input=0x1 npad sample \[(\d+\.\d+)s\]$')
    active = {}
    before = []
    issues = []
    samples = 0
    arms = 0
    next_submit = None
    for number, line in enumerate(lines, 1):
        line = line.rstrip()
        if line == '[dm] DM_CTL: mcsm-menu-arm':
            arms += 1
        match = sample.fullmatch(line)
        if match and float(match[1]) == confirm_at:
            samples += 1
        if not line.startswith('[dm] MCSM scene:'):
            continue
        match = event.fullmatch(line)
        if not match:
            issues.append(f'line {number}: unrecognized scene event or dropped request')
            continue
        kind, parent, texture, result, timestamp = match.groups()
        seconds = float(timestamp)
        key = (parent, texture)
        if arms != 1 or (kind == 'submit') != (result is None):
            issues.append(f'line {number}: invalid or unarmed request event')
            continue
        if kind == 'submit':
            if key in active:
                issues.append(f'line {number}: submission reuses an outstanding identity')
                continue
            request = {'parent': parent, 'texture': texture, 'submitted': seconds,
                       'signal': None, 'result': None}
            active[key] = request
            if seconds <= confirm_at:
                before.append(request)
            elif next_submit is None or seconds < next_submit:
                next_submit = seconds
        else:
            request = active.pop(key, None)
            if request is None or seconds < request['submitted']:
                issues.append(f'line {number}: signal has no preceding matching submission')
                continue
            request['signal'] = seconds
            request['result'] = int(result)

    if arms != 1 or samples != 1:
        issues.append('expected one arm marker and one A sample at the supplied confirmation time')
    if not menu_verified:
        issues.append('verify visually that the game accepted the return and displayed the main menu')
    if not before or next_submit is None:
        issues.append('missing request coverage before or after confirmation')
    if any(req['signal'] is None for req in before):
        issues.append('missing completion signal for a request submitted before confirmation')
    if any(confirm_at in (req['submitted'], req['signal']) for req in before):
        issues.append('request event and confirmation share the same logged timestamp')

    overlapping = [req for req in before if req['signal'] is not None
                   and req['submitted'] < confirm_at < req['signal']]
    nonzero = [req for req in before if req['result'] not in (None, 0)]
    status = 'normal'
    if issues:
        status = 'inconclusive'
    elif overlapping:
        status = 'overlap'
    elif nonzero:
        status = 'unexpected-result'
    return {
        'status': status, 'confirmation_seconds': confirm_at, 'pre_confirmation_requests': len(before),
        'last_pre_confirmation_signal': max((req['signal'] for req in before
                                             if req['signal'] is not None and req['signal'] < confirm_at),
                                            default=None),
        'first_post_confirmation_submit': next_submit,
        'overlapping_requests': overlapping, 'nonzero_results': nonzero, 'issues': issues,
    }


def main():
    p=argparse.ArgumentParser(description=__doc__); sub=p.add_subparsers(dest='cmd',required=True)
    b=sub.add_parser('build'); b.add_argument('--image',type=Path,required=True); b.add_argument('--output',type=Path,required=True)
    q=sub.add_parser('find'); q.add_argument('--catalog',type=Path,required=True); q.add_argument('pattern'); q.add_argument('--limit',type=int,default=20)
    z=sub.add_parser('symbol'); z.add_argument('--catalog',type=Path,required=True); z.add_argument('symbol'); z.add_argument('--limit',type=int,default=20)
    t=sub.add_parser('trace'); t.add_argument('--catalog',type=Path,required=True); t.add_argument('--log',type=Path,required=True); t.add_argument('--output',type=Path,required=True)
    l=sub.add_parser('lifecycle'); l.add_argument('--log',type=Path,required=True); l.add_argument('--output',type=Path,required=True)
    j=sub.add_parser('jobs'); j.add_argument('--log',type=Path,required=True); j.add_argument('--output',type=Path,required=True)
    g=sub.add_parser('gpu-pages'); g.add_argument('--log',type=Path,required=True); g.add_argument('--jobs',type=Path,required=True); g.add_argument('--output',type=Path,required=True)
    r=sub.add_parser('job-results'); r.add_argument('--log',type=Path,required=True); r.add_argument('--output',type=Path,required=True)
    o=sub.add_parser('owner-reuse'); o.add_argument('--cache-log',type=Path,required=True); o.add_argument('--heap-log',type=Path,required=True); o.add_argument('--output',type=Path,required=True)
    m = sub.add_parser('return-check', help='check the normal Main Menu return baseline')
    m.add_argument('--log', type=Path, required=True)
    m.add_argument('--confirm-at', type=float, required=True, help='timestamp of the final A Npad sample')
    m.add_argument('--menu-verified', action='store_true', help='confirm visually that the main menu appeared')
    a=p.parse_args()
    if a.cmd=='build': print(json.dumps(build(a.image,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='find': find(a.catalog,a.pattern,max(1,min(a.limit,1000)))
    elif a.cmd=='symbol': find(a.catalog,'',max(1,min(a.limit,1000)),symbol=a.symbol)
    elif a.cmd=='trace': print(json.dumps(trace(a.catalog,a.log,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='lifecycle': print(json.dumps(lifecycle(a.log,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='jobs': print(json.dumps(jobs(a.log,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='gpu-pages': print(json.dumps(gpu_pages(a.log,a.jobs,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='job-results': print(json.dumps(job_results(a.log,a.output),ensure_ascii=False,indent=2))
    elif a.cmd=='owner-reuse': print(json.dumps(owner_reuse(a.cache_log,a.heap_log,a.output),ensure_ascii=False,indent=2))
    else:
        with a.log.open(encoding='utf-8', errors='replace') as log:
            result = check_menu_return(log, a.confirm_at, a.menu_verified)
        print(json.dumps(result, indent=2))
        return 0 if result['status'] == 'normal' else 1
if __name__=='__main__': raise SystemExit(main())
