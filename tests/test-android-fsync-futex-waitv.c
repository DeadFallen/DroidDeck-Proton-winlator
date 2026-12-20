#define _GNU_SOURCE
#include <errno.h>
#include <linux/futex.h>
#include <stdint.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "android-fsync-futex-waitv-prototype.c"

#define WAITER_COUNT 8

struct test_shared
{
    struct android_fsync_waitv_shared waiters;
    uint32_t first;
    uint32_t second;
    uint32_t words[WAITER_COUNT];
    uint32_t ready;
    int results[WAITER_COUNT];
    int errors[WAITER_COUNT];
};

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

static void test_wait_any_timeout_and_early_notification(struct test_shared *shared)
{
    struct android_fsync_waitv vector[2] = {
        { .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&shared->second, .flags = FUTEX_32 }
    };
    int result;

    shared->first = 0;
    shared->second = 0;
    __atomic_store_n(&shared->second, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(&shared->waiters);
    result = android_fsync_waitv_emulate(&shared->waiters, vector, 2, NULL, CLOCK_MONOTONIC);
    check(result == 1, "wait-any returns changed vector index");

    {
        struct android_fsync_waitv one = {
            .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32
        };
        struct timespec deadline;
        deadline_after(&deadline, 50);
        result = android_fsync_waitv_emulate(&shared->waiters, &one, 1, &deadline,
                                              CLOCK_MONOTONIC);
        check(result == -1 && errno == ETIMEDOUT, "absolute timeout");
    }

    /* State change and notification before entering the wait must not be lost. */
    {
        struct android_fsync_waitv one = {
            .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32
        };
        __atomic_store_n(&shared->first, 7, __ATOMIC_SEQ_CST);
        android_fsync_notify_waiters(&shared->waiters);
        check(android_fsync_waitv_emulate(&shared->waiters, &one, 1, NULL,
                                          CLOCK_MONOTONIC) == 0,
              "pre-wait notification/state change");
    }
}

static void ignore_signal(int signal_number)
{
    (void)signal_number;
}

static void test_eintr_propagation(struct test_shared *shared)
{
    struct sigaction action = {0};
    struct android_fsync_waitv vector[2] = {
        { .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32 },
        { .val = 0, .uaddr = (uintptr_t)&shared->second, .flags = FUTEX_32 }
    };
    pid_t child;
    int status = 0;
    int exited = 0;
    unsigned int attempt;

    shared->first = 0;
    shared->second = 0;
    shared->results[0] = -99;
    shared->errors[0] = 0;
    __atomic_store_n(&shared->ready, 0, __ATOMIC_RELAXED);

    child = fork();
    check(child >= 0, "fork EINTR waiter");
    if (!child)
    {
        struct timespec deadline;
        int result;

        action.sa_handler = ignore_signal;
        sigemptyset(&action.sa_mask);
        sigaction(SIGUSR1, &action, NULL);
        __atomic_store_n(&shared->ready, 1, __ATOMIC_RELEASE);
        deadline_after(&deadline, 3000);
        result = android_fsync_waitv_emulate(&shared->waiters, vector, 2, &deadline,
                                              CLOCK_MONOTONIC);
        shared->results[0] = result;
        shared->errors[0] = errno;
        _exit(0);
    }

    while (!__atomic_load_n(&shared->ready, __ATOMIC_ACQUIRE)) usleep(1000);
    /* Repeat the signal to close the small ready-to-syscall race. */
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

    check(exited, "EINTR waiter exits after signal");
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "EINTR waiter exit status");
    check(shared->results[0] == -1 && shared->errors[0] == EINTR,
          "EINTR is propagated to the wait caller");
}

static void test_spurious_wake_and_multiple_processes(struct test_shared *shared)
{
    pid_t children[WAITER_COUNT];
    unsigned int i;
    int status;

    __atomic_store_n(&shared->ready, 0, __ATOMIC_RELAXED);
    for (i = 0; i < WAITER_COUNT; ++i)
    {
        shared->words[i] = 0;
        shared->results[i] = -99;
        shared->errors[i] = 0;
        children[i] = fork();
        check(children[i] >= 0, "fork waiter");
        if (!children[i])
        {
            struct android_fsync_waitv one = {
                .val = 0, .uaddr = (uintptr_t)&shared->words[i], .flags = FUTEX_32
            };
            struct timespec deadline;
            int result;

            __atomic_add_fetch(&shared->ready, 1, __ATOMIC_RELEASE);
            deadline_after(&deadline, 3000);
            result = android_fsync_waitv_emulate(&shared->waiters, &one, 1, &deadline,
                                                  CLOCK_MONOTONIC);
            shared->results[i] = result;
            shared->errors[i] = errno;
            _exit(0);
        }
    }

    while (__atomic_load_n(&shared->ready, __ATOMIC_ACQUIRE) != WAITER_COUNT) usleep(1000);
    usleep(20000);

    /*
     * Wake every waiter while changing only word 0. Waiters 1..7 must rescan,
     * discover no change in their own word, and sleep again rather than
     * returning a false success.
     */
    __atomic_store_n(&shared->words[0], 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(&shared->waiters);
    check(waitpid(children[0], &status, 0) == children[0], "waitpid first waiter");
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "first waiter exit");
    check(shared->results[0] == 0, "first waiter observes its changed word");

    for (i = 1; i < WAITER_COUNT; ++i)
        check(waitpid(children[i], &status, WNOHANG) == 0,
              "unmodified waiter must not report a false wake");

    for (i = 1; i < WAITER_COUNT; ++i)
        __atomic_store_n(&shared->words[i], 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(&shared->waiters);

    for (i = 1; i < WAITER_COUNT; ++i)
    {
        check(waitpid(children[i], &status, 0) == children[i], "waitpid remaining waiter");
        check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "remaining waiter exit");
        check(shared->results[i] == 0, "remaining waiter observes its changed word");
    }
}

int main(void)
{
    struct test_shared *shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                                      MAP_SHARED | MAP_ANONYMOUS, -1, 0);

    check(shared != MAP_FAILED, "shared mmap");
    test_wait_any_timeout_and_early_notification(shared);
    test_eintr_propagation(shared);
    test_spurious_wake_and_multiple_processes(shared);
    puts("Android FSYNC futex-waitv prototype: PASS");
    return 0;
}
