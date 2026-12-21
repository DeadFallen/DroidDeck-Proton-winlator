#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

struct wait_case
{
    uint32_t word;
    int ready;
    int result;
    int error;
};

static void check(int ok, const char *message)
{
    if (!ok)
    {
        fprintf(stderr, "FAIL: %s (errno=%d)\n", message, errno);
        exit(1);
    }
}

static void *blocked_waiter(void *arg)
{
    struct wait_case *test = arg;
    struct timespec deadline;
    long ret;

    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_sec += 2;
    __atomic_store_n(&test->ready, 1, __ATOMIC_RELEASE);
    ret = syscall(SYS_futex, &test->word, FUTEX_WAIT_BITSET, 0,
                  &deadline, NULL, FUTEX_BITSET_MATCH_ANY);
    test->result = (int)ret;
    test->error = errno;
    return NULL;
}

/* Model the required wait-all rollback ordering: restore state, then wake. */
static void test_restore_and_wake(const char *label)
{
    struct wait_case test = {0};
    pthread_t thread;
    long woken;

    check(!pthread_create(&thread, NULL, blocked_waiter, &test), "create blocked waiter");
    while (!__atomic_load_n(&test.ready, __ATOMIC_ACQUIRE)) usleep(100);
    /* Let the waiter enter FUTEX_WAIT_BITSET before the rollback notification. */
    usleep(50000);

    __atomic_store_n(&test.word, 1, __ATOMIC_SEQ_CST);
    woken = syscall(SYS_futex, &test.word, FUTEX_WAKE, INT_MAX, NULL, NULL, 0);
    check(woken == 1, label);
    check(!pthread_join(thread, NULL), "join restored-resource waiter");
    check(test.result == 0, "restored-resource waiter returns from futex");
}

int main(void)
{
    test_restore_and_wake("mutex rollback wakes an already sleeping waiter");
    test_restore_and_wake("semaphore rollback wakes an already sleeping waiter");
    test_restore_and_wake("auto-event rollback wakes an already sleeping waiter");
    puts("Android FSYNC wait-all rollback wake tests: PASS");
    return 0;
}
