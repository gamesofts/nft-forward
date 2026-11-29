# nft-forward

基于 Linux `nftables`（DNAT + MASQUERADE）的 TCP/UDP 双栈端口转发管理工具。

## 核心特性

- **原生 `map` / `set` 查表与定向 SNAT**：使用 `nftables` `map` 执行端口到目标的 DNAT 映射，并通过 `set` 限定 `postrouting` 源地址转换（`masquerade`）范围——仅对本工具转发的流量做源地址改写以保证回程路由经过本机，避免全局 `masquerade` 影响机器上其他业务的源 IP。
- **规则表隔离，不破坏现有防火墙**：所有规则均位于独立表 `ip nft_forward4` 与 `ip6 nft_forward6`，不会 flush 全局规则集，也不覆盖 `ufw`、`firewalld` 或自定义 `nftables` 规则。`status` 会自动检测限制性 `FORWARD` 链策略并给出提示。
- **高乱序 NAT 防护**：自动启用 `nf_conntrack_tcp_be_liberal=1` 与 `nf_conntrack_tcp_ignore_invalid_rst=1`（Linux 5.15+），并在 `prerouting`（`mangle` 优先级）丢弃非回环接口的 `ct state invalid` TCP/UDP 包（不影响 `lo` 与 ICMP/ICMPv6），避免乱序断流及无效包泄漏至本地协议栈。
- **TCP MSS 自动钳制**：在 `forward` 链对 DNAT 流量的 `SYN`/`SYN+ACK` 按出口路由 MTU 自动设置 MSS（`tcp option maxseg size set rt mtu`），避免隧道、PPPoE 或跨境链路上的 PMTUD 黑洞。
- **IPv4/IPv6 双栈与 RA 保护**：每条规则同时转发 TCP 与 UDP，遵循同族转发（IPv4 → IPv4，IPv6 → IPv6），支持 `add-dual` 同端口双栈配置。启用 IPv6 转发前自动将网卡 `accept_ra` 从 `1` 改为 `2`，防止开启转发后丢失默认路由。
- **CLI 与交互式管理**：提供完整命令行子命令及中文交互菜单，通过 `systemd` 管理服务生命周期与开机自启；卸载时支持 `--keep-config`，且不卸载 `nftables` 软件包或回滚系统内核参数。

## 安装

需要 `root` 权限与 `systemd`；若系统未安装 `nftables`，安装时会自动通过 `apt`、`dnf`、`yum`、`apk` 或 `pacman` 安装。

```bash
curl -fsSL https://raw.githubusercontent.com/gamesofts/nft-forward/main/nft-forward.sh -o nft-forward.sh
chmod +x nft-forward.sh
sudo ./nft-forward.sh install
```

安装完成后会将脚本部署到 `/usr/local/sbin/nft-forward`，并注册启用 `nft-forward.service`。

## 用法

直接运行 `sudo nft-forward`（或 `sudo nft-forward menu`）可进入交互式管理菜单；也可直接使用命令行子命令：

```bash
# 同端口转发（TCP + UDP）
sudo nft-forward add 443 203.0.113.20

# 异端口转发
sudo nft-forward add 8443 203.0.113.20 443

# IPv6 转发
sudo nft-forward add 8443 2001:db8::20 443

# 同端口双栈转发
sudo nft-forward add-dual 8443 203.0.113.20 2001:db8::20 443

# 查看规则与运行状态
sudo nft-forward list
sudo nft-forward status

# 删除规则（默认同时删除 IPv4 与 IPv6，可指定 4 或 6）
sudo nft-forward del 8443
sudo nft-forward del 8443 4
```

### 命令参考

| 命令 | 说明 |
| :--- | :--- |
| `nft-forward` / `menu` | 进入交互式管理菜单 |
| `nft-forward install` | 安装脚本并配置 `systemd` 开机自启 |
| `nft-forward add <监听端口> <目标IP> [目标端口]` | 添加或更新单栈（IPv4/IPv6）规则，默认目标端口同监听端口 |
| `nft-forward add-dual <监听端口> <目标IPv4> <目标IPv6> [目标端口]` | 添加或更新同端口双栈规则 |
| `nft-forward del <监听端口> [4\|6\|all]` | 删除规则（别名：`delete`、`rm`） |
| `nft-forward list` | 列出已保存的转发规则（别名：`ls`） |
| `nft-forward apply` | 重新加载并应用配置文件中的规则（别名：`reload`） |
| `nft-forward flush` | 清除当前生效的 nftables 规则，保留配置文件 |
| `nft-forward clear` | 清空配置文件并清除当前生效的规则 |
| `nft-forward start \| stop \| restart` | 启动 / 停止 / 重启 `nft-forward.service` |
| `nft-forward enable \| disable` | 开启 / 关闭开机自启 |
| `nft-forward status` | 输出版本、内核参数、服务状态、规则表及 `FORWARD` 策略检测 |
| `nft-forward logs [行数]` | 查看 `journalctl` 服务日志（默认 100 行，别名：`log`） |
| `nft-forward uninstall [--keep-config]` | 卸载工具与服务（可选保留配置文件） |
| `nft-forward version` | 查看版本号 |
| `nft-forward help` | 显示帮助信息 |

## 路径与规则表

- 可执行文件：`/usr/local/sbin/nft-forward`
- 配置文件：`/etc/nft-forward.conf`（制表符分隔，权限 `0600`）
- 服务单元：`/etc/systemd/system/nft-forward.service`
- nftables 表：`ip nft_forward4`、`ip6 nft_forward6`
