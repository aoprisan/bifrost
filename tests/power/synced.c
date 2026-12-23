// Remembers what every file of a database held when it was last synced, which is all that a
// power loss leaves for certain: before each sync, the file is copied to SYNCED_DIR.
// Preloaded into a server by tests/power_loss.py. Writes that no sync covered are lost with
// it, more than a real disk would lose, so whatever survives here survives there.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static pthread_mutex_t one = PTHREAD_MUTEX_INITIALIZER;

static int synced(int fd, const char *name) {
    int (*real)(int) = (int (*)(int))dlsym(RTLD_NEXT, name);
    const char *dir = getenv("SYNCED_DIR");
    char link[64], path[4096], to[4400], tmp[4410];
    snprintf(link, sizeof link, "/proc/self/fd/%d", fd);
    ssize_t n = readlink(link, path, sizeof path - 1);
    if (dir && n > 0) {
        path[n] = 0;
        const char *base = strrchr(path, '/');
        if (base && strstr(base, ".sqlite")) {
            pthread_mutex_lock(&one);
            snprintf(to, sizeof to, "%s%s", dir, base);
            snprintf(tmp, sizeof tmp, "%s.tmp", to);
            int out = open(tmp, O_CREAT | O_TRUNC | O_WRONLY, 0644);
            static char buf[1 << 20];
            off_t at = 0;
            for (ssize_t got; (got = pread(fd, buf, sizeof buf, at)) > 0; at += got)
                if (write(out, buf, got) != got) abort();
            close(out);
            int r = real(fd);
            rename(tmp, to);  // in one step: the server can be killed at any time
            pthread_mutex_unlock(&one);
            return r;
        }
    }
    return real(fd);
}
int fsync(int fd) { return synced(fd, "fsync"); }
int fdatasync(int fd) { return synced(fd, "fdatasync"); }
