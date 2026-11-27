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
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* SDL2 ABI constants (from SDL2 2.x headers, stable across 2.0..2.30). */
#define SDL_INIT_VIDEO                0x00000020u
#define SDL_WINDOWPOS_UNDEFINED       0x1fff0000
#define SDL_WINDOW_SHOWN              0x00000004u
#define SDL_WINDOW_RESIZABLE          0x00000020u
#define SDL_WINDOW_FULLSCREEN_DESKTOP 0x00001001u
#define SDL_RENDERER_ACCELERATED      0x00000002u
#define SDL_RENDERER_PRESENTVSYNC     0x00000004u
#define SDL_PIXELFORMAT_ARGB8888      0x16362004u /* little-endian [B, G, R, A] */
#define SDL_TEXTUREACCESS_STREAMING   1

#define SDL_QUIT                      0x100u
#define SDL_KEYDOWN                   0x300u
#define SDL_KEYUP                     0x301u
#define SDL_MOUSEMOTION               0x400u
#define SDL_MOUSEBUTTONDOWN           0x401u
#define SDL_MOUSEBUTTONUP             0x402u
#define SDL_MOUSEWHEEL                0x403u

#define SDL_BUTTON_LEFT               1
#define SDL_BUTTON_MIDDLE             2
#define SDL_BUTTON_RIGHT              3
#define SDL_MOUSEWHEEL_FLIPPED        1u
#define SDL_SCANCODE_AUDIOMUTE        262u

/* Linux evdev constants and 8-byte XnuInput record layout. */
#define EV_SYN     0u
#define EV_KEY     1u
#define EV_REL     2u
#define EV_ABS     3u
#define SYN_REPORT 0u
#define ABS_X      0u
#define ABS_Y      1u
#define REL_WHEEL  8u
#define BTN_LEFT   0x110u
#define BTN_RIGHT  0x111u
#define BTN_MIDDLE 0x112u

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

struct sdl_api {
	void *lib;
	int (*Init)(uint32_t flags);
	void (*Quit)(void);
	const char *(*GetError)(void);
	void *(*CreateWindow)(const char *title, int x, int y, int w, int h, uint32_t flags);
	void (*DestroyWindow)(void *window);
	void *(*CreateRenderer)(void *window, int index, uint32_t flags);
	void (*DestroyRenderer)(void *renderer);
	int (*RenderSetLogicalSize)(void *renderer, int w, int h);
	void *(*CreateTexture)(void *renderer, uint32_t format, int access, int w, int h);
	void (*DestroyTexture)(void *texture);
	int (*UpdateTexture)(void *texture, const void *rect, const void *pixels, int pitch);
	int (*RenderClear)(void *renderer);
	int (*RenderCopy)(void *renderer, void *texture, const void *srcrect, const void *dstrect);
	void (*RenderPresent)(void *renderer);
	int (*PollEvent)(union sdl_event *event);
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
	LOAD_SYM(CreateRenderer);
	LOAD_SYM(DestroyRenderer);
	LOAD_SYM(RenderSetLogicalSize);
	LOAD_SYM(CreateTexture);
	LOAD_SYM(DestroyTexture);
	LOAD_SYM(UpdateTexture);
	LOAD_SYM(RenderClear);
	LOAD_SYM(RenderCopy);
	LOAD_SYM(RenderPresent);
	LOAD_SYM(PollEvent);
	LOAD_SYM(GetTicks);
	LOAD_SYM(Delay);
#undef LOAD_SYM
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
	default:                return 0;
	}
}

static void handle_event(const union sdl_event *e, int width, int height, int *in_fd, const char *in_path)
{
	struct xnu_ev out[4];
	size_t n = 0;

	switch (e->type) {
	case SDL_MOUSEMOTION: {
		int32_t x = ev_i32(e, 20);
		int32_t y = ev_i32(e, 24);
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_X, scale_coord(x, width) };
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, scale_coord(y, height) };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_MOUSEBUTTONDOWN:
	case SDL_MOUSEBUTTONUP: {
		uint16_t code = map_button(ev_u8(e, 16));
		if (!code)
			return;
		int32_t x = ev_i32(e, 20);
		int32_t y = ev_i32(e, 24);
		int32_t down = (e->type == SDL_MOUSEBUTTONDOWN) ? 1 : 0;
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_X, scale_coord(x, width) };
		out[n++] = (struct xnu_ev){ EV_ABS, ABS_Y, scale_coord(y, height) };
		out[n++] = (struct xnu_ev){ EV_KEY, code, down };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_MOUSEWHEEL: {
		int32_t wy = ev_i32(e, 20);
		uint32_t dir = ev_u32(e, 24);
		if (dir == SDL_MOUSEWHEEL_FLIPPED)
			wy = -wy;
		if (!wy)
			return;
		out[n++] = (struct xnu_ev){ EV_REL, REL_WHEEL, wy };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	case SDL_KEYDOWN:
	case SDL_KEYUP: {
		if (ev_u8(e, 13) != 0) /* key.repeat */
			return;
		uint16_t code = map_scancode(ev_u32(e, 16));
		if (!code)
			return;
		int32_t down = (e->type == SDL_KEYDOWN) ? 1 : 0;
		out[n++] = (struct xnu_ev){ EV_KEY, code, down };
		out[n++] = (struct xnu_ev){ EV_SYN, SYN_REPORT, 0 };
		break;
	}
	default:
		return;
	}
	write_events(in_fd, in_path, out, n);
}

static void refresh_fb_map(const char *fb_path, size_t fb_bytes, int *fb_fd, void **fb_map)
{
	struct stat st;
	if (*fb_fd < 0) {
		*fb_fd = open(fb_path, O_RDONLY | O_CLOEXEC);
		if (*fb_fd < 0)
			return;
	}
	if (fstat(*fb_fd, &st) < 0) {
		if (*fb_map) {
			munmap(*fb_map, fb_bytes);
			*fb_map = NULL;
		}
		close(*fb_fd);
		*fb_fd = -1;
		return;
	}
	if ((size_t)st.st_size < fb_bytes) {
		if (*fb_map) {
			munmap(*fb_map, fb_bytes);
			*fb_map = NULL;
		}
		return;
	}
	if (!*fb_map) {
		void *m = mmap(NULL, fb_bytes, PROT_READ, MAP_SHARED, *fb_fd, 0);
		if (m != MAP_FAILED)
			*fb_map = m;
	}
}

static void usage(const char *argv0)
{
	printf("Usage: %s [OPTIONS]\n"
	       "  --fb PATH       Framebuffer dump file (default: $FB_DUMP or /dev/shm/xnu-fb.raw)\n"
	       "  --input PATH    Input event file (default: $INPUT_IN or /var/tmp/xnu-input)\n"
	       "  --width N       Framebuffer width in pixels (default: 1280)\n"
	       "  --height N      Framebuffer height in pixels (default: 800)\n"
	       "  --fps N         Target refresh rate in Hz (default: 60)\n"
	       "  --fullscreen    Open in desktop fullscreen mode (for Orin HDMI)\n"
	       "  -h, --help      Show this help\n",
	       argv0);
}

int main(int argc, char **argv)
{
	const char *fb_path = getenv("FB_DUMP");
	const char *in_path = getenv("INPUT_IN");
	int width = 1280, height = 800, fps = 60, fullscreen = 0;

	if (!fb_path || !fb_path[0])
		fb_path = "/dev/shm/xnu-fb.raw";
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
		} else if (!strcmp(argv[i], "--input") && i + 1 < argc) {
			in_path = argv[++i];
		} else if (!strcmp(argv[i], "--width") && i + 1 < argc) {
			width = atoi(argv[++i]);
		} else if (!strcmp(argv[i], "--height") && i + 1 < argc) {
			height = atoi(argv[++i]);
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

	uint32_t win_flags = SDL_WINDOW_SHOWN | (fullscreen ? SDL_WINDOW_FULLSCREEN_DESKTOP : SDL_WINDOW_RESIZABLE);
	void *win = sdl.CreateWindow("xnulinux", SDL_WINDOWPOS_UNDEFINED, SDL_WINDOWPOS_UNDEFINED,
				     width, height, win_flags);
	if (!win) {
		fprintf(stderr, "SDL_CreateWindow: %s\n", sdl.GetError());
		sdl.Quit();
		dlclose(sdl.lib);
		return 1;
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

	const size_t fb_bytes = (size_t)width * (size_t)height * 4u;
	int fb_fd = -1;
	void *fb_map = NULL;
	int in_fd = open_input(in_path);
	const uint32_t period_ms = (uint32_t)(1000 / fps);

	while (!g_stop) {
		uint32_t t0 = sdl.GetTicks();
		union sdl_event ev;
		while (sdl.PollEvent(&ev)) {
			if (ev.type == SDL_QUIT) {
				g_stop = 1;
				break;
			}
			handle_event(&ev, width, height, &in_fd, in_path);
		}
		if (g_stop)
			break;

		refresh_fb_map(fb_path, fb_bytes, &fb_fd, &fb_map);
		sdl.RenderClear(ren);
		if (fb_map) {
			sdl.UpdateTexture(tex, NULL, fb_map, width * 4);
			sdl.RenderCopy(ren, tex, NULL, NULL);
		}
		sdl.RenderPresent(ren);

		uint32_t elapsed = sdl.GetTicks() - t0;
		if (elapsed < period_ms)
			sdl.Delay(period_ms - elapsed);
	}

	if (fb_map)
		munmap(fb_map, fb_bytes);
	if (fb_fd >= 0)
		close(fb_fd);
	if (in_fd >= 0)
		close(in_fd);
	sdl.DestroyTexture(tex);
	sdl.DestroyRenderer(ren);
	sdl.DestroyWindow(win);
	sdl.Quit();
	dlclose(sdl.lib);
	return 0;
}
