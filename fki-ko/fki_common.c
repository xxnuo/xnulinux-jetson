// SPDX-License-Identifier: GPL-2.0-only
/*
 * Foreign kernel interface, version 1 (architecture-independent core).
 * See fki.h.
 *
 * Exports are plain EXPORT_SYMBOL on purpose: this file defines a narrow,
 * stable, semantic interface of its own, and nothing behind it is
 * re-exported.
 */
#include "fki.h"
#include "fki_internal.h"
#include <linux/blkdev.h>
#include <linux/bvec.h>
#include <linux/cpumask.h>
#include <linux/delay.h>
#include <linux/err.h>
#include <linux/etherdevice.h>
#include <linux/falloc.h>
#include <linux/fcntl.h>
#include <linux/firmware.h>
#include <linux/fs.h>
#include <linux/hrtimer.h>
#include <linux/irqflags.h>
#include <linux/kthread.h>
#include <linux/math64.h>
#include <linux/mm.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/netdevice.h>
#include <linux/preempt.h>
#include <linux/printk.h>
#include <linux/random.h>
#include <linux/sched.h>
#include <linux/skbuff.h>
#include <linux/slab.h>
#include <linux/smp.h>
#include <linux/spinlock.h>
#include <linux/timekeeping.h>
#include <linux/uio.h>

int fki_version(void)
{
	return FKI_VERSION;
}
EXPORT_SYMBOL(fki_version);

void fki_log(const char *s, unsigned long len)
{
	pr_info("fki: %.*s\n", (int)len, s);
}
EXPORT_SYMBOL(fki_log);

/* what an operator must see even with the console quiet (an XNU panic, a CPU gone silent): KERN_ALERT */
void fki_log_alert(const char *s, unsigned long len)
{
	pr_alert("fki: %.*s\n", (int)len, s);
}
EXPORT_SYMBOL(fki_log_alert);

int fki_blob_get(const char *name, const void **data, unsigned long *size, void **handle)
{
	const struct firmware *fw;
	int err = request_firmware(&fw, name, NULL);

	if (err)
		return err;
	*data = fw->data;
	*size = fw->size;
	*handle = (void *)fw;
	return 0;
}
EXPORT_SYMBOL(fki_blob_get);

void fki_blob_put(void *handle)
{
	release_firmware(handle);
}
EXPORT_SYMBOL(fki_blob_put);

void fki_random(void *buf, unsigned long len)
{
	get_random_bytes(buf, len);
}
EXPORT_SYMBOL(fki_random);

int fki_random_wait(void)
{
	return wait_for_random_bytes();
}
EXPORT_SYMBOL(fki_random_wait);

static int cpu_list[NR_CPUS];
static int cpu_list_n;
module_param_array(cpu_list, int, &cpu_list_n, 0444);

int fki_cpu_map(int cpu)
{
	if (!cpu_list_n)
		return cpu;
	return cpu >= 0 && cpu < cpu_list_n ? cpu_list[cpu] : -1;
}

int fki_bind_cpu(int cpu)
{
	cpu = fki_cpu_map(cpu);
	if (cpu < 0 || cpu >= nr_cpu_ids || !cpu_online(cpu))
		return -EINVAL;
	return set_cpus_allowed_ptr(current, cpumask_of(cpu));
}
EXPORT_SYMBOL(fki_bind_cpu);

int fki_num_cpus(void)
{
	return cpu_list_n ? cpu_list_n : num_online_cpus();
}
EXPORT_SYMBOL(fki_num_cpus);

void *fki_thread_start(int (*fn)(void *), void *arg, int cpu, const char *name)
{
	struct task_struct *t;

	cpu = fki_cpu_map(cpu);
	if (cpu < 0 || cpu >= nr_cpu_ids || !cpu_online(cpu))
		return NULL;
	t = kthread_create(fn, arg, "%s", name);
	if (IS_ERR(t))
		return NULL;
	kthread_bind(t, cpu);
	get_task_struct(t);
	wake_up_process(t);
	return t;
}
EXPORT_SYMBOL(fki_thread_start);

static bool fki_cpu_in_list(int cpu)
{
	int i;

	for (i = 0; i < cpu_list_n; i++) {
		if (cpu_list[i] == cpu)
			return true;
	}
	return false;
}

void *fki_thread_start_host(int (*fn)(void *), void *arg, const char *name)
{
	struct task_struct *t;
	int cpu, host_cpu = -1;

	if (cpu_list_n > 0) {
		for_each_online_cpu(cpu) {
			if (!fki_cpu_in_list(cpu)) {
				host_cpu = cpu;
				break;
			}
		}
	} else {
		host_cpu = cpumask_last(cpu_online_mask);
	}
	t = kthread_create(fn, arg, "%s", name);
	if (IS_ERR(t))
		return NULL;
	if (host_cpu >= 0 && host_cpu < nr_cpu_ids && cpu_online(host_cpu)) {
		kthread_bind(t, host_cpu);
		pr_info("fki: started host thread %s on Linux CPU %d\n", name, host_cpu);
	} else {
		pr_info("fki: started host thread %s (unbound)\n", name);
	}
	get_task_struct(t);
	wake_up_process(t);
	return t;
}
EXPORT_SYMBOL(fki_thread_start_host);

void fki_thread_stop(void *thread)
{
	if (thread) {
		kthread_stop(thread);
		put_task_struct(thread);
	}
}
EXPORT_SYMBOL(fki_thread_stop);

int fki_thread_should_stop(void)
{
	return kthread_should_stop();
}
EXPORT_SYMBOL(fki_thread_should_stop);

void fki_thread_wait(const volatile unsigned long *flag)
{
	for (;;) {
		set_current_state(TASK_INTERRUPTIBLE);
		if (READ_ONCE(*flag) || kthread_should_stop())
			break;
		schedule();
	}
	__set_current_state(TASK_RUNNING);
}
EXPORT_SYMBOL(fki_thread_wait);

void fki_thread_wait_timeout(const volatile unsigned long *flag, unsigned int ms)
{
	unsigned long timeout = msecs_to_jiffies(ms);

	if (!timeout)
		timeout = 1;
	set_current_state(TASK_INTERRUPTIBLE);
	if ((!flag || !READ_ONCE(*flag)) && !kthread_should_stop())
		schedule_timeout(timeout);
	__set_current_state(TASK_RUNNING);
}
EXPORT_SYMBOL(fki_thread_wait_timeout);

static void fki_thread_wake_body(void *p)
{
	wake_up_process((struct task_struct *)p);
}

void fki_thread_wake(void *thread)
{
	if (thread)
		fki_arch_linux_runs(fki_thread_wake_body, thread);
}
EXPORT_SYMBOL(fki_thread_wake);

void fki_msleep(unsigned int ms)
{
	unsigned long t = msecs_to_jiffies(ms) + 1;

	while (t)
		t = schedule_timeout_idle(t);
}
EXPORT_SYMBOL(fki_msleep);

/* ---- running Linux from inside fki_enter() ---- */

struct fki_runs {
	void (*fn)(void *);
	void *arg;
};

/* fn runs with interrupts on and turns them off again; then, before the foreign kernel resumes, fki_fpsimd_forget */
static void fki_runs_then_forget(void *p)
{
	struct fki_runs *r = p;

	r->fn(r->arg);
	local_irq_enable();
	fki_fpsimd_forget();
	local_irq_disable();
}

static void fki_linux_runs(void (*fn)(void *), void *arg)
{
	struct fki_runs r = { fn, arg };

	fki_arch_linux_runs(fki_runs_then_forget, &r);
}

void fki_linux_runs_ext(void (*fn)(void *), void *arg)
{
	fki_linux_runs(fn, arg);
}

struct fki_idle_args { fki_u64 ns; const volatile unsigned int *wake; };

static struct task_struct *fki_idle_task[NR_CPUS];	/* the task sleeping in fki_idle_until on each CPU, for wakeups */
static atomic_t fki_net_rx_kick = ATOMIC_INIT(0);	/* one-shot wakeup flag set by fki_net_xmit for guest CPU 0 */

static void fki_idle_body(void *p)
{
	struct fki_idle_args *a = p;
	ktime_t t = ns_to_ktime(a->ns);
	u64 slack = min_t(u64, a->ns >> 2, 50000ULL);
	int cpu = smp_processor_id();
	bool net_wake = false;

	local_irq_enable();
	preempt_enable();
	set_current_state(TASK_IDLE);
	WRITE_ONCE(fki_idle_task[cpu], current);
	smp_mb();	/* pairs with fki_kick_cpu & fki_net_xmit: they see this task, or this sees the word they set first */
	if (cpu == fki_cpu_map(0) && atomic_read(&fki_net_rx_kick))
		net_wake = atomic_xchg(&fki_net_rx_kick, 0) != 0;
	if (!net_wake && (!a->wake || !READ_ONCE(*a->wake)))
		schedule_hrtimeout_range(&t, slack, HRTIMER_MODE_REL);
	__set_current_state(TASK_RUNNING);
	WRITE_ONCE(fki_idle_task[cpu], NULL);
	preempt_disable();
	local_irq_disable();
}

static void fki_yield_body(void *p)
{
	local_irq_enable();
	preempt_enable();
	cond_resched();
	preempt_disable();
	local_irq_disable();
}

void fki_idle_until(fki_u64 counter_deadline, fki_u64 max_ns, const volatile unsigned int *wake)
{
	u64 now = fki_counter(), freq = fki_counter_frequency(), ns;
	struct fki_idle_args a;

	if (counter_deadline <= now) {
		/* already due: still let Linux take its interrupts and reschedule (an idle loop that never sleeps starves it) */
		fki_linux_runs(fki_yield_body, NULL);
		return;
	}
	ns = div64_u64((counter_deadline - now) * 1000000ULL, freq) * 1000ULL;
	if (ns > max_ns)
		ns = max_ns;
	a.ns = ns;
	a.wake = wake;
	fki_linux_runs(fki_idle_body, &a);
}
EXPORT_SYMBOL(fki_idle_until);

void fki_yield(void)
{
	fki_linux_runs(fki_yield_body, NULL);
}
EXPORT_SYMBOL(fki_yield);

/*
 * Make the foreign kernel on a CPU look at what another CPU left for it: wake it if it sleeps in fki_idle_until,
 * otherwise interrupt that CPU (its user code runs with interrupts on; its kernel looks where it enables its own).
 * Callable with interrupts off.
 */
static atomic_t fki_kick_claimed[NR_CPUS];
static void fki_kick_fn(void *unused) { atomic_set_release(&fki_kick_claimed[smp_processor_id()], 0); }
static DEFINE_PER_CPU(call_single_data_t, fki_kick_csd);

void fki_kick_cpu(int cpu)
{
	struct task_struct *t;

	cpu = fki_cpu_map(cpu);
	if (cpu < 0 || cpu >= nr_cpu_ids)
		return;
	smp_mb();	/* the caller's pending word before the idle task: pairs with fki_idle_body */
	t = READ_ONCE(fki_idle_task[cpu]);
	if (t)
		wake_up_process(t);
	else if (cpu != smp_processor_id() && atomic_cmpxchg_acquire(&fki_kick_claimed[cpu], 0, 1) == 0) {
		/* irq_work_queue_on is not exported; an IPI already on its way (claimed) is just as good */
		if (smp_call_function_single_async(cpu, per_cpu_ptr(&fki_kick_csd, cpu)))
			atomic_set_release(&fki_kick_claimed[cpu], 0);
	}
}
EXPORT_SYMBOL(fki_kick_cpu);

void fki_realtime(fki_u64 *sec, fki_u64 *nsec)
{
	struct timespec64 ts;

	ktime_get_real_ts64(&ts);
	*sec = ts.tv_sec;
	*nsec = ts.tv_nsec;
}
EXPORT_SYMBOL(fki_realtime);

/*
 * A virtual Ethernet link to the foreign kernel: the Linux netdev "xnu0". What Linux transmits on xnu0 is queued for
 * the foreign kernel (fki_net_recv); what the foreign kernel sends (fki_net_send) arrives on xnu0 as received frames.
 */
#define FKI_NET_QLEN 4096
static struct net_device *fki_netdev;
static struct sk_buff_head fki_net_rxq;	/* Linux -> foreign */
static DEFINE_SPINLOCK(fki_net_notify_lock);
static void (*fki_net_rx_notify_fn)(void);

void fki_net_set_rx_notify(void (*fn)(void))
{
	unsigned long flags;

	spin_lock_irqsave(&fki_net_notify_lock, flags);
	fki_net_rx_notify_fn = fn;
	spin_unlock_irqrestore(&fki_net_notify_lock, flags);
}
EXPORT_SYMBOL(fki_net_set_rx_notify);

static netdev_tx_t fki_net_xmit(struct sk_buff *skb, struct net_device *dev)
{
	int first = fki_cpu_map(0);	/* the foreign kernel's first CPU: Linux's CPU 0, or the first of cpu_list */
	struct task_struct *t;
	unsigned long flags;
	unsigned int qlen;
	bool notified = false;

	if (skb_queue_len(&fki_net_rxq) >= FKI_NET_QLEN) {
		dev->stats.tx_dropped++;
		dev_kfree_skb_any(skb);
		return NETDEV_TX_OK;
	}
	dev->stats.tx_packets++;
	dev->stats.tx_bytes += skb->len;
	skb_queue_tail(&fki_net_rxq, skb);
	qlen = skb_queue_len(&fki_net_rxq);
	atomic_set(&fki_net_rx_kick, 1);
	smp_mb();
	spin_lock_irqsave(&fki_net_notify_lock, flags);
	if (fki_net_rx_notify_fn) {
		fki_net_rx_notify_fn();
		notified = true;
	}
	spin_unlock_irqrestore(&fki_net_notify_lock, flags);
	if (!notified || qlen == 1) {
		t = first >= 0 && first < nr_cpu_ids ? READ_ONCE(fki_idle_task[first]) : NULL;
		if (t)
			wake_up_process(t);	/* the foreign kernel's first CPU is idle: let it see the frame now */
	}
	return NETDEV_TX_OK;
}

static int fki_net_up(struct net_device *dev) { netif_start_queue(dev); return 0; }
static int fki_net_down(struct net_device *dev) { netif_stop_queue(dev); return 0; }

static const struct net_device_ops fki_net_ops = {
	.ndo_open = fki_net_up,
	.ndo_stop = fki_net_down,
	.ndo_start_xmit = fki_net_xmit,
	.ndo_set_mac_address = eth_mac_addr,
	.ndo_validate_addr = eth_validate_addr,
};

struct fki_net_io { const void *in; void *out; unsigned long len; long result; };

static void fki_net_send_body(void *p)
{
	struct fki_net_io *io = p;
	struct sk_buff *skb;

	io->result = -ENODEV;
	if (!fki_netdev)
		return;
	if (io->len < ETH_HLEN || io->len > 9018 ||
	    io->len > READ_ONCE(fki_netdev->mtu) + ETH_HLEN + 4) {
		io->result = -EMSGSIZE;
		return;
	}
	skb = netdev_alloc_skb(fki_netdev, io->len + NET_IP_ALIGN);
	if (!skb) {
		fki_netdev->stats.rx_dropped++;
		io->result = -ENOMEM;
		return;
	}
	skb_reserve(skb, NET_IP_ALIGN);
	skb_put_data(skb, io->in, io->len);
	skb->protocol = eth_type_trans(skb, fki_netdev);
	skb->ip_summed = CHECKSUM_UNNECESSARY;
	fki_netdev->stats.rx_packets++;
	fki_netdev->stats.rx_bytes += io->len;
	local_irq_enable();	/* netif_rx re-enables bottom halves, which must not happen with interrupts off */
	netif_rx(skb);
	local_irq_disable();
	io->result = io->len;
}

long fki_net_send(const void *frame, unsigned long len)
{
	struct fki_net_io io = { .in = frame, .len = len };

	/* preempt stays disabled throughout fki_net_send_body so no user task can run; skip fki_fpsimd_forget */
	fki_arch_linux_runs(fki_net_send_body, &io);
	return io.result;
}
EXPORT_SYMBOL(fki_net_send);

static void fki_net_recv_body(void *p)
{
	struct fki_net_io *io = p;
	struct sk_buff *skb = skb_dequeue(&fki_net_rxq);

	io->result = 0;
	if (!skb)
		return;
	if (skb->len > io->len) {
		io->result = -EMSGSIZE;
	} else if (skb_copy_bits(skb, 0, io->out, skb->len) == 0) {
		io->result = skb->len;
	} else {
		io->result = -EIO;
	}
	dev_consume_skb_any(skb);
}

long fki_net_recv(void *buf, unsigned long len)
{
	struct fki_net_io io = { .out = buf, .len = len };

	fki_linux_runs(fki_net_recv_body, &io);
	return io.result;
}
EXPORT_SYMBOL(fki_net_recv);

#define FKI_NET_BATCH_MAX_FRAMES 64

static void fki_net_recv_batch_body(void *p)
{
	struct fki_net_io *io = p;
	struct sk_buff_head local_q;
	struct sk_buff *skb;
	unsigned long flags, pos = 0, used = 0;
	unsigned int count = 0;
	char *out = io->out;

	io->result = 0;
	if (!out || io->len < 4)
		return;
	__skb_queue_head_init(&local_q);
	spin_lock_irqsave(&fki_net_rxq.lock, flags);
	while (count < FKI_NET_BATCH_MAX_FRAMES) {
		unsigned long need;

		skb = skb_peek(&fki_net_rxq);
		if (!skb)
			break;
		need = 4UL + ALIGN(skb->len, 4UL);
		if (need > io->len) {
			/* drop oversized frame so it cannot wedge the RX queue */
			__skb_unlink(skb, &fki_net_rxq);
			dev_kfree_skb_any(skb);
			continue;
		}
		if (used + need > io->len)
			break;
		__skb_unlink(skb, &fki_net_rxq);
		__skb_queue_tail(&local_q, skb);
		used += need;
		count++;
	}
	spin_unlock_irqrestore(&fki_net_rxq.lock, flags);

	while ((skb = __skb_dequeue(&local_q)) != NULL) {
		u32 flen = skb->len;
		unsigned long need = 4UL + ALIGN(flen, 4UL);

		if (skb_copy_bits(skb, 0, out + pos + 4, flen) == 0) {
			memcpy(out + pos, &flen, sizeof(flen));
			pos += need;
		}
		dev_consume_skb_any(skb);
	}
	io->result = (long)pos;
}

long fki_net_recv_batch(void *buf, unsigned long len)
{
	struct fki_net_io io = { .out = buf, .len = len };

	fki_linux_runs(fki_net_recv_batch_body, &io);
	return io.result;
}
EXPORT_SYMBOL(fki_net_recv_batch);

long fki_net_pending(void)
{
	return skb_queue_len_lockless(&fki_net_rxq);
}
EXPORT_SYMBOL(fki_net_pending);

/* ---- host file backing store ---- */

static void *fki_file_open_flags(const char *path, int writable, int extra_flags, fki_u64 *size)
{
	struct file *f = filp_open(path, (writable ? O_RDWR : O_RDONLY) | O_LARGEFILE | extra_flags, 0);

	if (IS_ERR(f))
		return NULL;
	if (size)	/* the mapping's host: a block device's own size (a device node's inode says 0) */
		*size = i_size_read(f->f_mapping->host);
	return f;
}

void *fki_file_open(const char *path, int writable, fki_u64 *size)
{
	return fki_file_open_flags(path, writable, 0, size);
}
EXPORT_SYMBOL(fki_file_open);

void *fki_file_open_direct(const char *path, int writable, fki_u64 *size)
{
	return fki_file_open_flags(path, writable, O_DIRECT, size);
}
EXPORT_SYMBOL(fki_file_open_direct);

#define FKI_FILE_CHUNK (1024UL << 10)
#define FKI_FILE_KMALLOC_MAX (64UL << 10)
#define FKI_BOUNCE_POOL_SLOTS 16

static DEFINE_MUTEX(fki_bounce_init_lock);
static DEFINE_SPINLOCK(fki_bounce_lock);
static void *fki_bounce_pool[FKI_BOUNCE_POOL_SLOTS];
static u16 fki_bounce_busy;
static bool fki_bounce_ready;

static void fki_bounce_ensure_init(void)
{
	int i;

	if (likely(smp_load_acquire(&fki_bounce_ready)))
		return;
	mutex_lock(&fki_bounce_init_lock);
	if (!fki_bounce_ready) {
		for (i = 0; i < FKI_BOUNCE_POOL_SLOTS; i++) {
			if (!fki_bounce_pool[i])
				fki_bounce_pool[i] = kvmalloc(FKI_FILE_CHUNK, GFP_KERNEL);
		}
		smp_store_release(&fki_bounce_ready, true);
	}
	mutex_unlock(&fki_bounce_init_lock);
}

static void *fki_bounce_get(unsigned long alloc_len, int *slot_out)
{
	unsigned long flags;
	int slot = -1, i;

	fki_bounce_ensure_init();
	spin_lock_irqsave(&fki_bounce_lock, flags);
	for (i = 0; i < FKI_BOUNCE_POOL_SLOTS; i++) {
		if (!(fki_bounce_busy & (1U << i)) && fki_bounce_pool[i]) {
			fki_bounce_busy |= (1U << i);
			slot = i;
			break;
		}
	}
	spin_unlock_irqrestore(&fki_bounce_lock, flags);
	if (slot >= 0) {
		*slot_out = slot;
		return fki_bounce_pool[slot];
	}
	*slot_out = -1;
	return alloc_len <= FKI_FILE_KMALLOC_MAX ? kmalloc(alloc_len, GFP_KERNEL)
						 : kvmalloc(alloc_len, GFP_KERNEL);
}

static void fki_bounce_put(void *bounce, int slot, unsigned long alloc_len)
{
	if (!bounce)
		return;
	if (slot >= 0) {
		unsigned long flags;

		spin_lock_irqsave(&fki_bounce_lock, flags);
		fki_bounce_busy &= ~(1U << slot);
		spin_unlock_irqrestore(&fki_bounce_lock, flags);
		return;
	}
	if (alloc_len <= FKI_FILE_KMALLOC_MAX)
		kfree(bounce);
	else
		kvfree(bounce);
}

static void fki_bounce_free_all(void)
{
	int i;

	mutex_lock(&fki_bounce_init_lock);
	for (i = 0; i < FKI_BOUNCE_POOL_SLOTS; i++) {
		kvfree(fki_bounce_pool[i]);
		fki_bounce_pool[i] = NULL;
	}
	fki_bounce_busy = 0;
	smp_store_release(&fki_bounce_ready, false);
	mutex_unlock(&fki_bounce_init_lock);
}

#define FKI_DIO_SLOTS 32
#define FKI_DIO_VECS  256
#define FKI_DIO_STACK_VECS 16

static DEFINE_MUTEX(fki_dio_init_lock);
static DEFINE_SPINLOCK(fki_dio_lock);
static struct bio_vec *fki_dio_bvecs[FKI_DIO_SLOTS];
static u32 fki_dio_busy;
static bool fki_dio_ready;

static void fki_dio_bvec_ensure_init(void)
{
	int i;

	if (likely(smp_load_acquire(&fki_dio_ready)))
		return;
	mutex_lock(&fki_dio_init_lock);
	if (!fki_dio_ready) {
		for (i = 0; i < FKI_DIO_SLOTS; i++) {
			if (!fki_dio_bvecs[i])
				fki_dio_bvecs[i] = kcalloc(FKI_DIO_VECS, sizeof(struct bio_vec), GFP_KERNEL);
		}
		smp_store_release(&fki_dio_ready, true);
	}
	mutex_unlock(&fki_dio_init_lock);
}

static struct bio_vec *fki_dio_bvec_get(int *slot_out, unsigned int *max_vecs,
					struct bio_vec *stack_bvecs)
{
	unsigned long flags;
	int slot = -1, i;

	fki_dio_bvec_ensure_init();
	spin_lock_irqsave(&fki_dio_lock, flags);
	for (i = 0; i < FKI_DIO_SLOTS; i++) {
		if (!(fki_dio_busy & (1U << i)) && fki_dio_bvecs[i]) {
			fki_dio_busy |= (1U << i);
			slot = i;
			break;
		}
	}
	spin_unlock_irqrestore(&fki_dio_lock, flags);
	if (slot >= 0) {
		*slot_out = slot;
		*max_vecs = FKI_DIO_VECS;
		return fki_dio_bvecs[slot];
	}
	*slot_out = -1;
	*max_vecs = FKI_DIO_STACK_VECS;
	return stack_bvecs;
}

static void fki_dio_bvec_put(int slot)
{
	unsigned long flags;

	if (slot < 0)
		return;
	spin_lock_irqsave(&fki_dio_lock, flags);
	fki_dio_busy &= ~(1U << slot);
	spin_unlock_irqrestore(&fki_dio_lock, flags);
}

static void fki_dio_bvec_free_all(void)
{
	int i;

	mutex_lock(&fki_dio_init_lock);
	for (i = 0; i < FKI_DIO_SLOTS; i++) {
		kfree(fki_dio_bvecs[i]);
		fki_dio_bvecs[i] = NULL;
	}
	fki_dio_busy = 0;
	smp_store_release(&fki_dio_ready, false);
	mutex_unlock(&fki_dio_init_lock);
}

static long fki_file_rw_body(void *file, int write, void *buf, unsigned long len, fki_u64 off);
struct fki_file_args { void *file; int write; void *buf; unsigned long len; fki_u64 off; long ret; };
static void fki_file_rw_thunk(void *p)
{
	struct fki_file_args *a = p;
	a->ret = fki_file_rw_body(a->file, a->write, a->buf, a->len, a->off);
}

long fki_file_rw(void *file, int write, void *buf, unsigned long len, fki_u64 off)
{
	struct fki_file_args a = { file, write, buf, len, off, -EIO };

	if (!file || (write && !(((struct file *)file)->f_mode & FMODE_WRITE)))
		return -EBADF;		/* (a file opened to read: kernel_write() says so with a WARN) */
	fki_linux_runs(fki_file_rw_thunk, &a);
	return a.ret;
}
EXPORT_SYMBOL(fki_file_rw);

static long fki_file_rw_body(void *file, int write, void *buf, unsigned long len, fki_u64 off)
{
	struct file *f = file;
	unsigned char small_buf[512];
	unsigned long alloc_len = min(len, FKI_FILE_CHUNK);
	unsigned long done = 0;
	long ret = 0;
	int slot = -1;
	bool use_stack = alloc_len <= sizeof(small_buf);
	void *bounce;

	if (!len)
		return 0;
	local_irq_enable();
	preempt_enable();
	bounce = use_stack ? (void *)small_buf : fki_bounce_get(alloc_len, &slot);
	if (!bounce)
		ret = -ENOMEM;
	while (bounce && done < len) {
		unsigned long n = min(len - done, FKI_FILE_CHUNK);
		loff_t pos = off + done;
		ssize_t r;

		if (write) {
			preempt_disable(); local_irq_disable();
			memcpy(bounce, (char *)buf + done, n);
			local_irq_enable(); preempt_enable();
			r = kernel_write(f, bounce, n, &pos);
		} else {
			r = kernel_read(f, bounce, n, &pos);
			if (r > 0) {
				preempt_disable(); local_irq_disable();
				memcpy((char *)buf + done, bounce, r);
				local_irq_enable(); preempt_enable();
			}
		}
		if (r < 0) {
			ret = r;
			break;
		}
		done += r;
		if ((unsigned long)r < n)
			break;
	}
	if (!use_stack)
		fki_bounce_put(bounce, slot, alloc_len);
	preempt_disable();
	local_irq_disable();
	return ret < 0 && !done ? ret : (long)done;
}

static void fki_file_sync_thunk(void *p)
{
	struct fki_file_args *a = p;

	local_irq_enable();
	preempt_enable();
	a->ret = vfs_fsync(a->file, 0);
	preempt_disable();
	local_irq_disable();
}

long fki_file_sync(void *file)
{
	struct fki_file_args a = { .file = file, .ret = -EIO };

	if (!file)
		return -EBADF;
	fki_linux_runs(fki_file_sync_thunk, &a);
	return a.ret;
}
EXPORT_SYMBOL(fki_file_sync);

long fki_file_fsync(void *file)
{
	if (!file)
		return -EBADF;
	return vfs_fsync(file, 0);
}
EXPORT_SYMBOL(fki_file_fsync);

struct fki_file_direct_args {
	void *file;
	void *dio_file;
	int write;
	void *buf;
	void * const *linux_pages;
	unsigned int nr_pages;
	unsigned long len;
	fki_u64 off;
	long ret;
};

static long fki_file_rw_direct_body(const struct fki_file_direct_args *a)
{
	struct file *df = a->dio_file ? (struct file *)a->dio_file : (struct file *)a->file;
	struct bio_vec stack_bvecs[FKI_DIO_STACK_VECS];
	struct bio_vec *bvecs;
	unsigned int max_vecs = 0;
	unsigned long len = a->len;
	unsigned long done = 0;
	long ret = 0;
	int slot = -1;
	bool fallback = false;

	if (!len)
		return 0;
	local_irq_enable();
	preempt_enable();
	/* Small I/Os (<= 64 KiB: 4K random IOPS & APFS metadata) use stack_bvecs directly with zero lock contention. */
	if (len <= ((unsigned long)FKI_DIO_STACK_VECS << PAGE_SHIFT)) {
		bvecs = stack_bvecs;
		max_vecs = FKI_DIO_STACK_VECS;
	} else {
		bvecs = fki_dio_bvec_get(&slot, &max_vecs, stack_bvecs);
	}
	while (done < len) {
		unsigned long left = len - done;
		unsigned long chunk = 0;
		unsigned int nvecs = 0;
		struct iov_iter iter;
		loff_t pos = a->off + done;
		ssize_t r;

		while (chunk < left && nvecs < max_vecs) {
			unsigned long cur;
			unsigned long seg;

			if (a->linux_pages) {
				unsigned int p_idx = (unsigned int)((done + chunk) >> 12);

				if (p_idx >= a->nr_pages)
					break;
				cur = (unsigned long)a->linux_pages[p_idx];
				if (cur & 4095UL)
					break;
				seg = min(left - chunk, 4096UL);
			} else {
				cur = (unsigned long)a->buf + done + chunk;
				seg = min(left - chunk, PAGE_SIZE - offset_in_page(cur));
			}
			if (!virt_addr_valid((void *)cur))
				break;
			bvec_set_page(&bvecs[nvecs], virt_to_page((void *)cur),
				      (unsigned int)seg, offset_in_page((void *)cur));
			nvecs++;
			chunk += seg;
		}
		if (!nvecs) {
			fallback = true;
			break;
		}
		iov_iter_bvec(&iter, a->write ? ITER_SOURCE : ITER_DEST, bvecs, nvecs, chunk);
		r = a->write ? vfs_iter_write(df, &iter, &pos, 0)
			     : vfs_iter_read(df, &iter, &pos, 0);
		if (r == -EINVAL) {
			fallback = true;
			break;
		}
		if (r < 0) {
			ret = r;
			break;
		}
		if (r == 0)
			break;
		done += r;
		if ((unsigned long)r < chunk)
			break;
	}
	fki_dio_bvec_put(slot);
	preempt_disable();
	local_irq_disable();
	if (fallback) {
		if (!a->buf)
			return done ? (long)done : -EINVAL;
		{
			long fb = fki_file_rw_body(a->file, a->write, (char *)a->buf + done,
						   len - done, a->off + done);

			if (fb < 0)
				return done ? (long)done : fb;
			return (long)(done + (unsigned long)fb);
		}
	}
	return ret < 0 && !done ? ret : (long)done;
}

static void fki_file_rw_direct_thunk(void *p)
{
	struct fki_file_direct_args *a = p;

	a->ret = fki_file_rw_direct_body(a);
}

static long fki_file_rw_direct_common(void *file, void *dio_file, int write, void *buf,
				      void * const *linux_pages, unsigned int nr_pages,
				      unsigned long len, fki_u64 off)
{
	struct fki_file_direct_args a = {
		file, dio_file, write, buf, linux_pages, nr_pages, len, off, -EIO
	};

	if (!file || (write && !(((struct file *)file)->f_mode & FMODE_WRITE)))
		return -EBADF;
	if (!len)
		return 0;
	if (!dio_file && !linux_pages)
		return buf ? fki_file_rw(file, write, buf, len, off) : -EINVAL;
	if ((((unsigned long)buf) | len | off) & 4095ULL)
		return buf ? fki_file_rw(file, write, buf, len, off) : -EINVAL;
	if (linux_pages && (unsigned long)nr_pages != (len >> 12))
		return buf ? fki_file_rw(file, write, buf, len, off) : -EINVAL;
	fki_linux_runs(fki_file_rw_direct_thunk, &a);
	return a.ret;
}

long fki_file_rw_direct(void *file, void *dio_file, int write, void *buf, unsigned long len, fki_u64 off)
{
	return fki_file_rw_direct_common(file, dio_file, write, buf, NULL, 0, len, off);
}
EXPORT_SYMBOL(fki_file_rw_direct);

long fki_file_rw_direct_pages(void *file, void *dio_file, int write, void *xnu_buf,
			      void * const *linux_pages, unsigned int nr_pages,
			      unsigned long len, fki_u64 off)
{
	return fki_file_rw_direct_common(file, dio_file, write, xnu_buf, linux_pages, nr_pages, len, off);
}
EXPORT_SYMBOL(fki_file_rw_direct_pages);

struct fki_file_discard_args {
	void *file;
	fki_u64 off;
	unsigned long len;
	int ret;
};

static int fki_file_discard_body(void *file, fki_u64 off, unsigned long len)
{
	struct file *f = file;
	struct inode *inode = file_inode(f);
	int ret;

	if (!len)
		return 0;
	local_irq_enable();
	preempt_enable();
	if (S_ISBLK(inode->i_mode)) {
#ifdef CONFIG_BLOCK
		if ((off | len) & ((1ULL << SECTOR_SHIFT) - 1)) {
			ret = -EINVAL;
		} else {
			struct block_device *bdev = I_BDEV(f->f_mapping->host);

			ret = bdev ? blkdev_issue_discard(bdev, off >> SECTOR_SHIFT,
							  len >> SECTOR_SHIFT, GFP_KERNEL)
				   : -ENODEV;
		}
#else
		ret = -EOPNOTSUPP;
#endif
	} else if (S_ISREG(inode->i_mode)) {
		if (off > (fki_u64)LLONG_MAX || len > (unsigned long)LLONG_MAX ||
		    (fki_u64)LLONG_MAX - off < len)
			ret = -EINVAL;
		else
			ret = vfs_fallocate(f, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE,
					    (loff_t)off, (loff_t)len);
	} else {
		ret = -EOPNOTSUPP;
	}
	preempt_disable();
	local_irq_disable();
	return ret;
}

static void fki_file_discard_thunk(void *p)
{
	struct fki_file_discard_args *a = p;

	a->ret = fki_file_discard_body(a->file, a->off, a->len);
}

int fki_file_discard(void *file, fki_u64 off, unsigned long len)
{
	struct fki_file_discard_args a = { file, off, len, -EIO };

	if (!file || !(((struct file *)file)->f_mode & FMODE_WRITE))
		return -EBADF;
	if (!len)
		return 0;
	fki_linux_runs(fki_file_discard_thunk, &a);
	return a.ret;
}
EXPORT_SYMBOL(fki_file_discard);

int fki_file_has_data(void *file, fki_u64 off)
{
	struct file *f = file;
	struct inode *inode;

	if (!f)
		return 0;
	inode = file_inode(f);
	if (!inode || !S_ISREG(inode->i_mode))
		return 1;
	return i_size_read(inode) > (loff_t)off;
}
EXPORT_SYMBOL(fki_file_has_data);

long fki_file_pwrite(void *file, const void *buf, unsigned long len, fki_u64 off)
{
	loff_t pos = off;

	if (!file || !(((struct file *)file)->f_mode & FMODE_WRITE))
		return -EBADF;
	return kernel_write(file, buf, len, &pos);
}
EXPORT_SYMBOL(fki_file_pwrite);

void fki_file_close(void *file)
{
	if (file)
		filp_close(file, NULL);
}
EXPORT_SYMBOL(fki_file_close);

/* ---- module init / exit ---- */

static int __init fki_init(void)
{
	struct net_device *dev;
	int err, cpu;

	for_each_possible_cpu(cpu)
		INIT_CSD(per_cpu_ptr(&fki_kick_csd, cpu), fki_kick_fn, NULL);
	err = fki_arch_init();
	if (err)
		return err;
	skb_queue_head_init(&fki_net_rxq);
	err = fki_hostcall_init();
	if (err)
		pr_warn("fki: no /dev/xnu-hostcall (%d)\n", err);
	dev = alloc_etherdev(0);
	if (!dev)
		return 0;	/* no link; the rest of fki still works */
	strscpy(dev->name, "xnu0", IFNAMSIZ);
	dev->netdev_ops = &fki_net_ops;
	eth_hw_addr_random(dev);
	dev->min_mtu = ETH_MIN_MTU;
	dev->max_mtu = 9000;
	err = register_netdev(dev);
	if (err) {
		free_netdev(dev);
		pr_warn("fki: no xnu0 link (%d)\n", err);
		return 0;
	}
	fki_netdev = dev;
	return 0;
}

static void __exit fki_exit(void)
{
	fki_hostcall_exit();
	if (fki_netdev) {
		unregister_netdev(fki_netdev);
		free_netdev(fki_netdev);
		fki_netdev = NULL;
	}
	skb_queue_purge(&fki_net_rxq);
	fki_bounce_free_all();
	fki_dio_bvec_free_all();
	fki_arch_exit();
}
module_init(fki_init);
module_exit(fki_exit);

MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Foreign kernel interface v1");
