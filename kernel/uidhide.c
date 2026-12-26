// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * uidhide - hide selected UIDs from selected callers at the find_user()
 * level, so UID-existence queries (getpriority/setpriority with
 * PRIO_USER, ioprio_get/ioprio_set with IOPRIO_WHO_USER) answer -ESRCH
 * as if the target UID did not exist.
 *
 * Mechanism (original, deliberately simple):
 *   A kretprobe on find_user(kuid_t).  In the entry handler, if the
 *   current task is a ruled caller and the target UID is hidden from
 *   it, the UID argument is masked with bit 30 before find_user runs.
 *   No user_struct is ever created for such a masked UID (credentials
 *   only ever carry real UIDs), so the lookup misses and returns NULL.
 *
 *   Why mask the argument instead of overriding the return value?
 *   find_user() takes a reference on the returned user_struct that the
 *   caller drops with free_uid().  free_uid() was not exported to
 *   modules until very recent kernels (~6.18), so on GKI 5.10-6.6 a
 *   return-value override cannot release that reference correctly and
 *   would leak it on every hidden query.  Masking the argument avoids
 *   taking the reference at all.  As a belt-and-braces measure the
 *   return handler still forces NULL if a masked lookup ever returned
 *   an object (counted as an anomaly; that path would leak one
 *   reference, but it cannot happen unless something created a
 *   user_struct for a masked UID).
 *
 *   Bit 30 is above every real Android UID (multi-user UIDs stay well
 *   below 2^30) and above the UID hash bits, so the masked value
 *   hashes into the target's own bucket and the miss costs the same
 *   as a genuine miss.
 *
 * Rules are (caller_uid, hidden_uid) pairs pushed from userspace via
 * /proc/uidhide.  No rules = no hiding (fail-open).  Root, system
 * (1000) and the caller's own UID are never hidden.
 */

#include <linux/module.h>
#include <linux/kernel.h>
#include <linux/kprobes.h>
#include <linux/ptrace.h>
#include <linux/sched.h>
#include <linux/cred.h>
#include <linux/uidgid.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include <linux/uaccess.h>
#include <linux/slab.h>
#include <linux/mutex.h>
#include <linux/rcupdate.h>
#include <linux/atomic.h>
#include <linux/sort.h>
#include <linux/string.h>

#define UH_NAME		"uidhide"
#define UH_MAX_RULES	65536
#define UH_MASK_BIT	(1U << 30)
#define UH_APPID_MIN	10000
#define UH_PER_USER	100000

/* Sorted array of ((u64)caller << 32) | hidden, RCU-published. */
struct uh_rules {
	u64 *keys;
	unsigned int count;
};

static struct uh_rules __rcu *uh_active;
static DEFINE_MUTEX(uh_write_lock);

/* Staging area for begin/commit transactions (write lock held). */
static u64 *uh_staging;
static unsigned int uh_staging_count;
static unsigned int uh_staging_cap;
static bool uh_in_txn;

static atomic_long_t uh_hidden_hits = ATOMIC_LONG_INIT(0);
static atomic_long_t uh_anomalies = ATOMIC_LONG_INIT(0);
static atomic_long_t uh_queries = ATOMIC_LONG_INIT(0);
static bool uh_hook_ok;
static struct proc_dir_entry *uh_proc;

static int uh_key_cmp(const void *a, const void *b)
{
	u64 ka = *(const u64 *)a;
	u64 kb = *(const u64 *)b;

	if (ka < kb)
		return -1;
	if (ka > kb)
		return 1;
	return 0;
}

static bool uh_is_hidden(uid_t caller, uid_t target)
{
	struct uh_rules *rules;
	u64 key = ((u64)caller << 32) | target;
	unsigned int lo, hi;
	bool found = false;

	rcu_read_lock();
	rules = rcu_dereference(uh_active);
	if (rules && rules->count) {
		lo = 0;
		hi = rules->count;
		while (lo < hi) {
			unsigned int mid = lo + (hi - lo) / 2;

			if (rules->keys[mid] < key)
				lo = mid + 1;
			else if (rules->keys[mid] > key)
				hi = mid;
			else {
				found = true;
				break;
			}
		}
	}
	rcu_read_unlock();
	return found;
}

struct uh_probe_data {
	bool masked;
};

static int uh_entry(struct kretprobe_instance *ri, struct pt_regs *regs)
{
	struct uh_probe_data *data = (struct uh_probe_data *)ri->data;
	uid_t caller = current_uid().val;
	uid_t target = (uid_t)regs->regs[0];

	data->masked = false;
	atomic_long_inc(&uh_queries);

	/* Never hide from root/system, never hide self, only app UIDs. */
	if (caller == 0 || caller == 1000 || current_fsuid().val == 0)
		return 0;
	if (target == caller)
		return 0;
	if (target % UH_PER_USER < UH_APPID_MIN)
		return 0;
	if (caller % UH_PER_USER < UH_APPID_MIN)
		return 0;
	if (target & UH_MASK_BIT)
		return 0;

	if (!uh_is_hidden(caller, target))
		return 0;

	regs->regs[0] = target | UH_MASK_BIT;
	data->masked = true;
	atomic_long_inc(&uh_hidden_hits);
	return 0;
}

static int uh_ret(struct kretprobe_instance *ri, struct pt_regs *regs)
{
	struct uh_probe_data *data = (struct uh_probe_data *)ri->data;

	if (data->masked && regs_return_value(regs)) {
		/*
		 * Should be unreachable: no user_struct exists for a
		 * masked UID.  We cannot drop the reference (free_uid
		 * is not exported on GKI <= 6.6), so count it and
		 * still answer "no such user".
		 */
		atomic_long_inc(&uh_anomalies);
		regs_set_return_value(regs, 0);
	}
	return 0;
}

static struct kretprobe uh_kretprobe = {
	.kp.symbol_name = "find_user",
	.entry_handler = uh_entry,
	.handler = uh_ret,
	.data_size = sizeof(struct uh_probe_data),
	.maxactive = 256,
};

/* ---- rule publication (write lock held) ---- */

static int uh_publish(u64 *keys, unsigned int count)
{
	struct uh_rules *new_rules, *old;
	unsigned int i, out;

	new_rules = kzalloc(sizeof(*new_rules), GFP_KERNEL);
	if (!new_rules)
		return -ENOMEM;

	if (count) {
		sort(keys, count, sizeof(u64), uh_key_cmp, NULL);
		/* Deduplicate in place. */
		out = 1;
		for (i = 1; i < count; i++) {
			if (keys[i] != keys[out - 1])
				keys[out++] = keys[i];
		}
		count = out;
		new_rules->keys = keys;
		new_rules->count = count;
	}

	old = rcu_dereference_protected(uh_active,
					lockdep_is_held(&uh_write_lock));
	rcu_assign_pointer(uh_active, new_rules);
	if (old) {
		synchronize_rcu();
		kfree(old->keys);
		kfree(old);
	}
	return 0;
}

static int uh_stage_add(uid_t caller, uid_t hidden)
{
	u64 *grown;

	if (uh_staging_count >= UH_MAX_RULES)
		return -ENOSPC;
	if (uh_staging_count == uh_staging_cap) {
		unsigned int cap = uh_staging_cap ? uh_staging_cap * 2 : 256;

		grown = krealloc(uh_staging, cap * sizeof(u64), GFP_KERNEL);
		if (!grown)
			return -ENOMEM;
		uh_staging = grown;
		uh_staging_cap = cap;
	}
	uh_staging[uh_staging_count++] = ((u64)caller << 32) | hidden;
	return 0;
}

static void uh_stage_reset(void)
{
	kfree(uh_staging);
	uh_staging = NULL;
	uh_staging_count = 0;
	uh_staging_cap = 0;
	uh_in_txn = false;
}

/* ---- /proc/uidhide ---- */

static int uh_proc_show(struct seq_file *m, void *v)
{
	struct uh_rules *rules;
	unsigned int count = 0;

	rcu_read_lock();
	rules = rcu_dereference(uh_active);
	if (rules)
		count = rules->count;
	rcu_read_unlock();

	seq_printf(m,
		   "uidhide hook=%d rules=%u queries=%ld hidden=%ld anomalies=%ld\n",
		   uh_hook_ok ? 1 : 0, count,
		   atomic_long_read(&uh_queries),
		   atomic_long_read(&uh_hidden_hits),
		   atomic_long_read(&uh_anomalies));
	return 0;
}

static int uh_proc_open(struct inode *inode, struct file *file)
{
	return single_open(file, uh_proc_show, NULL);
}

/*
 * Write protocol (one command per line, may batch many lines):
 *   begin            start a transaction (staging cleared)
 *   <caller> <hidden>  stage one rule (only inside a transaction)
 *   commit           publish staged rules atomically
 *   abort            drop staged rules
 *   clear            publish an empty rule set immediately
 */
static ssize_t uh_proc_write(struct file *file, const char __user *buf,
			     size_t count, loff_t *ppos)
{
	char *orig, *kbuf, *line;
	int ret = 0;

	if (count == 0 || count > 1024 * 1024)
		return -EINVAL;
	orig = kmalloc(count + 1, GFP_KERNEL);
	if (!orig)
		return -ENOMEM;
	if (copy_from_user(orig, buf, count)) {
		kfree(orig);
		return -EFAULT;
	}
	orig[count] = '\0';
	kbuf = orig;

	mutex_lock(&uh_write_lock);
	for (line = strsep(&kbuf, "\n"); line && !ret;
	     line = strsep(&kbuf, "\n")) {
		unsigned int caller, hidden;

		while (*line == ' ' || *line == '\t')
			line++;
		if (!*line || *line == '#')
			continue;
		if (!strcmp(line, "begin")) {
			uh_stage_reset();
			uh_in_txn = true;
		} else if (!strcmp(line, "commit")) {
			if (!uh_in_txn) {
				ret = -EINVAL;
				break;
			}
			ret = uh_publish(uh_staging, uh_staging_count);
			if (!ret) {
				uh_staging = NULL;
				uh_staging_count = 0;
				uh_staging_cap = 0;
				uh_in_txn = false;
			}
		} else if (!strcmp(line, "abort")) {
			uh_stage_reset();
		} else if (!strcmp(line, "clear")) {
			uh_stage_reset();
			ret = uh_publish(NULL, 0);
		} else if (sscanf(line, "%u %u", &caller, &hidden) == 2) {
			if (!uh_in_txn) {
				ret = -EINVAL;
				break;
			}
			ret = uh_stage_add(caller, hidden);
		} else {
			ret = -EINVAL;
		}
	}
	mutex_unlock(&uh_write_lock);
	kfree(orig);
	return ret ? ret : count;
}

static const struct proc_ops uh_proc_ops = {
	.proc_open = uh_proc_open,
	.proc_read = seq_read,
	.proc_write = uh_proc_write,
	.proc_lseek = seq_lseek,
	.proc_release = single_release,
};

static int __init uh_init(void)
{
	int ret;

	uh_proc = proc_create(UH_NAME, 0600, NULL, &uh_proc_ops);
	if (!uh_proc)
		return -ENOMEM;

	ret = register_kretprobe(&uh_kretprobe);
	if (ret) {
		/*
		 * Fail open: keep the module (and proc status) so the
		 * failure is visible, but hide nothing.  find_user may
		 * be inlined or renamed by LTO on some kernels.
		 */
		pr_warn("uidhide: register_kretprobe(find_user) failed: %d, hiding disabled\n",
			ret);
		uh_hook_ok = false;
		return 0;
	}
	uh_hook_ok = true;
	pr_info("uidhide: loaded, no rules yet (fail-open)\n");
	return 0;
}

static void __exit uh_exit(void)
{
	struct uh_rules *old;

	if (uh_hook_ok)
		unregister_kretprobe(&uh_kretprobe);
	proc_remove(uh_proc);

	mutex_lock(&uh_write_lock);
	uh_stage_reset();
	old = rcu_dereference_protected(uh_active,
					lockdep_is_held(&uh_write_lock));
	RCU_INIT_POINTER(uh_active, NULL);
	mutex_unlock(&uh_write_lock);
	if (old) {
		synchronize_rcu();
		kfree(old->keys);
		kfree(old);
	}
	pr_info("uidhide: unloaded\n");
}

module_init(uh_init);
module_exit(uh_exit);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("HMA-OSS-UIDhide");
MODULE_DESCRIPTION("Hide selected UIDs from selected callers via find_user argument masking");
