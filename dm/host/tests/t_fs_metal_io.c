// Check the mount owner excludes reads before releasing a Metal I/O cache.
#define DM_MAC_METAL_IO 1
#define main fs_existing_main
#include "t_fs.c"
#undef main
#include <stdatomic.h>
#include <assert.h>

static pthread_mutex_t test_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t test_cv = PTHREAD_COND_INITIALIZER;
static int read_entered, release_read;
static _Atomic int close_count, shutdown_started;

void *dm_io_open(const char *path, int fd) { (void)path; (void)fd; return (void *)1; }
int dm_io_read(void *cache, uint64_t base, uint64_t length, uint64_t off, void *dst, size_t size) {
    (void)base; (void)length; (void)off; (void)dst; (void)size;
    assert(cache == (void *)1);
    pthread_mutex_lock(&test_mu);
    read_entered = 1;
    pthread_cond_broadcast(&test_cv);
    while (!release_read) pthread_cond_wait(&test_cv, &test_mu);
    pthread_mutex_unlock(&test_mu);
    return 0;
}
void dm_io_close(void *cache) {
    assert(cache == (void *)1);
    atomic_fetch_add(&close_count, 1);
}

static void *read_worker(void *arg) {
    (void)arg;
    char buf[6] = {0};
    size_t n = 0;
    Result r = h_fs_ReadFile(&n, FH_OUT(IMG_HANDLE(0, 0)), 0, buf, 5);
    assert(r == RES_OK && n == 5 && !memcmp(buf, "hello", 5));
    return NULL;
}

static void *shutdown_worker(void *arg) {
    (void)arg;
    atomic_store(&shutdown_started, 1);
    dm_fs_metal_io_shutdown();
    return NULL;
}

static void check_archive_identity(void) {
    img_ent entries[] = {
        {.a=1, .b=2},
        {.a=32, .b=500, .type=1, .name=0, .nlen=4},
        {.a=532, .b=500, .type=1, .name=4, .nlen=4}
    };
    romfs_img image = {.n=3, .e=entries, .names="bootmenu"};
    g_nmnt = 1;
    strcpy(g_mnt[0].name, "rom");
    g_mnt[0].img = &image;
    uint64_t boot = FH_OUT(IMG_HANDLE(0, 1));
    assert(dm_fs_matches_romfs_entry(boot, "boot", 500));
    assert(!dm_fs_matches_romfs_entry(boot, "menu", 500));
    assert(!dm_fs_matches_romfs_entry(boot, "boot", 499));
    assert(!dm_fs_matches_romfs_entry(FH_OUT(FD_HANDLE(3)), "boot", 500));
    assert(!dm_fs_matches_romfs_entry(FH_OUT(IMG_HANDLE(0, 3)), "boot", 500));
    assert(!dm_fs_matches_romfs_entry(FH_OUT(IMG_HANDLE(1, 1)), "boot", 500));
    entries[1].flags = IMG_ENT_DAMAGED;
    assert(!dm_fs_matches_romfs_entry(boot, "boot", 500));
    g_mnt[0].img = NULL;
    g_mnt[0].name[0] = 0;
}

int main(void) {
    check_archive_identity();
    char file[] = "/tmp/fs-metal-io.XXXXXX";
    int fd = mkstemp(file);
    assert(fd >= 0 && write(fd, "hello", 5) == 5);
    img_ent entry = {.a = 0, .b = 5};
    romfs_img img = {.fd = fd, .n = 1, .e = &entry};
    g_nmnt = 1;
    g_mnt[0].img = &img;
    g_mnt[0].io_cache = (void *)1;
    atomic_store(&g_io_running, 1);

    pthread_t reader, shutdown;
    assert(!pthread_create(&reader, NULL, read_worker, NULL));
    pthread_mutex_lock(&test_mu);
    while (!read_entered) pthread_cond_wait(&test_cv, &test_mu);
    pthread_mutex_unlock(&test_mu);
    assert(!pthread_create(&shutdown, NULL, shutdown_worker, NULL));
    while (!atomic_load(&shutdown_started)) usleep(1000);
    usleep(50000);
    assert(!atomic_load(&close_count));

    pthread_mutex_lock(&test_mu);
    release_read = 1;
    pthread_cond_broadcast(&test_cv);
    pthread_mutex_unlock(&test_mu);
    pthread_join(reader, NULL);
    pthread_join(shutdown, NULL);
    assert(atomic_load(&close_count) == 1 && !atomic_load(&g_io_running));
    assert(!g_mnt[0].io_cache);
    dm_fs_metal_io_shutdown();
    assert(atomic_load(&close_count) == 1);

    // Reads after teardown continue through pread using the retained image.
    char buf[6] = {0};
    size_t n = 0;
    assert(h_fs_ReadFile(&n, FH_OUT(IMG_HANDLE(0, 0)), 0, buf, 5) == RES_OK);
    assert(n == 5 && !memcmp(buf, "hello", 5));
    close(fd);
    unlink(file);
    puts("Metal I/O mount lifecycle: concurrent read and shutdown passed");
    return 0;
}
