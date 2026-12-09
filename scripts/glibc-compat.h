// The SDK's glibc is newer than the runtimes the shims are preloaded into.
// Bind the old default symbol versions, and the pre-2.33 stat entry points,
// so a shim built today still loads on an old runtime.
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <sys/stat.h>
extern int __xstat(int, const char*, struct stat*);
extern int __fxstat(int, int, struct stat*);

__asm__(".symver dlopen,dlopen@GLIBC_2.2.5");
__asm__(".symver dlsym,dlsym@GLIBC_2.2.5");
__asm__(".symver pthread_once,pthread_once@GLIBC_2.2.5");
__asm__(".symver pthread_create,pthread_create@GLIBC_2.2.5");
__asm__(".symver pthread_detach,pthread_detach@GLIBC_2.2.5");
__asm__(".symver pthread_sigmask,pthread_sigmask@GLIBC_2.2.5");

#define stat(path, buf) __xstat(1, (path), (buf))
#define fstat(fd, buf) __fxstat(1, (fd), (buf))
