// SPDX-License-Identifier: GPL-2.0-or-later
#include <errno.h>
#include <fcntl.h>
#include <math.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <time.h>
#include <unistd.h>

static double now_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

static uint64_t sysctl_u64(const char *name) {
    uint64_t val = 0;
    size_t sz = sizeof(val);
    if (sysctlbyname(name, &val, &sz, NULL, 0) != 0) return 0;
    return sz == 4 ? (uint64_t)(*(uint32_t *)&val) : val;
}

typedef struct {
    int tid;
    int nthreads;
    uint64_t iters;
    uint64_t int_sink;
    double fp_sink;
    uint8_t *src;
    uint8_t *dst;
    size_t chunk;
    uint64_t sum_sink;
} worker_arg_t;

static volatile uint64_t g_sink_u64;
static volatile double g_sink_f64;

static void *cpu_int_worker(void *p) {
    worker_arg_t *a = (worker_arg_t *)p;
    uint64_t x0 = 0x9e3779b97f4a7c15ULL ^ (uint64_t)a->tid;
    uint64_t x1 = 0xc2b2ae3d27d4eb4fULL + (uint64_t)a->tid;
    uint64_t x2 = 0x165667b19e3779f9ULL ^ ((uint64_t)a->tid << 13);
    uint64_t x3 = 0x85ebca77c2b2ae63ULL + ((uint64_t)a->tid << 7);
    const uint64_t m0 = 0xbf58476d1ce4e5b9ULL;
    const uint64_t m1 = 0x94d049bb133111ebULL;
    uint64_t n = a->iters;
    for (uint64_t i = 0; i < n; i++) {
        x0 = (x0 ^ (x0 >> 30)) * m0 + i;
        x1 = (x1 ^ (x1 >> 27)) * m1 + x0;
        x2 = ((x2 << 13) | (x2 >> 51)) ^ (x1 + 0x9e3779b9ULL);
        x3 = ((x3 << 17) | (x3 >> 47)) + (x2 ^ m0);
    }
    a->int_sink = x0 ^ x1 ^ x2 ^ x3;
    return NULL;
}

static void *cpu_fp_worker(void *p) {
    worker_arg_t *a = (worker_arg_t *)p;
    double v0 = 1.0 + 0.001 * a->tid, v1 = 1.1, v2 = 1.2, v3 = 1.3;
    double v4 = 1.4, v5 = 1.5, v6 = 1.6, v7 = 1.7;
    const double mul = 1.0000001;
    const double add = 0.0000003;
    uint64_t n = a->iters;
    for (uint64_t i = 0; i < n; i++) {
        v0 = v0 * mul + add;
        v1 = v1 * mul + add;
        v2 = v2 * mul + add;
        v3 = v3 * mul + add;
        v4 = v4 * mul + add;
        v5 = v5 * mul + add;
        v6 = v6 * mul + add;
        v7 = v7 * mul + add;
    }
    a->fp_sink = v0 + v1 + v2 + v3 + v4 + v5 + v6 + v7;
    return NULL;
}

static void *mem_memcpy_worker(void *p) {
    worker_arg_t *a = (worker_arg_t *)p;
    for (uint64_t i = 0; i < a->iters; i++) {
        memcpy(a->dst, a->src, a->chunk);
        a->dst[0] ^= (uint8_t)i;
    }
    return NULL;
}

static void *mem_read_worker(void *p) {
    worker_arg_t *a = (worker_arg_t *)p;
    const uint64_t *ptr = (const uint64_t *)a->src;
    size_t n = a->chunk / sizeof(uint64_t);
    uint64_t s0 = 0, s1 = 0, s2 = 0, s3 = 0;
    for (uint64_t r = 0; r < a->iters; r++) {
        for (size_t i = 0; i + 3 < n; i += 4) {
            s0 += ptr[i];
            s1 += ptr[i + 1];
            s2 += ptr[i + 2];
            s3 += ptr[i + 3];
        }
    }
    a->sum_sink = s0 + s1 + s2 + s3;
    return NULL;
}

static void *mem_write_worker(void *p) {
    worker_arg_t *a = (worker_arg_t *)p;
    for (uint64_t r = 0; r < a->iters; r++) {
        memset(a->dst, (int)(r + a->tid), a->chunk);
    }
    return NULL;
}

static double run_parallel(int nthreads, void *(*fn)(void *), worker_arg_t *args) {
    pthread_t *th = (pthread_t *)calloc((size_t)nthreads, sizeof(pthread_t));
    double t0 = now_sec();
    for (int i = 0; i < nthreads; i++) {
        if (pthread_create(&th[i], NULL, fn, &args[i]) != 0) {
            perror("pthread_create");
            exit(1);
        }
    }
    for (int i = 0; i < nthreads; i++) pthread_join(th[i], NULL);
    double dt = now_sec() - t0;
    free(th);
    return dt;
}

static void bench_cpu(int nthreads, uint64_t int_iters, uint64_t fp_iters) {
    worker_arg_t *args = (worker_arg_t *)calloc((size_t)nthreads, sizeof(worker_arg_t));
    /* ~12 scalar ops per int_iters loop iteration; 16 FLOPs (8 FMAs) per fp_iters loop iteration */
    const double int_ops_per_iter = 12.0;
    const double fp_flops_per_iter = 16.0;

    args[0].tid = 0;
    args[0].nthreads = 1;
    args[0].iters = int_iters;
    double t_int1 = run_parallel(1, cpu_int_worker, args);
    g_sink_u64 ^= args[0].int_sink;
    double gops1 = ((double)int_iters * int_ops_per_iter) / (t_int1 * 1e9);

    for (int i = 0; i < nthreads; i++) {
        args[i].tid = i;
        args[i].nthreads = nthreads;
        args[i].iters = int_iters;
    }
    double t_intn = run_parallel(nthreads, cpu_int_worker, args);
    for (int i = 0; i < nthreads; i++) g_sink_u64 ^= args[i].int_sink;
    double gopsn = ((double)nthreads * (double)int_iters * int_ops_per_iter) / (t_intn * 1e9);

    args[0].tid = 0;
    args[0].nthreads = 1;
    args[0].iters = fp_iters;
    double t_fp1 = run_parallel(1, cpu_fp_worker, args);
    g_sink_f64 += args[0].fp_sink;
    double gflops1 = ((double)fp_iters * fp_flops_per_iter) / (t_fp1 * 1e9);

    for (int i = 0; i < nthreads; i++) {
        args[i].tid = i;
        args[i].nthreads = nthreads;
        args[i].iters = fp_iters;
    }
    double t_fpn = run_parallel(nthreads, cpu_fp_worker, args);
    for (int i = 0; i < nthreads; i++) g_sink_f64 += args[i].fp_sink;
    double gflopsn = ((double)nthreads * (double)fp_iters * fp_flops_per_iter) / (t_fpn * 1e9);

    printf("[CPU] int  1T: %.2f GOPS (%.1f ms) | %dT: %.2f GOPS (%.1f ms, %.2fx)\n",
           gops1, t_int1 * 1e3, nthreads, gopsn, t_intn * 1e3, gopsn / gops1);
    printf("[CPU] fp64 1T: %.2f GFLOP/s (%.1f ms) | %dT: %.2f GFLOP/s (%.1f ms, %.2fx)\n",
           gflops1, t_fp1 * 1e3, nthreads, gflopsn, t_fpn * 1e3, gflopsn / gflops1);
    free(args);
}

static void bench_mem(int nthreads, size_t total_mb, uint64_t passes) {
    size_t align = 4096;
    size_t total_bytes = (total_mb << 20);
    size_t chunk = (total_bytes / (size_t)nthreads) & ~(align - 1);
    total_bytes = chunk * (size_t)nthreads;

    uint8_t *src = NULL, *dst = NULL;
    if (posix_memalign((void **)&src, align, total_bytes) != 0 ||
        posix_memalign((void **)&dst, align, total_bytes) != 0) {
        fprintf(stderr, "mem alloc failed (%zu MB)\n", total_mb);
        exit(1);
    }
    /* Fault all pages before timing */
    memset(src, 0x5a, total_bytes);
    memset(dst, 0xa5, total_bytes);

    worker_arg_t *args = (worker_arg_t *)calloc((size_t)nthreads, sizeof(worker_arg_t));

    /* 1-thread memcpy on full buffer */
    args[0].tid = 0;
    args[0].src = src;
    args[0].dst = dst;
    args[0].chunk = total_bytes;
    args[0].iters = passes;
    double t_cp1 = run_parallel(1, mem_memcpy_worker, args);
    double gb_cp1 = ((double)total_bytes * (double)passes) / (t_cp1 * 1e9);

    /* N-thread memcpy across partitioned chunks */
    for (int i = 0; i < nthreads; i++) {
        args[i].tid = i;
        args[i].src = src + (size_t)i * chunk;
        args[i].dst = dst + (size_t)i * chunk;
        args[i].chunk = chunk;
        args[i].iters = passes;
    }
    double t_cpn = run_parallel(nthreads, mem_memcpy_worker, args);
    double gb_cpn = ((double)total_bytes * (double)passes) / (t_cpn * 1e9);

    /* N-thread read */
    double t_rdn = run_parallel(nthreads, mem_read_worker, args);
    for (int i = 0; i < nthreads; i++) g_sink_u64 ^= args[i].sum_sink;
    double gb_rdn = ((double)total_bytes * (double)passes) / (t_rdn * 1e9);

    /* N-thread write */
    double t_wrn = run_parallel(nthreads, mem_write_worker, args);
    double gb_wrn = ((double)total_bytes * (double)passes) / (t_wrn * 1e9);

    printf("[MEM] %zu MiB x %llu: memcpy 1T=%.2f GB/s | %dT=%.2f GB/s (R+W=%.2f GB/s) | read %dT=%.2f GB/s | write %dT=%.2f GB/s\n",
           total_bytes >> 20, (unsigned long long)passes, gb_cp1,
           nthreads, gb_cpn, gb_cpn * 2.0, nthreads, gb_rdn, nthreads, gb_wrn);

    free(args);
    free(src);
    free(dst);
}

static void write_all(int fd, const uint8_t *buf, size_t len, off_t off) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = pwrite(fd, buf + done, len - done, off + (off_t)done);
        if (n < 0) {
            if (errno == EINTR) continue;
            perror("pwrite");
            exit(1);
        }
        done += (size_t)n;
    }
}

static void read_all(int fd, uint8_t *buf, size_t len, off_t off) {
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, buf + done, len - done, off + (off_t)done);
        if (n < 0) {
            if (errno == EINTR) continue;
            perror("pread");
            exit(1);
        }
        if (n == 0) {
            fprintf(stderr, "unexpected EOF at %lld\n", (long long)(off + (off_t)done));
            exit(1);
        }
        done += (size_t)n;
    }
}

static uint64_t xorshift64(uint64_t *s) {
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    return (*s = x);
}

static void run_io_pass(const char *path, size_t io_bytes, size_t rand_ops, int nocache) {
    const size_t seq_blk = 1u << 20;
    const size_t rand_blk = 4096;
    uint8_t *buf = NULL;
    if (posix_memalign((void **)&buf, 4096, seq_blk) != 0) {
        perror("posix_memalign");
        exit(1);
    }
    for (size_t i = 0; i < seq_blk; i++) buf[i] = (uint8_t)(i * 131u + 7u);

    int fd = open(path, O_CREAT | O_RDWR | O_TRUNC, 0600);
    if (fd < 0) {
        perror("open");
        exit(1);
    }
#ifdef F_NOCACHE
    if (nocache && fcntl(fd, F_NOCACHE, 1) != 0) {
        perror("fcntl(F_NOCACHE)");
    }
#else
    (void)nocache;
#endif

    double t0 = now_sec();
    for (size_t off = 0; off < io_bytes; off += seq_blk) {
        write_all(fd, buf, seq_blk, (off_t)off);
    }
    if (nocache) fsync(fd);
    double dt_sw = now_sec() - t0;

    if (!nocache) {
        /* Warm/cached sequential read */
        lseek(fd, 0, SEEK_SET);
    }
    t0 = now_sec();
    for (size_t off = 0; off < io_bytes; off += seq_blk) {
        read_all(fd, buf, seq_blk, (off_t)off);
    }
    double dt_sr = now_sec() - t0;
    g_sink_u64 ^= buf[0] ^ buf[seq_blk - 1];

    uint64_t nblocks = io_bytes / rand_blk;
    uint64_t rng = 0x123456789abcdef0ULL;
    t0 = now_sec();
    for (size_t i = 0; i < rand_ops; i++) {
        off_t off = (off_t)((xorshift64(&rng) % nblocks) * rand_blk);
        read_all(fd, buf, rand_blk, off);
    }
    double dt_rr = now_sec() - t0;
    g_sink_u64 ^= buf[0];

    t0 = now_sec();
    for (size_t i = 0; i < rand_ops; i++) {
        off_t off = (off_t)((xorshift64(&rng) % nblocks) * rand_blk);
        buf[0] = (uint8_t)i;
        write_all(fd, buf, rand_blk, off);
    }
    if (nocache) fsync(fd);
    double dt_rw = now_sec() - t0;

    close(fd);
    free(buf);

    double mb = (double)io_bytes / (1024.0 * 1024.0);
    double rmb = ((double)rand_ops * (double)rand_blk) / (1024.0 * 1024.0);
    const char *tag = nocache ? "F_NOCACHE" : "cached   ";
    printf("[IO %s] seqW=%.1f MB/s seqR=%.1f MB/s | 4K randR=%.0f IOPS (%.1f MB/s, %.1f us) | 4K randW=%.0f IOPS (%.1f MB/s, %.1f us)\n",
           tag,
           mb / dt_sw, mb / dt_sr,
           (double)rand_ops / dt_rr, rmb / dt_rr, dt_rr * 1e6 / (double)rand_ops,
           (double)rand_ops / dt_rw, rmb / dt_rw, dt_rw * 1e6 / (double)rand_ops);
}

static void bench_io(const char *dir, size_t io_mb, size_t rand_ops) {
    char path[512];
    snprintf(path, sizeof(path), "%s/darwin-bench-%d.tmp", dir, (int)getpid());
    size_t io_bytes = io_mb << 20;
    run_io_pass(path, io_bytes, rand_ops, 1);
    run_io_pass(path, io_bytes, rand_ops, 0);
    unlink(path);
}

int main(int argc, char **argv) {
    int ncpu = (int)sysctl_u64("hw.ncpu");
    if (ncpu < 1) ncpu = 1;
    uint64_t memsize = sysctl_u64("hw.memsize");
    uint64_t pagesize = sysctl_u64("hw.pagesize");

    int threads = ncpu;
    const char *dir = "/var/tmp";
    size_t mem_mb = 256;
    size_t io_mb = 128;
    size_t rand_ops = 4096;
    uint64_t int_iters = 100000000ULL;
    uint64_t fp_iters = 100000000ULL;
    uint64_t mem_passes = 4;

    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-t") && i + 1 < argc) {
            threads = atoi(argv[++i]);
        } else if (!strcmp(argv[i], "-d") && i + 1 < argc) {
            dir = argv[++i];
        } else if (!strcmp(argv[i], "-m") && i + 1 < argc) {
            mem_mb = (size_t)strtoul(argv[++i], NULL, 10);
        } else if (!strcmp(argv[i], "-f") && i + 1 < argc) {
            io_mb = (size_t)strtoul(argv[++i], NULL, 10);
        } else if (!strcmp(argv[i], "-r") && i + 1 < argc) {
            rand_ops = (size_t)strtoul(argv[++i], NULL, 10);
        } else if (!strcmp(argv[i], "-q") || !strcmp(argv[i], "--quick")) {
            mem_mb = 64;
            io_mb = 64;
            rand_ops = 1024;
            int_iters = 25000000ULL;
            fp_iters = 25000000ULL;
            mem_passes = 2;
        } else if (!strcmp(argv[i], "-h") || !strcmp(argv[i], "--help")) {
            printf("usage: %s [-t threads] [-d io_dir] [-m mem_mb] [-f io_mb] [-r rand4k_ops] [-q]\n", argv[0]);
            return 0;
        }
    }
    if (threads < 1) threads = 1;

    printf("darwin-bench: hw.ncpu=%d hw.memsize=%.2f GiB hw.pagesize=%llu dir=%s\n",
           ncpu, (double)memsize / (1024.0 * 1024.0 * 1024.0), (unsigned long long)pagesize, dir);
    bench_cpu(threads, int_iters, fp_iters);
    bench_mem(threads, mem_mb, mem_passes);
    bench_io(dir, io_mb, rand_ops);
    return 0;
}
