#ifndef WINE_ANDROID_FSYNC_WAITV_H
#define WINE_ANDROID_FSYNC_WAITV_H

/*
 * Shared, selective wait registry for Android Wine FSYNC.
 *
 * The registry lets a multi-object waiter sleep on one ordinary futex while
 * signalers wake only slots registered for the object that changed. Object
 * keys are Wine FSYNC shared-memory indices, not process-local pointers.
 */

#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#define WINE_FSYNC_WAITV_SLOTS       1024u
#define WINE_FSYNC_WAITV_BUCKETS     1024u
#define WINE_FSYNC_WAITV_KEYS        128u
#define WINE_FSYNC_WAITV_WORDS       (WINE_FSYNC_WAITV_SLOTS / 64u)
#define WINE_FSYNC_WAITV_NO_KEY      UINT32_MAX
#define WINE_FSYNC_WAITV_VERSION     1u
#define WINE_FSYNC_WAITV_MAGIC       UINT64_C(0x5741495456524547)

struct wine_fsync_waitv_entry
{
    uint32_t *address;
    uint32_t expected;
    uint32_t key;
};

struct wine_fsync_waitv_bucket
{
    uint64_t slots[WINE_FSYNC_WAITV_WORDS];
};

struct wine_fsync_waitv_slot
{
    /* Even generation while waiting; odd generation after a matching wake. */
    uint32_t futex_word;
    uint32_t count;
    uint64_t owner; /* Linux pid in the high half, tid in the low half. */
    uint32_t keys[WINE_FSYNC_WAITV_KEYS];
};

struct wine_fsync_waitv_registry
{
    uint64_t magic;
    uint32_t version;
    uint32_t generation;
    uint32_t fallback_waiters;
    uint32_t reserved;
    uint64_t used[WINE_FSYNC_WAITV_WORDS];
    struct wine_fsync_waitv_bucket buckets[WINE_FSYNC_WAITV_BUCKETS];
    struct wine_fsync_waitv_slot slots[WINE_FSYNC_WAITV_SLOTS];
};

static inline uint32_t wine_fsync_waitv_bucket_for(uint32_t key)
{
    return (key * 2654435761u) & (WINE_FSYNC_WAITV_BUCKETS - 1);
}

static inline void wine_fsync_waitv_registry_init(struct wine_fsync_waitv_registry *registry)
{
    __builtin_memset(registry, 0, sizeof(*registry));
    registry->version = WINE_FSYNC_WAITV_VERSION;
    __atomic_store_n(&registry->magic, WINE_FSYNC_WAITV_MAGIC, __ATOMIC_RELEASE);
}

static inline int wine_fsync_waitv_registry_valid(const struct wine_fsync_waitv_registry *registry)
{
    return registry &&
           __atomic_load_n(&registry->magic, __ATOMIC_ACQUIRE) == WINE_FSYNC_WAITV_MAGIC &&
           registry->version == WINE_FSYNC_WAITV_VERSION;
}

static inline uint64_t wine_fsync_waitv_owner(void)
{
    uint32_t pid = (uint32_t)getpid();
    uint32_t tid = (uint32_t)syscall(SYS_gettid);
    return ((uint64_t)pid << 32) | tid;
}

static inline int wine_fsync_waitv_futex_wait(uint32_t *address, uint32_t expected,
                                               const struct timespec *deadline,
                                               clockid_t clock_id)
{
    int operation = FUTEX_WAIT_BITSET;
    if (deadline && clock_id == CLOCK_REALTIME) operation |= FUTEX_CLOCK_REALTIME;
    return syscall(SYS_futex, address, operation, expected, deadline, NULL,
                   FUTEX_BITSET_MATCH_ANY);
}

static inline int wine_fsync_waitv_futex_wake(uint32_t *address, int count)
{
    return syscall(SYS_futex, address, FUTEX_WAKE, count, NULL, NULL, 0);
}

static inline int wine_fsync_waitv_changed(const struct wine_fsync_waitv_entry *entries,
                                            unsigned int count)
{
    unsigned int i;
    for (i = 0; i < count; ++i)
        if (__atomic_load_n(entries[i].address, __ATOMIC_SEQ_CST) != entries[i].expected)
            return (int)i;
    return -1;
}

static inline void wine_fsync_waitv_unregister(struct wine_fsync_waitv_registry *registry,
                                                unsigned int slot_index,
                                                const uint32_t *keys,
                                                unsigned int count)
{
    uint64_t bit = 1ull << (slot_index & 63);
    unsigned int i, j;

    for (i = 0; i < count; ++i)
    {
        uint32_t bucket = wine_fsync_waitv_bucket_for(keys[i]);
        for (j = 0; j < i; ++j)
            if (wine_fsync_waitv_bucket_for(keys[j]) == bucket) break;
        if (j == i)
            __atomic_and_fetch(&registry->buckets[bucket].slots[slot_index >> 6],
                               ~bit, __ATOMIC_SEQ_CST);
    }
}

static inline void wine_fsync_waitv_release(struct wine_fsync_waitv_registry *registry,
                                             unsigned int slot_index)
{
    struct wine_fsync_waitv_slot *slot = &registry->slots[slot_index];
    uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
    uint32_t keys[WINE_FSYNC_WAITV_KEYS], count, i;

    if (!owner || !__atomic_compare_exchange_n(&slot->owner, &owner, 0, 0,
                                                __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        return;

    count = __atomic_load_n(&slot->count, __ATOMIC_RELAXED);
    if (count > WINE_FSYNC_WAITV_KEYS) count = WINE_FSYNC_WAITV_KEYS;
    for (i = 0; i < count; ++i)
        keys[i] = __atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED);

    wine_fsync_waitv_unregister(registry, slot_index, keys, count);
    __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->futex_word, 0, __ATOMIC_RELEASE);
    __atomic_and_fetch(&registry->used[slot_index >> 6],
                       ~(1ull << (slot_index & 63)), __ATOMIC_RELEASE);
}

static inline void wine_fsync_waitv_sweep_dead(struct wine_fsync_waitv_registry *registry)
{
    unsigned int word;

    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t used = __atomic_load_n(&registry->used[word], __ATOMIC_ACQUIRE);
        while (used)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(used);
            unsigned int index = word * 64 + bit;
            struct wine_fsync_waitv_slot *slot = &registry->slots[index];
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
                if (dead) wine_fsync_waitv_release(registry, index);
            }
        }
    }
}

static inline int wine_fsync_waitv_allocate(struct wine_fsync_waitv_registry *registry)
{
    unsigned int word;

retry:
    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t used = __atomic_load_n(&registry->used[word], __ATOMIC_RELAXED);
        while (~used)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(~used);
            if (__atomic_compare_exchange_n(&registry->used[word], &used,
                                            used | (1ull << bit), 0,
                                            __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
            {
                unsigned int index = word * 64 + bit;
                struct wine_fsync_waitv_slot *slot = &registry->slots[index];
                uint32_t generation = (__atomic_add_fetch(&registry->generation, 1,
                                                            __ATOMIC_RELAXED) & 0x7fffffffu);
                if (!generation) generation = 1;
                __atomic_store_n(&slot->futex_word, generation << 1, __ATOMIC_RELAXED);
                __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
                __atomic_store_n(&slot->owner, wine_fsync_waitv_owner(), __ATOMIC_RELEASE);
                return (int)index;
            }
        }
    }

    wine_fsync_waitv_sweep_dead(registry);
    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
        if (__atomic_load_n(&registry->used[word], __ATOMIC_RELAXED) != UINT64_MAX)
            goto retry;

    errno = ENOSPC;
    return -1;
}

static inline int wine_fsync_waitv_wake(struct wine_fsync_waitv_registry *registry,
                                         uint32_t key, int max_wake)
{
    uint32_t bucket_index = wine_fsync_waitv_bucket_for(key);
    int woken = 0;
    unsigned int word;

    if (!wine_fsync_waitv_registry_valid(registry) || max_wake <= 0) return 0;

    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t bits = __atomic_load_n(&registry->buckets[bucket_index].slots[word],
                                        __ATOMIC_ACQUIRE);
        while (bits)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(bits);
            unsigned int index = word * 64 + bit;
            struct wine_fsync_waitv_slot *slot = &registry->slots[index];
            uint32_t expected = __atomic_load_n(&slot->futex_word, __ATOMIC_ACQUIRE);
            uint32_t count = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
            unsigned int i;
            int matches = 0;
            bits &= bits - 1;

            if (!expected || (expected & 1) || count > WINE_FSYNC_WAITV_KEYS) continue;
            for (i = 0; i < count; ++i)
                if (__atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED) == key)
                {
                    matches = 1;
                    break;
                }
            if (!matches) continue;

            if (__atomic_compare_exchange_n(&slot->futex_word, &expected, expected | 1, 0,
                                            __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
            {
                wine_fsync_waitv_futex_wake(&slot->futex_word, 1);
                if (++woken >= max_wake) return woken;
            }
        }
    }
    return woken;
}

static inline int wine_fsync_waitv_wait(struct wine_fsync_waitv_registry *registry,
                                         const struct wine_fsync_waitv_entry *entries,
                                         unsigned int count,
                                         const struct timespec *deadline,
                                         clockid_t clock_id)
{
    struct wine_fsync_waitv_slot *slot;
    uint32_t keys[WINE_FSYNC_WAITV_KEYS], expected_word;
    unsigned int i, j;
    int slot_index, result, error = 0;

    if (!wine_fsync_waitv_registry_valid(registry) || !entries || !count ||
        count > WINE_FSYNC_WAITV_KEYS ||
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
        return wine_fsync_waitv_futex_wait(entries[0].address, entries[0].expected,
                                            deadline, clock_id);
    }

    for (i = 0; i < count; ++i)
    {
        if (entries[i].key == WINE_FSYNC_WAITV_NO_KEY)
        {
            errno = ENOTSUP;
            return -1;
        }
        keys[i] = entries[i].key;
    }

    if ((slot_index = wine_fsync_waitv_allocate(registry)) < 0) return -1;
    slot = &registry->slots[slot_index];
    expected_word = __atomic_load_n(&slot->futex_word, __ATOMIC_RELAXED);

    for (i = 0; i < count; ++i)
        __atomic_store_n(&slot->keys[i], keys[i], __ATOMIC_RELAXED);
    __atomic_store_n(&slot->count, count, __ATOMIC_RELEASE);

    for (i = 0; i < count; ++i)
    {
        uint32_t bucket = wine_fsync_waitv_bucket_for(keys[i]);
        for (j = 0; j < i; ++j)
            if (wine_fsync_waitv_bucket_for(keys[j]) == bucket) break;
        if (j == i)
            __atomic_or_fetch(&registry->buckets[bucket].slots[slot_index >> 6],
                              1ull << (slot_index & 63), __ATOMIC_SEQ_CST);
    }

    __atomic_thread_fence(__ATOMIC_SEQ_CST);
    result = wine_fsync_waitv_changed(entries, count);
    if (result >= 0)
    {
        wine_fsync_waitv_release(registry, slot_index);
        return result;
    }

    for (;;)
    {
        while (__atomic_load_n(&slot->futex_word, __ATOMIC_ACQUIRE) == expected_word)
        {
            long ret = wine_fsync_waitv_futex_wait(&slot->futex_word, expected_word,
                                                   deadline, clock_id);
            if (ret == -1)
            {
                if (errno == EAGAIN) continue;
                error = errno;
                break;
            }
        }
        if (error) break;

        result = wine_fsync_waitv_changed(entries, count);
        if (result >= 0) break;

        /*
         * A stale/spurious wake is not a successful wait-any result. Re-arm
         * with a fresh generation while remaining registered, then recheck
         * object state to close the signal-before-rearm race.
         */
        expected_word += 2;
        if (!expected_word) expected_word = 2;
        __atomic_store_n(&slot->futex_word, expected_word, __ATOMIC_RELEASE);
        __atomic_thread_fence(__ATOMIC_SEQ_CST);
        result = wine_fsync_waitv_changed(entries, count);
        if (result >= 0) break;
    }

    wine_fsync_waitv_release(registry, slot_index);
    if (error)
    {
        errno = error;
        return -1;
    }

    return result;
}

#endif /* WINE_ANDROID_FSYNC_WAITV_H */
