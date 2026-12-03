// SPDX-License-Identifier: GPL-2.0-only
/*
 * Host calls: a message channel from the foreign kernel to a Linux user process (a host service such as the DRM bridge,
 * gpu/xnu-drm/xnudrmd). The foreign kernel calls fki_hostcall() with a request; the service reads it from
 * /dev/xnu-hostcall (or dequeues/completes zero-copy in an mmap'd shared-memory slot pool), does the work with ordinary
 * system calls and completes the call. fki only moves bytes: the message format belongs to the two ends.
 *
 * Up to HC_SLOTS (8) calls can be in flight concurrently: 6 normal 2 MiB slots for requests/replies <= 2 MiB and
 * 2 large 24 MiB slots for larger requests or replies. The calling foreign CPU is blocked in the call and deaf to the
 * other foreign CPUs' interrupts, so a call with no service to answer it fails at once (-ENODEV), not after HC_TIMEOUT:
 * the other CPUs would time out waiting on that one (an XNU panic). The service also asks fki to translate its own
 * mappings into physical addresses (XNU_HOSTCALL_XLATE), so the foreign kernel can map the same pages. Pages nothing
 * else holds in place (shared memory, not a driver's buffer) it pins first (XNU_HOSTCALL_PIN), until XNU_HOSTCALL_UNPIN
 * or its close; a device mapping (VM_IO, VM_PFNMAP) has no pages to pin and is refused with -EOPNOTSUPP.
 */
#include "fki.h"
#include "fki_internal.h"
#include <linux/atomic.h>
#include <linux/fs.h>
#include <linux/math64.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/processor.h>
#include <linux/sched.h>
#include <linux/sched/signal.h>
#include <linux/slab.h>
#include <linux/timekeeping.h>
#include <linux/uaccess.h>
#include <linux/version.h>
#include <linux/vmalloc.h>
#include <linux/wait.h>

/* Sized > XNUDRM_MAX_MSG + sizeof(xnudrm_hdr) so 4 GiB worst-case 4K-fragmented range replies (16 MiB + hdr) fit */
#define HC_MAX		(24UL << 20)	/* largest request or reply */
#define HC_SMALL_MAX	(2UL << 20)	/* normal slot size */
#define HC_SMALL_SLOTS	6
#define HC_LARGE_SLOTS	2
#define HC_SLOTS	(HC_SMALL_SLOTS + HC_LARGE_SLOTS)
#define HC_SHM_TOTAL	(HC_SMALL_SLOTS * HC_SMALL_MAX + HC_LARGE_SLOTS * HC_MAX)
#define HC_TIMEOUT	(120 * HZ)	/* a service that does not answer: the call fails */

struct xnu_hostcall_xlate {
	__u64 va, len;			/* a range of the caller's address space, 4 KiB aligned */
	__u64 out;			/* user pointer: one __u64 physical address per 4 KiB page */
	__u64 max;			/* entries at out */
};
#define XNU_HOSTCALL_XLATE _IOWR('X', 1, struct xnu_hostcall_xlate)
#define XNU_HOSTCALL_XLATE_ATTR (1ULL << 63)	/* in max: encode VMA memory type in pa[1:0] */
#define XNU_HOSTCALL_PA_WC      (1ULL << 0)	/* Normal Non-Cacheable / Write-Combine (MT_NORMAL_NC) */
#define XNU_HOSTCALL_PA_DEV     (2ULL << 0)	/* Device memory (MT_DEVICE_*) */
struct xnu_hostcall_range {
	__u64 va, len;			/* 4 KiB aligned; UNPIN: the va of a PIN (len unused) */
};
#define XNU_HOSTCALL_PIN _IOW('X', 2, struct xnu_hostcall_range)
#define XNU_HOSTCALL_UNPIN _IOW('X', 3, struct xnu_hostcall_range)

struct xnu_hostcall_shm_info {
	__u32 version;			/* 1 */
	__u32 nslots;			/* 8 */
	__u64 total_size;
	__u64 slot_off[8];
	__u64 slot_size[8];
};
struct xnu_hostcall_msg {
	__u32 slot;
	__u32 len;
	__u64 seq;
	__s64 result;
};
#define XNU_HOSTCALL_SHM_INFO _IOR('X', 4, struct xnu_hostcall_shm_info)
#define XNU_HOSTCALL_DEQUEUE  _IOWR('X', 5, struct xnu_hostcall_msg)
#define XNU_HOSTCALL_COMPLETE _IOW('X', 6, struct xnu_hostcall_msg)

/* 4 GiB max single pin (1,048,576 4K pages -> 8 MiB kvmalloc_array in hc_pin) */
#define HC_PIN_MAX ((4UL << 30) >> PAGE_SHIFT)

struct hc_pin { struct list_head link; unsigned long va, n; struct page **pages; };
struct hc_file { struct mutex lock; struct list_head pins; };

enum {
	HC_FREE = 0,
	HC_PENDING = 1,
	HC_INFLIGHT = 2,
	HC_DONE = 3,
	HC_RESERVED = 4,
};

struct hc_slot {
	wait_queue_head_t done_wait;
	void *buf;
	unsigned long off;
	unsigned long cap;
	unsigned long len;
	u64 seq;
	int state;
	int copying;	/* a read() or write() is copying out of or into this slot: the call does not end under it */
	long result;
};

static struct hc_slot hc_slots[HC_SLOTS];
static void *hc_shm;
static DEFINE_MUTEX(hc_shm_lock);
static DEFINE_SPINLOCK(hc_lock);
static DECLARE_WAIT_QUEUE_HEAD(hc_req_wait);
static DECLARE_WAIT_QUEUE_HEAD(hc_slot_wait);
static atomic_t hc_pending_cnt = ATOMIC_INIT(0);
static u64 hc_seq_gen;
static u64 hc_epoch;
static int hc_rr;
static int hc_open;			/* the service's opens of /dev/xnu-hostcall (0: no service, calls fail at once) */

struct hc_call { const void *req; unsigned long len; void *reply; unsigned long max; long result; };
static int hc_poll_us = 200;
module_param(hc_poll_us, int, 0644);

static inline u64 hc_us_to_ticks(int us)
{
	static u64 freq;

	if (unlikely(!freq))
		freq = fki_counter_frequency();
	return freq ? div64_u64((u64)us * freq, 1000000ULL) : 0;
}

static int hc_ensure_shm(void)
{
	void *p;
	unsigned long off = 0;
	int i;

	if (likely(smp_load_acquire(&hc_shm) != NULL))
		return 0;

	mutex_lock(&hc_shm_lock);
	if (!hc_shm) {
		p = vmalloc_user(HC_SHM_TOTAL);
		if (!p) {
			mutex_unlock(&hc_shm_lock);
			return -ENOMEM;
		}
		for (i = 0; i < HC_SLOTS; i++) {
			unsigned long cap = i < HC_SMALL_SLOTS ? HC_SMALL_MAX : HC_MAX;

			hc_slots[i].buf = (char *)p + off;
			hc_slots[i].off = off;
			hc_slots[i].cap = cap;
			off += cap;
		}
		smp_store_release(&hc_shm, p);
	}
	mutex_unlock(&hc_shm_lock);
	return 0;
}

static int hc_try_acquire_slot(int s_lo, int s_hi, int *slot_out, u64 *epoch_out)
{
	int i, ret = -EBUSY;

	spin_lock(&hc_lock);
	if (!hc_open) {
		ret = -ENODEV;
	} else {
		for (i = s_lo; i < s_hi; i++) {
			if (hc_slots[i].state == HC_FREE) {
				hc_slots[i].state = HC_RESERVED;
				hc_slots[i].copying = 0;
				*slot_out = i;
				*epoch_out = hc_epoch;
				ret = 0;
				break;
			}
		}
	}
	spin_unlock(&hc_lock);
	return ret;
}

static bool hc_slot_avail_or_closed(int s_lo, int s_hi)
{
	int i;
	bool ready = false;

	spin_lock(&hc_lock);
	if (!hc_open) {
		ready = true;
	} else {
		for (i = s_lo; i < s_hi; i++) {
			if (hc_slots[i].state == HC_FREE) {
				ready = true;
				break;
			}
		}
	}
	spin_unlock(&hc_lock);
	return ready;
}

static int hc_acquire_slot(int s_lo, int s_hi, int *slot_out, u64 *epoch_out)
{
	unsigned long deadline = jiffies + HC_TIMEOUT;

	for (;;) {
		int err = hc_try_acquire_slot(s_lo, s_hi, slot_out, epoch_out);
		long rem;

		if (err != -EBUSY)
			return err;
		rem = (long)(deadline - jiffies);
		if (rem <= 0)
			return -ETIMEDOUT;
		if (!wait_event_timeout(hc_slot_wait, hc_slot_avail_or_closed(s_lo, s_hi), (unsigned long)rem)) {
			err = hc_try_acquire_slot(s_lo, s_hi, slot_out, epoch_out);
			return err == -EBUSY ? -ETIMEDOUT : err;
		}
	}
}

static void hc_call_body(void *p)
{
	struct hc_call *c = p;
	struct hc_slot *s;
	u64 epoch = 0;
	unsigned long rlen;
	int idx = -1, s_lo, s_hi;
	bool small;
	long r;

	local_irq_enable();
	preempt_enable();

	if (c->len > HC_MAX) {
		r = -EMSGSIZE;
		goto out_no_slot;
	}
	if (hc_ensure_shm()) {
		r = -ENOMEM;
		goto out_no_slot;
	}

	small = (c->len <= HC_SMALL_MAX && c->max <= HC_SMALL_MAX);
	s_lo = small ? 0 : HC_SMALL_SLOTS;
	s_hi = small ? HC_SMALL_SLOTS : HC_SLOTS;

	r = hc_acquire_slot(s_lo, s_hi, &idx, &epoch);
	if (r)
		goto out_no_slot;
	s = &hc_slots[idx];

	preempt_disable();
	local_irq_disable();
	memcpy(s->buf, c->req, c->len);		/* the foreign kernel's memory: read with interrupts off */
	local_irq_enable();
	preempt_enable();

	spin_lock(&hc_lock);
	if (!hc_open || epoch != hc_epoch) {
		s->state = HC_FREE;
		spin_unlock(&hc_lock);
		if (wq_has_sleeper(&hc_slot_wait))
			wake_up_all(&hc_slot_wait);
		r = -ENODEV;
		goto out_no_slot;
	}
	s->len = c->len;
	s->seq = ++hc_seq_gen;
	s->result = 0;
	smp_wmb();
	WRITE_ONCE(s->state, HC_PENDING);
	atomic_inc(&hc_pending_cnt);
	spin_unlock(&hc_lock);
	if (wq_has_sleeper(&hc_req_wait))
		wake_up_interruptible(&hc_req_wait);

	{
		int poll_us = READ_ONCE(hc_poll_us);

		if (poll_us > 0 && READ_ONCE(s->state) != HC_DONE && READ_ONCE(hc_open)) {
			u64 deadline = fki_counter() + hc_us_to_ticks(poll_us);

			while (READ_ONCE(s->state) != HC_DONE && READ_ONCE(hc_open)) {
				if (need_resched() || fki_counter() >= deadline)
					break;
				cpu_relax();
			}
		}
	}
	/* until the reply, or the service closing its device with the call unanswered */
	if (READ_ONCE(s->state) != HC_DONE && READ_ONCE(hc_open))
		wait_event_timeout(s->done_wait, READ_ONCE(s->state) == HC_DONE || !READ_ONCE(hc_open), HC_TIMEOUT);

	spin_lock(&hc_lock);
	while (s->copying) {	/* the next call would fill s->buf under the service's copy, or its late reply would land on it */
		spin_unlock(&hc_lock);
		wait_event(s->done_wait, !READ_ONCE(s->copying));
		spin_lock(&hc_lock);
	}
	if (s->state != HC_DONE) {
		r = hc_open ? -ETIMEDOUT : -ENODEV;
		if (s->state == HC_PENDING)
			atomic_dec(&hc_pending_cnt);
		s->state = HC_FREE;
		s->seq = 0;
		spin_unlock(&hc_lock);
		if (wq_has_sleeper(&hc_slot_wait))
			wake_up_all(&hc_slot_wait);
		goto out_no_slot;
	}
	smp_rmb();
	r = s->result;
	rlen = s->len;
	spin_unlock(&hc_lock);

	if (r >= 0) {
		unsigned long n = min_t(unsigned long, rlen, c->max);

		preempt_disable();
		local_irq_disable();
		memcpy(c->reply, s->buf, n);
		local_irq_enable();
		preempt_enable();
		r = rlen > c->max ? -EMSGSIZE : (long)n;
	}

	spin_lock(&hc_lock);
	s->state = HC_FREE;
	s->seq = 0;
	spin_unlock(&hc_lock);
	if (wq_has_sleeper(&hc_slot_wait))
		wake_up_all(&hc_slot_wait);

out_no_slot:
	preempt_disable();
	local_irq_disable();
	c->result = r;
}

/*
 * From inside fki_enter(): send len bytes at req to the service and wait for its reply (at most max bytes into reply).
 * Returns the reply's length, -EMSGSIZE when it does not fit, -ETIMEDOUT when no service answered in time.
 */
long fki_hostcall(const void *req, unsigned long len, void *reply, unsigned long max)
{
	struct hc_call c = { req, len, reply, max, -EIO };

	fki_linux_runs_ext(hc_call_body, &c);
	return c.result;
}
EXPORT_SYMBOL(fki_hostcall);

static int hc_dequeue_slot(struct file *f, int *slot_out, u64 *seq_out, unsigned long *len_out,
			   size_t max_payload, bool check_max, bool set_copying)
{
	int err, i;

	for (;;) {
		int poll_us = READ_ONCE(hc_poll_us);

		if (poll_us > 0 && atomic_read(&hc_pending_cnt) == 0 && !(f->f_flags & O_NONBLOCK)) {
			u64 deadline = fki_counter() + hc_us_to_ticks(poll_us);

			while (atomic_read(&hc_pending_cnt) == 0) {
				if (signal_pending(current) || need_resched() || fki_counter() >= deadline)
					break;
				cpu_relax();
			}
		}

		if (atomic_read(&hc_pending_cnt) == 0) {
			if (f->f_flags & O_NONBLOCK)
				return -EAGAIN;
			err = wait_event_interruptible(hc_req_wait, atomic_read(&hc_pending_cnt) > 0);
			if (err)
				return err;
		}

		spin_lock(&hc_lock);
		for (i = 0; i < HC_SLOTS; i++) {
			int idx = (hc_rr + i) % HC_SLOTS;
			struct hc_slot *s = &hc_slots[idx];

			if (s->state != HC_PENDING)
				continue;
			if (check_max && s->len > max_payload) {
				spin_unlock(&hc_lock);
				return -EMSGSIZE;
			}
			s->state = HC_INFLIGHT;
			if (set_copying)
				s->copying = 1;
			atomic_dec(&hc_pending_cnt);
			hc_rr = (idx + 1) % HC_SLOTS;
			*slot_out = idx;
			*seq_out = s->seq;
			*len_out = s->len;
			spin_unlock(&hc_lock);
			return 0;
		}
		spin_unlock(&hc_lock);
		if (f->f_flags & O_NONBLOCK)
			return -EAGAIN;
	}
}

static void hc_read_finish(int idx, u64 seq, int err)
{
	struct hc_slot *s = &hc_slots[idx];
	bool requeued = false;

	spin_lock(&hc_lock);
	s->copying = 0;
	if (err && s->state == HC_INFLIGHT && s->seq == seq) {
		s->state = HC_PENDING;
		atomic_inc(&hc_pending_cnt);
		requeued = true;
	}
	spin_unlock(&hc_lock);
	if (wq_has_sleeper(&s->done_wait))
		wake_up(&s->done_wait);
	if (requeued && wq_has_sleeper(&hc_req_wait))
		wake_up_interruptible(&hc_req_wait);
}

static void hc_requeue_slot(int idx, u64 seq)
{
	spin_lock(&hc_lock);
	if (hc_slots[idx].state == HC_INFLIGHT && hc_slots[idx].seq == seq) {
		hc_slots[idx].state = HC_PENDING;
		atomic_inc(&hc_pending_cnt);
		spin_unlock(&hc_lock);
		if (wq_has_sleeper(&hc_req_wait))
			wake_up_interruptible(&hc_req_wait);
		return;
	}
	spin_unlock(&hc_lock);
}

/* The service: read() the next request, prefixed with its 8-byte sequence+slot header. */
static ssize_t hc_read(struct file *f, char __user *buf, size_t n, loff_t *off)
{
	u64 seq, hdr;
	unsigned long slen;
	int idx, err;

	if (n < 8)
		return -EINVAL;
	err = hc_dequeue_slot(f, &idx, &seq, &slen, n - 8, true, true);
	if (err)
		return err;
	hdr = (seq << 4) | (u64)idx;
	if (copy_to_user(buf, &hdr, 8) || copy_to_user(buf + 8, hc_slots[idx].buf, slen))
		err = -EFAULT;
	hc_read_finish(idx, seq, err);
	return err ? err : (ssize_t)(8 + slen);
}

/* The service: write() the reply, prefixed with the request's sequence+slot header. */
static ssize_t hc_write(struct file *f, const char __user *buf, size_t n, loff_t *off)
{
	u64 hdr, seq;
	u32 idx;
	struct hc_slot *s;
	int err = 0;

	if (n < 8)
		return -EINVAL;
	if (copy_from_user(&hdr, buf, 8))
		return -EFAULT;
	idx = (u32)(hdr & 0xf);
	seq = hdr >> 4;
	if (idx >= HC_SLOTS)
		return -EINVAL;
	s = &hc_slots[idx];
	if (n - 8 > s->cap)
		return -EMSGSIZE;

	spin_lock(&hc_lock);
	if (s->state != HC_INFLIGHT || s->seq != seq || s->copying) {
		spin_unlock(&hc_lock);
		return -ESTALE;		/* the call timed out meanwhile */
	}
	s->copying = 1;
	spin_unlock(&hc_lock);

	if (copy_from_user(s->buf, buf + 8, n - 8))
		err = -EFAULT;		/* no reply yet: the service may write it again */

	spin_lock(&hc_lock);
	s->copying = 0;
	if (!err) {
		if (s->state != HC_INFLIGHT || s->seq != seq) {
			err = -ESTALE;
		} else {
			s->len = n - 8;
			s->result = 0;
			smp_wmb();
			WRITE_ONCE(s->state, HC_DONE);
		}
	}
	spin_unlock(&hc_lock);
	if (wq_has_sleeper(&s->done_wait))
		wake_up(&s->done_wait);
	return err ? err : (ssize_t)n;
}

/*
 * The page frame behind va in a device mapping (VM_IO, VM_PFNMAP), with mmap_lock held. The kernel's call for it changed
 * within the kernels of one Ubuntu release (24.04: 6.8, then 6.11, 6.14, 6.17 and 7.0 as HWE kernels): follow_pfn() up
 * to 6.11, follow_pfnmap_start() from 6.12 (6.14 has no follow_pfn() any more).
 */
static int hc_device_pfn(struct vm_area_struct *vma, unsigned long va, unsigned long *pfn)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 12, 0)
	struct follow_pfnmap_args args = { .vma = vma, .address = va };
	int err = follow_pfnmap_start(&args);

	if (err)
		return err;
	*pfn = args.pfn;
	follow_pfnmap_end(&args);
	return 0;
#else
	return follow_pfn(vma, va, pfn);
#endif
}

static long hc_xlate(struct xnu_hostcall_xlate __user *ua)
{
	struct xnu_hostcall_xlate a;
	struct mm_struct *mm = current->mm;
	unsigned long i, k, n;
	u64 pa[128];
	struct page *pages[64];
	bool want_attr;
	u64 max_pages;
	long err = 0;

	if (copy_from_user(&a, ua, sizeof(a)))
		return -EFAULT;
	if ((a.va | a.len) & (PAGE_SIZE - 1))
		return -EINVAL;
	n = a.len >> PAGE_SHIFT;
	want_attr = (a.max & XNU_HOSTCALL_XLATE_ATTR) != 0;
	max_pages = a.max & ~XNU_HOSTCALL_XLATE_ATTR;
	if (n > max_pages)
		return -E2BIG;
	/*
	 * The answers leave with mmap_lock released: writing one may fault (an output array not in memory yet), the fault
	 * takes mmap_lock again, and behind another thread that waits to write-lock it (an mmap()) that never returns.
	 */
	for (i = 0; i < n && !err; i += k) {
		mmap_read_lock(mm);
		k = 0;
		while (k < ARRAY_SIZE(pa) && i + k < n && !err) {
			unsigned long cur = a.va + ((i + k) << PAGE_SHIFT);
			struct vm_area_struct *vma = vma_lookup(mm, cur);
			unsigned long vma_pages, want;
			u64 pa_attr = 0;

			if (!vma) {
				err = -EFAULT;
				break;
			}
#ifdef CONFIG_ARM64
			if (want_attr) {
				pteval_t attr = pgprot_val(vma->vm_page_prot) & PTE_ATTRINDX_MASK;

				if (attr == PTE_ATTRINDX(MT_NORMAL_NC))
					pa_attr = XNU_HOSTCALL_PA_WC;
				else if (attr != PTE_ATTRINDX(MT_NORMAL) && attr != PTE_ATTRINDX(MT_NORMAL_TAGGED))
					pa_attr = XNU_HOSTCALL_PA_DEV;
			}
#else
			(void)want_attr;
#endif
			vma_pages = (vma->vm_end - cur) >> PAGE_SHIFT;
			want = min_t(unsigned long, min(ARRAY_SIZE(pa) - k, n - (i + k)), vma_pages);
			if (vma->vm_flags & (VM_IO | VM_PFNMAP)) {
				unsigned long j;

				for (j = 0; j < want; j++) {
					unsigned long pfn;

					err = hc_device_pfn(vma, cur + (j << PAGE_SHIFT), &pfn);
					if (err)
						break;
					pa[k++] = ((u64)pfn << PAGE_SHIFT) | pa_attr;
				}
			} else {
				unsigned long batch = min_t(unsigned long, want, ARRAY_SIZE(pages));
				long got = get_user_pages_remote(mm, cur, batch, FOLL_WRITE, pages, NULL);
				long j;

				if (got <= 0) {
					err = -EFAULT;
					break;
				}
				for (j = 0; j < got; j++) {
					pa[k++] = page_to_phys(pages[j]) | pa_attr;
					put_page(pages[j]);	/* the mapping's owner (a GEM object) keeps the page */
				}
				if ((unsigned long)got < batch) {
					err = -EFAULT;
					break;
				}
			}
		}
		mmap_read_unlock(mm);
		if (!err && copy_to_user((u64 __user *)a.out + i, pa, k * sizeof(*pa)))
			err = -EFAULT;
	}
	return err;
}

static void hc_pin_free(struct hc_pin *p)
{
	unpin_user_pages_dirty_lock(p->pages, p->n, true);	/* the foreign kernel wrote them through its own mappings */
	kvfree(p->pages);
	kfree(p);
}

/* 1 when any part of the range is a device mapping or not mapped at all (the pin then fails by itself) */
static int hc_range_is_device(unsigned long va, unsigned long len)
{
	struct mm_struct *mm = current->mm;
	struct vm_area_struct *vma;
	unsigned long at = va;
	int dev = 0;

	mmap_read_lock(mm);
	while (at < va + len) {
		vma = vma_lookup(mm, at);
		if (!vma)
			break;
		if (vma->vm_flags & (VM_IO | VM_PFNMAP)) {
			dev = 1;
			break;
		}
		at = vma->vm_end;
	}
	mmap_read_unlock(mm);
	return dev;
}

static long hc_pin(struct hc_file *hf, unsigned int cmd, struct xnu_hostcall_range __user *ua)
{
	struct xnu_hostcall_range a;
	struct hc_pin *p, *found = NULL;
	long got;

	if (copy_from_user(&a, ua, sizeof(a)))
		return -EFAULT;
	if (cmd == XNU_HOSTCALL_UNPIN) {
		mutex_lock(&hf->lock);
		list_for_each_entry(p, &hf->pins, link)
			if (p->va == a.va) {
				found = p;
				list_del(&p->link);
				break;
			}
		mutex_unlock(&hf->lock);
		if (!found)
			return -ENOENT;
		hc_pin_free(found);
		return 0;
	}
	if (((a.va | a.len) & (PAGE_SIZE - 1)) || !a.len || (a.len >> PAGE_SHIFT) > HC_PIN_MAX)
		return -EINVAL;
	if (a.va + a.len < a.va)
		return -EINVAL;
	if (hc_range_is_device(a.va, a.len))
		return -EOPNOTSUPP;
	p = kzalloc(sizeof(*p), GFP_KERNEL);
	if (!p)
		return -ENOMEM;
	p->va = a.va;
	p->n = a.len >> PAGE_SHIFT;
	p->pages = kvmalloc_array(p->n, sizeof(*p->pages), GFP_KERNEL);
	if (!p->pages) {
		kfree(p);
		return -ENOMEM;
	}
	got = pin_user_pages_fast(p->va, p->n, FOLL_WRITE | FOLL_LONGTERM, p->pages);
	if (got != p->n) {
		if (got > 0)
			unpin_user_pages(p->pages, got);
		kvfree(p->pages);
		kfree(p);
		return got < 0 ? got : -EFAULT;
	}
	mutex_lock(&hf->lock);
	list_add(&p->link, &hf->pins);
	mutex_unlock(&hf->lock);
	return 0;
}

static long hc_shm_info(struct xnu_hostcall_shm_info __user *ua)
{
	struct xnu_hostcall_shm_info info = {
		.version = 1,
		.nslots = HC_SLOTS,
		.total_size = HC_SHM_TOTAL,
	};
	int i, err;

	err = hc_ensure_shm();
	if (err)
		return err;
	for (i = 0; i < HC_SLOTS; i++) {
		info.slot_off[i] = hc_slots[i].off;
		info.slot_size[i] = hc_slots[i].cap;
	}
	if (copy_to_user(ua, &info, sizeof(info)))
		return -EFAULT;
	return 0;
}

static long hc_ioctl_dequeue(struct file *f, struct xnu_hostcall_msg __user *ua)
{
	struct xnu_hostcall_msg msg = { 0 };
	unsigned long slen;
	u64 seq;
	int idx, err;

	err = hc_ensure_shm();
	if (err)
		return err;
	err = hc_dequeue_slot(f, &idx, &seq, &slen, 0, false, false);
	if (err)
		return err;
	msg.slot = (u32)idx;
	msg.len = (u32)slen;
	msg.seq = seq;
	if (copy_to_user(ua, &msg, sizeof(msg))) {
		hc_requeue_slot(idx, seq);
		return -EFAULT;
	}
	return 0;
}

static long hc_ioctl_complete(struct xnu_hostcall_msg __user *ua)
{
	struct xnu_hostcall_msg msg;
	struct hc_slot *s;

	if (copy_from_user(&msg, ua, sizeof(msg)))
		return -EFAULT;
	if (msg.slot >= HC_SLOTS)
		return -EINVAL;
	s = &hc_slots[msg.slot];
	if (msg.len > s->cap)
		return -EMSGSIZE;

	spin_lock(&hc_lock);
	if (s->state != HC_INFLIGHT || s->seq != msg.seq) {
		spin_unlock(&hc_lock);
		return -ESTALE;
	}
	s->len = msg.len;
	s->result = (long)msg.result;
	smp_wmb();
	WRITE_ONCE(s->state, HC_DONE);
	spin_unlock(&hc_lock);
	if (wq_has_sleeper(&s->done_wait))
		wake_up(&s->done_wait);
	return 0;
}

static long hc_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	if (cmd == XNU_HOSTCALL_XLATE)
		return hc_xlate((struct xnu_hostcall_xlate __user *)arg);
	if (cmd == XNU_HOSTCALL_PIN || cmd == XNU_HOSTCALL_UNPIN)
		return hc_pin(f->private_data, cmd, (struct xnu_hostcall_range __user *)arg);
	if (cmd == XNU_HOSTCALL_SHM_INFO)
		return hc_shm_info((struct xnu_hostcall_shm_info __user *)arg);
	if (cmd == XNU_HOSTCALL_DEQUEUE)
		return hc_ioctl_dequeue(f, (struct xnu_hostcall_msg __user *)arg);
	if (cmd == XNU_HOSTCALL_COMPLETE)
		return hc_ioctl_complete((struct xnu_hostcall_msg __user *)arg);
	return -ENOTTY;
}

static int hc_mmap(struct file *f, struct vm_area_struct *vma)
{
	int err = hc_ensure_shm();

	if (err)
		return err;
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 3, 0)
	vm_flags_set(vma, VM_DONTDUMP | VM_DONTEXPAND);
#else
	vma->vm_flags |= VM_DONTDUMP | VM_DONTEXPAND;
#endif
	return remap_vmalloc_range(vma, hc_shm, vma->vm_pgoff);
}

static int hc_dev_open(struct inode *i, struct file *f)
{
	struct hc_file *hf = kzalloc(sizeof(*hf), GFP_KERNEL);

	if (!hf)
		return -ENOMEM;
	mutex_init(&hf->lock);
	INIT_LIST_HEAD(&hf->pins);
	f->private_data = hf;
	spin_lock(&hc_lock);
	hc_open++;
	spin_unlock(&hc_lock);
	return 0;
}

static int hc_dev_release(struct inode *i, struct file *f)
{
	struct hc_file *hf = f->private_data;
	struct hc_pin *p, *next;
	bool closed;
	int s;

	list_for_each_entry_safe(p, next, &hf->pins, link)
		hc_pin_free(p);
	kfree(hf);
	spin_lock(&hc_lock);
	hc_open--;
	closed = (hc_open == 0);
	if (closed) {
		hc_epoch++;
		for (s = 0; s < HC_SLOTS; s++) {
			if (hc_slots[s].state == HC_PENDING) {
				atomic_dec(&hc_pending_cnt);
				hc_slots[s].result = -ENODEV;
				hc_slots[s].len = 0;
				smp_wmb();
				WRITE_ONCE(hc_slots[s].state, HC_DONE);
			} else if (hc_slots[s].state == HC_INFLIGHT) {
				hc_slots[s].result = -ENODEV;
				hc_slots[s].len = 0;
				smp_wmb();
				WRITE_ONCE(hc_slots[s].state, HC_DONE);
			}
		}
	}
	spin_unlock(&hc_lock);
	if (closed) {
		wake_up_all(&hc_slot_wait);
		for (s = 0; s < HC_SLOTS; s++)
			wake_up(&hc_slots[s].done_wait);	/* calls waiting on this service fail now */
	}
	return 0;
}

static const struct file_operations hc_fops = {
	.owner = THIS_MODULE,
	.open = hc_dev_open,
	.release = hc_dev_release,
	.read = hc_read,
	.write = hc_write,
	.unlocked_ioctl = hc_ioctl,
	.mmap = hc_mmap,
	.llseek = noop_llseek,
};

static struct miscdevice hc_dev = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "xnu-hostcall",
	.fops = &hc_fops,
	.mode = 0600,
};

int fki_hostcall_init(void)
{
	unsigned long off = 0;
	int i;

	for (i = 0; i < HC_SLOTS; i++) {
		unsigned long cap = i < HC_SMALL_SLOTS ? HC_SMALL_MAX : HC_MAX;

		init_waitqueue_head(&hc_slots[i].done_wait);
		hc_slots[i].off = off;
		hc_slots[i].cap = cap;
		hc_slots[i].state = HC_FREE;
		off += cap;
	}
	return misc_register(&hc_dev);
}

void fki_hostcall_exit(void)
{
	misc_deregister(&hc_dev);
	vfree(hc_shm);
	hc_shm = NULL;
}
