// SPDX-License-Identifier: GPL-2.0
/*
 * fpc-tool: native client for the FPC fingerprint TrustZone app (fpctzapp)
 * on the POCO M2 Pro, over /dev/qseecom-lite. Replaces the Android HAL's
 * fpc_tee_* layer (protocol from the decompiled fingerprint.fpc.default.so,
 * see docs/fingerprint.md).
 *
 *   fpc-tool info                 sensor OTP / build info
 *   fpc-tool enrol  [DB]          enrol one finger, save the template DB
 *   fpc-tool identify [DB]        wait for a finger, match against DB
 *   fpc-tool list   [DB]          finger ids in DB
 *
 * DB defaults to /var/lib/fpc/templates.db (TA-encrypted blob).
 * The app id is cached in /run/fpc-tool.app (TA stays loaded until reboot).
 *
 * TA framing: every command lives in a shared buffer starting with
 * {u32 group, u32 cmd, ...}; the 0x40-byte request carries the buffer's
 * size and (patched in by the kernel) physical address. rsp[0] is the
 * status: < 0 error (bits 20-25 = FPC_ERROR code), >= 0 FPC_STATUS.
 */
#include <errno.h>
#include <fcntl.h>
#include <linux/gpio.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#include "qseecom_lite_uapi.h"

#define DEV		"/dev/qseecom-lite"
#define APP_CACHE	"/run/fpc-tool.app"
#define DEF_DB		"/var/lib/fpc/templates.db"
#define GPIOCHIP	"/dev/gpiochip2"
#define GPIO_IRQ	90
#define GPIO_RST	91
#define SHM_SMALL	0x70
#define DB_CHUNK	0xfff90

/* Groups / commands (first two words of the shared buffer). */
enum { G_AUTH = 3, G_DB = 4, G_SENSOR = 10, G_BIO = 11 };
enum { S_INIT = 0, S_CHECK_LOST = 1, S_ARM_LOST = 2, S_ARM_DOWN = 3,
       S_CAPTURE = 4, S_SLEEP = 5, S_OTP = 6 };
enum { B_INIT = 0, B_BEGIN_ENROL = 1, B_ENROL = 2, B_END_ENROL = 3,
       B_IDENTIFY = 4, B_UPDATE_TEMPLATE = 5, B_EMPTY_DB = 7, B_SET_GID = 10, B_DB_ID = 11, B_LOAD_INSTANCE = 0x13 };
enum { A_CHALLENGE = 2, A_AUTHORIZE = 3, A_TOKEN_VALIDATION = 6 };
enum { D_SIZE = 6, D_OPEN = 0xe, D_CLOSE = 0xf, D_READ = 0x10, D_WRITE = 0x11 };

/* FPC_STATUS (>= 0) */
enum { ST_FINGER_LOST = 3, ST_BAD_QUALITY = 4, ST_ALREADY_ENROLLED = 5,
       ST_ENROLL_PROGRESS = 6, ST_LOW_COVERAGE = 7, ST_TOO_SIMILAR = 8,
       ST_LOW_QUALITY = 9, ST_LOW_MOBILITY = 10 };

static int qfd = -1, gfd_irq = -1, gfd_rst = -1;
static uint32_t app_id;
static int verbose;

static const char *const err_names[] = {
	"ALREADY_ENROLLED", "TOO_MANY_FAILED_ATTEMPTS", "SENSOR_FINGER_NOT_STABLE",
	"SENSOR_LOW_QUALITY", "SENSOR_LOW_COVERAGE", "MINIMUM_NOT_REACHED",
	"MAXIMUM_REACHED", "STORAGE", "CRC", "TEMPLATE_CORRUPTED", "DEAD_PIXELS",
	"PN", "STATE", "OTP", "NOT_SUPPORTED", "SPI", "SENSOR", "TIMEDOUT",
	"TEST_FAILED", "PARAMETER", "MEMORY", "UNKNOWN", "CANCELLED", "IO", "PAL",
	"?", "?", "?", "NOT_FOUND",
};
static const char *const st_names[] = {
	"OK", "WAIT_TIME", "FINGER_PRESENT", "FINGER_LOST", "BAD_QUALITY",
	"FINGER_ALREADY_ENROLLED", "ENROLL_PROGRESS", "ENROLL_LOW_COVERAGE",
	"ENROLL_TOO_SIMILAR", "ENROLL_LOW_QUALITY", "ENROLL_LOW_MOBILITY",
};

/* Normalise a TA status like the HAL's fpc_error_str. */
static int fpc_code(int32_t s)
{
	uint32_t u = s, mod = u >> 26 & 0x1f;

	if (mod && mod != 0x1f)
		return s > 0 ? (int)(u >> 20 & 0x3f) : -(int)(u >> 20 & 0x3f);
	return s;
}

static const char *fpc_str(int32_t s)
{
	int c = fpc_code(s);

	if (c < 0 && c >= -29)
		return err_names[c + 29];
	if (c >= 0 && c <= 10)
		return st_names[c];
	return "?";
}

static void die(const char *msg)
{
	fprintf(stderr, "fpc-tool: %s\n", msg);
	exit(1);
}

/*
 * One TA call. shm (len bytes, in/out) holds the command. Returns the TA
 * status (rsp[0]); exits on transport errors.
 */
static int32_t ta_call(void *shm, uint32_t len)
{
	unsigned char req[0x40] = { 0 }, rsp[0x40] = { 0 };
	struct ql_send_mod s = { 0 };
	uint32_t pg = (len + 0xfff) & ~0xfffu;
	int32_t st;

	memcpy(req, &pg, 4);
	s.app_id = app_id;
	s.req_len = sizeof(req);
	s.rsp_len = sizeof(rsp);
	s.shm_len = len;
	s.patch_off = 4;
	s.whitelist = 1;
	s.req_ptr = (uintptr_t)req;
	s.rsp_ptr = (uintptr_t)rsp;
	s.shm_ptr = (uintptr_t)shm;
	if (ioctl(qfd, QL_IOC_SEND_MOD, &s) < 0) {
		perror("fpc-tool: send");
		exit(1);
	}
	if (s.res[0])
		die("TZ rejected the command (app unloaded?)");
	memcpy(&st, rsp, 4);
	if (verbose) {
		uint32_t *w = shm;
		fprintf(stderr, "  ta {%u,%u} -> %d %s\n", w[0], w[1], st, fpc_str(st));
	}
	return st;
}

/* Small command: shm = {group, cmd, a8 @8}; out: words from @8 on. */
static uint32_t small[SHM_SMALL / 4];

static int32_t cmd(uint32_t group, uint32_t c, uint32_t a8)
{
	memset(small, 0, sizeof(small));
	small[0] = group;
	small[1] = c;
	small[2] = a8;
	return ta_call(small, sizeof(small));
}

/* ---- TA loading ---- */

static int ta_alive(void)
{
	/* get_build_info-sized no-op: sensor OTP read is harmless. */
	struct ql_send_mod s = { 0 };
	unsigned char req[0x40] = { 0 }, rsp[0x40] = { 0 };
	uint32_t shm[SHM_SMALL / 4] = { G_SENSOR, S_OTP }, pg = 0x1000;

	memcpy(req, &pg, 4);
	s.app_id = app_id; s.req_len = 0x40; s.rsp_len = 0x40;
	s.shm_len = sizeof(shm); s.patch_off = 4; s.whitelist = 1;
	s.req_ptr = (uintptr_t)req; s.rsp_ptr = (uintptr_t)rsp;
	s.shm_ptr = (uintptr_t)shm;
	return ioctl(qfd, QL_IOC_SEND_MOD, &s) == 0 && s.res[0] == 0;
}

static void ta_open(void)
{
	struct ql_load l = { 0 };
	FILE *f;

	qfd = open(DEV, O_RDWR);
	if (qfd < 0 && system("modprobe qseecom_lite") == 0)
		qfd = open(DEV, O_RDWR);
	if (qfd < 0)
		die("cannot open " DEV);

	f = fopen(APP_CACHE, "r");
	if (f) {
		if (fscanf(f, "%u", &app_id) != 1)
			app_id = 0;
		fclose(f);
		/* Fresh TA each run: it has room for only a few bio contexts and
		 * fpc_tee_bio_release sends nothing (the HAL inits once). */
		if (app_id && ta_alive()) {
			struct ql_unload u = { .app_id = app_id };

			ioctl(qfd, QL_IOC_UNLOAD, &u);
		}
	}
	strcpy(l.name, "cmnlib");
	l.is_lib = 1;
	ioctl(qfd, QL_IOC_LOAD, &l);	/* fails harmlessly if already loaded */
	memset(&l, 0, sizeof(l));
	strcpy(l.name, "fpctzapp");
	if (ioctl(qfd, QL_IOC_LOAD, &l) < 0 || l.res[0] || !l.app_id)
		die("loading fpctzapp failed");
	app_id = l.app_id;
	f = fopen(APP_CACHE, "w");
	if (f) {
		fprintf(f, "%u\n", app_id);
		fclose(f);
	}
}

/* ---- GPIO (chardev v2) ---- */

static int gpio_req(unsigned int line, uint64_t flags, int val, const char *name)
{
	struct gpio_v2_line_request r = { 0 };
	int fd = open(GPIOCHIP, O_RDWR);

	if (fd < 0)
		die("cannot open " GPIOCHIP);
	r.offsets[0] = line;
	r.num_lines = 1;
	r.config.flags = flags;
	if (flags & GPIO_V2_LINE_FLAG_OUTPUT) {
		r.config.num_attrs = 1;
		r.config.attrs[0].attr.id = GPIO_V2_LINE_ATTR_ID_OUTPUT_VALUES;
		r.config.attrs[0].attr.values = val;
		r.config.attrs[0].mask = 1;
	}
	strncpy(r.consumer, name, sizeof(r.consumer) - 1);
	if (ioctl(fd, GPIO_V2_GET_LINE_IOCTL, &r) < 0) {
		fprintf(stderr, "fpc-tool: GPIO %u: %s%s\n", line, strerror(errno),
			errno == EBUSY ? " (stop gpioset/gpiomon holding it)" : "");
		exit(1);
	}
	close(fd);
	return r.fd;
}

static void gpio_set(int fd, int v)
{
	struct gpio_v2_line_values lv = { .bits = v, .mask = 1 };

	ioctl(fd, GPIO_V2_LINE_SET_VALUES_IOCTL, &lv);
}

static int irq_level(void)
{
	struct gpio_v2_line_values lv = { .mask = 1 };

	if (ioctl(gfd_irq, GPIO_V2_LINE_GET_VALUES_IOCTL, &lv) < 0)
		return 0;
	return lv.bits & 1;
}

static void irq_drain(void)
{
	struct gpio_v2_line_event ev;
	struct pollfd p = { .fd = gfd_irq, .events = POLLIN };

	while (poll(&p, 1, 0) > 0 && read(gfd_irq, &ev, sizeof(ev)) > 0)
		;
}

/* Set by a daemon: readable = abort the current wait (see fpc-fprintd). */
static int fpc_cancel_fd = -1;

/*
 * Wait until the IRQ line is high (level or rising edge).
 * 1 = high, 0 = timeout, -1 = cancelled.
 */
static int irq_wait(int timeout_ms)
{
	struct pollfd p[2] = { { .fd = gfd_irq, .events = POLLIN },
			       { .fd = fpc_cancel_fd, .events = POLLIN } };
	struct gpio_v2_line_event ev;

	if (irq_level())
		return 1;
	if (poll(p, fpc_cancel_fd >= 0 ? 2 : 1, timeout_ms) <= 0)
		return irq_level();
	if (p[1].revents & POLLIN)
		return -1;
	if (read(gfd_irq, &ev, sizeof(ev)) < 0)
		return irq_level();
	return 1;
}

static void sensor_open(void)
{
	int32_t st;

	gfd_rst = gpio_req(GPIO_RST, GPIO_V2_LINE_FLAG_OUTPUT, 0, "fpc-reset");
	usleep(5000);
	gpio_set(gfd_rst, 1);		/* release reset */
	usleep(10000);
	gfd_irq = gpio_req(GPIO_IRQ, GPIO_V2_LINE_FLAG_INPUT |
			   GPIO_V2_LINE_FLAG_EDGE_RISING, 0, "fpc-irq");
	st = cmd(G_SENSOR, S_INIT, 0);
	if (st) {
		fprintf(stderr, "sensor init: %d %s\n", st, fpc_str(st));
		exit(1);
	}
	cmd(G_SENSOR, S_SLEEP, 0);
	st = cmd(G_BIO, B_INIT, 0);
	if (st < 0) {
		fprintf(stderr, "bio init: %d %s\n", st, fpc_str(st));
		exit(1);
	}
}

/* ---- finger handling (fpc_tee_wait_finger_down / _lost, capture) ---- */

static int wait_finger_down(void)
{
	int32_t st = cmd(G_SENSOR, S_ARM_DOWN, 0);

	if (st) {
		fprintf(stderr, "arm finger-down: %d %s\n", st, fpc_str(st));
		return -1;
	}
	irq_drain();
	for (;;) {
		int r = irq_wait(1000);

		if (r < 0)
			return -2;	/* cancelled */
		if (r)
			return 0;
	}
}

static void wait_finger_lost(void)
{
	for (int i = 0; i < 100; i++) {
		if (cmd(G_SENSOR, S_ARM_LOST, 0))
			return;
		irq_drain();
		if (irq_wait(300) < 0)
			return;
		if (cmd(G_SENSOR, S_CHECK_LOST, 0) == 1)
			return;
	}
}

/* Capture one image (finger must be down). 0 = good. */
static int32_t capture(void)
{
	int32_t st;

	memset(small, 0, sizeof(small));
	small[0] = G_SENSOR;
	small[1] = S_CAPTURE;
	small[5] = 1;		/* @0x14: mode, HAL passes 1 for a normal capture */
	st = ta_call(small, sizeof(small));
	return st;
}

/* Wait for a finger and capture, retrying bad images (HAL: up to 4 tries). */
static int32_t touch_and_capture(void)
{
	int32_t st = 0;

	for (int t = 0; t < 4; t++) {
		int w = wait_finger_down();

		if (w)
			return w;
		st = capture();
		if (st != 1)	/* 1: not qualified, retry */
			break;
	}
	return st;
}

static void buzz(void)
{
	int r = system("runuser -u divay -- env DBUS_SESSION_BUS_ADDRESS="
		       "unix:path=/run/user/1000/bus timeout 1 fbcli -E button-pressed"
		       " </dev/null >/dev/null 2>&1 &");
	(void)r;
}

/* ---- template DB (fpc_tee_store/load_template_db_host) ---- */

static int db_load(const char *path)
{
	struct stat sb;
	uint32_t *shm;
	unsigned char *blob;
	size_t left, off = 0;
	int32_t st;
	FILE *f;

	if (stat(path, &sb) < 0 || sb.st_size == 0) {
		st = cmd(G_BIO, B_EMPTY_DB, 0);
		printf("empty template DB (%s)\n", fpc_str(st));
		return st;
	}
	blob = malloc(sb.st_size);
	f = fopen(path, "rb");
	if (!blob || !f || fread(blob, 1, sb.st_size, f) != (size_t)sb.st_size)
		die("reading template DB failed");
	fclose(f);

	memset(small, 0, sizeof(small));
	small[0] = G_DB; small[1] = D_OPEN; small[3] = 1; small[4] = sb.st_size;
	st = ta_call(small, sizeof(small));
	if (st < 0) {
		fprintf(stderr, "db open(write): %d %s\n", st, fpc_str(st));
		free(blob);
		return st;
	}
	left = sb.st_size;
	shm = calloc(1, (left < DB_CHUNK ? left : DB_CHUNK) + 0x70);
	while (left) {
		uint32_t n = left < DB_CHUNK ? left : DB_CHUNK;

		shm[0] = G_DB; shm[1] = D_WRITE; shm[2] = n;
		memcpy((unsigned char *)shm + 0xc, blob + off, n);
		st = ta_call(shm, n + 0x70);
		if (st < 0 || (size_t)st != left - n) {
			fprintf(stderr, "db write: %d %s\n", st, fpc_str(st));
			st = -1;
			break;
		}
		left -= n;
		off += n;
		st = 0;
	}
	free(shm);
	free(blob);
	cmd(G_DB, D_CLOSE, 0);
	printf("loaded template DB %s (%lld bytes): %s\n", path,
	       (long long)sb.st_size, st ? "FAILED" : "ok");
	return st;
}

static int db_store(const char *path)
{
	char tmp[4096], dir[4096], *slash;
	uint32_t size, *shm;
	unsigned char *blob;
	size_t left, off = 0;
	int32_t st;
	FILE *f;

	snprintf(dir, sizeof(dir), "%s", path);
	slash = strrchr(dir, '/');
	if (slash) {
		*slash = 0;
		mkdir(dir, 0700);
	}
	st = cmd(G_DB, D_SIZE, 0);
	size = small[2];
	if (st < 0 || !size) {
		fprintf(stderr, "db size: %d %s\n", st, fpc_str(st));
		return -1;
	}
	memset(small, 0, sizeof(small));
	small[0] = G_DB; small[1] = D_OPEN; small[3] = 0; small[4] = size;
	st = ta_call(small, sizeof(small));
	if (st < 0) {
		fprintf(stderr, "db open(read): %d %s\n", st, fpc_str(st));
		return st;
	}
	blob = malloc(size);
	shm = calloc(1, (size < DB_CHUNK ? size : DB_CHUNK) + 0x70);
	left = size;
	while (left) {
		uint32_t n = left < DB_CHUNK ? left : DB_CHUNK;

		memset(shm, 0, 0x70);
		shm[0] = G_DB; shm[1] = D_READ; shm[2] = n;
		st = ta_call(shm, n + 0x70);
		if (st < 0 || (size_t)st != left - n) {
			fprintf(stderr, "db read: %d %s\n", st, fpc_str(st));
			st = -1;
			break;
		}
		memcpy(blob + off, (unsigned char *)shm + 0xc, n);
		left -= n;
		off += n;
		st = 0;
	}
	cmd(G_DB, D_CLOSE, 0);
	free(shm);
	if (!st) {
		snprintf(tmp, sizeof(tmp), "%s.tmp", path);
		f = fopen(tmp, "wb");
		if (!f || fwrite(blob, 1, size, f) != size || fflush(f) ||
		    fsync(fileno(f)) || fclose(f) || rename(tmp, path))
			die("writing template DB failed");
		printf("saved template DB %s (%u bytes)\n", path, size);
	}
	free(blob);
	return st;
}

static void bio_setup(const char *db)
{
	int32_t st;

	cmd(G_AUTH, A_TOKEN_VALIDATION, 0);	/* engineering TA: no HAT check */
	if (db_load(db) < 0)
		die("cannot load template DB");
	st = cmd(G_BIO, B_LOAD_INSTANCE, 0);	/* HAL fpc_set_active_group order */
	if (st < 0)
		fprintf(stderr, "load_instance_data: %d %s\n", st, fpc_str(st));
	st = cmd(G_BIO, B_SET_GID, 0);
	if (st < 0)
		fprintf(stderr, "set_gid: %d %s\n", st, fpc_str(st));
}

/* ---- commands ---- */

static int do_info(void)
{
	int32_t st = cmd(G_SENSOR, S_OTP, 0);

	printf("OTP (%s):", fpc_str(st));
	for (int i = 2; i < 8; i++)
		printf(" %08x", small[i]);
	printf("\napp_id %u\n", app_id);
	return 0;
}

static int do_list(void)
{
	int32_t st = cmd(G_BIO, B_DB_ID, 0);

	printf("template DB id: %08x%08x (%s)\n", small[5], small[4], fpc_str(st));
	return 0;
}

static int do_enrol(const char *db)
{
	uint32_t remaining = 0, id;
	unsigned char token[0x45] = { 0 };
	uint32_t *auth;
	int32_t st;
	int touches = 0;

	auth = calloc(1, 0x45 + 0xc + 0x70);
	auth[0] = G_AUTH; auth[1] = A_AUTHORIZE; auth[2] = sizeof(token);
	memcpy((unsigned char *)auth + 0xc, token, sizeof(token));
	st = ta_call(auth, 0x45 + 0xc);
	free(auth);
	if (st) {
		fprintf(stderr, "authorize_enrol: %d %s\n", st, fpc_str(st));
		return 1;
	}
	st = cmd(G_BIO, B_BEGIN_ENROL, 0);
	if (st) {
		fprintf(stderr, "begin_enrol: %d %s\n", st, fpc_str(st));
		return 1;
	}
	printf("Touch the sensor, lift when it buzzes, repeat.\n");
	for (;;) {
		st = touch_and_capture();
		if (st < 0)
			return 1;
		if (st != 0) {
			printf("  capture: %s, again\n", fpc_str(st));
			wait_finger_lost();
			continue;
		}
		st = cmd(G_BIO, B_ENROL, 0);
		remaining = small[2];
		if (st < 0) {
			fprintf(stderr, "enrol: %d %s\n", st, fpc_str(st));
			return 1;
		}
		touches++;
		if (st == 0)
			break;
		buzz();
		printf("  %2d: %s, %u left\n", touches, fpc_str(st), remaining);
		fflush(stdout);
		wait_finger_lost();
	}
	buzz();
	st = cmd(G_BIO, B_END_ENROL, 0);
	id = small[2];
	if (st) {
		fprintf(stderr, "end_enrol: %d %s\n", st, fpc_str(st));
		return 1;
	}
	printf("enrolled finger id %u after %d touches\n", id, touches);
	return db_store(db) ? 1 : 0;
}

static int do_identify(const char *db)
{
	struct timespec t0, t1;
	uint32_t match = 0;
	int32_t st;

	/* HAL do_authenticate: set_auth_challenge first (0: no HAT needed). */
	memset(small, 0, sizeof(small));
	small[0] = G_AUTH;
	small[1] = A_CHALLENGE - 1;	/* 1: set_auth_challenge, u64 @8 */
	ta_call(small, sizeof(small));

	printf("Touch the sensor.\n");
	fflush(stdout);
	if (wait_finger_down())
		return 1;
	/* Like the HAL, keep capturing while the finger is down (it retries
	 * for 200 ms); a single image from this small sensor often misses. */
	for (int img = 0; img < 3; img++) {
		st = capture();
		if (st) {
			printf("  capture: %d %s\n", st, fpc_str(st));
			if (st == ST_FINGER_LOST)
				break;
			continue;
		}
		clock_gettime(CLOCK_MONOTONIC, &t0);
		st = cmd(G_BIO, B_IDENTIFY, 0);
		clock_gettime(CLOCK_MONOTONIC, &t1);
		if (st < 0) {
			fprintf(stderr, "identify: %d %s\n", st, fpc_str(st));
			return 1;
		}
		printf("  image %d: %s (%d), finger id %u (coverage %u, quality %u, %ld ms)\n",
		       img + 1, small[2] ? "MATCH" : "no match", st, small[2],
		       small[3], small[4], (t1.tv_sec - t0.tv_sec) * 1000 +
		       (t1.tv_nsec - t0.tv_nsec) / 1000000);
		fflush(stdout);
		match = small[2];
		/* HAL: update_template after every identify (else the next
		 * identify fails with STATE); store the DB if it learned. */
		st = cmd(G_BIO, B_UPDATE_TEMPLATE, 0);
		if (st == 0 && small[2]) {
			printf("  template updated\n");
			db_store(db);
		}
		if (match)
			break;
	}
	cmd(G_SENSOR, S_SLEEP, 0);
	return match ? 0 : 3;
}

#ifndef FPC_NO_MAIN
int main(int argc, char **argv)
{
	const char *db;
	int ret;

	if (argc > 1 && !strcmp(argv[1], "-v")) {
		verbose = 1;
		argv++;
		argc--;
	}
	if (argc < 2) {
		fprintf(stderr, "usage: fpc-tool [-v] info|enrol|identify|list [DB]\n");
		return 2;
	}
	db = argc > 2 ? argv[2] : DEF_DB;
	ta_open();
	sensor_open();
	if (!strcmp(argv[1], "info"))
		return do_info();
	bio_setup(db);
	if (!strcmp(argv[1], "enrol"))
		ret = do_enrol(db);
	else if (!strcmp(argv[1], "identify"))
		ret = do_identify(db);
	else if (!strcmp(argv[1], "list"))
		ret = do_list();
	else
		ret = 2;
	return ret;
}
#endif /* FPC_NO_MAIN */
