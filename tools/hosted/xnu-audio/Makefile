# SPDX-License-Identifier: GPL-2.0-only
# Host receiver:
#   make recv [PORT=47130]
# macOS guest driver bundle (run on a Mac with Xcode):
#   make darwin

PORT ?= 47130
BIND ?= 0.0.0.0

.PHONY: all darwin recv

all:
	@echo "Targets: recv (Linux UDP->PipeWire/ALSA receiver), darwin (build XnuAudio.driver on macOS)"

darwin:
	bash build-darwin.sh

recv:
	python3 xnu-audio-recv.py --bind $(BIND) --port $(PORT)
