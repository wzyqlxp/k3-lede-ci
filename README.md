# Phicomm K3 (bcm53xx) — Lean LEDE GitHub Actions 云编译

针对斐讯 K3（BCM4709 / BCM4366C0，bcm53xx 平台）的 OpenWrt 自动构建仓库。
点一次 `workflow_dispatch` 即出 `.trx` 并自动发布 Release。

源码：[`coolsnowwolf/lede`](https://github.com/coolsnowwolf/lede)（默认 `master`，可一键回退 `20251001`）。

---

## 1. 快速开始

```bash
# 手动触发（推荐用 gh cli）
gh workflow run build.yml \
  -f source_ref=master \
  -f create_release=true \
  -f enable_tailscale=true \
  -f ssh_debug=false
```

或网页：**Actions → Build-K3-Firmware → Run workflow**。

首次推送后，若仓库设置里要求人工批准，需在 Actions 页面点一次 **Approve**。

### 输入参数

| 参数 | 默认 | 说明 |
|---|---|---|
| `source_ref` | `master` | LEDE 分支 / tag / commit。`master` = kernel 6.18 + apk + firewall4；`20251001` = kernel 6.6 + opkg + firewall3 |
| `create_release` | `true` | 发布 Release（标记为 Latest，保留最近 5 个） |
| `upload_artifact` | `true` | 上传 Actions artifact（保留 5 天） |
| `enable_tailscale` | `true` | 是否编入 `tailscale` + LuCI 面板 |
| `uart1_fix` | `false` | 仅当固件起来后 `ls /dev/ttyS1` 为空时才打开 |
| `ssh_debug` | `false` | 开 tmate（仅仓库 owner 可连），用于调试编译失败；需先在 GitHub 账号注册公开 SSH key |

---

## 2. 目录结构

```
.
├── .github/workflows/build.yml   # 工作流：清盘 → 依赖 → 拉源 → DIY → 门禁 → 编译 → Release
├── diy-part1.sh                  # feeds 更新前：钉 luci 分支、加第三方源
├── diy-part2.sh                  # feeds 更新后：默认 IP/主机名、屏幕驱动修复、uci 默认值、安装 k3portal
├── seed.config                   # 精简种子配置，make defconfig 自动补依赖
├── files/                        # 由 diy-part2.sh 拷进 package/base-files/files/
│   ├── etc/config/k3portal       # 门户状态判定配置（auth_cidr 默认 10.20.132.0/24）
│   ├── etc/init.d/k3portalwatch  # 状态轮询服务（只观测，不改防火墙）
│   ├── etc/uci-defaults/99-phicomm-k3-portal  # LAN IPv6 关闭、WAN DNS 透传等默认值
│   ├── usr/libexec/k3portal-lib.sh / k3portal-watch
│   ├── usr/bin/k3portal          # 诊断命令
│   └── usr/sbin/dropbear         # 打过 ident 补丁的 dropbear；不归属 base-files，
│                                 # diy-part2.sh 改放到 lede/files/ 由 prepare_rootfs 覆盖
├── patches/                      # 已逐条验证过的补丁（diy-part2.sh 会拷进包里）
│   ├── 000-infocenter-uaf.patch  # k3screenctrl 段错误修复
│   ├── 020-port-sh-dsa.patch     # DSA 端口状态修复
│   ├── 030-host-sh-fw4.patch     # firewall4 下 iptables 缺失时的降级
│   └── 906-BCM5301x-uart1.patch  # 可选：uart1/ttyS1 内核修复
└── tools/smoke-test.sh           # 本地用 mock 目录树验证两份脚本
```

`lede/` 源码目录不入库，由工作流 clone 到 `./lede`。

---

## 3. 关键设计决策（都有实测依据，不是拍脑袋）

### 3.1 闭源无线：没有 `wl_apsta`，用的是 `brcmfmac` + 官方固件

网上常说 K3 要「博通闭源 `wl` 驱动」，这是个误解，需要澄清：

- Lean 的 `package/kernel/broadcom-wl/Makefile` 里 `DEPENDS:=@(TARGET_bcm47xx||TARGET_bcm63xx)`，
  并且 `PKG_SOURCE` 只带 `mipsel`/`mips` 的哈希，**没有 ARM 的产物**；
- K3 是 **ARM Cortex-A9 + BCM4366C0（PCIe）**，闭源 `wl.ko` 在这个平台上根本不可用；
- 真正生效的「闭源无线」是 **`kmod-brcmfmac` + 博通签名固件 `brcmfmac4366c-pcie.bin`**，
  Lean 用 `package/lean/k3-firmware`（包名 `k3wifi`）把它塞进固件。

K3 的 profile 本来就是这么配的：

```make
DEVICE_PACKAGES := $(IEEE8021X) kmod-brcmfmac k3wifi $(USB3_PACKAGES) k3screenctrl
```

`IEEE8021X` 展开为 `wpad-openssl`。所以本仓库**保留 `k3wifi` 与 `kmod-brcmfmac`**，
你要的「闭源无线稳定性」正是靠这条链而不是 `wl`。

> 额外可选：社区里有换 `brcmfmac4366c-pcie.bin.69027` / `ac88u_20` 等固件版本提升吞吐的做法。
> 需要的话在 `diy-part1.sh` 里加一句 `wget` 覆盖 `package/lean/k3-firmware/files/` 即可，
> 默认不动它——官方 blob 最稳。

### 3.2 屏幕驱动：选 lwz322 分支，删掉 Lean 的重复实现

Lean 里存在**两套同功能、互相冲突**的实现（issue
[#13846](https://github.com/coolsnowwolf/lede/issues/13846) /
[#13847](https://github.com/coolsnowwolf/lede/issues/13847)，coolsnowwolf 本人确认）：

| 位置 | 包名 | 特点 |
|---|---|---|
| `package/lean/k3screenctrl` | `k3screenctrl` | updateing 0.10，5 屏，无 OUI/流量/天气 |
| `feeds/packages/utils/phicomm-k3screenctrl` | `phicomm-k3screenctrl` | lwz322，7 屏 + OUI 图标 + 主机流量 + 天气 |

而 `feeds/luci/.../luci-app-k3screenctrl` 的依赖是 `+phicomm-k3screenctrl`。
两个都选会同时写入 `/usr/bin/k3screenctrl` 与 `/etc/init.d/k3screenctrl` → 文件冲突 + init 损坏。

**本仓库的选择**：保留 `phicomm-k3screenctrl` + `luci-app-k3screenctrl`，
并由 `diy-part2.sh` 从 `target/linux/bcm53xx/image/Makefile` 的 `DEVICE_PACKAGES` 里
**删掉 `k3screenctrl`**（保留 `k3wifi`、`kmod-brcmfmac`）。

### 3.3 屏幕为什么"编译了但菜单消失"——两个隐藏硬依赖

`phicomm-k3screenctrl` 的 `DEPENDS` 里有：

```
+@KERNEL_DEVMEM +@BUSYBOX_CONFIG_ARPING
```

而 `target/linux/generic/config-6.18` 默认是 `# CONFIG_DEVMEM is not set`。
**不显式打开 `CONFIG_KERNEL_DEVMEM=y`，整个包在 menuconfig 里直接被隐藏**——
这就是论坛上大量「编译了固件但没有屏幕菜单」的根因。
`seed.config` 里显式写了这些行，工作流还在 `make defconfig` 之后做了门禁校验。

注意：`BUSYBOX_CONFIG_*` 只在 `CONFIG_BUSYBOX_CUSTOM=y` 时才会被 Kconfig 定义
（否则只有 `BUSYBOX_DEFAULT_*`，而 `DEFAULT_ARPING` 默认是 n），所以
`CONFIG_BUSYBOX_CUSTOM=y` 必须一起打开，跳过它同样会让屏幕包从菜单消失。

`/sys/class/gpio` 路径由 `generic/config-6.18` 的 `GPIO_SYSFS=y` + `GPIO_SYSFS_LEGACY=y` 保障
（旧的全局 GPIO 编号可用，`k3screenctrl` 依赖它复位屏幕）。

### 3.4 三个已验证的补丁

| 补丁 | 问题 | 依据 |
|---|---|---|
| `000-infocenter-uaf.patch` | `src/infocenter.c` 先 `free(out)` 再解引用 `*stopped_at`（而它指向那块已释放的 buffer）→ **use-after-free**，这正是手动跑 `k3screenctrl` 报 `Segmentation fault` 的原因 | 逐行核对 `lwz322/k3screenctrl@d8896cfa` 与 `@a2b0678`，两版都没修 |
| `020-port-sh-dsa.patch` | `port.sh` 用 `swconfig dev switch0 ...`，bcm53xx 自 21.02 转 DSA 后该命令不存在 | 实跑 `patch --dry-run` + 应用后 `sh -n` 通过 |
| `030-host-sh-fw4.patch` | `host.sh` 用 `iptables -N/-I FORWARD` 做每主机流量统计；firewall4 镜像可能不带 iptables | 同上 |

补丁在 `diy-part2.sh` 里**先做 `patch --dry-run` 预检**（对真实上游文件），
不匹配就跳过并打 WARN，避免 90 分钟后才在编译期炸掉。

关于 `ttyS1`：Lean 曾在 5.4 用 `906-BCM5301x-uart1.patch` 删掉 uart1 的 `pinctrl-0`，
因为当时 `ns-pinmux` 映射失败导致 `/dev/ttyS1` 不注册（issue
[#8279](https://github.com/coolsnowwolf/lede/issues/8279)）。
**6.18 上 `bcm-ns.dtsi` 的 uart1 已正确带 `pinctrl-0`，pin controller 在 `0x1800c1c0`，资源正常**，
所以该补丁默认关闭，只有 `uart1_fix=true` 才打。

### 3.5 Turbo ACC：25.12 上不存在，用等价能力替代

`luci-app-turboacc` 在 `luci;openwrt-25.12` 分支**已经没有了**（我遍历过整个 25.12 tree），
而且它的 FastPath 引擎是 firewall3 实现，在 firewall4/nftables 上不工作。

**替代方案**（`seed.config` + `diy-part2.sh` 的 uci-defaults）：

| 能力 | 落地 |
|---|---|
| 软件 flow offloading | `kmod-nft-offload`，默认 `firewall.@defaults[0].flow_offloading=1` |
| TCP BBR | `kmod-tcp-bbr`，可 `sysctl net.ipv4.tcp_congestion_control=bbr` 开启 |
| 硬件 offloading | 不适用（BCM4709 无此能力，`flow_offloading_hw=0`） |

如果你确实需要 Turbo ACC 面板，用 `source_ref=20251001`
（`diy-part1.sh` 会自动把 luci 钉到 `openwrt-23.05`，那个分支有 `luci-app-turboacc`）。

### 3.6 为什么 `diy-part1.sh` 要重写 luci 那一行

`master` 的 `feeds.conf.default` 默认是 `luci;openwrt-25.12`，而 `20251001` 是
`luci;openwrt-23.05`。构建错分支会导致 LuCI 与固件框架不匹配（菜单/协议包全废）。
脚本按 `SOURCE_REF` 自动选分支，并且是幂等的（连跑两次只有一行 luci）。

另外，`scripts/feeds` 扫描用的是 `find -mindepth 1 -maxdepth 5`，
**根目录就是 Makefile 的单包仓库（如 `lwz322/k3screenctrl`）不能当 feed 用**，
必须 clone 到 `package/`。所以第三方源这里只用真正的多包 feed。

### 3.7 公司网络认证页透传（k3portal）

公司网络首次连入会被网关劫持到认证页（钉钉扫码）。K3 **不做任何重定向、代理或伪造**：
下游设备（电脑/手机）的 HTTP 请求经 NAT 出去，公司网关对未认证源 IP 返回 302 到它的 portal，
下游设备自己的浏览器就会渲染真实的认证页（含动态二维码/JS），扫码后正常回跳。

K3 上只装了状态观测服务 `k3portal-watch`，按用户规则判定：

| WAN IPv4 | 状态 | 含义 |
|---|---|---|
| 在 `k3portal.main.auth_cidr`（默认 `10.20.132.0/24`）内 | `authorized` | 已认证，正常上网 |
| 不在该网段（含未拿到 IP） | `portal` / `pending` | 网关会劫持下游 HTTP 到公司 portal |

它不是门控逻辑：状态判定只写 `/tmp/k3portal.state`、打日志、供 `k3portal status` 查看，
**不参与转发，也不影响认证页透传**。改网段只需在 LuCI/命令行改一个 UCI 值：

```sh
uci set k3portal.main.auth_cidr='10.20.132.0/24'
uci commit k3portal
k3portal status
```

`99-phicomm-k3-portal` 还做了几件保证透传的事：关闭 LAN IPv6（防止下游走 IPv6 绕过门户）、
WAN 使用公司 DNS（`peerdns=1`，不写自定义 DNS）、`wan6` 设为 `none`、
关闭 dnsmasq `rebind_protection`（公司 portal 域名常解析到内网地址，否则会被拒绝解析）。

**注意**：
- 认证绑定对象取决于公司实现。NAT 下公司只看到 K3 的 WAN MAC，认证状态对整个 K3 生效，
  下游设备共享这一放行状态；若 IT 要求每台下游设备独立认证，需要改成桥接/AP 模式（K3 关 DHCP/NAT）。
- 下游访问 HTTPS 或 HSTS 站点时门户可能不弹，可用系统 CNA 探测或手动打开一个 HTTP 站点触发。
- 下游客户端若开 DoH/VPN/代理/自身 IPv6，可能绕过或无法加载门户，认证时需关闭。
- 认证期间建议停用 Tailscale（出口节点/子网路由会干扰门户）。

验收：下游打开 `http://neverssl.com` → 出现公司真实认证页 → 钉钉扫码 → 页面回跳；
`k3portal status` 的 `state` 从 `portal` 变为 `authorized`（WAN 拿到 `10.20.132.x`）。

---

## 4. 固件内容

| 类别 | 包 |
|---|---|
| 平台 | `bcm53xx/generic` / `phicomm_k3`，squashfs，输出 `.trx` |
| 屏幕 | `phicomm-k3screenctrl` + `luci-app-k3screenctrl`（7 屏、OUI 图标、无 key 天气） |
| 中文 | `luci-i18n-base-zh-cn`、`CONFIG_LUCI_LANG_zh_Hans=y` |
| 网络 | `luci-app-upnp`（miniupnpd）、`luci-app-ddns`（含 aliyun/dnspod 脚本）、`luci-app-wol` |
| 加速 | `kmod-nft-offload`、`kmod-tcp-bbr` |
| VPN | `tailscale` + LuCI 面板 |
| 无线 | `kmod-brcmfmac` + `k3wifi`(4366c blob) + `wpad-openssl` |
| 公司门户 | `k3portal`（WAN IPv4 状态观测 + `k3portal status`，不做任何 HTTP 改写） |

**默认值**：LAN `192.168.2.1`、主机名 `Phicomm-K3`、时区 `CST-8`、界面中文、
屏幕 30s 熄屏 / 2s 刷新 / 关天气（免 API key）、`k3portal` 认证网段 `10.20.132.0/24`。

**体积**：K3 的 `firmware` 分区是 `0x7C00000`（124 MiB）。工作流会 `stat` 校验 `.trx` 大小，
超限直接失败并提示关掉 `enable_tailscale`（Tailscale 的静态 Go 二进制是大头）。

---

## 5. 刷机

1. 首次从原厂/梅林固件过来：`CFE + TFTP` 刷。
2. 已在 OpenWrt：LuCI 里上传 `.trx` 升级，**首次不要保留配置**（LAN 段变了）。
3. 刷完访问 `http://192.168.2.1`，用户名 `root`，默认密码 `password`（Lean 默认哈希）。
   **第一时间改密码**。

### 验收清单

- [ ] LAN 拿到 `192.168.2.x`
- [ ] 主机名 `Phicomm-K3`
- [ ] 界面为中文
- [ ] `服务 → 屏幕` 存在；`k3screenctrl -t` 能打印；7 屏可切换；30s 后熄屏
- [ ] `dmesg | grep brcmfmac` 可见 4366c 固件加载，2.4G/5G 两个 radio 可用
- [ ] `tailscale status` 能拉起登录链接
- [ ] 屏幕端口图标与实际插拔一致（DSA 补丁生效）
- [ ] UPnP / DDNS / WOL 菜单可用
- [ ] WAN 接公司网拿到非 `10.20.132.x` 地址时，下游打开 HTTP 站点出现公司认证页并可扫码
- [ ] 认证后 `k3portal status` 显示 `authorized`（WAN 拿到 `10.20.132.x`），下游正常上网

若屏幕不亮：`ls /dev/ttyS1`。**没有这个设备**才用 `uart1_fix=true` 重编。

---

## 6. 本地验证

```bash
# 语法
bash -n diy-part1.sh && bash -n diy-part2.sh

# 工作流 YAML
python -c "import yaml;yaml.safe_load(open('.github/workflows/build.yml'))"

# 用 mock 目录树跑两份脚本（含幂等性、失败路径、UART1_FIX）
bash tools/smoke-test.sh
```

`tools/smoke-test.sh` 覆盖原有 24 项断言以及 k3portal 文件安装、脚本语法、CIDR 判定、
默认值与"无 HTTP 拦截规则"检查，全部通过后再推 CI，能省掉一整轮 2 小时的失败编译。

---

## 7. 排错

| 症状 | 处理 |
|---|---|
| Upstream-Check 报 `could not create workflow dispatch event: HTTP 403: Resource not accessible by integration`（日志标题常被误看成「编译失败」，实际 build.yml 根本没被触发） | 调度方工作流缺少 `actions: write`。`.github/workflows/upstream-check.yml` 的 `permissions` 需包含 `contents: read` + `actions: write`；补上后手动跑一次 Upstream-Check 验证。不需要 PAT / GitHub App，也不用改仓库默认权限 |
| 门禁 `GATE FAILED` | 看日志里打印的 `.config` 相关行；通常是上游改了包名/符号 |
| `make defconfig` 后没有 `luci-app-k3screenctrl` | 一定是 `KERNEL_DEVMEM`/`ARPING` 没打开，看门禁输出 |
| patch 预检 WARN | 上游改了脚本，补丁自动跳过（编译继续），屏幕部分功能可能缺失 |
| 编译 OOM / 随机失败 | 工作流已自动回退 `make -j1 V=s`；再失败用 `ssh_debug=true` 进去看 |
| `Error: No public SSH keys registered with ...` | `ssh_debug=true` 要求该账号在 GitHub 注册过公开 SSH key。到 [Settings → SSH and GPG keys](https://github.com/settings/keys) 添加，或改用 `ssh_debug=false` 重新触发（工作流的 preflight 会在早期直接失败并提示） |
| 镜像超过 124 MiB | `enable_tailscale=false` 重编 |
| 磁盘不足 | 已做两道清理；仍不足时把 `large-packages` 也打开 |
| 下游打不开公司门户页 | 用 `k3portal status` 看状态；确认下游没开 DoH/VPN/IPv6；用 HTTP 站点触发（HTTPS/HSTS 可能不弹） |
| `k3portal` 状态一直 `pending` | WAN 没拿到合法 IPv4，检查 DHCP/网线；`k3portal` 只观测，不影响转发 |
| 认证网段变了 | `uci set k3portal.main.auth_cidr='<新CIDR>' && uci commit k3portal`，5 秒内生效 |

---

## 8. Credits

[coolsnowwolf/lede](https://github.com/coolsnowwolf/lede) ·
[lwz322/k3screenctrl](https://github.com/lwz322/k3screenctrl) ·
[lwz322/luci-app-k3screenctrl](https://github.com/lwz322/luci-app-k3screenctrl) ·
[updateing/k3screenctrl](https://github.com/updateing/k3screenctrl) ·
[tokisaki-galaxy/luci-app-tailscale-community](https://github.com/tokisaki-galaxy/luci-app-tailscale-community)

## License

MIT（脚本部分）。集成的软件各自遵循其原始许可（GPL-2.0 / GPL-3.0 / Apache-2.0 等）。
