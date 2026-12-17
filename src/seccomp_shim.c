// flatpak-parity syscall blocklist and Linuxulator compatibility fixes, as a
// glibc interposer: the Linuxulator has no seccomp(2), omits statx's mount id
// and will not reopen an O_PATH fd from procfs.  LD_PRELOADed from
// sandbox_exec() alongside signalfd_shim.so.
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <sched.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/personality.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <sys/types.h>
#include <unistd.h>

// The knobs decide which filters are installed, so they are read once, before
// the app's first call into the shim: a process that can setenv() them later
// would be rewriting the gate it is subject to.
static bool g_allow_can, g_allow_bt, g_devel;

__attribute__((constructor)) static void read_knobs(void) {
	const char* v;

	v = getenv("FLATPKG_SECCOMP_ALLOW_CAN");
	g_allow_can = v != NULL && (*v == '1' || *v == 't');
	v = getenv("FLATPKG_SECCOMP_ALLOW_BT");
	g_allow_bt = v != NULL && (*v == '1' || *v == 't');
	v = getenv("FLATPKG_SECCOMP_DEVEL");
	g_devel = v != NULL && (*v == '1' || *v == 't');
}

#ifndef SYS_mount
#define SYS_mount 165
#endif
#ifndef SYS_umount
// x86_64 umount is 22 and umount2 is 166; aliasing them to one number would
// leave the other syscall unfiltered.
#define SYS_umount 22
#endif
#ifndef SYS_umount2
#define SYS_umount2 166
#endif
#ifndef SYS_pivot_root
#define SYS_pivot_root 155
#endif
#ifndef SYS_chroot
#define SYS_chroot 161
#endif
#ifndef SYS_unshare
#define SYS_unshare 272
#endif
#ifndef SYS_setns
#define SYS_setns 308
#endif
#ifndef SYS_clone3
#define SYS_clone3 435
#endif
#ifndef SYS_open_tree
#define SYS_open_tree 428
#endif
#ifndef SYS_move_mount
#define SYS_move_mount 429
#endif
#ifndef SYS_fsopen
#define SYS_fsopen 430
#endif
#ifndef SYS_fsconfig
#define SYS_fsconfig 431
#endif
#ifndef SYS_fsmount
#define SYS_fsmount 432
#endif
#ifndef SYS_fspick
#define SYS_fspick 433
#endif
#ifndef SYS_mount_setattr
#define SYS_mount_setattr 442
#endif
#ifndef SYS_acct
#define SYS_acct 163
#endif
#ifndef SYS_quotactl
#define SYS_quotactl 179
#endif
#ifndef SYS_syslog
#define SYS_syslog 103
#endif
#ifndef SYS_uselib
#define SYS_uselib 134
#endif
#ifndef SYS_add_key
#define SYS_add_key 248
#endif
#ifndef SYS_request_key
#define SYS_request_key 249
#endif
#ifndef SYS_keyctl
#define SYS_keyctl 250
#endif
#ifndef SYS_move_pages
#define SYS_move_pages 279
#endif
#ifndef SYS_mbind
#define SYS_mbind 237
#endif
#ifndef SYS_get_mempolicy
#define SYS_get_mempolicy 239
#endif
#ifndef SYS_set_mempolicy
#define SYS_set_mempolicy 238
#endif
#ifndef SYS_migrate_pages
#define SYS_migrate_pages 256
#endif
#ifndef SYS_perf_event_open
#define SYS_perf_event_open 298
#endif
#ifndef SYS_personality
#define SYS_personality 135
#endif
#ifndef SYS_ptrace
#define SYS_ptrace 101
#endif
#ifndef SYS_socket
#define SYS_socket 41
#endif
#ifndef SYS_clone
#define SYS_clone 56
#endif
#ifndef SYS_ioctl
#define SYS_ioctl 16
#endif
#ifndef SYS_statx
#define SYS_statx 332
#endif

#ifndef STATX_TYPE
#define STATX_TYPE 0x00000001U
#endif
#ifndef STATX_INO
#define STATX_INO 0x00000100U
#endif
#ifndef STATX_MNT_ID
#define STATX_MNT_ID 0x00001000U
#endif
#ifndef STATX_MNT_ID_UNIQUE
#define STATX_MNT_ID_UNIQUE 0x00004000U
#endif

#ifndef TIOCSTI
#define TIOCSTI 0x5412
#endif
#ifndef TIOCLINUX
#define TIOCLINUX 0x541C
#endif

#ifndef PER_LINUX
#define PER_LINUX 0x0000
#endif

#ifndef AF_UNSPEC
#define AF_UNSPEC 0
#endif
#ifndef AF_LOCAL
#define AF_LOCAL 1
#endif
#ifndef AF_INET
#define AF_INET 2
#endif
#ifndef AF_INET6
#define AF_INET6 10
#endif
#ifndef AF_NETLINK
#define AF_NETLINK 16
#endif
#ifndef AF_CAN
#define AF_CAN 29
#endif
#ifndef AF_BLUETOOTH
#define AF_BLUETOOTH 31
#endif
#ifndef SOCK_RAW
#define SOCK_RAW 3
#endif

struct seccomp_rule {
	long nr;
	int err;
};

static const struct seccomp_rule blocklist_eperm[] = {
	{SYS_mount, EPERM},	    {SYS_umount, EPERM},
	{SYS_umount2, EPERM},	    {SYS_pivot_root, EPERM},
	{SYS_chroot, EPERM},	    {SYS_unshare, EPERM},
	{SYS_setns, EPERM},	    {SYS_acct, EPERM},
	{SYS_quotactl, EPERM},	    {SYS_syslog, EPERM},
	{SYS_uselib, EPERM},	    {SYS_add_key, EPERM},
	{SYS_request_key, EPERM},   {SYS_keyctl, EPERM},
	{SYS_move_pages, EPERM},    {SYS_mbind, EPERM},
	{SYS_get_mempolicy, EPERM}, {SYS_set_mempolicy, EPERM},
	{SYS_migrate_pages, EPERM}, {SYS_perf_event_open, EPERM},
};
static const size_t n_blocklist_eperm =
	sizeof(blocklist_eperm) / sizeof(blocklist_eperm[0]);

static const struct seccomp_rule blocklist_enosys[] = {
	{SYS_clone3, ENOSYS},	  {SYS_open_tree, ENOSYS},
	{SYS_move_mount, ENOSYS}, {SYS_fsopen, ENOSYS},
	{SYS_fsconfig, ENOSYS},	  {SYS_fsmount, ENOSYS},
	{SYS_fspick, ENOSYS},	  {SYS_mount_setattr, ENOSYS},
};
static const size_t n_blocklist_enosys =
	sizeof(blocklist_enosys) / sizeof(blocklist_enosys[0]);

static bool in_blocklist(long nr, const struct seccomp_rule* list, size_t n,
			 int* err_out) {
	for (size_t i = 0; i < n; i++) {
		if (list[i].nr == nr) {
			if (err_out) *err_out = list[i].err;
			return true;
		}
	}
	return false;
}

static int socket_allowed(int domain, int type) {
	bool allowed = (domain == AF_UNSPEC || domain == AF_LOCAL ||
			domain == AF_INET || domain == AF_INET6 ||
			domain == AF_NETLINK);
	if (!allowed) {
		if (g_allow_can && domain == AF_CAN) allowed = true;
		if (g_allow_bt && domain == AF_BLUETOOTH) allowed = true;
	}
	if (!allowed) {
		errno = EAFNOSUPPORT;
		return -1;
	}
	if ((type & 0xf) == SOCK_RAW && domain != AF_CAN &&
	    domain != AF_BLUETOOTH) {
		errno = EPERM;
		return -1;
	}
	return 0;
}

static long (*real_syscall)(long, ...);
static void init_real_syscall(void);

// FreeBSD's Linuxulator fills stx_mask with 0xfff: it never reports a mount
// id, which libglnx requires to chase paths safely.  Synthesise one from the
// device pair only when the basic inode fields are present and the caller
// asked for a mount id, leaving every other errno and field alone.
static void repair_statx(unsigned int requested, struct statx* st) {
	const unsigned int basic = STATX_TYPE | STATX_INO;
	unsigned int want;

	if (st == NULL) return;
	if ((st->stx_mask & basic) != basic) return;
	if ((st->stx_mask & (STATX_MNT_ID | STATX_MNT_ID_UNIQUE)) != 0)
		return;
	want = requested & (STATX_MNT_ID | STATX_MNT_ID_UNIQUE);
	if (want == 0) return;
	st->stx_mnt_id = ((uint64_t)st->stx_dev_major << 32) |
			 (uint32_t)st->stx_dev_minor;
	if (st->stx_mnt_id == 0) st->stx_mnt_id = st->stx_ino;
	if (st->stx_mnt_id == 0) st->stx_mnt_id = 1;
	st->stx_mask |= want;
}

// Linux reopens an O_PATH descriptor through /proc/self/fd/N, but the
// Linuxulator's procfs refuses that when the descriptor is O_PATH.  Resolve
// the link back to the path only as a fallback after the real open failed.
static bool proc_fd_path(const char* path) {
	const char* p;

	if (strncmp(path, "/proc/self/fd/", 14) == 0) p = path + 14;
	else if (strncmp(path, "/dev/fd/", 8) == 0) p = path + 8;
	else return false;
	if (*p == '\0') return false;
	for (; *p != '\0'; p++)
		if (*p < '0' || *p > '9') return false;
	return true;
}

static int retry_proc_fd(int dirfd, const char* path, int flags, int mode,
			 bool has_mode, bool at) {
	char target[PATH_MAX];
	ssize_t n = readlink(path, target, sizeof(target) - 1);

	if (n <= 0 || (size_t)n >= sizeof(target) - 1) return -1;
	target[n] = '\0';
	if (at) {
		int (*fn)(int, const char*, int, ...) =
			dlsym(RTLD_NEXT, "openat");
		if (fn == NULL) return -1;
		return has_mode ? fn(dirfd, target, flags, mode)
				: fn(dirfd, target, flags);
	}
	int (*fn)(const char*, int, ...) = dlsym(RTLD_NEXT, "open");
	if (fn == NULL) return -1;
	return has_mode ? fn(target, flags, mode) : fn(target, flags);
}

int open(const char* path, int flags, ...) {
	static int (*real_open)(const char*, int, ...);
	int mode = 0, rc, saved;
	bool has_mode = (flags & O_CREAT) != 0;

	if (has_mode) {
		va_list ap;
		va_start(ap, flags);
		mode = va_arg(ap, int);
		va_end(ap);
	}
	if (!real_open) real_open = dlsym(RTLD_NEXT, "open");
	if (!real_open || real_open == open) {
		errno = ENOSYS;
		return -1;
	}
	rc = has_mode ? real_open(path, flags, mode)
		      : real_open(path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(AT_FDCWD, path, flags, mode, has_mode,
				   false);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int open64(const char* path, int flags, ...) {
	static int (*real_open64)(const char*, int, ...);
	int mode = 0, rc, saved;
	bool has_mode = (flags & O_CREAT) != 0;

	if (has_mode) {
		va_list ap;
		va_start(ap, flags);
		mode = va_arg(ap, int);
		va_end(ap);
	}
	if (!real_open64) real_open64 = dlsym(RTLD_NEXT, "open64");
	if (!real_open64 || real_open64 == open64) {
		errno = ENOSYS;
		return -1;
	}
	rc = has_mode ? real_open64(path, flags, mode)
		      : real_open64(path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(AT_FDCWD, path, flags, mode, has_mode,
				   false);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int openat(int dirfd, const char* path, int flags, ...) {
	static int (*real_openat)(int, const char*, int, ...);
	int mode = 0, rc, saved;
	bool has_mode = (flags & O_CREAT) != 0;

	if (has_mode) {
		va_list ap;
		va_start(ap, flags);
		mode = va_arg(ap, int);
		va_end(ap);
	}
	if (!real_openat) real_openat = dlsym(RTLD_NEXT, "openat");
	if (!real_openat || real_openat == openat) {
		errno = ENOSYS;
		return -1;
	}
	rc = has_mode ? real_openat(dirfd, path, flags, mode)
		      : real_openat(dirfd, path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(dirfd, path, flags, mode, has_mode, true);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int openat64(int dirfd, const char* path, int flags, ...) {
	static int (*real_openat64)(int, const char*, int, ...);
	int mode = 0, rc, saved;
	bool has_mode = (flags & O_CREAT) != 0;

	if (has_mode) {
		va_list ap;
		va_start(ap, flags);
		mode = va_arg(ap, int);
		va_end(ap);
	}
	if (!real_openat64) real_openat64 = dlsym(RTLD_NEXT, "openat64");
	if (!real_openat64 || real_openat64 == openat64) {
		errno = ENOSYS;
		return -1;
	}
	rc = has_mode ? real_openat64(dirfd, path, flags, mode)
		      : real_openat64(dirfd, path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(dirfd, path, flags, mode, has_mode, true);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

// Fortified builds call these instead of open/open64/openat/openat64.
int __open_2(const char* path, int flags) {
	static int (*real_open_2)(const char*, int);
	int rc, saved;

	if (!real_open_2) real_open_2 = dlsym(RTLD_NEXT, "__open_2");
	if (!real_open_2 || real_open_2 == __open_2) {
		errno = ENOSYS;
		return -1;
	}
	rc = real_open_2(path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(AT_FDCWD, path, flags, 0, false, false);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int __open64_2(const char* path, int flags) {
	static int (*real_fn)(const char*, int);
	int rc, saved;

	if (!real_fn) real_fn = dlsym(RTLD_NEXT, "__open64_2");
	if (!real_fn || real_fn == __open64_2) {
		errno = ENOSYS;
		return -1;
	}
	rc = real_fn(path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(AT_FDCWD, path, flags, 0, false, false);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int __openat_2(int dirfd, const char* path, int flags) {
	static int (*real_fn)(int, const char*, int);
	int rc, saved;

	if (!real_fn) real_fn = dlsym(RTLD_NEXT, "__openat_2");
	if (!real_fn || real_fn == __openat_2) {
		errno = ENOSYS;
		return -1;
	}
	rc = real_fn(dirfd, path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(dirfd, path, flags, 0, false, true);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

int __openat64_2(int dirfd, const char* path, int flags) {
	static int (*real_fn)(int, const char*, int);
	int rc, saved;

	if (!real_fn) real_fn = dlsym(RTLD_NEXT, "__openat64_2");
	if (!real_fn || real_fn == __openat64_2) {
		errno = ENOSYS;
		return -1;
	}
	rc = real_fn(dirfd, path, flags);
	saved = errno;
	if (rc < 0 && saved == EACCES && proc_fd_path(path)) {
		rc = retry_proc_fd(dirfd, path, flags, 0, false, true);
		if (rc >= 0) return rc;
		errno = saved;
	}
	return rc;
}

static int (*real_statx)(int, const char*, int, unsigned int,
			 struct statx*);

int statx(int dirfd, const char* pathname, int flags, unsigned int mask,
	  struct statx* buf) {
	int rc;

	if (!real_statx) {
		real_statx = dlsym(RTLD_NEXT, "statx");
		if (!real_statx || real_statx == statx) {
			errno = ENOSYS;
			return -1;
		}
	}
	rc = real_statx(dirfd, pathname, flags, mask, buf);
	if (rc == 0) repair_statx(mask, buf);
	return rc;
}

int socket(int domain, int type, int protocol) {
	init_real_syscall();
	if (!real_syscall) {
		errno = ENOSYS;
		return -1;
	}
	if (socket_allowed(domain, type) != 0) return -1;
	return (int)real_syscall(SYS_socket, domain, type, protocol);
}

static void init_real_syscall(void) {
	if (!real_syscall) real_syscall = dlsym(RTLD_NEXT, "syscall");
}

long syscall(long nr, ...) {
	init_real_syscall();
	if (!real_syscall) {
		errno = ENOSYS;
		return -1;
	}

	// On a match return -1 with errno set, without the real syscall.
	int err;
	if (in_blocklist(nr, blocklist_eperm, n_blocklist_eperm, &err) ||
	    in_blocklist(nr, blocklist_enosys, n_blocklist_enosys, &err)) {
		errno = err;
		return -1;
	}

	if (nr == SYS_socket) {
		va_list ap;
		va_start(ap, nr);
		int domain = va_arg(ap, int);
		int type = va_arg(ap, int);
		int protocol = va_arg(ap, int);
		va_end(ap);
		if (socket_allowed(domain, type) != 0) return -1;
		return real_syscall(nr, domain, type, protocol);
	}

	if (nr == SYS_clone) {
		va_list ap;
		va_start(ap, nr);
		unsigned long flags = va_arg(ap, unsigned long);
		void* stack = va_arg(ap, void*);
		int* ptid = va_arg(ap, int*);
		int* ctid = va_arg(ap, int*);
		unsigned long tls = va_arg(ap, unsigned long);
		va_end(ap);
		{
			const int ns_flags = CLONE_NEWNS | CLONE_NEWCGROUP |
					     CLONE_NEWUTS | CLONE_NEWIPC |
					     CLONE_NEWUSER | CLONE_NEWPID |
					     CLONE_NEWNET;
			if (flags & ns_flags) {
				errno = EPERM;
				return -1;
			}
		}
		return real_syscall(nr, flags, stack, ptid, ctid, tls);
	}

	if (nr == SYS_ioctl) {
		va_list ap;
		va_start(ap, nr);
		int fd = va_arg(ap, int);
		unsigned long req = va_arg(ap, unsigned long);
		void* argp = va_arg(ap, void*);
		va_end(ap);
		if (req == TIOCSTI || req == TIOCLINUX) {
			errno = EPERM;
			return -1;
		}
		return real_syscall(nr, fd, req, argp);
	}

	if (nr == SYS_statx) {
		va_list ap;
		va_start(ap, nr);
		int dfd = va_arg(ap, int);
		const char* path = va_arg(ap, const char*);
		int flags = va_arg(ap, int);
		unsigned int mask = va_arg(ap, unsigned int);
		struct statx* buf = va_arg(ap, struct statx*);
		va_end(ap);
		long rc = real_syscall(nr, dfd, path, flags, mask, buf);
		if (rc == 0) repair_statx(mask, buf);
		return rc;
	}

	if (nr == SYS_personality) {
		va_list ap;
		va_start(ap, nr);
		unsigned long persona = va_arg(ap, unsigned long);
		va_end(ap);
		if (g_devel) {
			return real_syscall(nr, persona);
		}
		if (persona != PER_LINUX) {
			errno = EPERM;
			return -1;
		}
		return real_syscall(nr, persona);
	}

	if (nr == SYS_ptrace) {
		if (!g_devel) {
			errno = EPERM;
			return -1;
		}
	}

	va_list ap;
	va_start(ap, nr);
	long a1 = va_arg(ap, long);
	long a2 = va_arg(ap, long);
	long a3 = va_arg(ap, long);
	long a4 = va_arg(ap, long);
	long a5 = va_arg(ap, long);
	long a6 = va_arg(ap, long);
	va_end(ap);
	return real_syscall(nr, a1, a2, a3, a4, a5, a6);
}

int mount(const char* source, const char* target, const char* fstype,
	  unsigned long flags, const void* data) {
	errno = EPERM;
	return -1;
}

int umount(const char* target) {
	errno = EPERM;
	return -1;
}

int umount2(const char* target, int flags) {
	errno = EPERM;
	return -1;
}

int pivot_root(const char* new_root, const char* put_old) {
	errno = EPERM;
	return -1;
}

int chroot(const char* path) {
	errno = EPERM;
	return -1;
}

int unshare(int flags) {
	errno = EPERM;
	return -1;
}

int setns(int fd, int nstype) {
	errno = EPERM;
	return -1;
}

static int (*real_clone)(int (*)(void*), void*, int, void*, ...) = NULL;

int clone(int (*fn)(void*), void* stack, int flags, void* arg, ...) {
	const int ns_flags = CLONE_NEWNS | CLONE_NEWCGROUP | CLONE_NEWUTS |
			     CLONE_NEWIPC | CLONE_NEWUSER | CLONE_NEWPID |
			     CLONE_NEWNET;

	if (flags & ns_flags) {
		errno = EPERM;
		return -1;
	}
	if (!real_clone) real_clone = dlsym(RTLD_NEXT, "clone");
	if (!real_clone || real_clone == clone) {
		errno = ENOSYS;
		return -1;
	}
	va_list ap;
	void* tls;

	va_start(ap, arg);
	tls = va_arg(ap, void*);
	va_end(ap);
	return real_clone(fn, stack, flags, arg, tls);
}

struct clone_args;

int clone3(struct clone_args* args, size_t size) {
	errno = ENOSYS;
	return -1;
}

int add_key(const char* type, const char* desc, const void* payload,
	    size_t plen, int ringid) {
	errno = EPERM;
	return -1;
}

long keyctl(int cmd, ...) {
	errno = EPERM;
	return -1;
}

int request_key(const char* type, const char* desc, const char* callout,
		int ringid) {
	errno = EPERM;
	return -1;
}

int ptrace(int req, ...) {
	if (g_devel) {
		init_real_syscall();
		if (real_syscall) {
			va_list ap;
			va_start(ap, req);
			pid_t pid = va_arg(ap, pid_t);
			void* addr = va_arg(ap, void*);
			void* data = va_arg(ap, void*);
			va_end(ap);
			return real_syscall(SYS_ptrace, req, pid, addr, data);
		}
	}
	errno = EPERM;
	return -1;
}
