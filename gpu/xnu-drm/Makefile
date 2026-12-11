# SPDX-License-Identifier: GPL-2.0-only
# The Linux end (xnudrmd); the macOS ends are kexts/XnuDrm and darwin/ (libxnudrm, built with Mesa).
# With libvirglrenderer installed (pkg-config), xnudrmd also serves a render node that is not virtio-gpu.
# With GStreamer 1.0 + app/video installed (pkg-config), xnudrmd also serves NVDEC hardware decode ioctls.
CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-parameter
VIRGL ?= $(shell pkg-config --exists virglrenderer && echo 1)
NVDEC ?= $(shell pkg-config --exists gstreamer-1.0 gstreamer-app-1.0 gstreamer-video-1.0 && echo 1)
SRC = xnudrmd.c
LDLIBS += -lpthread
ifeq ($(VIRGL),1)
SRC += xnudrmd_virgl.c
# (override: these are needed to compile xnudrmd_virgl.c at all, also when CFLAGS comes from the command line)
override CFLAGS += -DXNUDRM_VIRGL $(shell pkg-config --cflags virglrenderer)
LDLIBS += $(shell pkg-config --libs virglrenderer)
endif
ifeq ($(NVDEC),1)
SRC += xnudrmd_nvdec.c
override CFLAGS += -DXNUDRM_NVDEC $(shell pkg-config --cflags gstreamer-1.0 gstreamer-app-1.0 gstreamer-video-1.0)
LDLIBS += $(shell pkg-config --libs gstreamer-1.0 gstreamer-app-1.0 gstreamer-video-1.0)
endif
xnudrmd: $(SRC) xnudrm_proto.h xnudrm_nvdec_proto.h xnudrmd.h .virgl
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $(SRC) $(LDLIBS)
# with or without the backend is part of what xnudrmd is made from: virglrenderer installed after a first build (as
# tools/dgx-spark's README has it) builds xnudrmd again, where make saw nothing newer than it
.virgl: FORCE
	@echo '$(VIRGL)-$(NVDEC)' | cmp -s - $@ || echo '$(VIRGL)-$(NVDEC)' > $@
FORCE:
# xnudrmd with the backend, as a Venus client meets it, on the host's Vulkan drivers (no fki, no hosted system)
ifeq ($(VIRGL),1)
test-virgl: test/virgl.c $(SRC) xnudrm_proto.h xnudrm_nvdec_proto.h xnudrmd.h
	$(CC) $(CFLAGS) -I. -o test/virgl test/virgl.c $(filter-out xnudrmd.c,$(SRC)) $(LDLIBS)
	test/virgl
else
test-virgl:
	@echo "xnudrmd's virglrenderer backend: NOT TESTED: no virglrenderer to build it with (pkg-config virglrenderer)"
endif
ifeq ($(NVDEC),1)
test-nvdec: test/nvdec_unit.c xnudrmd_nvdec.c xnudrm_nvdec_proto.h xnudrm_proto.h xnudrmd.h
	$(CC) $(CFLAGS) -I. -o test/nvdec_unit test/nvdec_unit.c xnudrmd_nvdec.c $(LDLIBS)
	test/nvdec_unit
else
test-nvdec:
	@echo "xnudrmd's NVDEC backend: NOT TESTED: no gstreamer-1.0/app/video pkg-config"
endif
clean:
	rm -f xnudrmd test/virgl test/nvdec_unit .virgl
