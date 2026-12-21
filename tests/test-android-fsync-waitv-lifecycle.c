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
    int old_fd, new_fd;
    struct lifecycle_state *old_server, *old_client, *new_server;
    struct stat st;

    snprintf(name, sizeof(name), "/droiddeck-fsync-test-%ld", (long)getpid());
    shm_unlink(name);

    old_fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    check(old_fd >= 0, "create first shared registry object");
    check(!ftruncate(old_fd, sizeof(*old_server)), "size first shared registry object");
    old_server = mmap(NULL, sizeof(*old_server), PROT_READ | PROT_WRITE, MAP_SHARED, old_fd, 0);
    check(old_server != MAP_FAILED, "map first server registry");
    wine_fsync_waitv_registry_init(&old_server->registry);
    __atomic_store_n(&old_server->sequence, 19, __ATOMIC_RELEASE);
    __atomic_store_n(&old_server->object, 1, __ATOMIC_RELEASE);

    old_client = mmap(NULL, sizeof(*old_client), PROT_READ | PROT_WRITE, MAP_SHARED, old_fd, 0);
    check(old_client != MAP_FAILED, "attach old client mapping");
    check(wine_fsync_waitv_registry_valid(&old_client->registry),
          "old client sees initialized registry");
    check(__atomic_load_n(&old_client->sequence, __ATOMIC_ACQUIRE) == 19,
          "old client sees shared sequence state");

    /*
     * Unlinking the name does not revoke existing mappings. A restarted server
     * creates a distinct object under the same name; old clients stay attached
     * to the old inode until they explicitly remap or exit.
     */
    check(!shm_unlink(name), "unlink old registry name during server teardown");
    check(!close(old_fd), "close old server registry descriptor");

    new_fd = shm_open(name, O_CREAT | O_EXCL | O_RDWR, 0600);
    check(new_fd >= 0, "recreate shared registry object after server restart");
    check(!ftruncate(new_fd, sizeof(*new_server)), "size recreated shared registry object");
    new_server = mmap(NULL, sizeof(*new_server), PROT_READ | PROT_WRITE, MAP_SHARED, new_fd, 0);
    check(new_server != MAP_FAILED, "map recreated server registry");
    wine_fsync_waitv_registry_init(&new_server->registry);

    check(wine_fsync_waitv_registry_valid(&new_server->registry),
          "recreated registry has a valid header");
    check(__atomic_load_n(&new_server->sequence, __ATOMIC_ACQUIRE) == 0 &&
          __atomic_load_n(&new_server->object, __ATOMIC_ACQUIRE) == 0,
          "recreated registry starts with clean state");
    check(!fstat(new_fd, &st) && st.st_size == (off_t)sizeof(*new_server),
          "recreated shared memory has the expected size");

    check(__atomic_load_n(&old_client->sequence, __ATOMIC_ACQUIRE) == 19 &&
          __atomic_load_n(&old_client->object, __ATOMIC_ACQUIRE) == 1,
          "existing client mapping remains attached to old registry after unlink");
    check(old_client != new_server, "old client and new server use distinct mappings");

    check(!munmap(old_client, sizeof(*old_client)), "unmap old client registry");
    check(!munmap(old_server, sizeof(*old_server)), "unmap old server registry");
    check(!munmap(new_server, sizeof(*new_server)), "unmap recreated server registry");
    check(!close(new_fd), "close recreated registry descriptor");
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
