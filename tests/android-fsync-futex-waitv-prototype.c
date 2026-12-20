/*
 * Android FSYNC waitv compatibility prototype.
 *
 * Replaces one futex_waitv operation with a shared sequence futex. All FSYNC
 * state changes must call android_fsync_notify_waiters() after publishing the
 * new object state. Waiters rescan the original vector after each wake.
 *
 * This is a correctness prototype, not yet wired into Wine.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <limits.h>
#include <linux/futex.h>
#include <stdint.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

struct android_fsync_waitv
{
    uint64_t val;
    uint64_t uaddr;
    uint32_t flags;
    uint32_t reserved;
};

struct android_fsync_waitv_shared
{
    uint32_t sequence;
};

static int timespec_valid(const struct timespec *ts)
{
    return !ts || (ts->tv_sec >= 0 && ts->tv_nsec >= 0 && ts->tv_nsec < 1000000000L);
}

/*
 * sequence must be in shared, writable memory mapped by every process that
 * participates in this Wine FSYNC instance.
 */
void android_fsync_notify_waiters(struct android_fsync_waitv_shared *shared)
{
    __atomic_add_fetch(&shared->sequence, 1, __ATOMIC_RELEASE);
    syscall(SYS_futex, &shared->sequence, FUTEX_WAKE, INT_MAX, 0, 0, 0);
}

/*
 * Linux futex_waitv-compatible return convention:
 *   >= 0: index of the first changed word
 *   -1: errno is set (ETIMEDOUT, EINTR, EFAULT, EINVAL, ...)
 *
 * The caller must re-check its Windows synchronization objects after every
 * successful return, exactly as it does with native futex_waitv.
 */
int android_fsync_waitv_emulate(struct android_fsync_waitv_shared *shared,
                                const struct android_fsync_waitv *waiters,
                                uint32_t count, const struct timespec *absolute_timeout,
                                clockid_t clock_id)
{
    uint32_t i;

    if (!shared || !waiters || !count || count > 128 ||
        !timespec_valid(absolute_timeout) ||
        (clock_id != CLOCK_MONOTONIC && clock_id != CLOCK_REALTIME))
    {
        errno = EINVAL;
        return -1;
    }

    for (i = 0; i < count; ++i)
    {
        if (!waiters[i].uaddr || (waiters[i].uaddr & 3) ||
            waiters[i].flags != FUTEX_32 || waiters[i].reserved)
        {
            errno = EINVAL;
            return -1;
        }
    }

    for (;;)
    {
        uint32_t sequence = __atomic_load_n(&shared->sequence, __ATOMIC_ACQUIRE);

        for (i = 0; i < count; ++i)
        {
            const uint32_t *address = (const uint32_t *)(uintptr_t)waiters[i].uaddr;
            if (__atomic_load_n(address, __ATOMIC_SEQ_CST) != (uint32_t)waiters[i].val)
                return (int)i;
        }

        /*
         * FUTEX_WAIT_BITSET uses an absolute deadline. A signal between the
         * vector scan and this syscall changes sequence, so the kernel returns
         * EAGAIN instead of sleeping through the notification.
         */
        {
            int operation = FUTEX_WAIT_BITSET;
            long result;

            if (absolute_timeout && clock_id == CLOCK_REALTIME)
                operation |= FUTEX_CLOCK_REALTIME;

            result = syscall(SYS_futex, &shared->sequence, operation, sequence,
                             absolute_timeout, 0, FUTEX_BITSET_MATCH_ANY);
            if (result == -1)
            {
                if (errno == ETIMEDOUT || (errno != EAGAIN && errno != EINTR))
                    return -1;
            }
        }
    }
}
