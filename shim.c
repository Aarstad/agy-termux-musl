/* musl compatibility shim for glibc-linked binaries.
 * Supplies the handful of glibc-only symbols musl does not define. */
#define _GNU_SOURCE
#include <fcntl.h>
#include <unistd.h>
#include <stdlib.h>
#include <stdarg.h>
#include <sys/types.h>

/* glibc exports these cancellation-point syscalls under __-prefixed aliases. */
int  __open(const char *p, int fl, ...) {
    mode_t m = 0;
    if (fl & O_CREAT) { va_list ap; va_start(ap, fl); m = va_arg(ap, int); va_end(ap); }
    return open(p, fl, m);
}
int     __close(int fd)                          { return close(fd); }
ssize_t __read(int fd, void *b, size_t n)        { return read(fd, b, n); }
off_t   __lseek(int fd, off_t o, int w)          { return lseek(fd, o, w); }

/* Cleanup-handler bookkeeping for glibc's cancellation unwinder. musl uses a
 * different mechanism; these are only reached on pthread_cancel, which this
 * binary does not use. */
void __pthread_register_cancel(void *buf)   { (void)buf; }
void __pthread_unregister_cancel(void *buf) { (void)buf; }

/* glibc's out-of-line forms of the major()/minor()/makedev() macros. */
unsigned int  gnu_dev_major(unsigned long long d) { return (unsigned)((d >> 8) & 0xfff) | ((unsigned)(d >> 32) & ~0xfffu); }
unsigned int  gnu_dev_minor(unsigned long long d) { return (unsigned)(d & 0xff) | ((unsigned)(d >> 12) & ~0xffu); }
unsigned long long gnu_dev_makedev(unsigned int ma, unsigned int mi) {
    return ((unsigned long long)(mi & 0xff)) | (((unsigned long long)(ma & 0xfff)) << 8)
         | (((unsigned long long)(mi & ~0xffu)) << 12) | (((unsigned long long)(ma & ~0xfffu)) << 32);
}

/* Obsolete glibc allocator: page-aligned, size rounded up to a page. */
void *pvalloc(size_t n) {
    size_t ps = (size_t)sysconf(_SC_PAGESIZE);
    size_t sz = (n + ps - 1) & ~(ps - 1);
    void *p = NULL;
    if (posix_memalign(&p, ps, sz ? sz : ps) != 0) return NULL;
    return p;
}

/* C++ thread_local destructors. glibc keeps a per-thread list and runs it at
 * thread exit; musl has no equivalent, so keep the list here and drain it from
 * a pthread key destructor. dso_handle is ignored: nothing here is dlclose()d.
 * Like glibc, destructors run in reverse order of registration. The main
 * thread's list is not run at exit(), which only skips frees at process end. */
#include <pthread.h>

struct tls_dtor { void (*fn)(void *); void *obj; struct tls_dtor *next; };
static __thread struct tls_dtor *tls_dtors;
static pthread_key_t  tls_dtor_key;
static pthread_once_t tls_dtor_once = PTHREAD_ONCE_INIT;

static void run_tls_dtors(void *unused) {
    (void)unused;
    struct tls_dtor *d;
    while ((d = tls_dtors) != NULL) {   /* a destructor may register more */
        tls_dtors = d->next;
        d->fn(d->obj);
        free(d);
    }
}
static void tls_dtor_key_init(void) { pthread_key_create(&tls_dtor_key, run_tls_dtors); }

int __cxa_thread_atexit_impl(void (*fn)(void *), void *obj, void *dso_handle) {
    (void)dso_handle;
    struct tls_dtor *d = malloc(sizeof *d);
    if (!d) return -1;
    pthread_once(&tls_dtor_once, tls_dtor_key_init);
    d->fn = fn; d->obj = obj; d->next = tls_dtors;
    tls_dtors = d;
    pthread_setspecific(tls_dtor_key, (void *)1);  /* non-NULL so the key destructor fires */
    return 0;
}
