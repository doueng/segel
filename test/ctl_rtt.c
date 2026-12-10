// ctl_rtt SOCKET N: N round trips of one request on segel's control socket,
// a new connection each, as segel ctl makes them; prints each in ms on one
// line. test/headless_e2e.clj runs it while the loop waits with a long
// timeout, to check a request wakes the loop (T421).
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <time.h>
#include <unistd.h>

static double now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return ts.tv_sec * 1e3 + ts.tv_nsec / 1e6;
}

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: ctl_rtt SOCKET N\n"); return 2; }
  int n = atoi(argv[2]);
  const char *req = "(count (segel.main/windows))\n";
  for (int i = 0; i < n; i++) {
    double t = now_ms();
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un a = {.sun_family = AF_UNIX};
    strncpy(a.sun_path, argv[1], sizeof a.sun_path - 1);
    if (fd < 0 || connect(fd, (struct sockaddr *)&a, sizeof a) < 0) { perror("connect"); return 1; }
    if (write(fd, req, strlen(req)) < 0) { perror("write"); return 1; }
    char buf[256];
    ssize_t got = 0, r;
    while ((r = read(fd, buf, sizeof buf)) > 0) {
      got += r;
      if (memchr(buf, '\n', r)) break;
    }
    close(fd);
    if (got <= 0) { fprintf(stderr, "no reply\n"); return 1; }
    printf("%s%.3f", i ? " " : "", now_ms() - t);
  }
  printf("\n");
  return 0;
}
