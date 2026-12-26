# HMA-OSS-UIDhide

HMA-OSS Zygisk 模块 + 自研内核模块 **uidhide**：在 HMA 隐藏应用列表的基础上，
补上 UID 存在性这一条泄漏路径。

## 为什么需要

HMA 在框架层过滤包列表，但应用仍可绕过 PackageManager，直接问内核
「某个 UID 存在吗」：

```c
getpriority(PRIO_USER, uid)      // 存在返回优先级，不存在 -ESRCH
ioprio_get(IOPRIO_WHO_USER, uid) // 同上
setpriority / ioprio_set         // 同样经过 UID 查找
```

逐个扫 UID 就能反推出装了哪些应用。这四条路径在内核里都经过
`find_user(kuid_t)` 查 `user_struct`。

## 原理（uidhide，约 350 行原创实现）

- kretprobe 挂 `find_user`。入口处若调用者是被规则命中的 app、且目标 UID
  在它的隐藏名单里，就把 UID 参数加上 bit 30 掩码再让 `find_user` 执行。
  掩码后的 UID 从不存在对应的 `user_struct`（凭据里只有真实 UID），
  查找必然落空返回 NULL，上层得到 `-ESRCH`，与目标真的不存在无区别。
- 为什么改参数而不是改返回值：`find_user` 返回时对 `user_struct` 加了引用，
  调用方用 `free_uid()` 释放；而 `free_uid` 直到约 6.18 才导出给模块，
  GKI 5.10–6.6 上改返回值无法正确释放引用、每次查询都泄漏。改参数从源头
  不取引用。返回处理器仍做兜底：掩码查找若意外返回对象，强制改 NULL 并计数。
- 规则是 `(caller_uid, hidden_uid)` 对，排序数组 + 二分查找，RCU 发布，
  热路径无锁。经 `/proc/uidhide`（0600）以事务方式写入：
  `begin` → 每行一对 → `commit`，另有 `clear` / `abort`；读文件看状态计数。
- 白名单：root、system(1000)、调用者自身永不隐藏；只对 app UID
  （appid ≥ 10000，含多用户）生效。无规则 = 不隐藏（fail-open）；
  `find_user` 符号找不到时模块仍加载但不隐藏，状态里 `hook=0` 可见。

## 规则同步

`scripts/uidhide-sync.sh`（纯 shell + awk）：

1. 找 HMA / HMA-OSS 的 `config.json`（多个候选路径），解析
   `templates`（黑/白名单模板）与 `scope`（每 app 的 `applyTemplates`、
   `extraAppList`、`extraOppositeAppList`、`useWhitelist`）。
2. 用 `/data/system/packages.list` 把包名映射成 UID，按已检测到的
   Android 用户展开多用户 UID。
3. 算出 caller→hidden 对，校验后一个事务写入 `/proc/uidhide`。
   配置解析失败或规则超限时直接退出，**不动现有规则**（fail-safe）。

开机 `service.sh` 加载 KO 并同步一次，`boot-completed.sh` 再同步一次；
模块 Action 按钮手动重新同步并显示状态。改了 HMA 规则后点一下 Action 即可。

已知同步局限：`applyPresets` / `defaultConfig` 未实现（会打警告并忽略）；
隔离进程（isolated uid 99xxx）身份无法归属到宿主 app，其查询不受规则约束。

## 与 Tosya 的区别

思路参考了 [Tosya](https://github.com/Rouyashiki/Tosya)（内核层执行 HMA 规则），
但实现是独立重写的简化版：

| | Tosya | uidhide |
| --- | --- | --- |
| UID 隐藏 | callsite BL 改写 + 掩码 | kretprobe 参数掩码 |
| 包目录掩码（VFS） | 有 | **没有**（只做 UID） |
| 隔离进程归属 | commit_creds 打标 | 没有 |
| 规则通道 | Generic Netlink 事务 | /proc 事务 |
| 同步程序 | 编译型 daemon 监听 | shell+awk，开机/Action 同步 |

即：本项目只堵 UID 存在性查询，`/data/user/0/<pkg>` 等目录枚举泄漏不在范围内。

## 构建

KO 必须用与设备同 KMI 的 GKI 内核头文件编译（CI 已配置 DDK 矩阵，
android12-5.10 … android15-6.6）：

```sh
# CI: push 或打 tag 后 Actions 自动编 6 个 KMI 并打包 dist/HMA-OSS-UIDhide.zip
# 本地 DDK 容器内:
KMI=android14-6.1 sh ./build-ko.sh   # -> ko/uidhide-android14-6.1-arm64.ko
sh ./build.sh                        # 打包刷机 zip（ko/ 里须有 KO）
```

## 刷机

刷打包好的 zip，重启。安装时自动检测 KMI；无匹配 KO 时 HMA 照常安装，
仅 UID 隐藏不生效。仅 arm64。

## 风险

- 内核模块未经真机验证前请谨慎：kretprobe 在个别 LTO 内核上可能因
  `find_user` 内联/改名注册失败（此时 fail-open，不隐藏但也不影响系统）。
- 规则写错最多让某些 app 查不到某些 UID，不影响被隐藏 app 本身运行；
  `echo clear > /proc/uidhide` 可立即清空。
- 与同样 hook `find_user` 的模块（如 fgetpriority 类）不要同时使用。

## 致谢

- HMA-OSS: frknkrc44（本仓库保留其模块文件）
- 思路参考: Rouyashiki/Tosya（未使用其代码）
