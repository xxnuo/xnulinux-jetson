/* SPDX-License-Identifier: GPL-2.0-only */
/* xnudrmd's parts: the service loop (xnudrmd.c), virglrenderer backend (xnudrmd_virgl.c), and NVDEC backend (xnudrmd_nvdec.c). */
#ifndef XNUDRMD_H
#define XNUDRMD_H
#include <stddef.h>
#include <stdint.h>
#include "xnudrm_proto.h"

extern int verbose;

/* Physical ranges of a mapping of this process. */
int xnudrmd_ranges(void *va, size_t len, struct xnudrm_range *rg, uint32_t max_bytes, int pinned, uint32_t *nr);

/* Pin a mapping's pages (shared memory only: -EOPNOTSUPP for a device mapping, which has none to pin). */
int xnudrmd_pin(void *va, size_t len);
void xnudrmd_unpin(void *va);

int vg_init(void);
void vg_serve(const struct xnudrm_hdr *h, const uint8_t *payload, struct xnudrm_hdr *rh,
    uint8_t *rpayload, uint32_t rcap, uint32_t *rlen);

#ifdef XNUDRM_NVDEC
int xnudrmd_nvdec_is_ioctl(uint32_t nr);
int xnudrmd_nvdec_ioctl(uint32_t client, uint32_t nr, uint8_t *payload, uint32_t plen);
int xnudrmd_nvdec_map(uint32_t client, uint64_t handle, uint64_t size,
    uint8_t *out, uint32_t rcap, uint32_t *outlen, uint64_t *map_id);
int xnudrmd_nvdec_unmap(uint32_t client, uint64_t map_id);
void xnudrmd_nvdec_drop_client(uint32_t client);
void *xnudrmd_nvdec_session_shm_for_test(uint32_t session_id, size_t *size_out);
#endif

#endif
