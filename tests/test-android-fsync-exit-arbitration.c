#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdio.h>

enum lifecycle_state
{
    LIFECYCLE_ACTIVE,
    LIFECYCLE_LOCAL_EXIT,
    LIFECYCLE_SERVER_DEAD
};

/*
 * Model the decision and the side effect selected by that decision:
 * - LOCAL_EXIT owns local socket shutdown and normal process teardown.
 * - SERVER_DEAD owns peer-death termination.
 *
 * This deliberately does not implement Wine hooks, poll(), shutdown(), or
 * process termination. It verifies that the arbitration state prevents both
 * sides from independently initiating teardown.
 */
struct race
{
    atomic_int state;
    atomic_int winners;
    atomic_int local_shutdowns;
    atomic_int server_terminations;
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
    {
        atomic_fetch_add_explicit(&race->winners, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&race->local_shutdowns, 1, memory_order_relaxed);
    }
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
    {
        atomic_fetch_add_explicit(&race->winners, 1, memory_order_relaxed);
        atomic_fetch_add_explicit(&race->server_terminations, 1, memory_order_relaxed);
    }
    return NULL;
}

static int check_outcome(const struct race *race)
{
    int state = atomic_load_explicit(&race->state, memory_order_acquire);
    int winners = atomic_load_explicit(&race->winners, memory_order_relaxed);
    int local = atomic_load_explicit(&race->local_shutdowns, memory_order_relaxed);
    int remote = atomic_load_explicit(&race->server_terminations, memory_order_relaxed);

    if (winners != 1 ||
        (state == LIFECYCLE_LOCAL_EXIT && (local != 1 || remote != 0)) ||
        (state == LIFECYCLE_SERVER_DEAD && (local != 0 || remote != 1)) ||
        (state != LIFECYCLE_LOCAL_EXIT && state != LIFECYCLE_SERVER_DEAD))
    {
        fprintf(stderr,
                "arbitration invariant failed: state=%d winners=%d local_shutdowns=%d server_terminations=%d\n",
                state, winners, local, remote);
        return 1;
    }
    return 0;
}

static void init_race(struct race *race)
{
    atomic_init(&race->state, LIFECYCLE_ACTIVE);
    atomic_init(&race->winners, 0);
    atomic_init(&race->local_shutdowns, 0);
    atomic_init(&race->server_terminations, 0);
    atomic_init(&race->start, 0);
}

static int run_race(void)
{
    struct race race;
    pthread_t exit_thread, death_thread;

    init_race(&race);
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
    return check_outcome(&race);
}

static int run_ordered_cases(void)
{
    struct race race;
    pthread_t thread;
    int expected;

    init_race(&race);
    expected = LIFECYCLE_ACTIVE;
    if (!atomic_compare_exchange_strong(&race.state, &expected, LIFECYCLE_LOCAL_EXIT))
        return 1;
    atomic_fetch_add(&race.winners, 1);
    atomic_fetch_add(&race.local_shutdowns, 1);
    expected = LIFECYCLE_ACTIVE;
    if (atomic_compare_exchange_strong(&race.state, &expected, LIFECYCLE_SERVER_DEAD) ||
        check_outcome(&race))
        return 1;

    init_race(&race);
    expected = LIFECYCLE_ACTIVE;
    if (!atomic_compare_exchange_strong(&race.state, &expected, LIFECYCLE_SERVER_DEAD))
        return 1;
    atomic_fetch_add(&race.winners, 1);
    atomic_fetch_add(&race.server_terminations, 1);
    expected = LIFECYCLE_ACTIVE;
    if (atomic_compare_exchange_strong(&race.state, &expected, LIFECYCLE_LOCAL_EXIT) ||
        check_outcome(&race))
        return 1;

    (void)thread;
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

    puts("PASS: one teardown owner and one matching side effect across local-exit/server-death races");
    return 0;
}
