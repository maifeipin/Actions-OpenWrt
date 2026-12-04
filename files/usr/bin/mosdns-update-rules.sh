#!/bin/sh
# 更新 MosDNS v5 国内域名 / 海外域名 / GeoIP 规则库并热重启 MosDNS
set -e

RULE_DIR="/etc/mosdns/rules"
TMP_DIR="/tmp/mosdns-rules-update"
mkdir -p "$RULE_DIR" "$TMP_DIR"

download_file() {
  URL="$1"
  OUT="$2"
  curl -fsSL --connect-timeout 10 --max-time 60 "$URL" -o "$OUT" 2>/dev/null || \
    wget -q -T 30 -O "$OUT" "$URL" 2>/dev/null
}

OK=1
download_file "https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/direct-list.txt" "$TMP_DIR/direct-list.txt" || OK=0
download_file "https://raw.githubusercontent.com/Loyalsoldier/v2ray-rules-dat/release/proxy-list.txt" "$TMP_DIR/proxy-list.txt" || OK=0
download_file "https://raw.githubusercontent.com/Loyalsoldier/geoip/release/text/cn.txt" "$TMP_DIR/geoip-cn.txt" || OK=0

if [ "$OK" = "1" ] && [ -s "$TMP_DIR/direct-list.txt" ] && [ -s "$TMP_DIR/proxy-list.txt" ] && [ -s "$TMP_DIR/geoip-cn.txt" ]; then
  mv -f "$TMP_DIR/direct-list.txt" "$RULE_DIR/direct-list.txt"
  mv -f "$TMP_DIR/proxy-list.txt" "$RULE_DIR/proxy-list.txt"
  mv -f "$TMP_DIR/geoip-cn.txt" "$RULE_DIR/geoip-cn.txt"
  rm -rf "$TMP_DIR"
  logger -t mosdns-rules "MosDNS 规则库更新成功，正在重启 mosdns..."
  /etc/init.d/mosdns restart >/dev/null 2>&1 || true
else
  rm -rf "$TMP_DIR"
  logger -t mosdns-rules "MosDNS 规则库更新失败，保留现有规则"
  exit 1
fi
