// SPDX-License-Identifier: GPL-2.0-only
/*
 * Local 60 Hz SDL2 framebuffer viewer + HID input forwarder for hosted macOS.
 * Uses dlopen("libSDL2-2.0.so.0") so it compiles with plain cc ... -ldl (no libsdl2-dev).
 *
 * Build:
 *   cc -O2 -Wall -Wextra -o xnu-sdl-viewer xnu-sdl-viewer.c -ldl
 */
#define _POSIX_C_SOURCE 200809L
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

/* Kernel UAPI for zero-copy /dev/xnu-fb. */
struct xnu_fb_info {
	uint32_t width, height, stride, flags;
	uint64_t size, seq;
};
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

/* SDL2 ABI constants (from SDL2 2.x headers, stable across 2.0..2.30). */
#define SDL_INIT_VIDEO                0x00000020u
#define SDL_WINDOWPOS_UNDEFINED       0x1fff0000
#define SDL_WINDOW_SHOWN              0x00000004u
#define SDL_WINDOW_BORDERLESS         0x00000010u
#define SDL_WINDOW_RESIZABLE          0x00000020u
#define SDL_WINDOW_FULLSCREEN_DESKTOP 0x00001001u
#define SDL_WINDOW_ALLOW_HIGHDPI      0x00002000u
#define SDL_RENDERER_ACCELERATED      0x00000002u
#define SDL_RENDERER_PRESENTVSYNC     0x00000004u
#define SDL_PIXELFORMAT_ARGB8888      0x16362004u /* little-endian [B, G, R, A] */
#define SDL_TEXTUREACCESS_STREAMING   1

#define SDL_QUIT                      0x100u
#define SDL_WINDOWEVENT               0x200u
#define SDL_KEYDOWN                   0x300u
#define SDL_KEYUP                     0x301u
#define SDL_MOUSEMOTION               0x400u
#define SDL_MOUSEBUTTONDOWN           0x401u
#define SDL_MOUSEBUTTONUP             0x402u
#define SDL_MOUSEWHEEL                0x403u

#define SDL_WINDOWEVENT_EXPOSED       3u
#define SDL_WINDOWEVENT_RESIZED       5u
#define SDL_WINDOWEVENT_SIZE_CHANGED  6u
#define SDL_WINDOWEVENT_FOCUS_LOST    13u

#define SDL_BUTTON_LEFT               1
#define SDL_BUTTON_MIDDLE             2
#define SDL_BUTTON_RIGHT              3
#define SDL_BUTTON_X1                 4
#define SDL_BUTTON_X2                 5
#define SDL_MOUSEWHEEL_FLIPPED        1u
#define SDL_SCANCODE_F                9u
#define SDL_SCANCODE_G                10u
#define SDL_SCANCODE_LCTRL            224u
#define SDL_SCANCODE_LSHIFT           225u
#define SDL_SCANCODE_LALT             226u
#define SDL_SCANCODE_LGUI             227u
#define SDL_SCANCODE_RCTRL            228u
#define SDL_SCANCODE_RSHIFT           229u
#define SDL_SCANCODE_RALT             230u
#define SDL_SCANCODE_RGUI             231u
#define SDL_SCANCODE_AUDIOMUTE        262u
#define KMOD_CTRL                     0x00c0u
#define KMOD_ALT                      0x0300u

/* Linux evdev constants and 8-byte XnuInput record layout. */
#define EV_SYN     0u
#define EV_KEY     1u
#define EV_REL     2u
#define EV_ABS     3u
#define SYN_REPORT 0u
#define REL_X      0u
#define REL_Y      1u
#define REL_HWHEEL 6u
#define REL_WHEEL  8u
#define ABS_X      0u
#define ABS_Y      1u
#define BTN_LEFT   0x110u
#define BTN_RIGHT  0x111u
#define BTN_MIDDLE 0x112u
#define BTN_SIDE   0x113u
#define BTN_EXTRA  0x114u

#define MAX_DIRTY_BANDS        8
#define DIRTY_BAND_MERGE_GAP   16
#define HOT_FRAMES_AFTER_EVENT 30

struct xnu_ev {
	uint16_t type;
	uint16_t code;
	int32_t value;
};
_Static_assert(sizeof(struct xnu_ev) == 8, "xnu_ev must be 8 bytes");

union sdl_event {
	uint32_t type;
	uint8_t padding[56];
};

struct sdl_version {
	uint8_t major, minor, patch;
};

static inline uint32_t ev_u32(const union sdl_event *e, size_t off)
{
	uint32_t v;
	memcpy(&v, e->padding + off, sizeof(v));
	return v;
}

static inline int32_t ev_i32(const union sdl_event *e, size_t off)
{
	int32_t v;
	memcpy(&v, e->padding + off, sizeof(v));
	return v;
}

static inline float ev_f32(const union sdl_event *e, size_t off)
{
	float v;
	memcpy(&v, e->padding + off, sizeof(v));
	return v;
}

static inline uint16_t ev_u16(const union sdl_event *e, size_t off)
{
	uint16_t v;
	memcpy(&v, e->padding + off, sizeof(v));
	return v;
}

static inline uint8_t ev_u8(const union sdl_event *e, size_t off)
{
	return e->padding[off];
}

static uint64_t monotonic_ns(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (uint64_t)ts.tv_sec * 1000000000ULL + (uint64_t)ts.tv_nsec;
}

/* USB HID usage (SDL_Scancode 0..255) -> Linux KEY_* (< 0x100), matching kexts/XnuInput/XnuInput.cpp. */
static const uint8_t hid_to_linux[256] = {
	  0,   0,   0,   0,  30,  48,  46,  32,  18,  33,  34,  35,  23,  36,  37,  38,
	 50,  49,  24,  25,  16,  19,  31,  20,  22,  47,  17,  45,  21,  44,   2,   3,
	  4,   5,   6,   7,   8,   9,  10,  11,  28,   1,  14,  15,  57,  12,  13,  26,
	 27,  43,  43,  39,  40,  41,  51,  52,  53,  58,  59,  60,  61,  62,  63,  64,
	 65,  66,  67,  68,  87,  88,  99,  70, 119, 110, 102, 104, 111, 107, 109, 106,
	105, 108, 103,  69,  98,  55,  74,  78,  96,  79,  80,  81,  75,  76,  77,  71,
	 72,  73,  82,  83,  86, 127, 116, 117, 183, 184, 185, 186, 187, 188, 189, 190,
	191, 192, 193, 194, 134, 138, 130, 132, 128, 129, 131, 137, 133, 135, 136, 113,
	115, 114,   0,   0,   0, 121,   0,  89,  93, 124,  92,  94,  95,   0,   0,   0,
	122, 123,  90,  91,  85,   0,   0,   0,   0,   0,   0,   0, 111,   0,   0,   0,
	  0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
	  0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
	  0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
	  0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,   0,
	 29,  42,  56, 125,  97,  54, 100, 126, 164, 166, 165, 163, 161, 115, 114, 113,
	150, 158, 159, 128, 136, 177, 178, 176, 142, 152, 173, 140,
};

struct sdl_display_mode {
	uint32_t format;
	int w, h;
	int refresh_rate;
	void *driverdata;
};

struct sdl_rect {
	int x, y, w, h;
};

struct sdl_api {
	void *lib;
	int (*Init)(uint32_t flags);
	void (*Quit)(void);
	const char *(*GetError)(void);
	void (*GetVersion)(struct sdl_version *ver);
	int (*GetDesktopDisplayMode)(int displayIndex, struct sdl_display_mode *mode);
	void *(*CreateWindow)(const char *title, int x, int y, int w, int h, uint32_t flags);
	void (*DestroyWindow)(void *window);
	void (*GetWindowSize)(void *window, int *w, int *h);
	void (*SetWindowPosition)(void *window, int x, int y);
	void (*SetWindowSize)(void *window, int w, int h);
	int (*SetWindowFullscreen)(void *window, uint32_t flags);
	int (*SetHint)(const char *name, const char *value);
	void *(*CreateRenderer)(void *window, int index, uint32_t flags);
	void (*DestroyRenderer)(void *renderer);
	int (*RenderSetLogicalSize)(void *renderer, int w, int h);
	void (*RenderGetLogicalSize)(void *renderer, int *w, int *h);
	int (*GetRendererOutputSize)(void *renderer, int *w, int *h);
	void *(*CreateTexture)(void *renderer, uint32_t format, int access, int w, int h);
	void (*DestroyTexture)(void *texture);
	int (*UpdateTexture)(void *texture, const void *rect, const void *pixels, int pitch);
	int (*RenderClear)(void *renderer);
	int (*RenderCopy)(void *renderer, void *texture, const void *srcrect, const void *dstrect);
	void (*RenderPresent)(void *renderer);
	int (*PollEvent)(union sdl_event *event);
	int (*WaitEventTimeout)(union sdl_event *event, int timeout);
	int (*SetRelativeMouseMode)(int enabled);
	int (*ShowCursor)(int toggle);
	void (*EnableScreenSaver)(void);
	uint32_t (*GetTicks)(void);
	void (*Delay)(uint32_t ms);
	int has_precise_wheel;
};

static volatile sig_atomic_t g_stop;

static void on_sig(int sig)
{
	(void)sig;
	g_stop = 1;
}

static int load_sdl(struct sdl_api *s)
{
	s->lib = dlopen("libSDL2-2.0.so.0", RTLD_NOW | RTLD_LOCAL);
	if (!s->lib)
		s->lib = dlopen("libSDL2.so", RTLD_NOW | RTLD_LOCAL);
	if (!s->lib) {
		fprintf(stderr, "dlopen(libSDL2-2.0.so.0): %s\n", dlerror());
		return -1;
	}
#define LOAD_SYM(name)                                                       \
	do {                                                                 \
		*(void **)(&s->name) = dlsym(s->lib, "SDL_" #name);          \
		if (!s->name) {                                              \
			fprintf(stderr, "dlsym(SDL_%s): %s\n", #name, dlerror()); \
			dlclose(s->lib);                                     \
			s->lib = NULL;                                       \
			return -1;                                           \
		}                                                            \
	} while (0)
	LOAD_SYM(Init);
	LOAD_SYM(Quit);
	LOAD_SYM(GetError);
	LOAD_SYM(CreateWindow);
	LOAD_SYM(DestroyWindow);
	LOAD_SYM(GetWindowSize);
	LOAD_SYM(CreateRenderer);
	LOAD_SYM(DestroyRenderer);
	LOAD_SYM(RenderSetLogicalSize);
	LOAD_SYM(RenderGetLogicalSize);
	LOAD_SYM(CreateTexture);
	LOAD_SYM(DestroyTexture);
	LOAD_SYM(UpdateTexture);
	LOAD_SYM(RenderClear);
	LOAD_SYM(RenderCopy);
	LOAD_SYM(RenderPresent);
	LOAD_SYM(PollEvent);
	LOAD_SYM(SetRelativeMouseMode);
	LOAD_SYM(GetTicks);
	LOAD_SYM(Delay);
#undef LOAD_SYM
	*(void **)(&s->GetVersion) = dlsym(s->lib, "SDL_GetVersion");
	*(void **)(&s->ShowCursor) = dlsym(s->lib, "SDL_ShowCursor");
	*(void **)(&s->GetDesktopDisplayMode) = dlsym(s->lib, "SDL_GetDesktopDisplayMode");
	*(void **)(&s->SetWindowPosition) = dlsym(s->lib, "SDL_SetWindowPosition");
	*(void **)(&s->SetWindowSize) = dlsym(s->lib, "SDL_SetWindowSize");
	*(void **)(&s->SetWindowFullscreen) = dlsym(s->lib, "SDL_SetWindowFullscreen");
	*(void **)(&s->SetHint) = dlsym(s->lib, "SDL_SetHint");
	*(void **)(&s->GetRendererOutputSize) = dlsym(s->lib, "SDL_GetRendererOutputSize");
	*(void **)(&s->WaitEventTimeout) = dlsym(s->lib, "SDL_WaitEventTimeout");
	*(void **)(&s->EnableScreenSaver) = dlsym(s->lib, "SDL_EnableScreenSaver");

	if (s->GetVersion) {
		struct sdl_version ver = {0};
		s->GetVersion(&ver);
		if (ver.major > 2 || (ver.major == 2 && (ver.minor > 0 || ver.patch >= 18)))
			s->has_precise_wheel = 1;
	}
	return 0;
}

static int open_input(const char *path)
{
	int fd = open(path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0666);
	if (fd < 0)
		fprintf(stderr, "warning: cannot open input %s: %s\n", path, strerror(errno));
	return fd;
}

static void write_events(int *in_fd, const char *in_path, const struct xnu_ev *evs, size_t count)
{
	if (!count)
		return;
	if (*in_fd < 0) {
		*in_fd = open(in_path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC, 0666);
		if (*in_fd < 0)
			return;
	}
	const uint8_t *p = (const uint8_t *)evs;
	size_t rem = count * sizeof(*evs);
	while (rem > 0) {
		ssize_t n = write(*in_fd, p, rem);
		if (n < 0) {
			if (errno == EINTR)
				continue;
			break;
		}
		p += (size_t)n;
		rem -= (size_t)n;
	}
}

static int32_t scale_coord(int32_t v, int dim)
{
	if (dim <= 1)
		return 0;
	if (v < 0)
		v = 0;
	if (v >= dim)
		v = dim - 1;
	return (int32_t)(((int64_t)v * 32767) / (dim - 1));
}

static uint16_t map_scancode(uint32_t sc, int swap_alt_cmd)
{
	if (swap_alt_cmd) {
		if (sc == SDL_SCANCODE_LALT)
			sc = SDL_SCANCODE_LGUI;
		else if (sc == SDL_SCANCODE_LGUI)
			sc = SDL_SCANCODE_LALT;
		else if (sc == SDL_SCANCODE_RALT)
			sc = SDL_SCANCODE_RGUI;
		else if (sc == SDL_SCANCODE_RGUI)
			sc = SDL_SCANCODE_RALT;
	}
	if (sc < 256u)
		return hid_to_linux[sc];
	if (sc == SDL_SCANCODE_AUDIOMUTE)
		return 113u; /* KEY_MUTE */
	return 0;
}

static uint16_t map_button(uint8_t btn)
{
	switch (btn) {
	case SDL_BUTTON_LEFT:   return BTN_LEFT;
	case SDL_BUTTON_RIGHT:  return BTN_RIGHT;
	case SDL_BUTTON_MIDDLE: return BTN_MIDDLE;
	case SDL_BUTTON_X1:     return BTN_SIDE;
	case SDL_BUTTON_X2:     return BTN_EXTRA;
	default:                return 0;
	}
}

struct viewer_input {
	int in_fd;
	const char *in_path;
	void *win;
	int fullscreen;
	int rel_grab;
	int suppress_g_up;
	int suppress_f_up;
	int swap_alt_cmd;
	int natural_scroll;
	float scroll_scale;
	float wheel_acc_x;
	float wheel_acc_y;
	uint8_t held_mods; /* bits 0..7: LCTRL, LSHIFT, LALT, LGUI, RCTRL, RSHIFT, RALT, RGUI */
};

static uint8_t mod_bit(uint32_t sc)
{
	if (sc >= SDL_SCANCODE_LCTRL && sc <= SDL_SCANCODE_RGUI)
		return (uint8_t)(1u << (sc - SDL_SCANCODE_LCTRL));
	return 0;
}

static void release_held_mods(struct viewer_input *vi)
{
	struct xnu_ev rel[9];
	size_t n = 0;
	for (uint32_t i = 0; i < 8u; i++) {
		if (vi->held_mods & (1u << i)) {
			uint16_t code = map_scancode(SDL_SCANCODE_LCTRL + i, vi->swap_alt_cmd);
			if (code)
				rel[n++] = (struct xnu_ev){ EV_KEY, code, 0 };
		}
	}
	if (n) {
		rel[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		write_events(&vi->in_fd, vi->in_path, rel, n);
	}
	vi->held_mods = 0;
}

static void flush_motion(struct viewer_input *vi, int coord_w, int coord_h,
			 int *has_abs, int abs_x, int abs_y,
			 int32_t *rel_dx, int32_t *rel_dy)
{
	struct xnu_ev out[4];
	size_t n = 0;

	if (*rel_dx || *rel_dy) {
		if (*rel_dx)
			out[n++] = (struct xnu_ev){ EV_REL, REL_X, *rel_dx };
		if (*rel_dy)
			out[n++] = (struct xnu_ev){ EV_REL, REL_Y, *rel_dy };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		write_events(&vi->in_fd, vi->in_path, out, n);
		*rel_dx = 0;
		*rel_dy = 0;
		n = 0;
	}
	if (*has_abs) {
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_X, scale_coord(abs_x, coord_w) };
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, scale_coord(abs_y, coord_h) };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		write_events(&vi->in_fd, vi->in_path, out, n);
		*has_abs = 0;
	}
}

static void handle_event(const struct sdl_api *sdl, const union sdl_event *e, int coord_w, int coord_h,
			 struct viewer_input *vi)
{
	struct xnu_ev out[4];
	size_t n = 0;

	switch (e->type) {
	case SDL_MOUSEMOTION: {
		if (vi->rel_grab) {
			int32_t dx = ev_i32(e, 28);
			int32_t dy = ev_i32(e, 32);
			if (!dx && !dy)
				return;
			if (dx)
				out[n++] = (struct xnu_ev){ EV_REL, REL_X, dx };
			if (dy)
				out[n++] = (struct xnu_ev){ EV_REL, REL_Y, dy };
			out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
			break;
		}
		int32_t x = ev_i32(e, 20);
		int32_t y = ev_i32(e, 24);
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_X, scale_coord(x, coord_w) };
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, scale_coord(y, coord_h) };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_MOUSEBUTTONDOWN:
	case SDL_MOUSEBUTTONUP: {
		uint16_t code = map_button(ev_u8(e, 16));
		if (!code)
			return;
		int32_t down = (e->type == SDL_MOUSEBUTTONDOWN) ? 1 : 0;
		if (!vi->rel_grab) {
			int32_t x = ev_i32(e, 20);
			int32_t y = ev_i32(e, 24);
			out[n++] = (struct xnu_ev){ EV_ABS, ABS_X, scale_coord(x, coord_w) };
			out[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, scale_coord(y, coord_h) };
		}
		out[n++] = (struct xnu_ev){ EV_KEY, code, down };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_MOUSEWHEEL: {
		float fx = (float)ev_i32(e, 16);
		float fy = (float)ev_i32(e, 20);
		uint32_t dir = ev_u32(e, 24);
		if (sdl->has_precise_wheel) {
			float px = ev_f32(e, 28);
			float py = ev_f32(e, 32);
			if (px == px && px > -1000.0f && px < 1000.0f && (px != 0.0f || fx == 0.0f))
				fx = px;
			if (py == py && py > -1000.0f && py < 1000.0f && (py != 0.0f || fy == 0.0f))
				fy = py;
		}
		if (dir == SDL_MOUSEWHEEL_FLIPPED) {
			fx = -fx;
			fy = -fy;
		}
		if (vi->natural_scroll) {
			fx = -fx;
			fy = -fy;
		}
		vi->wheel_acc_x += fx * vi->scroll_scale;
		vi->wheel_acc_y += fy * vi->scroll_scale;
		int32_t wx = (int32_t)vi->wheel_acc_x;
		int32_t wy = (int32_t)vi->wheel_acc_y;
		vi->wheel_acc_x -= (float)wx;
		vi->wheel_acc_y -= (float)wy;
		if (!wx && !wy)
			return;
		if (wy)
			out[n++] = (struct xnu_ev){ EV_REL, REL_WHEEL, wy };
		if (wx)
			out[n++] = (struct xnu_ev){ EV_REL, REL_HWHEEL, wx };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_KEYDOWN:
	case SDL_KEYUP: {
		if (ev_u8(e, 13) != 0) /* key.repeat */
			return;
		uint32_t sc = ev_u32(e, 16);
		uint16_t mod = ev_u16(e, 24);
		int32_t down = (e->type == SDL_KEYDOWN) ? 1 : 0;

		if (down && sc == SDL_SCANCODE_G && (mod & KMOD_CTRL) && (mod & KMOD_ALT)) {
			release_held_mods(vi);
			vi->rel_grab = !vi->rel_grab;
			vi->suppress_g_up = 1;
			if (sdl->SetRelativeMouseMode(vi->rel_grab) != 0)
				fprintf(stderr, "SDL_SetRelativeMouseMode(%d): %s\n", vi->rel_grab, sdl->GetError());
			else
				fprintf(stderr, "xnu-sdl-viewer: relative mouse grab %s (Ctrl+Alt+G to toggle)\n",
					vi->rel_grab ? "ON" : "OFF");
			return;
		}
		if (!down && sc == SDL_SCANCODE_G && vi->suppress_g_up) {
			vi->suppress_g_up = 0;
			return;
		}

		if (down && sc == SDL_SCANCODE_F && (mod & KMOD_CTRL) && (mod & KMOD_ALT) &&
		    sdl->SetWindowFullscreen && vi->win) {
			release_held_mods(vi);
			vi->fullscreen = !vi->fullscreen;
			vi->suppress_f_up = 1;
			sdl->SetWindowFullscreen(vi->win, vi->fullscreen ? SDL_WINDOW_FULLSCREEN_DESKTOP : 0u);
			return;
		}
		if (!down && sc == SDL_SCANCODE_F && vi->suppress_f_up) {
			vi->suppress_f_up = 0;
			return;
		}

		uint8_t mb = mod_bit(sc);
		if (mb)
			vi->held_mods = down ? (uint8_t)(vi->held_mods | mb) : (uint8_t)(vi->held_mods & ~mb);

		uint16_t code = map_scancode(sc, vi->swap_alt_cmd);
		if (!code)
			return;
		out[n++] = (struct xnu_ev){ EV_KEY, code, down };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	default:
		return;
	}
	write_events(&vi->in_fd, vi->in_path, out, n);
}

static void get_coord_space(const struct sdl_api *sdl, void *win, void *ren,
			    int fb_w, int fb_h, int *out_w, int *out_h)
{
	int w = 0, h = 0;
	sdl->RenderGetLogicalSize(ren, &w, &h);
	if (w <= 0 || h <= 0)
		sdl->GetWindowSize(win, &w, &h);
	*out_w = (w > 0) ? w : fb_w;
	*out_h = (h > 0) ? h : fb_h;
}

static int probe_dev_fb(const char *path, int *fd_out, struct xnu_fb_info *info_out)
{
	int fd = open(path, O_RDONLY | O_CLOEXEC);
	if (fd < 0)
		return -1;
	struct xnu_fb_info info = {0};
	if (ioctl(fd, XNU_FB_GET_INFO, &info) < 0 || info.width == 0 || info.height == 0 || info.size == 0) {
		close(fd);
		return -1;
	}
	*fd_out = fd;
	*info_out = info;
	return 0;
}

static void map_dev_fb(int fb_fd, const struct xnu_fb_info *info,
		       void **fb_map, size_t *fb_map_span, size_t *fb_single_bytes,
		       const struct xnu_fb_ctrl **fb_ctrl, size_t *fb_buf_stride)
{
	size_t single_sz = (size_t)info->size;
	*fb_single_bytes = single_sz;
	*fb_ctrl = NULL;
	*fb_buf_stride = 0;
	*fb_map = NULL;
	*fb_map_span = 0;

	if ((info->flags & XNU_FB_FLAG_DOUBLE_BUF) && single_sz > 0) {
		size_t stride = (single_sz + 0x3ffful) & ~(size_t)0x3ffful;
		long pgsz = sysconf(_SC_PAGESIZE);
		size_t ctrl_page = (pgsz > 0) ? (size_t)pgsz : 4096u;
		size_t span = 2u * stride + ctrl_page;
		void *m = mmap(NULL, span, PROT_READ, MAP_SHARED, fb_fd, 0);
		if (m != MAP_FAILED) {
			const struct xnu_fb_ctrl *c = (const struct xnu_fb_ctrl *)((const uint8_t *)m + 2u * stride);
			if (__atomic_load_n(&c->magic, __ATOMIC_RELAXED) == XNU_FB_CTRL_MAGIC &&
			    c->buf_stride == stride) {
				*fb_map = m;
				*fb_map_span = span;
				*fb_ctrl = c;
				*fb_buf_stride = stride;
				return;
			}
			munmap(m, span);
		}
	}

	if (single_sz > 0) {
		void *m = mmap(NULL, single_sz, PROT_READ, MAP_SHARED, fb_fd, 0);
		if (m != MAP_FAILED) {
			*fb_map = m;
			*fb_map_span = single_sz;
		} else {
			fprintf(stderr, "mmap(/dev/xnu-fb): %s\n", strerror(errno));
		}
	}
}

static void refresh_fb_map(const char *fb_path, int is_dev_fb,
			   size_t *fb_single_bytes, size_t *fb_map_span,
			   int *fb_fd, void **fb_map,
			   const struct xnu_fb_ctrl **fb_ctrl, size_t *fb_buf_stride)
{
	if (is_dev_fb) {
		if (*fb_fd < 0) {
			struct xnu_fb_info info = {0};
			if (probe_dev_fb(fb_path, fb_fd, &info) < 0)
				return;
			map_dev_fb(*fb_fd, &info, fb_map, fb_map_span, fb_single_bytes, fb_ctrl, fb_buf_stride);
			return;
		}
		if (!*fb_map && *fb_single_bytes > 0) {
			struct xnu_fb_info info = {0};
			if (ioctl(*fb_fd, XNU_FB_GET_INFO, &info) == 0 && info.size > 0)
				map_dev_fb(*fb_fd, &info, fb_map, fb_map_span, fb_single_bytes, fb_ctrl, fb_buf_stride);
		}
		return;
	}

	struct stat st;
	if (*fb_fd < 0) {
		*fb_fd = open(fb_path, O_RDONLY | O_CLOEXEC);
		if (*fb_fd < 0)
			return;
	}
	if (fstat(*fb_fd, &st) < 0) {
		if (*fb_map) {
			munmap(*fb_map, *fb_map_span);
			*fb_map = NULL;
		}
		close(*fb_fd);
		*fb_fd = -1;
		return;
	}
	if ((size_t)st.st_size < *fb_single_bytes) {
		if (*fb_map) {
			munmap(*fb_map, *fb_map_span);
			*fb_map = NULL;
		}
		return;
	}
	if (!*fb_map) {
		void *m = mmap(NULL, *fb_single_bytes, PROT_READ, MAP_SHARED, *fb_fd, 0);
		if (m != MAP_FAILED) {
			*fb_map = m;
			*fb_map_span = *fb_single_bytes;
		}
	}
}

struct dirty_band {
	int y0, y1; /* inclusive row range */
};

static int scan_dirty_bands_range(const uint8_t *src, const uint8_t *shadow, int width, int y_start, int y_end,
				  uint32_t stride, struct dirty_band bands[MAX_DIRTY_BANDS])
{
	const size_t row_bytes = (size_t)width * 4u;
	int nbands = 0;
	for (int y = y_start; y < y_end; y++) {
		size_t off = (size_t)y * (size_t)stride;
		if (memcmp(src + off, shadow + off, row_bytes) == 0)
			continue;
		if (nbands > 0 && y - bands[nbands - 1].y1 <= DIRTY_BAND_MERGE_GAP) {
			bands[nbands - 1].y1 = y;
		} else if (nbands < MAX_DIRTY_BANDS) {
			bands[nbands++] = (struct dirty_band){ y, y };
		} else {
			/* Collapse into last band if too fragmented. */
			bands[MAX_DIRTY_BANDS - 1].y1 = y;
		}
	}
	return nbands;
}

static int scan_dirty_bands(const uint8_t *src, const uint8_t *shadow, int width, int height,
			    uint32_t stride, struct dirty_band bands[MAX_DIRTY_BANDS])
{
	return scan_dirty_bands_range(src, shadow, width, 0, height, stride, bands);
}

static int probe_idle_slice(const uint8_t *src, const uint8_t *shadow, int width, int height,
			    uint32_t stride, int phase)
{
	const size_t row_bytes = (size_t)width * 4u;
	for (int y = phase; y < height; y += 4) {
		size_t off = (size_t)y * (size_t)stride;
		if (memcmp(src + off, shadow + off, row_bytes) != 0)
			return 1;
	}
	return 0;
}

static int env_truthy(const char *name)
{
	const char *v = getenv(name);
	return v && (v[0] == '1' || v[0] == 't' || v[0] == 'T' || v[0] == 'y' || v[0] == 'Y');
}

static void usage(const char *argv0)
{
	printf("Usage: %s [OPTIONS]\n"
	       "  --fb PATH          Framebuffer device/dump (default: /dev/xnu-fb, fallback: $FB_DUMP or /dev/shm/xnu-fb.raw)\n"
	       "  --input PATH       Input event file (default: $INPUT_IN or /var/tmp/xnu-input)\n"
	       "  --width N          Framebuffer width in pixels (default: auto or 1280)\n"
	       "  --height N         Framebuffer height in pixels (default: auto or 800)\n"
	       "  --fps N            Target refresh rate in Hz (default: 60)\n"
	       "  --fullscreen       Open in desktop fullscreen mode\n"
	       "  --vsync            Block RenderPresent on display vblank (or $XNU_SDL_VSYNC=1)\n"
	       "  --swap-alt-cmd     Swap Alt and Super/Command keys for macOS ergonomics (or $XNU_SWAP_ALT_CMD=1)\n"
	       "  --natural-scroll   Invert mouse wheel direction (or $XNU_NATURAL_SCROLL=1)\n"
	       "  --scroll-scale F   Multiply wheel delta by F (default: 1.0 or $XNU_SCROLL_SCALE)\n"
	       "  --scale-quality Q  SDL render scale quality: 0=nearest, 1=linear, 2=best (default: 1 or $XNU_SCALE_QUALITY)\n"
	       "  -h, --help         Show this help\n",
	       argv0);
}

int main(int argc, char **argv)
{
	const char *env_fb = getenv("FB_DUMP");
	const char *fallback_fb = (env_fb && env_fb[0]) ? env_fb : "/dev/shm/xnu-fb.raw";
	const char *fb_path = NULL;
	const char *in_path = getenv("INPUT_IN");
	const char *scale_quality = getenv("XNU_SCALE_QUALITY");
	const char *env_scroll = getenv("XNU_SCROLL_SCALE");
	int width = 1280, height = 800, fps = 60, fullscreen = 0;
	int vsync = env_truthy("XNU_SDL_VSYNC");
	int user_fb = 0, user_width = 0, user_height = 0;
	int swap_alt_cmd = env_truthy("XNU_SWAP_ALT_CMD");
	int natural_scroll = env_truthy("XNU_NATURAL_SCROLL");
	float scroll_scale = (env_scroll && env_scroll[0]) ? (float)atof(env_scroll) : 1.0f;

	if (!in_path || !in_path[0])
		in_path = "/var/tmp/xnu-input";
	if (!scale_quality || !scale_quality[0])
		scale_quality = "1";

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			usage(argv[0]);
			return 0;
		} else if (!strcmp(argv[i], "--fullscreen")) {
			fullscreen = 1;
		} else if (!strcmp(argv[i], "--vsync")) {
			vsync = 1;
		} else if (!strcmp(argv[i], "--swap-alt-cmd")) {
			swap_alt_cmd = 1;
		} else if (!strcmp(argv[i], "--natural-scroll")) {
			natural_scroll = 1;
		} else if (!strcmp(argv[i], "--scroll-scale") && i + 1 < argc) {
			scroll_scale = (float)atof(argv[++i]);
		} else if (!strcmp(argv[i], "--scale-quality") && i + 1 < argc) {
			scale_quality = argv[++i];
		} else if (!strcmp(argv[i], "--fb") && i + 1 < argc) {
			fb_path = argv[++i];
			user_fb = 1;
		} else if (!strcmp(argv[i], "--input") && i + 1 < argc) {
			in_path = argv[++i];
		} else if (!strcmp(argv[i], "--width") && i + 1 < argc) {
			width = atoi(argv[++i]);
			user_width = 1;
		} else if (!strcmp(argv[i], "--height") && i + 1 < argc) {
			height = atoi(argv[++i]);
			user_height = 1;
		} else if (!strcmp(argv[i], "--fps") && i + 1 < argc) {
			fps = atoi(argv[++i]);
		} else {
			fprintf(stderr, "unknown or incomplete option: %s\n", argv[i]);
			usage(argv[0]);
			return 2;
		}
	}

	if (width <= 0 || height <= 0 || fps <= 0 || fps > 240) {
		fprintf(stderr, "invalid geometry/fps: %dx%d @ %d Hz\n", width, height, fps);
		return 2;
	}
	if (!(scroll_scale > 0.05f && scroll_scale <= 20.0f))
		scroll_scale = 1.0f;

	int fb_fd = -1;
	int is_dev_fb = 0;
	struct xnu_fb_info fb_info = {0};
	size_t fb_single_bytes = 0;
	size_t fb_map_span = 0;
	size_t fb_buf_stride = 0;
	uint32_t fb_stride = 0;
	void *fb_map = NULL;
	const struct xnu_fb_ctrl *fb_ctrl = NULL;

	if (!user_fb) {
		if (probe_dev_fb("/dev/xnu-fb", &fb_fd, &fb_info) == 0) {
			fb_path = "/dev/xnu-fb";
			is_dev_fb = 1;
		} else {
			fb_path = fallback_fb;
		}
	} else {
		struct stat st;
		if (!strcmp(fb_path, "/dev/xnu-fb") || !(stat(fb_path, &st) == 0 && S_ISREG(st.st_mode))) {
			if (probe_dev_fb(fb_path, &fb_fd, &fb_info) == 0)
				is_dev_fb = 1;
			else if (!strcmp(fb_path, "/dev/xnu-fb"))
				fb_path = fallback_fb;
		}
	}

	if (is_dev_fb) {
		if (!user_width && fb_info.width > 0)
			width = (int)fb_info.width;
		if (!user_height && fb_info.height > 0)
			height = (int)fb_info.height;
		fb_stride = fb_info.stride ? fb_info.stride : (uint32_t)width * 4u;
		map_dev_fb(fb_fd, &fb_info, &fb_map, &fb_map_span, &fb_single_bytes, &fb_ctrl, &fb_buf_stride);
	} else {
		fb_stride = (uint32_t)width * 4u;
		fb_single_bytes = (size_t)width * (size_t)height * 4u;
		fb_map_span = fb_single_bytes;
	}

	signal(SIGINT, on_sig);
	signal(SIGTERM, on_sig);

	struct sdl_api sdl = {0};
	if (load_sdl(&sdl) < 0)
		return 1;

	/*
	 * Prevent SDL2 from inhibiting org.gnome.ScreenSaver over D-Bus every 30 s
	 * (bare Xorg has no GNOME Shell and DPMS/blanking is already disabled via xset).
	 */
	if (sdl.SetHint) {
		sdl.SetHint("SDL_VIDEO_ALLOW_SCREENSAVER", "1");
		sdl.SetHint("SDL_RENDER_SCALE_QUALITY", scale_quality);
	}

	if (sdl.Init(SDL_INIT_VIDEO) != 0) {
		fprintf(stderr, "SDL_Init: %s\n", sdl.GetError());
		dlclose(sdl.lib);
		return 1;
	}
	if (sdl.EnableScreenSaver)
		sdl.EnableScreenSaver();

	int win_x = SDL_WINDOWPOS_UNDEFINED, win_y = SDL_WINDOWPOS_UNDEFINED;
	int win_w = width, win_h = height;
	struct sdl_display_mode dm = {0};
	if (fullscreen && sdl.GetDesktopDisplayMode && sdl.GetDesktopDisplayMode(0, &dm) == 0 &&
	    dm.w > 0 && dm.h > 0) {
		win_x = 0;
		win_y = 0;
		win_w = dm.w;
		win_h = dm.h;
	}

	uint32_t win_flags = SDL_WINDOW_SHOWN | SDL_WINDOW_ALLOW_HIGHDPI |
			     (fullscreen ? (SDL_WINDOW_FULLSCREEN_DESKTOP | SDL_WINDOW_BORDERLESS)
					 : SDL_WINDOW_RESIZABLE);
	void *win = sdl.CreateWindow("xnulinux", win_x, win_y, win_w, win_h, win_flags);
	if (!win) {
		fprintf(stderr, "SDL_CreateWindow: %s\n", sdl.GetError());
		sdl.Quit();
		dlclose(sdl.lib);
		return 1;
	}
	if (fullscreen) {
		if (sdl.SetWindowPosition)
			sdl.SetWindowPosition(win, 0, 0);
		if (sdl.SetWindowSize && dm.w > 0 && dm.h > 0)
			sdl.SetWindowSize(win, dm.w, dm.h);
	}

	uint32_t ren_flags = SDL_RENDERER_ACCELERATED | (vsync ? SDL_RENDERER_PRESENTVSYNC : 0u);
	void *ren = sdl.CreateRenderer(win, -1, ren_flags);
	if (!ren)
		ren = sdl.CreateRenderer(win, -1, 0);
	if (!ren) {
		fprintf(stderr, "SDL_CreateRenderer: %s\n", sdl.GetError());
		sdl.DestroyWindow(win);
		sdl.Quit();
		dlclose(sdl.lib);
		return 1;
	}
	sdl.RenderSetLogicalSize(ren, width, height);

	void *tex = sdl.CreateTexture(ren, SDL_PIXELFORMAT_ARGB8888, SDL_TEXTUREACCESS_STREAMING, width, height);
	if (!tex) {
		fprintf(stderr, "SDL_CreateTexture: %s\n", sdl.GetError());
		sdl.DestroyRenderer(ren);
		sdl.DestroyWindow(win);
		sdl.Quit();
		dlclose(sdl.lib);
		return 1;
	}

	struct viewer_input vi = {
		.in_fd = open_input(in_path),
		.in_path = in_path,
		.win = win,
		.fullscreen = fullscreen,
		.rel_grab = 0,
		.suppress_g_up = 0,
		.suppress_f_up = 0,
		.swap_alt_cmd = swap_alt_cmd,
		.natural_scroll = natural_scroll,
		.scroll_scale = scroll_scale,
		.wheel_acc_x = 0.0f,
		.wheel_acc_y = 0.0f,
		.held_mods = 0,
	};

	const uint64_t period_ns = 1000000000ULL / (uint64_t)fps;
	uint64_t next_frame_ns = monotonic_ns();
	uint64_t last_seq = fb_info.seq;
	uint64_t last_ctrl_seq = 0;
	unsigned ioctl_div = 0;
	uint8_t *shadow = NULL;
	size_t shadow_bytes = 0;
	int force_full = 1;
	int hot_frames = HOT_FRAMES_AFTER_EVENT;
	int idle_phase = 0;
	int coord_w = width, coord_h = height;
	int need_coord_refresh = 1;
	int has_pending_ev = 0;
	union sdl_event pending_ev;

	while (!g_stop) {
		if (need_coord_refresh) {
			get_coord_space(&sdl, win, ren, width, height, &coord_w, &coord_h);
			need_coord_refresh = 0;
		}

		int has_abs = 0, abs_x = 0, abs_y = 0;
		int32_t rel_dx = 0, rel_dy = 0;
		int got_input = 0;
		union sdl_event ev;
		for (;;) {
			if (has_pending_ev) {
				ev = pending_ev;
				has_pending_ev = 0;
			} else if (!sdl.PollEvent(&ev)) {
				break;
			}
			if (ev.type == SDL_QUIT) {
				g_stop = 1;
				break;
			}
			if (ev.type == SDL_WINDOWEVENT) {
				uint8_t wev = ev_u8(&ev, 12);
				if (wev == SDL_WINDOWEVENT_FOCUS_LOST) {
					flush_motion(&vi, coord_w, coord_h, &has_abs, abs_x, abs_y, &rel_dx, &rel_dy);
					release_held_mods(&vi);
				}
				if (wev == SDL_WINDOWEVENT_EXPOSED ||
				    wev == SDL_WINDOWEVENT_RESIZED ||
				    wev == SDL_WINDOWEVENT_SIZE_CHANGED) {
					force_full = 1;
					need_coord_refresh = 1;
				}
				continue;
			}
			got_input = 1;
			if (ev.type == SDL_MOUSEMOTION) {
				if (vi.rel_grab) {
					rel_dx += ev_i32(&ev, 28);
					rel_dy += ev_i32(&ev, 32);
				} else {
					abs_x = ev_i32(&ev, 20);
					abs_y = ev_i32(&ev, 24);
					has_abs = 1;
				}
				continue;
			}
			flush_motion(&vi, coord_w, coord_h, &has_abs, abs_x, abs_y, &rel_dx, &rel_dy);
			handle_event(&sdl, &ev, coord_w, coord_h, &vi);
		}
		flush_motion(&vi, coord_w, coord_h, &has_abs, abs_x, abs_y, &rel_dx, &rel_dy);
		if (got_input)
			hot_frames = HOT_FRAMES_AFTER_EVENT;
		if (g_stop)
			break;

		uint64_t now = monotonic_ns();
		if (now >= next_frame_ns) {
			next_frame_ns += period_ns;
			if (now >= next_frame_ns + period_ns)
				next_frame_ns = now + period_ns;

			int seq_changed = 0;
			uint64_t ctrl_seq = fb_ctrl ? __atomic_load_n(&fb_ctrl->seq, __ATOMIC_ACQUIRE) : 0;
			int need_ioctl = is_dev_fb && fb_fd >= 0 &&
				(!fb_ctrl || ctrl_seq == 0 || (++ioctl_div % 60u) == 0u);
			if (need_ioctl && ioctl(fb_fd, XNU_FB_GET_INFO, &fb_info) == 0 && fb_info.size > 0) {
				if (!fb_ctrl && fb_info.seq != last_seq) {
					last_seq = fb_info.seq;
					seq_changed = 1;
					hot_frames = HOT_FRAMES_AFTER_EVENT;
				}
				uint32_t new_stride = fb_info.stride ? fb_info.stride : (uint32_t)width * 4u;
				if ((size_t)fb_info.size != fb_single_bytes) {
					if (fb_map) {
						munmap(fb_map, fb_map_span);
						fb_map = NULL;
						fb_ctrl = NULL;
						fb_map_span = 0;
						fb_buf_stride = 0;
					}
					fb_single_bytes = (size_t)fb_info.size;
					force_full = 1;
				}
				fb_stride = new_stride;
				if (!user_width && !user_height && fb_info.width > 0 && fb_info.height > 0 &&
				    ((int)fb_info.width != width || (int)fb_info.height != height)) {
					width = (int)fb_info.width;
					height = (int)fb_info.height;
					void *new_tex = sdl.CreateTexture(ren, SDL_PIXELFORMAT_ARGB8888,
									  SDL_TEXTUREACCESS_STREAMING, width, height);
					if (new_tex) {
						sdl.DestroyTexture(tex);
						tex = new_tex;
						sdl.RenderSetLogicalSize(ren, width, height);
						need_coord_refresh = 1;
						force_full = 1;
					}
				}
			}

			refresh_fb_map(fb_path, is_dev_fb, &fb_single_bytes, &fb_map_span,
				       &fb_fd, &fb_map, &fb_ctrl, &fb_buf_stride);
			ctrl_seq = fb_ctrl ? __atomic_load_n(&fb_ctrl->seq, __ATOMIC_ACQUIRE) : 0;
			if (fb_map && fb_single_bytes >= (size_t)height * (size_t)fb_stride) {
				if (shadow_bytes != fb_single_bytes) {
					uint8_t *ns = realloc(shadow, fb_single_bytes);
					if (ns) {
						shadow = ns;
						shadow_bytes = fb_single_bytes;
					} else {
						free(shadow);
						shadow = NULL;
						shadow_bytes = 0;
					}
					force_full = 1;
				}

				struct dirty_band bands[MAX_DIRTY_BANDS];
				int nbands = 0;
				const uint8_t *src = (const uint8_t *)fb_map;

				if (fb_ctrl && ctrl_seq > 0) {
					if (force_full || ctrl_seq != last_ctrl_seq) {
						uint64_t committed_seq = ctrl_seq;
						for (int attempt = 0; attempt < 2; attempt++) {
							uint64_t s1 = __atomic_load_n(&fb_ctrl->seq, __ATOMIC_ACQUIRE);
							uint32_t act = s1 ? (__atomic_load_n(&fb_ctrl->active_buf, __ATOMIC_ACQUIRE) & 1u) : 0u;
							uint32_t dy0 = __atomic_load_n(&fb_ctrl->dirty_y0, __ATOMIC_RELAXED);
							uint32_t dy1 = __atomic_load_n(&fb_ctrl->dirty_y1, __ATOMIC_RELAXED);
							src = (const uint8_t *)fb_map + (size_t)act * fb_buf_stride;
							const int seq_step = (!force_full && shadow && attempt == 0 && s1 == last_ctrl_seq + 1);
							if (force_full || !shadow) {
								bands[0] = (struct dirty_band){ 0, height - 1 };
								nbands = 1;
							} else if (seq_step) {
								if (dy0 >= dy1) {
									nbands = 0;
								} else {
									int y0 = (dy0 < (uint32_t)height) ? (int)dy0 : 0;
									int y1 = (dy1 <= (uint32_t)height) ? (int)dy1 : height;
									nbands = scan_dirty_bands_range(src, shadow, width, y0, y1, fb_stride, bands);
								}
							} else {
								nbands = scan_dirty_bands(src, shadow, width, height, fb_stride, bands);
							}
							if (nbands > 0 && shadow) {
								const size_t row_bytes = (size_t)width * 4u;
								for (int bi = 0; bi < nbands; bi++) {
									int y0 = bands[bi].y0;
									int y1 = bands[bi].y1;
									size_t band_off = (size_t)y0 * (size_t)fb_stride;
									if ((size_t)fb_stride == row_bytes) {
										memcpy(shadow + band_off, src + band_off,
										       (size_t)(y1 - y0 + 1) * row_bytes);
									} else {
										for (int y = y0; y <= y1; y++) {
											size_t off = (size_t)y * (size_t)fb_stride;
											memcpy(shadow + off, src + off, row_bytes);
										}
									}
								}
							}
							uint64_t s2 = __atomic_load_n(&fb_ctrl->seq, __ATOMIC_ACQUIRE);
							committed_seq = s1;
							if (seq_step && s2 != s1) {
								force_full = 1;
								continue;
							}
							if (s2 - s1 < 2)
								break;
							force_full = 1;
						}
						last_ctrl_seq = committed_seq;
						last_seq = committed_seq;
						if (nbands > 0) {
							for (int bi = 0; bi < nbands; bi++) {
								int y0 = bands[bi].y0;
								int y1 = bands[bi].y1;
								size_t band_off = (size_t)y0 * (size_t)fb_stride;
								const uint8_t *upload_src = shadow ? (shadow + band_off) : (src + band_off);
								struct sdl_rect rect = { 0, y0, width, y1 - y0 + 1 };
								sdl.UpdateTexture(tex, &rect, upload_src, (int)fb_stride);
							}
							sdl.RenderClear(ren);
							sdl.RenderCopy(ren, tex, NULL, NULL);
							sdl.RenderPresent(ren);
							force_full = 0;
						} else if (force_full) {
							force_full = 0;
						}
					}
				} else {
					if (force_full || !shadow) {
						bands[0] = (struct dirty_band){ 0, height - 1 };
						nbands = 1;
					} else if (hot_frames > 0 || seq_changed) {
						nbands = scan_dirty_bands(src, shadow, width, height, fb_stride, bands);
						if (nbands > 0)
							hot_frames = HOT_FRAMES_AFTER_EVENT;
						else if (hot_frames > 0)
							hot_frames--;
					} else {
						/*
						 * Idle mode: sample 1/4 of rows per tick (interleaved) to cut idle
						 * memory bandwidth 4x. On any single changed pixel, promote immediately
						 * to a full dirty-band scan in the same frame and re-arm 60 Hz hot scan.
						 */
						if (probe_idle_slice(src, shadow, width, height, fb_stride, idle_phase)) {
							nbands = scan_dirty_bands(src, shadow, width, height, fb_stride, bands);
							hot_frames = HOT_FRAMES_AFTER_EVENT;
						}
						idle_phase = (idle_phase + 1) & 3;
					}

					if (nbands > 0) {
						const size_t row_bytes = (size_t)width * 4u;
						for (int bi = 0; bi < nbands; bi++) {
							int y0 = bands[bi].y0;
							int y1 = bands[bi].y1;
							size_t band_off = (size_t)y0 * (size_t)fb_stride;
							const uint8_t *upload_src = src + band_off;
							if (shadow) {
								if ((size_t)fb_stride == row_bytes) {
									memcpy(shadow + band_off, src + band_off,
									       (size_t)(y1 - y0 + 1) * row_bytes);
								} else {
									for (int y = y0; y <= y1; y++) {
										size_t off = (size_t)y * (size_t)fb_stride;
										memcpy(shadow + off, src + off, row_bytes);
									}
								}
								upload_src = shadow + band_off;
							}
							struct sdl_rect rect = { 0, y0, width, y1 - y0 + 1 };
							sdl.UpdateTexture(tex, &rect, upload_src, (int)fb_stride);
						}
						sdl.RenderClear(ren);
						sdl.RenderCopy(ren, tex, NULL, NULL);
						sdl.RenderPresent(ren);
						force_full = 0;
					}
				}
			}
		}

		now = monotonic_ns();
		if (now < next_frame_ns) {
			uint64_t rem_ns = next_frame_ns - now;
			int rem_ms = (int)(rem_ns / 1000000ULL);
			if (sdl.WaitEventTimeout && rem_ms > 0) {
				if (sdl.WaitEventTimeout(&pending_ev, rem_ms))
					has_pending_ev = 1;
			} else if (rem_ms > 0) {
				if (rem_ms > 2)
					rem_ms = 2;
				sdl.Delay((uint32_t)rem_ms);
			} else {
				struct timespec ts = { 0, (long)rem_ns };
				nanosleep(&ts, NULL);
			}
		}
	}

	release_held_mods(&vi);
	free(shadow);

	if (fb_map)
		munmap(fb_map, fb_map_span);
	if (fb_fd >= 0)
		close(fb_fd);
	if (vi.in_fd >= 0)
		close(vi.in_fd);
	sdl.DestroyTexture(tex);
	sdl.DestroyRenderer(ren);
	sdl.DestroyWindow(win);
	sdl.Quit();
	dlclose(sdl.lib);
	return 0;
}
