// SPDX-License-Identifier: GPL-2.0
/*
 * fpc-fprintd: fprintd-compatible D-Bus service for the FPC TrustZone
 * fingerprint sensor of the POCO M2 Pro (see fpc-tool.c for the TA protocol).
 *
 *  - Owns the sensor: loads fpctzapp once, keeps it, runs sensor work in a
 *    worker thread.
 *  - Implements net.reactivated.Fprint (Manager + one Device) so fprintd's
 *    tools (fprintd-enroll/-verify/-list/-delete), PAM and Plasma work.
 *  - Phosh has no fingerprint support (it only feeds the PIN to PAM), but it
 *    unlocks on logind's Session.Unlock: while a seat0 session is locked
 *    (LockedHint), wait for a finger and unlock on a match of that user.
 *
 * Templates: one TA-encrypted DB (/var/lib/fpc/templates.db) holding every
 * finger; /var/lib/fpc/fingers maps "user finger-name ta-id".
 */
#define _GNU_SOURCE
#define FPC_NO_MAIN
#include "fpc-tool.c"

#include <pthread.h>
#include <pwd.h>
#include <signal.h>
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <systemd/sd-bus.h>
#include <systemd/sd-event.h>

#define BUS_NAME	"net.reactivated.Fprint"
#define MGR_PATH	"/net/reactivated/Fprint/Manager"
#define DEV_PATH	"/net/reactivated/Fprint/Device/0"
#define MGR_IFACE	"net.reactivated.Fprint.Manager"
#define DEV_IFACE	"net.reactivated.Fprint.Device"
#define ERR		"net.reactivated.Fprint.Error."
#define FINGERS		"/var/lib/fpc/fingers"
#define MAX_FINGERS	25
#define ENROLL_STAGES	26

/* ---- finger map ---- */

struct finger { char user[64]; char name[40]; uint32_t id; };
static struct finger fingers[MAX_FINGERS];
static int nfingers;

static void fingers_load(void)
{
	FILE *f = fopen(FINGERS, "r");

	nfingers = 0;
	if (!f)
		return;
	while (nfingers < MAX_FINGERS &&
	       fscanf(f, "%63s %39s %u", fingers[nfingers].user,
		      fingers[nfingers].name, &fingers[nfingers].id) == 3)
		nfingers++;
	fclose(f);
}

static void fingers_save(void)
{
	FILE *f = fopen(FINGERS ".tmp", "w");

	if (!f)
		return;
	for (int i = 0; i < nfingers; i++)
		fprintf(f, "%s %s %u\n", fingers[i].user, fingers[i].name, fingers[i].id);
	fflush(f);
	fsync(fileno(f));
	fclose(f);
	rename(FINGERS ".tmp", FINGERS);
}

static struct finger *finger_by_id(uint32_t id)
{
	for (int i = 0; i < nfingers; i++)
		if (fingers[i].id == id)
			return &fingers[i];
	return NULL;
}

static int user_has_fingers(const char *user)
{
	for (int i = 0; i < nfingers; i++)
		if (!strcmp(fingers[i].user, user))
			return 1;
	return 0;
}

static void finger_remove(int i)
{
	cmd(G_BIO, 9, fingers[i].id);	/* delete_template {11,9,@8 id} */
	fingers[i] = fingers[--nfingers];
}

/* ---- worker ---- */

enum job_kind { J_NONE, J_VERIFY, J_ENROLL, J_AUTO };
enum ev_kind { EV_VERIFY, EV_ENROLL, EV_UNLOCK, EV_IDLE };

struct ev { int kind; int done; char result[40]; };

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t cond = PTHREAD_COND_INITIALIZER;
static enum job_kind job, running;	/* requested / in progress */
static char job_user[64], job_finger[40], job_session[256];
static char run_session[256];
static int ev_pipe[2];
static const char *db_path = DEF_DB;

static void post(int kind, const char *result, int done)
{
	struct ev e = { .kind = kind, .done = done };

	snprintf(e.result, sizeof(e.result), "%s", result ? result : "");
	if (write(ev_pipe[1], &e, sizeof(e)) < 0)
		perror("fpc-fprintd: post");
}

static int cancelled(void)
{
	struct pollfd p = { .fd = fpc_cancel_fd, .events = POLLIN };

	return poll(&p, 1, 0) > 0;
}

/* One touch: capture (up to 3 images while the finger stays) and identify.
 * Returns matched TA id, 0 no match, -1 bad capture, -2 cancelled. */
static long identify_touch(void)
{
	int32_t st;
	uint32_t match = 0;
	int good = 0;

	memset(small, 0, sizeof(small));
	small[0] = G_AUTH;
	small[1] = 1;			/* set_auth_challenge(0) */
	ta_call(small, sizeof(small));
	st = wait_finger_down();
	if (st == -2)
		return -2;
	if (st)
		return -1;
	for (int img = 0; img < 3 && !match; img++) {
		st = capture();
		if (st == ST_FINGER_LOST)
			break;
		if (st)
			continue;
		good = 1;
		st = cmd(G_BIO, B_IDENTIFY, 0);
		if (st < 0)
			break;
		match = small[2];
		if (cmd(G_BIO, B_UPDATE_TEMPLATE, 0) == 0 && small[2])
			db_store(db_path);
	}
	cmd(G_SENSOR, S_SLEEP, 0);
	if (match)
		return match;
	return good ? 0 : -1;
}

static void run_verify(const char *user, int auto_unlock)
{
	for (;;) {
		long r = identify_touch();
		struct finger *f;

		if (r == -2)
			return;
		if (r == -1) {
			if (!auto_unlock)
				post(EV_VERIFY, "verify-retry-scan", 0);
			wait_finger_lost();
			continue;
		}
		f = r > 0 ? finger_by_id(r) : NULL;
		if (f && !strcmp(f->user, user)) {
			printf("verify: %s/%s matched\n", f->user, f->name);
			fflush(stdout);
			if (auto_unlock) {
				post(EV_UNLOCK, run_session, 1);
				wait_finger_lost();
				return;
			}
			post(EV_VERIFY, "verify-match", 1);
			return;
		}
		printf("verify: no match (%ld)\n", r);
		fflush(stdout);
		buzz();
		if (!auto_unlock) {
			post(EV_VERIFY, "verify-no-match", 1);
			return;
		}
		wait_finger_lost();
	}
}

static void run_enroll(const char *user, const char *name)
{
	unsigned char req[0x45 + 0xc + 0x70] = { 0 };
	uint32_t *auth = (uint32_t *)req, id;
	int32_t st;

	auth[0] = G_AUTH; auth[1] = A_AUTHORIZE; auth[2] = 0x45;
	if (nfingers >= MAX_FINGERS) {
		post(EV_ENROLL, "enroll-data-full", 1);
		return;
	}
	if (ta_call(auth, 0x45 + 0xc) || cmd(G_BIO, B_BEGIN_ENROL, 0)) {
		post(EV_ENROLL, "enroll-failed", 1);
		return;
	}
	for (;;) {
		st = touch_and_capture();
		if (st == -2)
			return;		/* EnrollStop: TA enrol simply abandoned */
		if (st) {
			post(EV_ENROLL, st == ST_LOW_COVERAGE ? "enroll-finger-not-centered" :
			     st == ST_FINGER_LOST ? "enroll-remove-and-retry" :
			     "enroll-retry-scan", 0);
			wait_finger_lost();
			continue;
		}
		st = cmd(G_BIO, B_ENROL, 0);
		if (st < 0) {
			post(EV_ENROLL, fpc_code(st) == -29 ? "enroll-duplicate" : "enroll-failed", 1);
			return;
		}
		if (st == 0)
			break;
		buzz();
		post(EV_ENROLL, st == ST_ENROLL_PROGRESS ? "enroll-stage-passed" :
		     st == ST_ALREADY_ENROLLED ? "enroll-duplicate" : "enroll-retry-scan",
		     st == ST_ALREADY_ENROLLED);
		if (st == ST_ALREADY_ENROLLED)
			return;
		wait_finger_lost();
	}
	buzz();
	st = cmd(G_BIO, B_END_ENROL, 0);
	id = small[2];
	if (st || !id || db_store(db_path)) {
		post(EV_ENROLL, "enroll-failed", 1);
		return;
	}
	pthread_mutex_lock(&lock);
	for (int i = 0; i < nfingers; i++)	/* re-enrol replaces */
		if (!strcmp(fingers[i].user, user) && !strcmp(fingers[i].name, name)) {
			finger_remove(i);
			db_store(db_path);
			break;
		}
	snprintf(fingers[nfingers].user, 64, "%s", user);
	snprintf(fingers[nfingers].name, 40, "%s", name);
	fingers[nfingers++].id = id;
	fingers_save();
	pthread_mutex_unlock(&lock);
	printf("enrolled %s/%s as %u\n", user, name, id);
	fflush(stdout);
	post(EV_ENROLL, "enroll-stage-passed", 0);
	post(EV_ENROLL, "enroll-completed", 1);
}

static void *worker(void *arg)
{
	(void)arg;
	for (;;) {
		char user[64], name[40];
		enum job_kind k;
		uint64_t v;

		pthread_mutex_lock(&lock);
		while (job == J_NONE)
			pthread_cond_wait(&cond, &lock);
		k = running = job;
		job = J_NONE;
		memcpy(user, job_user, sizeof(user));
		memcpy(name, job_finger, sizeof(name));
		memcpy(run_session, job_session, sizeof(run_session));
		pthread_mutex_unlock(&lock);

		if (!cancelled()) {
			if (k == J_ENROLL)
				run_enroll(user, name);
			else
				run_verify(user, k == J_AUTO);
		}
		(void)!read(fpc_cancel_fd, &v, sizeof(v));	/* clear pending cancel */
		pthread_mutex_lock(&lock);
		running = J_NONE;
		pthread_cond_broadcast(&cond);
		pthread_mutex_unlock(&lock);
		post(EV_IDLE, NULL, 0);
	}
	return NULL;
}

static void start_job(enum job_kind k, const char *user, const char *name, const char *session)
{
	pthread_mutex_lock(&lock);
	job = k;
	snprintf(job_user, sizeof(job_user), "%s", user);
	snprintf(job_finger, sizeof(job_finger), "%s", name ? name : "");
	snprintf(job_session, sizeof(job_session), "%s", session ? session : "");
	pthread_cond_broadcast(&cond);
	pthread_mutex_unlock(&lock);
}

/* Cancel whatever runs and wait until the worker is idle (TA free). */
static void stop_job_sync(void)
{
	uint64_t one = 1;

	pthread_mutex_lock(&lock);
	job = J_NONE;
	if (running != J_NONE) {
		if (write(fpc_cancel_fd, &one, sizeof(one)) < 0)
			perror("fpc-fprintd: cancel");
		while (running != J_NONE)
			pthread_cond_wait(&cond, &lock);
	}
	pthread_mutex_unlock(&lock);
}

static enum job_kind current_job(void)
{
	enum job_kind k;

	pthread_mutex_lock(&lock);
	k = running != J_NONE ? running : job;
	pthread_mutex_unlock(&lock);
	return k;
}

/* ---- D-Bus state ---- */

static sd_bus *bus;
static char claim_user[64], claim_owner[128];
static int claimed;
static enum job_kind client_job;	/* VERIFY/ENROLL started by the claimer */

static void schedule_auto(void);

static int caller_user(sd_bus_message *m, char *out, size_t len, uid_t *uid_out)
{
	sd_bus_creds *c = NULL;
	struct passwd *pw;
	uid_t uid;
	int r;

	r = sd_bus_query_sender_creds(m, SD_BUS_CREDS_EUID | SD_BUS_CREDS_AUGMENT, &c);
	if (r < 0)
		return r;
	r = sd_bus_creds_get_euid(c, &uid);
	sd_bus_creds_unref(c);
	if (r < 0)
		return r;
	pw = getpwuid(uid);
	if (!pw)
		return -ENOENT;
	snprintf(out, len, "%s", pw->pw_name);
	if (uid_out)
		*uid_out = uid;
	return 0;
}

/* Resolve the user a call is about: "" = caller; others need root. */
static int target_user(sd_bus_message *m, const char *req, char *out, size_t len,
		       sd_bus_error *e)
{
	char me[64];
	uid_t uid;

	if (caller_user(m, me, sizeof(me), &uid) < 0)
		return sd_bus_error_set(e, ERR "Internal", "cannot identify caller");
	if (!req || !*req || !strcmp(req, me)) {
		snprintf(out, len, "%s", me);
		return 0;
	}
	if (uid != 0)
		return sd_bus_error_set(e, ERR "PermissionDenied", "not allowed");
	snprintf(out, len, "%s", req);
	return 0;
}

static int check_claim(sd_bus_message *m, sd_bus_error *e)
{
	if (!claimed)
		return sd_bus_error_set(e, ERR "ClaimDevice", "device not claimed");
	if (strcmp(sd_bus_message_get_sender(m), claim_owner))
		return sd_bus_error_set(e, ERR "AlreadyInUse", "claimed by another client");
	return 0;
}

static int m_get_devices(sd_bus_message *m, void *u, sd_bus_error *e)
{
	(void)u; (void)e;
	return sd_bus_reply_method_return(m, "ao", 1, DEV_PATH);
}

static int m_get_default(sd_bus_message *m, void *u, sd_bus_error *e)
{
	(void)u; (void)e;
	return sd_bus_reply_method_return(m, "o", DEV_PATH);
}

static int m_claim(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *req;
	char user[64];
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &req)) < 0)
		return r;
	if (claimed)
		return sd_bus_error_set(e, ERR "AlreadyInUse", "already claimed");
	if ((r = target_user(m, req, user, sizeof(user), e)) < 0)
		return r;
	if (current_job() == J_AUTO)
		stop_job_sync();
	claimed = 1;
	snprintf(claim_user, sizeof(claim_user), "%s", user);
	snprintf(claim_owner, sizeof(claim_owner), "%s", sd_bus_message_get_sender(m));
	printf("claimed by %s for %s\n", claim_owner, claim_user);
	fflush(stdout);
	return sd_bus_reply_method_return(m, "");
}

static void do_release(void)
{
	if (client_job != J_NONE)
		stop_job_sync();
	client_job = J_NONE;
	claimed = 0;
	claim_owner[0] = 0;
	schedule_auto();
}

static int m_release(sd_bus_message *m, void *u, sd_bus_error *e)
{
	int r;

	(void)u;
	if ((r = check_claim(m, e)) < 0)
		return r;
	do_release();
	return sd_bus_reply_method_return(m, "");
}

static int reply_fingers(sd_bus_message *m, const char *user, sd_bus_error *e)
{
	sd_bus_message *reply;
	int r, n = 0;

	if ((r = sd_bus_message_new_method_return(m, &reply)) < 0)
		return r;
	sd_bus_message_open_container(reply, 'a', "s");
	pthread_mutex_lock(&lock);
	for (int i = 0; i < nfingers; i++)
		if (!strcmp(fingers[i].user, user)) {
			sd_bus_message_append(reply, "s", fingers[i].name);
			n++;
		}
	pthread_mutex_unlock(&lock);
	sd_bus_message_close_container(reply);
	if (!n) {
		sd_bus_message_unref(reply);
		return sd_bus_error_set(e, ERR "NoEnrolledPrints", "no fingers enrolled");
	}
	r = sd_bus_send(NULL, reply, NULL);
	sd_bus_message_unref(reply);
	return r;
}

static int m_list(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *req;
	char user[64];
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &req)) < 0)
		return r;
	if ((r = target_user(m, req, user, sizeof(user), e)) < 0)
		return r;
	return reply_fingers(m, user, e);
}

/* Delete fingers of user (name NULL = all). TA access: worker must be idle. */
static int delete_fingers(const char *user, const char *name)
{
	int n = 0;
	enum job_kind k = current_job();

	if (k != J_NONE)
		stop_job_sync();
	pthread_mutex_lock(&lock);
	for (int i = nfingers - 1; i >= 0; i--)
		if (!strcmp(fingers[i].user, user) && (!name || !strcmp(fingers[i].name, name))) {
			finger_remove(i);
			n++;
		}
	if (n) {
		db_store(db_path);
		fingers_save();
	}
	pthread_mutex_unlock(&lock);
	schedule_auto();
	return n;
}

static int m_delete_user(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *req;
	char user[64];
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &req)) < 0)
		return r;
	if ((r = target_user(m, req, user, sizeof(user), e)) < 0)
		return r;
	delete_fingers(user, NULL);
	return sd_bus_reply_method_return(m, "");
}

static int m_delete2(sd_bus_message *m, void *u, sd_bus_error *e)
{
	int r;

	(void)u;
	if ((r = check_claim(m, e)) < 0)
		return r;
	delete_fingers(claim_user, NULL);
	return sd_bus_reply_method_return(m, "");
}

static int m_delete_one(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *name;
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &name)) < 0)
		return r;
	if ((r = check_claim(m, e)) < 0)
		return r;
	if (!delete_fingers(claim_user, name))
		return sd_bus_error_set(e, ERR "NoEnrolledPrints", "finger not enrolled");
	return sd_bus_reply_method_return(m, "");
}

static int m_verify_start(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *name;
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &name)) < 0)
		return r;
	if ((r = check_claim(m, e)) < 0)
		return r;
	if (client_job != J_NONE)
		return sd_bus_error_set(e, ERR "AlreadyInUse", "action in progress");
	if (!user_has_fingers(claim_user))
		return sd_bus_error_set(e, ERR "NoEnrolledPrints", "no fingers enrolled");
	client_job = J_VERIFY;
	start_job(J_VERIFY, claim_user, NULL, NULL);
	r = sd_bus_reply_method_return(m, "");
	sd_bus_emit_signal(bus, DEV_PATH, DEV_IFACE, "VerifyFingerSelected", "s", "any");
	return r;
}

static int m_enroll_start(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *name;
	int r;

	(void)u;
	if ((r = sd_bus_message_read(m, "s", &name)) < 0)
		return r;
	if ((r = check_claim(m, e)) < 0)
		return r;
	if (client_job != J_NONE)
		return sd_bus_error_set(e, ERR "AlreadyInUse", "action in progress");
	if (!*name || !strcmp(name, "any") || strchr(name, ' '))
		return sd_bus_error_set(e, ERR "InvalidFingername", "invalid finger name");
	client_job = J_ENROLL;
	start_job(J_ENROLL, claim_user, name, NULL);
	return sd_bus_reply_method_return(m, "");
}

static int m_stop(sd_bus_message *m, void *u, sd_bus_error *e)
{
	int r;

	(void)u;
	if ((r = check_claim(m, e)) < 0)
		return r;
	if (client_job == J_NONE)
		return sd_bus_error_set(e, ERR "NoActionInProgress", "nothing running");
	stop_job_sync();
	client_job = J_NONE;
	return sd_bus_reply_method_return(m, "");
}

/*
 * fprintd's property names contain dashes, which sd-bus refuses in a
 * vtable; answer org.freedesktop.DBus.Properties for them here (object
 * callbacks run before the vtable dispatch).
 */
static const char *const prop_names[] = { "name", "num-enroll-stages", "scan-type",
					  "finger-present", "finger-needed" };

static int append_prop(sd_bus_message *r, const char *prop)
{
	if (!strcmp(prop, "name"))
		return sd_bus_message_append(r, "v", "s", "FPC TrustZone fingerprint sensor");
	if (!strcmp(prop, "scan-type"))
		return sd_bus_message_append(r, "v", "s", "press");
	if (!strcmp(prop, "num-enroll-stages"))
		return sd_bus_message_append(r, "v", "i", ENROLL_STAGES);
	return sd_bus_message_append(r, "v", "b", 0);
}

static int props_cb(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *iface, *prop = NULL, *member = sd_bus_message_get_member(m);
	sd_bus_message *r;
	int ret;

	(void)u;
	if (!sd_bus_message_is_method_call(m, "org.freedesktop.DBus.Properties", NULL))
		return 0;
	if (strcmp(member, "Get") && strcmp(member, "GetAll"))
		return 0;
	if (sd_bus_message_read(m, "s", &iface) < 0 || strcmp(iface, DEV_IFACE)) {
		sd_bus_message_rewind(m, 1);
		return 0;
	}
	if (!strcmp(member, "Get") && sd_bus_message_read(m, "s", &prop) < 0)
		return -EINVAL;
	if ((ret = sd_bus_message_new_method_return(m, &r)) < 0)
		return ret;
	if (prop) {
		unsigned i;

		for (i = 0; i < 5 && strcmp(prop, prop_names[i]); i++)
			;
		if (i == 5) {
			sd_bus_message_unref(r);
			return sd_bus_error_set(e, "org.freedesktop.DBus.Error.UnknownProperty", prop);
		}
		append_prop(r, prop);
	} else {
		sd_bus_message_open_container(r, 'a', "{sv}");
		for (unsigned i = 0; i < 5; i++) {
			sd_bus_message_open_container(r, 'e', "sv");
			sd_bus_message_append(r, "s", prop_names[i]);
			append_prop(r, prop_names[i]);
			sd_bus_message_close_container(r);
		}
		sd_bus_message_close_container(r);
	}
	ret = sd_bus_send(NULL, r, NULL);
	sd_bus_message_unref(r);
	return ret < 0 ? ret : 1;
}

static const sd_bus_vtable mgr_vtable[] = {
	SD_BUS_VTABLE_START(0),
	SD_BUS_METHOD("GetDevices", "", "ao", m_get_devices, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("GetDefaultDevice", "", "o", m_get_default, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_VTABLE_END
};

static const sd_bus_vtable dev_vtable[] = {
	SD_BUS_VTABLE_START(0),
	SD_BUS_METHOD("Claim", "s", "", m_claim, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("Release", "", "", m_release, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("ListEnrolledFingers", "s", "as", m_list, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("DeleteEnrolledFingers", "s", "", m_delete_user, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("DeleteEnrolledFingers2", "", "", m_delete2, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("DeleteEnrolledFinger", "s", "", m_delete_one, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("VerifyStart", "s", "", m_verify_start, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("VerifyStop", "", "", m_stop, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("EnrollStart", "s", "", m_enroll_start, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_METHOD("EnrollStop", "", "", m_stop, SD_BUS_VTABLE_UNPRIVILEGED),
	SD_BUS_SIGNAL("VerifyFingerSelected", "s", 0),
	SD_BUS_SIGNAL("VerifyStatus", "sb", 0),
	SD_BUS_SIGNAL("EnrollStatus", "sb", 0),
	SD_BUS_VTABLE_END
};

/* ---- logind: auto-unlock locked sessions ---- */

/* Find a locked seat0 session whose user has fingers. */
static int find_locked(char *path, size_t plen, char *user, size_t ulen)
{
	sd_bus_message *reply = NULL;
	const char *id, *name, *seat, *obj;
	uint32_t uid;
	int found = 0, r;

	r = sd_bus_call_method(bus, "org.freedesktop.login1", "/org/freedesktop/login1",
			       "org.freedesktop.login1.Manager", "ListSessions",
			       NULL, &reply, "");
	if (r < 0)
		return 0;
	if (sd_bus_message_enter_container(reply, 'a', "(susso)") < 0)
		goto out;
	while (!found && sd_bus_message_read(reply, "(susso)", &id, &uid, &name,
					     &seat, &obj) > 0) {
		int locked = 0;

		if (strcmp(seat, "seat0") || !user_has_fingers(name))
			continue;
		if (sd_bus_get_property_trivial(bus, "org.freedesktop.login1", obj,
						"org.freedesktop.login1.Session",
						"LockedHint", NULL, 'b', &locked) < 0 || !locked)
			continue;
		snprintf(path, plen, "%s", obj);
		snprintf(user, ulen, "%s", name);
		found = 1;
	}
out:
	sd_bus_message_unref(reply);
	return found;
}

static void schedule_auto(void)
{
	char path[256], user[64];
	enum job_kind k;

	if (claimed)
		return;
	k = current_job();
	if (find_locked(path, sizeof(path), user, sizeof(user))) {
		if (k == J_NONE) {
			printf("session %s locked: waiting for %s's finger\n", path, user);
			fflush(stdout);
			start_job(J_AUTO, user, NULL, path);
		}
	} else if (k == J_AUTO) {
		printf("unlocked: stop waiting\n");
		fflush(stdout);
		stop_job_sync();
	}
}

static int on_props_changed(sd_bus_message *m, void *u, sd_bus_error *e)
{
	(void)m; (void)u; (void)e;
	schedule_auto();
	return 0;
}

static int on_timer(sd_event_source *s, uint64_t usec, void *u)
{
	(void)u;
	schedule_auto();
	sd_event_source_set_time(s, usec + 5 * 1000000ULL);
	sd_event_source_set_enabled(s, SD_EVENT_ON);
	return 0;
}

static int on_name_lost(sd_bus_message *m, void *u, sd_bus_error *e)
{
	const char *name, *old, *new;

	(void)u; (void)e;
	if (sd_bus_message_read(m, "sss", &name, &old, &new) < 0)
		return 0;
	if (claimed && !*new && !strcmp(name, claim_owner)) {
		printf("claimer %s vanished, releasing\n", name);
		fflush(stdout);
		do_release();
	}
	return 0;
}

static int on_event(sd_event_source *s, int fd, uint32_t revents, void *u)
{
	struct ev e;

	(void)s; (void)revents; (void)u;
	if (read(fd, &e, sizeof(e)) != sizeof(e))
		return 0;
	switch (e.kind) {
	case EV_VERIFY:
		sd_bus_emit_signal(bus, DEV_PATH, DEV_IFACE, "VerifyStatus", "sb",
				   e.result, e.done);
		break;
	case EV_ENROLL:
		sd_bus_emit_signal(bus, DEV_PATH, DEV_IFACE, "EnrollStatus", "sb",
				   e.result, e.done);
		break;
	case EV_UNLOCK:
		printf("unlocking %s\n", e.result);
		fflush(stdout);
		sd_bus_call_method(bus, "org.freedesktop.login1", e.result,
				   "org.freedesktop.login1.Session", "Unlock",
				   NULL, NULL, "");
		break;
	case EV_IDLE:
		if (client_job != J_NONE)
			client_job = J_NONE;	/* finished (done=true sent) */
		schedule_auto();
		break;
	}
	return 0;
}

int main(int argc, char **argv)
{
	sd_event *loop;
	sd_event_source *timer;
	pthread_t th;
	uint64_t now;

	if (argc > 1 && !strcmp(argv[1], "-v"))
		verbose = 1;
	setvbuf(stdout, NULL, _IOLBF, 0);
	signal(SIGPIPE, SIG_IGN);
	mkdir("/var/lib/fpc", 0700);
	fpc_cancel_fd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
	if (fpc_cancel_fd < 0 || pipe2(ev_pipe, O_CLOEXEC) < 0)
		die("eventfd/pipe");

	ta_open();
	sensor_open();
	bio_setup(db_path);
	fingers_load();
	printf("ready: %d finger(s) enrolled\n", nfingers);

	if (sd_event_default(&loop) < 0 || sd_bus_open_system(&bus) < 0)
		die("cannot connect to the system bus");
	sd_bus_add_object_vtable(bus, NULL, MGR_PATH, MGR_IFACE, mgr_vtable, NULL);
	if (sd_bus_add_object_vtable(bus, NULL, DEV_PATH, DEV_IFACE, dev_vtable, NULL) < 0)
		die("device vtable rejected");
	sd_bus_add_object(bus, NULL, DEV_PATH, props_cb, NULL);
	sd_bus_match_signal(bus, NULL, "org.freedesktop.login1", NULL,
			    "org.freedesktop.DBus.Properties", "PropertiesChanged",
			    on_props_changed, NULL);
	sd_bus_match_signal(bus, NULL, "org.freedesktop.DBus", "/org/freedesktop/DBus",
			    "org.freedesktop.DBus", "NameOwnerChanged", on_name_lost, NULL);
	if (sd_bus_request_name(bus, BUS_NAME, 0) < 0)
		die("cannot own " BUS_NAME " (fprintd running?)");
	sd_bus_attach_event(bus, loop, 0);
	sd_event_add_io(loop, NULL, ev_pipe[0], EPOLLIN, on_event, NULL);
	sd_event_now(loop, CLOCK_MONOTONIC, &now);
	sd_event_add_time(loop, &timer, CLOCK_MONOTONIC, now + 1000000, 0, on_timer, NULL);
	sd_event_source_set_enabled(timer, SD_EVENT_ON);

	if (pthread_create(&th, NULL, worker, NULL))
		die("pthread_create");
	return sd_event_loop(loop) < 0;
}
