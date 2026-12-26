#ifndef ANDROID_FSYNC_MONITOR_STARTUP_H
#define ANDROID_FSYNC_MONITOR_STARTUP_H

#include <errno.h>
#include <stdint.h>

/*
 * Design-only fail-closed policy for the proposed FSYNC lifecycle monitor.
 * This header is not wired into Wine and performs no resource operations.
 */

enum android_fsync_monitor_startup_action
{
    ANDROID_FSYNC_MONITOR_DISABLE_FSYNC,
    ANDROID_FSYNC_MONITOR_ENABLE_FSYNC,
    ANDROID_FSYNC_MONITOR_FAIL_STOP
};

struct android_fsync_monitor_startup_decision
{
    enum android_fsync_monitor_startup_action action;
    int close_cancel_fd;
};

/*
 * FSYNC may be enabled only after eventfd creation, pthread creation, and the
 * monitor entry handshake all succeed. If pthread creation fails, Bionic's
 * pthread_create() contract has completed its failure cleanup before return,
 * so the caller may close the eventfd. If a created worker fails before its
 * readiness acknowledgement, its lifetime is not proven here: do not close
 * descriptors or continue with FSYNC; require fail-stop handling.
 */
static inline struct android_fsync_monitor_startup_decision
android_fsync_monitor_startup_classify(int eventfd_created,
                                       int thread_created,
                                       int worker_ready)
{
    struct android_fsync_monitor_startup_decision decision;

    decision.close_cancel_fd = 0;
    if (!eventfd_created)
        decision.action = ANDROID_FSYNC_MONITOR_DISABLE_FSYNC;
    else if (!thread_created)
    {
        decision.action = ANDROID_FSYNC_MONITOR_DISABLE_FSYNC;
        decision.close_cancel_fd = 1;
    }
    else if (!worker_ready)
        decision.action = ANDROID_FSYNC_MONITOR_FAIL_STOP;
    else
        decision.action = ANDROID_FSYNC_MONITOR_ENABLE_FSYNC;

    return decision;
}

enum android_fsync_monitor_cancel_action
{
    ANDROID_FSYNC_MONITOR_CANCEL_COMPLETE,
    ANDROID_FSYNC_MONITOR_CANCEL_RETRY,
    ANDROID_FSYNC_MONITOR_CANCEL_ALREADY_PENDING,
    ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP
};

/*
 * eventfd writes of one uint64_t value: EINTR is retryable; EAGAIN on a
 * nonblocking eventfd means its counter is already saturated/readable, so
 * cancellation is already pending. Other errors leave monitor cancellation
 * unproven and must not be followed by an unbounded join or descriptor close.
 */
static inline enum android_fsync_monitor_cancel_action
android_fsync_monitor_cancel_classify(int write_result, int error)
{
    if (write_result == (int)sizeof(uint64_t))
        return ANDROID_FSYNC_MONITOR_CANCEL_COMPLETE;
    if (write_result >= 0)
        return ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP;
    if (error == EINTR)
        return ANDROID_FSYNC_MONITOR_CANCEL_RETRY;
    if (error == EAGAIN)
        return ANDROID_FSYNC_MONITOR_CANCEL_ALREADY_PENDING;
    return ANDROID_FSYNC_MONITOR_CANCEL_FAIL_STOP;
}

#endif
