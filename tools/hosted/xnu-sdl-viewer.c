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
#include <unistd.h>

/* Kernel UAPI for zero-copy /dev/xnu-fb. */
struct xnu_fb_info {
	uint32_t width, height, stride, flags;
	uint64_t size, seq;
};
#define XNU_FB_GET_INFO _IOR('F', 1, struct xnu_fb_info)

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

#define SDL_BUTTON_LEFT               1
#define SDL_BUTTON_MIDDLE             2
#define SDL_BUTTON_RIGHT              3
#define SDL_BUTTON_X1                 4
#define SDL_BUTTON_X2                 5
#define SDL_MOUSEWHEEL_FLIPPED        1u
#define SDL_SCANCODE_G                10u
#define SDL_SCANCODE_LCTRL            224u
#define SDL_SCANCODE_LALT             226u
#define SDL_SCANCODE_RCTRL            228u
#define SDL_SCANCODE_RALT             230u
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
	int (*GetDesktopDisplayMode)(int displayIndex, struct sdl_display_mode *mode);
	void *(*CreateWindow)(const char *title, int x, int y, int w, int h, uint32_t flags);
	void (*DestroyWindow)(void *window);
	void (*GetWindowSize)(void *window, int *w, int *h);
	void (*SetWindowPosition)(void *window, int x, int y);
	void (*SetWindowSize)(void *window, int w, int h);
	int (*SetHint)(const char *name, const char *value);
	void *(*CreateRenderer)(void *window, int index, uint32_t flags);
	void (*DestroyRenderer)(void *renderer);
	int (*RenderSetLogicalSize)(void *renderer, int w, int h);
	void (*RenderGetLogicalSize)(void *renderer, int *w, int *h);
	void *(*CreateTexture)(void *renderer, uint32_t format, int access, int w, int h);
	void (*DestroyTexture)(void *texture);
	int (*UpdateTexture)(void *texture, const void *rect, const void *pixels, int pitch);
	int (*RenderClear)(void *renderer);
	int (*RenderCopy)(void *renderer, void *texture, const void *srcrect, const void *dstrect);
	void (*RenderPresent)(void *renderer);
	int (*PollEvent)(union sdl_event *event);
	int (*SetRelativeMouseMode)(int enabled);
	int (*ShowCursor)(int toggle);
	uint32_t (*GetTicks)(void);
	void (*Delay)(uint32_t ms);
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
	*(void **)(&s->ShowCursor) = dlsym(s->lib, "SDL_ShowCursor");
	*(void **)(&s->GetDesktopDisplayMode) = dlsym(s->lib, "SDL_GetDesktopDisplayMode");
	*(void **)(&s->SetWindowPosition) = dlsym(s->lib, "SDL_SetWindowPosition");
	*(void **)(&s->SetWindowSize) = dlsym(s->lib, "SDL_SetWindowSize");
	*(void **)(&s->SetHint) = dlsym(s->lib, "SDL_SetHint");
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

static uint16_t map_scancode(uint32_t sc)
{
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
	int rel_grab;
	int suppress_g_up;
	uint8_t held_mods; /* bit 0: LCTRL, 1: RCTRL, 2: LALT, 3: RALT */
};

static uint8_t mod_bit(uint32_t sc)
{
	switch (sc) {
	case SDL_SCANCODE_LCTRL: return 0x01;
	case SDL_SCANCODE_RCTRL: return 0x02;
	case SDL_SCANCODE_LALT:  return 0x04;
	case SDL_SCANCODE_RALT:  return 0x08;
	default:                 return 0;
	}
}

static void release_held_mods(struct viewer_input *vi)
{
	static const uint32_t mod_sc[4] = {
		SDL_SCANCODE_LCTRL, SDL_SCANCODE_RCTRL, SDL_SCANCODE_LALT, SDL_SCANCODE_RALT,
	};
	struct xnu_ev rel[5];
	size_t n = 0;
	for (size_t i = 0; i < 4; i++) {
		if (vi->held_mods & (1u << i)) {
			uint16_t code = map_scancode(mod_sc[i]);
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
		int32_t wx = ev_i32(e, 16);
		int32_t wy = ev_i32(e, 20);
		uint32_t dir = ev_u32(e, 24);
		if (dir == SDL_MOUSEWHEEL_FLIPPED) {
			wx = -wx;
			wy = -wy;
		}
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

		uint8_t mb = mod_bit(sc);
		if (mb)
			vi->held_mods = down ? (uint8_t)(vi->held_mods | mb) : (uint8_t)(vi->held_mods & ~mb);

		uint16_t code = map_scancode(sc);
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

static void refresh_fb_map(const char *fb_path, int is_dev_fb, size_t *fb_map_bytes, int *fb_fd, void **fb_map)
{
	if (is_dev_fb) {
		if (*fb_fd < 0) {
			struct xnu_fb_info info = {0};
			if (probe_dev_fb(fb_path, fb_fd, &info) < 0)
				return;
			*fb_map_bytes = (size_t)info.size;
		}
		if (!*fb_map && *fb_map_bytes > 0) {
			void *m = mmap(NULL, *fb_map_bytes, PROT_READ, MAP_SHARED, *fb_fd, 0);
			if (m != MAP_FAILED)
				*fb_map = m;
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
			munmap(*fb_map, *fb_map_bytes);
			*fb_map = NULL;
		}
		close(*fb_fd);
		*fb_fd = -1;
		return;
	}
	if ((size_t)st.st_size < *fb_map_bytes) {
		if (*fb_map) {
			munmap(*fb_map, *fb_map_bytes);
			*fb_map = NULL;
		}
		return;
	}
	if (!*fb_map) {
		void *m = mmap(NULL, *fb_map_bytes, PROT_READ, MAP_SHARED, *fb_fd, 0);
		if (m != MAP_FAILED)
			*fb_map = m;
	}
}

static void usage(const char *argv0)
{
	printf("Usage: %s [OPTIONS]\n"
	       "  --fb PATH       Framebuffer device/dump (default: /dev/xnu-fb, fallback: $FB_DUMP or /dev/shm/xnu-fb.raw)\n"
	       "  --input PATH    Input event file (default: $INPUT_IN or /var/tmp/xnu-input)\n"
	       "  --width N       Framebuffer width in pixels (default: auto or 1280)\n"
	       "  --height N      Framebuffer height in pixels (default: auto or 800)\n"
	       "  --fps N         Target refresh rate in Hz (default: 60)\n"
	       "  --fullscreen    Open in desktop fullscreen mode (for Orin HDMI)\n"
	       "  -h, --help      Show this help\n",
	       argv0);
}

int main(int argc, char **argv)
{
	const char *env_fb = getenv("FB_DUMP");
	const char *fallback_fb = (env_fb && env_fb[0]) ? env_fb : "/dev/shm/xnu-fb.raw";
	const char *fb_path = NULL;
	const char *in_path = getenv("INPUT_IN");
	int width = 1280, height = 800, fps = 60, fullscreen = 0;
	int user_fb = 0, user_width = 0, user_height = 0;

	if (!in_path || !in_path[0])
		in_path = "/var/tmp/xnu-input";

	for (int i = 1; i < argc; i++) {
		if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
			usage(argv[0]);
			return 0;
		} else if (!strcmp(argv[i], "--fullscreen")) {
			fullscreen = 1;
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

	int fb_fd = -1;
	int is_dev_fb = 0;
	struct xnu_fb_info fb_info = {0};
	size_t fb_map_bytes = 0;
	uint32_t fb_stride = 0;
	void *fb_map = NULL;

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
		fb_map_bytes = (size_t)fb_info.size;
		fb_map = mmap(NULL, fb_map_bytes, PROT_READ, MAP_SHARED, fb_fd, 0);
		if (fb_map == MAP_FAILED) {
			fprintf(stderr, "mmap(%s): %s\n", fb_path, strerror(errno));
			fb_map = NULL;
		}
	} else {
		fb_stride = (uint32_t)width * 4u;
		fb_map_bytes = (size_t)width * (size_t)height * 4u;
	}

	signal(SIGINT, on_sig);
	signal(SIGTERM, on_sig);

	struct sdl_api sdl = {0};
	if (load_sdl(&sdl) < 0)
		return 1;
	if (sdl.Init(SDL_INIT_VIDEO) != 0) {
		fprintf(stderr, "SDL_Init: %s\n", sdl.GetError());
		dlclose(sdl.lib);
		return 1;
	}

	if (sdl.SetHint)
		sdl.SetHint("SDL_RENDER_SCALE_QUALITY", "1");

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

	void *ren = sdl.CreateRenderer(win, -1, SDL_RENDERER_ACCELERATED | SDL_RENDERER_PRESENTVSYNC);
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
		.rel_grab = 0,
		.suppress_g_up = 0,
		.held_mods = 0,
	};
	const uint32_t period_ms = (uint32_t)(1000 / fps);
	uint32_t next_frame_ms = sdl.GetTicks();
	uint8_t *shadow = NULL;
	size_t shadow_bytes = 0;
	int force_full = 1;

	while (!g_stop) {
		int coord_w = width, coord_h = height;
		get_coord_space(&sdl, win, ren, width, height, &coord_w, &coord_h);

		int has_abs = 0, abs_x = 0, abs_y = 0;
		int32_t rel_dx = 0, rel_dy = 0;
		union sdl_event ev;
		while (sdl.PollEvent(&ev)) {
			if (ev.type == SDL_QUIT) {
				g_stop = 1;
				break;
			}
			if (ev.type == SDL_WINDOWEVENT) {
				force_full = 1;
				continue;
			}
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
		if (g_stop)
			break;

		uint32_t now = sdl.GetTicks();
		if ((int32_t)(now - next_frame_ms) >= 0) {
			next_frame_ms = now + period_ms;

			if (is_dev_fb && fb_fd >= 0 && ioctl(fb_fd, XNU_FB_GET_INFO, &fb_info) == 0 && fb_info.size > 0) {
				uint32_t new_stride = fb_info.stride ? fb_info.stride : (uint32_t)width * 4u;
				if ((size_t)fb_info.size != fb_map_bytes) {
					if (fb_map) {
						munmap(fb_map, fb_map_bytes);
						fb_map = NULL;
					}
					fb_map_bytes = (size_t)fb_info.size;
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
						force_full = 1;
					}
				}
			}

			refresh_fb_map(fb_path, is_dev_fb, &fb_map_bytes, &fb_fd, &fb_map);
			if (fb_map && fb_map_bytes >= (size_t)height * (size_t)fb_stride) {
				if (shadow_bytes != fb_map_bytes) {
					uint8_t *ns = realloc(shadow, fb_map_bytes);
					if (ns) {
						shadow = ns;
						shadow_bytes = fb_map_bytes;
					} else {
						free(shadow);
						shadow = NULL;
						shadow_bytes = 0;
					}
					force_full = 1;
				}

				const size_t row_bytes = (size_t)width * 4u;
				int y_min = height, y_max = -1;
				if (force_full || !shadow) {
					y_min = 0;
					y_max = height - 1;
				} else {
					const uint8_t *src = (const uint8_t *)fb_map;
					for (int y = 0; y < height; y++) {
						size_t off = (size_t)y * (size_t)fb_stride;
						if (memcmp(src + off, shadow + off, row_bytes) != 0) {
							if (y < y_min)
								y_min = y;
							y_max = y;
						}
					}
				}

				if (y_min <= y_max) {
					const uint8_t *src = (const uint8_t *)fb_map;
					if (shadow) {
						for (int y = y_min; y <= y_max; y++) {
							size_t off = (size_t)y * (size_t)fb_stride;
							memcpy(shadow + off, src + off, row_bytes);
						}
					}
					struct sdl_rect rect = { 0, y_min, width, y_max - y_min + 1 };
					sdl.UpdateTexture(tex, &rect, src + (size_t)y_min * (size_t)fb_stride,
							  (int)fb_stride);
					sdl.RenderClear(ren);
					sdl.RenderCopy(ren, tex, NULL, NULL);
					sdl.RenderPresent(ren);
					force_full = 0;
				}
			}
		}

		now = sdl.GetTicks();
		int32_t rem = (int32_t)(next_frame_ms - now);
		if (rem > 2)
			rem = 2;
		if (rem > 0)
			sdl.Delay((uint32_t)rem);
	}

	free(shadow);

	if (fb_map)
		munmap(fb_map, fb_map_bytes);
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
