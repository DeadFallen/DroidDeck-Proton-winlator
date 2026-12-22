#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>

enum lifecycle_state
{
    LIFECYCLE_ACTIVE,
    LIFECYCLE_LOCAL_EXIT,
    LIFECYCLE_SERVER_DEAD
};

struct race
{
    atomic_int state;
    atomic_int winners;
    atomic_int start;
};

static void *local_exit(void *opaque)
{
    struct race *race = opaque;
    int expected = LIFECYCLE_ACTIVE;

    while (!atomic_load_explicit(&race->start, memory_order_acquire)) sched_yield();
    if (atomic_compare_exchange_strong_explicit(&race->state, &expected,
                                                LIFECYCLE_LOCAL_EXIT,
                                                memory_order_acq_rel,
                                                memory_order_acquire))
        atomic_fetch_add_explicit(&race->winners, 1, memory_order_relaxed);
    return NULL;
}

static void *server_death(void *opaque)
{
    struct race *race = opaque;
    int expected = LIFECYCLE_ACTIVE;

    while (!atomic_load_explicit(&race->start, memory_order_acquire)) sched_yield();
    if (atomic_compare_exchange_strong_explicit(&race->state, &expected,
                                                LIFECYCLE_SERVER_DEAD,
                                                memory_order_acq_rel,
                                                memory_order_acquire))
        atomic_fetch_add_explicit(&race->winners, 1, memory_order_relaxed);
    return NULL;
}

static int run_race(void)
{
    struct race race;
    pthread_t exit_thread, death_thread;
    int state, winners;

    atomic_init(&race.state, LIFECYCLE_ACTIVE);
    atomic_init(&race.winners, 0);
    atomic_init(&race.start, 0);

    if (pthread_create(&exit_thread, NULL, local_exit, &race)) return 1;
    if (pthread_create(&death_thread, NULL, server_death, &race))
    {
        atomic_store_explicit(&race.start, 1, memory_order_release);
        pthread_join(exit_thread, NULL);
        return 1;
    }
    atomic_store_explicit(&race.start, 1, memory_order_release);
    pthread_join(exit_thread, NULL);
    pthread_join(death_thread, NULL);

    state = atomic_load_explicit(&race.state, memory_order_acquire);
    winners = atomic_load_explicit(&race.winners, memory_order_relaxed);
    if ((state != LIFECYCLE_LOCAL_EXIT && state != LIFECYCLE_SERVER_DEAD) ||
        winners != 1)
    {
        fprintf(stderr, "race invariant failed: state=%d winners=%d\n", state, winners);
        return 1;
    }
    return 0;
}

static int run_ordered_cases(void)
{
    atomic_int state;
    int expected;

    atomic_init(&state, LIFECYCLE_ACTIVE);
    expected = LIFECYCLE_ACTIVE;
    if (!atomic_compare_exchange_strong(&state, &expected, LIFECYCLE_LOCAL_EXIT))
        return 1;
    expected = LIFECYCLE_ACTIVE;
    if (atomic_compare_exchange_strong(&state, &expected, LIFECYCLE_SERVER_DEAD) ||
        atomic_load(&state) != LIFECYCLE_LOCAL_EXIT)
        return 1;

    atomic_store(&state, LIFECYCLE_ACTIVE);
    expected = LIFECYCLE_ACTIVE;
    if (!atomic_compare_exchange_strong(&state, &expected, LIFECYCLE_SERVER_DEAD))
        return 1;
    expected = LIFECYCLE_ACTIVE;
    if (atomic_compare_exchange_strong(&state, &expected, LIFECYCLE_LOCAL_EXIT) ||
        atomic_load(&state) != LIFECYCLE_SERVER_DEAD)
        return 1;
    return 0;
}

int main(void)
{
    int i;

    if (run_ordered_cases())
    {
        fprintf(stderr, "ordered lifecycle arbitration case failed\n");
        return 1;
    }
    for (i = 0; i < 1000; ++i)
        if (run_race()) return 1;

    puts("PASS: one atomic winner across local-exit/server-death races");
    return 0;
}
