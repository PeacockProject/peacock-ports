// USB-only inetd for the two developer shells. Binding an IP alone would
// also accept traffic routed to that address through Wi-Fi.
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <err.h>
#include <ifaddrs.h>
#include <poll.h>
#include <sched.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#ifndef DROPBEAR_PATH
#define DROPBEAR_PATH "/usr/sbin/dropbear"
#endif
#ifndef SFTP_SERVER
#define SFTP_SERVER "/usr/libexec/sftp-server"
#endif
#define USB_IP "172.16.42.1"

static int listener(const char *iface, int port) {
    struct sockaddr_in addr = {.sin_family = AF_INET, .sin_port = htons(port)};
    addr.sin_addr.s_addr = inet_addr(USB_IP);
    int fd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
    int one = 1;
    if (fd < 0 ||
        setsockopt(fd, SOL_SOCKET, SO_BINDTODEVICE, iface, strlen(iface) + 1) ||
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one) ||
        bind(fd, (struct sockaddr *)&addr, sizeof addr) || listen(fd, 8))
        err(1, "USB SSH on %s:%d", iface, port);
    return fd;
}

// Dropbear is built without shadow support. Give only the authentication
// process a root-only passwd file. The login shell rejoins the real mounts.
static void private_account(void) {
    if (unshare(CLONE_NEWNS) || mount(NULL, "/", NULL, MS_REC | MS_PRIVATE, NULL))
        err(1, "isolate SSH account");
    char path[] = "/tmp/devssh-XXXXXX";
    int fd = mkstemp(path);
    const char entry[] = "root::0:0:root:/root:/bin/sh\n";
    if (fd < 0 || write(fd, entry, sizeof entry - 1) != sizeof entry - 1 ||
        mount(path, "/etc/passwd", NULL, MS_BIND, NULL))
        err(1, "mount SSH account");
    close(fd);
    unlink(path);
}

static void session(int fd, int pid, int namespaced) {
    signal(SIGCHLD, SIG_DFL);
    if (dup2(fd, STDIN_FILENO) < 0 || dup2(fd, STDOUT_FILENO) < 0)
        err(1, "SSH socket");
    // Dropbear runs -c via the base shell. Forward a requested command as
    // one argument to the target shell, or open a login shell for a TTY.
    // Open the base's static SFTP server before entering a guest that may
    // lack OpenSSH. The inherited descriptor executes in the selected root.
    char command[512];
    snprintf(command, sizeof command,
        "set -- /bin/sh -l; "
        "if [ -n \"$SSH_ORIGINAL_COMMAND\" ]; then set -- /bin/sh -c \"$SSH_ORIGINAL_COMMAND\"; fi; "
        "if [ \"$SSH_ORIGINAL_COMMAND\" = /usr/libexec/sftp-server ]; then "
        "exec 8<" SFTP_SERVER " || exit 1; set -- /proc/self/fd/8; fi; "
        "exec /usr/bin/busybox nsenter -t %d %s -r -w -- \"$@\"",
        pid, namespaced ? "-m -p" : "-m");
    execl(DROPBEAR_PATH, "dropbear", "-i", "-R", "-B", "-j", "-k",
          "-c", command, (char *)NULL);
    err(1, "exec dropbear");
}

int main(int argc, char **argv) {
    if (argc != 3 || atoi(argv[1]) <= 1) return 1;
    int pid = atoi(argv[1]);
    int namespaced = !strcmp(argv[2], "namespace");
    // USB enumeration can finish after the flavor starts.
    struct pollfd ports[2] = {{.fd = -1, .events = POLLIN}, {.fd = -1, .events = POLLIN}};
    for (int retry = 0; retry < 30 && ports[0].fd < 0; retry++) {
        struct ifaddrs *list;
        if (getifaddrs(&list)) err(1, "USB interfaces");
        for (struct ifaddrs *i = list; i; i = i->ifa_next) {
            if (!i->ifa_addr || i->ifa_addr->sa_family != AF_INET ||
                (strncmp(i->ifa_name, "usb", 3) && strncmp(i->ifa_name, "rndis", 5)) ||
                ((struct sockaddr_in *)i->ifa_addr)->sin_addr.s_addr != inet_addr(USB_IP))
                continue;
            ports[0].fd = listener(i->ifa_name, 2222);
            ports[1].fd = listener(i->ifa_name, 22);
            break;
        }
        freeifaddrs(list);
        if (ports[0].fd < 0) sleep(1);
    }
    if (ports[0].fd < 0) errx(1, "USB interface unavailable");
    mkdir("/etc/dropbear", 0700);
    private_account();
    signal(SIGCHLD, SIG_IGN);
    while (kill(pid, 0) == 0) {
        if (poll(ports, 2, 1000) < 0) err(1, "poll");
        for (int i = 0; i < 2; i++) {
            if (!(ports[i].revents & POLLIN)) continue;
            struct sockaddr_in peer;
            socklen_t size = sizeof peer;
            int fd = accept4(ports[i].fd, (struct sockaddr *)&peer, &size, SOCK_CLOEXEC);
            if (fd < 0) continue;
            // Linux may deliver a local connection to the device's own IP
            // on this socket. Only accept peers in the gadget host range.
            unsigned int host = ntohl(peer.sin_addr.s_addr) - ntohl(inet_addr(USB_IP));
            if (host >= 1 && host <= 253 && fork() == 0)
                session(fd, i ? pid : 1, i && namespaced);
            close(fd);
        }
    }
}
