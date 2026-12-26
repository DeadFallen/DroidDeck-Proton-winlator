#include <errno.h>
#include <stdio.h>
#include "android-fsync-monitor-startup.h"

static int check_startup(int eventfd_created, int thread_created, int worker_ready,
                         enum android_fsync_monitor_startup_action expected_action,
                         int expected_close)
{
    struct android_fsync_monitor_startup_decision actual =
        android_fsync_monitor_startup_classify(eventfd_created, thread_created, worker_ready);

    if (actual.action != expected_action || actual.close_cancel_fd != expected_close)
    {
        fprintf(stderr,
                "startup policy mismatch: eventfd=%d thread=%d ready=%d action=%d close=%d\n",
                eventfd_created, thread_created, worker_ready,
                actual.action, actual.close_cancel_fd);
        return 1;
    }
    return 0;
}

static int check_cancel(int result, int error,
                        enum android_fsync_monitor_cancel_action expected)
{
    enum android_fsync_monitor_cancel_action actual =
        android_fsync_monitor_cancel_classify(result, error);

    if (actual != expected)
    {
        fprintf(stderr, "cancel policy mismatch: result=%d errno=%d action=%d\n",
                result, error, actual);
        return 1;
    }
    return 0;
}

int main(void)
{
    if (check_startup(0, 0, 0, ANDROID_FSYNC_MONITOR_DISABLE_FSYNC, 0) ||
        check_startup(1, 0, 0, ANDROID_FSYNC_MONITOR_DISABLE_FSYNC, 1) ||
        check_startup(1, 1, 0, ANDROID_FSYNC_MONITOR_FAIL_STOP, 0) ||
        check_startup(1, 1, 1, ANDROID_FSYNC_MONITOR_ENABLE_FSYNC, 0))
        return 1;

    if (check_cancel((int)sizeof(uint64_t), 0, ANDROID_FSYNC_MONITOR_CANCEL_COMPLETE) ||
        check_cancel(-1, EINTR, ANDROID_FSYNC_MONITOR_CANCEL_RETRY) ||
        check_cancel(-1, EAGAIN, ANDROID_FSYNC_MONITOR_CANCEL_ALREADY_PENDING) ||
        check_cancel(-1, EBADF, ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP) ||
        check_cancel(-1, EINVAL, ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP) ||
        check_cancel(4, 0, ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP))
        return 1;

    puts("PASS: monitor startup is fail-closed and cancellation errors cannot be ignored");
    return 0;
}
