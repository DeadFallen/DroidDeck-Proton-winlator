#ifndef ANDROID_FSYNC_POLL_POLICY_H
#define ANDROID_FSYNC_POLL_POLICY_H

#include <errno.h>
#include <poll.h>
#include <stdint.h>

/*
 * Pure classification for the proposed FSYNC lifecycle monitor.
 *
 * This helper is policy/test code only. It is not wired into Wine and does not
 * perform lifecycle transitions or process termination. In particular, callers
 * must arbitrate simultaneous cancellation and peer-HUP observations using the
 * process-wide lifecycle state; this function deliberately reports both.
 */
enum android_fsync_poll_observation
{
    ANDROID_FSYNC_POLL_NONE             = 0,
    ANDROID_FSYNC_POLL_RETRY             = 1u << 0,
    ANDROID_FSYNC_POLL_TIMEOUT           = 1u << 1,
    ANDROID_FSYNC_POLL_CANCEL_READY      = 1u << 2,
    ANDROID_FSYNC_POLL_PEER_HUP          = 1u << 3,
    ANDROID_FSYNC_POLL_SOCKET_ERROR      = 1u << 4,
    ANDROID_FSYNC_POLL_SOCKET_INVALID    = 1u << 5,
    ANDROID_FSYNC_POLL_CANCEL_FD_ERROR   = 1u << 6,
    ANDROID_FSYNC_POLL_UNEXPECTED_EVENT  = 1u << 7,
    ANDROID_FSYNC_POLL_SYSCALL_FAILURE   = 1u << 8
};

static inline uint32_t android_fsync_poll_classify(int result, int error,
                                                   short socket_revents,
                                                   short cancel_revents)
{
    uint32_t observed = ANDROID_FSYNC_POLL_NONE;
    const short socket_known = POLLHUP | POLLERR | POLLNVAL;
    const short cancel_known = POLLIN | POLLHUP | POLLERR | POLLNVAL;

    if (result < 0)
        return error == EINTR ? ANDROID_FSYNC_POLL_RETRY
                              : ANDROID_FSYNC_POLL_SYSCALL_FAILURE;
    if (!result)
        return ANDROID_FSYNC_POLL_TIMEOUT;

    if (cancel_revents & (POLLHUP | POLLERR | POLLNVAL))
        observed |= ANDROID_FSYNC_POLL_CANCEL_FD_ERROR;
    else if (cancel_revents & POLLIN)
        observed |= ANDROID_FSYNC_POLL_CANCEL_READY;

    if (socket_revents & POLLNVAL)
        observed |= ANDROID_FSYNC_POLL_SOCKET_INVALID;
    else
    {
        if (socket_revents & POLLHUP) observed |= ANDROID_FSYNC_POLL_PEER_HUP;
        if (socket_revents & POLLERR) observed |= ANDROID_FSYNC_POLL_SOCKET_ERROR;
    }

    if ((socket_revents & ~socket_known) || (cancel_revents & ~cancel_known))
        observed |= ANDROID_FSYNC_POLL_UNEXPECTED_EVENT;

    if (!observed) observed |= ANDROID_FSYNC_POLL_UNEXPECTED_EVENT;
    return observed;
}

#endif
