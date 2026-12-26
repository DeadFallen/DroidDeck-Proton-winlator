#define _GNU_SOURCE
static void wine_fsync_waitv_test_hook(unsigned int stage);
#define WINE_FSYNC_WAITV_TEST_HOOK(stage) wine_fsync_waitv_test_hook(stage)
#include "../android-fsync-waitv.h"
#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>

static unsigned int injected_stage;
static struct wine_fsync_waitv_registry *registry;
static unsigned int orphan_slot;
static int sweep_start;
static int hold_reaper;
static int other_sweeper_done;
static int orphan_tid;
static int sweeper_tids[2];
static int sweeper_count;

static void wine_fsync_waitv_test_hook(unsigned int stage)
{
    if (stage != injected_stage) return;
    if ((stage == WINE_FSYNC_WAITV_TEST_REAPER_CLAIMED ||
         stage == WINE_FSYNC_WAITV_TEST_FALLBACK_REAPER_CLAIMED) &&
        __atomic_load_n(&hold_reaper, __ATOMIC_ACQUIRE))
    {
        while (!__atomic_load_n(&other_sweeper_done, __ATOMIC_ACQUIRE)) sched_yield();
        return;
    }
    pthread_exit(NULL);
}

static void check(int ok, const char *what)
{
    if (!ok) { fprintf(stderr, "FAIL: %s errno=%d\n", what, errno); exit(1); }
}

static void verify_clean(const char *label)
{
    unsigned int i;
    for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
    {
        uint64_t owner = __atomic_load_n(&registry->slots[i].owner, __ATOMIC_ACQUIRE);
        if (owner)
        {
            fprintf(stderr, "FAIL: %s slot=%u owner=%#llx orphan_tid=%d sweepers=%d,%d count=%u futex=%u used=%#llx\\n",
                    label, i, (unsigned long long)owner, orphan_tid,
                    __atomic_load_n(&sweeper_tids[0], __ATOMIC_ACQUIRE),
                    __atomic_load_n(&sweeper_tids[1], __ATOMIC_ACQUIRE),
                    __atomic_load_n(&registry->slots[i].count, __ATOMIC_ACQUIRE),
                    __atomic_load_n(&registry->slots[i].futex_word, __ATOMIC_ACQUIRE),
                    (unsigned long long)__atomic_load_n(&registry->used[i >> 6], __ATOMIC_ACQUIRE));
            exit(1);
        }
    }
    for (i = 0; i < WINE_FSYNC_WAITV_WORDS; ++i)
    {
        uint64_t used = __atomic_load_n(&registry->used[i], __ATOMIC_ACQUIRE);
        if (used)
        {
            fprintf(stderr, "FAIL: %s used[%u]=%#llx\\n", label, i, (unsigned long long)used);
            exit(1);
        }
    }
    for (i = 0; i < WINE_FSYNC_WAITV_BUCKETS; ++i)
        for (unsigned int word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
        {
            uint64_t bits = __atomic_load_n(&registry->buckets[i].slots[word], __ATOMIC_ACQUIRE);
            if (bits)
            {
                fprintf(stderr, "FAIL: %s bucket=%u word=%u bits=%#llx\\n",
                        label, i, word, (unsigned long long)bits);
                exit(1);
            }
        }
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

/* Leave a fully registered slot behind, then let its owning thread die. */
static void *register_orphan_then_exit(void *unused)
{
    uint32_t key = 0x13579bdu;
    int slot;
    (void)unused;
    orphan_tid = (int)syscall(SYS_gettid);
    slot = wine_fsync_waitv_allocate(registry);
    if (slot < 0) return (void *)1;
    orphan_slot = (unsigned int)slot;
    __atomic_store_n(&registry->slots[slot].keys[0], key, __ATOMIC_RELAXED);
    __atomic_store_n(&registry->slots[slot].count, 1, __ATOMIC_RELEASE);
    __atomic_or_fetch(&registry->buckets[wine_fsync_waitv_bucket_for(key)].slots[slot >> 6],
                      1ull << (slot & 63), __ATOMIC_SEQ_CST);
    return NULL;
}

static void *sweep_worker(void *unused)
{
    (void)unused;
    int index = __atomic_fetch_add(&sweeper_count, 1, __ATOMIC_ACQ_REL);
    if (index < 2) __atomic_store_n(&sweeper_tids[index], (int)syscall(SYS_gettid), __ATOMIC_RELEASE);
    while (!__atomic_load_n(&sweep_start, __ATOMIC_ACQUIRE)) sched_yield();
    wine_fsync_waitv_sweep_dead(registry);
    __atomic_store_n(&other_sweeper_done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void wait_for_slot_owner_exit(unsigned int slot_index)
{
    uint64_t owner = __atomic_load_n(&registry->slots[slot_index].owner, __ATOMIC_ACQUIRE);
    unsigned int attempt;
    for (attempt = 0; attempt < 1000000; ++attempt)
    {
        if (wine_fsync_waitv_thread_dead(owner)) return;
        sched_yield();
    }
    check(0, "orphan owner TID is fully gone before reaping");
}

static void run_crash(unsigned int stage, void *(*fn)(void *), const char *label)
{
    pthread_t thread;
    injected_stage = stage;
    check(!pthread_create(&thread, NULL, fn, NULL), "create fault thread");
    check(!pthread_join(thread, NULL), "join fault thread");
    wait_for_slot_owner_exit(0);
    injected_stage = 0;
    wine_fsync_waitv_sweep_dead(registry);
    verify_clean(label);
    {
        int slot = wine_fsync_waitv_allocate(registry);
        check(slot >= 0, "reclaimed slot can be reused");
        wine_fsync_waitv_release(registry, (unsigned int)slot);
    }
    wine_fsync_waitv_registry_init(registry);
}

static void test_reaper_death_takeover(void)
{
    pthread_t owner, reaper;
    __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
    injected_stage = WINE_FSYNC_WAITV_TEST_REAPER_CLAIMED;
    __atomic_store_n(&hold_reaper, 0, __ATOMIC_RELEASE);
    /* Create the reaper first so its TID cannot be reused from the dead owner. */
    check(!pthread_create(&reaper, NULL, sweep_worker, NULL),
          "create faulting reaper");
    check(!pthread_create(&owner, NULL, register_orphan_then_exit, NULL),
          "create orphan owner");
    check(!pthread_join(owner, NULL), "join orphan owner");
    wait_for_slot_owner_exit(orphan_slot);
    __atomic_store_n(&sweep_start, 1, __ATOMIC_RELEASE);
    check(!pthread_join(reaper, NULL), "join faulting reaper");
    wait_for_slot_owner_exit(orphan_slot);
    __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
    injected_stage = 0;
    check(__atomic_load_n(&registry->slots[orphan_slot].owner, __ATOMIC_ACQUIRE) != 0,
          "dead reaper leaves a recoverable releasing owner");
    wine_fsync_waitv_sweep_dead(registry);
    verify_clean("dead reaper takeover clears slot");
}

static void test_concurrent_sweepers(void)
{
    unsigned int round;
    for (round = 0; round < 100; ++round)
    {
        pthread_t owner, first, second;
        __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&hold_reaper, 1, __ATOMIC_RELEASE);
        __atomic_store_n(&other_sweeper_done, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_count, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_tids[0], 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_tids[1], 0, __ATOMIC_RELEASE);
        injected_stage = WINE_FSYNC_WAITV_TEST_REAPER_CLAIMED;
        /* Keep both sweeper TIDs alive before creating the orphan owner. */
        check(!pthread_create(&first, NULL, sweep_worker, NULL), "create first sweeper");
        check(!pthread_create(&second, NULL, sweep_worker, NULL), "create second sweeper");
        check(!pthread_create(&owner, NULL, register_orphan_then_exit, NULL),
              "create concurrent-sweep orphan");
        check(!pthread_join(owner, NULL), "join concurrent-sweep orphan");
        wait_for_slot_owner_exit(orphan_slot);
        __atomic_store_n(&sweep_start, 1, __ATOMIC_RELEASE);
        check(!pthread_join(first, NULL), "join first sweeper");
        check(!pthread_join(second, NULL), "join second sweeper");
        __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&hold_reaper, 0, __ATOMIC_RELEASE);
        injected_stage = 0;
        verify_clean("concurrent sweepers leave registry clean");
        wine_fsync_waitv_registry_init(registry);
    }
}

static unsigned int fallback_orphan_slot;
static int fallback_orphan_tid;

static void *fallback_register_then_exit(void *unused);
static void wait_for_fallback_owner_exit(unsigned int slot_index);
static void verify_fallback_clean(const char *label);

static void *fallback_sweep_worker(void *unused)
{
    (void)unused;
    int index = __atomic_fetch_add(&sweeper_count, 1, __ATOMIC_ACQ_REL);
    if (index < 2) __atomic_store_n(&sweeper_tids[index], (int)syscall(SYS_gettid), __ATOMIC_RELEASE);
    while (!__atomic_load_n(&sweep_start, __ATOMIC_ACQUIRE)) sched_yield();
    wine_fsync_waitv_fallback_sweep_dead(registry);
    __atomic_store_n(&other_sweeper_done, 1, __ATOMIC_RELEASE);
    return NULL;
}

static void test_concurrent_fallback_sweepers(void)
{
    unsigned int round;
    for (round = 0; round < 100; ++round)
    {
        pthread_t owner, first, second;
        wine_fsync_waitv_registry_init(registry);
        __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&hold_reaper, 1, __ATOMIC_RELEASE);
        __atomic_store_n(&other_sweeper_done, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_count, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_tids[0], 0, __ATOMIC_RELEASE);
        __atomic_store_n(&sweeper_tids[1], 0, __ATOMIC_RELEASE);
        injected_stage = WINE_FSYNC_WAITV_TEST_FALLBACK_REAPER_CLAIMED;
        /* Keep both sweeper TIDs alive before creating the orphan owner. */
        check(!pthread_create(&first, NULL, fallback_sweep_worker, NULL),
              "create first fallback sweeper");
        check(!pthread_create(&second, NULL, fallback_sweep_worker, NULL),
              "create second fallback sweeper");
        check(!pthread_create(&owner, NULL, fallback_register_then_exit, NULL),
              "create concurrent fallback-sweep orphan");
        check(!pthread_join(owner, NULL), "join concurrent fallback-sweep orphan");
        wait_for_fallback_owner_exit(fallback_orphan_slot);
        __atomic_store_n(&sweep_start, 1, __ATOMIC_RELEASE);
        check(!pthread_join(first, NULL), "join first fallback sweeper");
        check(!pthread_join(second, NULL), "join second fallback sweeper");
        __atomic_store_n(&sweep_start, 0, __ATOMIC_RELEASE);
        __atomic_store_n(&hold_reaper, 0, __ATOMIC_RELEASE);
        injected_stage = 0;
        verify_fallback_clean("concurrent fallback sweepers leave registry clean");
        check(!wine_fsync_waitv_fallback_active(registry),
              "concurrent fallback sweepers clear fallback-active state");
    }
}

static void verify_fallback_clean(const char *label)
{
    unsigned int i;
    for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
    {
        uint64_t owner = __atomic_load_n(&registry->fallback_slots[i].owner, __ATOMIC_ACQUIRE);
        uint64_t bit = __atomic_load_n(&registry->fallback_used[i >> 6], __ATOMIC_ACQUIRE);
        if (owner || (bit & (1ull << (i & 63))))
        {
            fprintf(stderr, "FAIL: %s fallback slot=%u owner=%#llx bit=%#llx\\n",
                    label, i, (unsigned long long)owner, (unsigned long long)bit);
            exit(1);
        }
    }
}

static unsigned int find_fallback_slot_by_tid(int tid)
{
    unsigned int i;
    for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
    {
        uint64_t owner = __atomic_load_n(&registry->fallback_slots[i].owner, __ATOMIC_ACQUIRE);
        if ((uint32_t)owner == (uint32_t)tid) return i;
    }
    check(0, "find fallback slot by owner TID");
    return 0;
}

static void wait_for_fallback_owner_exit(unsigned int slot_index)
{
    uint64_t owner = __atomic_load_n(&registry->fallback_slots[slot_index].owner,
                                     __ATOMIC_ACQUIRE);
    unsigned int attempt;
    for (attempt = 0; attempt < 1000000; ++attempt)
    {
        if (wine_fsync_waitv_thread_dead(owner & WINE_FSYNC_WAITV_OWNER_MASK)) return;
        sched_yield();
    }
    check(0, "fallback owner TID is fully gone before reaping");
}

static void *fallback_register_then_exit(void *unused)
{
    (void)unused;
    fallback_orphan_tid = (int)syscall(SYS_gettid);
    int slot = wine_fsync_waitv_fallback_register(registry);
    if (slot < 0) return (void *)1;
    fallback_orphan_slot = (unsigned int)slot;
    return NULL;
}

static void *fallback_register_release_then_exit(void *unused)
{
    int slot;
    (void)unused;
    fallback_orphan_tid = (int)syscall(SYS_gettid);
    slot = wine_fsync_waitv_fallback_register(registry);
    if (slot < 0) return (void *)1;
    fallback_orphan_slot = (unsigned int)slot;
    wine_fsync_waitv_fallback_unregister(registry, (unsigned int)slot);
    return NULL;
}

static void *fallback_reap_worker(void *unused)
{
    (void)unused;
    wine_fsync_waitv_fallback_sweep_dead(registry);
    return NULL;
}

static void *fallback_register_after_overflow(void *unused)
{
    int slot;
    (void)unused;
    slot = wine_fsync_waitv_fallback_register(registry);
    return slot == -1 ? (void *)1 : (void *)2;
}

static void test_fallback_overflow_skips_reclamation(void)
{
    pthread_t thread;
    void *result = NULL;
    unsigned int i;
    uint64_t live_owner = wine_fsync_waitv_owner();

    wine_fsync_waitv_registry_init(registry);
    for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
    {
        __atomic_store_n(&registry->fallback_slots[i].owner, live_owner, __ATOMIC_RELEASE);
        __atomic_or_fetch(&registry->fallback_used[i >> 6],
                          1ull << (i & 63), __ATOMIC_RELEASE);
    }
    __atomic_store_n(&registry->fallback_overflow, 1, __ATOMIC_RELEASE);

    /* If registration tries to sweep, the hook terminates the worker thread. */
    injected_stage = WINE_FSYNC_WAITV_TEST_FALLBACK_SWEEP;
    check(!pthread_create(&thread, NULL, fallback_register_after_overflow, NULL),
          "create overflow-mode fallback registration");
    check(!pthread_join(thread, &result), "join overflow-mode fallback registration");
    injected_stage = 0;
    check(result == (void *)1, "sticky overflow bypasses fallback allocation and sweep");
    check(wine_fsync_waitv_fallback_active(registry),
          "sticky overflow continues broad sequence notifications");
    for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
        check(__atomic_load_n(&registry->fallback_slots[i].owner, __ATOMIC_ACQUIRE) == live_owner,
              "overflow fast path leaves existing fallback owners untouched");
}

static void test_fallback_owner_recovery(void)
{
    const unsigned int crash_stages[] = {
        WINE_FSYNC_WAITV_TEST_FALLBACK_CLAIMED,
        WINE_FSYNC_WAITV_TEST_FALLBACK_PUBLISHED,
        WINE_FSYNC_WAITV_TEST_FALLBACK_RELEASE_CLAIMED,
        WINE_FSYNC_WAITV_TEST_FALLBACK_USED_CLEARED
    };
    unsigned int n;

    for (n = 0; n < sizeof(crash_stages) / sizeof(crash_stages[0]); ++n)
    {
        pthread_t thread;
        injected_stage = crash_stages[n];
        check(!pthread_create(&thread, NULL,
                              (crash_stages[n] == WINE_FSYNC_WAITV_TEST_FALLBACK_RELEASE_CLAIMED ||
                               crash_stages[n] == WINE_FSYNC_WAITV_TEST_FALLBACK_USED_CLEARED)
                                  ? fallback_register_release_then_exit
                                  : fallback_register_then_exit, NULL),
              "create fallback crash-injection thread");
        check(!pthread_join(thread, NULL), "join fallback crash-injection thread");
        injected_stage = 0;

        if (crash_stages[n] == WINE_FSYNC_WAITV_TEST_FALLBACK_CLAIMED)
            fallback_orphan_slot = find_fallback_slot_by_tid(fallback_orphan_tid);
        wait_for_fallback_owner_exit(fallback_orphan_slot);
        if (crash_stages[n] == WINE_FSYNC_WAITV_TEST_FALLBACK_CLAIMED ||
            crash_stages[n] == WINE_FSYNC_WAITV_TEST_FALLBACK_USED_CLEARED)
            wine_fsync_waitv_fallback_sweep_dead(registry);
        else
            check(wine_fsync_waitv_fallback_active(registry),
                  "published dead owner keeps sequence wake enabled until sweep");
        wine_fsync_waitv_fallback_sweep_dead(registry);
        check(!wine_fsync_waitv_fallback_active(registry),
              "allocation-pressure sweep reclaims dead fallback owner");
        verify_fallback_clean("fallback crash window recovered");
    }

    {
        pthread_t thread;
        check(!pthread_create(&thread, NULL, fallback_register_then_exit, NULL),
              "create fallback orphan owner");
        check(!pthread_join(thread, NULL), "join fallback orphan owner");
        wait_for_fallback_owner_exit(fallback_orphan_slot);
        injected_stage = WINE_FSYNC_WAITV_TEST_FALLBACK_REAPER_CLAIMED;
        check(!pthread_create(&thread, NULL, fallback_reap_worker, NULL),
              "create faulting fallback reaper");
        check(!pthread_join(thread, NULL), "join faulting fallback reaper");
        injected_stage = 0;
        wait_for_fallback_owner_exit(fallback_orphan_slot);
        check(wine_fsync_waitv_fallback_active(registry),
              "dead fallback reaper keeps sequence wake enabled until sweep");
        wine_fsync_waitv_fallback_sweep_dead(registry);
        check(!wine_fsync_waitv_fallback_active(registry),
              "fallback sweep takes over dead fallback reaper");
        verify_fallback_clean("dead fallback reaper takeover");
    }

    {
        pthread_t thread;
        uint64_t dead_owner;
        unsigned int i;
        int slot;

        wine_fsync_waitv_registry_init(registry);
        check(!pthread_create(&thread, NULL, fallback_register_then_exit, NULL),
              "create fallback owner for allocation-pressure sweep");
        check(!pthread_join(thread, NULL), "join fallback owner for allocation-pressure sweep");
        wait_for_fallback_owner_exit(fallback_orphan_slot);
        dead_owner = __atomic_load_n(&registry->fallback_slots[fallback_orphan_slot].owner,
                                     __ATOMIC_ACQUIRE);
        check(dead_owner != 0, "dead fallback owner remains published before pressure sweep");
        for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
        {
            if (i != fallback_orphan_slot)
                __atomic_store_n(&registry->fallback_slots[i].owner, dead_owner, __ATOMIC_RELEASE);
            __atomic_or_fetch(&registry->fallback_used[i >> 6],
                              1ull << (i & 63), __ATOMIC_RELEASE);
        }
        __atomic_store_n(&registry->fallback_words_seen,
                         (1u << WINE_FSYNC_WAITV_FALLBACK_WORDS) - 1, __ATOMIC_SEQ_CST);
        slot = wine_fsync_waitv_fallback_register(registry);
        check(slot >= 0, "fallback allocation pressure reclaims dead owners");
        check(!__atomic_load_n(&registry->fallback_overflow, __ATOMIC_ACQUIRE),
              "successful pressure recovery does not enter overflow mode");
        wine_fsync_waitv_fallback_unregister(registry, (unsigned int)slot);
        verify_fallback_clean("fallback allocation-pressure recovery");
    }

    {
        unsigned int i;
        int slot;
        for (i = 0; i < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++i)
        {
            uint64_t zero = 0;
            check(__atomic_compare_exchange_n(&registry->fallback_slots[i].owner, &zero,
                                               wine_fsync_waitv_owner(), 0,
                                               __ATOMIC_ACQ_REL, __ATOMIC_RELAXED),
                  "fill fallback table for overflow test");
            __atomic_or_fetch(&registry->fallback_used[i >> 6],
                              1ull << (i & 63), __ATOMIC_RELEASE);
        }
        slot = wine_fsync_waitv_fallback_register(registry);
        check(slot == -1, "full fallback table enters overflow mode");
        check(wine_fsync_waitv_fallback_active(registry),
              "overflow mode keeps broad sequence wakeups active");
    }

    wine_fsync_waitv_registry_init(registry);
    {
        int slot = wine_fsync_waitv_fallback_register(registry);
        check(slot >= 0, "fallback slot can be allocated after reset");
        check(wine_fsync_waitv_fallback_active(registry), "live fallback waiter is active");
        wine_fsync_waitv_fallback_unregister(registry, (unsigned int)slot);
        check(!wine_fsync_waitv_fallback_active(registry), "released fallback waiter is inactive");
        verify_fallback_clean("normal fallback unregister");
    }
}

static void test_primary_allocation_pressure(void)
{
    pthread_t owner;
    uint64_t dead_owner;
    unsigned int i;
    int slot;

    wine_fsync_waitv_registry_init(registry);
    check(!pthread_create(&owner, NULL, register_orphan_then_exit, NULL),
          "create primary orphan for allocation-pressure sweep");
    check(!pthread_join(owner, NULL), "join primary orphan for allocation-pressure sweep");
    wait_for_slot_owner_exit(orphan_slot);
    dead_owner = __atomic_load_n(&registry->slots[orphan_slot].owner, __ATOMIC_ACQUIRE);
    check(dead_owner != 0, "dead primary owner remains published before pressure sweep");
    for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
    {
        if (i != orphan_slot)
            __atomic_store_n(&registry->slots[i].owner, dead_owner, __ATOMIC_RELEASE);
        __atomic_or_fetch(&registry->used[i >> 6], 1ull << (i & 63), __ATOMIC_RELEASE);
    }

    slot = wine_fsync_waitv_allocate(registry);
    check(slot >= 0, "primary allocation pressure reclaims dead owners");
    wine_fsync_waitv_release(registry, (unsigned int)slot);
    verify_clean("primary allocation-pressure recovery");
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
    test_reaper_death_takeover();
    test_concurrent_sweepers();
    test_concurrent_fallback_sweepers();
    test_primary_allocation_pressure();
    test_fallback_owner_recovery();
    test_fallback_overflow_skips_reclamation();
    puts("Android FSYNC owner recovery, fallback recovery, and concurrent reaper tests: PASS");
    return 0;
}
