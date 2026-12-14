#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <poll.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int test_domain_nonblocking(const char *domain, uint16_t port) {
    char port_str[16];
    snprintf(port_str, sizeof(port_str), "%u", port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    int gai = getaddrinfo(domain, port_str, &hints, &res);
    if (gai != 0 || !res) {
        fprintf(stderr, "getaddrinfo(%s) failed: %s\n", domain, gai_strerror(gai));
        return 1;
    }

    if (res->ai_family != AF_INET) {
        fprintf(stderr, "expected AF_INET fakeip, got family=%d\n", res->ai_family);
        freeaddrinfo(res);
        return 1;
    }

    struct sockaddr_in *sin = (struct sockaddr_in *)res->ai_addr;
    uint32_t ip_h = ntohl(sin->sin_addr.s_addr);
    char ip_str[INET_ADDRSTRLEN];
    inet_ntop(AF_INET, &sin->sin_addr, ip_str, sizeof(ip_str));
    printf("getaddrinfo(%s) -> %s\n", domain, ip_str);

    if ((ip_h & 0xFFFE0000U) != 0xC6120000U) {
        fprintf(stderr, "expected FakeIP in 198.18.0.0/15, got %s\n", ip_str);
        freeaddrinfo(res);
        return 1;
    }

    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket");
        freeaddrinfo(res);
        return 1;
    }

    /* Test on non-blocking socket like Electron / Go runtime */
    int flags = fcntl(fd, F_GETFL, 0);
    fcntl(fd, F_SETFL, flags | O_NONBLOCK);

    int rc = connect(fd, res->ai_addr, res->ai_addrlen);
    if (rc < 0 && errno != EINPROGRESS) {
        perror("connect(domain)");
        close(fd);
        freeaddrinfo(res);
        return 1;
    }

    struct pollfd pfd = { .fd = fd, .events = POLLOUT, .revents = 0 };
    if (poll(&pfd, 1, 5000) <= 0) {
        fprintf(stderr, "poll POLLOUT failed\n");
        close(fd);
        freeaddrinfo(res);
        return 1;
    }

    const char *ping = "PING_PROXY\n";
    if (send(fd, ping, strlen(ping), 0) != (ssize_t)strlen(ping)) {
        perror("send");
        close(fd);
        freeaddrinfo(res);
        return 1;
    }

    pfd.events = POLLIN;
    if (poll(&pfd, 1, 5000) <= 0) {
        fprintf(stderr, "poll POLLIN failed\n");
        close(fd);
        freeaddrinfo(res);
        return 1;
    }

    char buf[128] = {0};
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    if (n <= 0 || strncmp(buf, "PONG_PROXY", 10) != 0) {
        fprintf(stderr, "unexpected proxy reply: n=%zd buf='%s'\n", n, buf);
        close(fd);
        freeaddrinfo(res);
        return 1;
    }

    printf("proxy exchange OK: %s", buf);
    close(fd);
    freeaddrinfo(res);
    return 0;
}

static int test_loopback_direct(uint16_t direct_port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) {
        perror("socket direct");
        return 1;
    }
    struct sockaddr_in sin;
    memset(&sin, 0, sizeof(sin));
    sin.sin_family = AF_INET;
    sin.sin_port = htons(direct_port);
    inet_pton(AF_INET, "127.0.0.1", &sin.sin_addr);

    if (connect(fd, (struct sockaddr *)&sin, sizeof(sin)) != 0) {
        perror("connect(direct)");
        close(fd);
        return 1;
    }

    const char *msg = "PING_DIRECT\n";
    if (send(fd, msg, strlen(msg), 0) != (ssize_t)strlen(msg)) {
        perror("send direct");
        close(fd);
        return 1;
    }

    char buf[128] = {0};
    ssize_t n = recv(fd, buf, sizeof(buf) - 1, 0);
    close(fd);
    if (n <= 0 || strncmp(buf, "PONG_DIRECT", 11) != 0) {
        fprintf(stderr, "unexpected direct reply: '%s'\n", buf);
        return 1;
    }
    printf("direct loopback bypass OK: %s", buf);
    return 0;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <domain> <remote_port> <direct_port>\n", argv[0]);
        return 2;
    }
    const char *domain = argv[1];
    uint16_t remote_port = (uint16_t)atoi(argv[2]);
    uint16_t direct_port = (uint16_t)atoi(argv[3]);

    if (test_domain_nonblocking(domain, remote_port) != 0) return 1;
    if (test_loopback_direct(direct_port) != 0) return 1;
    return 0;
}
