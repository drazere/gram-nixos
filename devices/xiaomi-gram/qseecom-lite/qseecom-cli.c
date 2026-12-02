// SPDX-License-Identifier: GPL-2.0
/*
 * qseecom-cli: bring-up front end for /dev/qseecom-lite.
 *
 *   qseecom-cli version
 *   qseecom-cli lookup NAME
 *   qseecom-cli load NAME [lib]
 *   qseecom-cli unload APP_ID
 *   qseecom-cli send APP_ID REQ_HEX RSP_LEN
 *   qseecom-cli sendmod APP_ID REQ_HEX RSP_LEN SHM_HEX SHM_LEN PATCH_OFF [wl]
 */
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "qseecom_lite_uapi.h"

#define DEV "/dev/qseecom-lite"

static void print_res(const __u64 res[3])
{
	printf("result=%llu (0x%llx) resp_type=0x%llx data=%llu (0x%llx)\n",
	       (unsigned long long)res[0], (unsigned long long)res[0],
	       (unsigned long long)res[1], (unsigned long long)res[2],
	       (unsigned long long)res[2]);
}

static int do_ioctl(int fd, unsigned long cmd, void *arg, const char *what)
{
	int ret = ioctl(fd, cmd, arg);

	if (ret < 0)
		fprintf(stderr, "%s: ioctl: %s\n", what, strerror(errno));
	return ret;
}

static void copy_name(char *dst, const char *src)
{
	if (strlen(src) >= QL_NAME_LEN) {
		fprintf(stderr, "name too long\n");
		exit(2);
	}
	strcpy(dst, src);
}

static int hexval(int c)
{
	if (c >= '0' && c <= '9')
		return c - '0';
	if (c >= 'a' && c <= 'f')
		return c - 'a' + 10;
	if (c >= 'A' && c <= 'F')
		return c - 'A' + 10;
	return -1;
}

static int parse_hex(const char *hex, unsigned char *out, size_t max)
{
	size_t n = strlen(hex) / 2, i;

	if (strlen(hex) % 2 || n > max)
		return -1;
	for (i = 0; i < n; i++) {
		int hi = hexval(hex[2 * i]), lo = hexval(hex[2 * i + 1]);

		if (hi < 0 || lo < 0)
			return -1;
		out[i] = hi << 4 | lo;
	}
	return n;
}

static void hexdump(const unsigned char *p, size_t len)
{
	size_t i, j;

	for (i = 0; i < len; i += 16) {
		printf("%04zx: ", i);
		for (j = i; j < i + 16; j++)
			j < len ? printf("%02x ", p[j]) : printf("   ");
		for (j = i; j < i + 16 && j < len; j++)
			putchar(p[j] >= 0x20 && p[j] < 0x7f ? p[j] : '.');
		putchar('\n');
	}
}

static void usage(void)
{
	fprintf(stderr,
		"usage: qseecom-cli version [FEATURE_ID]\n"
		"       qseecom-cli lookup NAME\n"
		"       qseecom-cli load NAME [lib]\n"
		"       qseecom-cli unload APP_ID\n"
		"       qseecom-cli send APP_ID REQ_HEX RSP_LEN\n"
		"       qseecom-cli sendmod APP_ID REQ_HEX RSP_LEN SHM_HEX SHM_LEN PATCH_OFF [wl]\n"
		"         (shared buffer = SHM_HEX zero-padded to SHM_LEN; its phys addr is\n"
		"          written at PATCH_OFF in the request; wl = whitelist call)\n");
	exit(2);
}

int main(int argc, char **argv)
{
	int fd;

	if (argc < 2)
		usage();
	fd = open(DEV, O_RDWR);
	if (fd < 0) {
		perror(DEV);
		return 1;
	}

	if (!strcmp(argv[1], "version") && argc <= 3) {
		struct ql_version v = { 0 };

		if (argc == 3)
			v.feature = strtoul(argv[2], NULL, 0);

		if (do_ioctl(fd, QL_IOC_VERSION, &v, "version"))
			return 1;
		printf("feature %u version 0x%x\n", v.feature ? v.feature : 10, v.version);
		print_res(v.res);
	} else if (!strcmp(argv[1], "lookup") && argc == 3) {
		struct ql_lookup l = { 0 };

		copy_name(l.name, argv[2]);
		if (do_ioctl(fd, QL_IOC_LOOKUP, &l, "lookup"))
			return 1;
		printf("%s: ret=%d app_id=%u\n", l.name, l.ret, l.app_id);
		return l.ret ? 1 : 0;
	} else if (!strcmp(argv[1], "load") && (argc == 3 || argc == 4)) {
		struct ql_load l = { 0 };

		copy_name(l.name, argv[2]);
		l.is_lib = argc == 4 && !strcmp(argv[3], "lib");
		if (do_ioctl(fd, QL_IOC_LOAD, &l, "load"))
			return 1;
		printf("%s (%s): mdt %u bytes, image %u bytes, app_id=%u\n",
		       l.name, l.is_lib ? "lib" : "app", l.mdt_len, l.img_len, l.app_id);
		print_res(l.res);
		return l.res[0] ? 1 : 0;
	} else if (!strcmp(argv[1], "unload") && argc == 3) {
		struct ql_unload u = { 0 };

		u.app_id = strtoul(argv[2], NULL, 0);
		if (do_ioctl(fd, QL_IOC_UNLOAD, &u, "unload"))
			return 1;
		print_res(u.res);
		return u.res[0] ? 1 : 0;
	} else if (!strcmp(argv[1], "send") && argc == 5) {
		struct ql_send s = { 0 };
		const char *hex = argv[3];
		size_t n = strlen(hex) / 2, i;
		unsigned char *req, *rsp;

		if (strlen(hex) % 2 || !n) {
			fprintf(stderr, "REQ_HEX must be a non-empty even-length hex string\n");
			return 2;
		}
		req = calloc(1, n);
		s.rsp_len = strtoul(argv[4], NULL, 0);
		rsp = calloc(1, s.rsp_len ? s.rsp_len : 1);
		if (!req || !rsp)
			return 1;
		for (i = 0; i < n; i++) {
			int hi = hexval(hex[2 * i]), lo = hexval(hex[2 * i + 1]);

			if (hi < 0 || lo < 0) {
				fprintf(stderr, "bad hex\n");
				return 2;
			}
			req[i] = hi << 4 | lo;
		}
		s.app_id = strtoul(argv[2], NULL, 0);
		s.req_len = n;
		s.req_ptr = (unsigned long)req;
		s.rsp_ptr = (unsigned long)rsp;
		if (do_ioctl(fd, QL_IOC_SEND, &s, "send"))
			return 1;
		print_res(s.res);
		for (i = 0; i < s.rsp_len; i++)
			printf("%02x%s", rsp[i], (i % 16 == 15 || i + 1 == s.rsp_len) ? "\n" : " ");
		return s.res[0] ? 1 : 0;
	} else if (!strcmp(argv[1], "sendmod") && (argc == 8 || argc == 9)) {
		struct ql_send_mod s = { 0 };
		unsigned char *req, *rsp, *shm;
		int n;

		s.app_id = strtoul(argv[2], NULL, 0);
		s.rsp_len = strtoul(argv[4], NULL, 0);
		s.shm_len = strtoul(argv[6], NULL, 0);
		s.patch_off = strtoul(argv[7], NULL, 0);
		s.whitelist = argc == 9 && !strcmp(argv[8], "wl");
		req = calloc(1, 65536);
		rsp = calloc(1, s.rsp_len + 1);
		shm = calloc(1, s.shm_len + 1);
		if (!req || !rsp || !shm)
			return 1;
		n = parse_hex(argv[3], req, 65536);
		if (n <= 0 || parse_hex(argv[5], shm, s.shm_len) < 0) {
			fprintf(stderr, "bad hex\n");
			return 2;
		}
		s.req_len = n;
		s.req_ptr = (unsigned long)req;
		s.rsp_ptr = (unsigned long)rsp;
		s.shm_ptr = (unsigned long)shm;
		if (do_ioctl(fd, QL_IOC_SEND_MOD, &s, "sendmod"))
			return 1;
		print_res(s.res);
		printf("response:\n");
		hexdump(rsp, s.rsp_len);
		printf("shared buffer:\n");
		hexdump(shm, s.shm_len);
		return s.res[0] ? 1 : 0;
	} else {
		usage();
	}
	return 0;
}
