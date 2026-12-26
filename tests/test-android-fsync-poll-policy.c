#include <stdio.h>
#include "android-fsync-poll-policy.h"

struct policy_case
{
    const char *name;
    int result;
    int error;
    short socket_revents;
    short cancel_revents;
    uint32_t expected;
};

int main(void)
{
    static const struct policy_case cases[] =
    {
        { "peer HUP", 1, 0, POLLHUP, 0, ANDROID_FSYNC_POLL_PEER_HUP },
        { "ambiguous socket error", 1, 0, POLLERR, 0, ANDROID_FSYNC_POLL_SOCKET_ERROR },
        { "invalid socket descriptor", 1, 0, POLLNVAL, 0, ANDROID_FSYNC_POLL_SOCKET_INVALID },
        { "invalid socket must suppress coincident HUP", 1, 0, POLLNVAL | POLLHUP, 0,
          ANDROID_FSYNC_POLL_SOCKET_INVALID },
        { "local cancellation", 1, 0, 0, POLLIN, ANDROID_FSYNC_POLL_CANCEL_READY },
        { "simultaneous cancellation and peer HUP", 2, 0, POLLHUP, POLLIN,
          ANDROID_FSYNC_POLL_CANCEL_READY | ANDROID_FSYNC_POLL_PEER_HUP },
        { "cancellation descriptor failure", 1, 0, 0, POLLHUP,
          ANDROID_FSYNC_POLL_CANCEL_FD_ERROR },
        { "broken cancellation fd suppresses coincident readiness", 1, 0, 0, POLLIN | POLLERR,
          ANDROID_FSYNC_POLL_CANCEL_FD_ERROR },
        { "socket HUP remains visible with POLLERR", 1, 0, POLLHUP | POLLERR, 0,
          ANDROID_FSYNC_POLL_PEER_HUP | ANDROID_FSYNC_POLL_SOCKET_ERROR },
        { "interrupted poll", -1, EINTR, 0, 0, ANDROID_FSYNC_POLL_RETRY },
        { "non-EINTR poll failure", -1, EIO, 0, 0, ANDROID_FSYNC_POLL_SYSCALL_FAILURE },
        { "unexpected timeout", 0, 0, 0, 0, ANDROID_FSYNC_POLL_TIMEOUT },
        { "unexpected socket readability", 1, 0, POLLIN, 0,
          ANDROID_FSYNC_POLL_UNEXPECTED_EVENT }
    };
    unsigned int i;

    for (i = 0; i < sizeof(cases) / sizeof(cases[0]); ++i)
    {
        uint32_t actual = android_fsync_poll_classify(cases[i].result, cases[i].error,
                                                      cases[i].socket_revents,
                                                      cases[i].cancel_revents);
        if (actual != cases[i].expected)
        {
            fprintf(stderr, "%s: expected 0x%x, got 0x%x\n",
                    cases[i].name, cases[i].expected, actual);
            return 1;
        }
    }

    puts("PASS: FSYNC monitor poll observation policy matrix");
    return 0;
}
