#define _GNU_SOURCE
static void wine_fsync_waitv_test_hook(unsigned int stage);
#define WINE_FSYNC_WAITV_TEST_HOOK(stage) wine_fsync_waitv_test_hook(stage)
#include "../android-fsync-waitv.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>

static unsigned int injected_stage;
static void wine_fsync_waitv_test_hook(unsigned int stage)
{
    if (stage == injected_stage) pthread_exit(NULL);
}
static struct wine_fsync_waitv_registry *registry;
static void check(int ok, const char *what)
{
    if (!ok) { fprintf(stderr, "FAIL: %s errno=%d\n", what, errno); exit(1); }
}
static void *allocate_then_exit(void *unused)
{
    (void)unused;
    (void)wine_fsync_waitv_allocate(registry);
    return NULL;
}
static void *release_then_exit(void *unused)
{
    int slot;
    (void)unused;
    slot = wine_fsync_waitv_allocate(registry);
    if (slot < 0) return (void *)1;
    wine_fsync_waitv_release(registry, (unsigned int)slot);
    return NULL;
}
static void run_crash(unsigned int stage, void *(*fn)(void *), const char *label)
{
    pthread_t thread;
    unsigned int i;
    injected_stage = stage;
    check(!pthread_create(&thread, NULL, fn, NULL), "create fault thread");
    check(!pthread_join(thread, NULL), "join fault thread");
    injected_stage = 0;
    wine_fsync_waitv_sweep_dead(registry);
    for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
        check(__atomic_load_n(&registry->slots[i].owner, __ATOMIC_ACQUIRE) == 0, label);
    for (i = 0; i < WINE_FSYNC_WAITV_WORDS; ++i)
        check(__atomic_load_n(&registry->used[i], __ATOMIC_ACQUIRE) == 0,
              "reaper clears used bitmap");
    {
        int slot = wine_fsync_waitv_allocate(registry);
        check(slot >= 0, "reclaimed slot can be reused");
        wine_fsync_waitv_release(registry, (unsigned int)slot);
    }
    wine_fsync_waitv_registry_init(registry);
}
int main(void)
{
    registry = mmap(NULL, sizeof(*registry), PROT_READ | PROT_WRITE,
                    MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(registry != MAP_FAILED, "shared registry mmap");
    wine_fsync_waitv_registry_init(registry);
    run_crash(WINE_FSYNC_WAITV_TEST_ALLOC_CLAIMED, allocate_then_exit,
              "dead allocator claim is reclaimed");
    run_crash(WINE_FSYNC_WAITV_TEST_RELEASE_CLAIMED, release_then_exit,
              "dead releaser claim is reclaimed");
    run_crash(WINE_FSYNC_WAITV_TEST_USED_CLEARED, release_then_exit,
              "dead cleaner after used clear is reclaimed");
    puts("Android FSYNC owner recovery fault injection: PASS");
    return 0;
}
