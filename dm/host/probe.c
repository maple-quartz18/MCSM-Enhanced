// Probes DM_PROBE: when the debugger needs a system authorization prompt on the Mac, use this to print registers and a backtrace at a guest address.
#include "dm.h"
#include <TargetConditionals.h>
#include <signal.h>
#include <dlfcn.h>
#include <sys/ucontext.h>
#include <sys/mman.h>
#include <libkern/OSCacheControl.h>
#include <mach/mach.h>
#if !TARGET_OS_IPHONE
#include <mach/mach_vm.h>   // the write watch (DM_PROBE_WATCH): iOS's SDK has no mach_vm.h
#include "mcsm_texture_read.h"
#include "../gfx/tex/mcsm_direct_layout.h"
#endif
#include <pthread.h>
#include <stdatomic.h>
#include <unistd.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <time.h>
void crash_set_trap_hook(int (*fn)(ucontext_t *uc));
#if !TARGET_OS_IPHONE
// Syntax module:offset[@x0 offset]. Put a brk at the guest address; on hit print x0..x3 (and the readable strings they point to) and a backtrace, then execute the original instruction from a trampoline slot and jump back.
// The trampoline borrows x16: place probes only at function entries or at points where x16 is dead; the original instruction must not be PC-relative (adr/adrp/b/bl/ldr literal/cbz...).
#define MAX_PROBE 64
#define PROBE_SLOT_WORDS 8
#define PROBE_SLOT_MAP_SIZE 0x4000
_Static_assert(MAX_PROBE * PROBE_SLOT_WORDS * sizeof(uint32_t) <= PROBE_SLOT_MAP_SIZE,
               "probe trampolines must fit in their executable mapping");
typedef void (*probe_fn)(ucontext_t *uc);
static struct { uint64_t at; uint32_t *slot; unsigned hits, seen; char name[40]; long dump, dpost; probe_fn fn; int freg; long foff; uint64_t fval; int hreg; } g_probe[MAX_PROBE];   // dpost: @*xN+off+dpost

// !xN: treat xN as a sead::ExpHeap and print its free and used blocks (block size at block +0x18, alignment pad at +0x12). Settings (docs/agents/05-debugging.md):
// DM_PROBE_HEAP=<name>,<start>,<size>,<free list>,<used list> layout by sead version (hex; node offset at list +0x14), default SMBW 0,28,30,b0,c8 (no name), BotW 28,38,40,e0,f8;
// DM_PROBE_HEAPNAME=<text> only heaps whose name contains it; DM_PROBE_HEAPWORDS=1 each used block's first two words; DM_PROBE_HEAPFRAME=<vtable offset in main> heaps of that class
// are frame heaps (head +0xe0, tail +0xe8); DM_PROBE_HEAPRAW=1 the heap object's first 0x130 bytes
static struct { int init, words, raw; long lay[5], frame_vt; const char *want; } g_hw = { .lay = { 0, 0x28, 0x30, 0xb0, 0xc8 } };
static void probe_heapcfg(void) {
    if (g_hw.init) return; g_hw.init = 1;
    const char *e = getenv("DM_PROBE_HEAP"); if (e) sscanf(e, "%lx,%lx,%lx,%lx,%lx", &g_hw.lay[0], &g_hw.lay[1], &g_hw.lay[2], &g_hw.lay[3], &g_hw.lay[4]);
    e = getenv("DM_PROBE_HEAPFRAME"); g_hw.frame_vt = e ? strtol(e, 0, 16) : -1;
    g_hw.want = getenv("DM_PROBE_HEAPNAME"); g_hw.words = getenv("DM_PROBE_HEAPWORDS") != NULL; g_hw.raw = getenv("DM_PROBE_HEAPRAW") != NULL;
}
static int rd64(uint64_t a, uint64_t *v) { vm_size_t g = 0; return !vm_read_overwrite(mach_task_self(), a, 8, (vm_address_t)v, &g) && g == 8; }
static void probe_word(uint64_t v) {   // A word as module+offset when it points into a module (a vtable names the object)
    module_t *m = v > 0x10000 ? module_of((void *)v) : NULL;
    if (m) fprintf(stderr, "%s+%llx", m->name, (unsigned long long)(v - (uint64_t)m->base)); else fprintf(stderr, "%llx", (unsigned long long)v);
}
static void probe_heapname(uint64_t h, char *nm, size_t n) {   // sead heaps are named (resource heaps after their file)
    uint64_t np = 0; nm[0] = 0;
    if (g_hw.lay[0] && rd64(h + g_hw.lay[0], &np) && np) { vm_size_t g = 0; vm_read_overwrite(mach_task_self(), np, n - 1, (vm_address_t)nm, &g); nm[g < n ? g : n - 1] = 0; for (int k = 0; nm[k]; k++) if (nm[k] < 0x20 || nm[k] > 0x7e) { nm[k] = 0; break; } }
}
static void probe_heapwalk(uint64_t h) {
    char nm[128]; probe_heapname(h, nm, sizeof nm);
    uint64_t start = 0, size = 0, vt = 0; rd64(h + g_hw.lay[1], &start); rd64(h + g_hw.lay[2], &size); rd64(h, &vt);
    module_t *vm = vt ? module_of((void *)vt) : NULL;
    if (g_hw.frame_vt > 0 && vm && !strcmp(vm->name, "main") && vt - (uint64_t)vm->base == (uint64_t)g_hw.frame_vt) {
        uint64_t hd = 0, tl = 0; rd64(h + 0xe0, &hd); rd64(h + 0xe8, &tl);
        fprintf(stderr, "[dm]   FrameHeap %#llx \"%s\" size %#llx head +%#llx tail +%#llx free %#llx\n", (unsigned long long)h, nm, (unsigned long long)size, (unsigned long long)(hd - start), (unsigned long long)(tl - start), (unsigned long long)(tl - hd));
        return;
    }
    fprintf(stderr, "[dm]   ExpHeap %#llx \"%s\" start %#llx size %#llx\n", (unsigned long long)h, nm, (unsigned long long)start, (unsigned long long)size);
    if (g_hw.raw) { fprintf(stderr, "[dm]   heap words:"); for (int k = 0; k < 0x130; k += 8) { uint64_t v = 0; rd64(h + k, &v); fprintf(stderr, "%s+%x=", k % 64 ? " " : "\n[dm]     ", k); probe_word(v); } fputc('\n', stderr); }
    static const char *L[2] = { "free", "used" };
    for (int k = 0; k < 2; k++) {
        uint64_t list = h + g_hw.lay[3 + k], offw = 0, node = 0, sum = 0, pads = 0; int n = 0; rd64(list + 0x14, &offw); int32_t off = (int32_t)offw;
        rd64(list + 8, &node);
        fprintf(stderr, "[dm]   %s:", L[k]);
        while (node && node != list && n < 4000) {
            uint64_t blk = node - off, bsz = 0, w2 = 0; rd64(blk + 0x18, &bsz); rd64(blk + 0x10, &w2);
            unsigned pad = (unsigned)(w2 >> 16) & 0xffff;
            if (g_hw.words && k) {
                uint64_t a = 0, b = 0; rd64(blk + 0x20, &a); rd64(blk + 0x28, &b);
                fprintf(stderr, "\n[dm]     %llx+%llx pad %x: ", (unsigned long long)(blk - start), (unsigned long long)bsz, pad); probe_word(a); fputc(' ', stderr); probe_word(b);
            } else {
                fprintf(stderr, "%s%llx+%llx", n % 8 ? " " : "\n[dm]     ", (unsigned long long)(blk - start), (unsigned long long)bsz);
                if (pad) fprintf(stderr, "p%x", pad);
            }
            sum += bsz; pads += pad; n++;
            if (!rd64(node + 8, &node)) break;
        }
        fprintf(stderr, "\n[dm]   %s %d blocks %#llx bytes, alignment pads %#llx\n", L[k], n, (unsigned long long)sum, (unsigned long long)pads);
    }
}   // dump: on hit print 16 bytes at [x0+dump] (-1 = do not print); fn: dedicated handler (replaces the default print)
static int g_nprobe;
static uint64_t g_probe_frame_first, g_probe_frame_last = UINT64_MAX;
static unsigned g_probe_limit, g_probe_every;   // DM_PROBE_LIMIT printed hits per probe; DM_PROBE_EVERY=N every hit counts, every N-th prints (#N is then the true hit count: rates)
uint64_t dm_guest_frame(void);
static void probe_str(uint64_t p) {
    char buf[80]; vm_size_t got = 0;
    if (p < 0x1000 || vm_read_overwrite(mach_task_self(), p, sizeof buf - 1, (vm_address_t)buf, &got) || !got) return;
    buf[got] = 0; int n = 0; while (buf[n] >= 0x20 && buf[n] < 0x7f) n++;
    if (n >= 3 && (buf[n] == 0 || n == (int)got)) { fprintf(stderr, " \"%.*s\"", n, buf); return; }
    // Game string object {char* pointer, u64 length, u64 capacity|top bit} (the path argument of 0xdf67f0 FJSONUtils has exactly this layout)
    if (got >= 24) {
        uint64_t ptr, len; memcpy(&ptr, buf, 8); memcpy(&len, buf + 8, 8);
        char t[96]; got = 0;
        if (len >= 3 && len < sizeof t && !vm_read_overwrite(mach_task_self(), ptr, len, (vm_address_t)t, &got) && got == len) {
            int k = 0; while (k < (int)len && t[k] >= 0x20 && t[k] < 0x7f) k++;
            if (k == (int)len) fprintf(stderr, " S\"%.*s\"", (int)len, t);
        }
    }
}
// Mac supplies an async-signal-safe bridge to the native state reporter.
__attribute__((weak)) void front_mcsm_scene_state(unsigned episode, int entered) { (void)episode; (void)entered; }

// MCSM's Scene::GetName returns this+0xe0. Symbol(String const&) confirms
// the short-string tag in byte 0 and the long-string pointer at +0x10.
static void mcsm_scene_lifecycle(ucontext_t *uc, int entered) {
    uint64_t scene = uc->uc_mcontext->__ss.__x[19];
    unsigned char header[24];
    vm_size_t got = 0;
    if (scene < 0x1000 ||
        vm_read_overwrite(mach_task_self(), scene + 0xe0, sizeof header, (vm_address_t)header, &got) ||
        got != sizeof header) return;

    char name[128];
    size_t len = header[0] >> 1;
    if (header[0] & 1) {
        uint64_t stored_len, ptr;
        memcpy(&stored_len, header + 8, sizeof stored_len);
        memcpy(&ptr, header + 16, sizeof ptr);
        if (!stored_len || stored_len >= sizeof name || ptr < 0x1000 ||
            vm_read_overwrite(mach_task_self(), ptr, stored_len, (vm_address_t)name, &got) ||
            got != stored_len) return;
        len = (size_t)stored_len;
    } else {
        if (!len || len >= sizeof header - 1) return;
        memcpy(name, header + 1, len);
    }
    for (size_t j = 0; j < len; ++j) {
        unsigned char ch = name[j];
        if (ch < 0x20 || ch >= 0x7f || ch == '"' || ch == '\\') return;
    }
    uint64_t active;
    if (!rd64(scene + 0xd8, &active) || !(active & 0xff)) return;
    LOG("MCSM scene trace: ns=%llu event=%s frame=%llu scene=\"%.*s\"",
        (unsigned long long)(now_ns() - g_t0_ns), entered ? "scene_registered" : "scene_deactivating",
        (unsigned long long)dm_guest_frame(), (int)len, name);

    // A registered scene can be UI or a background reference. Report
    // only the primary scenes selected for the replay routes.
    static const char fortress[] = "adv_jungleFortressNight.scene";
    static const char treehouse[] = "adv_forestTreehouse.scene";
    if (len == sizeof fortress - 1 && !memcmp(name, fortress, len))
        front_mcsm_scene_state(5, entered);
    else if (len == sizeof treehouse - 1 && !memcmp(name, treehouse, len))
        front_mcsm_scene_state(1, entered);
}

static void mcsm_scene_enter(ucontext_t *uc) { mcsm_scene_lifecycle(uc, 1); }
static void mcsm_scene_exit(ucontext_t *uc) { mcsm_scene_lifecycle(uc, 0); }

// DM_PROBE_DUMP=module:offset:length[:file]: on the first hit of any probe, write that range of guest memory to a file (default run/platform/probe_dump.bin)
static void probe_dump_once(void) {
    static int done; const char *e = getenv("DM_PROBE_DUMP"); if (done || !e) return; done = 1;
    char spec[512]; strlcpy(spec, e, sizeof spec);
    char *mod = strtok(spec, ":"), *o = strtok(NULL, ":"), *n = strtok(NULL, ":"), *f = strtok(NULL, ":");
    module_t *m = NULL; for (int i = 0; i < g_nmod; i++) if (mod && !strcmp(g_mod[i].name, mod)) m = &g_mod[i];
    if (!m || !o || !n) { LOG("DM_PROBE_DUMP format: module:offset:length[:file]"); return; }
    char def[512]; snprintf(def, sizeof def, "%s%s/run/platform/probe_dump.bin", getenv("DM_ROOT") ?: getenv("HOME"), getenv("DM_ROOT") ? "" : "/dm-work");
    FILE *fp = fopen(f ? f : def, "wb"); if (!fp) return;
    fwrite(m->base + strtoull(o, 0, 16), 1, strtoull(n, 0, 16), fp); fclose(fp);
    LOG("probe dump %s+%s length %s → %s", mod, o, n, f ? f : def);
}
extern void dm_mcsm_deflate_entry(void);
extern void dm_mcsm_tinfl_entry(void);
static uint64_t g_mcsm_deflate_at, g_mcsm_tinfl_at;
static uint64_t mcsm_helper, mcsm_async_return, mcsm_original_helper, mcsm_chapter_copy;
// Signal-handler-safe, bounded set of observed decompression job addresses.
// Addresses may be reused: records remain candidates, not lifetime proof.
static uint64_t g_resource_submit_at, g_resource_perform_at, g_resource_signal_at, g_resource_release_at;
static _Atomic uint64_t g_resource_jobs[2048];
static _Atomic unsigned g_resource_job_next;
// Diagnostic ranges are observations only; pointer reuse can create false
// matches. The bounded array and atomic publication are signal-handler safe.
static struct { _Atomic uint64_t lo,hi; } g_resource_ranges[256];
static _Atomic unsigned g_resource_range_next;
static _Atomic int g_resource_range_enabled;
static uint64_t g_resource_stream_dtor1, g_resource_stream_dtor2, g_resource_cachefree_at, g_resource_cachealloc_return_at, g_resource_heapfree_at, g_resource_heapcommit_at, g_resource_heapafter_at;
void dm_resource_track_range(const void *ptr,size_t size) {
    uint64_t lo=(uint64_t)(uintptr_t)ptr;
    if (!atomic_load(&g_resource_range_enabled) || !lo || !size || lo>UINT64_MAX-size) return;
    unsigned i=atomic_fetch_add(&g_resource_range_next,1)%256;
    atomic_store(&g_resource_ranges[i].lo,0); atomic_store(&g_resource_ranges[i].hi,lo+size); atomic_store(&g_resource_ranges[i].lo,lo);
}
static int resource_range_contains(uint64_t ptr) {
    for (unsigned k=0;k<256;k++) {
        uint64_t lo=atomic_load(&g_resource_ranges[k].lo),hi=atomic_load(&g_resource_ranges[k].hi);
        if (lo && hi>lo && ptr>=lo && ptr<hi) return 1;
    }
    return 0;
}
static int resource_stream_match(uint64_t obj,uint64_t *page_out,uint64_t *range_out,uint64_t *size_out) {
    uint8_t fields[32]; vm_size_t got=0;
    if (vm_read_overwrite(mach_task_self(),obj+0x30,sizeof fields,(vm_address_t)fields,&got) || got!=sizeof fields) return 0;
    uint32_t count; uint64_t table,bytes; memcpy(&count,fields,4); memcpy(&table,fields+8,8); memcpy(&bytes,fields+24,8);
    if (!count || count>4096 || !table || bytes<4096 || bytes>(16u<<20)) return 0;
    for (uint32_t i=0;i<count;i++) {
        uint64_t page=0; got=0;
        if (vm_read_overwrite(mach_task_self(),table+(uint64_t)i*8,8,(vm_address_t)&page,&got) || got!=8 || !page || page>UINT64_MAX-bytes) continue;
        for(unsigned k=0;k<256;k++) {
            uint64_t lo=atomic_load(&g_resource_ranges[k].lo),hi=atomic_load(&g_resource_ranges[k].hi);
            if (lo && hi>lo && page<hi && lo<page+bytes) { *page_out=page; *range_out=lo; *size_out=bytes; return 1; }
        }
    }
    return 0;
}
// Only selected chapter transfers participate in the lifecycle trace.
static struct {
    _Atomic uintptr_t parent, child, destination;
    _Atomic uint64_t serial;
} chapter_trace[16];
static _Thread_local int chapter_submit = -1;
static _Thread_local uint64_t chapter_free_serial;
static _Thread_local uintptr_t chapter_free_pointer;
static uint64_t chapter_child_at, chapter_signal_at, chapter_free_at, chapter_freed_at;

static uint64_t menu_submit_at, menu_parent_at, menu_parent_return, menu_read_return, menu_worker_at;
static uint64_t scene_signal_at;
static uintptr_t menu_probe_slot[5];
static _Atomic int menu_arm;
static _Atomic uintptr_t menu_parent, menu_texture;
static _Thread_local uintptr_t menu_submitting_texture;
static int menu_wait;
static int scene_trace;
static _Atomic unsigned scene_dropped;
static struct {
    _Atomic uintptr_t parent, texture;
} scene_jobs[64];

static void scene_job_submit(uintptr_t parent, uintptr_t texture) {
    if (parent <= 1) return;
    for (size_t i = 0; i < sizeof scene_jobs / sizeof scene_jobs[0]; i++) {
        uintptr_t empty = 0;
        if (!atomic_compare_exchange_strong(&scene_jobs[i].parent, &empty, 1)) continue;
        atomic_store(&scene_jobs[i].texture, texture);
        fprintf(stderr, "[dm] MCSM scene: submit parent=%p texture=%p [%0.4fs]\n",
                (void *)parent, (void *)texture, (now_ns() - g_t0_ns) / 1e9);
        atomic_store(&scene_jobs[i].parent, parent);
        return;
    }
    if (!atomic_fetch_add(&scene_dropped, 1))
        fprintf(stderr, "[dm] MCSM scene: tracking table full, request skipped\n");
}

static void scene_job_signal(uintptr_t parent) {
    if (parent <= 1) return;
    for (size_t i = 0; i < sizeof scene_jobs / sizeof scene_jobs[0]; i++) {
        uintptr_t expected = parent;
        if (!atomic_compare_exchange_strong(&scene_jobs[i].parent, &expected, 1)) continue;
        uintptr_t texture = atomic_load(&scene_jobs[i].texture);
        uint32_t result;
        memcpy(&result, (const void *)(parent + 0x10), sizeof result);
        fprintf(stderr, "[dm] MCSM scene: signal parent=%p texture=%p result=%u [%0.4fs]\n",
                (void *)parent, (void *)texture, result, (now_ns() - g_t0_ns) / 1e9);
        atomic_store(&scene_jobs[i].parent, 0);
        return;
    }
}

void dm_mcsm_menu_arm(void) {
    if (!atomic_load(&menu_parent)) atomic_store(&menu_arm, 1);
}

__attribute__((used)) static void menu_worker_hold(const void *job) {
    LOG("MCSM menu: worker ready parent=%p texture=%p [%0.4fs]", job,
        (void *)atomic_load(&menu_texture), (now_ns() - g_t0_ns) / 1e9);
    if (menu_wait) {
        const uint64_t deadline = now_ns() + 2000000000ull;
        const struct timespec interval = { .tv_nsec = 5000000 };
        while (now_ns() < deadline) nanosleep(&interval, NULL);
    }
    LOG("MCSM menu: worker release parent=%p [%0.4fs]", job, (now_ns() - g_t0_ns) / 1e9);
}

extern void dm_mcsm_menu_worker_entry(void);
// This site follows a guest ABI call. Preserve the live return value and
// resume the original MOV before the dedicated worker publishes completion.
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_menu_worker_entry\n"
        "_dm_mcsm_menu_worker_entry:\n"
        "sub sp, sp, #32\nstp x0, x17, [sp]\nstr x30, [sp,#16]\n"
        "mov x0, x23\nadrp x16, _menu_worker_hold@PAGE\n"
        "add x16, x16, _menu_worker_hold@PAGEOFF\nbl _dm_bigstack_enter\n"
        "ldr x30, [sp,#16]\nldp x0, x17, [sp]\nadd sp, sp, #32\nbr x17\n");

int dm_mcsm_trace_begin(const void *parent, const void *destination, uint64_t serial) {
    if (!chapter_child_at) return -1;
    for (int i = 0; i < 16; i++) {
        uintptr_t empty = 0;
        if (!atomic_compare_exchange_strong(&chapter_trace[i].parent, &empty, 1)) continue;
        atomic_store(&chapter_trace[i].child, 0);
        atomic_store(&chapter_trace[i].destination, (uintptr_t)destination);
        atomic_store(&chapter_trace[i].serial, serial);
        atomic_store(&chapter_trace[i].parent, (uintptr_t)parent);
        chapter_submit = i;
        LOG("MCSM lifecycle: ser=%llu submit parent=%p original=%p", (unsigned long long)serial, parent, destination);
        return i;
    }
    LOG("MCSM lifecycle: tracking table full, request skipped");
    return -1;
}

void dm_mcsm_trace_submitted(void) { chapter_submit = -1; }

uint64_t dm_mcsm_trace_serial(const void *parent) {
    if (!chapter_child_at) return 0;
    for (int i = 0; i < 16; i++)
        if (atomic_load(&chapter_trace[i].parent) == (uintptr_t)parent)
            return atomic_load(&chapter_trace[i].serial);
    return 0;
}

void dm_mcsm_trace_end(const void *parent) {
    if (!chapter_child_at) return;
    for (int i = 0; i < 16; i++) {
        uintptr_t expected = (uintptr_t)parent;
        if (atomic_compare_exchange_strong(&chapter_trace[i].parent, &expected, 0)) return;
    }
}

static uint64_t chapter_trace_hit(uint64_t pc, const _STRUCT_ARM_THREAD_STATE64 *ss) {
    if (pc == chapter_child_at && chapter_submit >= 0) {
        atomic_store(&chapter_trace[chapter_submit].child, ss->__x[23]);
        return atomic_load(&chapter_trace[chapter_submit].serial);
    }
    if (pc == chapter_freed_at) {
        uint64_t serial = ss->__x[19] == chapter_free_pointer ? chapter_free_serial : 0;
        chapter_free_serial = 0;
        return serial;
    }
    if (pc == chapter_free_at) chapter_free_serial = 0;
    for (int i = 0; i < 16; i++) {
        uintptr_t parent = atomic_load(&chapter_trace[i].parent);
        if (parent <= 1) continue;
        uint64_t serial = atomic_load(&chapter_trace[i].serial);
        if (pc == chapter_signal_at &&
            (ss->__x[1] == parent || ss->__x[1] == atomic_load(&chapter_trace[i].child)))
            return serial;
        if (pc == chapter_free_at && ss->__x[1] == atomic_load(&chapter_trace[i].destination)) {
            chapter_free_serial = serial;
            chapter_free_pointer = ss->__x[1];
            return serial;
        }
    }
    return 0;
}

static int probe_hit(ucontext_t *uc) {   // Registered by probe_install with the SIGTRAP branch of crash.c
    uint64_t pc = uc->uc_mcontext->__ss.__pc;
    if (pc && menu_worker_at) {
        _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
        if (pc == menu_submit_at) {
            if (atomic_load(&menu_arm)) {
                uint32_t length;
                memcpy(&length, (const void *)(uintptr_t)(ss->__sp + 0x40), sizeof length);
                if (scene_trace || (length == 0x100000 && atomic_exchange(&menu_arm, 0)))
                    menu_submitting_texture = ss->__x[19];
            }
            ss->__pc = menu_probe_slot[0];
            return 1;
        }
        if (pc == menu_read_return) {
            menu_submitting_texture = 0;
            ss->__pc = menu_probe_slot[1];
            return 1;
        }
        if (pc == menu_parent_at) {
            if (menu_submitting_texture && ss->__lr == menu_parent_return) {
                if (scene_trace) {
                    scene_job_submit(ss->__x[1], menu_submitting_texture);
                } else {
                    atomic_store(&menu_texture, menu_submitting_texture);
                    atomic_store(&menu_parent, ss->__x[1]);
                }
                menu_submitting_texture = 0;
            }
            ss->__pc = menu_probe_slot[2];
            return 1;
        }
        if (pc == scene_signal_at) {
            scene_job_signal(ss->__x[1]);
            ss->__pc = menu_probe_slot[4];
            return 1;
        }
        if (pc == menu_worker_at) {
            ss->__pc = menu_probe_slot[3];
            if (ss->__x[0] != ss->__x[23] && ss->__x[23] &&
                ss->__x[23] == atomic_load(&menu_parent)) {
                atomic_store(&menu_parent, 1);
                ss->__x[17] = menu_probe_slot[3];
                ss->__pc = (uintptr_t)dm_mcsm_menu_worker_entry;
            }
            return 1;
        }
    }
    if (pc == g_mcsm_tinfl_at && pc) { uc->uc_mcontext->__ss.__pc = (uint64_t)dm_mcsm_tinfl_entry; return 1; }
    if (pc == g_mcsm_deflate_at && pc) { uc->uc_mcontext->__ss.__pc = (uint64_t)dm_mcsm_deflate_entry; return 1; }
    if (pc && pc == mcsm_chapter_copy) {
        uc->uc_mcontext->__ss.__lr = pc + 4;
        uc->uc_mcontext->__ss.__pc = (uintptr_t)dm_mcsm_chapter_copy_entry;
        return 1;
    }
    if (pc && pc == mcsm_helper) {
        _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss;
        // Restrict the stack/ABI adapter to the verified async caller. All
        // other reads continue directly at the saved first instruction.
        ss->__pc = mcsm_original_helper;
        if (ss->__lr == mcsm_async_return &&
            (uint32_t)ss->__x[4] == 65536 && ss->__x[6] &&
            (dm_mcsm_texture_range_matches((unsigned)ss->__x[2], (unsigned)ss->__x[5], (unsigned)ss->__x[1], NULL, NULL) ||
             (ss->__x[1] == 2728 && dm_mcsm_chapter_range((unsigned)ss->__x[2], (unsigned)ss->__x[5], NULL, NULL, NULL)))) {
            ss->__x[17] = mcsm_original_helper;
            ss->__pc = (uint64_t)dm_mcsm_texture_read_entry;
        }
        return 1;
    }
    if (pc && (pc==g_resource_submit_at || pc==g_resource_perform_at)) {
        uint64_t job=uc->uc_mcontext->__ss.__x[pc==g_resource_submit_at ? 21 : 0];
        if (job) atomic_store_explicit(&g_resource_jobs[atomic_fetch_add_explicit(&g_resource_job_next,1,memory_order_relaxed)%2048],job,memory_order_relaxed);
    }
    if (pc && (((pc==g_resource_cachefree_at || pc==g_resource_heapfree_at) && !resource_range_contains(uc->uc_mcontext->__ss.__x[1])) ||
               (pc==g_resource_cachealloc_return_at && !resource_range_contains(uc->uc_mcontext->__ss.__x[0])) ||
               ((pc==g_resource_heapcommit_at || pc==g_resource_heapafter_at) && !resource_range_contains(uc->uc_mcontext->__ss.__x[19]))))
        for(int i=0;i<g_nprobe;i++) if(g_probe[i].at==pc) {uc->uc_mcontext->__ss.__pc=(uint64_t)g_probe[i].slot;return 1;}
    if (pc && (pc==g_resource_stream_dtor1 || pc==g_resource_stream_dtor2)) {
        uint64_t page=0,range=0,bytes=0;
        if (!resource_stream_match(uc->uc_mcontext->__ss.__x[0],&page,&range,&bytes))
            for(int i=0;i<g_nprobe;i++) if(g_probe[i].at==pc) {uc->uc_mcontext->__ss.__pc=(uint64_t)g_probe[i].slot;return 1;}
    }
    if (pc && (pc==g_resource_signal_at || pc==g_resource_release_at)) {
        uint64_t job=uc->uc_mcontext->__ss.__x[pc==g_resource_signal_at ? 1 : 0]; int observed=0;
        for (int k=0;k<2048 && !observed;k++) observed=job && atomic_load_explicit(&g_resource_jobs[k],memory_order_relaxed)==job;
        if (!observed) for(int i=0;i<g_nprobe;i++) if(g_probe[i].at==pc) {uc->uc_mcontext->__ss.__pc=(uint64_t)g_probe[i].slot;return 1;}
    }
    int lifecycle = pc && (pc == chapter_child_at || pc == chapter_signal_at ||
                           pc == chapter_free_at || pc == chapter_freed_at);
    uint64_t lifecycle_serial = lifecycle ? chapter_trace_hit(pc, &uc->uc_mcontext->__ss) : 0;
    for (int i = 0; i < g_nprobe; i++) if (g_probe[i].at == pc) {
        if (lifecycle && !lifecycle_serial) {
            uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot;
            return 1;
        }
        if (g_probe[i].fn) { g_probe[i].hits++; g_probe[i].fn(uc); uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot; return 1; }
        uint64_t frame = dm_guest_frame();
        if (g_probe_every && frame >= g_probe_frame_first && frame <= g_probe_frame_last && ++g_probe[i].seen % g_probe_every) { uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot; return 1; }
        if (frame < g_probe_frame_first || frame > g_probe_frame_last || (g_probe_limit && g_probe[i].hits >= g_probe_limit)) {
            uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot; return 1;
        }
        if (g_probe[i].freg >= 0) {   // ?xN=value / ?[xN+offset]=value: pass through silently when it does not match
            uint64_t v = uc->uc_mcontext->__ss.__x[g_probe[i].freg]; vm_size_t g = 0;
            if (g_probe[i].foff >= 0 && vm_read_overwrite(mach_task_self(), v + g_probe[i].foff, 8, (vm_address_t)&v, &g)) v = ~g_probe[i].fval;
            if (v != g_probe[i].fval) { uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot; return 1; }
        }
        if (g_probe[i].hreg >= 0 && g_hw.want) {   // !xN with DM_PROBE_HEAPNAME: report only hits on heaps of that name
            char nm[128]; probe_heapname(uc->uc_mcontext->__ss.__x[g_probe[i].hreg], nm, sizeof nm);
            if (!strstr(nm, g_hw.want)) { uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot; return 1; }
        }
        probe_dump_once();
        flockfile(stderr);   // One block per hit when threads hit at once
        { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void); ++g_probe[i].hits; fprintf(stderr, "[dm] PROBE %s #%u [%.4fs] F=%llu T=%x", g_probe[i].name, g_probe_every ? g_probe[i].seen : g_probe[i].hits, (now_ns() - g_t0_ns) / 1e9, (unsigned long long)frame, thr_cur_handle()); }
        if (lifecycle_serial) fprintf(stderr, " ser=%llu", (unsigned long long)lifecycle_serial);
        for (int r = 0; r < 8; r++) { uint64_t v = uc->uc_mcontext->__ss.__x[r]; fprintf(stderr, " x%d=%#llx", r, v); probe_str(v); }
        for (int r = 19; r < 24; r++) fprintf(stderr, " x%d=%#llx", r, uc->uc_mcontext->__ss.__x[r]);
        if (getenv("DM_PROBE_ALL") || getenv("DM_MCSM_RESOURCE_TRACE") || getenv("DM_MCSM_TEXTURE_TRACE")) for (int r = 8; r < 19; r++) fprintf(stderr, " x%d=%#llx", r, uc->uc_mcontext->__ss.__x[r]);   // also print x8–x18
        fprintf(stderr, " lr=%#llx", uc->uc_mcontext->__ss.__lr);
        { uint64_t x8 = uc->uc_mcontext->__ss.__x[8]; Dl_info di; fprintf(stderr, " x8=%#llx", x8);   // x8: indirect call targets are often here (probe placed before blr x8)
          if (dladdr((void *)x8, &di) && di.dli_sname) fprintf(stderr, " (%s+%#lx)", di.dli_sname, (unsigned long)(x8 - (uint64_t)di.dli_saddr)); }
        if (g_probe[i].dump >= 0) {
            uint8_t b[16]; vm_size_t got = 0;
            int dr = (g_probe[i].dump >> 25) & 31;                                    // @xN+offset: based on xN
            uint64_t at = uc->uc_mcontext->__ss.__x[dr] + (g_probe[i].dump & 0xffffff);
            if (g_probe[i].dump & 0x1000000) { uint64_t p = 0; vm_size_t g = 0; if (!vm_read_overwrite(mach_task_self(), at, 8, (vm_address_t)&p, &g) && p) at = p + g_probe[i].dpost; else at = 0; }   // @*offset[+post]: dereference first, then dump (post bytes further on)
            if (at && !vm_read_overwrite(mach_task_self(), at, 16, (vm_address_t)b, &got) && got == 16) {
                fprintf(stderr, " [%sx%d+%#lx]", (g_probe[i].dump & 0x1000000) ? "*" : "", dr, g_probe[i].dump & 0xffffff);
                if (g_probe[i].dpost) fprintf(stderr, "+%#lx", g_probe[i].dpost);
                fputc('=', stderr); for (int k = 0; k < 16; k++) fprintf(stderr, "%02x", b[k]); }
        }
        if (pc==g_resource_stream_dtor1 || pc==g_resource_stream_dtor2) {
            uint64_t page=0,range=0,bytes=0;
            if (resource_stream_match(uc->uc_mcontext->__ss.__x[0],&page,&range,&bytes))
                fprintf(stderr," [tracked_page=%#llx tracked_range=%#llx page_size=%llu]",(unsigned long long)page,(unsigned long long)range,(unsigned long long)bytes);
        }
        fputc('\n', stderr);
        if (g_probe[i].hreg >= 0) probe_heapwalk(uc->uc_mcontext->__ss.__x[g_probe[i].hreg]);
        dm_backtrace(uc->uc_mcontext->__ss.__fp);
        funlockfile(stderr);
        uc->uc_mcontext->__ss.__pc = (uint64_t)g_probe[i].slot;
        return 1;
    }
    return 0;
}
static uint32_t *g_slots; static int g_slots_sealed;
static void probe_add(module_t *m, uint64_t off, long dump, probe_fn fn) {
    if (g_nprobe >= MAX_PROBE) die("too many probes");
    if (!g_slots) g_slots = mmap(NULL, PROBE_SLOT_MAP_SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    uint64_t at = (uint64_t)m->base + off;
    uint32_t *w = (uint32_t *)at, *sl = g_slots + g_nprobe * PROBE_SLOT_WORDS;
    sl[0] = *w;                                  // Original instruction
    sl[1] = 0x58000050;                          // ldr x16, #8
    sl[2] = 0xD61F0200;                          // br x16
    *(uint64_t *)(sl + 3) = at + 4;
    uint64_t pg = at & ~0x3FFFull;
    if (mprotect((void *)pg, 0x4000, PROT_READ | PROT_WRITE)) die("probe mprotect");
    *w = 0xD43E0000;                             // brk #0xf000
    mprotect((void *)pg, 0x4000, PROT_READ | PROT_EXEC);
    sys_icache_invalidate(w, 4);
    g_probe[g_nprobe].at = at; g_probe[g_nprobe].slot = sl; g_probe[g_nprobe].dump = dump; g_probe[g_nprobe].fn = fn; g_probe[g_nprobe].freg = -1; g_probe[g_nprobe].hreg = -1;
    snprintf(g_probe[g_nprobe].name, sizeof g_probe[0].name, "%s+%#llx", m->name, off);
    LOG("probe %s (original instruction %08x)", g_probe[g_nprobe].name, sl[0]);
    g_nprobe++;
}

// DM_PROBE_WATCH=<address>[+<length>] (hex guest address, length 8 by default): who writes these bytes, without a debugger. Their host page is write-protected for good once it is writable,
// and every store that faults on it is carried out by the fault handler through a writable alias of the page (STR / STUR / STP of general and SIMD registers in their immediate, pre- and
// post-index forms, register-offset STR, DC ZVA), so a burst of stores to a busy page cannot slip past. A store reaching the watched bytes prints the thread, pc, lr, the store address,
// the old and new values and a backtrace. Any other instruction (atomics, exclusives) is logged once per pc and the page is unprotected for it, then protected again a millisecond later
// (a store in that millisecond goes unseen). STEINS;GATE RE:BOOT: the engine object's page takes bursts of stores every frame, and a watch that unprotected the page for each fault missed
// the one that matters; this one found it at once (main+0x389e90, a setter its start-up code calls with 0: the game renders 1280x720 docked by its own choice)
static uint64_t g_wat, g_wlen, g_wpg, g_wpsz; static uint8_t *g_walias; static _Atomic int g_warmed;
static void watch_where(const char *tag, uint64_t a) {
    module_t *m = module_of((void *)a); Dl_info di;
    if (m) fprintf(stderr, " %s=%s+%#llx", tag, m->name, (unsigned long long)(a - (uint64_t)m->base));
    else if (dladdr((void *)a, &di) && di.dli_sname) fprintf(stderr, " %s=%s+%#lx", tag, di.dli_sname, (unsigned long)(a - (uint64_t)di.dli_saddr));
    else fprintf(stderr, " %s=%#llx", tag, (unsigned long long)a);
}
static uint64_t watch_val(void) { uint64_t v = 0; memcpy(&v, (void *)g_wat, g_wlen < 8 ? g_wlen : 8); return v; }
// Decode the store at pc: its address, size and data (up to 64 bytes); the base register write-back (wb: register number, value) for pre- and post-index forms. 0 when not a decodable store
static int watch_decode(ucontext_t *uc, uint32_t in, uint64_t *ea, unsigned *len, uint8_t *data, int *wb, uint64_t *wbv) {
    _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss; _STRUCT_ARM_NEON_STATE64 *ns = &uc->uc_mcontext->__ns;
#define XN(r) ((r) == 31 ? ss->__sp : (r) == 29 ? ss->__fp : (r) == 30 ? ss->__lr : ss->__x[r])        // base register: 31 = sp
#define XT(r) ((r) == 31 ? 0 : (r) == 29 ? ss->__fp : (r) == 30 ? ss->__lr : ss->__x[r])                // data register: 31 = zero
    unsigned rt = in & 31, rn = (in >> 5) & 31, v = (in >> 26) & 1; *wb = -1;
    if ((in & 0xffffffe0) == 0xd50b7420) {                        // DC ZVA: zero the 64-byte block
        *ea = XT(rt) & ~63ull; *len = 64; memset(data, 0, 64); return 1; }
    if ((in & 0x3a000000) == 0x28000000) {                                                               // STP / STNP: opc 101 V 0 type L imm7
        if (in & (1u << 22)) return 0;                                                                   // LDP
        unsigned opc = in >> 30, type = (in >> 23) & 3, sz = v ? 4u << opc : (opc & 2 ? 8 : 4);
        if ((!v && opc == 1) || opc == 3) return 0;                                                      // STGP / LDPSW, reserved
        int64_t imm = ((int64_t)(int32_t)(in << 10) >> 25) * (int64_t)sz; uint64_t base = XN(rn);
        *ea = type == 1 ? base : base + imm; *len = 2 * sz;
        unsigned r2 = (in >> 10) & 31;
        if (v) { memcpy(data, &ns->__v[rt], sz); memcpy(data + sz, &ns->__v[r2], sz); }
        else { uint64_t a = XT(rt), b = XT(r2); memcpy(data, &a, sz); memcpy(data + sz, &b, sz); }
        if (type == 1 || type == 3) { *wb = (int)rn; *wbv = base + imm; }
        return 1;
    }
    if ((in & 0x3b000000) == 0x39000000 || (in & 0x3b200000) == 0x38000000 || (in & 0x3b200c00) == 0x38200800) {   // STR (unsigned offset) / STUR, STR pre / post / STR (register)
        unsigned size = in >> 30, opc = (in >> 22) & 3, sz;
        if (v) { if (opc == 0) sz = 1u << size; else if (opc == 2 && size == 0) sz = 16; else return 0; }
        else { if (opc != 0) return 0; sz = 1u << size; }
        uint64_t base = XN(rn), addr;
        if ((in & 0x3b000000) == 0x39000000) addr = base + (uint64_t)((in >> 10) & 0xfff) * sz;          // unsigned offset
        else if (!(in & (1u << 21))) {                                                                   // imm9: unscaled, post (01), pre (11)
            int64_t imm = (int64_t)(int32_t)(in << 11) >> 23; unsigned k = (in >> 10) & 3;
            if (k == 2) return 0;                                                                        // STTR
            addr = k == 1 ? base : base + imm;
            if (k == 1 || k == 3) { *wb = (int)rn; *wbv = base + imm; }
        } else {                                                                                         // register offset: option (15:13), S (12)
            unsigned rm = (in >> 16) & 31, opt = (in >> 13) & 7, s = (in >> 12) & 1; uint64_t x = XT(rm);
            if (opt == 2) x = (uint32_t)x; else if (opt == 6) x = (uint64_t)(int64_t)(int32_t)x; else if (opt != 3 && opt != 7) return 0;
            addr = base + (s ? x << __builtin_ctz(sz) : x);
        }
        *ea = addr; *len = sz;
        if (v) memcpy(data, &ns->__v[rt], sz); else { uint64_t a = XT(rt); memcpy(data, &a, sz); }
        return 1;
    }
    return 0;
#undef XN
#undef XT
}
static int watch_fault(void *addr, int is_write, void *ucv) {
    uint64_t a = (uint64_t)addr;
    if (!is_write || !g_wat || a < g_wpg || a >= g_wpg + g_wpsz) return 0;
    ucontext_t *uc = ucv; uint64_t pc = uc->uc_mcontext->__ss.__pc, ea = 0, wbv = 0; unsigned len = 0; int wb = -1; uint8_t data[64];
    if (g_walias && watch_decode(uc, *(uint32_t *)pc, &ea, &len, data, &wb, &wbv)) {
        int hit = ea < g_wat + g_wlen && ea + len > g_wat; uint64_t old = hit ? watch_val() : 0;
        for (unsigned i = 0; i < len; i++) {   // bytes in the watched page go through the alias; a store crossing into the next page writes the rest directly
            uint64_t b = ea + i;
            if (b >= g_wpg && b < g_wpg + g_wpsz) g_walias[b - g_wpg] = data[i]; else *(volatile uint8_t *)b = data[i];
        }
        if (wb >= 0) { if (wb == 31) uc->uc_mcontext->__ss.__sp = wbv; else if (wb == 29) uc->uc_mcontext->__ss.__fp = wbv; else if (wb == 30) uc->uc_mcontext->__ss.__lr = wbv; else uc->uc_mcontext->__ss.__x[wb] = wbv; }
        uc->uc_mcontext->__ss.__pc = pc + 4;
        if (hit) {
            flockfile(stderr);
            { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void);
              fprintf(stderr, "[dm] WATCH %#llx [%.4fs] T=%x store of %u bytes at %#llx: %#llx → %#llx", (unsigned long long)g_wat, (now_ns() - g_t0_ns) / 1e9, thr_cur_handle(), len, (unsigned long long)ea, (unsigned long long)old, (unsigned long long)watch_val()); }
            watch_where("pc", pc); watch_where("lr", uc->uc_mcontext->__ss.__lr); fputc('\n', stderr);
            dm_backtrace(uc->uc_mcontext->__ss.__fp);
            funlockfile(stderr);
        }
        return 1;
    }
    // Exclusive and atomic stores (STXR / STLXR / STLR / STXP, CAS, SWP, LD<op>) address [Xn] with no offset: one that reaches the watched bytes is reported like a store, every time
    // (its new value lands when it runs on the unprotected page). Tears of the Kingdom's memory-shortage flag is set by such a store, and the page it lies on takes many of them
    { uint32_t in = *(uint32_t *)pc; int ex = (in & 0x3f000000) == 0x08000000, at = (in & 0x3f200c00) == 0x38200000;   // exclusive class (CAS / CASP among them); LD<op> / SWP
      if (ex || at) {
          _STRUCT_ARM_THREAD_STATE64 *ss = &uc->uc_mcontext->__ss; unsigned rn = (in >> 5) & 31, sz = 1u << (in >> 30);
          uint64_t base = rn == 31 ? ss->__sp : rn == 29 ? ss->__fp : rn == 30 ? ss->__lr : ss->__x[rn];
          if ((in & 0xbfa00000) == 0x88200000) sz *= 2;   // STXP / STLXP: a register pair
          if (base < g_wat + g_wlen && base + sz > g_wat) {
              flockfile(stderr);
              { extern uint64_t g_t0_ns; uint64_t now_ns(void); uint32_t thr_cur_handle(void);
                fprintf(stderr, "[dm] WATCH %#llx [%.4fs] T=%x %s store of %u bytes at %#llx (instruction %08x, not emulated), value before %#llx", (unsigned long long)g_wat, (now_ns() - g_t0_ns) / 1e9, thr_cur_handle(),
                        ex ? "exclusive" : "atomic", sz, (unsigned long long)base, in, (unsigned long long)watch_val()); }
              watch_where("pc", pc); watch_where("lr", ss->__lr); fputc('\n', stderr);
              dm_backtrace(ss->__fp);
              funlockfile(stderr);
          }
      } }
    { static uint64_t seen[16]; static _Atomic int ns; int k = 0, n = atomic_load(&ns);   // not a store form the handler carries out: let it run on an unprotected page
      while (k < n && k < 16 && seen[k] != pc) k++;
      if (k == n && n < 16) { seen[atomic_fetch_add(&ns, 1) & 15] = pc; flockfile(stderr); fprintf(stderr, "[dm] WATCH: instruction %08x not emulated, page unprotected for it:", *(uint32_t *)pc); watch_where("pc", pc); fputc('\n', stderr); funlockfile(stderr); } }
    mprotect((void *)g_wpg, g_wpsz, PROT_READ | PROT_WRITE); atomic_store(&g_warmed, 0);
    return 1;
}
static uint64_t g_wrel; static int g_wheap;   // heap+<offset>: the address is that far past the guest heap's base, resolved once the game opens its heap
static void *watch_arm(void *p) {
    (void)p;
    for (;;) {
        if (g_wheap && !g_wat) {
            uint64_t hb = 0; dm_guest_heap_range(&hb, NULL); if (!hb) { usleep(1000); continue; }
            g_wpg = (hb + g_wrel) & ~(g_wpsz - 1); g_wat = hb + g_wrel;
            LOG("write watch on heap %#llx + %#llx = %#llx", (unsigned long long)hb, (unsigned long long)g_wrel, (unsigned long long)g_wat);
        }
        if (g_wat && !atomic_load(&g_warmed)) {
            mach_vm_address_t ra = g_wpg; mach_vm_size_t rs = 0; vm_region_basic_info_data_64_t bi; mach_msg_type_number_t cnt = VM_REGION_BASIC_INFO_COUNT_64; mach_port_t obj;
            if (!mach_vm_region(mach_task_self(), &ra, &rs, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&bi, &cnt, &obj) && ra <= g_wpg && (bi.protection & VM_PROT_WRITE)) {
                if (!g_walias) {   // a second, writable mapping of the same page, for the handler's stores
                    mach_vm_address_t al = 0; vm_prot_t cur, max;
                    if (mach_vm_remap(mach_task_self(), &al, g_wpsz, 0, VM_FLAGS_ANYWHERE, mach_task_self(), g_wpg, FALSE, &cur, &max, VM_INHERIT_NONE) == KERN_SUCCESS) g_walias = (uint8_t *)al;
                    LOG("WATCH %#llx armed, value %#llx%s", (unsigned long long)g_wat, (unsigned long long)watch_val(), g_walias ? "" : " ([RED] no alias mapping: every store unprotects the page)");
                }
                atomic_store(&g_warmed, 1); mprotect((void *)g_wpg, g_wpsz, PROT_READ); }
        }
        usleep(1000);
    }
    return NULL;
}
// DM_PROBE_POLL=<address>[+<length>] (hex guest address, up to 8 bytes, 4 by default): when even the watch above misses a write (a page that atomics keep unprotected), a host thread spins on
// the bytes and, on each change, prints old → new and dumps every guest thread with its backtrace (svc_thread_dump, the first 8 changes): the writer is still inside the code that wrote.
// Tears of the Kingdom's memory-shortage flag (a word its frame check compares with 1 and clears) lies on such a page. A suffix =<value> (hex) snapshots and dumps only the changes to that value,
// for a word that changes thousands of times before the bad store (Mario vs. Donkey Kong: a heap block's list link, rewritten by every allocation beside it, until 0x3f landed in it)
static uint64_t g_poll, g_plen, g_pval; static int g_pwant, g_pheap, g_palias;
// All threads but this one stopped at once, then their pc, lr and 8 frame-pointer frames read and printed after they run again: the writer is caught a few microseconds after its store
static void poll_snap(void) {
    enum { MT = 256, NF = 8 }; static uint64_t fr[MT][NF + 2]; static thread_act_t keep[MT];
    thread_act_array_t ths; mach_msg_type_number_t nth = 0, ns = 0; thread_act_t self = mach_thread_self();
    if (task_threads(mach_task_self(), &ths, &nth) != KERN_SUCCESS) return;
    for (mach_msg_type_number_t i = 0; i < nth && ns < MT; i++) if (ths[i] != self && thread_suspend(ths[i]) == KERN_SUCCESS) keep[ns++] = ths[i];
    for (mach_msg_type_number_t i = 0; i < ns; i++) {
        arm_thread_state64_t st; mach_msg_type_number_t n = ARM_THREAD_STATE64_COUNT; memset(fr[i], 0, sizeof fr[i]);
        if (thread_get_state(keep[i], ARM_THREAD_STATE64, (thread_state_t)&st, &n) != KERN_SUCCESS) continue;
        fr[i][0] = __darwin_arm_thread_state64_get_pc(st); fr[i][1] = __darwin_arm_thread_state64_get_lr(st);
        uint64_t fp = __darwin_arm_thread_state64_get_fp(st), w[2]; vm_size_t g;
        for (int k = 0; k < NF && fp > 0x100000000ull && !vm_read_overwrite(mach_task_self(), fp, 16, (vm_address_t)w, &g) && g == 16; k++) { fr[i][2 + k] = w[1]; fp = w[0]; }
    }
    for (mach_msg_type_number_t i = 0; i < ns; i++) thread_resume(keep[i]);
    for (mach_msg_type_number_t i = 0; i < nth; i++) mach_port_deallocate(mach_task_self(), ths[i]);
    vm_deallocate(mach_task_self(), (vm_address_t)ths, nth * sizeof *ths); mach_port_deallocate(mach_task_self(), self);
    flockfile(stderr);
    for (mach_msg_type_number_t i = 0; i < ns; i++) {   // threads with guest code anywhere in their first frames
        int guest = 0; for (int k = 0; k < NF + 2; k++) guest |= module_of((void *)fr[i][k]) != NULL;
        if (!guest) continue;
        fprintf(stderr, "[dm] POLL thread %u:", i); watch_where("pc", fr[i][0]); watch_where("lr", fr[i][1]);
        for (int k = 2; k < NF + 2 && fr[i][k]; k++) watch_where("<", fr[i][k]);
        fputc('\n', stderr);
    }
    funlockfile(stderr);
}
static void *poll_run(void *p) {
    (void)p; void svc_thread_dump(void); extern uint64_t g_t0_ns; uint64_t now_ns(void); vm_size_t got;
    uint64_t old = 0;   // read through the kernel: the address is not readable until the game maps it (the heap before SetHeapSize)
    if (g_pheap) { uint64_t hb = 0; while (dm_guest_heap_range(&hb, NULL), !hb) usleep(1000); g_poll += hb; }   // heap+<offset>
    if (g_palias) { void svc_alias_range(uint8_t **base, size_t *size); uint8_t *ab = NULL; size_t as = 0; while (svc_alias_range(&ab, &as), !ab) usleep(1000); g_poll += (uint64_t)(uintptr_t)ab; }   // alias+<offset>: memory the game maps in its alias region (PRAGMATA's physical pools)
    while (vm_read_overwrite(mach_task_self(), g_poll, g_plen, (vm_address_t)&old, &got) || got != g_plen) usleep(1000);
    LOG("POLL %#llx + %llu armed, value %#llx", (unsigned long long)g_poll, (unsigned long long)g_plen, (unsigned long long)old);
    for (int n = 0;;) {
        uint64_t v = 0;
        if (vm_read_overwrite(mach_task_self(), g_poll, g_plen, (vm_address_t)&v, &got) || v == old) continue;
        int hit = !g_pwant || v == g_pval;
        if (hit && n < 8) poll_snap();
        fprintf(stderr, "[dm] POLL %#llx [%.4fs] %#llx → %#llx\n", (unsigned long long)g_poll, (now_ns() - g_t0_ns) / 1e9, (unsigned long long)old, (unsigned long long)v);
        old = v;
        if (hit && n++ < 2) svc_thread_dump();
    }
    return NULL;
}
static void watch_install(void) {
    { const char *e = getenv("DM_PROBE_POLL");
      if (e) { char *end; g_pheap = !strncmp(e, "heap+", 5); if (g_pheap) e += 5; g_palias = !strncmp(e, "alias+", 6); if (g_palias) e += 6; g_poll = strtoull(e, &end, 16); g_plen = *end == '+' ? strtoull(end + 1, &end, 16) : 4;
               if (*end == '=') { g_pwant = 1; g_pval = strtoull(end + 1, 0, 16); }
               if ((!g_poll && !g_pheap && !g_palias) || !g_plen || g_plen > 8) die("DM_PROBE_POLL format: [heap+|alias+]<address>[+<length up to 8>][=<value>] (hex)");
               pthread_t t; pthread_create(&t, NULL, poll_run, NULL); pthread_detach(t); } }
    const char *e = getenv("DM_PROBE_WATCH"); if (!e) return;
    char *end; g_wheap = !strncmp(e, "heap+", 5);
    uint64_t at = strtoull(e + (g_wheap ? 5 : 0), &end, 16); g_wlen = *end == '+' ? strtoull(end + 1, 0, 16) : 8;
    if ((!at && !g_wheap) || !g_wlen) die("DM_PROBE_WATCH format: [heap+]<address>[+<length>] (hex)");
    g_wpsz = (uint64_t)getpagesize();
    if ((at & (g_wpsz - 1)) + g_wlen > g_wpsz) die("DM_PROBE_WATCH: the watched bytes must lie in one host page");
    if (g_wheap) { g_wrel = at; g_wpg = 0; } else { g_wat = at; g_wpg = g_wat & ~(g_wpsz - 1); }
    dm_fault_hook_register(watch_fault);
    pthread_t t; pthread_create(&t, NULL, watch_arm, NULL); pthread_detach(t);
    if (g_wheap) LOG("write watch on heap + %#llx + %#llx (resolved once the game opens its heap)", (unsigned long long)g_wrel, (unsigned long long)g_wlen);
    else LOG("write watch on %#llx + %#llx (host page %#llx)", (unsigned long long)g_wat, (unsigned long long)g_wlen, (unsigned long long)g_wpg);
}

#endif
#if TARGET_OS_IPHONE
void dm_resource_track_range(const void *ptr,size_t size) { (void)ptr; (void)size; }
#endif

// DM_CTL atrace <hex address> <bytes> (hle_hid.c): the range made inaccessible; the first access to each page after that logs who made it (pc / lr as module offsets, read or write)
// and opens the page again. Tells which code reads memory the GPU writes (PRAGMATA: the culling chain's results, read back by the game). Up to 64 ranges, 64 lines in all.
// Mac and iOS: only mprotect and the page fault hooks (crash.c), as nvn_dirty.c's write tracking; hle_hid.c's DM_CTL reader calls it on both
static struct { uint64_t lo, hi; } g_at[64]; static _Atomic int g_atn, g_atlog;
static int atrace_fault(void *addr, int is_write, void *uc_) {
    uint64_t a = (uint64_t)(uintptr_t)addr; int n = atomic_load(&g_atn);
    for (int i = 0; i < n; i++) if (a >= g_at[i].lo && a < g_at[i].hi) {
        uint64_t pg = (uint64_t)getpagesize(), p = a & ~(pg - 1);
        mprotect((void *)(uintptr_t)p, pg, PROT_READ | PROT_WRITE);
        if (atomic_fetch_add(&g_atlog, 1) < 64) { ucontext_t *uc = uc_; char b[256]; int k = snprintf(b, sizeof b, "[dm] atrace %s %#llx (range %d +%#llx):", is_write ? "write" : "read", (unsigned long long)a, i, (unsigned long long)(a - g_at[i].lo));
            uint64_t at[2] = {uc->uc_mcontext->__ss.__pc, uc->uc_mcontext->__ss.__lr};
            for (int j = 0; j < 2; j++) { module_t *m = module_of((void *)(uintptr_t)at[j]); k += m ? snprintf(b + k, sizeof b - k, " %s=%s+%#llx", j ? "lr" : "pc", m->name, (unsigned long long)(at[j] - (uint64_t)(uintptr_t)m->base)) : snprintf(b + k, sizeof b - k, " %s=%#llx", j ? "lr" : "pc", (unsigned long long)at[j]); }
            b[k++] = '\n'; if (write(2, b, (size_t)k) < 0) {} }
        return 1;
    }
    return 0;
}
void probe_atrace(uint64_t lo, uint64_t n) {
    static int hooked; if (!hooked) { hooked = 1; dm_fault_hook_register(atrace_fault); }
    int i = atomic_load(&g_atn); if (i >= 64 || !n) { LOG("atrace: 64 ranges at most"); return; }
    uint64_t pg = (uint64_t)getpagesize(); lo &= ~(pg - 1); n = (n + pg - 1) & ~(pg - 1);
    g_at[i].lo = lo; g_at[i].hi = lo + n; atomic_store(&g_atn, i + 1);
    int r = mprotect((void *)(uintptr_t)lo, n, PROT_NONE);
    LOG("DM_CTL: atrace range %d %#llx + %#llx armed%s", i, (unsigned long long)lo, (unsigned long long)n, r ? " (mprotect failed)" : "");
}
// Enable the verified MCSM path when the user has not explicitly disabled Metal I/O.
int dm_mcsm_direct_auto_enable(void) {
    const char *e=getenv("DM_MCSM_DIRECT_GPU");
    return (!e || strcmp(e,"0")) && !strcmp(DM_GAME_ID,"010059C002AC2000") &&
           !strcmp(dm_main_build(),"c030115577de4703e8bdcf85eccf440f");
}
void probe_install(void) {
#if !TARGET_OS_IPHONE
    crash_set_trap_hook(probe_hit);
    const char *gpu_inflate = getenv("DM_MCSM_GPU_INFLATE");
    const char *tinfl_takeover=getenv("DM_MCSM_TINFL_TAKEOVER");
    if (!strcmp(DM_GAME_ID,"010059C002AC2000") && !strcmp(dm_main_build(),"c030115577de4703e8bdcf85eccf440f")) {
        extern int dm_mcsm_deflate_prepare(void); extern void dm_mcsm_deflate_set_original(void *);
        extern void dm_mcsm_tinfl_set_original(void *);
        for (int k=0;k<g_nmod;k++) if (!strcmp(g_mod[k].name,"main")) {
            if (!gpu_inflate || !strcmp(gpu_inflate,"1")) {
                uint32_t *at=(uint32_t *)(g_mod[k].base+0x8de1c0);
                static const uint32_t expected[] = {0xa9be4ffc,0xa9017bfd,0x910043fd,0xd1400bff,0xd12c43ff,0xaa0103f3,0xb940026a,0xaa0203e8};
                if (!memcmp(at,expected,sizeof expected) && dm_mcsm_deflate_prepare()) {
                    probe_add(&g_mod[k],0x8de1c0,-1,NULL);
                    dm_mcsm_deflate_set_original(g_probe[g_nprobe-1].slot);
                    g_mcsm_deflate_at=(uint64_t)at;
                    LOG("MCSM GPU inflate: guarded page wrapper takeover enabled");
                    const char *snapshot = getenv("DM_NVN_BC3_FIRST_UPLOAD");
                    if (dm_mcsm_direct_auto_enable() && (!snapshot || !strcmp(snapshot,"1")) &&
                        !getenv("DM_MCSM_GPU_PAGE_DISABLE")) {
                        if (dm_mcsm_texture_install(&g_mod[k])) {
                            probe_add(&g_mod[k], MCSM_READ_HELPER, -1, NULL);
                            mcsm_original_helper = (uintptr_t)g_probe[g_nprobe-1].slot;
                            mcsm_async_return = (uintptr_t)g_mod[k].base + MCSM_ASYNC_READ_RETURN;
                            mcsm_helper = (uintptr_t)g_mod[k].base + MCSM_READ_HELPER;
                            probe_add(&g_mod[k], MCSM_CHAPTER_COPY, -1, NULL);
                            mcsm_chapter_copy = (uintptr_t)g_mod[k].base + MCSM_CHAPTER_COPY;
                            LOG("MCSM transfer: native texture job adapter enabled");
                        } else LOG("MCSM transfer: guest ABI mismatch, retaining original requests");
                    }
                } else LOG("MCSM GPU inflate: code or GPU unavailable, guest wrapper retained");
            }
            if (!tinfl_takeover || !strcmp(tinfl_takeover,"1")) {
                uint32_t *tinfl=(uint32_t *)(g_mod[k].base+0x8dc474);
                static const uint32_t expected[] = {0xa9ba6ffc,0xa90167fa,0xa9025ff8,0xa90357f6,0xa9044ff4,0xa9057bfd,0x910143fd,0xd10443ff};
                if (!memcmp(tinfl,expected,sizeof expected)) {
                    probe_add(&g_mod[k],0x8dc474,-1,NULL);
                    dm_mcsm_tinfl_set_original(g_probe[g_nprobe-1].slot);
                    g_mcsm_tinfl_at=(uint64_t)tinfl;
                } else LOG("MCSM tinfl: entry mismatch; original decoder retained");
            }
            break;
        }
    }
    const char *frames = getenv("DM_PROBE_FRAMES");
    if (frames) {
        char *end; g_probe_frame_first = strtoull(frames, &end, 10);
        g_probe_frame_last = *end == '-' ? strtoull(end + 1, NULL, 10) : g_probe_frame_first;
    }
    const char *limit = getenv("DM_PROBE_LIMIT");
    if (limit) g_probe_limit = (unsigned)strtoul(limit, NULL, 10);
    if ((limit = getenv("DM_PROBE_EVERY"))) g_probe_every = (unsigned)strtoul(limit, NULL, 10);
    const char *e = getenv("DM_PROBE");
    if (e) {
        char spec[512]; strlcpy(spec, e, sizeof spec);
        for (char *t = strtok(spec, ","); t; t = strtok(NULL, ",")) {
            char *c = strchr(t, ':'); if (!c) die("DM_PROBE format: module:offset");
            *c = 0; module_t *m = NULL;
            for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, t)) m = &g_mod[i];
            if (!m) die("DM_PROBE: no such module %s", t);
            char *at_ = strchr(c + 1, '@');
            long dump = -1, post = 0;
            if (at_) {   // @offset / @*offset / @xN+offset / @*xN+offset / @*xN+offset+post (the dereferenced pointer plus post: @*x0+48+8 = an al::LiveActor's position, al::getTrans)
                const char *q = at_ + 1; long deref = 0, reg = 0; char *e3;
                if (*q == '*') { deref = 0x1000000; q++; }
                if (*q == 'x') { char *e2; reg = strtol(q + 1, &e2, 10) & 31; q = *e2 == '+' ? e2 + 1 : e2; }
                dump = deref | (reg << 25) | (strtol(q, &e3, 16) & 0xffffff);
                if (deref && *e3 == '+') post = strtol(e3 + 1, 0, 16);
            }
            char *qm = strchr(c + 1, '?'), *bang = strchr(c + 1, '!');
            uint64_t requested = (uintptr_t)m->base + strtoull(c+1,0,16);
            if (requested == mcsm_helper || requested == mcsm_chapter_copy) {
                LOG("MCSM transfer: read helper already hooked, skipping duplicate probe");
                continue;
            }
            probe_add(m, strtoull(c + 1, 0, 16), dump, NULL);
            g_probe[g_nprobe - 1].dpost = post;
            if (bang && bang[1] == 'x') { g_probe[g_nprobe - 1].hreg = (int)strtol(bang + 2, 0, 10) & 31; probe_heapcfg(); }
            if (qm) {   // Filter: ?x0=706c400000 or ?[x0+38]=781548 (hex)
                const char *q = qm + 1; int br = *q == '[';
                if (br) q++;
                if (*q != 'x') die("DM_PROBE filter format: ?xN=value or ?[xN+offset]=value");
                char *e2; g_probe[g_nprobe - 1].freg = (int)strtol(q + 1, &e2, 10) & 31; g_probe[g_nprobe - 1].foff = -1;
                if (br) { g_probe[g_nprobe - 1].foff = *e2 == '+' ? strtol(e2 + 1, &e2, 16) : 0; if (*e2 == ']') e2++; }
                if (*e2 != '=') die("DM_PROBE filter missing =");
                g_probe[g_nprobe - 1].fval = strtoull(e2 + 1, 0, 16);
            }
        }
    }
    const char *interrupt = getenv("DM_MCSM_INTERRUPT_PHASE");
    if (interrupt && (!strcmp(interrupt, "menu") || !strcmp(interrupt, "menu-observe") ||
                      !strcmp(interrupt, "scene-observe")) &&
        !strcmp(DM_GAME_ID, "010059C002AC2000") &&
        !strcmp(dm_main_build(), "c030115577de4703e8bdcf85eccf440f")) {
        const struct { uint32_t offset, instruction; uint64_t *address; } points[] = {
            {0xf33b0, 0x9100c3e1, &menu_submit_at},
            {0xf33b8, 0x910d6274, &menu_read_return},
            {0x34321c, 0xa9be4ff4, &menu_parent_at},
            {0x342178, 0xaa0003e8, &menu_worker_at},
            {0x345bec, 0xf81b0ff9, &scene_signal_at},
        };
        for (int k = 0; k < g_nmod; k++) if (!strcmp(g_mod[k].name, "main")) {
            size_t count = !strcmp(interrupt, "scene-observe") ? 5 : 4;
            size_t checked = 0;
            uint64_t base = (uintptr_t)g_mod[k].base;
            for (; checked < count; checked++)
                if (*(const uint32_t *)(base + points[checked].offset) != points[checked].instruction)
                    break;
            if (checked != count || g_nprobe + count > MAX_PROBE) {
                LOG("MCSM menu: diagnostics unavailable (probe conflict or signature mismatch)");
                break;
            }
            menu_parent_return = base + 0x13c62c;
            menu_wait = !strcmp(interrupt, "menu");
            scene_trace = count == 5;
            for (size_t j = 0; j < count; j++) {
                probe_add(&g_mod[k], points[j].offset, -1, NULL);
                menu_probe_slot[j] = (uintptr_t)g_probe[g_nprobe - 1].slot;
                *points[j].address = base + points[j].offset;
            }
            break;
        }
    }
    // Bounded, opt-in resource tracing for this exact game build. Only probe
    // entries whose first instruction is safe to execute from a trampoline.
    if (!scene_trace && getenv("DM_MCSM_LIFECYCLE_TRACE") && !strcmp(DM_GAME_ID, "010059C002AC2000") &&
        !strcmp(dm_main_build(), "c030115577de4703e8bdcf85eccf440f")) {
        const struct { uint64_t offset; uint32_t instruction; long dump; uint64_t *address; } points[] = {
            {0x340ce4, 0xf90002d7, -1, &chapter_child_at},
            {0x345bec, 0xf81b0ff9, (1L << 25) | 0x10, &chapter_signal_at},
            {0x000b7c, 0xaa1303e1, -1, &chapter_free_at},
            {0x000b84, 0xa9427bfd, -1, &chapter_freed_at},
        };
        for (int k = 0; k < g_nmod; k++) if (!strcmp(g_mod[k].name, "main")) {
            for (unsigned j = 0; j < sizeof points / sizeof points[0]; j++) {
                uint64_t address = (uint64_t)g_mod[k].base + points[j].offset;
                if (*(uint32_t *)address != points[j].instruction || g_nprobe >= MAX_PROBE)
                    die("MCSM lifecycle: cannot install main+%#llx", (unsigned long long)points[j].offset);
                probe_add(&g_mod[k], points[j].offset, points[j].dump, NULL);
                *points[j].address = address;
            }
            break;
        }
    }
    if (getenv("DM_MCSM_RESOURCE_TRACE") && !strcmp(DM_GAME_ID,"010059C002AC2000") &&
        !strcmp(dm_main_build(),"c030115577de4703e8bdcf85eccf440f")) {
        static const struct { uint64_t off; uint32_t insn; long dump; } specs[] = {
            {0x8c15cc,0xa9bc5ff8,(1L<<25)}, // TTArchive2::OpenResource: x1 = Symbol*
            {0x8c091c,0xa9ba6ffc,-1},      // TTArchive2::Activate
            {0x8c19d0,0xf81e0ff3,-1},      // TTArchive2::Deactivate
            {0x138ca0,0xf81a0ffb,-1},      // DataStreamContainer::Read
            {0x340c94,0xf81c0ff7,(1L<<25)}, // JobIO::AsyncRead, DataStreamOp*
            {0x340ce4,0xf90002d7,-1},      // AsyncRead: x23 job, x22 return handle slot
            {0x341030,0xf81a0ffb,(1L<<25)}, // JobIO::AsyncDecompress, DecompressOp*
            {0x3411a4,0xf9000275,(20L<<25)}, // AsyncDecompress: x21 job, x20 predecessor handle*
            {0x33ff3c,0xa9bc5ff8,-1},      // DecompressJob::PerformOperation
            {0x340060,0xa9437bfd,(19L<<25)|0x10}, // after job result store: x19=job, x22=result
            {0x342010,0x39405008,0x10},      // filtered _ReleaseJob(job,count)
            {0x33fdac,0xa9be4ff4,0x80},     // DecompressJob destructor: allocator/output pointers
            {0x33fe74,0xf81d0ff5,0x80},     // DecompressJob deleting destructor: allocator/output
            {0x33fea8,0xf9404661,(19L<<25)|0x80}, // before owned-output release call
            {0x33feb4,0xf942f108,(19L<<25)|0x80}, // after owned-output release call
            {0x1396f8,0xf81d0ff5,0x8},      // filtered container-cache InternalFree
            {0x1396e8,0xa9427bfd,(19L<<25)|0x8}, // filtered cache allocation return
            {0x000aa0,0xf81d0ff5,-1},      // filtered PlatformHeap::Free(this,ptr)
            {0x000b7c,0xaa1303e1,-1},      // filtered, immediately before Heap::Free
            {0x000b84,0xa9427bfd,-1},      // filtered, after Heap::Free or skipped branch
            {0x345bec,0xf81b0ff9,(1L<<25)|0x10}, // _Signal: x1 job, job result/flags
            {0x345b94,0xf9400028,(1L<<25)}, // JobScheduler::_AsyncCancel: x1 handle*
            {0x345bbc,0xf81e0ff3,-1},      // _AsyncCancel: handle predicate passed
            {0x345bd4,0xa9417bfd,-1},      // _AsyncCancel: mutex acquired
            {0x33f2e0,0xf9400028,(1L<<25)}, // JobCallbacks::Cancel: x1 handle*
            {0xe917c,0xf81c0ff7,-1},       // CancelTextureStreaming: x1 texture
            {0xe91c0,0xf9000aff,-1},       // texture update returned, before list entry is cleared
            {0x8be144,0xf81c0ff7,-1},      // ResourceBundle async read callback
            {0x8bc358,0xa9bb67fa,-1},      // ResourceBundle resource destruction
            {0x13ee3c,0xa9be4ff4,0x30},    // tracked DataStreamMemory destructor
            {0x13eeb8,0xa9be4ff4,0x30},    // tracked deleting destructor
        };
        if (!getenv("DM_PROBE_LIMIT")) g_probe_limit=500;
        for (int k=0;k<g_nmod;k++) if (!strcmp(g_mod[k].name,"main")) {
            for (unsigned j=0;j<sizeof specs/sizeof specs[0];j++) {
                uint64_t at=(uint64_t)g_mod[k].base+specs[j].off; int exists=0;
                for (int i=0;i<g_nprobe;i++) if (g_probe[i].at==at) exists=1;
                if (!exists && g_nprobe>=MAX_PROBE) { LOG("MCSM resource trace: probe capacity reached; remaining points skipped"); break; }
                if (!exists && *(uint32_t *)at==specs[j].insn) { probe_add(&g_mod[k],specs[j].off,specs[j].dump,NULL); exists=1; }
                else if (!exists) LOG("MCSM resource trace: signature mismatch at main+%#llx",(unsigned long long)specs[j].off);
                if (exists) {
                    if (specs[j].off==0x3411a4) g_resource_submit_at=at;
                    if (specs[j].off==0x33ff3c) g_resource_perform_at=at;
                    if (specs[j].off==0x345bec) g_resource_signal_at=at;
                    if (specs[j].off==0x342010) g_resource_release_at=at;
                    if (specs[j].off==0x13ee3c) g_resource_stream_dtor1=at;
                    if (specs[j].off==0x13eeb8) g_resource_stream_dtor2=at;
                    if (specs[j].off==0x1396f8) g_resource_cachefree_at=at;
                    if (specs[j].off==0x1396e8) g_resource_cachealloc_return_at=at;
                    if (specs[j].off==0x000aa0) g_resource_heapfree_at=at;
                    if (specs[j].off==0x000b7c) g_resource_heapcommit_at=at;
                    if (specs[j].off==0x000b84) g_resource_heapafter_at=at;
                }
            }
            atomic_store(&g_resource_range_enabled,1);
            LOG("MCSM resource trace: enabled, maximum %u events per point",g_probe_limit);
            break;
        }
    }
    if (getenv("DM_MCSM_TEXTURE_TRACE") && dm_mcsm_scene_motion_enabled()) {
        for (int k = 0; k < g_nmod; ++k) if (!strcmp(g_mod[k].name, "main")) {
            module_t *m = &g_mod[k];
            const uint64_t enter = 0x1896a0, leave = 0x186fe4;
            // Enter follows the active-list insertion. Leave is about to
            // clear the active byte while the Scene name is still readable.
            bool usable = g_nprobe <= MAX_PROBE - 2 &&
                *(const uint32_t *)(m->base + enter - 4) == 0xb9000109 &&
                *(const uint32_t *)(m->base + enter) == 0xb941ae61 &&
                *(const uint32_t *)(m->base + leave) == 0x3903627f &&
                *(const uint32_t *)(m->base + 0x185058) == 0x91038000 &&
                *(const uint32_t *)(m->base + 0x290c10) == 0x9a811521;
            for (int j = 0; j < g_nprobe; ++j)
                if (g_probe[j].at == (uintptr_t)m->base + enter ||
                    g_probe[j].at == (uintptr_t)m->base + leave) usable = false;
            if (usable) {
                probe_add(m, enter, -1, mcsm_scene_enter);
                probe_add(m, leave, -1, mcsm_scene_exit);
                LOG("MCSM scene trace: guest lifecycle probes enabled");
            } else LOG("MCSM scene trace: guest lifecycle probes skipped (signature, overlap or capacity)");
            break;
        }
    }
    if (getenv("DM_MCSM_TEXTURE_TRACE") && !strcmp(DM_GAME_ID, "010059C002AC2000") &&
        !strcmp(dm_main_build(), "c030115577de4703e8bdcf85eccf440f")) {
        static const struct { uint64_t off; uint32_t insn; } points[] = {
            {0xf3ef0, 0xf940d129}, // contiguous read: x1 destination, w2 length
            {0xf3f74, 0x8b0a0121}, // row read: destination is x9 + x10
            {0xf3fd0, 0xaa1a03e0}, // unlock: x26 texture, x1 context
            {0xf33b0, 0x9100c3e1}, // async read submission: x19 texture
            {0x13c3fc, 0xa940669a}, // compressed stream: x19 absolute logical offset, w23 requested length
            {0xf34b0, 0xa9ba6ffc}, // async completion: x0 texture
            {0xf368c, 0xaa1503e1}, // contiguous callback copy: x0 destination, x2 length
            {0xf3730, 0xaa1703e2}, // row callback copy: x0 destination, x1 source
            {0x356fe0, 0xaa1403e0}, // upload call: x3 source, x1 view, x2 region
            {0x357004, 0xf9400660}, // just before source release check
        };
        if (!getenv("DM_PROBE_LIMIT")) g_probe_limit=500;
        for (int k=0;k<g_nmod;k++) if (!strcmp(g_mod[k].name,"main")) {
            for (unsigned j=0;j<sizeof points/sizeof points[0];j++) {
                uint64_t at=(uint64_t)g_mod[k].base+points[j].off;
                int exists=0;
                for (int i=0;i<g_nprobe;i++) if (g_probe[i].at==at) exists=1;
                if (exists) continue;
                if (g_nprobe>=MAX_PROBE) {
                    LOG("MCSM texture trace: probe capacity reached; remaining points skipped");
                    break;
                }
                if (*(uint32_t *)at!=points[j].insn) {
                    LOG("MCSM texture trace: signature mismatch at main+%#llx", (unsigned long long)points[j].off);
                    continue;
                }
                // x8 is sp+0x10 at submission. Dump the leading request
                // words at sp+0x30, including the destination at sp+0x38.
                long dump=-1;
                if (points[j].off==0xf33b0) dump=(8L<<25)|0x20;
                if (points[j].off==0x13c3fc) dump=(20L<<25)|0x08; // destination, length
                probe_add(&g_mod[k],points[j].off,dump,NULL);
            }
            break;
        }
    }
    if (g_slots && !g_slots_sealed) { mprotect(g_slots, PROBE_SLOT_MAP_SIZE, PROT_READ | PROT_EXEC); sys_icache_invalidate(g_slots, PROBE_SLOT_MAP_SIZE); g_slots_sealed = 1; }
    if (g_mcsm_tinfl_at) {
        extern int dm_mcsm_tinfl_differential(void *, int); extern void dm_mcsm_tinfl_set_host_enabled(int);
        for (int i=0;i<g_nprobe;i++) if (g_probe[i].at==g_mcsm_tinfl_at) {
            uint64_t started=now_ns();
            int verified=dm_mcsm_tinfl_differential(g_probe[i].slot,getenv("DM_MCSM_TINFL_VERIFY") != NULL);
            if (getenv("DM_MCSM_TINFL_TEST_FAIL")) verified=0;
            LOG("MCSM tinfl: startup compatibility test %.1f ms",(now_ns()-started)/1e6);
            const char *host=getenv("DM_MCSM_TINFL_HOST");
            if (verified && (!host || strcmp(host,"0"))) { dm_mcsm_tinfl_set_host_enabled(1); LOG("MCSM tinfl: independent host state machine enabled for all calls"); }
            else LOG("MCSM tinfl: guest decoder retained%s", verified ? " by request" : "; compatibility self-test failed");
            break;
        }
    }
    watch_install();
#endif
}
