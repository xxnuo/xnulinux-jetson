# SPDX-License-Identifier: GPL-2.0-only
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra

.PHONY: all clean audio-recv

all: xnu-sdl-viewer xnu-stream-server dmabuf-scanout-probe libxnu-thor-nvenc-shim.so xnu-disk-ctl

xnu-sdl-viewer: xnu-sdl-viewer.c
	$(CC) $(CFLAGS) -o $@ $< -ldl

xnu-stream-server: xnu-stream-server.c
	$(CC) $(CFLAGS) -o $@ $< -pthread -ldl

dmabuf-scanout-probe: dmabuf-scanout-probe.c
	$(CC) $(CFLAGS) -o $@ $< -ldl

libxnu-thor-nvenc-shim.so: xnu-thor-nvenc-shim.c
	$(CC) $(CFLAGS) -shared -fPIC -o $@ $< -ldl

xnu-disk-ctl: xnu-disk-ctl.c ../../xnu-ko/xnu_disk_ctl.h
	$(CC) $(CFLAGS) -std=c99 -Werror -o $@ $<

audio-recv:
	$(MAKE) -C xnu-audio recv

clean:
	rm -f xnu-sdl-viewer xnu-stream-server dmabuf-scanout-probe libxnu-thor-nvenc-shim.so xnu-disk-ctl
