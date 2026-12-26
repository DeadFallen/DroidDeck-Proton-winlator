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
#define WINE_FSYNC_WAITV_FALLBACK_SLOTS 1024u
#define WINE_FSYNC_WAITV_FALLBACK_WORDS (WINE_FSYNC_WAITV_FALLBACK_SLOTS / 64u)
#define WINE_FSYNC_WAITV_NO_KEY      UINT32_MAX
#define WINE_FSYNC_WAITV_VERSION     3u
#define WINE_FSYNC_WAITV_MAGIC       UINT64_C(0x5741495456524547)

struct wine_fsync_waitv_entry
{
    uint32_t *address;
    uint32_t expected;
    uint32_t key;
};

struct wine_fsync_waitv_bucket
{
    /* Sticky summary: only words that have ever held slots need scanning. */
    uint32_t words_seen;
    uint32_t reserved;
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

struct wine_fsync_waitv_fallback_slot
{
    uint64_t owner; /* PID/TID; high bit marks a cleanup owner. */
};

struct wine_fsync_waitv_registry
{
    uint64_t magic;
    uint32_t version;
    uint32_t generation;
    uint32_t fallback_overflow;
    /* Sticky summary of fallback_used words; published after each bitmap bit. */
    uint32_t fallback_words_seen;
    uint64_t fallback_used[WINE_FSYNC_WAITV_FALLBACK_WORDS];
    struct wine_fsync_waitv_fallback_slot fallback_slots[WINE_FSYNC_WAITV_FALLBACK_SLOTS];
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

#define WINE_FSYNC_WAITV_OWNER_RELEASING (UINT64_C(1) << 63)
#define WINE_FSYNC_WAITV_OWNER_MASK      (~WINE_FSYNC_WAITV_OWNER_RELEASING)
#define WINE_FSYNC_WAITV_TEST_ALLOC_CLAIMED 1u
#define WINE_FSYNC_WAITV_TEST_RELEASE_CLAIMED 2u
#define WINE_FSYNC_WAITV_TEST_USED_CLEARED 3u
#define WINE_FSYNC_WAITV_TEST_REAPER_CLAIMED 4u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_CLAIMED 5u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_PUBLISHED 6u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_RELEASE_CLAIMED 7u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_USED_CLEARED 8u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_REAPER_CLAIMED 9u
#define WINE_FSYNC_WAITV_TEST_BUCKET_BIT_PUBLISHED 10u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_BITMAP_PUBLISHED 11u
#define WINE_FSYNC_WAITV_TEST_SEQUENCE_SNAPSHOT 12u
#define WINE_FSYNC_WAITV_TEST_SEQUENCE_BEFORE_WAIT 13u
#define WINE_FSYNC_WAITV_TEST_WAKE_BITMAP_SNAPSHOT 14u
#define WINE_FSYNC_WAITV_TEST_FALLBACK_SWEEP 15u
#ifndef WINE_FSYNC_WAITV_TEST_HOOK
#define WINE_FSYNC_WAITV_TEST_HOOK(stage) ((void)0)
#endif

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

static inline void wine_fsync_waitv_cleanup_claimed(struct wine_fsync_waitv_registry *registry,
                                                     unsigned int slot_index)
{
    struct wine_fsync_waitv_slot *slot = &registry->slots[slot_index];
    uint32_t keys[WINE_FSYNC_WAITV_KEYS], count, i;
    count = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
    if (count > WINE_FSYNC_WAITV_KEYS) count = WINE_FSYNC_WAITV_KEYS;
    for (i = 0; i < count; ++i)
        keys[i] = __atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED);
    wine_fsync_waitv_unregister(registry, slot_index, keys, count);
    __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->futex_word, 0, __ATOMIC_RELEASE);
    __atomic_and_fetch(&registry->used[slot_index >> 6],
                       ~(1ull << (slot_index & 63)), __ATOMIC_RELEASE);
    WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_USED_CLEARED);
    __atomic_store_n(&slot->owner, 0, __ATOMIC_RELEASE);
}

static inline void wine_fsync_waitv_fallback_clear(struct wine_fsync_waitv_registry *registry,
                                                        unsigned int index)
{
    __atomic_and_fetch(&registry->fallback_used[index >> 6],
                       ~(1ull << (index & 63)), __ATOMIC_RELEASE);
    WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_USED_CLEARED);
    __atomic_store_n(&registry->fallback_slots[index].owner, 0, __ATOMIC_RELEASE);
}

static inline int wine_fsync_waitv_thread_dead(uint64_t owner)
{
    uint32_t pid = (uint32_t)((owner & WINE_FSYNC_WAITV_OWNER_MASK) >> 32);
    uint32_t tid = (uint32_t)owner;
    int saved_errno = errno;
    int result;
    int dead;
    do result = syscall(SYS_tgkill, pid, tid, 0);
    while (result == -1 && errno == EINTR);
    dead = result == -1 && errno == ESRCH;
    errno = saved_errno;
    return dead;
}

static inline void wine_fsync_waitv_fallback_sweep_dead(struct wine_fsync_waitv_registry *registry)
{
    unsigned int index;
    uint64_t reaper = wine_fsync_waitv_owner() | WINE_FSYNC_WAITV_OWNER_RELEASING;

    for (index = 0; index < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++index)
    {
        struct wine_fsync_waitv_fallback_slot *slot = &registry->fallback_slots[index];
        uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
        uint64_t identity = owner & WINE_FSYNC_WAITV_OWNER_MASK;

        if (!owner || !wine_fsync_waitv_thread_dead(identity)) continue;
        if (__atomic_compare_exchange_n(&slot->owner, &owner, reaper, 0,
                                         __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        {
            WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_REAPER_CLAIMED);
            wine_fsync_waitv_fallback_clear(registry, index);
        }
    }
}

static inline int wine_fsync_waitv_fallback_register(struct wine_fsync_waitv_registry *registry)
{
    unsigned int index;
    uint64_t owner;

    /*
     * Overflow is sticky for the wineserver lifetime. Broad sequence wakeups
     * are already guaranteed, so do not scan, probe owners, or consume slots.
     */
    if (__atomic_load_n(&registry->fallback_overflow, __ATOMIC_ACQUIRE)) return -1;
    owner = wine_fsync_waitv_owner();

retry:
    for (index = 0; index < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++index)
    {
        uint64_t free_owner = 0;
        if (!__atomic_compare_exchange_n(&registry->fallback_slots[index].owner,
                                         &free_owner, owner, 0,
                                         __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
            continue;
        WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_CLAIMED);
        __atomic_or_fetch(&registry->fallback_used[index >> 6],
                          1ull << (index & 63), __ATOMIC_RELEASE);
        WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_BITMAP_PUBLISHED);
        __atomic_or_fetch(&registry->fallback_words_seen, 1u << (index >> 6),
                          __ATOMIC_SEQ_CST);
        WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_PUBLISHED);
        return (int)index;
    }

    WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_SWEEP);
    wine_fsync_waitv_fallback_sweep_dead(registry);
    for (index = 0; index < WINE_FSYNC_WAITV_FALLBACK_SLOTS; ++index)
        if (!__atomic_load_n(&registry->fallback_slots[index].owner, __ATOMIC_ACQUIRE))
            goto retry;

    /* Capacity exhaustion degrades to broad wakeups, never to missed wakes. */
    __atomic_store_n(&registry->fallback_overflow, 1, __ATOMIC_RELEASE);
    return -1;
}

static inline void wine_fsync_waitv_fallback_unregister(struct wine_fsync_waitv_registry *registry,
                                                          unsigned int index)
{
    struct wine_fsync_waitv_fallback_slot *slot = &registry->fallback_slots[index];
    uint64_t owner = wine_fsync_waitv_owner();

    if (!__atomic_compare_exchange_n(&slot->owner, &owner,
                                     owner | WINE_FSYNC_WAITV_OWNER_RELEASING, 0,
                                     __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        return;
    WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_FALLBACK_RELEASE_CLAIMED);
    wine_fsync_waitv_fallback_clear(registry, index);
}

static inline int wine_fsync_waitv_fallback_active(struct wine_fsync_waitv_registry *registry)
{
    uint32_t words;
    if (__atomic_load_n(&registry->fallback_overflow, __ATOMIC_ACQUIRE)) return 1;

    /*
     * This function runs on every object notification. Keep it syscall-free
     * and scan only bitmap words that have ever held a fallback owner. The
     * sticky summary is published after the corresponding bitmap bit with
     * sequentially consistent ordering, so observing it also makes the bitmap
     * publication visible.
     * Dead owners are reclaimed on fallback-table allocation pressure.
     */
    words = __atomic_load_n(&registry->fallback_words_seen, __ATOMIC_SEQ_CST);
    while (words)
    {
        unsigned int word = (unsigned int)__builtin_ctz(words);
        words &= words - 1;
        if (__atomic_load_n(&registry->fallback_used[word], __ATOMIC_ACQUIRE))
            return 1;
    }
    return 0;
}

static inline void wine_fsync_waitv_sweep_dead(struct wine_fsync_waitv_registry *registry)
{
    unsigned int index;
    uint64_t reaper = wine_fsync_waitv_owner() | WINE_FSYNC_WAITV_OWNER_RELEASING;
    for (index = 0; index < WINE_FSYNC_WAITV_SLOTS; ++index)
    {
        struct wine_fsync_waitv_slot *slot = &registry->slots[index];
        uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
        if (!owner || !wine_fsync_waitv_thread_dead(owner)) continue;
        if (__atomic_compare_exchange_n(&slot->owner, &owner, reaper, 0,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        {
            WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_REAPER_CLAIMED);
            wine_fsync_waitv_cleanup_claimed(registry, index);
        }
    }
}

static inline void wine_fsync_waitv_release(struct wine_fsync_waitv_registry *registry,
                                             unsigned int slot_index)
{
    struct wine_fsync_waitv_slot *slot = &registry->slots[slot_index];
    uint64_t owner = wine_fsync_waitv_owner();
    if (!__atomic_compare_exchange_n(&slot->owner, &owner,
                                     owner | WINE_FSYNC_WAITV_OWNER_RELEASING, 0,
                                     __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
        return;
    WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_RELEASE_CLAIMED);
    wine_fsync_waitv_cleanup_claimed(registry, slot_index);
}

static inline int wine_fsync_waitv_allocate(struct wine_fsync_waitv_registry *registry)
{
    unsigned int index;
    uint64_t owner = wine_fsync_waitv_owner();
retry:
    for (index = 0; index < WINE_FSYNC_WAITV_SLOTS; ++index)
    {
        struct wine_fsync_waitv_slot *slot = &registry->slots[index];
        uint64_t free_owner = 0;
        uint32_t generation;
        if (!__atomic_compare_exchange_n(&slot->owner, &free_owner, owner, 0,
                                          __ATOMIC_ACQ_REL, __ATOMIC_RELAXED))
            continue;
        WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_ALLOC_CLAIMED);
        generation = __atomic_add_fetch(&registry->generation, 1, __ATOMIC_RELAXED) & 0x7fffffffu;
        if (!generation) generation = 1;
        __atomic_store_n(&slot->futex_word, generation << 1, __ATOMIC_RELAXED);
        __atomic_store_n(&slot->count, 0, __ATOMIC_RELAXED);
        __atomic_or_fetch(&registry->used[index >> 6], 1ull << (index & 63), __ATOMIC_RELEASE);
        return (int)index;
    }
    wine_fsync_waitv_sweep_dead(registry);
    for (index = 0; index < WINE_FSYNC_WAITV_SLOTS; ++index)
        if (!__atomic_load_n(&registry->slots[index].owner, __ATOMIC_ACQUIRE)) goto retry;
    errno = ENOSPC;
    return -1;
}

static inline int wine_fsync_waitv_wake(struct wine_fsync_waitv_registry *registry,
                                         uint32_t key, int max_wake)
{
    uint32_t bucket_index = wine_fsync_waitv_bucket_for(key);
    uint32_t words;
    int woken = 0;

    if (!wine_fsync_waitv_registry_valid(registry) || max_wake <= 0) return 0;

    words = __atomic_load_n(&registry->buckets[bucket_index].words_seen, __ATOMIC_SEQ_CST);
    while (words)
    {
        unsigned int word = (unsigned int)__builtin_ctz(words);
        uint64_t bits;
        words &= words - 1;
        bits = __atomic_load_n(&registry->buckets[bucket_index].slots[word], __ATOMIC_ACQUIRE);
        WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_WAKE_BITMAP_SNAPSHOT);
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

            {
                uint64_t owner = __atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE);
                if (!owner || (owner & WINE_FSYNC_WAITV_OWNER_RELEASING) ||
                    !expected || (expected & 1) || count > WINE_FSYNC_WAITV_KEYS) continue;
            }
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
        {
            unsigned int word = slot_index >> 6;
            __atomic_or_fetch(&registry->buckets[bucket].slots[word],
                              1ull << (slot_index & 63), __ATOMIC_SEQ_CST);
            WINE_FSYNC_WAITV_TEST_HOOK(WINE_FSYNC_WAITV_TEST_BUCKET_BIT_PUBLISHED);
            __atomic_or_fetch(&registry->buckets[bucket].words_seen, 1u << word,
                              __ATOMIC_SEQ_CST);
        }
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
