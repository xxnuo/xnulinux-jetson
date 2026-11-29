// SPDX-License-Identifier: GPL-2.0-only
/*
 * Standalone probe verifying host DMA-BUF export (libvirglrenderer) + GBM DMA-BUF allocation
 * + EGL DMA-BUF import (EGL_EXT_image_dma_buf_import) readiness without requiring -dev headers.
 *
 * Build:
 *   cc -O2 -Wall -Wextra -o dmabuf-scanout-probe dmabuf-scanout-probe.c -ldl
 */
#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

typedef int32_t EGLint;
typedef unsigned int EGLBoolean;
typedef unsigned int EGLenum;
typedef void *EGLDisplay;
typedef void *EGLContext;
typedef void *EGLImageKHR;
typedef void *EGLClientBuffer;
typedef void *EGLNativeDisplayType;
typedef intptr_t EGLAttrib;

#define EGL_NO_DISPLAY       ((EGLDisplay)0)
#define EGL_NO_CONTEXT       ((EGLContext)0)
#define EGL_NO_IMAGE_KHR     ((EGLImageKHR)0)
#define EGL_EXTENSIONS       0x3055
#define EGL_NONE             0x3038
#define EGL_WIDTH            0x3057
#define EGL_HEIGHT           0x3056
#define EGL_PLATFORM_GBM_KHR     0x31D7
#define EGL_PLATFORM_DEVICE_EXT  0x313F
#define EGL_PLATFORM_SURFACELESS_MESA 0x31DD
#define EGL_LINUX_DMA_BUF_EXT          0x3270
#define EGL_LINUX_DRM_FOURCC_EXT       0x3271
#define EGL_DMA_BUF_PLANE0_FD_EXT      0x3272
#define EGL_DMA_BUF_PLANE0_OFFSET_EXT  0x3273
#define EGL_DMA_BUF_PLANE0_PITCH_EXT   0x3274

#define fourcc_code(a, b, c, d) \
	((uint32_t)(a) | ((uint32_t)(b) << 8) | ((uint32_t)(c) << 16) | ((uint32_t)(d) << 24))
#define GBM_FORMAT_XRGB8888 fourcc_code('X', 'R', '2', '4')
#define GBM_FORMAT_ARGB8888 fourcc_code('A', 'R', '2', '4')
#define GBM_BO_USE_RENDERING (1u << 2)
#define GBM_BO_USE_LINEAR    (1u << 4)

struct gbm_device;
struct gbm_bo;

static void *dlopen_any(const char *const *names)
{
	for (int i = 0; names[i]; i++) {
		void *h = dlopen(names[i], RTLD_NOW | RTLD_LOCAL);
		if (h)
			return h;
	}
	return NULL;
}

static int has_ext(const char *exts, const char *name)
{
	size_t nlen;
	const char *p;

	if (!exts || !name)
		return 0;
	nlen = strlen(name);
	for (p = exts; (p = strstr(p, name)) != NULL; p += nlen) {
		int start_ok = (p == exts || p[-1] == ' ');
		int end_ok = (p[nlen] == '\0' || p[nlen] == ' ');
		if (start_ok && end_ok)
			return 1;
	}
	return 0;
}

int main(int argc, char **argv)
{
	const char *node = (argc > 1 && argv[1][0]) ? argv[1] : "/dev/dri/renderD128";
	const char *virgl_libs[] = { "libvirglrenderer.so.1", "libvirglrenderer.so", NULL };
	const char *gbm_libs[] = { "libgbm.so.1", "libgbm.so", NULL };
	const char *egl_libs[] = { "libEGL.so.1", "libEGL.so", NULL };

	void *h_virgl = NULL, *h_gbm = NULL, *h_egl = NULL;
	int drm_fd = -1, dmabuf_fd = -1;
	struct gbm_device *gbm = NULL;
	struct gbm_bo *bo = NULL;
	EGLDisplay dpy = EGL_NO_DISPLAY;
	EGLImageKHR img = EGL_NO_IMAGE_KHR;

	int virgl_export_blob = 0;
	int egl_dmabuf_import = 0;
	int egl_dmabuf_modifiers = 0;
	int egl_image_ok = 0;

	h_virgl = dlopen_any(virgl_libs);
	if (h_virgl && dlsym(h_virgl, "virgl_renderer_resource_export_blob"))
		virgl_export_blob = 1;

	h_gbm = dlopen_any(gbm_libs);
	h_egl = dlopen_any(egl_libs);
	if (!h_gbm || !h_egl) {
		fprintf(stderr, "dmabuf-scanout-probe: missing %s\n", !h_gbm ? "libgbm.so.1" : "libEGL.so.1");
		goto out;
	}

	struct gbm_device *(*p_gbm_create_device)(int) = dlsym(h_gbm, "gbm_create_device");
	void (*p_gbm_device_destroy)(struct gbm_device *) = dlsym(h_gbm, "gbm_device_destroy");
	struct gbm_bo *(*p_gbm_bo_create)(struct gbm_device *, uint32_t, uint32_t, uint32_t, uint32_t) =
		dlsym(h_gbm, "gbm_bo_create");
	void (*p_gbm_bo_destroy)(struct gbm_bo *) = dlsym(h_gbm, "gbm_bo_destroy");
	int (*p_gbm_bo_get_fd)(struct gbm_bo *) = dlsym(h_gbm, "gbm_bo_get_fd");
	uint32_t (*p_gbm_bo_get_stride)(struct gbm_bo *) = dlsym(h_gbm, "gbm_bo_get_stride");
	uint32_t (*p_gbm_bo_get_offset)(struct gbm_bo *, int) = dlsym(h_gbm, "gbm_bo_get_offset");
	uint32_t (*p_gbm_bo_get_format)(struct gbm_bo *) = dlsym(h_gbm, "gbm_bo_get_format");

	EGLDisplay (*p_eglGetPlatformDisplay)(EGLenum, void *, const EGLAttrib *) =
		dlsym(h_egl, "eglGetPlatformDisplay");
	EGLDisplay (*p_eglGetDisplay)(EGLNativeDisplayType) = dlsym(h_egl, "eglGetDisplay");
	EGLBoolean (*p_eglInitialize)(EGLDisplay, EGLint *, EGLint *) = dlsym(h_egl, "eglInitialize");
	EGLBoolean (*p_eglTerminate)(EGLDisplay) = dlsym(h_egl, "eglTerminate");
	const char *(*p_eglQueryString)(EGLDisplay, EGLint) = dlsym(h_egl, "eglQueryString");
	void *(*p_eglGetProcAddress)(const char *) = dlsym(h_egl, "eglGetProcAddress");

	if (!p_gbm_create_device || !p_gbm_device_destroy || !p_gbm_bo_create || !p_gbm_bo_destroy ||
	    !p_gbm_bo_get_fd || !p_gbm_bo_get_stride || !p_eglInitialize || !p_eglTerminate ||
	    !p_eglQueryString || !p_eglGetProcAddress) {
		fprintf(stderr, "dmabuf-scanout-probe: required GBM/EGL symbols missing\n");
		goto out;
	}

	const char *default_nodes[] = {
		"/dev/dri/renderD129", "/dev/dri/renderD128", "/dev/dri/renderD130",
		"/dev/dri/card1", "/dev/dri/card2", "/dev/dri/card0", NULL
	};
	const char *single_node[] = { NULL, NULL };
	const char *const *nodes = (argc > 1 && argv[1][0]) ? (single_node[0] = argv[1], single_node) : default_nodes;
	uint32_t chosen_fmt = GBM_FORMAT_ARGB8888;

	for (int n = 0; nodes[n]; n++) {
		int fd = open(nodes[n], O_RDWR | O_CLOEXEC);
		if (fd < 0)
			continue;
		struct gbm_device *g = p_gbm_create_device(fd);
		if (!g) {
			close(fd);
			continue;
		}
		static const struct {
			uint32_t fmt;
			uint32_t flags;
		} attempts[] = {
			{ GBM_FORMAT_ARGB8888, GBM_BO_USE_RENDERING },
			{ GBM_FORMAT_ARGB8888, GBM_BO_USE_LINEAR },
			{ GBM_FORMAT_XRGB8888, GBM_BO_USE_RENDERING },
			{ GBM_FORMAT_XRGB8888, GBM_BO_USE_LINEAR },
			{ GBM_FORMAT_XRGB8888, 0 },
		};
		struct gbm_bo *cand = NULL;
		uint32_t cfmt = GBM_FORMAT_ARGB8888;
		for (size_t i = 0; i < sizeof(attempts) / sizeof(attempts[0]); i++) {
			cand = p_gbm_bo_create(g, 1280, 720, attempts[i].fmt, attempts[i].flags);
			if (cand) {
				cfmt = attempts[i].fmt;
				break;
			}
		}
		if (cand) {
			drm_fd = fd;
			gbm = g;
			bo = cand;
			chosen_fmt = cfmt;
			node = nodes[n];
			break;
		}
		if (!gbm) {
			drm_fd = fd;
			gbm = g;
			node = nodes[n];
		} else {
			p_gbm_device_destroy(g);
			close(fd);
		}
	}

	EGLDisplay (*p_eglGetPlatformDisplayEXT)(EGLenum, void *, const EGLint *) =
		(EGLDisplay (*)(EGLenum, void *, const EGLint *))p_eglGetProcAddress("eglGetPlatformDisplayEXT");
	EGLBoolean (*p_eglQueryDevicesEXT)(EGLint, void **, EGLint *) =
		(EGLBoolean (*)(EGLint, void **, EGLint *))p_eglGetProcAddress("eglQueryDevicesEXT");

	if (gbm) {
		if (p_eglGetPlatformDisplay)
			dpy = p_eglGetPlatformDisplay(EGL_PLATFORM_GBM_KHR, gbm, NULL);
		else if (p_eglGetPlatformDisplayEXT)
			dpy = p_eglGetPlatformDisplayEXT(EGL_PLATFORM_GBM_KHR, gbm, NULL);
	}
	if (dpy == EGL_NO_DISPLAY && p_eglQueryDevicesEXT && (p_eglGetPlatformDisplay || p_eglGetPlatformDisplayEXT)) {
		void *devs[8] = { 0 };
		EGLint ndev = 0;
		if (p_eglQueryDevicesEXT(8, devs, &ndev) && ndev > 0) {
			dpy = p_eglGetPlatformDisplay
				? p_eglGetPlatformDisplay(EGL_PLATFORM_DEVICE_EXT, devs[0], NULL)
				: p_eglGetPlatformDisplayEXT(EGL_PLATFORM_DEVICE_EXT, devs[0], NULL);
		}
	}
	if (dpy == EGL_NO_DISPLAY && p_eglGetDisplay)
		dpy = p_eglGetDisplay((EGLNativeDisplayType)0);

	if (dpy != EGL_NO_DISPLAY) {
		EGLint maj = 0, min = 0;
		if (!p_eglInitialize(dpy, &maj, &min)) {
			dpy = EGL_NO_DISPLAY;
		} else {
			const char *exts = p_eglQueryString(dpy, EGL_EXTENSIONS);
			egl_dmabuf_import = has_ext(exts, "EGL_EXT_image_dma_buf_import");
			egl_dmabuf_modifiers = has_ext(exts, "EGL_EXT_image_dma_buf_import_modifiers");
		}
	}

	if (!bo) {
		fprintf(stderr, "dmabuf-scanout-probe: no gbm_bo_create allocation on %s\n", node);
		goto out;
	}

	dmabuf_fd = p_gbm_bo_get_fd(bo);
	if (dmabuf_fd < 0) {
		fprintf(stderr, "dmabuf-scanout-probe: gbm_bo_get_fd failed\n");
		goto out;
	}
	uint32_t stride = p_gbm_bo_get_stride(bo);
	uint32_t offset = p_gbm_bo_get_offset ? p_gbm_bo_get_offset(bo, 0) : 0;
	uint32_t fourcc = p_gbm_bo_get_format ? p_gbm_bo_get_format(bo) : chosen_fmt;
	if (dpy == EGL_NO_DISPLAY) {
		fprintf(stderr, "dmabuf-scanout-probe: eglGetPlatformDisplay failed\n");
		goto out;
	}

	EGLImageKHR (*p_eglCreateImageKHR)(EGLDisplay, EGLContext, EGLenum, EGLClientBuffer, const EGLint *) =
		(EGLImageKHR (*)(EGLDisplay, EGLContext, EGLenum, EGLClientBuffer, const EGLint *))
		p_eglGetProcAddress("eglCreateImageKHR");
	EGLBoolean (*p_eglDestroyImageKHR)(EGLDisplay, EGLImageKHR) =
		(EGLBoolean (*)(EGLDisplay, EGLImageKHR))p_eglGetProcAddress("eglDestroyImageKHR");

	if (!p_eglCreateImageKHR)
		p_eglCreateImageKHR = dlsym(h_egl, "eglCreateImageKHR");
	if (!p_eglDestroyImageKHR)
		p_eglDestroyImageKHR = dlsym(h_egl, "eglDestroyImageKHR");

	if (egl_dmabuf_import && p_eglCreateImageKHR && p_eglDestroyImageKHR) {
		EGLint attrs[] = {
			EGL_WIDTH, 1280,
			EGL_HEIGHT, 720,
			EGL_LINUX_DRM_FOURCC_EXT, (EGLint)fourcc,
			EGL_DMA_BUF_PLANE0_FD_EXT, dmabuf_fd,
			EGL_DMA_BUF_PLANE0_OFFSET_EXT, (EGLint)offset,
			EGL_DMA_BUF_PLANE0_PITCH_EXT, (EGLint)stride,
			EGL_NONE,
		};
		img = p_eglCreateImageKHR(dpy, EGL_NO_CONTEXT, EGL_LINUX_DMA_BUF_EXT, NULL, attrs);
		if (img != EGL_NO_IMAGE_KHR) {
			egl_image_ok = 1;
			p_eglDestroyImageKHR(dpy, img);
		}
	}

out:
	if (dpy != EGL_NO_DISPLAY) {
		void (*p_eglTerminate_fn)(EGLDisplay) = dlsym(h_egl, "eglTerminate");
		if (p_eglTerminate_fn)
			p_eglTerminate_fn(dpy);
	}
	if (dmabuf_fd >= 0) {
		close(dmabuf_fd);
	}
	if (bo && h_gbm) {
		void (*p_destroy)(struct gbm_bo *) = dlsym(h_gbm, "gbm_bo_destroy");
		if (p_destroy)
			p_destroy(bo);
	}
	if (gbm && h_gbm) {
		void (*p_destroy_dev)(struct gbm_device *) = dlsym(h_gbm, "gbm_device_destroy");
		if (p_destroy_dev)
			p_destroy_dev(gbm);
	}
	if (drm_fd >= 0)
		close(drm_fd);
	if (h_egl)
		dlclose(h_egl);
	if (h_gbm)
		dlclose(h_gbm);
	if (h_virgl)
		dlclose(h_virgl);

	int full_pass = virgl_export_blob && egl_dmabuf_import && (dmabuf_fd >= 0) && egl_image_ok;
	printf("DMABUF_PROBE=%s node=%s virgl_export_blob=%s egl_dmabuf_import=%s egl_dmabuf_modifiers=%s gbm_dmabuf_fd=%d egl_image_import=%s\n",
	       full_pass ? "PASS" : "PARTIAL",
	       node,
	       virgl_export_blob ? "yes" : "no",
	       egl_dmabuf_import ? "yes" : "no",
	       egl_dmabuf_modifiers ? "yes" : "no",
	       dmabuf_fd,
	       egl_image_ok ? "ok" : "err");
	return full_pass ? 0 : 1;
}
