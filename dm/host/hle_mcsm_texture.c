// MCSM 1.0.0: collapse the 17 page requests into one native compressed
// ReadJob. Leave the container task, scheduler and texture callback in place.
#include <TargetConditionals.h>
#if TARGET_OS_OSX && defined(__aarch64__)
#include "mcsm_texture_read.h"
#include "hle.h"
#include "../gfx/nvn/nvn_obj.h"
#include "../gfx/tex/mcsm_direct_layout.h"
#include <stddef.h>
#include <stdatomic.h>
#include <time.h>

int dm_fs_matches_romfs_entry(uint64_t handle, const char *path, uint64_t length);

typedef struct {
    void *allocator;
    uint8_t *destination;
    uint32_t length, reserved;
    uint64_t offset;
    uint32_t transferred, flags;
    uint32_t priority;
    float urgency;
    void *thread;
    uint64_t file_position;
} stream_op;
_Static_assert(sizeof(stream_op) == 0x40 && offsetof(stream_op, transferred) == 0x20, "DataStreamOp ABI");

typedef struct container_task container_task;
typedef struct {
    void (*destroy)(container_task *);
    void (*delete_task)(container_task *);
    void *(*perform)(container_task *, void *);
    stream_op *(*output)(container_task *);
} task_methods;
struct container_task {
    const task_methods *methods;
    uint64_t unused;
    uint32_t result;
    uint8_t private_data[0x80-0x14];
    stream_op op;
    void **children, **end, **capacity;
};
_Static_assert(offsetof(container_task, op) == 0x80 && offsetof(container_task, children) == 0xc0 &&
               sizeof(container_task) == 0xd8, "DataStreamContainerTask ABI");

static const uint8_t *main_base;
static const task_methods *original;
static struct {
    uintptr_t prefix[2]; // Itanium offset-to-top and typeinfo
    task_methods methods;
} texture_task;

static uint64_t word(const void *p, size_t offset) {
    uint64_t value;
    memcpy(&value, (const uint8_t *)p + offset, sizeof value);
    return value;
}
static uint32_t field(const void *p, size_t offset) {
    uint32_t value;
    memcpy(&value, (const uint8_t *)p + offset, sizeof value);
    return value;
}

// Each entry runs on the host stack, like the existing page decoder. The
// C implementations remain visible to these assembly-only references.
#define TASK_ENTRY(name, ret, args) \
    __attribute__((used)) static ret name args; \
    extern ret name##_entry args; \
    __asm__(".text\n.p2align 2\n.globl _" #name "_entry\n_" #name "_entry:\n" \
            "adrp x16, _" #name "@PAGE\nadd x16, x16, _" #name "@PAGEOFF\nb _dm_bigstack_enter\n")
TASK_ENTRY(texture_perform, void *, (container_task *, void *));
TASK_ENTRY(texture_destroy, void, (container_task *));
TASK_ENTRY(texture_delete, void, (container_task *));
TASK_ENTRY(texture_output, stream_op *, (container_task *));
#undef TASK_ENTRY

static _Atomic uint64_t interrupt_serial;
static _Atomic int interrupt_gate_used;

// Called only on the build-checked dedicated worker dispatch. The gate
// never holds the transfer mutex and always expires, even without input.
static void interrupt_gate(uint64_t serial, const void *caller, const char *phase) {
    if (!serial || serial != atomic_load(&interrupt_serial) || caller != main_base + 0x342178) return;
    const char *mode = getenv("DM_MCSM_INTERRUPT_PHASE");
    if (!mode || strcmp(mode, phase) || atomic_exchange(&interrupt_gate_used, 1)) return;
    const uint64_t deadline = now_ns() + 2000000000ull;
    LOG("MCSM interrupt: ser=%llu gate=%s begin [%0.4fs]", (unsigned long long)serial,
        phase, (now_ns() - g_t0_ns) / 1e9);
    for (uint64_t now = now_ns(); now < deadline; now = now_ns()) {
        const struct timespec remaining = { .tv_nsec = 5000000 };
        nanosleep(&remaining, NULL);
    }
    LOG("MCSM interrupt: ser=%llu gate=%s end [%0.4fs]", (unsigned long long)serial,
        phase, (now_ns() - g_t0_ns) / 1e9);
}

// The scheduler runs this method after the file job. Publish the final
// byte count and result only once the GPU buffer or CPU fallback is ready.
static void *texture_perform(container_task *task, void *thread) {
    (void)thread;
    if (!task->children || task->end != task->children + 1 || !task->children[0]) goto failed;
    const void *child = task->children[0];
    if (((uintptr_t)child & 3) || word(child, 0) != (uintptr_t)main_base + 0x1846a28) goto failed;
    uint32_t result = field(child, 0x10);
    uint64_t serial = dm_mcsm_trace_serial(task);
    if (serial) LOG("MCSM lifecycle: ser=%llu child result=%u child=%p parent=%p",
                    (unsigned long long)serial, result, child, task);
    if (result) {
        task->result = result;
        return NULL;
    }
    const void *caller = dm_bigstack_caller(__builtin_return_address(0));
    interrupt_gate(serial, caller, "before");
    const stream_op *read = (const stream_op *)((const uint8_t *)child + 0x80);
    if (read->transferred != read->length ||
        !dm_mcsm_transfer_complete(task, read->destination, read->transferred)) goto failed;
    task->op.transferred = task->op.length;
    task->result = 0;
    interrupt_gate(serial, caller, "after");
    return NULL;
failed:
    LOG("[RED] MCSM transfer: incomplete compressed read or decode failure");
    task->result = 2; // the ReadJob's I/O failure result
    return NULL;
}

static stream_op *texture_output(container_task *task) {
    const void *caller = dm_bigstack_caller(__builtin_return_address(0));
    if (caller == main_base + 0xf3534) {
        uint64_t serial = dm_mcsm_trace_serial(task);
        if (serial) LOG("MCSM lifecycle: ser=%llu callback parent=%p result=%u",
                        (unsigned long long)serial, task, task->result);
        const uint8_t *pixels = dm_mcsm_chapter_read_output(task);
        if (pixels) {
            // The callback reads this descriptor before invoking another
            // output method. The task continues to own its original buffer.
            static _Thread_local stream_op descriptor;
            descriptor = task->op;
            descriptor.destination = (uint8_t *)pixels;
            LOG("MCSM chapter read: GPU aggregate delivered (%u bytes)", task->op.length);
            return &descriptor;
        }
    }
    return original->output(task);
}

static void texture_cleanup(container_task *task, void (*cleanup)(container_task *)) {
    uint64_t serial = dm_mcsm_trace_serial(task);
    const void *allocator = serial ? task->op.allocator : NULL;
    const void *destination = serial ? task->op.destination : NULL;
    dm_mcsm_transfer_end(task);
    task->methods = original;
    cleanup(task);
    if (serial) {
        LOG("MCSM lifecycle: ser=%llu original cleanup returned allocator=%p destination=%p",
            (unsigned long long)serial, allocator, destination);
        dm_mcsm_trace_end(task);
    }
}

static void texture_destroy(container_task *task) { texture_cleanup(task, original->destroy); }
static void texture_delete(container_task *task) { texture_cleanup(task, original->delete_task); }

// The guest's non-trivial JobHandle result is constructed at x8. The
// container already owns an initialized, empty vector of child handles.
extern void dm_mcsm_file_async(void *, stream_op *, void **, const void *);
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_file_async\n_dm_mcsm_file_async:\n"
        "mov x8, x2\nbr x3\n");

// Only the two verified, contiguous single-level locks can bypass the CPU
// destination. Check the real RomFS entry in addition to the block table.
__attribute__((used)) static int texture_request(const void *stream, container_task *task,
                                                 const uint8_t *fp, unsigned block,
                                                 unsigned offset, const void *destination) {
    unsigned width = 64, height = 64, archive_size = 1366362, archive_pages = 243;
    const char *archive = "MCSM_nx_Boot_txmesh.ttarch2";
    unsigned bytes = task->op.length;
    unsigned pages = dm_mcsm_texture_range_matches(block, offset, bytes, &width, &height);
    int chapter = !pages && bytes == 2728 &&
        dm_mcsm_chapter_range(block, offset, &archive_size, &archive_pages, &archive);
    if (chapter) pages = 1;
    if (!pages) return 0;
    if (chapter && getenv("DM_MCSM_TEXTURE_TRACE"))
        LOG("MCSM chapter read: candidate block=%u offset=%u bytes=%u", block, offset, bytes);
    unsigned row = ((width + 3) / 4) * 16;
    if (word(fp, 8) != (uintptr_t)main_base + 0xf33b8 || !destination || task->methods != original ||
        !task->children || task->end != task->children + pages ||
        (!chapter && task->op.allocator) || task->op.destination != destination || field(task, 0x78) ||
        task->op.transferred) return 0;
    // AsyncRead saved its caller's x19 (the T3Texture) at fp-8.
    const uint8_t *texture = (const uint8_t *)word(fp-8, 0);
    if (!texture || word(texture, 0x350) != (uintptr_t)stream ||
        field(texture, 0x2f0) || field(texture, 0x2f4) != (chapter ? 5 : 1) ||
        word(texture, 0x348) != task->op.offset) return 0;
    if (!chapter && (!texture[0x208] || word(texture, 0x300) != (uintptr_t)destination ||
        field(texture, 0x308) != row || field(texture, 0x30c) != bytes)) return 0;
    const tex_t *nvn = (const tex_t *)(texture + 0x88);
    if (nvn->magic != MAGIC('T','E','X',0) || !nvn->mem || !nvn->serial ||
        nvn->d.format != (chapter ? NVN_FORMAT_RGBA_DXT1 : NVN_FORMAT_RGBA_DXT5) || nvn->d.target != NVN_TEXTURE_TARGET_2D ||
        nvn->d.width != width || nvn->d.height != height || nvn->d.depth != 1 ||
        nvn->d.levels != (chapter ? 5 : 1) || nvn->d.flags || nvn->d.samples > 1 ||
        (!chapter && nvn->L.size != bytes) || (nvn->pool && nvn->pool->vp)) return 0;

    const uint8_t *impl = (const uint8_t *)word(stream, 0x30);
    uint64_t logical = (uint64_t)block * 65536 + offset;
    if (task->op.offset > logical || word(stream, 0x38) != logical - task->op.offset ||
        !impl || word(stream, 0) != (uintptr_t)main_base + 0x1837eb8 ||
        word(impl, 0x28) || field(impl, 0x30) || field(impl, 0x34) != 65536 ||
        field(impl, 0x4c) != archive_pages+1 || impl[0x60] || block > archive_pages-pages) return 0;
    const uint8_t *file = (const uint8_t *)word(impl, 0x10);
    const uint64_t *physical = (const uint64_t *)word(impl, 0x58);
    if (!file || !physical || word(file, 0) != (uintptr_t)main_base + 0x188a398 ||
        word(file, 0x68) || word(file, 0x70) ||
        !dm_fs_matches_romfs_entry(word(file, 0x58), archive, archive_size)) return 0;
    const void *async_read = (const void *)word((const void *)word(file, 0), 0x58);
    if (async_read != main_base + 0x9257c4) return 0;

    stream_op read = {.priority = task->op.priority, .urgency = task->op.urgency,
                      .offset = physical[block]};
    if (!dm_mcsm_transfer_begin(task, nvn, nvn->serial, task->op.destination,
                                block, offset, physical + block, &read.length)) return 0;
    // The file job owns its input allocation. The parent keeps that job
    // alive until its original destructor releases the child vector.
    int trace = chapter ? dm_mcsm_trace_begin(task, task->op.destination, nvn->serial) : -1;
    if (trace >= 0 && block == 5362 && getenv("DM_MCSM_INTERRUPT_PHASE")) {
        uint64_t empty = 0;
        if (atomic_compare_exchange_strong(&interrupt_serial, &empty, nvn->serial))
            LOG("MCSM interrupt: ser=%llu selected [%0.4fs]", (unsigned long long)nvn->serial,
                (now_ns() - g_t0_ns) / 1e9);
    }
    dm_mcsm_file_async((void *)file, &read, task->children, async_read);
    if (trace >= 0) dm_mcsm_trace_submitted();
    if (!task->children[0]) {
        if (trace >= 0) dm_mcsm_trace_end(task);
        dm_mcsm_transfer_end(task);
        return 0;
    }
    task->methods = &texture_task.methods;
    return 1;
}

// Save the complete _ReadHelper argument list, including the floating-point
// urgency. x17 holds the original trampoline supplied by the trap handler.
// A declined request tail-calls _ReadHelper with its original stack intact.
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_texture_read_entry\n_dm_mcsm_texture_read_entry:\n"
        "sub sp, sp, #96\nstp x0, x1, [sp]\nstp x2, x3, [sp,#16]\n"
        "stp x4, x5, [sp,#32]\nstp x6, x7, [sp,#48]\nstp x17, x30, [sp,#64]\n"
        "str d0, [sp,#80]\nmov x1, x24\nmov w3, w2\nmov x2, x29\nmov w4, w5\nmov x5, x6\n"
        "adrp x16, _texture_request@PAGE\nadd x16, x16, _texture_request@PAGEOFF\n"
        "bl _dm_bigstack_enter\nmov w9, w0\n"
        "ldp x0, x1, [sp]\nldp x2, x3, [sp,#16]\nldp x4, x5, [sp,#32]\n"
        "ldp x6, x7, [sp,#48]\nldp x17, x30, [sp,#64]\nldr d0, [sp,#80]\n"
        "add sp, sp, #96\ncbz w9, 1f\nmov x0, #1\nret\n1: br x17\n");

// Called in place of the contiguous callback copy, only at its build-checked
// call site. The same callback immediately invokes InternalUnlock.
__attribute__((used)) static void *chapter_copy(void *dst, const void *src, size_t length,
                                               const uint8_t *texture) {
    const tex_t *nvn = (const tex_t *)(texture + 0x88);
    unsigned level = field(texture, 0x314);
    if (texture[0x208] && word(texture, 0x300) == (uintptr_t)dst &&
        nvn->magic == MAGIC('T','E','X',0) && nvn->mem && nvn->serial &&
        nvn->d.format == NVN_FORMAT_RGBA_DXT1 && nvn->d.target == NVN_TEXTURE_TARGET_2D &&
        nvn->d.width == 64 && nvn->d.height == 64 && nvn->d.depth == 1 &&
        nvn->d.levels == MCSM_CHAPTER_MIPS &&
        dm_mcsm_chapter_offer(nvn, nvn->serial, level, dst, src, length)) return dst;
    typedef void *(*copy_fn)(void *, const void *, size_t);
    return ((copy_fn)(main_base + 0xbc3758))(dst, src, length);
}
__asm__(".text\n.p2align 2\n.globl _dm_mcsm_chapter_copy_entry\n_dm_mcsm_chapter_copy_entry:\n"
        "mov x3, x19\nadrp x16, _chapter_copy@PAGE\nadd x16, x16, _chapter_copy@PAGEOFF\n"
        "b _dm_bigstack_enter\n");

int dm_mcsm_texture_install(const module_t *m) {
    // Check every ABI boundary used here before hooking the mapped copy.
    static const struct { uint32_t off, code; } checks[] = {
        {0xf33b4,0xd63f0120}, {0xf33dc,0x94092e57}, {0xf3534,0x39482277},
        {MCSM_CHAPTER_COPY,0x942b4032}, {0xf3694,0x14000031}, {0xf35c0,0xf9400415}, {0xf3668,0x2a1703fa}, {0xf37a0,0x94098de3},
        {0x13c3b0,0xa9044ff4}, {0x13c3b4,0xa9057bfd}, {0x13c3b8,0x910143fd},
        {0x13c590,0xa908671a}, {0x13c5dc,0xaa1903e6}, {0x13c5e0,0x9400010c},
        {0x13c5ec,0x940000d3}, {0x13c628,0x94081afd}, {MCSM_READ_HELPER,0xfc190fe8},
        {0x13e134,0xa9bd57f6}, {0x13e1a4,0xb9001276}, {0x13e1bc,0x91020000},
        {0x33f688,0x91020000}, {0x356fcc,0xf9400663}, {0x356fe4,0xd63f0100},
        {0x357004,0xf9400660}, {0x9257c4,0xf9403009}
    };
    if (m->size < 0x188a408) return 0;
    for (unsigned i=0; i<sizeof checks/sizeof checks[0]; ++i)
        if (field(m->base, checks[i].off) != checks[i].code) return 0;
    main_base = m->base;
    original = (const task_methods *)(main_base + 0x1837f38);
    if ((uintptr_t)original->destroy != (uintptr_t)main_base + 0x13e014 ||
        (uintptr_t)original->delete_task != (uintptr_t)main_base + 0x13e064 ||
        (uintptr_t)original->perform != (uintptr_t)main_base + 0x13e134 ||
        (uintptr_t)original->output != (uintptr_t)main_base + 0x13e1bc) return 0;
    memcpy(texture_task.prefix, main_base + 0x1837f28, sizeof texture_task.prefix);
    texture_task.methods = (task_methods){texture_destroy_entry, texture_delete_entry,
                                          texture_perform_entry, texture_output_entry};
    return 1;
}
#endif
