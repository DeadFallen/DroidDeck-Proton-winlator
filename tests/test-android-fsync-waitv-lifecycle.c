#define _GNU_SOURCE
#include "../android-fsync-waitv.h"

#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>

struct lifecycle_state
{
    struct wine_fsync_waitv_registry registry;
    uint32_t sequence;
    uint32_t object;
};

static struct lifecycle_state *shared;
static unsigned int handoff_stage;
static unsigned int handoff_release;
static int handoff_result;
static int handoff_error;

static void check(int condition, const char *message)
{
    if (!condition)
    {
        fprintf(stderr, "FAIL: %s (errno=%d)\n", message, errno);
        exit(1);
    }
}

static void wait_stage(unsigned int target)
{
    unsigned int attempts;
    for (attempts = 0; attempts < 5000; ++attempts)
    {
        if (__atomic_load_n(&handoff_stage, __ATOMIC_ACQUIRE) >= target) return;
        usleep(1000);
    }
    check(0, "wait for APC fallback handoff stage");
}

/* Mirrors the production sequence-fallback handshake in ntdll/fsync.c. */
static int sequence_fallback_wait(void)
{
    for (;;)
    {
        uint32_t expected = __atomic_load_n(&shared->sequence, __ATOMIC_ACQUIRE);
        int operation = FUTEX_WAIT_BITSET;
        long ret;

        if (__atomic_load_n(&shared->object, __ATOMIC_SEQ_CST) != 0) return 0;
        __atomic_store_n(&handoff_stage, 3, __ATOMIC_RELEASE);
        ret = syscall(SYS_futex, &shared->sequence, operation, expected, NULL, NULL,
                      FUTEX_BITSET_MATCH_ANY);
        if (ret == -1 && errno != EAGAIN) return -1;
        if (__atomic_load_n(&shared->object, __ATOMIC_SEQ_CST) != 0) return 0;
        __atomic_store_n(&handoff_stage, 4, __ATOMIC_RELEASE);
    }
}

static int enter_apc_fallback(void)
{
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->object, 0, 0xabc001u },
        { &shared->sequence, 0, WINE_FSYNC_WAITV_NO_KEY }
    };
    int result = wine_fsync_waitv_wait(&shared->registry, entries, 2, NULL, CLOCK_MONOTONIC);
    if (result != -1 || errno != ENOTSUP) return -1;

    __atomic_store_n(&handoff_stage, 1, __ATOMIC_RELEASE);
    __atomic_add_fetch(&shared->registry.fallback_waiters, 1, __ATOMIC_ACQ_REL);
    __atomic_store_n(&handoff_stage, 2, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&handoff_release, __ATOMIC_ACQUIRE)) sched_yield();

    result = sequence_fallback_wait();
    handoff_error = result < 0 ? errno : 0;
    __atomic_sub_fetch(&shared->registry.fallback_waiters, 1, __ATOMIC_ACQ_REL);
    return result;
}

static void *fallback_waiter(void *unused)
{
    (void)unused;
    handoff_result = enter_apc_fallback();
    return NULL;
}

/* Mirrors server/ntdll notifier ordering: publish sequence, then FUTEX_WAKE. */
static void notify_fallback_waiters(void)
{
    if (__atomic_load_n(&shared->registry.fallback_waiters, __ATOMIC_ACQUIRE))
    {
        __atomic_add_fetch(&shared->sequence, 1, __ATOMIC_RELEASE);
        syscall(SYS_futex, &shared->sequence, FUTEX_WAKE, INT_MAX, NULL, NULL, 0);
    }
}

static void run_apc_handoff_case(unsigned int notify_phase)
{
    pthread_t thread;

    __atomic_store_n(&shared->object, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&shared->sequence, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&shared->registry.fallback_waiters, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&handoff_stage, 0, __ATOMIC_SEQ_CST);
    __atomic_store_n(&handoff_release, 0, __ATOMIC_SEQ_CST);
    handoff_result = -99;
    handoff_error = 0;

    check(!pthread_create(&thread, NULL, fallback_waiter, NULL), "create APC fallback waiter");

    if (notify_phase == 0)
    {
        wait_stage(1); /* ENOTSUP returned; fallback counter not incremented yet. */
        __atomic_store_n(&shared->object, 1, __ATOMIC_SEQ_CST);
        notify_fallback_waiters(); /* No fallback waiter is published yet. */
        __atomic_store_n(&handoff_release, 1, __ATOMIC_RELEASE);
    }
    else
    {
        wait_stage(2); /* Fallback counter is now visible. */
        if (notify_phase == 1)
        {
            __atomic_store_n(&shared->object, 1, __ATOMIC_SEQ_CST);
            notify_fallback_waiters(); /* Before the fallback sequence snapshot. */
            __atomic_store_n(&handoff_release, 1, __ATOMIC_RELEASE);
        }
        else
        {
            __atomic_store_n(&handoff_release, 1, __ATOMIC_RELEASE);
            wait_stage(3); /* Sequence sampled and object checked, just before FUTEX_WAIT. */
            __atomic_store_n(&shared->object, 1, __ATOMIC_SEQ_CST);
            notify_fallback_waiters(); /* Covers wake-before-sleep via FUTEX_WAIT EAGAIN. */
        }
    }

    check(!pthread_join(thread, NULL), "join APC fallback waiter");
    check(handoff_result == 0 && handoff_error == 0,
          "APC fallback observes object signal without losing notifier wake");
    check(__atomic_load_n(&shared->registry.fallback_waiters, __ATOMIC_ACQUIRE) == 0,
          "APC fallback waiter count is balanced");
}

static void test_apc_handoff_races(void)
{
    run_apc_handoff_case(0);
    run_apc_handoff_case(1);
    run_apc_handoff_case(2);
}

static void test_shared_memory_lifecycle(void)
{
    char name[96];
    int fd;
    struct lifecycle_state *first, *second;
    struct stat st;

    snprintf(name, sizeof(name), "/droiddeck-fsync-test-%ld", (long)getpid());
    shm_unlink(name);

    fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    check(fd >= 0, "create first shared registry object");
    check(!ftruncate(fd, sizeof(*first)), "size first shared registry object");
    first = mmap(NULL, sizeof(*first), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(first != MAP_FAILED, "map first shared registry object");
    wine_fsync_waitv_registry_init(&first->registry);
    __atomic_store_n(&first->sequence, 19, __ATOMIC_RELEASE);
    __atomic_store_n(&first->object, 1, __ATOMIC_RELEASE);

    second = mmap(NULL, sizeof(*second), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(second != MAP_FAILED, "attach second client mapping");
    check(wine_fsync_waitv_registry_valid(&second->registry),
          "second client sees initialized registry");
    check(__atomic_load_n(&second->sequence, __ATOMIC_ACQUIRE) == 19,
          "second client sees shared sequence state");
    check(!munmap(second, sizeof(*second)), "unmap second client mapping");
    check(!munmap(first, sizeof(*first)), "unmap first server mapping");
    check(!close(fd), "close first shared registry object");
    check(!shm_unlink(name), "unlink first shared registry object");

    /* Simulate wineserver recreation under the same shm name. */
    fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    check(fd >= 0, "recreate shared registry object after server restart");
    check(!ftruncate(fd, sizeof(*first)), "size recreated shared registry object");
    first = mmap(NULL, sizeof(*first), PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0);
    check(first != MAP_FAILED, "map recreated shared registry object");
    wine_fsync_waitv_registry_init(&first->registry);
    check(wine_fsync_waitv_registry_valid(&first->registry),
          "recreated registry has a valid header");
    check(__atomic_load_n(&first->sequence, __ATOMIC_ACQUIRE) == 0 &&
          __atomic_load_n(&first->object, __ATOMIC_ACQUIRE) == 0,
          "recreated shared memory does not retain previous server state");
    check(!fstat(fd, &st) && st.st_size == (off_t)sizeof(*first),
          "recreated shared memory has the expected size");
    check(!munmap(first, sizeof(*first)), "unmap recreated registry");
    check(!close(fd), "close recreated registry");
    check(!shm_unlink(name), "unlink recreated registry");
}

int main(void)
{
    shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                  MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(shared != MAP_FAILED, "map APC handoff shared state");
    wine_fsync_waitv_registry_init(&shared->registry);

    test_apc_handoff_races();
    test_shared_memory_lifecycle();

    puts("Android FSYNC APC fallback handoff and shared-memory lifecycle tests: PASS");
    return 0;
}
