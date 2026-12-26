#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <sched.h>
#include <stdint.h>
#include <stdatomic.h>
#include <stdio.h>
#include <string.h>
#include <sys/eventfd.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

/*
 * Model the ntdll fd_socket peer relationship. The server process queues an
 * SCM_RIGHTS message and then exits without a protocol shutdown. The client
 * polls with events=0, so ordinary queued data is not consumed and POLLIN is
 * not requested. POLLHUP must still report that the peer is gone.
 *
 * Also probe local shutdown readiness: another thread calls shutdown() on
 * the monitored endpoint after the poll worker publishes a pre-poll start
 * flag. The flag does not prove that the worker has entered the kernel poll
 * wait, so this is not a deterministic blocked-poll wake test. It checks the
 * resulting level-triggered HUP readiness without relying on close(fd) from
 * another thread to interrupt poll().
 *
 * These are host-kernel probes, not proof of Android device runtime behavior
 * or a complete wineserver recovery implementation.
 */
static int send_fd_then_exit(int sock)
{
    struct msghdr msg;
    struct iovec iov;
    char byte = 'x';
    union
    {
        struct cmsghdr alignment;
        char bytes[CMSG_SPACE(sizeof(int))];
    } control;
    struct cmsghdr *cmsg;
    int fd = open("/dev/null", O_RDONLY);

    if (fd < 0) return 1;
    memset(&msg, 0, sizeof(msg));
    memset(&control, 0, sizeof(control));
    iov.iov_base = &byte;
    iov.iov_len = sizeof(byte);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control.bytes;
    msg.msg_controllen = sizeof(control.bytes);
    cmsg = CMSG_FIRSTHDR(&msg);
    cmsg->cmsg_level = SOL_SOCKET;
    cmsg->cmsg_type = SCM_RIGHTS;
    cmsg->cmsg_len = CMSG_LEN(sizeof(fd));
    memcpy(CMSG_DATA(cmsg), &fd, sizeof(fd));
    msg.msg_controllen = CMSG_SPACE(sizeof(fd));

    if (sendmsg(sock, &msg, 0) != 1)
    {
        close(fd);
        return 2;
    }
    close(fd);
    return 0;
}

static int test_peer_death(void)
{
    int sockets[2], status;
    pid_t pid;
    struct pollfd pfd;
    int ret;

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) < 0)
    {
        perror("socketpair");
        return 1;
    }

    pid = fork();
    if (pid < 0)
    {
        perror("fork");
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }
    if (!pid)
    {
        int result;
        close(sockets[0]);
        result = send_fd_then_exit(sockets[1]);
        close(sockets[1]);
        _exit(result);
    }

    close(sockets[1]);
    pfd.fd = sockets[0];
    pfd.events = 0;
    pfd.revents = 0;
    ret = poll(&pfd, 1, 3000);
    if (ret <= 0)
    {
        fprintf(stderr, "peer-death poll returned %d (errno=%d)\n", ret, errno);
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        close(sockets[0]);
        return 1;
    }
    if (!(pfd.revents & POLLHUP))
    {
        fprintf(stderr, "peer-death expected POLLHUP, got revents=0x%x\n", pfd.revents);
        waitpid(pid, NULL, 0);
        close(sockets[0]);
        return 1;
    }

    if (waitpid(pid, &status, 0) != pid || !WIFEXITED(status) || WEXITSTATUS(status))
    {
        fprintf(stderr, "server child failed (status=0x%x)\n", status);
        close(sockets[0]);
        return 1;
    }

    close(sockets[0]);
    return 0;
}

struct local_poll_state
{
    int fd;
    atomic_int started;
    int result;
    int error;
    short revents;
};

static void *poll_local_endpoint(void *opaque)
{
    struct local_poll_state *state = opaque;
    struct pollfd pfd = { .fd = state->fd, .events = 0, .revents = 0 };

    atomic_store_explicit(&state->started, 1, memory_order_release);
    state->result = poll(&pfd, 1, 3000);
    state->error = errno;
    state->revents = pfd.revents;
    return NULL;
}

static int test_local_shutdown(void)
{
    int sockets[2];
    pthread_t thread;
    struct local_poll_state state;
    int err;

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) < 0)
    {
        perror("local shutdown socketpair");
        return 1;
    }

    memset(&state, 0, sizeof(state));
    state.fd = sockets[0];
    atomic_init(&state.started, 0);
    err = pthread_create(&thread, NULL, poll_local_endpoint, &state);
    if (err)
    {
        fprintf(stderr, "pthread_create failed: %d\n", err);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    while (!atomic_load_explicit(&state.started, memory_order_acquire)) sched_yield();

    if (shutdown(sockets[0], SHUT_RDWR) < 0)
    {
        perror("local shutdown");
        pthread_join(thread, NULL);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    pthread_join(thread, NULL);
    close(sockets[0]);
    close(sockets[1]);

    if (state.result <= 0 || !(state.revents & POLLHUP))
    {
        fprintf(stderr, "local shutdown poll returned %d (errno=%d, revents=0x%x)\n",
                state.result, state.error, state.revents);
        return 1;
    }
    return 0;
}

struct eventfd_poll_state
{
    int socket_fd;
    int cancel_fd;
    int result;
    int error;
    short socket_revents;
    short cancel_revents;
};

static void *poll_with_cancel_fd(void *opaque)
{
    struct eventfd_poll_state *state = opaque;
    struct pollfd fds[2] = {
        { .fd = state->socket_fd, .events = 0, .revents = 0 },
        { .fd = state->cancel_fd, .events = POLLIN, .revents = 0 }
    };

    state->result = poll(fds, 2, 3000);
    state->error = errno;
    state->socket_revents = fds[0].revents;
    state->cancel_revents = fds[1].revents;
    return NULL;
}

static int test_eventfd_cancellation(void)
{
    int sockets[2];
    int cancel_fd;
    pthread_t thread;
    struct eventfd_poll_state state;
    uint64_t one = 1, value;
    char sent = 'q', received = 0;

    if (socketpair(AF_UNIX, SOCK_STREAM, 0, sockets) < 0)
    {
        perror("eventfd cancellation socketpair");
        return 1;
    }
    cancel_fd = eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
    if (cancel_fd < 0)
    {
        perror("eventfd");
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    memset(&state, 0, sizeof(state));
    state.socket_fd = sockets[0];
    state.cancel_fd = cancel_fd;

    /*
     * Signal cancellation before creating the poll worker. This deterministically
     * verifies that eventfd readiness persists when the monitor has not entered
     * poll() yet; the notification cannot be lost in a startup race.
     */
    if (write(cancel_fd, &one, sizeof(one)) != sizeof(one))
    {
        perror("eventfd cancellation write");
        close(cancel_fd);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    if (pthread_create(&thread, NULL, poll_with_cancel_fd, &state))
    {
        fprintf(stderr, "eventfd cancellation pthread_create failed\n");
        close(cancel_fd);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    pthread_join(thread, NULL);
    if (state.result != 1 || !(state.cancel_revents & POLLIN) || state.socket_revents)
    {
        fprintf(stderr,
                "eventfd cancellation poll returned %d (errno=%d, socket=0x%x, cancel=0x%x)\n",
                state.result, state.error, state.socket_revents, state.cancel_revents);
        close(cancel_fd);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    if (read(cancel_fd, &value, sizeof(value)) != sizeof(value) || value != 1 ||
        send(sockets[1], &sent, sizeof(sent), 0) != sizeof(sent) ||
        recv(sockets[0], &received, sizeof(received), 0) != sizeof(received) ||
        received != sent)
    {
        fprintf(stderr, "eventfd cancellation disturbed socket or failed to drain eventfd\n");
        close(cancel_fd);
        close(sockets[0]);
        close(sockets[1]);
        return 1;
    }

    close(cancel_fd);
    close(sockets[0]);
    close(sockets[1]);
    return 0;
}

int main(void)
{
    if (test_peer_death()) return 1;
    if (test_local_shutdown()) return 1;
    if (test_eventfd_cancellation()) return 1;
    puts("PASS: peer HUP, local shutdown readiness, and pre-signaled eventfd cancellation");
    return 0;
}
