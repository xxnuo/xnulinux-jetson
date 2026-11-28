// SPDX-License-Identifier: GPL-2.0-only
/*
 * Minimal LD_PRELOAD shim for pixelflux/Selkies on Jetson AGX Thor (T264 Blackwell).
 *
 * pixelflux 2.2.x checks /etc/nv_tegra_release, /proc/device-tree/compatible,
 * /dev/v4l2-nvenc, and /dev/nvhost-msenc and unconditionally selects the legacy
 * Tegra V4L2 encoder (libv4l2_nvvideocodec.so), which fails on Thor R39.2 with
 * NvVideoEncodeCreate failed -> QBUF output EINVAL (os error 22).
 *
 * Thor has a PCIe Blackwell GPU (/dev/dri/renderD129) with full libnvidia-encode.so.1
 * NVENC API 13.0 (2 engines, hardware 4:4:4 YUV444, and zero-copy DRI3 DMABUF capture).
 * Hiding the legacy Tegra probe paths ONLY for the selkies process lets pixelflux
 * select its native NVENC + DRI3 zero-copy backend cleanly.
 */
#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

static int is_tegra_probe_path(const char *path)
{
	if (!path)
		return 0;
	return strcmp(path, "/etc/nv_tegra_release") == 0 ||
	       strcmp(path, "/proc/device-tree/compatible") == 0 ||
	       strcmp(path, "/dev/v4l2-nvenc") == 0 ||
	       strcmp(path, "/dev/nvhost-msenc") == 0;
}

int statx(int dirfd, const char *pathname, int flags, unsigned int mask, struct statx *statxbuf)
{
	static int (*real_fn)(int, const char *, int, unsigned int, struct statx *);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "statx");
	if (is_tegra_probe_path(pathname)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(dirfd, pathname, flags, mask, statxbuf);
}

int stat(const char *path, struct stat *buf)
{
	static int (*real_fn)(const char *, struct stat *);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "stat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(path, buf);
}

int lstat(const char *path, struct stat *buf)
{
	static int (*real_fn)(const char *, struct stat *);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "lstat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(path, buf);
}

int __xstat(int ver, const char *path, struct stat *buf)
{
	static int (*real_fn)(int, const char *, struct stat *);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "__xstat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(ver, path, buf);
}

int __lxstat(int ver, const char *path, struct stat *buf)
{
	static int (*real_fn)(int, const char *, struct stat *);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "__lxstat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(ver, path, buf);
}

int access(const char *path, int mode)
{
	static int (*real_fn)(const char *, int);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "access");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(path, mode);
}

int faccessat(int dirfd, const char *path, int mode, int flags)
{
	static int (*real_fn)(int, const char *, int, int);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "faccessat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	return real_fn(dirfd, path, mode, flags);
}

int open(const char *path, int flags, ...)
{
	static int (*real_fn)(const char *, int, ...);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "open");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	if (flags & (O_CREAT | O_TMPFILE)) {
		va_list ap;
		va_start(ap, flags);
		mode_t mode = (mode_t)va_arg(ap, int);
		va_end(ap);
		return real_fn(path, flags, mode);
	}
	return real_fn(path, flags);
}

int open64(const char *path, int flags, ...)
{
	static int (*real_fn)(const char *, int, ...);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "open64");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	if (flags & (O_CREAT | O_TMPFILE)) {
		va_list ap;
		va_start(ap, flags);
		mode_t mode = (mode_t)va_arg(ap, int);
		va_end(ap);
		return real_fn(path, flags, mode);
	}
	return real_fn(path, flags);
}

int openat(int dirfd, const char *path, int flags, ...)
{
	static int (*real_fn)(int, const char *, int, ...);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "openat");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	if (flags & (O_CREAT | O_TMPFILE)) {
		va_list ap;
		va_start(ap, flags);
		mode_t mode = (mode_t)va_arg(ap, int);
		va_end(ap);
		return real_fn(dirfd, path, flags, mode);
	}
	return real_fn(dirfd, path, flags);
}

int openat64(int dirfd, const char *path, int flags, ...)
{
	static int (*real_fn)(int, const char *, int, ...);
	if (!real_fn)
		real_fn = dlsym(RTLD_NEXT, "openat64");
	if (is_tegra_probe_path(path)) {
		errno = ENOENT;
		return -1;
	}
	if (flags & (O_CREAT | O_TMPFILE)) {
		va_list ap;
		va_start(ap, flags);
		mode_t mode = (mode_t)va_arg(ap, int);
		va_end(ap);
		return real_fn(dirfd, path, flags, mode);
	}
	return real_fn(dirfd, path, flags);
}
