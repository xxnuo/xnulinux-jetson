#include <assert.h>
#include <stdint.h>
#include <stddef.h>
#include "linux64_abi.h"
#define L64_ENOSYS 38
static uint64_t table[4];
static struct linux64_sparse_hdr header;
static struct linux64_sparse_hdr *linux64_sparse_hdr = &header;
static unsigned int linux64_sparse_mem = 1;
static int calls, polls, fail, retries, legacy;
static void linux64_spin_relax(void) { polls++; }
static void linux64_call2(enum linux64_call call, unsigned long pa, unsigned long arg)
{
    calls++;
    if (call == LINUX64_CALL_MEM_POPULATE) {
        legacy++;
        *(int64_t *)arg = fail;
        return;
    }
    assert(call == LINUX64_CALL_MEM_POPULATE_POLL);
    struct linux64_mem_populate_req *q = (void *)arg;
    if (!q->deadline) q->deadline = 42;
    assert(q->deadline == 42);
    q->result = retries-- > 0 ? -11 : fail;
    if (!q->result) table[(pa - header.xpa_base) >> LINUX64_SPARSE_SHIFT] = 0x80000000;
}
#include "guest-functions.inc"
int main(void)
{
    header.xpa_base = 1ULL << 40;
    header.total_size = sizeof(table) / sizeof(table[0]) * LINUX64_SPARSE_CHUNK_SIZE;
    header.xpa_to_hpa_va = (uintptr_t)table;
    header.physmap_main_va = 0xfffffff000000000ULL;
    header.physmap_main_pa = header.xpa_base;
    header.physmap_main_len = header.total_size;
    header.flags = LINUX64_SPARSE_FLAG_ACTIVE | LINUX64_SPARSE_FLAG_POPULATE_POLL;
    retries = 3;
    assert(linux64_mem_populate(header.xpa_base) == 0);
    assert(calls == 4 && polls == 3 && legacy == 0);
    calls = 0;
    assert(linux64_disk_populate_range(header.xpa_base, 32) == 0 && calls == 0);
    assert(linux64_disk_populate_range(header.xpa_base + LINUX64_SPARSE_CHUNK_SIZE - 8, 16) == 0);
    assert(calls == 1 && table[1]);
    calls = 0;
    assert(linux64_disk_populate_range(header.xpa_base - 1, 1) == -22);
    assert(linux64_disk_populate_range(header.xpa_base, UINT64_MAX) == -22);
    assert(calls == 0);
    struct linux64_sg_ent ents[] = {{header.xpa_base + 2 * LINUX64_SPARSE_CHUNK_SIZE, 4096}, {header.xpa_base + 3 * LINUX64_SPARSE_CHUNK_SIZE, 4096}};
    fail = -12;
    assert(linux64_disk_populate_sg(ents, 2, 8192) == -12 && !table[2]);
    fail = 0;
    assert(linux64_disk_populate_sg(ents, 2, 4096) == 0 && table[2] && !table[3]);
    assert(linux64_disk_populate_sg(ents, 1, 8192) == -22);
    assert(linux64_disk_populate_sg(NULL, 1, 4096) == -38);
    calls = 0;
    assert(linux64_disk_populate_buffer((void *)0x1234, 4096) == 0 && calls == 0);
    assert(linux64_disk_populate_buffer((void *)(header.physmap_main_va + 3 * LINUX64_SPARSE_CHUNK_SIZE), 4096) == 0 && table[3]);
    assert(linux64_disk_populate_buffer((void *)(header.physmap_main_va + header.total_size - 1), 2) == -22);
    header.flags = LINUX64_SPARSE_FLAG_ACTIVE;
    assert(linux64_mem_populate(header.xpa_base) == 0 && legacy == 1);
    linux64_sparse_mem = 0;
    calls = 0;
    assert(linux64_disk_populate_sg(NULL, 0, 0) == 0 && calls == 0);
    return 0;
}
