#!/bin/bash
#
# https://github.com/P3TERX/Actions-OpenWrt
# File name: diy-part2.sh
# Description: OpenWrt DIY script part 2 (After Update feeds)
#
# Copyright (c) 2019-2024 P3TERX <https://p3terx.com>
#
# This is free software, licensed under the MIT License.
# See /LICENSE for more information.
#

# 1. 固化网关 IP (默认 192.168.2.1，并在 99-custom-network 中附带 10.67.89.1 双 IP)
sed -i 's/192.168.1.1/192.168.2.1/g' package/base-files/files/bin/config_generate

# 2. 设置登录密码为 password (更稳妥的 uci-defaults 方式)
mkdir -p package/base-files/files/etc/uci-defaults
cat > package/base-files/files/etc/uci-defaults/99-set-root-password <<EOF
#!/bin/sh
echo "root:password" | chpasswd
exit 0
EOF
chmod +x package/base-files/files/etc/uci-defaults/99-set-root-password

# 3. 彻底清理旧版 HomeProxy，全面改用原生 Sing-box TUN + sb 控制台
rm -rf feeds/luci/applications/luci-app-homeproxy
rm -rf package/feeds/luci/luci-app-homeproxy
rm -rf package/luci-app-homeproxy

# 4. 下载 musl 版 sing-box 二进制（含 NaiveProxy 出站，CGO 静态链接 libcronet）
#    OpenWrt feeds 自带的 sing-box 不含 with_naive_outbound（需 Chromium 工具链），
#    故从官方 GitHub release 下载 musl 版（with_musl 标签，CGO 静态链接 libcronet）。
SINGBOX_VERSION="1.13.16"
SINGBOX_URL="https://github.com/SagerNet/sing-box/releases/download/v${SINGBOX_VERSION}/sing-box-${SINGBOX_VERSION}-linux-amd64-musl.tar.gz"
echo "[*] 下载 musl 版 sing-box v${SINGBOX_VERSION} (含 NaiveProxy 支持)..."
curl -sSL "$SINGBOX_URL" -o /tmp/singbox-musl.tar.gz
tar -xzf /tmp/singbox-musl.tar.gz -C /tmp/
mkdir -p files/usr/bin
cp "/tmp/sing-box-${SINGBOX_VERSION}-linux-amd64-musl/sing-box" files/usr/bin/sing-box
chmod +x files/usr/bin/sing-box
rm -rf /tmp/singbox-musl.tar.gz "/tmp/sing-box-${SINGBOX_VERSION}-linux-amd64-musl"
echo "[+] sing-box musl 二进制已内置到 files/usr/bin/sing-box"

# 5. 创建 sing-box procd 守护脚本（含 TUN 设备自动重建与智能 DNS 切换）
mkdir -p files/etc/init.d
cat > files/etc/init.d/sing-box <<'INITEOF'
#!/bin/sh /etc/rc.common
START=99
USE_PROCD=1

start_service() {
  [ ! -c /dev/net/tun ] && {
    modprobe tun 2>/dev/null || insmod /lib/modules/"$(uname -r)"/tun.ko 2>/dev/null
    mkdir -p /dev/net
    [ ! -c /dev/net/tun ] && mknod /dev/net/tun c 10 200
    chmod 666 /dev/net/tun
  }

  # 1. 预检：若配置文件缺失或校验失败（如未导入节点），自动回退为直连模式，防开机断网
  if [ ! -f /etc/sing-box/config.json ] || ! /usr/bin/sing-box check -c /etc/sing-box/config.json >/dev/null 2>&1; then
    logger -t sing-box "Sing-box 配置文件缺失或语法错误，自动降级为直连路由模式"
    [ -x /usr/bin/singbox-dns-watchdog.sh ] && /usr/bin/singbox-dns-watchdog.sh >/dev/null 2>&1 || true
    return 1
  fi

  # 2. 预检通过：清除停服标记并向 procd 注册 Sing-box 实例（不在 start_service 内同步 pidof，避免冷启动竞态误判）
  rm -f /tmp/singbox_stopping
  procd_open_instance
  procd_set_param command /usr/bin/sing-box run -c /etc/sing-box/config.json
  procd_set_param respawn 3600 5 0
  procd_set_param stdout 1
  procd_set_param stderr 1
  procd_close_instance

  # 3. 异步探活：待 rc.common 提交 procd 拉起进程后，由 watchdog 实测 127.0.0.1:1053 并切换分流模式
  [ -x /usr/bin/singbox-dns-watchdog.sh ] && (sleep 3; /usr/bin/singbox-dns-watchdog.sh) >/dev/null 2>&1 &
}

stop_service() {
  # 写入停服标记（阻止 cron 在旧进程尚未完全退出前切回 split），再通过带锁 watchdog 同步切直连
  touch /tmp/singbox_stopping
  if [ -x /usr/bin/singbox-dns-watchdog.sh ]; then
    if ! /usr/bin/singbox-dns-watchdog.sh force-direct >/dev/null 2>&1; then
      logger -t sing-box "stop_service: force-direct 返回失败（可能锁超时或 MosDNS 异常），已保留停服标记交由下轮巡检重试"
      return 1
    fi
  fi
}

service_started() {
  # NAS_BYPASS_TUN + MosDNS 国内上游直连绕过 tun0/hijack-dns
  (
    for _i in 1 2 3 4 5 6 7 8 9 10; do
      if nft list chain inet sing-box prerouting >/dev/null 2>&1; then
        nft list chain inet sing-box prerouting | grep -q 'c4:83:4f:27:20:15' || \
          nft insert rule inet sing-box prerouting ether saddr '{ c4:83:4f:27:20:15, b6:2b:ce:69:af:96 }' return 2>/dev/null || true
        nft list chain inet sing-box prerouting | grep -q 'iifname "eth0"' || \
          nft insert rule inet sing-box prerouting iifname "eth0" return 2>/dev/null || true
        nft list chain inet sing-box output | grep -q '223.5.5.5' || \
          nft insert rule inet sing-box output ip daddr '{ 223.5.5.5, 1.12.12.12, 119.29.29.29 }' return 2>/dev/null || true
        nft list chain inet sing-box output | grep -q 'ipv6-icmp' || {
          nft insert rule inet sing-box output meta l4proto ipv6-icmp return 2>/dev/null || true
          nft insert rule inet sing-box output ip6 daddr '{ fe80::/10, ff00::/8 }' return 2>/dev/null || true
        }
        nft list chain inet sing-box output_udp_icmp | grep -q '223.5.5.5' || \
          nft insert rule inet sing-box output_udp_icmp ip daddr '{ 223.5.5.5, 1.12.12.12, 119.29.29.29 }' return 2>/dev/null || true
        nft list chain inet sing-box output_udp_icmp | grep -q 'ipv6-icmp' || {
          nft insert rule inet sing-box output_udp_icmp meta l4proto ipv6-icmp return 2>/dev/null || true
          nft insert rule inet sing-box output_udp_icmp ip6 daddr '{ fe80::/10, ff00::/8 }' return 2>/dev/null || true
        }
        break
      fi
      sleep 1
    done
  ) &
}
INITEOF
chmod +x files/etc/init.d/sing-box

# 6. 预置 MosDNS v5 分流规则库（构建期下载全量国内域名 / 海外域名 / GeoIP CN）
mkdir -p files/etc/mosdns/rules
echo "[*] 下载 MosDNS v5 规则库 (direct-list / proxy-list / geoip-cn)..."
curl -fsSL "https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/direct-list.txt" -o files/etc/mosdns/rules/direct-list.txt
curl -fsSL "https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/proxy-list.txt" -o files/etc/mosdns/rules/proxy-list.txt
curl -fsSL "https://raw.githubusercontent.com/Loyalsoldier/geoip/release/text/cn.txt" -o files/etc/mosdns/rules/geoip-cn.txt
for f in files/etc/mosdns/rules/direct-list.txt files/etc/mosdns/rules/proxy-list.txt files/etc/mosdns/rules/geoip-cn.txt; do
  [ -s "$f" ] || { echo "[!] MosDNS 规则文件下载失败或为空: $f"; exit 1; }
done
echo "[+] MosDNS v5 规则库已内置到 files/etc/mosdns/rules/"

# 7. 固件内置权限与目录初始化
mkdir -p files/usr/bin files/etc/sing-box/nodes files/etc/mosdns/rules files/etc/init.d
chmod +x files/usr/bin/sb files/usr/bin/sing-box-menu files/usr/bin/singbox-dns-watchdog.sh files/usr/bin/mosdns-update-rules.sh files/etc/init.d/mosdns files/etc/init.d/mosdns-upstream-init 2>/dev/null || true

