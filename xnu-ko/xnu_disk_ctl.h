/* SPDX-License-Identifier: APSL-2.0 */
#ifndef XNU_DISK_CTL_H
#define XNU_DISK_CTL_H

#ifdef __KERNEL__
#include <linux/ioctl.h>
#include <linux/types.h>
typedef __u32 xnu_ctl_u32;
typedef __u64 xnu_ctl_u64;
#else
#include <stdint.h>
#include <sys/ioctl.h>
typedef uint32_t xnu_ctl_u32;
typedef uint64_t xnu_ctl_u64;
#endif

#define XNU_DISK_CTL_DEV "/dev/xnu-disk-ctl"
#define XNU_DISK_MAX_SLOTS 8U
#define XNU_DISK_PATH_MAX 512U
#define XNU_DISK_LABEL_MAX 32U

#define XNU_DISK_F_PRESENT   (1U << 0)
#define XNU_DISK_F_READONLY  (1U << 1)
#define XNU_DISK_F_REMOVABLE (1U << 2)
#define XNU_DISK_F_EJECT_REQ (1U << 3)
#define XNU_DISK_F_DIO       (1U << 4)

struct xnu_disk_attach_req {
	xnu_ctl_u32 slot;
	xnu_ctl_u32 flags;
	xnu_ctl_u64 size;
	xnu_ctl_u32 gen;
	xnu_ctl_u32 reserved;
	char path[XNU_DISK_PATH_MAX];
	char label[XNU_DISK_LABEL_MAX];
};

struct xnu_disk_detach_req {
	xnu_ctl_u32 slot;
	xnu_ctl_u32 force;
	xnu_ctl_u32 timeout_ms;
	xnu_ctl_u32 reserved;
};

struct xnu_disk_slot_stat {
	xnu_ctl_u32 slot;
	xnu_ctl_u32 gen;
	xnu_ctl_u32 flags;
	xnu_ctl_u32 in_flight;
	xnu_ctl_u64 size;
	xnu_ctl_u64 rw_bytes;
	xnu_ctl_u64 sg_hits;
	xnu_ctl_u64 discard_hits;
	xnu_ctl_u64 discard_bytes;
	xnu_ctl_u64 sync_hits;
	char label[XNU_DISK_LABEL_MAX];
	char path[XNU_DISK_PATH_MAX];
};

struct xnu_disk_list_req {
	xnu_ctl_u32 count;
	xnu_ctl_u32 reserved;
	struct xnu_disk_slot_stat slots[XNU_DISK_MAX_SLOTS];
};

#define XNU_DISK_CTL_MAGIC 'D'
#define XNU_DISK_CTL_ATTACH _IOWR(XNU_DISK_CTL_MAGIC, 1, struct xnu_disk_attach_req)
#define XNU_DISK_CTL_DETACH _IOW(XNU_DISK_CTL_MAGIC, 2, struct xnu_disk_detach_req)
#define XNU_DISK_CTL_LIST   _IOR(XNU_DISK_CTL_MAGIC, 3, struct xnu_disk_list_req)

#endif /* XNU_DISK_CTL_H */
