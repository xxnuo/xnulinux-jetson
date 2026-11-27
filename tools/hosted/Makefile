# SPDX-License-Identifier: GPL-2.0-only
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all clean audio-recv

all: xnu-sdl-viewer

xnu-sdl-viewer: xnu-sdl-viewer.c
	$(CC) $(CFLAGS) -o $@ $< -ldl

audio-recv:
	$(MAKE) -C xnu-audio recv

clean:
	rm -f xnu-sdl-viewer
