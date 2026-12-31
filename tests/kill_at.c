// Loaded into the test process by tools/test_restore_safety.py: counts every
// call that changes a file whose path contains KILL_PATH, from the first one
// that touches the restore journal on, and kills the process (SIGKILL, no
// cleanup) right before number KILL_AT. KILL_LOG gets the number of calls.
// Flushing to the disk is skipped: it matters when the power fails, not when a
// process dies, and it is what takes the time here.
#include <copyfile.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/stat.h>
#include <unistd.h>

static atomic_int count;
static atomic_int started;
static int kill_at = -1, log_file = -1;
static char needle[256];

__attribute__((constructor)) static void setup(void) {
    const char *path = getenv("KILL_PATH"), *at = getenv("KILL_AT"), *log = getenv("KILL_LOG");
    if (log) log_file = open(log, O_CREAT | O_WRONLY | O_TRUNC | O_CLOEXEC, 0600);
    if (at) kill_at = atoi(at);
    if (path) strlcpy(needle, path, sizeof needle);
}

static void step(const char *name, const char *path) {
    if (!needle[0] || !path || !strstr(path, needle)) return;
    if (!atomic_load(&started)) {
        if (!strstr(path, "restore-journal")) return;
        atomic_store(&started, 1);
    }
    int number = atomic_fetch_add(&count, 1) + 1;
    if (log_file >= 0) {
        int saved = errno;
        dprintf(log_file, "%d %s %s\n", number, name, strstr(path, needle) + strlen(needle));
        errno = saved;
    }
    if (number == kill_at) { kill(getpid(), SIGKILL); for (;;) pause(); }
}

static void step_fd(const char *name, int fd) {
    if (!needle[0] || fd < 3 || fd == log_file) return;
    char path[1024];
    int saved = errno;
    if (fcntl(fd, F_GETPATH, path) == 0) step(name, path);
    errno = saved;
}

static void step_at(const char *name, int fd, const char *path) {
    if (!path || path[0] == '/' || fd == AT_FDCWD) { step(name, path); return; }
    char base[2048];
    int saved = errno;
    if (fcntl(fd, F_GETPATH, base) == 0) { strlcat(base, "/", sizeof base); strlcat(base, path, sizeof base); step(name, base); }
    errno = saved;
}

#define REPLACE(name) \
    __attribute__((used, section("__DATA,__interpose"))) static struct { const void *new, *old; } swap_##name = { (void *)my_##name, (void *)name };

static int my_rename(const char *a, const char *b) { step("rename", b); return rename(a, b); }
REPLACE(rename)
static int my_renameat(int fa, const char *a, int fb, const char *b) { step_at("rename", fb, b); return renameat(fa, a, fb, b); }
REPLACE(renameat)
static int my_renamex_np(const char *a, const char *b, unsigned f) { step("rename", b); return renamex_np(a, b, f); }
REPLACE(renamex_np)
static int my_renameatx_np(int fa, const char *a, int fb, const char *b, unsigned f) { step_at("rename", fb, b); return renameatx_np(fa, a, fb, b, f); }
REPLACE(renameatx_np)
static int my_unlink(const char *a) { step("unlink", a); return unlink(a); }
REPLACE(unlink)
static int my_unlinkat(int fd, const char *a, int f) { step_at("unlink", fd, a); return unlinkat(fd, a, f); }
REPLACE(unlinkat)
static int my_rmdir(const char *a) { step("rmdir", a); return rmdir(a); }
REPLACE(rmdir)
static int my_mkdir(const char *a, mode_t m) { step("mkdir", a); return mkdir(a, m); }
REPLACE(mkdir)
static int my_mkdirat(int fd, const char *a, mode_t m) { step_at("mkdir", fd, a); return mkdirat(fd, a, m); }
REPLACE(mkdirat)
static int my_clonefile(const char *a, const char *b, uint32_t f) { step("clone", b); return clonefile(a, b, f); }
REPLACE(clonefile)
static int my_clonefileat(int fa, const char *a, int fb, const char *b, uint32_t f) { step_at("clone", fb, b); return clonefileat(fa, a, fb, b, f); }
REPLACE(clonefileat)
static int my_fclonefileat(int fa, int fb, const char *b, uint32_t f) { step_at("clone", fb, b); return fclonefileat(fa, fb, b, f); }
REPLACE(fclonefileat)
static ssize_t my_write(int fd, const void *p, size_t n) { step_fd("write", fd); return write(fd, p, n); }
REPLACE(write)
static ssize_t my_pwrite(int fd, const void *p, size_t n, off_t o) { step_fd("write", fd); return pwrite(fd, p, n, o); }
REPLACE(pwrite)
static int my_ftruncate(int fd, off_t n) { step_fd("truncate", fd); return ftruncate(fd, n); }
REPLACE(ftruncate)
static int my_open(const char *a, int f, ...) {
    mode_t m = 0;
    if (f & O_CREAT) { va_list l; va_start(l, f); m = (mode_t)va_arg(l, int); va_end(l); }
    if (f & (O_CREAT | O_TRUNC)) step("create", a);
    return open(a, f, m);
}
REPLACE(open)
static int my_openat(int fd, const char *a, int f, ...) {
    mode_t m = 0;
    if (f & O_CREAT) { va_list l; va_start(l, f); m = (mode_t)va_arg(l, int); va_end(l); }
    if (f & (O_CREAT | O_TRUNC)) step_at("create", fd, a);
    return openat(fd, a, f, m);
}
REPLACE(openat)
static int my_open_dprotected_np(const char *a, int f, int c, int d, ...) {
    mode_t m = 0;
    if (f & O_CREAT) { va_list l; va_start(l, d); m = (mode_t)va_arg(l, int); va_end(l); }
    if (f & (O_CREAT | O_TRUNC)) step("create", a);
    return open_dprotected_np(a, f, c, d, m);
}
REPLACE(open_dprotected_np)
static int my_fsync(int fd) { (void)fd; return 0; }
REPLACE(fsync)
static int my_fcntl(int fd, int command, ...) {
    va_list l;
    va_start(l, command);
    void *argument = va_arg(l, void *);
    va_end(l);
    return command == F_FULLFSYNC || command == F_BARRIERFSYNC ? 0 : fcntl(fd, command, argument);
}
REPLACE(fcntl)
