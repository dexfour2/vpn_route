#!/bin/bash
# split-routing.sh - macOS 中国/国际流量分流
#
# 在 VPN 全局代理的基础上，将中国流量走物理网卡直连，其余走 VPN。
# 适用场景：物理网络出口为中国 IP，VPN 出口为海外 IP。
#
# 组件：
#   - 静态路由：中国 IP CIDR → 物理网卡网关（~8800 条，radix tree O(32) 查找）
#   - dnsmasq：中国域名 → 国内 DNS，其余 → 国际 DNS
#
# 前置要求：
#   - OpenVPN 配置需加: pull-filter ignore "dhcp-option DNS"
#
# 用法：
#   ./split-routing.sh setup        # 首次：安装依赖（不需要 sudo）
#   sudo ./split-routing.sh up      # 启动分流
#   sudo ./split-routing.sh down    # 关闭分流
#   sudo ./split-routing.sh test    # 测试效果
#   sudo ./split-routing.sh status  # 查看状态

set -eo pipefail

# ---- 配置 ----
STATE_DIR="/etc/split-routing"
CN_IPS_FILE="$STATE_DIR/cn_ips.txt"
CN_ROUTES_FILE="$STATE_DIR/cn_routes_active.txt"
CN_DOMAINS_URL="https://raw.githubusercontent.com/felixonmars/dnsmasq-china-list/master/accelerated-domains.china.conf"
CN_IPS_URL="https://ftp.apnic.net/stats/apnic/delegated-apnic-latest"
CN_DNS="119.29.29.29"

# Homebrew 路径（detect_brew 会更新）
BREW=""
BREW_PREFIX=""
DNSMASQ_CONF=""
DNSMASQ_CN_DIR=""
DNSMASQ_CN_CONF=""
DNSMASQ_BIN=""

# ---- 颜色 ----
ok()   { echo -e "\033[0;32m✅ $1\033[0m"; }
warn() { echo -e "\033[1;33m⚠️  $1\033[0m"; }
fail() { echo -e "\033[0;31m❌ $1\033[0m"; }
info() { echo -e "\033[0;36mℹ️  $1\033[0m"; }

# ---- 检查 root ----
check_root() {
    [ "$(id -u)" -eq 0 ] || { fail "需要 sudo 权限"; exit 1; }
}

# ---- 检测 Homebrew 路径 ----
detect_brew() {
    if [ -x /opt/homebrew/bin/brew ]; then
        BREW="/opt/homebrew/bin/brew"
        BREW_PREFIX="/opt/homebrew"
    elif [ -x /usr/local/bin/brew ]; then
        BREW="/usr/local/bin/brew"
        BREW_PREFIX="/usr/local"
    else
        return 1
    fi

    DNSMASQ_CONF="$BREW_PREFIX/etc/dnsmasq.conf"
    DNSMASQ_CN_DIR="$BREW_PREFIX/etc/dnsmasq.d"
    DNSMASQ_CN_CONF="$DNSMASQ_CN_DIR/cn-domains.conf"
    DNSMASQ_BIN="$BREW_PREFIX/opt/dnsmasq/sbin/dnsmasq"
}

# ---- 安装依赖（不需要 sudo）----
cmd_setup() {
    if [ "$(id -u)" -eq 0 ]; then
        fail "setup 不要用 sudo！直接运行: $0 setup"
        exit 1
    fi

    echo "📦 安装分流依赖..."
    echo ""

    # Homebrew
    if ! detect_brew; then
        info "安装 Homebrew..."
        NONINTERACTIVE=1 /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
        detect_brew || { fail "Homebrew 安装失败"; exit 1; }
        ok "Homebrew 已安装"
    else
        ok "Homebrew 已存在 ($BREW)"
    fi

    # dnsmasq
    if ! "$BREW" list dnsmasq &>/dev/null; then
        info "安装 dnsmasq..."
        "$BREW" install dnsmasq
        ok "dnsmasq 已安装"
    else
        ok "dnsmasq 已存在，跳过"
    fi

    echo ""
    warn "请确保 OpenVPN 配置文件(.ovpn)中包含以下行："
    echo '  pull-filter ignore "dhcp-option DNS"'
    echo "  这防止 VPN 覆盖本地 DNS 设置。"
    echo ""
    ok "依赖安装完成！运行 'sudo $0 up' 启动分流。"
}

# ---- 检测网络接口 ----
detect() {
    # 物理网卡
    local line=$(/usr/sbin/netstat -rn -f inet | grep "default" | grep -E "en[0-9]+" | head -1)
    PHYS_IF=$(echo "$line" | awk '{print $NF}')
    PHYS_GW=$(echo "$line" | awk '{print $2}')
    [ -z "$PHYS_IF" ] && { fail "找不到物理网卡（需要 en0/en1 等有默认路由的接口）"; return 1; }

    # 物理网卡对应的网络服务名（用于 networksetup）
    NET_SERVICE=""
    local cur_port=""
    while IFS= read -r line; do
        case "$line" in
            "Hardware Port: "*)
                cur_port="${line#Hardware Port: }"
                ;;
            "Device: "*)
                local dev="${line#Device: }"
                if [ "$dev" = "$PHYS_IF" ]; then
                    NET_SERVICE="$cur_port"
                    break
                fi
                ;;
        esac
    done < <(/usr/sbin/networksetup -listallhardwareports 2>/dev/null)
    [ -z "$NET_SERVICE" ] && { fail "找不到 $PHYS_IF 对应的网络服务名"; return 1; }

    # 备份原始 DNS
    ORIG_DNS=$(/usr/sbin/networksetup -getdnsservers "$NET_SERVICE" 2>/dev/null | tr '\n' ' ')

    info "物理网卡: $PHYS_IF (网关 $PHYS_GW, 服务 \"$NET_SERVICE\")"
    info "原始 DNS: $ORIG_DNS"
}

# ---- 下载中国 IP 列表 ----
download_cn_ips() {
    info "下载中国 IP 列表 (APNIC)..."
    mkdir -p "$STATE_DIR"

    local tmp_file=$(mktemp)
    if ! curl -s --max-time 60 "$CN_IPS_URL" -o "$tmp_file"; then
        rm -f "$tmp_file"
        fail "下载失败: $CN_IPS_URL"
        return 1
    fi

    grep "|CN|ipv4|" "$tmp_file" | \
        awk -F'|' '{
            ip=$4; c=$5; p=32
            while(c>1){c/=2;p--}
            print ip"/"p
        }' > "$CN_IPS_FILE"
    rm -f "$tmp_file"

    local count=$(wc -l < "$CN_IPS_FILE" | tr -d ' ')
    [ "$count" -lt 100 ] && { fail "中国 IP 列表异常（仅 $count 条）"; return 1; }
    ok "中国 IP: $count 条 CIDR"
}

# ---- 过滤保留地址段 ----
filter_reserved() {
    grep -v -E "^(10\.|172\.1[6-9]\.|172\.2[0-9]\.|172\.3[01]\.|192\.168\.|127\.|169\.254\.|224\.|0\.)" | sort
}

# ---- 添加静态路由（增量） ----
setup_routes() {
    info "计算路由增量（中国 IP → $PHYS_GW via $PHYS_IF）..."

    local new_routes=$(mktemp)
    local old_routes=$(mktemp)
    local to_add=$(mktemp)
    local to_del=$(mktemp)
    local active_routes=""
    trap 'rm -f "$new_routes" "$old_routes" "$to_add" "$to_del" "$active_routes"' RETURN

    filter_reserved < "$CN_IPS_FILE" > "$new_routes"

    if [ -f "$CN_ROUTES_FILE" ]; then
        sort "$CN_ROUTES_FILE" > "$old_routes"
    else
        touch "$old_routes"
    fi

    comm -23 "$new_routes" "$old_routes" > "$to_add"
    comm -13 "$new_routes" "$old_routes" > "$to_del"

    local add_count=$(wc -l < "$to_add" | tr -d ' ')
    local del_count=$(wc -l < "$to_del" | tr -d ' ')
    local keep_count=$(comm -12 "$new_routes" "$old_routes" | wc -l | tr -d ' ')

    info "增量: +$add_count 新增, -$del_count 删除, $keep_count 不变"

    # 构建实际激活路由：从旧集合出发，减去成功删除的，加上成功新增的
    active_routes=$(mktemp)
    cp "$old_routes" "$active_routes"

    local deleted=0
    if [ "$del_count" -gt 0 ]; then
        local del_ok=$(mktemp)
        while IFS= read -r cidr; do
            if /sbin/route -n delete -net "$cidr" > /dev/null 2>&1; then
                deleted=$((deleted + 1))
                echo "$cidr" >> "$del_ok"
            fi
        done < "$to_del"
        # 从 active 中移除成功删除的条目
        if [ -s "$del_ok" ]; then
            local tmp_active=$(mktemp)
            comm -23 "$active_routes" <(sort "$del_ok") > "$tmp_active"
            mv "$tmp_active" "$active_routes"
        fi
        rm -f "$del_ok"
    fi

    local added=0
    local failed=0
    if [ "$add_count" -gt 0 ]; then
        local add_ok=$(mktemp)
        while IFS= read -r cidr; do
            if /sbin/route -n add -net "$cidr" "$PHYS_GW" > /dev/null 2>&1; then
                added=$((added + 1))
                echo "$cidr" >> "$add_ok"
            else
                failed=$((failed + 1))
            fi
        done < "$to_add"
        # 把成功新增的条目合并到 active
        if [ -s "$add_ok" ]; then
            sort -m "$active_routes" <(sort "$add_ok") > "${active_routes}.tmp"
            mv "${active_routes}.tmp" "$active_routes"
        fi
        rm -f "$add_ok"
    fi

    cp "$active_routes" "$CN_ROUTES_FILE"
    ok "路由: +$added 添加, -$deleted 删除, $keep_count 保留, $failed 失败"
}

# ---- 清理全部静态路由 ----
cleanup_routes() {
    if [ ! -f "$CN_ROUTES_FILE" ]; then
        info "没有已记录的路由需要清理"
        return 0
    fi

    info "清理静态路由..."
    local removed=0
    while IFS= read -r cidr; do
        /sbin/route -n delete -net "$cidr" > /dev/null 2>&1 && removed=$((removed + 1))
    done < "$CN_ROUTES_FILE"

    rm -f "$CN_ROUTES_FILE"
    ok "已删除 $removed 条路由"
}

# ---- 配置 dnsmasq ----
setup_dnsmasq() {
    detect_brew || { fail "未找到 Homebrew，请先运行: $0 setup"; return 1; }

    info "配置 dnsmasq..."
    mkdir -p "$DNSMASQ_CN_DIR"

    # 写入独立配置文件，不覆盖用户的 dnsmasq.conf
    local split_conf="$DNSMASQ_CN_DIR/split-routing-base.conf"
    cat > "$split_conf" << EOF
# split-routing dnsmasq 基础配置（自动生成，勿手动编辑）
listen-address=127.0.0.1
port=53
bind-interfaces
server=8.8.8.8
server=1.1.1.1
cache-size=10000
no-resolv
EOF

    # 确保主配置文件包含 conf-dir（仅在缺失时追加）
    if ! grep -q "^conf-dir=$DNSMASQ_CN_DIR/" "$DNSMASQ_CONF" 2>/dev/null; then
        echo "" >> "$DNSMASQ_CONF"
        echo "# split-routing: 加载分流配置" >> "$DNSMASQ_CONF"
        echo "conf-dir=$DNSMASQ_CN_DIR/,*.conf" >> "$DNSMASQ_CONF"
        info "已在 $DNSMASQ_CONF 追加 conf-dir 指令"
    fi

    # 中国域名列表（不存在或超过 7 天则重新下载）
    local need_download=false
    if [ ! -f "$DNSMASQ_CN_CONF" ]; then
        need_download=true
    elif [ "$(find "$DNSMASQ_CN_CONF" -mtime +7 2>/dev/null)" ]; then
        need_download=true
    fi

    if $need_download; then
        info "下载中国域名列表..."
        if ! curl -s --max-time 60 -o "$DNSMASQ_CN_CONF" "$CN_DOMAINS_URL"; then
            fail "下载失败: $CN_DOMAINS_URL"
            return 1
        fi
        ok "中国域名: $(wc -l < "$DNSMASQ_CN_CONF" | tr -d ' ') 条"
    else
        info "中国域名列表未过期，跳过下载"
    fi

    # 中国域名 → 国内 DNS，绑定物理网卡出口
    # 上游格式: server=/domain/IP 或 server=/domain/IP@iface
    # 用一条 sed 统一替换最后的 IP(@iface)? 为 CN_DNS@PHYS_IF
    sed -i '' 's|/[0-9][0-9.]*\(@[a-zA-Z0-9]*\)*$|/'"${CN_DNS}@${PHYS_IF}"'|' "$DNSMASQ_CN_CONF"

    # 修正文件权限：sudo 运行时 Homebrew 目录文件 owner 会变 root
    # 恢复为实际用户，避免后续 brew services 管理 dnsmasq 时遇到权限错误
    local real_user="${SUDO_USER:-$(logname 2>/dev/null || echo $USER)}"
    if [ "$real_user" != "root" ]; then
        chown -R "$real_user" "$DNSMASQ_CN_DIR" 2>/dev/null || true
    fi

    ok "dnsmasq 配置完成（中国域名 → ${CN_DNS}@${PHYS_IF}）"
}

# ---- 启动 dnsmasq ----
start_dnsmasq() {
    detect_brew || return 1
    info "启动 dnsmasq..."

    killall dnsmasq 2>/dev/null || true
    sleep 1

    # brew services 需要用实际用户身份运行
    local real_user="${SUDO_USER:-$(logname 2>/dev/null || echo $USER)}"
    if sudo -u "$real_user" "$BREW" services restart dnsmasq 2>/dev/null; then
        sleep 2
    else
        "$DNSMASQ_BIN" -C "$DNSMASQ_CONF" 2>/dev/null &
        sleep 2
    fi

    # 验证
    local test_dns=""
    test_dns=$(dig +short @127.0.0.1 www.baidu.com +timeout=3 2>/dev/null | tail -1) || true
    if [ -n "$test_dns" ]; then
        ok "dnsmasq 正常（百度 → $test_dns）"
    else
        warn "dnsmasq 未响应，尝试直接启动..."
        killall dnsmasq 2>/dev/null || true
        sleep 1
        "$DNSMASQ_BIN" -C "$DNSMASQ_CONF" 2>/dev/null &
        sleep 2
        test_dns=$(dig +short @127.0.0.1 www.baidu.com +timeout=3 2>/dev/null | tail -1) || true
        [ -n "$test_dns" ] && ok "dnsmasq 正常（百度 → $test_dns）" || { fail "dnsmasq 启动失败"; return 1; }
    fi
}

# ---- 设置系统 DNS ----
setup_system_dns() {
    info "设置系统 DNS → 127.0.0.1..."
    /usr/sbin/networksetup -setdnsservers "$NET_SERVICE" 127.0.0.1

    dscacheutil -flushcache 2>/dev/null
    killall -HUP mDNSResponder 2>/dev/null || true

    # 验证
    local resolver_dns=$(/usr/sbin/scutil --dns 2>/dev/null | grep "nameserver\[0\]" | head -1 | awk '{print $3}')
    if [ "$resolver_dns" = "127.0.0.1" ]; then
        ok "系统 DNS 已生效 (127.0.0.1)"
    else
        warn "系统 DNS 显示为 $resolver_dns（被 VPN 覆盖？）"
        warn "请确保 OpenVPN 配置包含: pull-filter ignore \"dhcp-option DNS\""
    fi
}

# ---- 启动分流 ----
cmd_up() {
    check_root
    echo "🚀 启动分流..."
    echo ""

    detect_brew || { fail "未找到 Homebrew，请先运行: $0 setup"; exit 1; }
    [ ! -x "$DNSMASQ_BIN" ] && { fail "未找到 dnsmasq，请先运行: $0 setup"; exit 1; }

    detect
    echo ""
    download_cn_ips
    setup_routes
    echo ""
    setup_dnsmasq
    start_dnsmasq

    # 保存状态（用于 down 恢复）
    echo "$ORIG_DNS" > "$STATE_DIR/orig-dns.txt"
    echo "$NET_SERVICE" > "$STATE_DIR/net-service.txt"

    setup_system_dns
    echo ""
    ok "分流已启动！运行 'sudo $0 test' 验证效果"
}

# ---- 关闭分流 ----
cmd_down() {
    check_root
    echo "🔌 关闭分流..."

    cleanup_routes

    # 恢复 DNS
    local net_svc="Ethernet"
    [ -f "$STATE_DIR/net-service.txt" ] && net_svc=$(cat "$STATE_DIR/net-service.txt")
    local orig_dns="Empty"
    [ -f "$STATE_DIR/orig-dns.txt" ] && orig_dns=$(cat "$STATE_DIR/orig-dns.txt" | tr -s ' ')

    if [ "$orig_dns" = "Empty" ] || echo "$orig_dns" | grep -q "aren't any"; then
        /usr/sbin/networksetup -setdnsservers "$net_svc" Empty 2>/dev/null
        ok "系统 DNS 已恢复为 DHCP 自动"
    else
        /usr/sbin/networksetup -setdnsservers "$net_svc" $orig_dns 2>/dev/null
        ok "系统 DNS 已恢复为: $orig_dns"
    fi

    dscacheutil -flushcache 2>/dev/null
    killall -HUP mDNSResponder 2>/dev/null || true

    # 停 dnsmasq
    if detect_brew; then
        local real_user="${SUDO_USER:-$(logname 2>/dev/null || echo $USER)}"
        sudo -u "$real_user" "$BREW" services stop dnsmasq 2>/dev/null || true
    fi
    killall dnsmasq 2>/dev/null || true
    ok "dnsmasq 已停止"
    echo ""
    ok "分流已关闭，所有流量走 VPN"
}

# ---- 判断 IP 是否走物理网卡（即在中国路由表中）----
is_routed_cn() {
    local ip="$1"
    [ -z "$ip" ] && return 1
    local iface=$(/sbin/route get "$ip" 2>/dev/null | grep "interface:" | awk '{print $2}')
    echo "$iface" | grep -q "^en"
}

# ---- 校验标记 ----
check_mark() {
    # $1: 实际结果(true/false)  $2: 期望(cn/intl)
    if [ "$2" = "cn" ]; then
        $1 && echo "✅ 中国" || echo "❌ 非中国"
    else
        $1 && echo "❌ 中国(应为国际)" || echo "✅ 国际"
    fi
}

# ---- 测试 ----
cmd_test() {
    echo ""
    echo "======== 分流测试 ========"
    local pass=0 total=0

    # 系统 DNS
    echo ""
    echo "🔧 系统 DNS："
    local sys_dns=$(/usr/sbin/scutil --dns 2>/dev/null | grep "nameserver\[0\]" | head -1 | awk '{print $3}')
    total=$((total + 1))
    if [ "$sys_dns" = "127.0.0.1" ]; then
        echo "  resolver → 127.0.0.1 (dnsmasq) ✅"
        pass=$((pass + 1))
    else
        echo "  resolver → $sys_dns ❌ (应为 127.0.0.1，VPN 可能覆盖了 DNS)"
    fi
    echo ""

    # DNS 分流 + IP 归属校验
    echo "📡 DNS 分流："
    local bili_ip=$(dig +short @127.0.0.1 www.bilibili.com +timeout=3 2>/dev/null | grep -E "^[0-9]" | head -1)
    local google_ip=$(dig +short @127.0.0.1 www.google.com +timeout=3 2>/dev/null | grep -E "^[0-9]" | head -1)

    total=$((total + 1))
    if [ -n "$bili_ip" ] && is_routed_cn "$bili_ip"; then
        echo "  bilibili → $bili_ip ✅ 中国"
        pass=$((pass + 1))
    else
        echo "  bilibili → ${bili_ip:-(解析失败)} ❌ (应为中国 IP)"
    fi

    total=$((total + 1))
    if [ -n "$google_ip" ] && ! is_routed_cn "$google_ip"; then
        echo "  google   → $google_ip ✅ 国际"
        pass=$((pass + 1))
    else
        echo "  google   → ${google_ip:-(解析失败)} ❌ (应为国际 IP)"
    fi

    # 系统 resolver 也验证一下
    local sys_vqq=$(dscacheutil -q host -a name v.qq.com 2>/dev/null | grep "ip_address" | head -1 | awk '{print $2}')
    total=$((total + 1))
    if [ -n "$sys_vqq" ] && is_routed_cn "$sys_vqq"; then
        echo "  v.qq.com → $sys_vqq ✅ 中国 (系统 resolver)"
        pass=$((pass + 1))
    else
        echo "  v.qq.com → ${sys_vqq:-(无结果)} ❌ (系统 resolver 未走 dnsmasq?)"
    fi
    echo ""

    # 路由验证
    echo "🛤️  路由分流："
    if [ -n "$bili_ip" ]; then
        local bili_if=$(/sbin/route get "$bili_ip" 2>/dev/null | grep "interface:" | awk '{print $2}')
        local bili_gw=$(/sbin/route get "$bili_ip" 2>/dev/null | grep "gateway:" | awk '{print $2}')
        total=$((total + 1))
        if echo "$bili_if" | grep -q "^en"; then
            echo "  bilibili ($bili_ip) → $bili_if (gw $bili_gw) ✅ 物理网卡"
            pass=$((pass + 1))
        else
            echo "  bilibili ($bili_ip) → $bili_if (gw $bili_gw) ❌ 应走物理网卡"
        fi
    fi
    if [ -n "$google_ip" ]; then
        local google_if=$(/sbin/route get "$google_ip" 2>/dev/null | grep "interface:" | awk '{print $2}')
        local google_gw=$(/sbin/route get "$google_ip" 2>/dev/null | grep "gateway:" | awk '{print $2}')
        total=$((total + 1))
        if echo "$google_if" | grep -q "^utun"; then
            echo "  google   ($google_ip) → $google_if (gw $google_gw) ✅ VPN"
            pass=$((pass + 1))
        else
            echo "  google   ($google_ip) → $google_if (gw $google_gw) ❌ 应走 VPN"
        fi
    fi
    echo ""

    # 连接测试
    echo "🌐 连接测试："
    for site in "bilibili:https://www.bilibili.com:cn" "百度:https://www.baidu.com:cn" "Google:https://www.google.com:intl"; do
        local name="${site%%:*}"
        local rest="${site#*:}"
        local url="${rest%:*}"
        local expect="${rest##*:}"

        local result=$(curl -s -o /dev/null -w "%{time_total}|%{remote_ip}|%{http_code}" --max-time 10 "$url" 2>&1)
        local time="${result%%|*}"
        local rest="${result#*|}"
        local ip="${rest%%|*}"
        local code="${rest##*|}"

        total=$((total + 1))
        local geo=""
        if [ -n "$ip" ]; then
            if is_routed_cn "$ip"; then geo="中国"; else geo="国际"; fi
        fi

        local mark="✅"
        if [ "$expect" = "cn" ] && [ "$geo" != "中国" ]; then mark="❌"; fi
        if [ "$expect" = "intl" ] && [ "$geo" != "国际" ]; then mark="❌"; fi
        if [ "$code" != "200" ] && [ "$code" != "301" ] && [ "$code" != "302" ]; then mark="❌"; fi
        [ "$mark" = "✅" ] && pass=$((pass + 1))

        printf "  %-8s ${time}s  IP: %-16s %-4s  HTTP: %s %s\n" "$name" "$ip" "$geo" "$code" "$mark"
    done
    echo ""

    # 出口 IP
    echo "🔍 出口 IP："
    local cn_exit=$(curl -s --max-time 5 cip.cc 2>/dev/null)
    local cn_ip=$(echo "$cn_exit" | grep "^IP" | awk -F'[\t ]+' '{print $3}')
    local cn_loc=$(echo "$cn_exit" | grep "^地址" | awk -F'[\t ]+' '{print $3}')
    echo "  中国出口: ${cn_ip:-超时} ${cn_loc:+($cn_loc)}"
    local vpn_ip=$(curl -s --max-time 5 ifconfig.me 2>/dev/null)
    echo "  VPN 出口: ${vpn_ip:-超时}"
    echo ""

    # 统计
    local cn_count=0
    [ -f "$CN_ROUTES_FILE" ] && cn_count=$(wc -l < "$CN_ROUTES_FILE" | tr -d ' ')
    local route_total=$(/usr/sbin/netstat -rn -f inet | wc -l | tr -d ' ')
    echo "📊 路由统计: ${cn_count} 条中国路由 / ${route_total} 条总路由"
    echo ""
    echo "======== 测试结果: $pass/$total 通过 ========"
}

# ---- 状态 ----
cmd_status() {
    echo "=== 静态路由 ==="
    if [ -f "$CN_ROUTES_FILE" ]; then
        echo "已添加: $(wc -l < "$CN_ROUTES_FILE" | tr -d ' ') 条中国 IP 路由"
    else
        echo "未启用"
    fi
    echo ""

    echo "=== dnsmasq ==="
    ps aux | grep "[d]nsmasq" | head -1 || echo "未运行"
    echo ""

    echo "=== 系统 DNS ==="
    local net_svc="Ethernet"
    [ -f "$STATE_DIR/net-service.txt" ] && net_svc=$(cat "$STATE_DIR/net-service.txt")
    echo -n "  networksetup: "
    /usr/sbin/networksetup -getdnsservers "$net_svc" 2>/dev/null
    local sys_dns=$(/usr/sbin/scutil --dns 2>/dev/null | grep "nameserver\[0\]" | head -1 | awk '{print $3}')
    echo "  实际 resolver: $sys_dns"
    echo ""

    echo "=== 网络 ==="
    echo "路由表: $(/usr/sbin/netstat -rn -f inet | wc -l | tr -d ' ') 条"
    echo -n "出口 IP: "
    curl -s --max-time 5 ifconfig.me 2>&1
    echo ""
}

# ---- 入口 ----
case "${1:-help}" in
    setup)  cmd_setup ;;
    up)     cmd_up ;;
    down)   cmd_down ;;
    test)   cmd_test ;;
    status) cmd_status ;;
    *)
        echo "macOS 中国/国际流量分流工具"
        echo ""
        echo "用法:"
        echo "  $0 setup              # 安装依赖（不需要 sudo）"
        echo "  sudo $0 {up|down|test|status}"
        echo ""
        echo "  setup  - 安装依赖 (Homebrew + dnsmasq)"
        echo "  up     - 启动分流 (静态路由 + dnsmasq + DNS)"
        echo "  down   - 关闭分流，恢复原状"
        echo "  test   - 测试分流效果"
        echo "  status - 查看当前状态"
        echo ""
        echo "前置要求："
        echo "  OpenVPN 配置需加: pull-filter ignore \"dhcp-option DNS\""
        ;;
esac
