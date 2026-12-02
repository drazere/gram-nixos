/* SPDX-License-Identifier: GPL-2.0 WITH Linux-syscall-note */
/* qseecom-lite: minimal QSEE (Qualcomm TrustZone) app loader for bring-up. */
#ifndef QSEECOM_LITE_UAPI_H
#define QSEECOM_LITE_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define QL_NAME_LEN 64

struct ql_version { __u32 version; __u32 pad; __u64 res[3]; };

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

#define QL_IOC_MAGIC	'Q'
#define QL_IOC_VERSION	_IOR(QL_IOC_MAGIC, 1, struct ql_version)
#define QL_IOC_LOOKUP	_IOWR(QL_IOC_MAGIC, 2, struct ql_lookup)
#define QL_IOC_LOAD	_IOWR(QL_IOC_MAGIC, 3, struct ql_load)
#define QL_IOC_UNLOAD	_IOWR(QL_IOC_MAGIC, 4, struct ql_unload)
#define QL_IOC_SEND	_IOWR(QL_IOC_MAGIC, 5, struct ql_send)

#endif
