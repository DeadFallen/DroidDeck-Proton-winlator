#define _GNU_SOURCE
#include "../android-fsync-waitv.h"

#include <pthread.h>
#include <sched.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>

#define WAITERS 8
#define ROUNDS 100
#define NOTIFIERS 4
#define KEY_BASE 20000u

struct stress_state
{
    struct wine_fsync_waitv_registry registry;
    uint32_t words[WAITERS][2];
    int results[WAITERS];
    int errors[WAITERS];
    unsigned int done[WAITERS];
    unsigned int notify_round;
    unsigned int notifier_done;
};

static struct stress_state *state;

static void check(int condition, const char *message)
{
    if (!condition)
    {
        fprintf(stderr, "FAIL: %s (errno=%d)\n", message, errno);
        exit(1);
    }
}

static void deadline_after(struct timespec *deadline, long milliseconds)
{
    clock_gettime(CLOCK_MONOTONIC, deadline);
    deadline->tv_nsec += milliseconds * 1000000L;
    deadline->tv_sec += deadline->tv_nsec / 1000000000L;
    deadline->tv_nsec %= 1000000000L;
}

static void wait_until(volatile unsigned int *value, unsigned int target, const char *what)
{
    unsigned int attempts;
    for (attempts = 0; attempts < 10000; ++attempts)
    {
        if (__atomic_load_n(value, __ATOMIC_ACQUIRE) >= target) return;
        usleep(1000);
    }
    check(0, what);
}

static void test_capacity(void)
{
    int slots[WINE_FSYNC_WAITV_SLOTS];
    unsigned int i;

    for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
    {
        slots[i] = wine_fsync_waitv_allocate(&state->registry);
        check(slots[i] >= 0, "allocate every registry slot");
    }
    errno = 0;
    check(wine_fsync_waitv_allocate(&state->registry) == -1 && errno == ENOSPC,
          "registry exhaustion returns ENOSPC");
    for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
        wine_fsync_waitv_release(&state->registry, (unsigned int)slots[i]);
    for (i = 0; i < WINE_FSYNC_WAITV_WORDS; ++i)
        check(__atomic_load_n(&state->registry.used[i], __ATOMIC_ACQUIRE) == 0,
              "capacity test releases every slot");
}

static int key_is_registered(uint32_t key)
{
    uint32_t bucket = wine_fsync_waitv_bucket_for(key);
    unsigned int word;

    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t bits = __atomic_load_n(&state->registry.buckets[bucket].slots[word],
                                        __ATOMIC_ACQUIRE);
        while (bits)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(bits);
            unsigned int index = word * 64 + bit;
            struct wine_fsync_waitv_slot *slot = &state->registry.slots[index];
            uint32_t count = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
            unsigned int i;
            bits &= bits - 1;
            if (count > WINE_FSYNC_WAITV_KEYS) continue;
            for (i = 0; i < count; ++i)
                if (__atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED) == key)
                    return 1;
        }
    }
    return 0;
}

static void *waiter_thread(void *argument)
{
    unsigned int index = (unsigned int)(uintptr_t)argument;
    unsigned int round;

    for (round = 1; round <= ROUNDS; ++round)
    {
        struct wine_fsync_waitv_entry entries[2] = {
            { &state->words[index][0], 0, KEY_BASE + round * WAITERS * 2 + index * 2 },
            { &state->words[index][1], 0, KEY_BASE + round * WAITERS * 2 + index * 2 + 1 }
        };
        struct timespec deadline;
        int result;

        __atomic_store_n(&state->words[index][0], 0, __ATOMIC_SEQ_CST);
        __atomic_store_n(&state->words[index][1], 0, __ATOMIC_SEQ_CST);
        deadline_after(&deadline, 5000);
        result = wine_fsync_waitv_wait(&state->registry, entries, 2,
                                       &deadline, CLOCK_MONOTONIC);
        state->results[index] = result;
        state->errors[index] = result < 0 ? errno : 0;
        if (result != 0) return NULL;
        __atomic_store_n(&state->done[index], round, __ATOMIC_RELEASE);
    }
    return NULL;
}

static void *notifier_thread(void *argument)
{
    unsigned int round, index;
    (void)argument;

    for (round = 1; round <= ROUNDS; ++round)
    {
        wait_until(&state->notify_round, round, "notifier start barrier");
        for (index = 0; index < WAITERS; ++index)
            wine_fsync_waitv_wake(&state->registry, KEY_BASE + round * WAITERS * 2 + index * 2, INT_MAX);
        __atomic_add_fetch(&state->notifier_done, 1, __ATOMIC_RELEASE);
        while (__atomic_load_n(&state->notify_round, __ATOMIC_ACQUIRE) == round)
            usleep(100);
    }
    return NULL;
}

static void test_concurrent_wait_wake(void)
{
    pthread_t waiters[WAITERS], notifiers[NOTIFIERS];
    unsigned int i, round;

    for (i = 0; i < WAITERS; ++i)
        check(!pthread_create(&waiters[i], NULL, waiter_thread, (void *)(uintptr_t)i),
              "create concurrent waiter");
    for (i = 0; i < NOTIFIERS; ++i)
        check(!pthread_create(&notifiers[i], NULL, notifier_thread, NULL),
              "create concurrent notifier");

    for (round = 1; round <= ROUNDS; ++round)
    {
        unsigned int attempt;
        for (attempt = 0; attempt < 10000; ++attempt)
        {
            int all = 1;
            for (i = 0; i < WAITERS; ++i)
                if (!key_is_registered(KEY_BASE + round * WAITERS * 2 + i * 2)) { all = 0; break; }
            if (all) break;
            usleep(1000);
        }
        check(attempt < 10000, "all concurrent waiters register before notification");

        for (i = 0; i < WAITERS; ++i)
            __atomic_store_n(&state->words[i][0], 1, __ATOMIC_SEQ_CST);
        __atomic_store_n(&state->notify_round, round, __ATOMIC_RELEASE);
        wait_until(&state->notifier_done, round * NOTIFIERS,
                   "all concurrent notifiers complete");
        for (i = 0; i < WAITERS; ++i)
            wait_until(&state->done[i], round, "all concurrent waiters complete");
        for (i = 0; i < WAITERS; ++i)
        {
            check(state->results[i] == 0, "waiter returns the signaled object index");
            check(state->errors[i] == 0, "waiter completes without an error");
        }
    }

    /* Release notifier threads from the final round's barrier before joining. */
    __atomic_store_n(&state->notify_round, ROUNDS + 1, __ATOMIC_RELEASE);

    for (i = 0; i < WAITERS; ++i)
        check(!pthread_join(waiters[i], NULL), "join concurrent waiter");
    for (i = 0; i < NOTIFIERS; ++i)
        check(!pthread_join(notifiers[i], NULL), "join concurrent notifier");
    for (i = 0; i < WINE_FSYNC_WAITV_WORDS; ++i)
        check(__atomic_load_n(&state->registry.used[i], __ATOMIC_ACQUIRE) == 0,
              "concurrent stress leaves no registered slots");
}

static int orphan_slot = -1;

static void *orphan_thread(void *unused)
{
    struct wine_fsync_waitv_slot *slot;
    uint32_t key = 777001;
    uint32_t bucket;
    (void)unused;

    orphan_slot = wine_fsync_waitv_allocate(&state->registry);
    if (orphan_slot < 0) return NULL;
    slot = &state->registry.slots[orphan_slot];
    __atomic_store_n(&slot->keys[0], key, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->count, 1, __ATOMIC_RELEASE);
    bucket = wine_fsync_waitv_bucket_for(key);
    __atomic_or_fetch(&state->registry.buckets[bucket].slots[orphan_slot >> 6],
                      1ull << (orphan_slot & 63), __ATOMIC_SEQ_CST);
    return NULL;
}

static void test_dead_thread_sweep(void)
{
    pthread_t thread;
    unsigned int attempt;
    unsigned int index;

    orphan_slot = -1;
    check(!pthread_create(&thread, NULL, orphan_thread, NULL), "create orphan waiter thread");
    check(!pthread_join(thread, NULL), "join orphan waiter thread");
    check(orphan_slot >= 0, "orphan thread allocated a registry slot");
    index = (unsigned int)orphan_slot;
    check(__atomic_load_n(&state->registry.used[index >> 6], __ATOMIC_ACQUIRE) &
          (1ull << (index & 63)), "orphan slot remains allocated after thread exit");

    wine_fsync_waitv_sweep_dead(&state->registry);
    for (attempt = 0; attempt < 100; ++attempt)
    {
        if (!(__atomic_load_n(&state->registry.used[index >> 6], __ATOMIC_ACQUIRE) &
              (1ull << (index & 63)))) break;
        usleep(1000);
        wine_fsync_waitv_sweep_dead(&state->registry);
    }
    check(attempt < 100, "dead thread slot is reclaimed while process remains alive");
}

int main(void)
{
    state = mmap(NULL, sizeof(*state), PROT_READ | PROT_WRITE,
                 MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(state != MAP_FAILED, "shared stress state mapping");
    wine_fsync_waitv_registry_init(&state->registry);

    test_capacity();
    test_concurrent_wait_wake();
    test_dead_thread_sweep();

    puts("Android FSYNC registry concurrency, exhaustion and dead-thread tests: PASS");
    return 0;
}
