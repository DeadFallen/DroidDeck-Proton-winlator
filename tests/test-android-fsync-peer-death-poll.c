#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdio.h>
#include <string.h>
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
 * This is a host-kernel regression probe, not proof of Android device runtime
 * behavior or a complete wineserver recovery implementation.
 */
static int send_fd_then_exit(int sock)
{
    struct msghdr msg;
    struct iovec iov;
    char byte = 'x';
    char control[CMSG_SPACE(sizeof(int))];
    struct cmsghdr *cmsg;
    int fd = open("/dev/null", O_RDONLY);

    if (fd < 0) return 1;
    memset(&msg, 0, sizeof(msg));
    memset(control, 0, sizeof(control));
    iov.iov_base = &byte;
    iov.iov_len = sizeof(byte);
    msg.msg_iov = &iov;
    msg.msg_iovlen = 1;
    msg.msg_control = control;
    msg.msg_controllen = sizeof(control);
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

int main(void)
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
        fprintf(stderr, "poll returned %d (errno=%d)\n", ret, errno);
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        close(sockets[0]);
        return 1;
    }
    if (!(pfd.revents & POLLHUP))
    {
        fprintf(stderr, "expected POLLHUP, got revents=0x%x\n", pfd.revents);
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
    puts("PASS: poll(events=0) observes POLLHUP after peer exit with queued SCM_RIGHTS");
    return 0;
}
