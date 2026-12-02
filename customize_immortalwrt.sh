#!/bin/bash
#=================================================
# Copyright (c) 2019-2023 sky2016cn
# Author: sky2016cn
# licensed under the MIT License
# See /LICENSE for more information
# Description: Build OpenWrt using GitHub Actions
# 修复版：修正 UCI 匿名段语法 + 补齐 WED 硬件加速配置
#=================================================

# 修改默认主机名
sed -i 's/ImmortalWrt/ImmortalWrt/g' /builder/openwrt/package/base-files/files/bin/config_generate

# 1. 预置 PassWall 所需的 GeoIP & GeoSite 规则库
mkdir -p /builder/openwrt/files/usr/share/v2ray

DAT_HOST="https://github.com/Loyalsoldier"
DAT_REPO="v2ray-rules-dat/releases/latest/download"

curl -fsSL "${DAT_HOST}/${DAT_REPO}/geoip.dat" -o /builder/openwrt/files/usr/share/v2ray/geoip.dat
curl -fsSL "${DAT_HOST}/${DAT_REPO}/geosite.dat" -o /builder/openwrt/files/usr/share/v2ray/geosite.dat

# 2. 生成 uci-defaults 首次开机自动初始化脚本
mkdir -p /builder/openwrt/files/etc/uci-defaults

cat > /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip <<'EOF'
#!/bin/sh

# 2.1 开启并配置 2.4G radio0 基础无线参数
uci set wireless.radio0.disabled='0'
uci set wireless.radio0.country='CN'
uci set wireless.default_radio0.ssid='MT7986_AX6000_2.4G'
uci set wireless.default_radio0.encryption='psk2+ccmp'

# 2.2 开启并配置 5G radio1 基础无线参数
uci set wireless.radio1.disabled='0'
uci set wireless.radio1.country='CN'
uci set wireless.default_radio1.ssid='MT7986_AX6000_5G'
uci set wireless.default_radio1.encryption='psk2+ccmp'
uci set wireless.radio1.htmode='HE160'
uci set wireless.radio1.channel='36'

# 2.3 防火墙安全与千兆硬件加速优化
# 【修复】匿名 section 必须写成 @defaults[0]，原代码 @defaults 缺少索引会导致 uci set 失败，
#         结果是 flow_offloading / flow_offloading_hw 根本没有生效，硬件加速完全没开。
uci set firewall.@defaults[0].synflood_protect='1'
uci set firewall.@defaults[0].drop_invalid='1'
uci set firewall.@defaults[0].input='ACCEPT'
uci set firewall.@defaults[0].output='ACCEPT'
uci set firewall.@defaults[0].forward='REJECT'
uci set firewall.@defaults[0].flow_offloading='1'
# 【关键】关闭硬件流量卸载：Tailscale 底层是 WireGuard，其与 hw flow offload 有已知兼容性问题
# （加密流量被 PPE 旁路，导致节点在线但数据通道不通）。软件卸载仍能跑满千兆且不碰 WireGuard。
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci set firewall.@defaults[0].fullcone='1'
# 【新增】PPPoE 环境 MTU 1492，开启 MSS 钳制避免大包黑洞导致测速上不去
# 25.12 (fw4) 在 defaults 段设 mtu_fix=1 即可自动生成 mangle 规则
uci set firewall.@defaults[0].mtu_fix='1'

# 【修复】zone 也是匿名 section 且有多个(lan/wan)，原写法 @zone 无索引会失败。
#         这里按 name 精确找到 lan zone 再把 tailscale0 加进去。
for z in $(uci show firewall 2>/dev/null | sed -n 's/^\(firewall\.@zone\[[0-9]*\]\)\.name=.*/\1/p'); do
    if [ "$(uci get ${z}.name 2>/dev/null)" = "lan" ]; then
        uci add_list ${z}.device='tailscale0'
    fi
done

# 彻底清理 WAN/LAN 接口上的 IPv6 配置与 ULA 局域网 IPv6 前缀
uci delete network.wan6 2>/dev/null
uci delete network.globals.ula_prefix 2>/dev/null
uci set network.wan.ipv6='0'
uci set network.lan.ipv6='0'
uci set network.lan.delegate='0'
uci delete dhcp.lan.ra 2>/dev/null
uci delete dhcp.lan.dhcpv6 2>/dev/null

uci commit network
uci commit dhcp
uci commit firewall

# 2.4 调大系统最大连接数、开启 BBR 拥塞控制，并从内核运行时彻底禁用 IPv6
cat << 'SYSCTL' >> /etc/sysctl.conf
net.netfilter.nf_conntrack_max=65536
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
net.ipv4.ip_forward=1
net.ipv6.conf.all.disable_ipv6=1
net.ipv6.conf.default.disable_ipv6=1
net.ipv6.conf.lo.disable_ipv6=1
SYSCTL
sysctl -p >/dev/null 2>&1

# 2.5 自动启用 Tailscale：从固件内的 authkey 文件读 key，等待网络就绪后登录，失败自动重试，全程写日志
# 【关键改造】key 不再靠 uci-defaults 里替换占位符（该链路脆弱，实测会出现 TS_AUTHKEY not injected）。
# 改为编译期把 key 直接写成固件文件 /etc/tailscale-authkey，guard 运行时读取，简单可靠且可独立验证。
cat << 'TS_GUARD' > /etc/tailscale_guard.sh
#!/bin/sh
LOG="/var/log/tailscale-guard.log"
KEYFILE="/etc/tailscale-authkey"
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }
log "guard started"

/etc/init.d/tailscale enable >/dev/null 2>&1
/etc/init.d/tailscale start >/dev/null 2>&1

# 读取 authkey（从独立文件，不再依赖占位符替换）
TS_KEY=""
if [ -s "$KEYFILE" ]; then
    TS_KEY=$(head -n 1 "$KEYFILE")
    case "$TS_KEY" in
        tskey-*) log "authkey loaded from $KEYFILE (prefix ok)" ;;
        *) log "WARN: $KEYFILE content does not start with tskey-"; TS_KEY="" ;;
    esac
else
    log "ERROR: $KEYFILE missing or empty -> cannot login"
fi

# 等待 PPPoE 拿到默认路由（最多 3 分钟），避免网络未就绪时登录失败
for i in $(seq 1 60); do
    ip route 2>/dev/null | grep -q '^default' && break
    sleep 3
done
log "network wait done"

# 持续重试直到登录成功（最多 20 次，间隔 30 秒；已登录则立即退出）
# 成功标准：tailscale ip -4 返回 100.x 地址（tailscaled 未就绪时的 "Failed to connect" 一律视为未登录）
for i in $(seq 1 20); do
    TS_IP=$(tailscale ip -4 2>/dev/null | head -1)
    case "$TS_IP" in
        100.*)
            log "tailscale logged in, ip=$TS_IP"
            break
            ;;
        *)
            if [ -n "$TS_KEY" ]; then
                log "attempt $i: tailscale up with authkey (current ip='${TS_IP}')"
                tailscale up --authkey="$TS_KEY" --advertise-routes=192.168.100.0/24 \
                    --accept-routes=false --accept-dns=false --snat-subnet-routes=true >>"$LOG" 2>&1
            else
                log "attempt $i: no valid authkey, skip"
                break
            fi
            ;;
    esac
    sleep 30
done
log "guard exit"
TS_GUARD

chmod +x /etc/tailscale_guard.sh
nohup /etc/tailscale_guard.sh >/dev/null 2>&1 &
EOF

# 【关键改造】把 TS_AUTHKEY 直接写成固件文件，不再依赖 uci-defaults 里的占位符替换。
# 编译日志会明确打印注入结果，便于一眼确认（旧方案日志无输出，失败了都不知道）。
if [ -n "$TS_AUTHKEY" ]; then
    printf '%s\n' "$TS_AUTHKEY" > /builder/openwrt/files/etc/tailscale-authkey
    chmod 600 /builder/openwrt/files/etc/tailscale-authkey
    echo "TS_AUTHKEY injected into firmware: YES (len=${#TS_AUTHKEY})"
else
    echo "TS_AUTHKEY injected into firmware: NO  *** WARNING: secret is empty ***"
fi

# 3. 安全注入 2.4G & 5G WiFi 密码（从 GitHub Secrets 读取）
printf "uci set wireless.default_radio0.key='%s'\n" "$WIFI_PASS" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci set wireless.default_radio1.key='%s'\n" "$WIFI_PASS" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci commit wireless\n" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip

# 4. 安全注入后台 root 登录密码
printf "printf '%%s\\\\n%%s\\\\n' '%s' '%s' | passwd root >/dev/null 2>&1\n" "$ROOT_PASS" "$ROOT_PASS" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip

# 5. 安全注入 PPPoE 宽带账号与密码
printf "uci set network.wan.proto='pppoe'\n" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci set network.wan.username='%s'\n" "$PPPOE_USER" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci set network.wan.password='%s'\n" "$PPPOE_PASS" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci set network.wan.peerdns='0'\n" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci set network.wan.dns='223.5.5.5 119.29.29.29'\n" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip
printf "uci commit network\nexit 0\n" >> /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip

chmod +x /builder/openwrt/files/etc/uci-defaults/99-set-default-wifi-ip

# 6. 自动还原加密注入的 PassWall 配置文件
if [ -n "$PASSWALL_CONF_B64" ]; then
  mkdir -p /builder/openwrt/files/etc/config
  echo "$PASSWALL_CONF_B64" | base64 -d > /builder/openwrt/files/etc/config/passwall
  chmod 0600 /builder/openwrt/files/etc/config/passwall
  echo "✅ PassWall 配置文件已成功打包进固件！"
fi

# 7. 【关键新增】开启 MT7986 5G 无线硬件加速 WED
# 原代码注释声称"启用 WED"，但通篇没有任何实际写入，导致无线流量全靠 CPU 软转发。
# 按 OpenWrt 官方文档，OpenWrt 24.10+（含 25.12）需写入 /etc/modules.conf。
mkdir -p /builder/openwrt/files/etc
echo 'options mt7915e wed_enable=Y' > /builder/openwrt/files/etc/modules.conf
echo "✅ 已为 MT7986 5G  radio 开启 WED 硬件加速 (wed_enable=Y)"

# 7.5 修正 luci-app-adguardhome-lite 的 auto_upstream CIDR 掩码 bug
# 该插件在 dns_mode=passwall 自动探测上游时，从 LAN 口 IPv4 取地址却错误保留了 /24 掩码，
# 再拼上 PassWall DNS 端口 11400 -> "192.168.100.1/24:11400"，AdGuardHome 启动即 crash loop。
# 用独立脚本（带引号 heredoc，避免编译期展开 $）在每次开机把非法上游改成 127.0.0.1:11400。
mkdir -p /builder/openwrt/files/etc
cat << 'AGH_FIX' > /builder/openwrt/files/etc/agh_upstream_fix.sh
#!/bin/sh
# 修正 luci-app-adguardhome-lite auto_upstream 的 /24 掩码 bug
LOG=/var/log/agh-upstream-fix.log
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

FIXED=0

# 1) 修 UCI 根源：防止插件从 UCI 重新生成 yaml 时又写回错误值
UP=$(uci get adguardhome_lite.main.auto_upstream 2>/dev/null)
case "$UP" in
    */*)
        log "bad auto_upstream: $UP -> 127.0.0.1:11400"
        uci set adguardhome_lite.main.auto_upstream='127.0.0.1:11400'
        uci commit adguardhome_lite
        FIXED=1
        ;;
esac

# 2) 修当前生效的 yaml（只匹配 IP/掩码:端口 形式，避免误伤其它 CIDR 配置）
if [ -f /etc/AdGuardHome.yaml ] && grep -qE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+:[0-9]+' /etc/AdGuardHome.yaml; then
    sed -i 's#[0-9][0-9.]*/[0-9][0-9]*:11400#127.0.0.1:11400#g' /etc/AdGuardHome.yaml
    log "yaml CIDR upstream fixed"
    FIXED=1
fi

# 3) 只在确实改过东西时才重启服务，避免无谓重启
# 注意：lite 插件的 init 脚本名是 adguardhome_lite，不是 adguardhome
if [ "$FIXED" = 1 ]; then
    /etc/init.d/adguardhome_lite restart >/dev/null 2>&1
    log "adguardhome_lite restarted"
fi
AGH_FIX
chmod +x /builder/openwrt/files/etc/agh_upstream_fix.sh
echo "✅ 已加入 AdGuardHome Lite auto_upstream 掩码修复钩子"

# 7.6 预置 AdGuardHome DNS 拦截订阅地址（中文优化组合）
# 规则需核心在线安装后由 AdGuardHome 自身订阅解析成缓存才生效，编译期只固化"订阅地址"。
# 用开机后台守护等待配置生成后幂等注入 filters 段，避免被 lite 插件首次初始化覆盖。
cat << 'AGH_FILTERS' > /builder/openwrt/files/etc/agh_filters_inject.sh
#!/bin/sh
# 开机幂等注入 AdGuardHome DNS 阻止列表订阅（中文优化组合）
LOG=/var/log/agh-filters-inject.log
YAML=/etc/AdGuardHome.yaml
MARK=/etc/.agh_filters_injected
log() { echo "[$(date '+%F %T')] $*" >> "$LOG"; }

# 已注入且配置仍在则跳过，尊重用户后续在面板里的增删
[ -f "$MARK" ] && [ -s "$YAML" ] && exit 0

# 等待核心安装并生成配置（最长 30 分钟，每 10 秒一次）
# 核心通过 gh-proxy 在线下载，网络慢时可能十几分钟才落地，10 分钟窗口太短会竞态失败
i=0
while [ ! -s "$YAML" ]; do
    i=$((i + 1))
    [ "$i" -gt 180 ] && { log "yaml not ready after 30min, abort"; exit 0; }
    sleep 10
done
log "yaml ready ($(wc -c < "$YAML") bytes)"

# 没有 filters 段则先补一个空段
if ! grep -q '^filters:' "$YAML"; then
    printf '\nfilters:\n' >> "$YAML"
    log "created filters section"
fi

# 检测 filters 段已有列表项的缩进量（AdGuardHome 自身生成的多为 2 空格，
# 但用户可能已有自定义规则用别的缩进）。若段为空则默认 2 空格。
# 之前硬编码顶格缩进，与用户已有的 2 空格缩进规则混用，导致
# "yaml: line N: did not find expected key" 使核心拒绝加载配置。
INDENT=$(awk '
    /^filters:/ { in_f=1; next }
    in_f && /^[ \t]*- / { match($0, /^[ \t]*/); print RLENGTH; exit }
    in_f && /^[^ \t#]/ { exit }
' "$YAML")
[ -z "$INDENT" ] && INDENT=2
PAD=$(awk -v n="$INDENT" 'BEGIN{ s=""; for(i=0;i<n;i++) s=s" "; print s }')
PAD2=$(awk -v n="$((INDENT+2))" 'BEGIN{ s=""; for(i=0;i<n;i++) s=s" "; print s }')
log "filters indent detected: ${INDENT} spaces"

add_filter() {
    _url="$1"; _name="$2"
    grep -qF "$_url" "$YAML" && { log "exists: $_name"; return 0; }
    # 追加到 filters 段末尾（下一个顶层 key 之前），沿用检测到的缩进。
    # filters: [] 空数组形态顺带规范化为 filters:。
    awk -v u="$_url" -v n="$_name" -v p="$PAD" -v p2="$PAD2" '
        /^filters:/ {
            in_f=1
            sub(/[ \t]*\[\][ \t]*$/, "")
            print; next
        }
        in_f && /^[^ \t#]/ && !done {
            print p "- enabled: true"
            print p2 "url: " u
            print p2 "name: " n
            done=1; in_f=0
        }
        { print }
        END {
            if (in_f && !done) {
                print p "- enabled: true"
                print p2 "url: " u
                print p2 "name: " n
            }
        }
    ' "$YAML" > "${YAML}.tmp" && mv "${YAML}.tmp" "$YAML"
    log "added: $_name"
}

add_filter 'https://anti-ad.net/easylist.txt' 'anti-AD'
add_filter 'https://cdn.jsdelivr.net/gh/hagezi/dns-blocklists@latest/adblock/pro.txt' 'Hagezi-Pro'
add_filter 'https://raw.githubusercontent.com/TG-Twilight/AWAvenue-Ads-Rule/main/AWAvenue-Ads-Rule.txt' 'AWAvenue-Ads-Rule'

touch "$MARK"
/etc/init.d/adguardhome_lite restart >/dev/null 2>&1
log "done, adguardhome_lite restarted"
AGH_FILTERS
chmod +x /builder/openwrt/files/etc/agh_filters_inject.sh
echo "✅ 已加入 AdGuardHome 过滤规则订阅预置脚本"

# 8. 编译期注入固件版本尾椎 + 写入 SSH 登录欢迎横幅
# 时间戳优先取 workflow 统一生成的 BUILD_DATE，与固件文件名后缀保持一致；
# 单独编译时取本机北京时间。格式 YYYYMMDD-HHMM，如 20261202-1250。
BUILD_TAG="${BUILD_DATE:-$(TZ=Asia/Shanghai date +%Y%m%d-%H%M)}"

# 8.1 在官方 base-files 模板里把尾椎拼到 %C（REVISION）后面。
# VERSION_SED_SCRIPT 编译时会把 %C 替换成 REVISION，最终得到：
#   OPENWRT_RELEASE="ImmortalWrt 25.12-SNAPSHOT r38363-b1088b5661-20261202-1250"
#   DISTRIB_DESCRIPTION='ImmortalWrt 25.12-SNAPSHOT r38363-b1088b5661-20261202-1250'
# 这样 LuCI「状态 → 概览」的固件版本一眼可辨，且写死在只读分区，保留配置升级也不会丢。
# 只改 %C 出现的两处（OPENWRT_RELEASE / DISTRIB_DESCRIPTION），不动 PRETTY_NAME 与 BUILD_ID。
OSREL_TMPL=/builder/openwrt/package/base-files/files/usr/lib/os-release
OWRTREL_TMPL=/builder/openwrt/package/base-files/files/etc/openwrt_release
if [ -f "$OSREL_TMPL" ]; then
    sed -i "s/%C\"$/%C-${BUILD_TAG}\"/" "$OSREL_TMPL"
    echo "✅ os-release 模板已注入版本尾椎: -${BUILD_TAG}"
else
    echo "⚠️ 未找到 $OSREL_TMPL，跳过 os-release 版本注入"
fi
if [ -f "$OWRTREL_TMPL" ]; then
    sed -i "s/%C'$/%C-${BUILD_TAG}'/" "$OWRTREL_TMPL"
    echo "✅ openwrt_release 模板已注入版本尾椎: -${BUILD_TAG}"
else
    echo "⚠️ 未找到 $OWRTREL_TMPL，跳过 openwrt_release 版本注入"
fi

cat << EOF > /builder/openwrt/files/etc/rc.local
#!/bin/sh
# 版本号已在编译期写入只读分区（见 os-release / openwrt_release 模板），
# 这里不再用 sed 覆盖，避免把原始 REVISION 冲掉。

# 【兜底】uci-defaults 只在首次开机执行，保留配置升级时不会重跑。
# 这里每次开机强制对齐关键加速/MTU 配置，确保重新编译刷机后一定生效。
uci set firewall.@defaults[0].flow_offloading='1'
uci set firewall.@defaults[0].flow_offloading_hw='0'
uci set firewall.@defaults[0].mtu_fix='1'
uci commit firewall
/etc/init.d/firewall reload >/dev/null 2>&1

# 【兜底】开机自动修正 AdGuardHome Lite auto_upstream 的 /24 掩码 bug（crash loop 元凶）
[ -x /etc/agh_upstream_fix.sh ] && /etc/agh_upstream_fix.sh >/dev/null 2>&1

# 【兜底】开机预置 AdGuardHome 过滤规则订阅（后台等待核心就绪，防重复）
if [ -x /etc/agh_filters_inject.sh ] && ! pgrep -f agh_filters_inject >/dev/null 2>&1; then
    nohup /etc/agh_filters_inject.sh >/dev/null 2>&1 &
fi

if [ -x /etc/init.d/tailscale ]; then
    /etc/init.d/tailscale enabled || /etc/init.d/tailscale enable
    /etc/init.d/tailscale running || /etc/init.d/tailscale start
fi
# 每次开机拉起 Tailscale 登录守护（带防重复），未登录时用 authkey 自动重试
if [ -x /etc/tailscale_guard.sh ] && ! pgrep -f tailscale_guard >/dev/null 2>&1; then
    nohup /etc/tailscale_guard.sh >/dev/null 2>&1 &
fi
exit 0
EOF
chmod +x /builder/openwrt/files/etc/rc.local

cat << EOF > /builder/openwrt/files/etc/banner
  ___                               _        _ __        __         _
 |_ _|_ __ ___  _ __ ___   ___  _ __| |_ __ _| |\ \      / / __ ___ | |_
  | || '_ \` _ \| '_ \` _ \ / _ \| '__| __/ _\` | | \ \ /\ / / '__/ _ \| __|
  | || | | | | | | | | | | (_) | |  | || (_| | |  \ V  V /| | | (_) | |_
 |___|_| |_| |_|_| |_| |_|\___/|_|   \__\__,_|_|   \_/\_/ |_|  \___/ \__|
 -------------------------------------------------------------------------
  AX6000 110M Compact Build | 编译时间: ${BUILD_TAG} (北京时间)
 -------------------------------------------------------------------------
EOF
