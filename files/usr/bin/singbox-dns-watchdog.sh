#!/bin/sh
# Sing-box DNS (127.0.0.1:1053) 健康探活与 MosDNS v5 远端上游自动切换守护脚本
# 用法：
#   singbox-dns-watchdog.sh               # 实测 1053 健康状态并自动切换 split / direct
#   singbox-dns-watchdog.sh force-direct  # 主动停服时同步强制切回直连兜底

STATE_FILE="/tmp/singbox_dns_mode"
STOP_FLAG="/tmp/singbox_stopping"
LOCK_DIR="/tmp/singbox-dns-watchdog.lock"
UPSTREAM_CONF="/tmp/mosdns-remote-upstream.yaml"
MOSDNS_PORT="5335"
LOCK_HELD=0

release_lock() {
  if [ "$LOCK_HELD" = "1" ]; then
    LOCK_HELD=0
    rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
}

# 原子互斥锁：LOCK_HELD 守卫保证 INT/TERM 与 EXIT 合计最多只释放本进程持有的锁一次
acquire_lock() {
  i=0
  while ! mkdir "$LOCK_DIR" 2>/dev/null; do
    i=$((i + 1))
    [ "$i" -ge 20 ] && return 1
    sleep 1
  done
  LOCK_HELD=1
  trap 'release_lock' EXIT
  trap 'release_lock; exit 130' INT
  trap 'release_lock; exit 143' TERM
  return 0
}

probe_port_dns() {
  PORT="$1"
  HOST1="$2"
  HOST2="$3"
  nslookup -port="$PORT" -timeout=2 "$HOST1" 127.0.0.1 >/dev/null 2>&1 && return 0
  nslookup -port="$PORT" -timeout=2 "$HOST2" 127.0.0.1 >/dev/null 2>&1 && return 0
  return 1
}

wait_mosdns_ready() {
  tries=0
  while [ "$tries" -lt 6 ]; do
    probe_port_dns "$MOSDNS_PORT" baidu.com aliyun.com && return 0
    tries=$((tries + 1))
    sleep 1
  done
  return 1
}

probe_singbox_1053() {
  [ -f "$STOP_FLAG" ] && return 1
  pidof sing-box >/dev/null 2>&1 || return 1
  probe_port_dns 1053 google.com cloudflare.com
}

is_agh_taking_over_dnsmasq() {
  # 仅当 AdGuardHome 已启用、进程存活、且实测其接管的 DNS 端口可正常解析时，才跳过覆盖 dnsmasq
  [ "$(uci -q get adguardhome.config.enabled 2>/dev/null || echo 0)" = "1" ] || return 1
  pidof AdGuardHome >/dev/null 2>&1 || return 1
  # 场景 1: AdGuardHome 直接接管 53 端口（dnsmasq port=0）
  if [ "$(uci -q get dhcp.@dnsmasq[0].port 2>/dev/null || echo 53)" = "0" ]; then
    probe_port_dns 53 baidu.com aliyun.com && return 0
    return 1
  fi
  # 场景 2: dnsmasq 上游已指向本机非受管端口（如 127.0.0.1#5353 给 AGH），实测该端口可解析
  CUR_SRV="$(uci -q get dhcp.@dnsmasq[0].server 2>/dev/null || echo '')"
  case "$CUR_SRV" in
    127.0.0.1#*)
      AGH_PORT="${CUR_SRV#127.0.0.1#}"
      [ "$AGH_PORT" != "$MOSDNS_PORT" ] && [ "$AGH_PORT" != "1053" ] && \
        probe_port_dns "$AGH_PORT" baidu.com aliyun.com && return 0
      ;;
  esac
  return 1
}

set_dnsmasq_upstream() {
  if is_agh_taking_over_dnsmasq; then
    return 0
  fi
  TARGET_SERVER="$1"
  NO_RESOLV="$2"
  # 若此前 AdGuardHome 独占了 53（dnsmasq.port=0）且现已故障，先停掉异常 AGH 并恢复 dnsmasq 监听 53
  if [ "$(uci -q get dhcp.@dnsmasq[0].port 2>/dev/null || echo 53)" = "0" ]; then
    logger -t singbox-watchdog "检测到 53 端口接管失效，正在停止异常 AdGuardHome 并恢复 dnsmasq 监听 53"
    [ -x /etc/init.d/adguardhome ] && /etc/init.d/adguardhome stop >/dev/null 2>&1 || true
    uci -q delete dhcp.@dnsmasq[0].port || true
  fi
  if [ "$NO_RESOLV" = "1" ]; then
    uci set dhcp.@dnsmasq[0].noresolv='1' 2>/dev/null || return 1
    uci set dhcp.@dnsmasq[0].localuse='1' 2>/dev/null || return 1
  else
    uci -q delete dhcp.@dnsmasq[0].noresolv || true
  fi
  uci -q delete dhcp.@dnsmasq[0].server || true
  uci add_list dhcp.@dnsmasq[0].server="$TARGET_SERVER" 2>/dev/null || return 1
  uci commit dhcp 2>/dev/null || return 1
  /etc/init.d/dnsmasq restart >/dev/null 2>&1 || return 1
  return 0
}

apply_mode() {
  TARGET_MODE="$1"
  FORCE="$2"
  CUR_MODE="$(cat "$STATE_FILE" 2>/dev/null || echo '')"
  if [ "$FORCE" != "1" ] && [ "$CUR_MODE" = "$TARGET_MODE" ]; then
    if probe_port_dns 53 baidu.com aliyun.com && {
      [ ! -x /etc/init.d/mosdns ] || {
        [ -f "$UPSTREAM_CONF" ] && probe_port_dns "$MOSDNS_PORT" baidu.com aliyun.com
      }
    }; then
      return 0
    fi
  fi

  OK=1
  if [ -x /etc/init.d/mosdns ]; then
    if [ "$TARGET_MODE" = "split" ]; then
      cat > "${UPSTREAM_CONF}.tmp" <<'EOF' || OK=0
# [AUTO] sing-box 1053 健康在线：远端上游走 sing-box（国内全量由 MosDNS 直接解析，不经过 sing-box）
plugins:
  - tag: forward_remote
    type: forward
    args:
      upstreams:
        - addr: udp://127.0.0.1:1053
EOF
    else
      cat > "${UPSTREAM_CONF}.tmp" <<'EOF' || OK=0
# [AUTO] sing-box 离线或 1053 异常：远端上游自动回退直连，防断网
plugins:
  - tag: forward_remote
    type: forward
    args:
      concurrent: 2
      upstreams:
        - addr: https://223.5.5.5/dns-query
        - addr: udp://223.5.5.5
        - addr: udp://119.29.29.29
EOF
    fi

    if [ "$OK" = "1" ]; then
      mv -f "${UPSTREAM_CONF}.tmp" "$UPSTREAM_CONF" || OK=0
    else
      rm -f "${UPSTREAM_CONF}.tmp"
    fi

    # 重启 MosDNS 并实测 127.0.0.1:5335 可解析，才将 dnsmasq 指向 5335
    if [ "$OK" = "1" ]; then
      if /etc/init.d/mosdns restart >/dev/null 2>&1 && wait_mosdns_ready; then
        set_dnsmasq_upstream "127.0.0.1#${MOSDNS_PORT}" "1" || OK=0
      else
        logger -t singbox-watchdog "MosDNS 未就绪或 ${MOSDNS_PORT} 探活失败，dnsmasq 临时回退直连 223.5.5.5"
        set_dnsmasq_upstream "223.5.5.5" "0" || \
          logger -t singbox-watchdog "dnsmasq 直连回退失败，将在下轮重试"
        OK=0
      fi
    fi
  else
    if [ "$TARGET_MODE" = "split" ]; then
      set_dnsmasq_upstream "127.0.0.1#1053" "1" || OK=0
    else
      set_dnsmasq_upstream "223.5.5.5" "0" || OK=0
    fi
  fi

  if [ "$OK" = "1" ] && printf '%s\n' "$TARGET_MODE" > "$STATE_FILE"; then
    if [ "$TARGET_MODE" = "split" ]; then
      logger -t singbox-watchdog "1053 与 MosDNS ${MOSDNS_PORT} 健康探活均通过，已切换为分流模式"
    else
      logger -t singbox-watchdog "已切换为全直连兜底模式 (force=${FORCE:-0})"
    fi
    return 0
  else
    rm -f "$STATE_FILE"
    logger -t singbox-watchdog "模式切换失败 (target=${TARGET_MODE})，已清除状态以供下轮重试"
    return 1
  fi
}

acquire_lock || exit 1

if [ "${1:-}" = "force-direct" ]; then
  apply_mode "direct" "1"
  exit $?
fi

if probe_singbox_1053; then
  apply_mode "split" "0"
else
  apply_mode "direct" "0"
fi
