// SPDX-License-Identifier: GPL-2.0-only
/*
 * Zero-dependency HTTP + RFC 6455 WebSocket remote desktop streamer and
 * embedded HTML5 viewer for hosted macOS (Orin / Thor / x86_64).
 *
 * Framebuffer:
 *   Prefers /dev/xnu-fb (XNU_FB_GET_INFO ioctl + zero-copy mmap) and falls back
 *   seamlessly to --fb PATH ($FB_DUMP or /dev/shm/xnu-fb.raw).
 * Input:
 *   Writes 8-byte evdev records {type, code, value} to --input PATH ($INPUT_IN
 *   or /var/tmp/xnu-input) compatible with kexts/XnuInput/XnuInput.cpp.
 * Encoding:
 *   Scans tiles at target FPS with fast memcmp (0% idle CPU, 0 bandwidth).
 *   Encodes only coalesced dirty rectangles via dlopen("libturbojpeg.so.0")
 *   (tjCompress2 BGRX) or falls back to dlopen("libz.so.1") deflate RGBA / raw
 *   RGBA if libturbojpeg is unavailable. Probes libjpeg.so.8, NVENC
 *   (libnvidia-encode.so.1), and gst-launch-1.0 for capability reporting.
 *   Note: Jetson Orin/Thor hardware encode uses V4L2/NvVideoEncoder rather than
 *   desktop libnvidia-encode.so.1, and WebRTC/MSE H.264 adds container/keyframe
 *   buffering latency, so dirty-tile delta streaming is used for <1-frame
 *   interactive latency without external runtime dependencies.
 *
 * Build:
 *   cc -O2 -Wall -Wextra -o xnu-stream-server xnu-stream-server.c -pthread -ldl
 */
#define _POSIX_C_SOURCE 200809L

#include <arpa/inet.h>
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/ioctl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

/* ---- Framebuffer ioctl & evdev ABI ---- */

struct xnu_fb_info {
	uint32_t width;
	uint32_t height;
	uint32_t stride;
	uint32_t flags;
	uint64_t size;
	uint64_t seq;
};
_Static_assert(sizeof(struct xnu_fb_info) == 32, "xnu_fb_info must be 32 bytes");

#define XNU_FB_DEV_DEFAULT     "/dev/xnu-fb"
#define XNU_FB_GET_INFO        _IOR('F', 1, struct xnu_fb_info)
#define XNU_FB_FLAG_DOUBLE_BUF (1u << 1)
#define XNU_FB_CTRL_MAGIC      0x58464232u

struct xnu_fb_ctrl {
	uint32_t magic;
	uint32_t version;
	uint64_t buf_stride;
	uint64_t seq;
	uint32_t active_buf;
	uint32_t dirty_y0;
	uint32_t dirty_y1;
	uint32_t reserved[7];
};

#define EV_SYN     0u
#define EV_KEY     1u
#define EV_REL     2u
#define EV_ABS     3u
#define SYN_REPORT 0u
#define ABS_X      0u
#define ABS_Y      1u
#define REL_HWHEEL 6u
#define REL_WHEEL  8u
#define BTN_LEFT   0x110u
#define BTN_RIGHT  0x111u
#define BTN_MIDDLE 0x112u
#define BTN_SIDE   0x113u
#define BTN_EXTRA  0x114u

struct xnu_ev {
	uint16_t type;
	uint16_t code;
	int32_t value;
};
_Static_assert(sizeof(struct xnu_ev) == 8, "xnu_ev must be 8 bytes");

/* ---- Protocol & limits ---- */

#define MAX_CLIENTS       16
#define DEFAULT_PORT      8080
#define DEFAULT_FPS       60
#define DEFAULT_QUALITY   80
#define DEFAULT_TILE      64
#define MAX_HTTP_REQ      65536
#define MAX_WS_IN_FRAME   (1024 * 1024)

#define MSG_VIDEO_FRAME   1u
#define CODEC_JPEG        1u
#define CODEC_ZLIB_RGBA   2u
#define CODEC_RAW_RGBA    3u

/* libturbojpeg ABI constants (turbojpeg.h) */
#define TJPF_BGRX         3
#define TJSAMP_444        0
#define TJSAMP_420        2
#define TJFLAG_FASTDCT    2048

/* zlib ABI constants (zlib.h) */
#define Z_OK              0

enum codec_mode {
	CODEC_MODE_AUTO = 0,
	CODEC_MODE_JPEG,
	CODEC_MODE_ZLIB,
	CODEC_MODE_RAW,
};

/* ---- Global state ---- */

static volatile sig_atomic_t g_stop = 0;

static void on_sig(int sig)
{
	(void)sig;
	g_stop = 1;
}

static uint64_t now_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

/* ---- SHA-1 & Base64 for RFC 6455 ---- */

static inline uint32_t rol32(uint32_t v, unsigned n)
{
	return (v << n) | (v >> (32u - n));
}

static void sha1_digest(const uint8_t *data, size_t len, uint8_t out[20])
{
	uint32_t h0 = 0x67452301u, h1 = 0xEFCDAB89u, h2 = 0x98BADCFEu;
	uint32_t h3 = 0x10325476u, h4 = 0xC3D2E1F0u;
	size_t padded_len = ((len + 8u) / 64u + 1u) * 64u;
	uint8_t stack_buf[256];
	uint8_t *buf = padded_len <= sizeof(stack_buf) ? stack_buf : calloc(1, padded_len);
	if (!buf)
		return;
	if (buf == stack_buf)
		memset(buf, 0, padded_len);
	memcpy(buf, data, len);
	buf[len] = 0x80u;
	uint64_t bit_len = (uint64_t)len * 8ULL;
	for (int i = 0; i < 8; i++)
		buf[padded_len - 1u - (size_t)i] = (uint8_t)(bit_len >> (i * 8));

	for (size_t off = 0; off < padded_len; off += 64u) {
		uint32_t w[80];
		for (int i = 0; i < 16; i++) {
			const uint8_t *p = buf + off + (size_t)i * 4u;
			w[i] = ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
			       ((uint32_t)p[2] << 8) | (uint32_t)p[3];
		}
		for (int i = 16; i < 80; i++)
			w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1);

		uint32_t a = h0, b = h1, c = h2, d = h3, e = h4;
		for (int i = 0; i < 80; i++) {
			uint32_t f, k;
			if (i < 20) {
				f = (b & c) | ((~b) & d);
				k = 0x5A827999u;
			} else if (i < 40) {
				f = b ^ c ^ d;
				k = 0x6ED9EBA1u;
			} else if (i < 60) {
				f = (b & c) | (b & d) | (c & d);
				k = 0x8F1BBCDCu;
			} else {
				f = b ^ c ^ d;
				k = 0xCA62C1D6u;
			}
			uint32_t tmp = rol32(a, 5) + f + e + k + w[i];
			e = d;
			d = c;
			c = rol32(b, 30);
			b = a;
			a = tmp;
		}
		h0 += a; h1 += b; h2 += c; h3 += d; h4 += e;
	}

	uint32_t hs[5] = { h0, h1, h2, h3, h4 };
	for (int i = 0; i < 5; i++) {
		out[i * 4 + 0] = (uint8_t)(hs[i] >> 24);
		out[i * 4 + 1] = (uint8_t)(hs[i] >> 16);
		out[i * 4 + 2] = (uint8_t)(hs[i] >> 8);
		out[i * 4 + 3] = (uint8_t)(hs[i]);
	}
	if (buf != stack_buf)
		free(buf);
}

static size_t base64_encode(const uint8_t *in, size_t len, char *out)
{
	static const char tbl[] = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
	size_t i = 0, j = 0;
	while (i < len) {
		uint32_t a = i < len ? in[i++] : 0;
		uint32_t b = i < len ? in[i++] : 0;
		uint32_t c = i < len ? in[i++] : 0;
		uint32_t t = (a << 16) | (b << 8) | c;
		size_t rem = len - (i - 3);
		if (i > len)
			rem = len % 3;
		(void)rem;
		out[j++] = tbl[(t >> 18) & 0x3Fu];
		out[j++] = tbl[(t >> 12) & 0x3Fu];
		out[j++] = tbl[(t >> 6) & 0x3Fu];
		out[j++] = tbl[t & 0x3Fu];
	}
	size_t mod = len % 3u;
	if (mod == 1u) {
		out[j - 1] = '=';
		out[j - 2] = '=';
	} else if (mod == 2u) {
		out[j - 1] = '=';
	}
	out[j] = '\0';
	return j;
}

/* ---- Optional dynamic libraries & hardware probe ---- */

struct tj_api {
	void *lib;
	void *handle;
	void *(*init_compress)(void);
	int (*compress2)(void *handle, const unsigned char *src, int w, int pitch, int h,
			 int pf, unsigned char **jpeg_buf, unsigned long *jpeg_size,
			 int subsamp, int quality, int flags);
	int (*destroy)(void *handle);
	void (*free_buf)(unsigned char *buf);
	char *(*get_err)(void);
};

struct zlib_api {
	void *lib;
	int (*compress2)(unsigned char *dst, unsigned long *dst_len,
			 const unsigned char *src, unsigned long src_len, int level);
	unsigned long (*compress_bound)(unsigned long src_len);
};

struct caps {
	struct tj_api tj;
	struct zlib_api z;
	int has_turbojpeg;
	int has_libjpeg8;
	int has_zlib;
	int has_nvenc;
	int has_gst;
	uint8_t active_codec;
};

static int find_in_path(const char *exe)
{
	const char *path = getenv("PATH");
	if (!path)
		return 0;
	char *copy = strdup(path);
	if (!copy)
		return 0;
	int found = 0;
	char *save = NULL;
	for (char *dir = strtok_r(copy, ":", &save); dir; dir = strtok_r(NULL, ":", &save)) {
		char full[512];
		int n = snprintf(full, sizeof(full), "%s/%s", dir, exe);
		if (n > 0 && (size_t)n < sizeof(full) && access(full, X_OK) == 0) {
			found = 1;
			break;
		}
	}
	free(copy);
	return found;
}

static void caps_init(struct caps *c, enum codec_mode mode)
{
	memset(c, 0, sizeof(*c));

	/* 1. Try libturbojpeg.so.0 (preferred fast NEON/SIMD JPEG encoder) */
	c->tj.lib = dlopen("libturbojpeg.so.0", RTLD_NOW | RTLD_LOCAL);
	if (!c->tj.lib)
		c->tj.lib = dlopen("libturbojpeg.so", RTLD_NOW | RTLD_LOCAL);
	if (c->tj.lib) {
		*(void **)(&c->tj.init_compress) = dlsym(c->tj.lib, "tjInitCompress");
		*(void **)(&c->tj.compress2) = dlsym(c->tj.lib, "tjCompress2");
		*(void **)(&c->tj.destroy) = dlsym(c->tj.lib, "tjDestroy");
		*(void **)(&c->tj.free_buf) = dlsym(c->tj.lib, "tjFree");
		*(void **)(&c->tj.get_err) = dlsym(c->tj.lib, "tjGetErrorStr");
		if (c->tj.init_compress && c->tj.compress2 && c->tj.destroy && c->tj.free_buf) {
			c->tj.handle = c->tj.init_compress();
			if (c->tj.handle)
				c->has_turbojpeg = 1;
		}
		if (!c->has_turbojpeg) {
			dlclose(c->tj.lib);
			c->tj.lib = NULL;
		}
	}

	/* 2. Probe libjpeg.so.8 presence (reported in capabilities) */
	void *lj = dlopen("libjpeg.so.8", RTLD_LAZY | RTLD_LOCAL);
	if (lj) {
		if (dlsym(lj, "jpeg_CreateCompress"))
			c->has_libjpeg8 = 1;
		dlclose(lj);
	}

	/* 3. Try libz.so.1 for deflate RGBA rect fallback */
	c->z.lib = dlopen("libz.so.1", RTLD_NOW | RTLD_LOCAL);
	if (!c->z.lib)
		c->z.lib = dlopen("libz.so", RTLD_NOW | RTLD_LOCAL);
	if (c->z.lib) {
		*(void **)(&c->z.compress2) = dlsym(c->z.lib, "compress2");
		*(void **)(&c->z.compress_bound) = dlsym(c->z.lib, "compressBound");
		if (c->z.compress2 && c->z.compress_bound) {
			c->has_zlib = 1;
		} else {
			dlclose(c->z.lib);
			c->z.lib = NULL;
		}
	}

	/* 4. Optional NVENC / GStreamer H.264 probe */
	void *nv = dlopen("libnvidia-encode.so.1", RTLD_LAZY | RTLD_LOCAL);
	if (nv) {
		if (dlsym(nv, "NvEncodeAPICreateInstance"))
			c->has_nvenc = 1;
		dlclose(nv);
	}
	c->has_gst = find_in_path("gst-launch-1.0");

	/* Select active codec */
	if (mode == CODEC_MODE_JPEG) {
		if (c->has_turbojpeg)
			c->active_codec = CODEC_JPEG;
		else if (c->has_zlib)
			c->active_codec = CODEC_ZLIB_RGBA;
		else
			c->active_codec = CODEC_RAW_RGBA;
	} else if (mode == CODEC_MODE_ZLIB) {
		c->active_codec = c->has_zlib ? CODEC_ZLIB_RGBA : CODEC_RAW_RGBA;
	} else if (mode == CODEC_MODE_RAW) {
		c->active_codec = CODEC_RAW_RGBA;
	} else {
		if (c->has_turbojpeg)
			c->active_codec = CODEC_JPEG;
		else if (c->has_zlib)
			c->active_codec = CODEC_ZLIB_RGBA;
		else
			c->active_codec = CODEC_RAW_RGBA;
	}
}

static void caps_destroy(struct caps *c)
{
	if (c->tj.handle && c->tj.destroy)
		c->tj.destroy(c->tj.handle);
	if (c->tj.lib)
		dlclose(c->tj.lib);
	if (c->z.lib)
		dlclose(c->z.lib);
}

static const char *codec_name(uint8_t codec)
{
	switch (codec) {
	case CODEC_JPEG:      return "jpeg";
	case CODEC_ZLIB_RGBA: return "zlib";
	default:              return "raw";
	}
}

/* ---- Input forwarding (8-byte struct xnu_ev) ---- */

struct input_sink {
	const char *path;
	int fd;
	pthread_mutex_t lock;
};

static int open_input_path(const char *path)
{
	int flags = O_WRONLY | O_APPEND | O_CLOEXEC;
	if (strncmp(path, "/dev/", 5) != 0)
		flags |= O_CREAT;
	int fd = open(path, flags, 0666);
	if (fd < 0 && errno == ENOENT && strncmp(path, "/dev/", 5) == 0) {
		/* /dev/xnu-input may not exist yet */
		return -1;
	}
	return fd;
}

static void input_init(struct input_sink *in, const char *path)
{
	in->path = path;
	pthread_mutex_init(&in->lock, NULL);
	in->fd = open_input_path(path);
	if (in->fd < 0)
		fprintf(stderr, "warning: cannot open input %s yet (%s); will retry on events\n",
			path, strerror(errno));
}

static void input_write_locked(struct input_sink *in, const struct xnu_ev *evs, size_t count)
{
	if (!count)
		return;
	if (in->fd < 0) {
		in->fd = open_input_path(in->path);
		if (in->fd < 0)
			return;
	}
	const uint8_t *p = (const uint8_t *)evs;
	size_t rem = count * sizeof(*evs);
	while (rem > 0) {
		ssize_t n = write(in->fd, p, rem);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			close(in->fd);
			in->fd = -1;
			break;
		}
		p += (size_t)n;
		rem -= (size_t)n;
	}
}

static void input_write(struct input_sink *in, const struct xnu_ev *evs, size_t count)
{
	pthread_mutex_lock(&in->lock);
	input_write_locked(in, evs, count);
	pthread_mutex_unlock(&in->lock);
}

/* Type ASCII text via US layout evdev events (matches tools/hosted/xnu-input.py). */
static int ascii_to_linux_key(unsigned char ch, uint16_t *code_out, int *shift_out)
{
	static const uint8_t lower_alpha[26] = {
		30, 48, 46, 32, 18, 33, 34, 35, 23, 36, 37, 38, 50,
		49, 24, 25, 16, 19, 31, 20, 22, 47, 17, 45, 21, 44
	};
	static const uint8_t digits[10] = { 11, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
	static const char *const shifted_digits = ")!@#$%^&*(";

	*shift_out = 0;
	if (ch >= 'a' && ch <= 'z') {
		*code_out = lower_alpha[ch - 'a'];
		return 1;
	}
	if (ch >= 'A' && ch <= 'Z') {
		*code_out = lower_alpha[ch - 'A'];
		*shift_out = 1;
		return 1;
	}
	if (ch >= '0' && ch <= '9') {
		*code_out = digits[ch - '0'];
		return 1;
	}
	for (int d = 0; d < 10; d++) {
		if ((char)ch == shifted_digits[d]) {
			*code_out = digits[d];
			*shift_out = 1;
			return 1;
		}
	}
	switch (ch) {
	case ' ':  *code_out = 57; return 1;
	case '\n': case '\r': *code_out = 28; return 1;
	case '\t': *code_out = 15; return 1;
	case '-':  *code_out = 12; return 1;
	case '_':  *code_out = 12; *shift_out = 1; return 1;
	case '=':  *code_out = 13; return 1;
	case '+':  *code_out = 13; *shift_out = 1; return 1;
	case '[':  *code_out = 26; return 1;
	case '{':  *code_out = 26; *shift_out = 1; return 1;
	case ']':  *code_out = 27; return 1;
	case '}':  *code_out = 27; *shift_out = 1; return 1;
	case '\\': *code_out = 43; return 1;
	case '|':  *code_out = 43; *shift_out = 1; return 1;
	case ';':  *code_out = 39; return 1;
	case ':':  *code_out = 39; *shift_out = 1; return 1;
	case '\'': *code_out = 40; return 1;
	case '"':  *code_out = 40; *shift_out = 1; return 1;
	case '`':  *code_out = 41; return 1;
	case '~':  *code_out = 41; *shift_out = 1; return 1;
	case ',':  *code_out = 51; return 1;
	case '<':  *code_out = 51; *shift_out = 1; return 1;
	case '.':  *code_out = 52; return 1;
	case '>':  *code_out = 52; *shift_out = 1; return 1;
	case '/':  *code_out = 53; return 1;
	case '?':  *code_out = 53; *shift_out = 1; return 1;
	default:   return 0;
	}
}

static void input_type_text(struct input_sink *in, const char *text, size_t len)
{
	for (size_t i = 0; i < len; i++) {
		unsigned char ch = (unsigned char)text[i];
		if (ch == '\r' && i + 1 < len && text[i + 1] == '\n')
			continue;
		uint16_t code = 0;
		int need_shift = 0;
		if (!ascii_to_linux_key(ch, &code, &need_shift))
			continue;
		struct xnu_ev evs[6];
		size_t n = 0;
		if (need_shift)
			evs[n++] = (struct xnu_ev){ EV_KEY, 42u, 1 }; /* KEY_LEFTSHIFT */
		evs[n++] = (struct xnu_ev){ EV_KEY, code, 1 };
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(in, evs, n);

		n = 0;
		evs[n++] = (struct xnu_ev){ EV_KEY, code, 0 };
		if (need_shift)
			evs[n++] = (struct xnu_ev){ EV_KEY, 42u, 0 };
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(in, evs, n);
	}
}

/* ---- Framebuffer source (/dev/xnu-fb or mmap file) ---- */

struct fb_source {
	const char *explicit_path;
	const char *fallback_path;
	int fd;
	int is_dev;
	const uint8_t *map;
	const struct xnu_fb_ctrl *ctrl;
	size_t map_size;
	size_t single_size;
	size_t buf_stride;
	uint32_t width;
	uint32_t height;
	uint32_t stride;
	uint32_t cfg_width;
	uint32_t cfg_height;
	uint32_t cfg_stride;
	uint64_t last_seq;
	int using_dev;
	char active_path[256];
};

static const uint8_t *fb_active_ptr(const struct fb_source *fb)
{
	if (!fb->map)
		return NULL;
	if (!fb->ctrl)
		return fb->map;
	if (__atomic_load_n(&fb->ctrl->seq, __ATOMIC_ACQUIRE) == 0)
		return fb->map;
	uint32_t act = __atomic_load_n(&fb->ctrl->active_buf, __ATOMIC_ACQUIRE) & 1u;
	return fb->map + (size_t)act * fb->buf_stride;
}

static void fb_unmap(struct fb_source *fb)
{
	if (fb->map) {
		munmap((void *)(uintptr_t)fb->map, fb->map_size);
		fb->map = NULL;
		fb->ctrl = NULL;
		fb->map_size = 0;
		fb->single_size = 0;
		fb->buf_stride = 0;
	}
	if (fb->fd >= 0) {
		close(fb->fd);
		fb->fd = -1;
	}
	fb->is_dev = 0;
	fb->using_dev = 0;
	fb->last_seq = 0;
}

static int fb_try_open_one(struct fb_source *fb, const char *path)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;

	struct xnu_fb_info info;
	memset(&info, 0, sizeof(info));
	if (ioctl(fd, XNU_FB_GET_INFO, &info) == 0 && info.width > 0 && info.height > 0) {
		uint32_t stride = info.stride ? info.stride : info.width * 4u;
		size_t sz = info.size ? (size_t)info.size : (size_t)stride * (size_t)info.height;
		size_t map_sz = sz;
		size_t buf_stride = 0;
		const struct xnu_fb_ctrl *ctrl = NULL;
		void *m = MAP_FAILED;
		if (info.flags & XNU_FB_FLAG_DOUBLE_BUF) {
			size_t bstride = (sz + 0x3ffful) & ~(size_t)0x3ffful;
			long pgsz = sysconf(_SC_PAGESIZE);
			size_t ctrl_page = (pgsz > 0) ? (size_t)pgsz : 4096u;
			size_t span = 2u * bstride + ctrl_page;
			void *dm = mmap(NULL, span, PROT_READ, MAP_SHARED, fd, 0);
			if (dm != MAP_FAILED) {
				const struct xnu_fb_ctrl *c = (const struct xnu_fb_ctrl *)((const uint8_t *)dm + 2u * bstride);
				if (__atomic_load_n(&c->magic, __ATOMIC_RELAXED) == XNU_FB_CTRL_MAGIC &&
				    c->buf_stride == bstride) {
					m = dm;
					map_sz = span;
					buf_stride = bstride;
					ctrl = c;
				} else {
					munmap(dm, span);
				}
			}
		}
		if (m == MAP_FAILED) {
			m = mmap(NULL, sz, PROT_READ, MAP_SHARED, fd, 0);
			map_sz = sz;
		}
		if (m == MAP_FAILED) {
			close(fd);
			return -1;
		}
		fb->fd = fd;
		fb->is_dev = 1;
		fb->using_dev = 1;
		fb->map = (const uint8_t *)m;
		fb->ctrl = ctrl;
		fb->map_size = map_sz;
		fb->single_size = sz;
		fb->buf_stride = buf_stride;
		fb->width = info.width;
		fb->height = info.height;
		fb->stride = stride;
		fb->last_seq = 0;
		snprintf(fb->active_path, sizeof(fb->active_path), "%s", path);
		return 0;
	}

	struct stat st;
	if (fstat(fd, &st) < 0 || S_ISCHR(st.st_mode)) {
		close(fd);
		return -1;
	}
	uint32_t w = fb->cfg_width;
	uint32_t h = fb->cfg_height;
	uint32_t stride = fb->cfg_stride ? fb->cfg_stride : w * 4u;
	size_t need = (size_t)stride * (size_t)h;
	if ((size_t)st.st_size < need) {
		close(fd);
		return -1;
	}
	void *m = mmap(NULL, need, PROT_READ, MAP_SHARED, fd, 0);
	if (m == MAP_FAILED) {
		close(fd);
		return -1;
	}
	fb->fd = fd;
	fb->is_dev = 0;
	fb->using_dev = 0;
	fb->map = (const uint8_t *)m;
	fb->ctrl = NULL;
	fb->map_size = need;
	fb->single_size = need;
	fb->buf_stride = 0;
	fb->width = w;
	fb->height = h;
	fb->stride = stride;
	fb->last_seq = 0;
	snprintf(fb->active_path, sizeof(fb->active_path), "%s", path);
	return 0;
}

static int fb_refresh(struct fb_source *fb, int *resized_out, int *idle_seq_out)
{
	*resized_out = 0;
	*idle_seq_out = 0;

	if (fb->fd < 0) {
		if (fb->explicit_path) {
			if (fb_try_open_one(fb, fb->explicit_path) == 0) {
				*resized_out = 1;
				return 1;
			}
			return 0;
		}
		if (fb_try_open_one(fb, XNU_FB_DEV_DEFAULT) == 0) {
			*resized_out = 1;
			return 1;
		}
		if (fb->fallback_path && fb_try_open_one(fb, fb->fallback_path) == 0) {
			*resized_out = 1;
			return 1;
		}
		return 0;
	}

	if (fb->is_dev) {
		struct xnu_fb_info info;
		memset(&info, 0, sizeof(info));
		if (ioctl(fb->fd, XNU_FB_GET_INFO, &info) < 0) {
			fb_unmap(fb);
			return 0;
		}
		uint32_t stride = info.stride ? info.stride : info.width * 4u;
		size_t sz = info.size ? (size_t)info.size : (size_t)stride * (size_t)info.height;
		if (info.width > 0 && info.height > 0 &&
		    (info.width != fb->width || info.height != fb->height ||
		     stride != fb->stride || sz != fb->single_size)) {
			const char *p = fb->explicit_path ? fb->explicit_path : XNU_FB_DEV_DEFAULT;
			fb_unmap(fb);
			if (fb_try_open_one(fb, p) == 0) {
				*resized_out = 1;
				return 1;
			}
			return 0;
		}
		uint64_t cseq = info.seq;
		if (fb->ctrl) {
			uint64_t gs = __atomic_load_n(&fb->ctrl->seq, __ATOMIC_ACQUIRE);
			if (gs > 0)
				cseq = gs;
		}
		if (cseq != 0 && fb->last_seq != 0 && cseq == fb->last_seq)
			*idle_seq_out = 1;
		fb->last_seq = cseq;
	} else {
		struct stat st;
		if (fstat(fb->fd, &st) < 0 || (size_t)st.st_size < fb->map_size) {
			fb_unmap(fb);
			return 0;
		}
	}
	return 1;
}

/* ---- Dirty-tile detection & encoding ---- */

struct rect {
	uint16_t x, y, w, h;
};

struct encoder_ctx {
	uint8_t *prev_fb;
	size_t prev_cap;
	uint32_t prev_w;
	uint32_t prev_h;

	uint8_t *dirty;
	size_t dirty_cap;
	struct rect *rects;
	size_t rects_cap;

	uint8_t *rgba_scratch;
	size_t rgba_cap;
	uint8_t *comp_scratch;
	size_t comp_cap;

	uint8_t *pkt_buf;
	size_t pkt_cap;
};

static void encoder_destroy(struct encoder_ctx *e)
{
	free(e->prev_fb);
	free(e->dirty);
	free(e->rects);
	free(e->rgba_scratch);
	free(e->comp_scratch);
	free(e->pkt_buf);
	memset(e, 0, sizeof(*e));
}

static int ensure_buf(uint8_t **ptr, size_t *cap, size_t need)
{
	if (need <= *cap)
		return 0;
	size_t ncap = *cap ? *cap : 4096u;
	while (ncap < need)
		ncap *= 2u;
	uint8_t *p = realloc(*ptr, ncap);
	if (!p)
		return -1;
	*ptr = p;
	*cap = ncap;
	return 0;
}

static void pkt_append(struct encoder_ctx *e, size_t *len, const void *data, size_t n)
{
	if (ensure_buf(&e->pkt_buf, &e->pkt_cap, *len + n) < 0)
		return;
	memcpy(e->pkt_buf + *len, data, n);
	*len += n;
}

static inline void put_u16_le(uint8_t *p, uint16_t v)
{
	p[0] = (uint8_t)(v & 0xFFu);
	p[1] = (uint8_t)((v >> 8) & 0xFFu);
}

static inline void put_u32_le(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)(v & 0xFFu);
	p[1] = (uint8_t)((v >> 8) & 0xFFu);
	p[2] = (uint8_t)((v >> 16) & 0xFFu);
	p[3] = (uint8_t)((v >> 24) & 0xFFu);
}

static size_t detect_dirty_rects(struct encoder_ctx *e, const uint8_t *src,
				 uint32_t w, uint32_t h, uint32_t stride,
				 uint32_t tile, int force_full, int *changed_out)
{
	size_t row_bytes = (size_t)w * 4u;
	size_t fb_bytes = row_bytes * (size_t)h;
	*changed_out = 0;

	if (e->prev_w != w || e->prev_h != h || fb_bytes > e->prev_cap) {
		if (ensure_buf(&e->prev_fb, &e->prev_cap, fb_bytes) < 0)
			return 0;
		e->prev_w = w;
		e->prev_h = h;
		force_full = 1;
	}

	uint32_t cols = (w + tile - 1u) / tile;
	uint32_t rows = (h + tile - 1u) / tile;
	size_t ntiles = (size_t)cols * (size_t)rows;
	if (ntiles > e->dirty_cap) {
		uint8_t *d = realloc(e->dirty, ntiles);
		if (!d)
			return 0;
		e->dirty = d;
		e->dirty_cap = ntiles;
	}
	if (ntiles + 1u > e->rects_cap) {
		struct rect *r = realloc(e->rects, (ntiles + 1u) * sizeof(*r));
		if (!r)
			return 0;
		e->rects = r;
		e->rects_cap = ntiles + 1u;
	}

	if (force_full) {
		for (uint32_t y = 0; y < h; y++)
			memcpy(e->prev_fb + (size_t)y * row_bytes, src + (size_t)y * stride, row_bytes);
		e->rects[0] = (struct rect){ 0, 0, (uint16_t)w, (uint16_t)h };
		*changed_out = 1;
		return 1;
	}

	/* Ultra-fast idle-frame check via SIMD memcmp */
	if (stride == row_bytes && memcmp(src, e->prev_fb, fb_bytes) == 0)
		return 0;

	memset(e->dirty, 0, ntiles);
	size_t dirty_count = 0;

	for (uint32_t ty = 0; ty < rows; ty++) {
		uint32_t y0 = ty * tile;
		uint32_t y1 = y0 + tile;
		if (y1 > h)
			y1 = h;
		for (uint32_t y = y0; y < y1; y++) {
			const uint8_t *srow = src + (size_t)y * stride;
			uint8_t *prow = e->prev_fb + (size_t)y * row_bytes;
			if (memcmp(srow, prow, row_bytes) == 0)
				continue;
			*changed_out = 1;
			for (uint32_t tx = 0; tx < cols; tx++) {
				uint32_t x0 = tx * tile;
				uint32_t tw = (x0 + tile <= w) ? tile : (w - x0);
				size_t off = (size_t)x0 * 4u;
				size_t tbytes = (size_t)tw * 4u;
				if (!e->dirty[(size_t)ty * cols + tx] &&
				    memcmp(srow + off, prow + off, tbytes) != 0) {
					e->dirty[(size_t)ty * cols + tx] = 1;
					dirty_count++;
				}
			}
			memcpy(prow, srow, row_bytes);
		}
	}

	if (dirty_count == 0)
		return 0;

	/* If more than 60% of tiles changed, send a single full-frame rect */
	if (dirty_count * 10u >= ntiles * 6u) {
		e->rects[0] = (struct rect){ 0, 0, (uint16_t)w, (uint16_t)h };
		return 1;
	}

	/* Coalesce horizontally adjacent dirty tiles, then vertically identical spans */
	size_t nr = 0;
	for (uint32_t ty = 0; ty < rows; ty++) {
		uint32_t y0 = ty * tile;
		uint32_t rh = (y0 + tile <= h) ? tile : (h - y0);
		uint32_t tx = 0;
		while (tx < cols) {
			if (!e->dirty[(size_t)ty * cols + tx]) {
				tx++;
				continue;
			}
			uint32_t tx_start = tx;
			while (tx < cols && e->dirty[(size_t)ty * cols + tx])
				tx++;
			uint32_t x0 = tx_start * tile;
			uint32_t x1 = tx * tile;
			if (x1 > w)
				x1 = w;
			struct rect cur = { (uint16_t)x0, (uint16_t)y0, (uint16_t)(x1 - x0), (uint16_t)rh };

			/* Try merging with previous rect directly above */
			int merged = 0;
			for (size_t k = nr; k > 0; k--) {
				struct rect *prev = &e->rects[k - 1u];
				if ((uint32_t)prev->y + (uint32_t)prev->h < (uint32_t)cur.y)
					break;
				if (prev->x == cur.x && prev->w == cur.w &&
				    (uint32_t)prev->y + (uint32_t)prev->h == (uint32_t)cur.y) {
					prev->h = (uint16_t)(prev->h + cur.h);
					merged = 1;
					break;
				}
			}
			if (!merged)
				e->rects[nr++] = cur;
		}
	}
	return nr;
}

static size_t encode_rects_packet(struct encoder_ctx *e, const struct caps *caps,
				  const uint8_t *src, uint32_t w, uint32_t h,
				  uint32_t stride, const struct rect *rects,
				  size_t nrects, int quality, uint32_t frame_seq)
{
	uint8_t hdr[12];
	hdr[0] = MSG_VIDEO_FRAME;
	hdr[1] = caps->active_codec;
	put_u16_le(hdr + 2, (uint16_t)nrects);
	put_u16_le(hdr + 4, (uint16_t)w);
	put_u16_le(hdr + 6, (uint16_t)h);
	put_u32_le(hdr + 8, frame_seq);

	size_t pkt_len = 0;
	pkt_append(e, &pkt_len, hdr, sizeof(hdr));

	int subsamp = (quality >= 90) ? TJSAMP_444 : TJSAMP_420;

	for (size_t i = 0; i < nrects; i++) {
		const struct rect *r = &rects[i];
		uint8_t rhdr[12];
		put_u16_le(rhdr + 0, r->x);
		put_u16_le(rhdr + 2, r->y);
		put_u16_le(rhdr + 4, r->w);
		put_u16_le(rhdr + 6, r->h);

		if (caps->active_codec == CODEC_JPEG && caps->has_turbojpeg) {
			unsigned char *jbuf = NULL;
			unsigned long jsize = 0;
			const uint8_t *tile_ptr = src + (size_t)r->y * stride + (size_t)r->x * 4u;
			int rc = caps->tj.compress2(caps->tj.handle, tile_ptr,
						    (int)r->w, (int)stride, (int)r->h,
						    TJPF_BGRX, &jbuf, &jsize,
						    subsamp, quality, TJFLAG_FASTDCT);
			if (rc == 0 && jbuf && jsize > 0) {
				put_u32_le(rhdr + 8, (uint32_t)jsize);
				pkt_append(e, &pkt_len, rhdr, sizeof(rhdr));
				pkt_append(e, &pkt_len, jbuf, (size_t)jsize);
				caps->tj.free_buf(jbuf);
				continue;
			}
			if (jbuf)
				caps->tj.free_buf(jbuf);
		}

		/* Fallback: BGRX -> RGBA for zlib deflate or raw RGBA */
		size_t rgba_len = (size_t)r->w * (size_t)r->h * 4u;
		if (ensure_buf(&e->rgba_scratch, &e->rgba_cap, rgba_len) < 0)
			continue;
		for (uint16_t yy = 0; yy < r->h; yy++) {
			const uint8_t *sp = src + (size_t)(r->y + yy) * stride + (size_t)r->x * 4u;
			uint8_t *dp = e->rgba_scratch + (size_t)yy * (size_t)r->w * 4u;
			for (uint16_t xx = 0; xx < r->w; xx++) {
				dp[0] = sp[2]; /* R */
				dp[1] = sp[1]; /* G */
				dp[2] = sp[0]; /* B */
				dp[3] = 255u;  /* A */
				sp += 4;
				dp += 4;
			}
		}

		if (caps->active_codec == CODEC_ZLIB_RGBA && caps->has_zlib) {
			unsigned long bound = caps->z.compress_bound((unsigned long)rgba_len);
			if (ensure_buf(&e->comp_scratch, &e->comp_cap, (size_t)bound) == 0) {
				unsigned long clen = bound;
				if (caps->z.compress2(e->comp_scratch, &clen,
						      e->rgba_scratch, (unsigned long)rgba_len, 1) == Z_OK) {
					put_u32_le(rhdr + 8, (uint32_t)clen);
					pkt_append(e, &pkt_len, rhdr, sizeof(rhdr));
					pkt_append(e, &pkt_len, e->comp_scratch, (size_t)clen);
					continue;
				}
			}
		}

		/* Raw RGBA fallback (also used if active_codec == CODEC_JPEG failed) */
		if (caps->active_codec != CODEC_RAW_RGBA)
			e->pkt_buf[1] = CODEC_RAW_RGBA;
		put_u32_le(rhdr + 8, (uint32_t)rgba_len);
		pkt_append(e, &pkt_len, rhdr, sizeof(rhdr));
		pkt_append(e, &pkt_len, e->rgba_scratch, rgba_len);
	}
	return pkt_len;
}

/* ---- WebSocket client management ---- */

struct ws_client {
	int active;
	int fd;
	int closing;
	int needs_keyframe;

	pthread_t rx_thread;
	pthread_t tx_thread;
	pthread_mutex_t tx_lock;
	pthread_cond_t tx_cond;

	uint8_t *pending_bin;
	size_t pending_bin_len;
	size_t pending_bin_cap;

	char pending_txt[512];
	int has_pending_txt;

	uint8_t keys_down[32]; /* 256-bit mask of Linux keycodes < 256 */
	uint8_t btns_down;     /* bit 0..4: left, middle, right, side, extra */
};

struct server_ctx {
	struct fb_source fb;
	struct input_sink input;
	struct caps caps;

	int listen_fd;
	int port;
	const char *bind_addr;
	int fps;
	int quality;
	uint32_t tile;

	pthread_mutex_t clients_lock;
	struct ws_client clients[MAX_CLIENTS];

	pthread_mutex_t stats_lock;
	uint32_t cur_w;
	uint32_t cur_h;
	uint32_t frame_seq;
	double meas_fps;
	double meas_kbps;
	uint64_t bytes_sent_window;
	uint32_t frames_sent_window;

	pthread_mutex_t clip_lock;
	char clipboard[8192];
	size_t clipboard_len;
};

static int send_all(int fd, const uint8_t *buf, size_t len)
{
	size_t off = 0;
	while (off < len) {
		ssize_t n = send(fd, buf + off, len - off, MSG_NOSIGNAL);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		off += (size_t)n;
	}
	return 0;
}

static int recv_exact(int fd, uint8_t *buf, size_t len)
{
	size_t off = 0;
	while (off < len) {
		ssize_t n = recv(fd, buf + off, len - off, 0);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			return -1;
		}
		if (n == 0)
			return -1;
		off += (size_t)n;
	}
	return 0;
}

static int ws_send_frame(int fd, uint8_t opcode, const uint8_t *payload, size_t len)
{
	uint8_t hdr[10];
	size_t hlen = 0;
	hdr[0] = (uint8_t)(0x80u | (opcode & 0x0Fu));
	if (len < 126u) {
		hdr[1] = (uint8_t)len;
		hlen = 2u;
	} else if (len <= 0xFFFFu) {
		hdr[1] = 126u;
		hdr[2] = (uint8_t)(len >> 8);
		hdr[3] = (uint8_t)(len & 0xFFu);
		hlen = 4u;
	} else {
		hdr[1] = 127u;
		uint64_t ulen = (uint64_t)len;
		for (int i = 0; i < 8; i++)
			hdr[2 + i] = (uint8_t)(ulen >> ((7 - i) * 8));
		hlen = 10u;
	}
	if (send_all(fd, hdr, hlen) < 0)
		return -1;
	if (len > 0 && send_all(fd, payload, len) < 0)
		return -1;
	return 0;
}

static void release_client_inputs(struct server_ctx *srv, struct ws_client *c)
{
	static const uint16_t btn_codes[5] = {
		BTN_LEFT, BTN_MIDDLE, BTN_RIGHT, BTN_SIDE, BTN_EXTRA
	};
	struct xnu_ev evs[32];
	size_t n = 0;

	for (int b = 0; b < 5; b++) {
		if (c->btns_down & (1u << b)) {
			evs[n++] = (struct xnu_ev){ EV_KEY, btn_codes[b], 0 };
			if (n == 31) {
				evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
				input_write(&srv->input, evs, n);
				n = 0;
			}
		}
	}
	c->btns_down = 0;

	for (uint16_t k = 0; k < 256u; k++) {
		if (c->keys_down[k >> 3] & (1u << (k & 7u))) {
			evs[n++] = (struct xnu_ev){ EV_KEY, k, 0 };
			if (n == 31) {
				evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
				input_write(&srv->input, evs, n);
				n = 0;
			}
		}
	}
	memset(c->keys_down, 0, sizeof(c->keys_down));

	if (n > 0) {
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(&srv->input, evs, n);
	}
}

static void handle_ws_binary_msg(struct server_ctx *srv, struct ws_client *c,
				 const uint8_t *msg, size_t len)
{
	if (len < 1)
		return;

	struct xnu_ev evs[4];
	size_t n = 0;

	switch (msg[0]) {
	case 0x01: { /* Mouse move: [u8 1, u16 nx, u16 ny] */
		if (len < 5)
			return;
		uint16_t nx = (uint16_t)(msg[1] | (msg[2] << 8));
		uint16_t ny = (uint16_t)(msg[3] | (msg[4] << 8));
		if (nx > 32767u) nx = 32767u;
		if (ny > 32767u) ny = 32767u;
		evs[n++] = (struct xnu_ev){ EV_ABS, ABS_X, (int32_t)nx };
		evs[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, (int32_t)ny };
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(&srv->input, evs, n);
		break;
	}
	case 0x02: { /* Mouse button: [u8 2, u8 btn, u8 down, u16 nx, u16 ny] */
		if (len < 7)
			return;
		static const uint16_t btn_map[5] = {
			BTN_LEFT, BTN_MIDDLE, BTN_RIGHT, BTN_SIDE, BTN_EXTRA
		};
		uint8_t btn = msg[1];
		int32_t down = msg[2] ? 1 : 0;
		if (btn >= 5u)
			return;
		uint16_t nx = (uint16_t)(msg[3] | (msg[4] << 8));
		uint16_t ny = (uint16_t)(msg[5] | (msg[6] << 8));
		if (nx > 32767u) nx = 32767u;
		if (ny > 32767u) ny = 32767u;
		if (down)
			c->btns_down |= (uint8_t)(1u << btn);
		else
			c->btns_down &= (uint8_t)~(1u << btn);
		evs[n++] = (struct xnu_ev){ EV_ABS, ABS_X, (int32_t)nx };
		evs[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, (int32_t)ny };
		evs[n++] = (struct xnu_ev){ EV_KEY, btn_map[btn], down };
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(&srv->input, evs, n);
		break;
	}
	case 0x03: { /* Wheel: [u8 3, i16 dx, i16 dy] */
		if (len < 5)
			return;
		int16_t dx = (int16_t)(msg[1] | (msg[2] << 8));
		int16_t dy = (int16_t)(msg[3] | (msg[4] << 8));
		if (dy != 0)
			evs[n++] = (struct xnu_ev){ EV_REL, REL_WHEEL, (int32_t)dy };
		if (dx != 0)
			evs[n++] = (struct xnu_ev){ EV_REL, REL_HWHEEL, (int32_t)dx };
		if (n > 0) {
			evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
			input_write(&srv->input, evs, n);
		}
		break;
	}
	case 0x04: { /* Key: [u8 4, u16 linux_code, u8 down] */
		if (len < 4)
			return;
		uint16_t code = (uint16_t)(msg[1] | (msg[2] << 8));
		int32_t down = msg[3] ? 1 : 0;
		if (code == 0 || code >= 256u)
			return;
		if (down)
			c->keys_down[code >> 3] |= (uint8_t)(1u << (code & 7u));
		else
			c->keys_down[code >> 3] &= (uint8_t)~(1u << (code & 7u));
		evs[n++] = (struct xnu_ev){ EV_KEY, code, down };
		evs[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		input_write(&srv->input, evs, n);
		break;
	}
	case 0x05: { /* Release all held keys/buttons */
		release_client_inputs(srv, c);
		break;
	}
	case 0x06: { /* Request full keyframe */
		pthread_mutex_lock(&c->tx_lock);
		c->needs_keyframe = 1;
		pthread_mutex_unlock(&c->tx_lock);
		break;
	}
	case 0x07: { /* Paste / type UTF-8 text */
		if (len > 1) {
			pthread_mutex_lock(&srv->clip_lock);
			size_t cp = len - 1u;
			if (cp >= sizeof(srv->clipboard))
				cp = sizeof(srv->clipboard) - 1u;
			memcpy(srv->clipboard, msg + 1, cp);
			srv->clipboard[cp] = '\0';
			srv->clipboard_len = cp;
			pthread_mutex_unlock(&srv->clip_lock);
			input_type_text(&srv->input, (const char *)(msg + 1), len - 1u);
		}
		break;
	}
	default:
		break;
	}
}

static void handle_ws_text_msg(struct server_ctx *srv, struct ws_client *c,
			       const char *msg, size_t len)
{
	if (strstr(msg, "\"keyframe\"")) {
		pthread_mutex_lock(&c->tx_lock);
		c->needs_keyframe = 1;
		pthread_mutex_unlock(&c->tx_lock);
		return;
	}
	(void)len;
	const char *p = strstr(msg, "\"paste\"");
	if (p) {
		const char *t = strstr(msg, "\"text\"");
		if (!t)
			return;
		const char *q1 = strchr(t + 6, '"');
		if (!q1)
			return;
		q1++;
		char out[4096];
		size_t oi = 0;
		for (const char *s = q1; *s && *s != '"' && oi + 1 < sizeof(out); s++) {
			if (*s == '\\' && s[1]) {
				s++;
				if (*s == 'n') out[oi++] = '\n';
				else if (*s == 'r') out[oi++] = '\r';
				else if (*s == 't') out[oi++] = '\t';
				else out[oi++] = *s;
			} else {
				out[oi++] = *s;
			}
		}
		out[oi] = '\0';
		input_type_text(&srv->input, out, oi);
	}
}

static void *ws_tx_worker(void *arg)
{
	struct ws_client *c = ((void **)arg)[1];
	struct server_ctx *srv = ((void **)arg)[0];
	free(arg);

	uint8_t *local_buf = NULL;
	size_t local_cap = 0;

	for (;;) {
		pthread_mutex_lock(&c->tx_lock);
		while (!c->closing && !g_stop && c->pending_bin_len == 0 && !c->has_pending_txt)
			pthread_cond_wait(&c->tx_cond, &c->tx_lock);
		if (c->closing || g_stop) {
			pthread_mutex_unlock(&c->tx_lock);
			break;
		}

		char txt[512];
		int send_txt = c->has_pending_txt;
		if (send_txt) {
			memcpy(txt, c->pending_txt, sizeof(txt));
			c->has_pending_txt = 0;
		}

		size_t blen = c->pending_bin_len;
		if (blen > 0) {
			if (blen > local_cap) {
				uint8_t *nb = realloc(local_buf, blen);
				if (nb) {
					local_buf = nb;
					local_cap = blen;
				} else {
					blen = 0;
				}
			}
			if (blen > 0)
				memcpy(local_buf, c->pending_bin, blen);
			c->pending_bin_len = 0;
		}
		pthread_mutex_unlock(&c->tx_lock);

		if (send_txt) {
			if (ws_send_frame(c->fd, 0x1u, (const uint8_t *)txt, strlen(txt)) < 0)
				break;
		}
		if (blen > 0) {
			if (ws_send_frame(c->fd, 0x2u, local_buf, blen) < 0)
				break;
			pthread_mutex_lock(&srv->stats_lock);
			srv->bytes_sent_window += (uint64_t)blen;
			pthread_mutex_unlock(&srv->stats_lock);
		}
	}

	free(local_buf);
	pthread_mutex_lock(&c->tx_lock);
	c->closing = 1;
	pthread_mutex_unlock(&c->tx_lock);
	shutdown(c->fd, SHUT_RDWR);
	return NULL;
}

static int ws_read_loop(struct server_ctx *srv, struct ws_client *c)
{
	uint8_t *msg = malloc(MAX_WS_IN_FRAME);
	if (!msg)
		return -1;
	size_t msg_len = 0;
	uint8_t msg_opcode = 0;

	for (;;) {
		uint8_t h[2];
		if (recv_exact(c->fd, h, 2) < 0)
			break;
		uint8_t fin = (h[0] >> 7) & 1u;
		uint8_t op = h[0] & 0x0Fu;
		uint8_t masked = (h[1] >> 7) & 1u;
		uint64_t plen = h[1] & 0x7Fu;

		if (plen == 126u) {
			uint8_t ext[2];
			if (recv_exact(c->fd, ext, 2) < 0)
				break;
			plen = ((uint64_t)ext[0] << 8) | ext[1];
		} else if (plen == 127u) {
			uint8_t ext[8];
			if (recv_exact(c->fd, ext, 8) < 0)
				break;
			plen = 0;
			for (int i = 0; i < 8; i++)
				plen = (plen << 8) | ext[i];
		}

		uint8_t mask[4] = {0};
		if (masked && recv_exact(c->fd, mask, 4) < 0)
			break;

		if (plen > MAX_WS_IN_FRAME)
			break;

		uint8_t ctrl_buf[128];
		uint8_t *dst = NULL;
		if (op >= 0x8u) {
			if (plen > 125u)
				break;
			dst = ctrl_buf;
		} else {
			if (op != 0x0u) {
				msg_len = 0;
				msg_opcode = op;
			}
			if (msg_len + (size_t)plen + 1u > MAX_WS_IN_FRAME)
				break;
			dst = msg + msg_len;
		}

		if (plen > 0 && recv_exact(c->fd, dst, (size_t)plen) < 0)
			break;
		if (masked) {
			for (size_t i = 0; i < (size_t)plen; i++)
				dst[i] ^= mask[i & 3u];
		}

		if (op == 0x8u) { /* Close */
			break;
		} else if (op == 0x9u) { /* Ping -> Pong */
			pthread_mutex_lock(&c->tx_lock);
			ws_send_frame(c->fd, 0xAu, dst, (size_t)plen);
			pthread_mutex_unlock(&c->tx_lock);
			continue;
		} else if (op == 0xAu) { /* Pong */
			continue;
		}

		msg_len += (size_t)plen;
		if (fin) {
			if (msg_opcode == 0x2u) {
				handle_ws_binary_msg(srv, c, msg, msg_len);
			} else if (msg_opcode == 0x1u) {
				msg[msg_len] = '\0';
				handle_ws_text_msg(srv, c, (const char *)msg, msg_len);
			}
			msg_len = 0;
		}
	}

	free(msg);
	return 0;
}

/* ---- Embedded HTML5 client ---- */

static const char INDEX_HTML[] =
"<!DOCTYPE html>\n"
"<html lang=\"en\">\n"
"<head>\n"
"<meta charset=\"utf-8\">\n"
"<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no\">\n"
"<title>xnulinux remote</title>\n"
"<style>\n"
":root{--bg:#0d0f12;--panel:rgba(22,25,31,.88);--border:rgba(255,255,255,.12);--fg:#e6ebf2;--muted:#8d96a5;--acc:#3b82f6;--ok:#22c55e;--err:#ef4444}\n"
"*{box-sizing:border-box;user-select:none;-webkit-user-select:none}\n"
"html,body{margin:0;padding:0;width:100%;height:100%;background:var(--bg);color:var(--fg);font:13px/1.4 -apple-system,BlinkMacSystemFont,Segoe UI,Roboto,sans-serif;overflow:hidden}\n"
"#bar{position:fixed;top:10px;left:50%;transform:translateX(-50%);z-index:20;display:flex;align-items:center;gap:8px;padding:6px 10px;border-radius:10px;background:var(--panel);border:1px solid var(--border);backdrop-filter:blur(10px);box-shadow:0 8px 24px rgba(0,0,0,.45);max-width:96vw;flex-wrap:wrap}\n"
"#dot{width:8px;height:8px;border-radius:50%;background:var(--muted);flex:none}\n"
"#dot.ok{background:var(--ok)}#dot.err{background:var(--err)}\n"
"#badge{font:12px/1.2 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--muted);white-space:nowrap;padding:0 4px}\n"
"button{background:rgba(255,255,255,.07);color:var(--fg);border:1px solid var(--border);border-radius:6px;padding:4px 9px;font-size:12px;cursor:pointer;white-space:nowrap}\n"
"button:hover{background:rgba(255,255,255,.14)}\n"
"button.on{background:var(--acc);border-color:var(--acc);color:#fff}\n"
"#stage{width:100%;height:100%;display:flex;align-items:center;justify-content:center;overflow:auto}\n"
"#scr{display:block;background:#000;outline:none;cursor:default;box-shadow:0 12px 40px rgba(0,0,0,.6)}\n"
"#pasteWrap{position:fixed;top:58px;left:50%;transform:translateX(-50%);z-index:25;display:none;gap:6px;padding:8px;border-radius:10px;background:var(--panel);border:1px solid var(--border);backdrop-filter:blur(10px)}\n"
"#pasteWrap.open{display:flex}\n"
"#pasteIn{width:280px;background:#111419;color:var(--fg);border:1px solid var(--border);border-radius:6px;padding:5px 8px;font-size:12px;user-select:text;-webkit-user-select:text}\n"
"</style>\n"
"</head>\n"
"<body>\n"
"<div id=\"bar\">\n"
"  <span id=\"dot\"></span>\n"
"  <span id=\"badge\">connecting...</span>\n"
"  <button id=\"bFit\" class=\"on\" title=\"Toggle Fit vs 1:1 HiDPI\">Fit</button>\n"
"  <button id=\"bKbd\" class=\"on\" title=\"Capture keyboard events\">Keys</button>\n"
"  <button id=\"bLock\" title=\"Pointer lock (Esc to exit)\">Lock</button>\n"
"  <button id=\"bCmd\" title=\"Map Ctrl key to macOS Command\">Ctrl-&gt;Cmd</button>\n"
"  <button id=\"bPaste\" title=\"Paste text into macOS\">Paste</button>\n"
"  <button id=\"bFull\" title=\"Fullscreen\">Full</button>\n"
"  <button id=\"bHide\" title=\"Hide toolbar (Ctrl+Shift+H to restore)\">Hide</button>\n"
"</div>\n"
"<div id=\"pasteWrap\">\n"
"  <input id=\"pasteIn\" type=\"text\" placeholder=\"Paste or type ASCII text and press Send...\">\n"
"  <button id=\"bSendPaste\">Send</button>\n"
"  <button id=\"bClosePaste\">Close</button>\n"
"</div>\n"
"<div id=\"stage\"><canvas id=\"scr\" tabindex=\"0\" width=\"1280\" height=\"800\"></canvas></div>\n"
"<script>\n"
"(()=>{\n"
"const cvs=document.getElementById('scr'),ctx=cvs.getContext('2d',{alpha:false});\n"
"const dot=document.getElementById('dot'),badge=document.getElementById('badge'),bar=document.getElementById('bar');\n"
"const bFit=document.getElementById('bFit'),bKbd=document.getElementById('bKbd'),bLock=document.getElementById('bLock');\n"
"const bCmd=document.getElementById('bCmd'),bPaste=document.getElementById('bPaste'),bFull=document.getElementById('bFull'),bHide=document.getElementById('bHide');\n"
"const pasteWrap=document.getElementById('pasteWrap'),pasteIn=document.getElementById('pasteIn');\n"
"let fbW=1280,fbH=800,fitMode=true,kbdOn=true,ctrlAsCmd=false,ws=null,virtX=640,virtY=400;\n"
"let rxFrames=0,rxBytes=0,lastStatT=performance.now(),lastFps=0,lastKbps=0,codecName='-';\n"
"\n"
"const KEYMAP={\n"
"  Escape:1,Digit1:2,Digit2:3,Digit3:4,Digit4:5,Digit5:6,Digit6:7,Digit7:8,Digit8:9,Digit9:10,Digit0:11,\n"
"  Minus:12,Equal:13,Backspace:14,Tab:15,KeyQ:16,KeyW:17,KeyE:18,KeyR:19,KeyT:20,KeyY:21,KeyU:22,KeyI:23,KeyO:24,KeyP:25,\n"
"  BracketLeft:26,BracketRight:27,Enter:28,ControlLeft:29,KeyA:30,KeyS:31,KeyD:32,KeyF:33,KeyG:34,KeyH:35,KeyJ:36,KeyK:37,KeyL:38,\n"
"  Semicolon:39,Quote:40,Backquote:41,ShiftLeft:42,Backslash:43,KeyZ:44,KeyX:45,KeyC:46,KeyV:47,KeyB:48,KeyN:49,KeyM:50,\n"
"  Comma:51,Period:52,Slash:53,ShiftRight:54,NumpadMultiply:55,AltLeft:56,Space:57,CapsLock:58,\n"
"  F1:59,F2:60,F3:61,F4:62,F5:63,F6:64,F7:65,F8:66,F9:67,F10:68,NumLock:69,ScrollLock:70,\n"
"  Numpad7:71,Numpad8:72,Numpad9:73,NumpadSubtract:74,Numpad4:75,Numpad5:76,Numpad6:77,NumpadAdd:78,\n"
"  Numpad1:79,Numpad2:80,Numpad3:81,Numpad0:82,NumpadDecimal:83,IntlBackslash:86,F11:87,F12:88,\n"
"  NumpadEnter:96,ControlRight:97,NumpadDivide:98,PrintScreen:99,AltRight:100,Home:102,ArrowUp:103,PageUp:104,\n"
"  ArrowLeft:105,ArrowRight:106,End:107,ArrowDown:108,PageDown:109,Insert:110,Delete:111,\n"
"  AudioVolumeMute:113,AudioVolumeDown:114,AudioVolumeUp:115,Pause:119,MetaLeft:125,MetaRight:126,ContextMenu:127\n"
"};\n"
"\n"
"function layoutCanvas(){\n"
"  if(cvs.width!==fbW||cvs.height!==fbH){cvs.width=fbW;cvs.height=fbH;virtX=fbW/2;virtY=fbH/2;}\n"
"  const dpr=window.devicePixelRatio||1;\n"
"  if(fitMode){\n"
"    const vw=window.innerWidth,vh=window.innerHeight,s=Math.min(vw/fbW,vh/fbH);\n"
"    cvs.style.width=Math.floor(fbW*s)+'px';cvs.style.height=Math.floor(fbH*s)+'px';\n"
"  }else{\n"
"    cvs.style.width=(fbW/dpr)+'px';cvs.style.height=(fbH/dpr)+'px';\n"
"  }\n"
"}\n"
"window.addEventListener('resize',layoutCanvas);\n"
"layoutCanvas();\n"
"\n"
"function updateBadge(){\n"
"  badge.textContent=`${fbW}x${fbH} | ${lastFps} fps | ${lastKbps} kbps | ${codecName}`;\n"
"}\n"
"setInterval(()=>{\n"
"  const now=performance.now(),dt=(now-lastStatT)/1000;\n"
"  if(dt>0){lastFps=Math.round(rxFrames/dt);lastKbps=Math.round((rxBytes*8/1000)/dt);}\n"
"  rxFrames=0;rxBytes=0;lastStatT=now;updateBadge();\n"
"},1000);\n"
"\n"
"function toAbs(e){\n"
"  if(document.pointerLockElement===cvs){\n"
"    virtX=Math.max(0,Math.min(fbW-1,virtX+e.movementX));\n"
"    virtY=Math.max(0,Math.min(fbH-1,virtY+e.movementY));\n"
"  }else{\n"
"    const r=cvs.getBoundingClientRect();\n"
"    virtX=Math.max(0,Math.min(fbW-1,((e.clientX-r.left)/Math.max(1,r.width))*fbW));\n"
"    virtY=Math.max(0,Math.min(fbH-1,((e.clientY-r.top)/Math.max(1,r.height))*fbH));\n"
"  }\n"
"  const nx=Math.round((virtX/Math.max(1,fbW-1))*32767);\n"
"  const ny=Math.round((virtY/Math.max(1,fbH-1))*32767);\n"
"  return [nx,ny];\n"
"}\n"
"\n"
"function sendBin(buf){if(ws&&ws.readyState===1)ws.send(buf);}\n"
"function sendMove(nx,ny){const b=new ArrayBuffer(5),v=new DataView(b);v.setUint8(0,1);v.setUint16(1,nx,true);v.setUint16(3,ny,true);sendBin(b);}\n"
"function sendBtn(btn,down,nx,ny){const b=new ArrayBuffer(7),v=new DataView(b);v.setUint8(0,2);v.setUint8(1,btn);v.setUint8(2,down?1:0);v.setUint16(3,nx,true);v.setUint16(5,ny,true);sendBin(b);}\n"
"function sendWheel(dx,dy){const b=new ArrayBuffer(5),v=new DataView(b);v.setUint8(0,3);v.setInt16(1,dx,true);v.setInt16(3,dy,true);sendBin(b);}\n"
"function sendKey(code,down){const b=new ArrayBuffer(4),v=new DataView(b);v.setUint8(0,4);v.setUint16(1,code,true);v.setUint8(3,down?1:0);sendBin(b);}\n"
"function releaseAll(){sendBin(new Uint8Array([5]));}\n"
"\n"
"cvs.addEventListener('mousemove',e=>{const [nx,ny]=toAbs(e);sendMove(nx,ny);});\n"
"cvs.addEventListener('mousedown',e=>{e.preventDefault();cvs.focus();const [nx,ny]=toAbs(e);sendBtn(e.button,1,nx,ny);});\n"
"cvs.addEventListener('mouseup',e=>{e.preventDefault();const [nx,ny]=toAbs(e);sendBtn(e.button,0,nx,ny);});\n"
"cvs.addEventListener('contextmenu',e=>e.preventDefault());\n"
"\n"
"let accX=0,accY=0;\n"
"cvs.addEventListener('wheel',e=>{\n"
"  e.preventDefault();\n"
"  const scale=e.deltaMode===1?24:(e.deltaMode===2?200:1);\n"
"  accX+=e.deltaX*scale;accY+=e.deltaY*scale;\n"
"  const step=24;\n"
"  let dx=0,dy=0;\n"
"  while(Math.abs(accX)>=step){const s=Math.sign(accX);dx+=s;accX-=s*step;}\n"
"  while(Math.abs(accY)>=step){const s=Math.sign(accY);dy-=s;accY-=s*step;}\n"
"  if(dx!==0||dy!==0)sendWheel(dx,dy);\n"
"},{passive:false});\n"
"\n"
"function mapCode(code){\n"
"  if(ctrlAsCmd){if(code==='ControlLeft')return 125;if(code==='ControlRight')return 126;}\n"
"  return KEYMAP[code]||0;\n"
"}\n"
"window.addEventListener('keydown',e=>{\n"
"  if(e.ctrlKey&&e.shiftKey&&e.code==='KeyH'){e.preventDefault();bar.style.display=bar.style.display==='none'?'flex':'none';return;}\n"
"  if(!kbdOn||document.activeElement===pasteIn)return;\n"
"  e.preventDefault();\n"
"  if(e.repeat)return;\n"
"  const k=mapCode(e.code);\n"
"  if(k)sendKey(k,1);\n"
"});\n"
"window.addEventListener('keyup',e=>{\n"
"  if(!kbdOn||document.activeElement===pasteIn)return;\n"
"  e.preventDefault();\n"
"  const k=mapCode(e.code);\n"
"  if(k)sendKey(k,0);\n"
"});\n"
"window.addEventListener('blur',releaseAll);\n"
"document.addEventListener('visibilitychange',()=>{if(document.hidden)releaseAll();});\n"
"\n"
"bFit.onclick=()=>{fitMode=!fitMode;bFit.classList.toggle('on',fitMode);layoutCanvas();};\n"
"bKbd.onclick=()=>{kbdOn=!kbdOn;bKbd.classList.toggle('on',kbdOn);if(!kbdOn)releaseAll();cvs.focus();};\n"
"bLock.onclick=()=>{if(document.pointerLockElement===cvs)document.exitPointerLock();else cvs.requestPointerLock();};\n"
"document.addEventListener('pointerlockchange',()=>{bLock.classList.toggle('on',document.pointerLockElement===cvs);});\n"
"bCmd.onclick=()=>{ctrlAsCmd=!ctrlAsCmd;bCmd.classList.toggle('on',ctrlAsCmd);releaseAll();cvs.focus();};\n"
"bFull.onclick=()=>{if(!document.fullscreenElement)document.documentElement.requestFullscreen();else document.exitFullscreen();};\n"
"bHide.onclick=()=>{bar.style.display='none';cvs.focus();};\n"
"bPaste.onclick=async()=>{\n"
"  try{\n"
"    if(navigator.clipboard&&navigator.clipboard.readText){\n"
"      const t=await navigator.clipboard.readText();\n"
"      if(t){sendPaste(t);cvs.focus();return;}\n"
"    }\n"
"  }catch(_){}\n"
"  pasteWrap.classList.toggle('open');\n"
"  if(pasteWrap.classList.contains('open'))pasteIn.focus();\n"
"};\n"
"function sendPaste(t){\n"
"  const enc=new TextEncoder().encode(t),b=new Uint8Array(1+enc.length);\n"
"  b[0]=7;b.set(enc,1);sendBin(b);\n"
"}\n"
"document.getElementById('bSendPaste').onclick=()=>{if(pasteIn.value)sendPaste(pasteIn.value);pasteIn.value='';pasteWrap.classList.remove('open');cvs.focus();};\n"
"document.getElementById('bClosePaste').onclick=()=>{pasteWrap.classList.remove('open');cvs.focus();};\n"
"\n"
"let decoding=false,pendingFrame=null;\n"
"async function renderFrame(buf){\n"
"  const dv=new DataView(buf);\n"
"  if(dv.byteLength<12||dv.getUint8(0)!==1)return;\n"
"  const codec=dv.getUint8(1),nrects=dv.getUint16(2,true),w=dv.getUint16(4,true),h=dv.getUint16(6,true);\n"
"  codecName=codec===1?'jpeg':(codec===2?'zlib':'raw');\n"
"  if(w!==fbW||h!==fbH){fbW=w;fbH=h;layoutCanvas();}\n"
"  let off=12;\n"
"  const jobs=[];\n"
"  for(let i=0;i<nrects;i++){\n"
"    if(off+12>dv.byteLength)break;\n"
"    const rx=dv.getUint16(off,true),ry=dv.getUint16(off+2,true),rw=dv.getUint16(off+4,true),rh=dv.getUint16(off+6,true),dlen=dv.getUint32(off+8,true);\n"
"    off+=12;\n"
"    if(off+dlen>dv.byteLength)break;\n"
"    const slice=new Uint8Array(buf,off,dlen);\n"
"    off+=dlen;\n"
"    if(codec===1){\n"
"      jobs.push(createImageBitmap(new Blob([slice],{type:'image/jpeg'})).then(bm=>({rx,ry,rw,rh,bm})));\n"
"    }else if(codec===2){\n"
"      jobs.push(new Response(new Blob([slice]).stream().pipeThrough(new DecompressionStream('deflate'))).arrayBuffer().then(ab=>({rx,ry,rw,rh,ab})));\n"
"    }else{\n"
"      const copy=slice.slice().buffer;\n"
"      jobs.push(Promise.resolve({rx,ry,rw,rh,ab:copy}));\n"
"    }\n"
"  }\n"
"  const done=await Promise.all(jobs);\n"
"  for(const item of done){\n"
"    if(item.bm){ctx.drawImage(item.bm,item.rx,item.ry);item.bm.close();}\n"
"    else if(item.ab){ctx.putImageData(new ImageData(new Uint8ClampedArray(item.ab),item.rw,item.rh),item.rx,item.ry);}\n"
"  }\n"
"  rxFrames++;rxBytes+=buf.byteLength;\n"
"}\n"
"\n"
"function pumpFrame(buf){\n"
"  if(decoding){pendingFrame=buf;return;}\n"
"  decoding=true;\n"
"  renderFrame(buf).catch(()=>{}).finally(()=>{\n"
"    decoding=false;\n"
"    if(pendingFrame){const next=pendingFrame;pendingFrame=null;pumpFrame(next);}\n"
"  });\n"
"}\n"
"\n"
"function connect(){\n"
"  const proto=location.protocol==='https:'?'wss:':'ws:';\n"
"  ws=new WebSocket(proto+'//'+location.host+'/ws');\n"
"  ws.binaryType='arraybuffer';\n"
"  ws.onopen=()=>{dot.className='ok';sendBin(new Uint8Array([6]));};\n"
"  ws.onmessage=ev=>{\n"
"    if(typeof ev.data==='string'){\n"
"      try{const j=JSON.parse(ev.data);if(j.w&&j.h&&(j.w!==fbW||j.h!==fbH)){fbW=j.w;fbH=j.h;layoutCanvas();}}catch(_){}\n"
"      return;\n"
"    }\n"
"    pumpFrame(ev.data);\n"
"  };\n"
"  ws.onclose=()=>{dot.className='err';setTimeout(connect,1000);};\n"
"  ws.onerror=()=>{ws.close();};\n"
"}\n"
"connect();\n"
"})();\n"
"</script>\n"
"</body>\n"
"</html>\n";

/* ---- HTTP request parsing & connection handling ---- */

static int header_value(const char *req, const char *name, char *out, size_t out_sz)
{
	size_t nlen = strlen(name);
	const char *p = strchr(req, '\n');
	if (!p)
		return 0;
	p++;
	while (*p && *p != '\r' && *p != '\n') {
		const char *eol = strstr(p, "\r\n");
		if (!eol)
			eol = strchr(p, '\n');
		if (!eol)
			break;
		if ((size_t)(eol - p) > nlen + 1u &&
		    strncasecmp(p, name, nlen) == 0 && p[nlen] == ':') {
			const char *v = p + nlen + 1u;
			while (v < eol && (*v == ' ' || *v == '\t'))
				v++;
			size_t vlen = (size_t)(eol - v);
			if (vlen >= out_sz)
				vlen = out_sz - 1u;
			memcpy(out, v, vlen);
			out[vlen] = '\0';
			return 1;
		}
		p = (*eol == '\r') ? eol + 2 : eol + 1;
	}
	return 0;
}

static void send_http_response(int fd, int code, const char *status,
			       const char *ctype, const char *body, size_t body_len)
{
	char hdr[512];
	int hlen = snprintf(hdr, sizeof(hdr),
			    "HTTP/1.1 %d %s\r\n"
			    "Content-Type: %s\r\n"
			    "Content-Length: %zu\r\n"
			    "Cache-Control: no-store\r\n"
			    "Connection: close\r\n\r\n",
			    code, status, ctype, body_len);
	if (hlen > 0)
		send_all(fd, (const uint8_t *)hdr, (size_t)hlen);
	if (body && body_len > 0)
		send_all(fd, (const uint8_t *)body, body_len);
}

static struct ws_client *register_ws_client(struct server_ctx *srv, int fd)
{
	pthread_mutex_lock(&srv->clients_lock);
	struct ws_client *slot = NULL;
	for (int i = 0; i < MAX_CLIENTS; i++) {
		if (!srv->clients[i].active) {
			slot = &srv->clients[i];
			memset(slot, 0, sizeof(*slot));
			slot->active = 1;
			slot->fd = fd;
			slot->needs_keyframe = 1;
			pthread_mutex_init(&slot->tx_lock, NULL);
			pthread_cond_init(&slot->tx_cond, NULL);
			break;
		}
	}
	pthread_mutex_unlock(&srv->clients_lock);
	return slot;
}

static void unregister_ws_client(struct server_ctx *srv, struct ws_client *c)
{
	release_client_inputs(srv, c);
	pthread_mutex_lock(&c->tx_lock);
	c->closing = 1;
	pthread_cond_broadcast(&c->tx_cond);
	pthread_mutex_unlock(&c->tx_lock);

	pthread_join(c->tx_thread, NULL);

	pthread_mutex_lock(&srv->clients_lock);
	free(c->pending_bin);
	c->pending_bin = NULL;
	c->pending_bin_cap = 0;
	c->pending_bin_len = 0;
	pthread_cond_destroy(&c->tx_cond);
	pthread_mutex_destroy(&c->tx_lock);
	c->active = 0;
	c->fd = -1;
	pthread_mutex_unlock(&srv->clients_lock);
}

static void *client_conn_worker(void *arg)
{
	void **pair = (void **)arg;
	struct server_ctx *srv = pair[0];
	int fd = (int)(intptr_t)pair[1];
	free(pair);

	int one = 1;
	setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
	struct timeval tv = { .tv_sec = 2, .tv_usec = 0 };
	setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
	setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

	char *req = malloc(MAX_HTTP_REQ + 1u);
	if (!req) {
		close(fd);
		return NULL;
	}

	size_t rlen = 0;
	char *hdr_end = NULL;
	while (rlen < MAX_HTTP_REQ) {
		ssize_t n = recv(fd, req + rlen, MAX_HTTP_REQ - rlen, 0);
		if (n <= 0)
			break;
		rlen += (size_t)n;
		req[rlen] = '\0';
		hdr_end = strstr(req, "\r\n\r\n");
		if (hdr_end)
			break;
	}

	if (!hdr_end) {
		free(req);
		close(fd);
		return NULL;
	}

	size_t hdr_bytes = (size_t)(hdr_end + 4 - req);
	char method[16] = {0}, path[256] = {0};
	if (sscanf(req, "%15s %255s", method, path) != 2) {
		send_http_response(fd, 400, "Bad Request", "text/plain", "bad request\n", 12);
		free(req);
		close(fd);
		return NULL;
	}

	/* Check WebSocket upgrade */
	char upg[64] = {0}, ws_key[128] = {0};
	if (strcmp(method, "GET") == 0 &&
	    header_value(req, "Upgrade", upg, sizeof(upg)) &&
	    strcasecmp(upg, "websocket") == 0 &&
	    header_value(req, "Sec-WebSocket-Key", ws_key, sizeof(ws_key))) {
		char concat[256];
		int clen = snprintf(concat, sizeof(concat), "%s258EAFA5-E914-47DA-95CA-C5AB0DC85B11", ws_key);
		uint8_t digest[20];
		char accept_b64[64];
		sha1_digest((const uint8_t *)concat, (size_t)clen, digest);
		base64_encode(digest, sizeof(digest), accept_b64);

		char resp[512];
		int n = snprintf(resp, sizeof(resp),
				 "HTTP/1.1 101 Switching Protocols\r\n"
				 "Upgrade: websocket\r\n"
				 "Connection: Upgrade\r\n"
				 "Sec-WebSocket-Accept: %s\r\n\r\n",
				 accept_b64);
		if (send_all(fd, (const uint8_t *)resp, (size_t)n) < 0) {
			free(req);
			close(fd);
			return NULL;
		}
		free(req);

		/* Remove recv timeout for idle WS connections */
		struct timeval notimeout = { .tv_sec = 0, .tv_usec = 0 };
		setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &notimeout, sizeof(notimeout));

		struct ws_client *c = register_ws_client(srv, fd);
		if (!c) {
			close(fd);
			return NULL;
		}

		pthread_mutex_lock(&srv->stats_lock);
		uint32_t w = srv->cur_w ? srv->cur_w : srv->fb.cfg_width;
		uint32_t h = srv->cur_h ? srv->cur_h : srv->fb.cfg_height;
		pthread_mutex_unlock(&srv->stats_lock);

		pthread_mutex_lock(&c->tx_lock);
		snprintf(c->pending_txt, sizeof(c->pending_txt),
			 "{\"type\":\"hello\",\"w\":%u,\"h\":%u,\"codec\":\"%s\"}",
			 w, h, codec_name(srv->caps.active_codec));
		c->has_pending_txt = 1;
		pthread_mutex_unlock(&c->tx_lock);

		void **tx_arg = malloc(2 * sizeof(void *));
		if (tx_arg) {
			tx_arg[0] = srv;
			tx_arg[1] = c;
		}
		if (!tx_arg || pthread_create(&c->tx_thread, NULL, ws_tx_worker, tx_arg) != 0) {
			free(tx_arg);
			pthread_mutex_lock(&srv->clients_lock);
			pthread_cond_destroy(&c->tx_cond);
			pthread_mutex_destroy(&c->tx_lock);
			c->active = 0;
			pthread_mutex_unlock(&srv->clients_lock);
			close(fd);
			return NULL;
		}

		ws_read_loop(srv, c);
		unregister_ws_client(srv, c);
		close(fd);
		return NULL;
	}

	/* Standard HTTP routes */
	if (strcmp(method, "GET") == 0 &&
	    (strcmp(path, "/") == 0 || strcmp(path, "/index.html") == 0)) {
		send_http_response(fd, 200, "OK", "text/html; charset=utf-8",
				   INDEX_HTML, sizeof(INDEX_HTML) - 1u);
	} else if (strcmp(method, "GET") == 0 &&
		   (strcmp(path, "/health") == 0 || strcmp(path, "/api/info") == 0)) {
		pthread_mutex_lock(&srv->stats_lock);
		uint32_t w = srv->cur_w;
		uint32_t h = srv->cur_h;
		double fps = srv->meas_fps;
		double kbps = srv->meas_kbps;
		pthread_mutex_unlock(&srv->stats_lock);

		int ncli = 0;
		pthread_mutex_lock(&srv->clients_lock);
		for (int i = 0; i < MAX_CLIENTS; i++)
			if (srv->clients[i].active)
				ncli++;
		pthread_mutex_unlock(&srv->clients_lock);

		char j[512];
		int jlen = snprintf(j, sizeof(j),
				    "{\"ok\":true,\"width\":%u,\"height\":%u,\"codec\":\"%s\","
				    "\"clients\":%d,\"fps\":%.1f,\"kbps\":%.1f,"
				    "\"turbojpeg\":%s,\"libjpeg8\":%s,\"zlib\":%s,"
				    "\"nvenc\":%s,\"gst\":%s}\n",
				    w, h, codec_name(srv->caps.active_codec),
				    ncli, fps, kbps,
				    srv->caps.has_turbojpeg ? "true" : "false",
				    srv->caps.has_libjpeg8 ? "true" : "false",
				    srv->caps.has_zlib ? "true" : "false",
				    srv->caps.has_nvenc ? "true" : "false",
				    srv->caps.has_gst ? "true" : "false");
		send_http_response(fd, 200, "OK", "application/json", j, (size_t)jlen);
	} else if (strcmp(method, "GET") == 0 && strcmp(path, "/clipboard") == 0) {
		pthread_mutex_lock(&srv->clip_lock);
		send_http_response(fd, 200, "OK", "text/plain; charset=utf-8",
				   srv->clipboard, srv->clipboard_len);
		pthread_mutex_unlock(&srv->clip_lock);
	} else if (strcmp(method, "POST") == 0 && strcmp(path, "/clipboard") == 0) {
		char cl_hdr[32] = {0};
		size_t content_len = 0;
		if (header_value(req, "Content-Length", cl_hdr, sizeof(cl_hdr)))
			content_len = (size_t)strtoul(cl_hdr, NULL, 10);
		if (content_len > 8191u)
			content_len = 8191u;
		size_t have = rlen - hdr_bytes;
		while (have < content_len && hdr_bytes + have < MAX_HTTP_REQ) {
			ssize_t n = recv(fd, req + hdr_bytes + have, content_len - have, 0);
			if (n <= 0)
				break;
			have += (size_t)n;
		}
		size_t body_len = have < content_len ? have : content_len;
		const char *body = req + hdr_bytes;

		pthread_mutex_lock(&srv->clip_lock);
		memcpy(srv->clipboard, body, body_len);
		srv->clipboard[body_len] = '\0';
		srv->clipboard_len = body_len;
		pthread_mutex_unlock(&srv->clip_lock);

		input_type_text(&srv->input, body, body_len);
		send_http_response(fd, 200, "OK", "application/json", "{\"ok\":true}\n", 12);
	} else {
		send_http_response(fd, 404, "Not Found", "text/plain", "not found\n", 10);
	}

	free(req);
	close(fd);
	return NULL;
}

/* ---- Capture & broadcast thread ---- */

static void broadcast_packet(struct server_ctx *srv, const uint8_t *pkt, size_t len, int is_keyframe)
{
	if (!pkt || len == 0)
		return;
	pthread_mutex_lock(&srv->clients_lock);
	for (int i = 0; i < MAX_CLIENTS; i++) {
		struct ws_client *c = &srv->clients[i];
		if (!c->active)
			continue;
		pthread_mutex_lock(&c->tx_lock);
		if (!c->closing) {
			if (c->needs_keyframe && !is_keyframe) {
				/* Wait for keyframe pass */
			} else if (c->pending_bin_len > 0) {
				/* Client slow: drop delta and request keyframe */
				c->needs_keyframe = 1;
			} else {
				if (ensure_buf(&c->pending_bin, &c->pending_bin_cap, len) == 0) {
					memcpy(c->pending_bin, pkt, len);
					c->pending_bin_len = len;
					if (is_keyframe)
						c->needs_keyframe = 0;
					pthread_cond_signal(&c->tx_cond);
				}
			}
		}
		pthread_mutex_unlock(&c->tx_lock);
	}
	pthread_mutex_unlock(&srv->clients_lock);
}

static void *capture_worker(void *arg)
{
	struct server_ctx *srv = arg;
	struct encoder_ctx enc;
	memset(&enc, 0, sizeof(enc));

	const uint64_t period_ns = 1000000000ULL / (uint64_t)srv->fps;
	uint64_t stat_t0 = now_ns();

	while (!g_stop) {
		uint64_t t0 = now_ns();

		int active_clients = 0;
		int any_needs_keyframe = 0;
		pthread_mutex_lock(&srv->clients_lock);
		for (int i = 0; i < MAX_CLIENTS; i++) {
			if (srv->clients[i].active) {
				active_clients++;
				if (srv->clients[i].needs_keyframe)
					any_needs_keyframe = 1;
			}
		}
		pthread_mutex_unlock(&srv->clients_lock);

		if (active_clients > 0) {
			int resized = 0, idle_seq = 0;
			if (fb_refresh(&srv->fb, &resized, &idle_seq)) {
				pthread_mutex_lock(&srv->stats_lock);
				srv->cur_w = srv->fb.width;
				srv->cur_h = srv->fb.height;
				pthread_mutex_unlock(&srv->stats_lock);

				if (resized)
					any_needs_keyframe = 1;

				if (!(idle_seq && !any_needs_keyframe)) {
					int changed = 0;
					const uint8_t *src = fb_active_ptr(&srv->fb);
					size_t nrects = src ? detect_dirty_rects(&enc, src,
									   srv->fb.width, srv->fb.height,
									   srv->fb.stride, srv->tile,
									   any_needs_keyframe, &changed) : 0;
					if (nrects > 0) {
						uint32_t seq;
						pthread_mutex_lock(&srv->stats_lock);
						seq = ++srv->frame_seq;
						srv->frames_sent_window++;
						pthread_mutex_unlock(&srv->stats_lock);

						size_t plen = encode_rects_packet(&enc, &srv->caps,
										  src, srv->fb.width,
										  srv->fb.height, srv->fb.stride,
										  enc.rects, nrects,
										  srv->quality, seq);
						broadcast_packet(srv, enc.pkt_buf, plen, any_needs_keyframe);
					}
				}
			}
		}

		uint64_t now = now_ns();
		if (now - stat_t0 >= 1000000000ULL) {
			double dt = (double)(now - stat_t0) / 1e9;
			pthread_mutex_lock(&srv->stats_lock);
			srv->meas_fps = (double)srv->frames_sent_window / dt;
			srv->meas_kbps = ((double)srv->bytes_sent_window * 8.0 / 1000.0) / dt;
			srv->frames_sent_window = 0;
			srv->bytes_sent_window = 0;
			pthread_mutex_unlock(&srv->stats_lock);
			stat_t0 = now;
		}

		uint64_t elapsed = now_ns() - t0;
		if (elapsed < period_ns) {
			uint64_t rem = period_ns - elapsed;
			struct timespec req = {
				.tv_sec = (time_t)(rem / 1000000000ULL),
				.tv_nsec = (long)(rem % 1000000000ULL)
			};
			nanosleep(&req, NULL);
		}
	}

	encoder_destroy(&enc);
	return NULL;
}

/* ---- CLI & main ---- */

static void usage(const char *argv0)
{
	printf("Usage: %s [OPTIONS]\n"
	       "  --fb PATH       Framebuffer device/dump (default: /dev/xnu-fb, fallback $FB_DUMP or /dev/shm/xnu-fb.raw)\n"
	       "  --input PATH    Input event file/device (default: $INPUT_IN or /var/tmp/xnu-input)\n"
	       "  --width N       Fallback framebuffer width in pixels (default: 1280)\n"
	       "  --height N      Fallback framebuffer height in pixels (default: 800)\n"
	       "  --stride N      Fallback framebuffer stride in bytes (default: width*4)\n"
	       "  --fps N         Target frame poll rate in Hz (default: 60)\n"
	       "  --port N        HTTP/WebSocket port (default: 8080)\n"
	       "  --bind ADDR     Bind IPv4 address (default: 0.0.0.0)\n"
	       "  --quality N     JPEG quality 1..100 for libturbojpeg (default: 80)\n"
	       "  --tile N        Dirty scan tile size 32..256 (default: 64)\n"
	       "  --codec MODE    auto | jpeg | zlib | raw (default: auto)\n"
	       "  --probe         Probe available codecs and NVENC/GStreamer H.264 and exit\n"
	       "  -h, --help      Show this help\n",
	       argv0);
}

static void print_probe(const struct caps *c)
{
	printf("xnu-stream-server capability probe:\n"
	       "  libturbojpeg.so.0 : %s\n"
	       "  libjpeg.so.8      : %s\n"
	       "  libz.so.1 (zlib)  : %s\n"
	       "  libnvidia-encode  : %s (Jetson Orin/Thor uses V4L2/NvVideoEncoder; tile-delta chosen for <1 frame latency)\n"
	       "  gst-launch-1.0    : %s\n"
	       "  selected codec    : %s\n",
	       c->has_turbojpeg ? "available" : "missing",
	       c->has_libjpeg8 ? "available" : "missing",
	       c->has_zlib ? "available" : "missing",
	       c->has_nvenc ? "available" : "missing",
	       c->has_gst ? "available" : "missing",
	       codec_name(c->active_codec));
}

int main(int argc, char **argv)
{
	const char *fb_explicit = NULL;
	const char *fb_fallback = getenv("FB_DUMP");
	const char *in_path = getenv("INPUT_IN");
	const char *bind_addr = "0.0.0.0";
	uint32_t width = 1280, height = 800, stride = 0, tile = DEFAULT_TILE;
	int fps = DEFAULT_FPS, port = DEFAULT_PORT, quality = DEFAULT_QUALITY;
	enum codec_mode mode = CODEC_MODE_AUTO;
	int probe_only = 0;

	if (!fb_fallback || !fb_fallback[0])
		fb_fallback = "/dev/shm/xnu-fb.raw";
	if (!in_path || !in_path[0])
		in_path = "/var/tmp/xnu-input";

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			usage(argv[0]);
			return 0;
		} else if (!strcmp(argv[i], "--probe")) {
			probe_only = 1;
		} else if (!strcmp(argv[i], "--fb") && i + 1 < argc) {
			fb_explicit = argv[++i];
		} else if (!strcmp(argv[i], "--input") && i + 1 < argc) {
			in_path = argv[++i];
		} else if (!strcmp(argv[i], "--width") && i + 1 < argc) {
			width = (uint32_t)atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--height") && i + 1 < argc) {
			height = (uint32_t)atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--stride") && i + 1 < argc) {
			stride = (uint32_t)atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--fps") && i + 1 < argc) {
			fps = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--port") && i + 1 < argc) {
			port = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--bind") && i + 1 < argc) {
			bind_addr = argv[++i];
		} else if (!strcmp(argv[i], "--quality") && i + 1 < argc) {
			quality = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--tile") && i + 1 < argc) {
			tile = (uint32_t)atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--codec") && i + 1 < argc) {
			const char *m = argv[++i];
			if (!strcmp(m, "auto")) mode = CODEC_MODE_AUTO;
			else if (!strcmp(m, "jpeg")) mode = CODEC_MODE_JPEG;
			else if (!strcmp(m, "zlib")) mode = CODEC_MODE_ZLIB;
			else if (!strcmp(m, "raw")) mode = CODEC_MODE_RAW;
			else {
				fprintf(stderr, "unknown codec mode: %s\n", m);
				return 2;
			}
		} else {
			fprintf(stderr, "unknown or incomplete option: %s\n", argv[i]);
			usage(argv[0]);
			return 2;
		}
	}

	if (width == 0 || height == 0 || fps <= 0 || fps > 240 ||
	    port <= 0 || port > 65535 || quality < 1 || quality > 100 ||
	    tile < 16 || tile > 512) {
		fprintf(stderr, "invalid parameter range\n");
		return 2;
	}

	signal(SIGPIPE, SIG_IGN);
	signal(SIGINT, on_sig);
	signal(SIGTERM, on_sig);

	struct server_ctx srv;
	memset(&srv, 0, sizeof(srv));
	caps_init(&srv.caps, mode);
	if (probe_only) {
		print_probe(&srv.caps);
		caps_destroy(&srv.caps);
		return 0;
	}

	srv.fb.explicit_path = fb_explicit;
	srv.fb.fallback_path = fb_fallback;
	srv.fb.fd = -1;
	srv.fb.cfg_width = width;
	srv.fb.cfg_height = height;
	srv.fb.cfg_stride = stride;
	srv.cur_w = width;
	srv.cur_h = height;

	srv.port = port;
	srv.bind_addr = bind_addr;
	srv.fps = fps;
	srv.quality = quality;
	srv.tile = tile;

	pthread_mutex_init(&srv.clients_lock, NULL);
	pthread_mutex_init(&srv.stats_lock, NULL);
	pthread_mutex_init(&srv.clip_lock, NULL);

	input_init(&srv.input, in_path);

	int lfd = socket(AF_INET, SOCK_STREAM | SOCK_CLOEXEC, 0);
	if (lfd < 0) {
		perror("socket");
		caps_destroy(&srv.caps);
		return 1;
	}
	int one = 1;
	setsockopt(lfd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));

	struct sockaddr_in sa;
	memset(&sa, 0, sizeof(sa));
	sa.sin_family = AF_INET;
	sa.sin_port = htons((uint16_t)port);
	if (inet_pton(AF_INET, bind_addr, &sa.sin_addr) != 1) {
		fprintf(stderr, "invalid bind address: %s\n", bind_addr);
		close(lfd);
		caps_destroy(&srv.caps);
		return 1;
	}
	if (bind(lfd, (struct sockaddr *)&sa, sizeof(sa)) < 0) {
		perror("bind");
		close(lfd);
		caps_destroy(&srv.caps);
		return 1;
	}
	if (listen(lfd, 32) < 0) {
		perror("listen");
		close(lfd);
		caps_destroy(&srv.caps);
		return 1;
	}
	srv.listen_fd = lfd;

	int dummy_res = 0, dummy_idle = 0;
	if (fb_refresh(&srv.fb, &dummy_res, &dummy_idle) && srv.fb.width > 0 && srv.fb.height > 0) {
		srv.cur_w = srv.fb.width;
		srv.cur_h = srv.fb.height;
	}

	fprintf(stderr,
		"xnu-stream-server listening on http://%s:%d/ (codec=%s, quality=%d, fps=%d, tile=%u, fb=%s, input=%s)\n",
		bind_addr, port, codec_name(srv.caps.active_codec), quality, fps, tile,
		srv.fb.fd >= 0 ? srv.fb.active_path : (fb_explicit ? fb_explicit : fb_fallback),
		in_path);

	pthread_t cap_tid;
	if (pthread_create(&cap_tid, NULL, capture_worker, &srv) != 0) {
		perror("pthread_create(capture)");
		close(lfd);
		fb_unmap(&srv.fb);
		caps_destroy(&srv.caps);
		return 1;
	}

	while (!g_stop) {
		struct pollfd pfd = { .fd = lfd, .events = POLLIN };
		int pr = poll(&pfd, 1, 250);
		if (pr < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		if (pr == 0 || !(pfd.revents & POLLIN))
			continue;

		int cfd = accept(lfd, NULL, NULL);
		if (cfd < 0)
			continue;

		void **arg = malloc(2 * sizeof(void *));
		pthread_t tid;
		if (!arg) {
			close(cfd);
			continue;
		}
		arg[0] = &srv;
		arg[1] = (void *)(intptr_t)cfd;
		if (pthread_create(&tid, NULL, client_conn_worker, arg) != 0) {
			free(arg);
			close(cfd);
			continue;
		}
		pthread_detach(tid);
	}

	/* Shutdown active clients cleanly */
	pthread_mutex_lock(&srv.clients_lock);
	for (int i = 0; i < MAX_CLIENTS; i++) {
		if (srv.clients[i].active) {
			pthread_mutex_lock(&srv.clients[i].tx_lock);
			srv.clients[i].closing = 1;
			pthread_cond_broadcast(&srv.clients[i].tx_cond);
			pthread_mutex_unlock(&srv.clients[i].tx_lock);
			shutdown(srv.clients[i].fd, SHUT_RDWR);
		}
	}
	pthread_mutex_unlock(&srv.clients_lock);

	pthread_join(cap_tid, NULL);
	for (int wait_ms = 0; wait_ms < 500; wait_ms += 10) {
		int rem = 0;
		pthread_mutex_lock(&srv.clients_lock);
		for (int i = 0; i < MAX_CLIENTS; i++)
			if (srv.clients[i].active)
				rem++;
		pthread_mutex_unlock(&srv.clients_lock);
		if (!rem)
			break;
		struct timespec ts = { .tv_sec = 0, .tv_nsec = 10000000L };
		nanosleep(&ts, NULL);
	}
	close(lfd);
	fb_unmap(&srv.fb);
	if (srv.input.fd >= 0)
		close(srv.input.fd);
	caps_destroy(&srv.caps);
	return 0;
}
