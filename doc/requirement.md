# vpn_route 需求文档

## 概述

macOS 上的 VPN 中国/国际流量分流工具。一个 shell 脚本，无外部依赖（除 dnsmasq）。

## 核心需求

1. **DNS 分流**：中国域名用国内 DNS 解析（获取国内 CDN 节点），其余用国际 DNS
2. **IP 路由分流**：中国 IP 段走物理网卡直连，其余走 VPN
3. **增量更新**：路由更新只增删变化条目，不全量重建
4. **OpenVPN 兼容**：处理 OpenVPN DNS 推送覆盖问题
5. **零依赖 setup**：全新 Mac 只需运行 setup + up 即可工作

## 数据源

- 中国 IP：APNIC delegated-apnic-latest
- 中国域名：felixonmars/dnsmasq-china-list

## 命令

- `setup` — 安装依赖（不需要 sudo）
- `up` — 启动分流
- `down` — 关闭分流
- `test` — 带自动校验的测试
- `status` — 状态查看
