// A disk that takes BENCH_SYNC_MS longer to sync, for `bench/compare.py`:
// cc -shared -fPIC -o slow_sync.so slow_sync.c -ldl && LD_PRELOAD=./slow_sync.so bench serve
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdlib.h>
#include <time.h>

static void wait_a_bit(void) {
    const char *ms = getenv("BENCH_SYNC_MS");
    long us = ms ? (long)(atof(ms) * 1000) : 0;
    struct timespec t = {us / 1000000, us % 1000000 * 1000};
    if (us > 0) nanosleep(&t, 0);
}
int fdatasync(int fd) {
    static int (*real)(int);
    if (!real) real = (int (*)(int))dlsym(RTLD_NEXT, "fdatasync");
    wait_a_bit();
    return real(fd);
}
int fsync(int fd) {
    static int (*real)(int);
    if (!real) real = (int (*)(int))dlsym(RTLD_NEXT, "fsync");
    wait_a_bit();
    return real(fd);
}
