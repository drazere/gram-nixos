/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
/* qseecom-lite: minimal QSEE (Qualcomm TrustZone) app loader for bring-up. */
#ifndef QSEECOM_LITE_UAPI_H
#define QSEECOM_LITE_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define QL_NAME_LEN 64

/* feature: SCM info feature id (in; 0 = 10, QSEE version), version: out. */
struct ql_version { __u32 version; __u32 feature; __u64 res[3]; };

struct ql_lookup { char name[QL_NAME_LEN]; __u32 app_id; __s32 ret; };

/* Load <dir>/<name>.mdt + .bNN (dir defaults to /run/firmware_mnt/image). */
struct ql_load {
	char name[QL_NAME_LEN];
	__u32 is_lib;		/* 1: service image (cmnlib), 0: app */
	__u32 app_id;		/* out */
	__u32 mdt_len, img_len;	/* out */
	__u64 res[3];		/* out: result, resp_type, data */
};

struct ql_unload { __u32 app_id; __u32 pad; __u64 res[3]; };

struct ql_send {
	__u32 app_id;
	__u32 req_len, rsp_len, pad;
	__u64 req_ptr, rsp_ptr;	/* user buffers */
	__u64 res[3];
};

/*
 * QSEECom_send_modified_cmd equivalent: the kernel allocates a contiguous
 * shared buffer (shm_len bytes, initialised from/copied back to shm_ptr) and
 * writes its 32-bit physical address into the request at patch_off.
 * whitelist=1 uses the SEND_DATA_WITH_WHITELIST call (TZ feature 15).
 */
struct ql_send_mod {
	__u32 app_id;
	__u32 req_len, rsp_len;
	__u32 shm_len;
	__u32 patch_off;
	__u32 whitelist;
	__u64 req_ptr, rsp_ptr, shm_ptr;
	__u64 res[3];
};

#define QL_IOC_MAGIC	'Q'
#define QL_IOC_VERSION	_IOR(QL_IOC_MAGIC, 1, struct ql_version)
#define QL_IOC_LOOKUP	_IOWR(QL_IOC_MAGIC, 2, struct ql_lookup)
#define QL_IOC_LOAD	_IOWR(QL_IOC_MAGIC, 3, struct ql_load)
#define QL_IOC_UNLOAD	_IOWR(QL_IOC_MAGIC, 4, struct ql_unload)
#define QL_IOC_SEND	_IOWR(QL_IOC_MAGIC, 5, struct ql_send)
#define QL_IOC_SEND_MOD	_IOWR(QL_IOC_MAGIC, 6, struct ql_send_mod)

#endif
