# vpn_route - macOS VPN 中国/国际流量分流

在 VPN 全局代理的基础上，将中国流量走物理网卡直连，其余走 VPN。

## 适用场景

- 物理网络出口为**中国 IP**（如回国隧道、国内宽带）
- VPN 出口为**海外 IP**（如 OpenVPN 连接韩国/日本/美国节点）
- 希望访问中国网站（bilibili、腾讯视频等）不被 CDN 调度到海外节点，不触发地域封锁

## 工作原理

```
┌─────────────┐
│   应用程序    │
└──────┬──────┘
       │ DNS 查询
       ▼
┌─────────────┐     中国域名 → 119.29.29.29（国内 DNS）
│   dnsmasq   │     其余域名 → 8.8.8.8（国际 DNS）
│  127.0.0.1  │
└──────┬──────┘
       │ 解析出 IP
       ▼
┌─────────────┐     中国 IP  → 物理网卡（en0/en1）→ 中国出口
│   路由表     │     其余 IP  → VPN（utun）→ 海外出口
│ ~8800 条静态 │
└─────────────┘
```

**两层分流：**

1. **DNS 分流**（dnsmasq）：中国域名用国内 DNS 解析，拿到国内 CDN 节点 IP
2. **IP 路由分流**（静态路由）：中国 IP 段走物理网卡直连，其余走 VPN

## 技术细节

- 中国 IP 列表来自 [APNIC](https://ftp.apnic.net/stats/apnic/delegated-apnic-latest)，约 8800 条 CIDR
- 中国域名列表来自 [dnsmasq-china-list](https://github.com/felixonmars/dnsmasq-china-list)，约 7 万条
- macOS 路由表使用 [radix tree](https://en.wikipedia.org/wiki/Radix_tree)，查找复杂度 O(32)，与条目数无关
- 路由更新采用增量 diff，只增删变化的条目
- 全球 BGP FIB 有 100 万+ 条路由，8800 条完全不是问题

## 快速开始

```bash
# 1. 安装依赖（不需要 sudo）
./split-routing.sh setup

# 2. OpenVPN 配置加一行（防止 VPN 覆盖 DNS）
#    在 .ovpn 文件中添加：
#    pull-filter ignore "dhcp-option DNS"

# 3. 启动分流
sudo ./split-routing.sh up

# 4. 验证
sudo ./split-routing.sh test
```

## 命令

| 命令 | 权限 | 说明 |
|------|------|------|
| `./split-routing.sh setup` | 普通用户 | 安装依赖（Homebrew + dnsmasq） |
| `sudo ./split-routing.sh up` | root | 启动分流 |
| `sudo ./split-routing.sh down` | root | 关闭分流，恢复原状 |
| `sudo ./split-routing.sh test` | root | 测试分流效果（带自动校验） |
| `sudo ./split-routing.sh status` | root | 查看当前状态 |

## 前置要求

- macOS（支持 Apple Silicon 和 Intel）
- OpenVPN 客户端（如 OpenVPN Connect）
- 物理网络有中国出口 IP

### OpenVPN DNS 配置

**必须**在 `.ovpn` 配置文件中添加：

```
pull-filter ignore "dhcp-option DNS"
```

原因：OpenVPN Connect 会将服务端推送的 DNS 写入系统配置，覆盖我们设置的 dnsmasq（127.0.0.1）。这行配置让客户端忽略服务端的 DNS 推送。

## 更新中国 IP 列表

重新运行 `sudo ./split-routing.sh up` 即可。脚本会：

1. 下载最新 APNIC 列表
2. 与已有路由做 diff
3. 只增删变化的条目（通常每天变化 < 10 条）

APNIC 列表每日更新，但中国 IP 段变化极慢，偶尔跑一次即可。

## 文件说明

```
vpn_route/
├── README.md              # 本文件
└── split-routing.sh       # 分流脚本（一切都在这里）
```

⚠️ **系统影响**：`up` 命令会修改系统 DNS（指向 127.0.0.1 dnsmasq）、添加约 8800 条静态路由，并将状态写入 `/etc/split-routing/`。`down` 命令会恢复原始 DNS 并清理路由。

运行时生成的状态文件在 `/etc/split-routing/`：

```
/etc/split-routing/
├── cn_ips.txt             # APNIC 中国 IP CIDR 列表
├── cn_routes_active.txt   # 当前已添加的路由（用于增量更新和 down 清理）
├── orig-dns.txt           # 原始 DNS 备份（down 时恢复）
└── net-service.txt        # 网络服务名（down 时恢复 DNS 用）
```

## 故障排查

### DNS 没生效（系统 resolver 不是 127.0.0.1）

```bash
scutil --dns | head -8
```

如果显示的不是 127.0.0.1，检查 OpenVPN 配置是否加了 `pull-filter ignore "dhcp-option DNS"`。

### 中国网站地域封锁

大概率是 DNS 问题——网站的 CDN 根据 DNS 解析结果分配节点。确保系统 DNS 走 dnsmasq。

### dnsmasq 未运行

```bash
ps aux | grep dnsmasq
# 如果没有进程，手动启动：
brew services restart dnsmasq
```

## License

MIT
