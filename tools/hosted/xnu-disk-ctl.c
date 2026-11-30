/* SPDX-License-Identifier: GPL-2.0-only */
#define _XOPEN_SOURCE 700

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <limits.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "../../xnu-ko/xnu_disk_ctl.h"

static void usage(FILE *out)
{
	fprintf(out,
		"Usage:\n"
		"  xnu-disk-ctl attach <path> [--slot N] [--ro] [--label NAME] [--dev PATH]\n"
		"  xnu-disk-ctl detach <slot> [--force] [--timeout-ms MS] [--dev PATH]\n"
		"  xnu-disk-ctl list [--json] [--dev PATH]\n");
}

static const char *default_dev_path(void)
{
	const char *env = getenv("XNU_DISK_CTL_DEV");
	if (env && env[0] != '\0')
		return env;
	return XNU_DISK_CTL_DEV;
}

static int parse_u32(const char *s, uint32_t *out)
{
	char *end = NULL;
	unsigned long val;

	if (!s || s[0] == '\0' || s[0] == '-')
		return -1;
	errno = 0;
	val = strtoul(s, &end, 10);
	if (errno != 0 || !end || *end != '\0' || val > UINT32_MAX)
		return -1;
	*out = (uint32_t)val;
	return 0;
}

static void format_flags(uint32_t flags, char *buf, size_t len)
{
	int pos = 0;

	if (len == 0)
		return;
	if (flags & XNU_DISK_F_PRESENT)
		pos += snprintf(buf + pos, len - (size_t)pos, "%sP", pos ? "," : "");
	pos += snprintf(buf + pos, len - (size_t)pos, "%s%s",
			pos ? "," : "", (flags & XNU_DISK_F_READONLY) ? "RO" : "RW");
	if (flags & XNU_DISK_F_REMOVABLE)
		pos += snprintf(buf + pos, len - (size_t)pos, "%sREM", pos ? "," : "");
	if (flags & XNU_DISK_F_EJECT_REQ)
		pos += snprintf(buf + pos, len - (size_t)pos, "%sEJ", pos ? "," : "");
	if (flags & XNU_DISK_F_DIO)
		snprintf(buf + pos, len - (size_t)pos, "%sDIO", pos ? "," : "");
}

static void json_print_str(const char *s, size_t maxlen)
{
	size_t i;

	putchar('"');
	for (i = 0; i < maxlen && s[i] != '\0'; i++) {
		unsigned char c = (unsigned char)s[i];
		switch (c) {
		case '"':
			fputs("\\\"", stdout);
			break;
		case '\\':
			fputs("\\\\", stdout);
			break;
		case '\b':
			fputs("\\b", stdout);
			break;
		case '\f':
			fputs("\\f", stdout);
			break;
		case '\n':
			fputs("\\n", stdout);
			break;
		case '\r':
			fputs("\\r", stdout);
			break;
		case '\t':
			fputs("\\t", stdout);
			break;
		default:
			if (c < 0x20)
				printf("\\u%04x", c);
			else
				putchar(c);
			break;
		}
	}
	putchar('"');
}

static int cmd_attach(int argc, char **argv)
{
	struct xnu_disk_attach_req req;
	const char *dev = default_dev_path();
	const char *raw_path = NULL;
	const char *label = NULL;
	char resolved[4096];
	const char *use_path;
	size_t plen;
	int fd, i;

	memset(&req, 0, sizeof(req));
	req.slot = 0;

	for (i = 0; i < argc; i++) {
		if (strcmp(argv[i], "--slot") == 0) {
			if (i + 1 >= argc || parse_u32(argv[++i], &req.slot) != 0 ||
			    req.slot < 1U || req.slot > XNU_DISK_MAX_SLOTS) {
				fprintf(stderr, "xnu-disk-ctl: invalid --slot (expected 1..%u)\n",
					XNU_DISK_MAX_SLOTS);
				return 2;
			}
		} else if (strcmp(argv[i], "--ro") == 0) {
			req.flags |= XNU_DISK_F_READONLY;
		} else if (strcmp(argv[i], "--label") == 0) {
			if (i + 1 >= argc) {
				fprintf(stderr, "xnu-disk-ctl: --label requires an argument\n");
				return 2;
			}
			label = argv[++i];
		} else if (strcmp(argv[i], "--dev") == 0) {
			if (i + 1 >= argc) {
				fprintf(stderr, "xnu-disk-ctl: --dev requires an argument\n");
				return 2;
			}
			dev = argv[++i];
		} else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
			usage(stdout);
			return 0;
		} else if (argv[i][0] == '-') {
			fprintf(stderr, "xnu-disk-ctl: unknown option: %s\n", argv[i]);
			return 2;
		} else if (!raw_path) {
			raw_path = argv[i];
		} else {
			fprintf(stderr, "xnu-disk-ctl: unexpected argument: %s\n", argv[i]);
			return 2;
		}
	}

	if (!raw_path) {
		fprintf(stderr, "xnu-disk-ctl: attach requires <path>\n");
		return 2;
	}

	if (realpath(raw_path, resolved) != NULL)
		use_path = resolved;
	else
		use_path = raw_path;

	plen = strlen(use_path);
	if (plen == 0 || plen >= XNU_DISK_PATH_MAX) {
		fprintf(stderr, "xnu-disk-ctl: path length %zu exceeds max %u\n",
			plen, XNU_DISK_PATH_MAX - 1U);
		return 1;
	}
	memcpy(req.path, use_path, plen + 1);

	if (label) {
		size_t llen = strlen(label);
		if (llen >= XNU_DISK_LABEL_MAX) {
			fprintf(stderr, "xnu-disk-ctl: label length %zu exceeds max %u\n",
				llen, XNU_DISK_LABEL_MAX - 1U);
			return 1;
		}
		memcpy(req.label, label, llen + 1);
	}

	fd = open(dev, O_RDWR);
	if (fd < 0) {
		fprintf(stderr, "xnu-disk-ctl: open(%s): %s\n", dev, strerror(errno));
		return 1;
	}
	if (ioctl(fd, XNU_DISK_CTL_ATTACH, &req) < 0) {
		fprintf(stderr, "xnu-disk-ctl: attach(%s) failed: %s\n",
			req.path, strerror(errno));
		close(fd);
		return 1;
	}
	close(fd);

	req.label[XNU_DISK_LABEL_MAX - 1U] = '\0';
	req.path[XNU_DISK_PATH_MAX - 1U] = '\0';
	printf("attached slot=%u gen=%u size=%" PRIu64 " flags=0x%x label=%s path=%s\n",
	       req.slot, req.gen, (uint64_t)req.size, req.flags, req.label, req.path);
	return 0;
}

static int cmd_detach(int argc, char **argv)
{
	struct xnu_disk_detach_req req;
	const char *dev = default_dev_path();
	int have_slot = 0;
	int fd, i;

	memset(&req, 0, sizeof(req));
	req.timeout_ms = 5000U;

	for (i = 0; i < argc; i++) {
		if (strcmp(argv[i], "--force") == 0) {
			req.force = 1U;
		} else if (strcmp(argv[i], "--timeout-ms") == 0) {
			if (i + 1 >= argc || parse_u32(argv[++i], &req.timeout_ms) != 0) {
				fprintf(stderr, "xnu-disk-ctl: invalid --timeout-ms\n");
				return 2;
			}
		} else if (strcmp(argv[i], "--dev") == 0) {
			if (i + 1 >= argc) {
				fprintf(stderr, "xnu-disk-ctl: --dev requires an argument\n");
				return 2;
			}
			dev = argv[++i];
		} else if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
			usage(stdout);
			return 0;
		} else if (argv[i][0] == '-') {
			fprintf(stderr, "xnu-disk-ctl: unknown option: %s\n", argv[i]);
			return 2;
		} else if (!have_slot) {
			if (parse_u32(argv[i], &req.slot) != 0 ||
			    req.slot < 1U || req.slot > XNU_DISK_MAX_SLOTS) {
				fprintf(stderr, "xnu-disk-ctl: invalid slot (expected 1..%u)\n",
					XNU_DISK_MAX_SLOTS);
				return 2;
			}
			have_slot = 1;
		} else {
			fprintf(stderr, "xnu-disk-ctl: unexpected argument: %s\n", argv[i]);
			return 2;
		}
	}

	if (!have_slot) {
		fprintf(stderr, "xnu-disk-ctl: detach requires <slot>\n");
		return 2;
	}

	fd = open(dev, O_RDWR);
	if (fd < 0) {
		fprintf(stderr, "xnu-disk-ctl: open(%s): %s\n", dev, strerror(errno));
		return 1;
	}
	if (ioctl(fd, XNU_DISK_CTL_DETACH, &req) < 0) {
		fprintf(stderr, "xnu-disk-ctl: detach(slot=%u) failed: %s\n",
			req.slot, strerror(errno));
		close(fd);
		return 1;
	}
	close(fd);

	printf("detached slot=%u force=%u timeout_ms=%u\n",
	       req.slot, req.force, req.timeout_ms);
	return 0;
}

static int cmd_list(int argc, char **argv)
{
	struct xnu_disk_list_req req;
	const char *dev = default_dev_path();
	int json = 0;
	uint32_t i, count;
	int fd, argi;

	for (argi = 0; argi < argc; argi++) {
		if (strcmp(argv[argi], "--json") == 0) {
			json = 1;
		} else if (strcmp(argv[argi], "--dev") == 0) {
			if (argi + 1 >= argc) {
				fprintf(stderr, "xnu-disk-ctl: --dev requires an argument\n");
				return 2;
			}
			dev = argv[++argi];
		} else if (strcmp(argv[argi], "-h") == 0 || strcmp(argv[argi], "--help") == 0) {
			usage(stdout);
			return 0;
		} else {
			fprintf(stderr, "xnu-disk-ctl: unknown argument: %s\n", argv[argi]);
			return 2;
		}
	}

	memset(&req, 0, sizeof(req));
	fd = open(dev, O_RDONLY);
	if (fd < 0) {
		fprintf(stderr, "xnu-disk-ctl: open(%s): %s\n", dev, strerror(errno));
		return 1;
	}
	if (ioctl(fd, XNU_DISK_CTL_LIST, &req) < 0) {
		fprintf(stderr, "xnu-disk-ctl: list failed: %s\n", strerror(errno));
		close(fd);
		return 1;
	}
	close(fd);

	count = req.count;
	if (count > XNU_DISK_MAX_SLOTS)
		count = XNU_DISK_MAX_SLOTS;

	if (json) {
		printf("{\"count\":%u,\"slots\":[", count);
		for (i = 0; i < count; i++) {
			const struct xnu_disk_slot_stat *st = &req.slots[i];
			if (i > 0)
				putchar(',');
			printf("{\"slot\":%u,\"gen\":%u,\"flags\":%u,"
			       "\"present\":%s,\"readonly\":%s,\"removable\":%s,"
			       "\"eject_req\":%s,\"dio\":%s,\"in_flight\":%u,"
			       "\"size\":%" PRIu64 ",\"rw_bytes\":%" PRIu64 ","
			       "\"sg_hits\":%" PRIu64 ",\"discard_hits\":%" PRIu64 ","
			       "\"discard_bytes\":%" PRIu64 ",\"sync_hits\":%" PRIu64 ","
			       "\"label\":",
			       st->slot, st->gen, st->flags,
			       (st->flags & XNU_DISK_F_PRESENT) ? "true" : "false",
			       (st->flags & XNU_DISK_F_READONLY) ? "true" : "false",
			       (st->flags & XNU_DISK_F_REMOVABLE) ? "true" : "false",
			       (st->flags & XNU_DISK_F_EJECT_REQ) ? "true" : "false",
			       (st->flags & XNU_DISK_F_DIO) ? "true" : "false",
			       st->in_flight, (uint64_t)st->size,
			       (uint64_t)st->rw_bytes, (uint64_t)st->sg_hits,
			       (uint64_t)st->discard_hits, (uint64_t)st->discard_bytes,
			       (uint64_t)st->sync_hits);
			json_print_str(st->label, XNU_DISK_LABEL_MAX);
			fputs(",\"path\":", stdout);
			json_print_str(st->path, XNU_DISK_PATH_MAX);
			putchar('}');
		}
		puts("]}");
		return 0;
	}

	if (count == 0) {
		puts("(no hot-plug disk slots active)");
		return 0;
	}

	printf("%-4s %-4s %-14s %-8s %-14s %-14s %-8s %-12s %-9s %-16s %s\n",
	       "SLOT", "GEN", "FLAGS", "INFLIGHT", "SIZE", "RW_BYTES",
	       "SG_HITS", "DISCARD_HITS", "SYNC_HITS", "LABEL", "PATH");
	for (i = 0; i < count; i++) {
		const struct xnu_disk_slot_stat *st = &req.slots[i];
		char fbuf[32];
		char lbuf[XNU_DISK_LABEL_MAX];
		char pbuf[XNU_DISK_PATH_MAX];

		format_flags(st->flags, fbuf, sizeof(fbuf));
		snprintf(lbuf, sizeof(lbuf), "%.*s", (int)(XNU_DISK_LABEL_MAX - 1U), st->label);
		snprintf(pbuf, sizeof(pbuf), "%.*s", (int)(XNU_DISK_PATH_MAX - 1U), st->path);

		printf("%-4u %-4u %-14s %-8u %-14" PRIu64 " %-14" PRIu64 " %-8" PRIu64 " %-12" PRIu64 " %-9" PRIu64 " %-16s %s\n",
		       st->slot, st->gen, fbuf, st->in_flight,
		       (uint64_t)st->size, (uint64_t)st->rw_bytes,
		       (uint64_t)st->sg_hits, (uint64_t)st->discard_hits,
		       (uint64_t)st->sync_hits, lbuf[0] ? lbuf : "-", pbuf[0] ? pbuf : "-");
	}
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 2) {
		usage(stderr);
		return 2;
	}
	if (strcmp(argv[1], "attach") == 0)
		return cmd_attach(argc - 2, argv + 2);
	if (strcmp(argv[1], "detach") == 0)
		return cmd_detach(argc - 2, argv + 2);
	if (strcmp(argv[1], "list") == 0)
		return cmd_list(argc - 2, argv + 2);
	if (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0) {
		usage(stdout);
		return 0;
	}
	fprintf(stderr, "xnu-disk-ctl: unknown subcommand: %s\n", argv[1]);
	usage(stderr);
	return 2;
}
