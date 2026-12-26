#define _GNU_SOURCE
struct shared_test;
static struct shared_test *race_shared;
static void test_hook(unsigned int stage);
static void check(int condition, const char *message);
#define WINE_FSYNC_WAITV_TEST_HOOK(stage) test_hook(stage)
#include "../android-fsync-waitv.h"

#include <signal.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>

struct shared_test
{
    struct wine_fsync_waitv_registry registry;
    uint32_t words[8][2];
    uint32_t ready[8];
    int results[8];
    int errors[8];
    uint32_t race_word[2];
    uint32_t race_sequence;
    int race_result;
    uint32_t hook_target;
    uint32_t hook_seen;
    uint32_t hook_release;
};


static void test_hook(unsigned int stage)
{
    if (!race_shared || stage != __atomic_load_n(&race_shared->hook_target, __ATOMIC_ACQUIRE))
        return;
    __atomic_store_n(&race_shared->hook_seen, 1, __ATOMIC_RELEASE);
    while (!__atomic_load_n(&race_shared->hook_release, __ATOMIC_ACQUIRE)) usleep(1000);
}

static void *keyed_registration_race_waiter(void *arg)
{
    struct shared_test *shared = arg;
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->race_word[0], 0, 777 },
        { &shared->race_word[1], 0, 778 }
    };
    shared->race_result = wine_fsync_waitv_wait(&shared->registry, entries, 2,
                                                 NULL, CLOCK_MONOTONIC);
    return NULL;
}

static int wait_for_keyed_slot(struct shared_test *shared, uint32_t key)
{
    unsigned int attempt, i;
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        for (i = 0; i < WINE_FSYNC_WAITV_SLOTS; ++i)
        {
            struct wine_fsync_waitv_slot *slot = &shared->registry.slots[i];
            uint32_t bucket = wine_fsync_waitv_bucket_for(key);
            uint64_t bit = 1ull << (i & 63);
            if (__atomic_load_n(&slot->owner, __ATOMIC_ACQUIRE) &&
                __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE) == 2 &&
                __atomic_load_n(&slot->keys[0], __ATOMIC_RELAXED) == key &&
                (__atomic_load_n(&shared->registry.buckets[bucket].slots[i >> 6],
                                 __ATOMIC_ACQUIRE) & bit) &&
                (__atomic_load_n(&shared->registry.buckets[bucket].words_seen,
                                 __ATOMIC_SEQ_CST) & (1u << (i >> 6))))
                return (int)i;
        }
        usleep(1000);
    }
    return -1;
}

static void *keyed_reuse_race_waiter(void *arg)
{
    struct shared_test *shared = arg;
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->race_word[0], 0, 1801 },
        { &shared->race_word[1], 0, 1802 }
    };
    int result = wine_fsync_waitv_wait(&shared->registry, entries, 2,
                                       NULL, CLOCK_MONOTONIC);
    __atomic_store_n(&shared->race_result, result, __ATOMIC_RELEASE);
    return NULL;
}

static void *stale_keyed_notifier(void *arg)
{
    struct shared_test *shared = arg;
    (void)wine_fsync_waitv_wake(&shared->registry, 777, INT_MAX);
    return NULL;
}

static void *fallback_registration_race_waiter(void *arg);

static void test_registration_notification_races(struct shared_test *shared)
{
    pthread_t thread;
    unsigned int attempt;

    wine_fsync_waitv_registry_init(&shared->registry);
    shared->race_word[0] = shared->race_word[1] = 0;
    shared->race_result = -99;
    shared->hook_target = WINE_FSYNC_WAITV_TEST_BUCKET_BIT_PUBLISHED;
    shared->hook_seen = shared->hook_release = 0;
    race_shared = shared;

    check(!pthread_create(&thread, NULL, keyed_registration_race_waiter, shared),
          "create keyed registration-race waiter");
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&shared->hook_seen, __ATOMIC_ACQUIRE)) break;
        usleep(1000);
    }
    check(attempt < 3000, "pause after keyed bitmap bit but before summary publication");
    __atomic_store_n(&shared->race_word[0], 1, __ATOMIC_SEQ_CST);
    check(wine_fsync_waitv_wake(&shared->registry, 777, INT_MAX) == 0,
          "notifier may miss a not-yet-published summary during registration");
    __atomic_store_n(&shared->hook_release, 1, __ATOMIC_RELEASE);
    check(!pthread_join(thread, NULL), "join keyed registration-race waiter");
    check(shared->race_result == 0,
          "post-publication object recheck closes keyed notifier registration race");

    /*
     * Keys 777 and 1801 deliberately hash to the same bucket. The stale
     * bitmap snapshot therefore still contains the reused slot bit; exact-key
     * validation, not merely bucket membership, must reject the new waiter.
     *
     * Freeze a notifier after it snapshots the old slot bit. Let the old
     * waiter finish and reuse that same slot for a different key. The stale
     * notifier must inspect the new slot contents and must not wake it.
     */
    {
        pthread_t old_waiter, notifier, new_waiter;
        int old_slot, new_slot;

        wine_fsync_waitv_registry_init(&shared->registry);
        shared->race_word[0] = shared->race_word[1] = 0;
        __atomic_store_n(&shared->race_result, -99, __ATOMIC_RELEASE);
        shared->hook_target = WINE_FSYNC_WAITV_TEST_WAKE_BITMAP_SNAPSHOT;
        shared->hook_seen = shared->hook_release = 0;

        check(!pthread_create(&old_waiter, NULL, keyed_registration_race_waiter, shared),
              "create old keyed waiter for notifier/reuse race");
        old_slot = wait_for_keyed_slot(shared, 777);
        check(old_slot >= 0, "old keyed waiter publishes its slot");
        check(!pthread_create(&notifier, NULL, stale_keyed_notifier, shared),
              "create notifier paused after old bitmap snapshot");
        for (attempt = 0; attempt < 3000; ++attempt)
        {
            if (__atomic_load_n(&shared->hook_seen, __ATOMIC_ACQUIRE)) break;
            usleep(1000);
        }
        check(attempt < 3000, "pause notifier after old slot bitmap snapshot");

        __atomic_store_n(&shared->race_word[0], 1, __ATOMIC_SEQ_CST);
        {
            uint32_t expected = __atomic_load_n(
                &shared->registry.slots[old_slot].futex_word, __ATOMIC_ACQUIRE);
            check(!(expected & 1), "old waiter slot is armed before synthetic wake");
            __atomic_store_n(&shared->registry.slots[old_slot].futex_word,
                             expected | 1, __ATOMIC_RELEASE);
            (void)wine_fsync_waitv_futex_wake(
                &shared->registry.slots[old_slot].futex_word, 1);
        }
        check(!pthread_join(old_waiter, NULL), "old waiter releases its slot");
        check(shared->race_result == 0, "old waiter observes its object state change");

        __atomic_store_n(&shared->race_word[0], 0, __ATOMIC_SEQ_CST);
        __atomic_store_n(&shared->race_result, -99, __ATOMIC_RELEASE);
        check(!pthread_create(&new_waiter, NULL, keyed_reuse_race_waiter, shared),
              "create new waiter reusing old slot");
        new_slot = wait_for_keyed_slot(shared, 1801);
        check(new_slot == old_slot, "new key reuses the released registry slot");

        __atomic_store_n(&shared->hook_release, 1, __ATOMIC_RELEASE);
        check(!pthread_join(notifier, NULL), "join stale notifier after slot reuse");
        usleep(50000);
        check(__atomic_load_n(&shared->race_result, __ATOMIC_ACQUIRE) == -99,
              "stale notifier does not wake a reused slot registered for another key");

        __atomic_store_n(&shared->race_word[0], 1, __ATOMIC_SEQ_CST);
        check(wine_fsync_waitv_wake(&shared->registry, 1801, INT_MAX) == 1,
              "current key still wakes the reused slot");
        check(!pthread_join(new_waiter, NULL), "join new keyed waiter");
        check(__atomic_load_n(&shared->race_result, __ATOMIC_ACQUIRE) == 0,
              "new waiter completes only for its own key");
        shared->hook_target = 0;
    }

    wine_fsync_waitv_registry_init(&shared->registry);
    shared->race_word[0] = shared->race_word[1] = 0;
    shared->race_sequence = 0;
    shared->hook_target = WINE_FSYNC_WAITV_TEST_FALLBACK_BITMAP_PUBLISHED;
    shared->hook_seen = shared->hook_release = 0;
    __atomic_store_n(&shared->race_result, -99, __ATOMIC_RELEASE);

    check(!pthread_create(&thread, NULL, fallback_registration_race_waiter, shared),
          "create fallback registration-race waiter");
    for (attempt = 0; attempt < 3000; ++attempt)
    {
        if (__atomic_load_n(&shared->hook_seen, __ATOMIC_ACQUIRE)) break;
        usleep(1000);
    }
    check(attempt < 3000, "pause after fallback bitmap bit but before summary publication");
    __atomic_store_n(&shared->race_word[0], 1, __ATOMIC_SEQ_CST);
    check(!wine_fsync_waitv_fallback_active(&shared->registry),
          "notifier may miss fallback waiter before summary publication");
    __atomic_store_n(&shared->hook_release, 1, __ATOMIC_RELEASE);
    check(!pthread_join(thread, NULL), "join fallback registration-race waiter");
    check(shared->race_result == 0,
          "fallback object recheck after registration closes notifier race");
    race_shared = NULL;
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

static int all_registered(struct wine_fsync_waitv_registry *registry, unsigned int count)
{
    unsigned int word, found = 0, i;
    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t used = __atomic_load_n(&registry->used[word], __ATOMIC_ACQUIRE);
        while (used)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(used);
            unsigned int index = word * 64 + bit;
            struct wine_fsync_waitv_slot *slot = &registry->slots[index];
            uint32_t keys = __atomic_load_n(&slot->count, __ATOMIC_ACQUIRE);
            used &= used - 1;
            if (keys != 2) return 0;
            for (i = 0; i < keys; ++i)
            {
                uint32_t key = __atomic_load_n(&slot->keys[i], __ATOMIC_RELAXED);
                uint32_t bucket = wine_fsync_waitv_bucket_for(key);
                if (!(__atomic_load_n(&registry->buckets[bucket].slots[index >> 6],
                                      __ATOMIC_ACQUIRE) & (1ull << (index & 63))))
                    return 0;
            }
            ++found;
        }
    }
    return found == count;
}

static void test_timeout_and_early_state(struct shared_test *shared)
{
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->words[0][0], 0, 501 },
        { &shared->words[0][1], 0, 502 }
    };
    struct timespec deadline;
    int result;

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    deadline_after(&deadline, 50);
    wine_fsync_waitv_registry_init(&shared->registry);
    result = wine_fsync_waitv_wait(&shared->registry, entries, 2, &deadline, CLOCK_MONOTONIC);
    check(result == -1 && errno == ETIMEDOUT, "absolute timeout");
    {
        unsigned int word, bucket;
        for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
            check(__atomic_load_n(&shared->registry.used[word], __ATOMIC_ACQUIRE) == 0,
                  "timeout path releases every waiter slot");
        for (bucket = 0; bucket < WINE_FSYNC_WAITV_BUCKETS; ++bucket)
            for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
                check(__atomic_load_n(&shared->registry.buckets[bucket].slots[word],
                                      __ATOMIC_ACQUIRE) == 0,
                      "timeout path removes every keyed bucket registration");
    }

    __atomic_store_n(&shared->words[0][1], 1, __ATOMIC_SEQ_CST);
    result = wine_fsync_waitv_wait(&shared->registry, entries, 2, NULL, CLOCK_MONOTONIC);
    check(result == 1, "state change before registration");
}

static void test_selective_wake(struct shared_test *shared)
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
            struct wine_fsync_waitv_entry entries[2] = {
                { &shared->words[i][0], 0, 100 + i * 1024 },
                { &shared->words[i][1], 0, 200 + i * 1024 }
            };
            struct timespec deadline;
            int result;

            __atomic_store_n(&shared->ready[i], 1, __ATOMIC_RELEASE);
            deadline_after(&deadline, 4000);
            result = wine_fsync_waitv_wait(&shared->registry, entries, 2,
                                           &deadline, CLOCK_MONOTONIC);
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

    /* A futex wake without a registry notification is genuinely spurious:
     * it must not change the slot generation or complete the wait. */
    {
        unsigned int word, slot_index = WINE_FSYNC_WAITV_SLOTS;
        uint32_t expected_word;
        for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
        {
            uint64_t used = __atomic_load_n(&shared->registry.used[word], __ATOMIC_ACQUIRE);
            while (used)
            {
                unsigned int bit = (unsigned int)__builtin_ctzll(used);
                unsigned int candidate = word * 64 + bit;
                uint64_t owner = __atomic_load_n(&shared->registry.slots[candidate].owner,
                                                 __ATOMIC_ACQUIRE);
                used &= used - 1;
                if ((uint32_t)(owner >> 32) == (uint32_t)children[0])
                {
                    slot_index = candidate;
                    break;
                }
            }
            if (slot_index < WINE_FSYNC_WAITV_SLOTS) break;
        }
        check(slot_index < WINE_FSYNC_WAITV_SLOTS, "find child 0 slot for spurious wake test");
        expected_word = __atomic_load_n(&shared->registry.slots[slot_index].futex_word,
                                        __ATOMIC_ACQUIRE);
        check(!(expected_word & 1), "waiter slot is armed before spurious wake");
        for (attempt = 0; attempt < 2000; ++attempt)
        {
            if (wine_fsync_waitv_futex_wake(&shared->registry.slots[slot_index].futex_word, 1) == 1)
                break;
            usleep(1000);
        }
        check(attempt < 2000, "spurious futex wake reaches the selected waiter");
        for (attempt = 0; attempt < 50; ++attempt)
        {
            check(waitpid(children[0], &status, WNOHANG) == 0,
                  "raw spurious wake does not complete wait-any");
            check(__atomic_load_n(&shared->registry.slots[slot_index].futex_word,
                                  __ATOMIC_ACQUIRE) == expected_word,
                  "raw spurious wake leaves the registry generation unchanged");
            usleep(1000);
        }

        /* Model a stale registry notification: the slot generation changes,
         * but none of the registered object words has changed. */
        {
            uint32_t next_generation = expected_word + 2;
            uint32_t armed = expected_word;
            if (!next_generation) next_generation = 2;
            check(__atomic_compare_exchange_n(
                      &shared->registry.slots[slot_index].futex_word, &armed,
                      expected_word | 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED),
                  "inject stale registry notification");
            check(wine_fsync_waitv_futex_wake(
                      &shared->registry.slots[slot_index].futex_word, 1) >= 0,
                  "stale registry notification wake is issued");
            for (attempt = 0; attempt < 2000; ++attempt)
            {
                uint32_t current = __atomic_load_n(
                    &shared->registry.slots[slot_index].futex_word, __ATOMIC_ACQUIRE);
                check(waitpid(children[0], &status, WNOHANG) == 0,
                      "stale registry notification does not complete wait-any");
                if (current == next_generation) break;
                usleep(1000);
            }
            check(attempt < 2000, "stale registry notification rearms with a fresh generation");
            expected_word = next_generation;
        }

        /* A second stale notification must also be harmless. */
        {
            uint32_t next_generation = expected_word + 2;
            uint32_t armed = expected_word;
            if (!next_generation) next_generation = 2;
            check(__atomic_compare_exchange_n(
                      &shared->registry.slots[slot_index].futex_word, &armed,
                      expected_word | 1, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED),
                  "inject second stale registry notification");
            check(wine_fsync_waitv_futex_wake(
                      &shared->registry.slots[slot_index].futex_word, 1) >= 0,
                  "second stale notification wake is issued");
            for (attempt = 0; attempt < 2000; ++attempt)
            {
                uint32_t current = __atomic_load_n(
                    &shared->registry.slots[slot_index].futex_word, __ATOMIC_ACQUIRE);
                check(waitpid(children[0], &status, WNOHANG) == 0,
                      "second stale notification does not complete wait-any");
                if (current == next_generation) break;
                usleep(1000);
            }
            check(attempt < 2000, "second stale notification rearms with another generation");
        }
    }

    __atomic_store_n(&shared->words[0][0], 1, __ATOMIC_SEQ_CST);
    check(wine_fsync_waitv_wake(&shared->registry, 100, INT_MAX) == 1,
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
    check(shared->results[0] == 0, "selected waiter reports first vector entry");

    for (i = 1; i < 8; ++i)
        check(waitpid(children[i], &status, WNOHANG) == 0,
              "unrelated waiters remain asleep");

    for (i = 1; i < 8; ++i)
    {
        __atomic_store_n(&shared->words[i][1], 1, __ATOMIC_SEQ_CST);
        check(wine_fsync_waitv_wake(&shared->registry, 200 + i * 1024, INT_MAX) == 1,
              "second object wake selects its own waiter");
    }

    for (i = 1; i < 8; ++i)
    {
        check(waitpid(children[i], &status, 0) == children[i], "waitpid selective waiter");
        check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "selective waiter exit status");
        check(shared->results[i] == 1, "waiter reports second vector entry");
    }
    check(__atomic_load_n(&shared->registry.used[0], __ATOMIC_ACQUIRE) == 0,
          "first registry slot word is empty");
    for (i = 0; i < WINE_FSYNC_WAITV_WORDS; ++i)
        check(__atomic_load_n(&shared->registry.used[i], __ATOMIC_ACQUIRE) == 0,
              "all wait slots released");
}

static unsigned int find_slot_for_pid(struct wine_fsync_waitv_registry *registry, pid_t pid)
{
    unsigned int word;
    for (word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
    {
        uint64_t used = __atomic_load_n(&registry->used[word], __ATOMIC_ACQUIRE);
        while (used)
        {
            unsigned int bit = (unsigned int)__builtin_ctzll(used);
            unsigned int index = word * 64 + bit;
            uint64_t owner = __atomic_load_n(&registry->slots[index].owner, __ATOMIC_ACQUIRE);
            used &= used - 1;
            if ((uint32_t)(owner >> 32) == (uint32_t)pid) return index;
        }
    }
    return WINE_FSYNC_WAITV_SLOTS;
}

static void test_slot_reuse(struct shared_test *shared)
{
    struct wine_fsync_waitv_entry first_entries[2] = {
        { &shared->words[0][0], 0, 901 },
        { &shared->words[0][1], 0, 902 }
    };
    struct wine_fsync_waitv_entry second_entries[2] = {
        { &shared->words[0][0], 0, 903 },
        { &shared->words[0][1], 0, 904 }
    };
    pid_t child;
    unsigned int attempt, first_slot, second_slot;
    int status = 0;

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    shared->ready[0] = 0;
    shared->results[0] = -99;

    child = fork();
    check(child >= 0, "fork first slot-reuse waiter");
    if (!child)
    {
        struct timespec deadline;
        deadline_after(&deadline, 3000);
        __atomic_store_n(&shared->ready[0], 1, __ATOMIC_RELEASE);
        shared->results[0] = wine_fsync_waitv_wait(&shared->registry, first_entries, 2,
                                                    &deadline, CLOCK_MONOTONIC);
        _exit(0);
    }
    while (!__atomic_load_n(&shared->ready[0], __ATOMIC_ACQUIRE)) usleep(1000);
    for (attempt = 0; attempt < 2000; ++attempt)
    {
        first_slot = find_slot_for_pid(&shared->registry, child);
        if (first_slot < WINE_FSYNC_WAITV_SLOTS) break;
        usleep(1000);
    }
    check(attempt < 2000, "first waiter registers a slot");
    __atomic_store_n(&shared->words[0][0], 1, __ATOMIC_SEQ_CST);
    check(wine_fsync_waitv_wake(&shared->registry, 901, INT_MAX) == 1,
          "first waiter receives its object wake");
    check(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "first slot-reuse waiter exits");
    check(shared->results[0] == 0, "first waiter returns the first object index");
    check(!(__atomic_load_n(&shared->registry.used[first_slot >> 6], __ATOMIC_ACQUIRE) &
            (1ull << (first_slot & 63))), "first waiter releases its slot");

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    shared->ready[0] = 0;
    shared->results[0] = -99;
    child = fork();
    check(child >= 0, "fork second slot-reuse waiter");
    if (!child)
    {
        struct timespec deadline;
        deadline_after(&deadline, 3000);
        __atomic_store_n(&shared->ready[0], 1, __ATOMIC_RELEASE);
        shared->results[0] = wine_fsync_waitv_wait(&shared->registry, second_entries, 2,
                                                    &deadline, CLOCK_MONOTONIC);
        _exit(0);
    }
    while (!__atomic_load_n(&shared->ready[0], __ATOMIC_ACQUIRE)) usleep(1000);
    for (attempt = 0; attempt < 2000; ++attempt)
    {
        second_slot = find_slot_for_pid(&shared->registry, child);
        if (second_slot < WINE_FSYNC_WAITV_SLOTS) break;
        usleep(1000);
    }
    check(attempt < 2000, "second waiter registers a slot");
    check(second_slot == first_slot, "released slot is reused by the next waiter");

    check(wine_fsync_waitv_wake(&shared->registry, 901, INT_MAX) == 0,
          "old object key cannot wake a reused slot");
    check(waitpid(child, &status, WNOHANG) == 0,
          "old object notification leaves the new waiter asleep");

    __atomic_store_n(&shared->words[0][1], 1, __ATOMIC_SEQ_CST);
    check(wine_fsync_waitv_wake(&shared->registry, 904, INT_MAX) == 1,
          "new object key wakes the reused slot");
    check(waitpid(child, &status, 0) == child && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "second slot-reuse waiter exits");
    check(shared->results[0] == 1, "reused slot reports the new object's index");
}

static void ignore_signal(int signal_number)
{
    (void)signal_number;
}

static void test_eintr(struct shared_test *shared)
{
    struct sigaction action = {0};
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->words[0][0], 0, 701 },
        { &shared->words[0][1], 0, 702 }
    };
    pid_t child;
    int status = 0, exited = 0;
    unsigned int attempt;

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    shared->ready[0] = 0;
    shared->results[0] = -99;
    shared->errors[0] = 0;

    child = fork();
    check(child >= 0, "fork EINTR waiter");
    if (!child)
    {
        struct timespec deadline;
        int result;
        action.sa_handler = ignore_signal;
        sigemptyset(&action.sa_mask);
        sigaction(SIGUSR1, &action, NULL);
        __atomic_store_n(&shared->ready[0], 1, __ATOMIC_RELEASE);
        deadline_after(&deadline, 3000);
        result = wine_fsync_waitv_wait(&shared->registry, entries, 2,
                                       &deadline, CLOCK_MONOTONIC);
        shared->results[0] = result;
        shared->errors[0] = errno;
        _exit(0);
    }

    while (!__atomic_load_n(&shared->ready[0], __ATOMIC_ACQUIRE)) usleep(1000);
    for (attempt = 0; attempt < 2000; ++attempt)
    {
        if (find_slot_for_pid(&shared->registry, child) < WINE_FSYNC_WAITV_SLOTS) break;
        usleep(1000);
    }
    check(attempt < 2000, "EINTR waiter publishes its registry slot before signal delivery");

    /*
     * The first signal can race with the transition from registration to the
     * futex syscall. Keep retrying until the blocked syscall is interrupted;
     * then verify the normal error-return path releases every registry link.
     */
    for (attempt = 0; attempt < 100; ++attempt)
    {
        kill(child, SIGUSR1);
        if (waitpid(child, &status, WNOHANG) == child)
        {
            exited = 1;
            break;
        }
        usleep(10000);
    }
    check(exited && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "EINTR waiter exits");
    check(shared->results[0] == -1 && shared->errors[0] == EINTR,
          "EINTR is propagated to Wine caller");
    for (attempt = 0; attempt < WINE_FSYNC_WAITV_WORDS; ++attempt)
        check(__atomic_load_n(&shared->registry.used[attempt], __ATOMIC_ACQUIRE) == 0,
              "EINTR error path releases every waiter slot");
    for (attempt = 0; attempt < WINE_FSYNC_WAITV_BUCKETS; ++attempt)
        for (unsigned int word = 0; word < WINE_FSYNC_WAITV_WORDS; ++word)
            check(__atomic_load_n(&shared->registry.buckets[attempt].slots[word],
                                  __ATOMIC_ACQUIRE) == 0,
                  "EINTR error path removes every keyed bucket registration");
}

static void test_dead_slot_sweep(struct shared_test *shared)
{
    struct wine_fsync_waitv_entry entries[2] = {
        { &shared->words[0][0], 0, 801 },
        { &shared->words[0][1], 0, 802 }
    };
    pid_t child;
    unsigned int attempt;
    int status;

    shared->words[0][0] = 0;
    shared->words[0][1] = 0;
    shared->ready[0] = 0;
    child = fork();
    check(child >= 0, "fork dead-slot waiter");
    if (!child)
    {
        struct timespec deadline;
        __atomic_store_n(&shared->ready[0], 1, __ATOMIC_RELEASE);
        deadline_after(&deadline, 5000);
        wine_fsync_waitv_wait(&shared->registry, entries, 2, &deadline, CLOCK_MONOTONIC);
        _exit(0);
    }

    while (!__atomic_load_n(&shared->ready[0], __ATOMIC_ACQUIRE)) usleep(1000);
    for (attempt = 0; attempt < 2000; ++attempt)
    {
        if (all_registered(&shared->registry, 1)) break;
        usleep(1000);
    }
    check(attempt < 2000, "dead-slot waiter registered");
    kill(child, SIGKILL);
    check(waitpid(child, &status, 0) == child && WIFSIGNALED(status),
          "dead-slot waiter killed");
    wine_fsync_waitv_sweep_dead(&shared->registry);
    check(__atomic_load_n(&shared->registry.used[0], __ATOMIC_ACQUIRE) == 0,
          "dead waiter slot reclaimed");
}

static void test_sparse_word_summaries(struct shared_test *shared)
{
    const uint32_t key = 0x2468aceu;
    unsigned int bucket = wine_fsync_waitv_bucket_for(key);
    struct wine_fsync_waitv_slot *slot = &shared->registry.slots[64];
    unsigned int i;
    int fallback_slot;

    wine_fsync_waitv_registry_init(&shared->registry);
    __atomic_store_n(&slot->owner, wine_fsync_waitv_owner(), __ATOMIC_RELEASE);
    __atomic_store_n(&slot->futex_word, 2, __ATOMIC_RELEASE);
    __atomic_store_n(&slot->keys[0], key, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->count, 1, __ATOMIC_RELEASE);
    __atomic_store_n(&shared->registry.buckets[bucket].words_seen, 1u << 1, __ATOMIC_RELEASE);
    __atomic_store_n(&shared->registry.buckets[bucket].slots[1], 1ull, __ATOMIC_RELEASE);
    check(wine_fsync_waitv_wake(&shared->registry, key, INT_MAX) == 1,
          "sparse wake summary reaches a waiter in bitmap word 1");
    check(__atomic_load_n(&slot->futex_word, __ATOMIC_ACQUIRE) == 3,
          "sparse summary marks the high-word waiter as woken");

    wine_fsync_waitv_registry_init(&shared->registry);
    for (i = 0; i < 64; ++i)
        __atomic_store_n(&shared->registry.fallback_slots[i].owner,
                         wine_fsync_waitv_owner(), __ATOMIC_RELEASE);
    fallback_slot = wine_fsync_waitv_fallback_register(&shared->registry);
    check(fallback_slot == 64, "fallback allocator reaches bitmap word 1");
    check(__atomic_load_n(&shared->registry.fallback_words_seen, __ATOMIC_ACQUIRE) & (1u << 1),
          "fallback summary publishes bitmap word 1");
    check(wine_fsync_waitv_fallback_active(&shared->registry),
          "fallback summary finds active waiter in bitmap word 1");
    wine_fsync_waitv_fallback_unregister(&shared->registry, (unsigned int)fallback_slot);
    check(!wine_fsync_waitv_fallback_active(&shared->registry),
          "fallback summary reports empty bitmap after unregister");
}


static void *fallback_registration_race_waiter(void *arg)
{
    struct shared_test *shared = arg;
    int slot = wine_fsync_waitv_fallback_register(&shared->registry);
    uint32_t expected = __atomic_load_n(&shared->race_sequence, __ATOMIC_ACQUIRE);
    (void)expected;
    shared->race_result = (expected == 0 &&
                           __atomic_load_n(&shared->race_word[0], __ATOMIC_SEQ_CST)) ? 0 : -1;
    if (slot >= 0) wine_fsync_waitv_fallback_unregister(&shared->registry, (unsigned int)slot);
    return NULL;
}

int main(void)
{
    struct shared_test *shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                                      MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    check(shared != MAP_FAILED, "shared mmap");
    wine_fsync_waitv_registry_init(&shared->registry);
    test_timeout_and_early_state(shared);
    test_selective_wake(shared);
    test_slot_reuse(shared);
    test_eintr(shared);
    test_dead_slot_sweep(shared);
    test_sparse_word_summaries(shared);
    test_registration_notification_races(shared);
    puts("Android FSYNC shared selective registry header: PASS");
    return 0;
}
