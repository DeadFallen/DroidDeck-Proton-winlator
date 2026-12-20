#define _GNU_SOURCE
#include <errno.h>
#include <linux/futex.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#include "android-fsync-futex-waitv-prototype.c"

struct test_shared
{
    struct android_fsync_waitv_shared waiters;
    uint32_t first;
    uint32_t second;
    uint32_t ready;
    int result;
    int error;
};

static void check(int condition, const char *message)
{
    if (!condition)
    {
        fprintf(stderr, "FAIL: %s (errno=%d)\n", message, errno);
        exit(1);
    }
}

int main(void)
{
    struct test_shared *shared = mmap(NULL, sizeof(*shared), PROT_READ | PROT_WRITE,
                                      MAP_SHARED | MAP_ANONYMOUS, -1, 0);
    pid_t child;
    int status;

    check(shared != MAP_FAILED, "shared mmap");
    shared->first = 0;
    shared->second = 0;

    child = fork();
    check(child >= 0, "fork");
    if (!child)
    {
        struct android_fsync_waitv vector[2] = {
            { .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32 },
            { .val = 0, .uaddr = (uintptr_t)&shared->second, .flags = FUTEX_32 }
        };
        __atomic_store_n(&shared->ready, 1, __ATOMIC_RELEASE);
        shared->result = android_fsync_waitv_emulate(&shared->waiters, vector, 2, NULL,
                                                      CLOCK_MONOTONIC);
        shared->error = errno;
        _exit(0);
    }

    while (!__atomic_load_n(&shared->ready, __ATOMIC_ACQUIRE)) usleep(1000);
    usleep(20000);
    __atomic_store_n(&shared->second, 1, __ATOMIC_SEQ_CST);
    android_fsync_notify_waiters(&shared->waiters);
    check(waitpid(child, &status, 0) == child, "waitpid");
    check(WIFEXITED(status) && WEXITSTATUS(status) == 0, "child exit");
    check(shared->result == 1, "wait-any returns changed vector index");

    {
        struct android_fsync_waitv vector = {
            .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32
        };
        struct timespec deadline;
        int result;

        clock_gettime(CLOCK_MONOTONIC, &deadline);
        deadline.tv_nsec += 50000000;
        if (deadline.tv_nsec >= 1000000000)
        {
            deadline.tv_sec++;
            deadline.tv_nsec -= 1000000000;
        }
        result = android_fsync_waitv_emulate(&shared->waiters, &vector, 1, &deadline,
                                              CLOCK_MONOTONIC);
        check(result == -1 && errno == ETIMEDOUT, "absolute timeout");
    }

    /* Notification before the wait syscall must not be lost. */
    {
        struct android_fsync_waitv vector = {
            .val = 0, .uaddr = (uintptr_t)&shared->first, .flags = FUTEX_32
        };
        __atomic_store_n(&shared->first, 7, __ATOMIC_SEQ_CST);
        android_fsync_notify_waiters(&shared->waiters);
        check(android_fsync_waitv_emulate(&shared->waiters, &vector, 1, NULL,
                                          CLOCK_MONOTONIC) == 0,
              "pre-wait notification/state change");
    }

    puts("Android FSYNC futex-waitv prototype: PASS");
    return 0;
}
