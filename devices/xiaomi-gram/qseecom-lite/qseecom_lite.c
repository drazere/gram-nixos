// SPDX-License-Identifier: GPL-2.0
/*
 * qseecom-lite: minimal loader for Qualcomm QSEE (TrustZone) apps, for
 * fingerprint bring-up on SM7125 (QSEE 5.x). Mainline can only talk to apps
 * the bootloader already started; this adds app/service-image loading the
 * way downstream drivers/misc/qseecom.c does it (QSEOS_APP_START /
 * LOAD_SERVICES_IMAGE with the concatenated .mdt+.bNN image in contiguous
 * memory), on top of qcom_scm_qseecom_call_raw() (kernel patch 0005).
 *
 * Bring-up only: root-only misc device, no listener (INCOMPLETE) handling.
 */
#include <linux/dma-mapping.h>
#include <linux/elf.h>
#include <linux/firmware/qcom/qcom_scm.h>
#include <linux/fs.h>
#include <linux/kernel_read_file.h>
#include <linux/log2.h>
#include <linux/miscdevice.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/platform_device.h>
#include <linux/slab.h>
#include <linux/uaccess.h>
#include <linux/unaligned.h>
#include <linux/vmalloc.h>

#include "qseecom_lite_uapi.h"

#define SCM_ARGS(n, a, b, c, d, e) \
	(((n) & 0xf) | (((a) & 3) << 4) | (((b) & 3) << 6) | (((c) & 3) << 8) | \
	 (((d) & 3) << 10) | (((e) & 3) << 12))
#define QCOM_ARGS7(a, b, c, d, e, f, g) \
	(SCM_ARGS(7, a, b, c, d, e) | (((f) & 3) << 14) | (((g) & 3) << 16))
#define VAL 0
#define RW  2

#define OWNER_SIP	2
#define OWNER_TZ_APPS	48
#define OWNER_QSEE_OS	50
#define SVC_APP_MGR	1
#define SVC_INFO	6

static unsigned int img_align = SZ_4M;
module_param(img_align, uint, 0644);
MODULE_PARM_DESC(img_align, "Physical alignment (and size granule) of the image buffer; power of two");

static char *fw_dir = "/run/firmware_mnt/image";
module_param(fw_dir, charp, 0644);
MODULE_PARM_DESC(fw_dir, "Directory with QSEE images (<name>.mdt/.bNN)");

static struct platform_device *dma_pdev;
static DEFINE_MUTEX(ql_lock);

static int ql_read(const char *name, const char *ext, void **buf, size_t *size)
{
	char *path = kasprintf(GFP_KERNEL, "%s/%s.%s", fw_dir, name, ext);
	ssize_t ret;

	if (!path)
		return -ENOMEM;
	*buf = NULL;
	ret = kernel_read_file_from_path(path, 0, buf, SZ_16M, size,
					 READING_FIRMWARE);
	if (ret < 0)
		pr_err("qseecom-lite: read %s: %zd\n", path, ret);
	kfree(path);
	return ret < 0 ? ret : 0;
}

static int ql_load(struct ql_load *l)
{
	void *mdt = NULL, *seg;
	size_t mdt_size, seg_size, total;
	int nseg, i, ret;
	dma_addr_t phys, base_phys;
	size_t alloc_len, align;
	u8 *img, *base;
	u64 args[3], res[3];
	char ext[8];

	l->name[QL_NAME_LEN - 1] = 0;
	if (strchr(l->name, '/'))
		return -EINVAL;
	ret = ql_read(l->name, "mdt", &mdt, &mdt_size);
	if (ret)
		return ret;
	if (mdt_size < sizeof(struct elf32_hdr) || memcmp(mdt, ELFMAG, SELFMAG)) {
		ret = -ENOEXEC;
		goto out_mdt;
	}
	nseg = ((u8 *)mdt)[EI_CLASS] == ELFCLASS64 ?
		((struct elf64_hdr *)mdt)->e_phnum : ((struct elf32_hdr *)mdt)->e_phnum;

	/* First pass: total size. */
	total = mdt_size;
	for (i = 0; i < nseg; i++) {
		snprintf(ext, sizeof(ext), "b%02d", i);
		ret = ql_read(l->name, ext, &seg, &seg_size);
		if (ret)
			goto out_mdt;
		total += seg_size;
		vfree(seg);
	}

	align = max_t(size_t, img_align, PAGE_SIZE);
	if (!is_power_of_2(align)) {
		ret = -EINVAL;
		goto out_mdt;
	}
	/* Over-allocate so an aligned, granule-sized window fits. */
	alloc_len = ALIGN(total, align) + (align > PAGE_SIZE ? align : 0);
	base = dma_alloc_coherent(&dma_pdev->dev, alloc_len, &base_phys, GFP_KERNEL);
	phys = ALIGN(base_phys, align);
	img = base + (phys - base_phys);
	if (!base) {
		ret = -ENOMEM;
		goto out_mdt;
	}
	memcpy(img, mdt, mdt_size);
	l->mdt_len = mdt_size;
	l->img_len = mdt_size;
	for (i = 0; i < nseg; i++) {
		snprintf(ext, sizeof(ext), "b%02d", i);
		ret = ql_read(l->name, ext, &seg, &seg_size);
		if (ret)
			goto out_img;
		memcpy(img + l->img_len, seg, seg_size);
		l->img_len += seg_size;
		vfree(seg);
	}

	args[0] = l->mdt_len;
	args[1] = l->img_len;
	args[2] = phys;
	pr_info("qseecom-lite: loading %s %s (%d segments, %u bytes, pa %pad)\n",
		l->is_lib ? "service image" : "app", l->name, nseg, l->img_len, &phys);
	pr_info("qseecom-lite: buffer %pad + %zu (align 0x%zx)\n", &base_phys, alloc_len, align);
	ret = qcom_scm_qseecom_call_raw(OWNER_QSEE_OS, SVC_APP_MGR,
					l->is_lib ? 0x07 : 0x01,
					SCM_ARGS(3, VAL, VAL, VAL, 0, 0), args, 3, res);
	memcpy(l->res, res, sizeof(res));
	l->app_id = res[0] == 0 ? res[2] : 0;
	pr_info("qseecom-lite: %s: scm %d result %llu type 0x%llx data %llu\n",
		l->name, ret, res[0], res[1], res[2]);
out_img:
	dma_free_coherent(&dma_pdev->dev, alloc_len, base, base_phys);
out_mdt:
	vfree(mdt);
	return ret;
}

static int ql_send(struct ql_send *s)
{
	size_t len;
	dma_addr_t phys;
	u8 *buf;
	u64 args[5], res[3];
	int ret;

	if (!s->req_len || !s->rsp_len || s->req_len > SZ_1M || s->rsp_len > SZ_1M)
		return -EINVAL;
	len = PAGE_ALIGN(s->req_len) + PAGE_ALIGN(s->rsp_len);
	buf = dma_alloc_coherent(&dma_pdev->dev, len, &phys, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;
	if (copy_from_user(buf, u64_to_user_ptr(s->req_ptr), s->req_len)) {
		ret = -EFAULT;
		goto out;
	}
	args[0] = s->app_id;
	args[1] = phys;
	args[2] = s->req_len;
	args[3] = phys + PAGE_ALIGN(s->req_len);
	args[4] = s->rsp_len;
	ret = qcom_scm_qseecom_call_raw(OWNER_TZ_APPS, 0, 0x01,
					SCM_ARGS(5, VAL, RW, VAL, RW, VAL), args, 5, res);
	memcpy(s->res, res, sizeof(res));
	if (!ret && copy_to_user(u64_to_user_ptr(s->rsp_ptr),
				 buf + PAGE_ALIGN(s->req_len), s->rsp_len))
		ret = -EFAULT;
out:
	dma_free_coherent(&dma_pdev->dev, len, buf, phys);
	return ret;
}

static int ql_send_mod(struct ql_send_mod *s)
{
	size_t len, shm_size;
	dma_addr_t phys, shm_phys;
	u8 *buf, *shm;
	u64 args[7], res[3];
	struct { u32 index_flags, size; } *sgl;
	int ret;

	if (!s->req_len || !s->rsp_len || s->req_len > SZ_64K || s->rsp_len > SZ_64K ||
	    !s->shm_len || s->shm_len > SZ_4M || s->patch_off + 4 > s->req_len)
		return -EINVAL;
	/* req | rsp | sglist table */
	len = PAGE_ALIGN(s->req_len) + PAGE_ALIGN(s->rsp_len) + PAGE_SIZE;
	buf = dma_alloc_coherent(&dma_pdev->dev, len, &phys, GFP_KERNEL);
	if (!buf)
		return -ENOMEM;
	shm_size = PAGE_ALIGN(s->shm_len);
	shm = dma_alloc_coherent(&dma_pdev->dev, shm_size, &shm_phys, GFP_KERNEL);
	if (!shm) {
		ret = -ENOMEM;
		goto out_buf;
	}
	if (copy_from_user(buf, u64_to_user_ptr(s->req_ptr), s->req_len) ||
	    copy_from_user(shm, u64_to_user_ptr(s->shm_ptr), s->shm_len)) {
		ret = -EFAULT;
		goto out;
	}
	put_unaligned_le32((u32)shm_phys, buf + s->patch_off);

	args[0] = s->app_id;
	args[1] = phys;
	args[2] = s->req_len;
	args[3] = phys + PAGE_ALIGN(s->req_len);
	args[4] = s->rsp_len;
	if (s->whitelist) {
		sgl = (void *)(buf + PAGE_ALIGN(s->req_len) + PAGE_ALIGN(s->rsp_len));
		memset(sgl, 0, 4 * sizeof(*sgl));	/* MAX_ION_FD entries */
		sgl[0].index_flags = BIT(31) | (s->patch_off & 0x3fffffff);
		sgl[0].size = shm_size;
		args[5] = phys + PAGE_ALIGN(s->req_len) + PAGE_ALIGN(s->rsp_len);
		args[6] = 4 * sizeof(*sgl);
		ret = qcom_scm_qseecom_call_raw(OWNER_TZ_APPS, 0, 0x06,
			QCOM_ARGS7(VAL, RW, VAL, RW, VAL, RW, VAL), args, 7, res);
	} else {
		ret = qcom_scm_qseecom_call_raw(OWNER_TZ_APPS, 0, 0x01,
			SCM_ARGS(5, VAL, RW, VAL, RW, VAL), args, 5, res);
	}
	memcpy(s->res, res, sizeof(res));
	pr_info("qseecom-lite: send_mod app %u shm %pad+%zu%s: scm %d result %llu type 0x%llx data %llu\n",
		s->app_id, &shm_phys, shm_size, s->whitelist ? " (whitelist)" : "",
		ret, res[0], res[1], res[2]);
	if (!ret && (copy_to_user(u64_to_user_ptr(s->rsp_ptr),
				  buf + PAGE_ALIGN(s->req_len), s->rsp_len) ||
		     copy_to_user(u64_to_user_ptr(s->shm_ptr), shm, s->shm_len)))
		ret = -EFAULT;
out:
	dma_free_coherent(&dma_pdev->dev, shm_size, shm, shm_phys);
out_buf:
	dma_free_coherent(&dma_pdev->dev, len, buf, phys);
	return ret;
}

static long ql_ioctl(struct file *f, unsigned int cmd, unsigned long arg)
{
	void __user *uarg = (void __user *)arg;
	union {
		struct ql_version v;
		struct ql_lookup lk;
		struct ql_load ld;
		struct ql_unload ul;
		struct ql_send s;
		struct ql_send_mod sm;
	} u;
	u64 args[1], res[3];
	int ret;

	if (_IOC_SIZE(cmd) > sizeof(u) || copy_from_user(&u, uarg, _IOC_SIZE(cmd)))
		return -EFAULT;

	mutex_lock(&ql_lock);
	switch (cmd) {
	case QL_IOC_VERSION:
		args[0] = u.v.feature ? u.v.feature : 10;	/* 10: QSEE version */
		ret = qcom_scm_qseecom_call_raw(OWNER_SIP, SVC_INFO, 0x03,
						SCM_ARGS(1, VAL, 0, 0, 0, 0), args, 1, res);
		u.v.version = res[0];
		memcpy(u.v.res, res, sizeof(res));
		break;
	case QL_IOC_LOOKUP:
		u.lk.name[QL_NAME_LEN - 1] = 0;
		u.lk.ret = qcom_scm_qseecom_app_get_id(u.lk.name, &u.lk.app_id);
		ret = 0;
		break;
	case QL_IOC_LOAD:
		ret = ql_load(&u.ld);
		break;
	case QL_IOC_UNLOAD:
		args[0] = u.ul.app_id;
		ret = qcom_scm_qseecom_call_raw(OWNER_QSEE_OS, SVC_APP_MGR, 0x02,
						SCM_ARGS(1, VAL, 0, 0, 0, 0), args, 1, res);
		memcpy(u.ul.res, res, sizeof(res));
		break;
	case QL_IOC_SEND:
		ret = ql_send(&u.s);
		break;
	case QL_IOC_SEND_MOD:
		ret = ql_send_mod(&u.sm);
		break;
	default:
		ret = -ENOTTY;
	}
	mutex_unlock(&ql_lock);

	if (ret >= 0 && (_IOC_DIR(cmd) & _IOC_READ) &&
	    copy_to_user(uarg, &u, _IOC_SIZE(cmd)))
		ret = -EFAULT;
	return ret;
}

static const struct file_operations ql_fops = {
	.owner = THIS_MODULE,
	.unlocked_ioctl = ql_ioctl,
	.compat_ioctl = compat_ptr_ioctl,
};

static struct miscdevice ql_misc = {
	.minor = MISC_DYNAMIC_MINOR,
	.name = "qseecom-lite",
	.fops = &ql_fops,
	.mode = 0600,
};

static int __init ql_init(void)
{
	int ret;

	dma_pdev = platform_device_register_simple("qseecom-lite-dma", -1, NULL, 0);
	if (IS_ERR(dma_pdev))
		return PTR_ERR(dma_pdev);
	ret = dma_coerce_mask_and_coherent(&dma_pdev->dev, DMA_BIT_MASK(32));
	if (!ret)
		ret = misc_register(&ql_misc);
	if (ret)
		platform_device_unregister(dma_pdev);
	return ret;
}

static void __exit ql_exit(void)
{
	misc_deregister(&ql_misc);
	platform_device_unregister(dma_pdev);
}

module_init(ql_init);
module_exit(ql_exit);
MODULE_DESCRIPTION("Minimal QSEE app loader (bring-up)");
MODULE_LICENSE("GPL");
