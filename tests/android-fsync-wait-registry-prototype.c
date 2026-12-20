#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define REGISTRY_SLOTS 64u
#define REGISTRY_BUCKETS 64u
#define REGISTRY_KEYS 8u

struct wait_entry
{
    uint32_t *address;
    uint32_t expected;
    uint32_t key;
};

struct wait_bucket
{
    uint64_t slots;
};

struct wait_slot
{
    uint32_t wait_word; /* generation << 1; bit 0 means signaled */
    uint32_t count;
    uint64_t owner;     /* pid << 32 | tid */
    uint32_t keys[REGISTRY_KEYS];
};

struct wait_registry
{
    uint64_t used;
    uint32_t generation;
    uint32_t reserved;
    struct wait_bucket buckets[REGISTRY_BUCKETS];
    struct wait_slot slots[REGISTRY_SLOTS];
};

static uint32_t bucket_for(uint32_t key)
{
    return (key * 2654435761u) & (REGISTRY_BUCKETS - 1);
}

static uint64_t current_owner(void)
{
    uint32_t pid = (uint32_t)getpid();
    uint32_t tid = (uint32_t)syscall(SYS_gettid);
    return ((uint64_t)pid << 32) | tid;
}

static int futex_wait_word(uint32_t *address, uint32_t expected,
                           const struct timespec *deadline, clockid_t clock_id)
{
    int operation = FUTEX_WAIT_BITSET;
    if (deadline && clock_id == CLOCK_REALTIME) operation |= FUTEX_CLOCK_REALTIME;
    return syscall(SYS_futex, address, operation, expected, deadline, NULL,
                   FUTEX_BITSET_MATCH_ANY);
}

static int futex_wake_word(uint32_t *address, int count)
{
    return syscall(SYS_futex, address, FUTEX_WAKE, count, NULL, NULL, 0);
}

static int changed_index(const struct wait_entry *entries, unsigned int count)
{
    unsigned int i;
    for (i = 0; i < count; ++i)
        if (__atomic_load_n(entries[i].address, __ATOMIC_SEQ_CST) != entries[i].expected)
            return (int)i;
    return -1;
}

static void unregister_slot(struct wait_registry *registry, unsigned int slot_index,
                            const uint32_t *keys, unsigned int count)
{
    uint64_t bit = 1ull << slot_index;
    unsigned int i, j;

    for (i = 0; i < count; ++i)
    {
        uint32_t bucket = bucket_for(keys[i]);
        for (j = 0; j < i; ++j)
            if (bucket_for(keys[j]) == bucket) break;
        if (j == i)
            __atomic_and_fetch(&registry->buckets[bucket].slots, ~bit, __ATOMIC_SEQ_CST);
    }
}

static void release_slot(struct wait_registry *registry, unsigned int slot_index)
{
    struct wait_slot *slot = &registry->slots[slot_index];
    uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
    uint32_t keys[REGISTRY_KEYS], count, i;

    if (!owner || !__atomic_compare_exchange_n(&slot->owner, &owner, 0, 0,
                                                __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        return;

    count = __atomic_load_n(&slot->count, __ATOMIC_RELAXED);
    if (count > REGISTRY_KEYS) count = REGISTRY_KEYS;
    for (i = 0; i < count; ++i)
        keys[i] = __atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED);

    unregister_slot(registry, slot_index, keys, count);
    __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->wait_word, 0, __ATOMIC_RELEASE);
    __atomic_and_fetch(&registry->used, ~(1ull << slot_index), __ATOMIC_RELEASE);
}

static void sweep_dead_slots(struct wait_registry *registry)
{
    uint64_t used = __atomic_load_n(&registry->used, __ATOMIC_ACQUIRE);

    while (used)
    {
        unsigned int index = (unsigned int)__builtin_ctzll(used);
        struct wait_slot *slot = &registry->slots[index];
        uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
        used &= used - 1;

        if (owner)
        {
            uint32_t pid = (uint32_t)(owner >> 32);
            uint32_t tid = (uint32_t)owner;
            int saved_errno = errno;
            int result = syscall(SYS_tgkill, pid, tid, 0);
            int dead = result == -1 && errno == ESRCH;
            errno = saved_errno;
            if (dead) release_slot(registry, index);
        }
    }
}

static int allocate_slot(struct wait_registry *registry)
{
    uint64_t used;
    unsigned int index;
    struct wait_slot *slot;
    uint32_t generation;

retry:
    used = __atomic_load_n(&registry->used, __ATOMIC_RELAXED);
    while (~used)
    {
        index = (unsigned int)__builtin_ctzll(~used);
        if (__atomic_compare_exchange_n(&registry->used, &used, used | (1ull << index),
                                        0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        {
            slot = &registry->slots[index];
            generation = __atomic_add_fetch(&registry->generation, 1, __ATOMIC_RELAXED)
                         & 0x7fffffffu;
            if (!generation) generation = 1;
            __atomic_store_n(&slot->wait_word, generation << 1, __ATOMIC_RELAXED);
            __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
            __atomic_store_n(&slot->owner, current_owner(), __ATOMIC_RELEASE);
            return (int)index;
        }
    }

    sweep_dead_slots(registry);
    used = __atomic_load_n(&registry->used, __ATOMIC_RELAXED);
    if (used != UINT64_MAX) goto retry;
    errno = ENOSPC;
    return -1;
}

static int registry_wake(struct wait_registry *registry, uint32_t key, int max_wake)
{
    uint32_t bucket_index = bucket_for(key);
    uint64_t bits = __atomic_load_n(&registry->buckets[bucket_index].slots, __ATOMIC_ACQUIRE);
    int woken = 0;

    if (max_wake <= 0) return 0;
    while (bits)
    {
        unsigned int index = (unsigned int)__builtin_ctzll(bits);
        struct wait_slot *slot = &registry->slots[index];
        uint32_t expected = __atomic_load_n(&slot->wait_word, __ATOMIC_ACQUIRE);
        uint32_t count = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
        unsigned int i;
        int matches = 0;
        bits &= bits - 1;

        if (!expected || (expected & 1) || count > REGISTRY_KEYS) continue;
        for (i = 0; i < count; ++i)
            if (__atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED) == key)
            {
                matches = 1;
                break;
            }
        if (!matches) continue;

        if (__atomic_compare_exchange_n(&slot->wait_word, &expected, expected | 1, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        {
            futex_wake_word(&slot->wait_word, 1);
            if (++woken >= max_wake) break;
        }
    }
    return woken;
}

static int registry_waitv(struct wait_registry *registry, const struct wait_entry *entries,
                          unsigned int count, const struct timespec *deadline,
                          clockid_t clock_id)
{
    struct wait_slot *slot;
    uint32_t keys[REGISTRY_KEYS];
    uint32_t expected_word;
    unsigned int i, j;
    int slot_index, result, error = 0;

    if (!registry || !entries || !count || count > REGISTRY_KEYS ||
        (deadline && clock_id != CLOCK_MONOTONIC && clock_id != CLOCK_REALTIME))
    {
        errno = EINVAL;
        return -1;
    }

    for (i = 0; i < count; ++i)
    {
        if (!entries[i].address || ((uintptr_t)entries[i].address & 3))
        {
            errno = EINVAL;
            return -1;
        }
    }

    if (count == 1)
    {
        if (__atomic_load_n(entries[0].address, __ATOMIC_SEQ_CST) != entries[0].expected)
            return 0;
        return futex_wait_word(entries[0].address, entries[0].expected, deadline, clock_id);
    }

    for (i = 0; i < count; ++i)
    {
        if (entries[i].key == UINT32_MAX)
        {
            errno = ENOTSUP;
            return -1;
        }
        keys[i] = entries[i].key;
    }

    if ((slot_index = allocate_slot(registry)) < 0) return -1;
    slot = &registry->slots[slot_index];
    expected_word = __atomic_load_n(&slot->wait_word, __ATOMIC_RELAXED);

    for (i = 0; i < count; ++i)
        __atomic_store_n(&slot->keys[i], keys[i], __ATOMIC_RELAXED);
    __atomic_store_n(&slot->count, count, __ATOMIC_RELEASE);

    for (i = 0; i < count; ++i)
    {
        uint32_t bucket = bucket_for(keys[i]);
        for (j = 0; j < i; ++j)
            if (bucket_for(keys[j]) == bucket) break;
        if (j == i)
            __atomic_or_fetch(&registry->buckets[bucket].slots, 1ull << slot_index,
                              __ATOMIC_SEQ_CST);
    }

    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    result = changed_index(entries, count);
    if (result >= 0)
    {
        release_slot(registry, slot_index);
        return result;
    }

    while (__atomic_load_n(&slot->wait_word, __ATOMIC_ACQUIRE) == expected_word)
    {
        long ret = futex_wait_word(&slot->wait_word, expected_word, deadline, clock_id);
        if (ret == -1)
        {
            if (errno == EAGAIN) continue;
            error = errno;
            break;
        }
    }

    release_slot(registry, slot_index);
    if (error)
    {
        errno = error;
        return -1;
    }

    result = changed_index(entries, count);
    return result < 0 ? 0 : result;
}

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

struct test_shared
{
    struct wait_registry registry;
    uint32_t words[8][2];
    uint32_t ready[8];
    int results[8];
    int errors[8];
};

static int all_registered(struct wait_registry *registry, unsigned int count)
{
    unsigned int i, found = 0;
    uint64_t used = __atomic_load_n(&registry->used, __ATOMIC_ACQUIRE);
    for (i = 0; i < REGISTRY_SLOTS; ++i)
        if (used & (1ull << i))
        {
            struct wait_slot *slot = &registry->slots[i];
            uint32_t key_index, key_count = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
            if (key_count != 2) return 0;
            for (key_index = 0; key_index < key_count; ++key_index)
            {
                uint32_t bucket = bucket_for(__atomic_load_n(&slot->keys[key_index], __ATOMIC_RELAXED));
                if (!(__atomic_load_n(&registry->buckets[bucket].slots, __ATOMIC_ACQUIRE) &
                      (1ull << i)))
                    return 0;
            }
            ++found;
        }
    return found == count;
}

static void test_selective_wake(struct test_shared *shared)
{
    pid_t children[8];
    unsigned int i, attempt;
    int status, exited;

    for (i = 0; i < 8; ++i)
    {
        shared->words[i][0] = 0;
        shared->words[i][1] = 0;
        shared->ready[i] = 0;
        shared->results[i] = -99;
        shared->errors[i] = 0;
        children[i] = fork();
        check(children[i] >= 0, "fork selective waiter");
        if (!children[i])
        {
            struct wait_entry entries[2] = {
                { &shared->words[i][0], 0, 100 + i * 1024 },
                { &shared->words[i][1], 0, 200 + i * 1024 }
            };
            struct timespec deadline;
            int result;

            __atomic_store_n(&shared->ready[i], 1, __ATOMIC_RELEASE);
            deadline_after(&deadline, 4000);
            result = registry_waitv(&shared->registry, entries, 2, &deadline, CLOCK_MONOTONIC);
            shared->results[i] = result;
            shared->errors[i] = errno;
            _exit(0);
        }
    }

    for (i = 0; i < 8; ++i)
        while (!__atomic_load_n(&shared->ready[i], __ATOMIC_ACQUIRE)) usleep(1000);

    for (attempt = 0; attempt < 2000; ++attempt)
    {
        if (all_registered(&shared->registry, 8)) break;
        usleep(1000);
    }
    check(attempt < 2000, "all waiters registered their keys");

    /* This wake must reach only waiter 0, even if buckets collide. */
    __atomic_store_n(&shared->words[0][0], 1, __ATOMIC_SEQ_CST);
    check(registry_wake(&shared->registry, 100, INT_MAX) == 1,
          "object wake selects exactly one waiter");
    exited = 0;
    for (attempt = 0; attempt < 200; ++attempt)
    {
        if (waitpid(children[0], &status, WNOHANG) == children[0])
        {
            exited = 1;
            break;
        }
        usleep(10000);
    }
    check(exited && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "selected waiter exits");
    check(shared->results[0] == 0, "selected waiter reports changed vector entry");

    for (i = 1; i < 8; ++i)
        check(waitpid(children[i], &status, WNOHANG) == 0,
              "unrelated waiters remain asleep");

    for (i = 1; i < 8; ++i)
    {
        __atomic_store_n(&shared->words[i][1], 1, __ATOMIC_SEQ_CST);
        check(registry_wake(&shared->registry, 200 + i * 1024, INT_MAX) == 1,
              "second object wake selects its own waiter");
    }

    for (i = 1; i < 8; ++i)
    {
        check(waitpid(children[i], &status, 0) == children[i], "waitpid selective waiter");
        check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "selective waiter exit status");
        check(shared->results[i] == 1, "waiter reports its second vector entry");
    }
    check(__atomic_load_n(&shared->registry.used, __ATOMIC_ACQUIRE) == 0,
          "all wait slots released");
}

static void test_timeout_and_early_state(struct test_shared *shared)
{
    struct wait_entry entries[2] = {
        { &shared->words[0][0], 0, 501 },
        { &shared->words[0][1], 0, 502 }
    };
    struct timespec deadline;
    int result;

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    deadline_after(&deadline, 50);
    result = registry_waitv(&shared->registry, entries, 2, &deadline, CLOCK_MONOTONIC);
    check(result == -1 && errno == ETIMEDOUT, "absolute timeout");

    __atomic_store_n(&shared->words[0][1], 1, __ATOMIC_SEQ_CST);
    result = registry_waitv(&shared->registry, entries, 2, NULL, CLOCK_MONOTONIC);
    check(result == 1, "state change before registration");
}

int main(void)
{
    struct test_shared *shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                                      MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(shared != MAP_FAILED, "shared mmap");
    test_timeout_and_early_state(shared);
    test_selective_wake(shared);
    puts("Android FSYNC selective wait registry prototype: PASS");
    return 0;
}
