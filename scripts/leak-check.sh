#!/usr/bin/env bash
# usage: sudo scripts/leak-check.sh [seconds]   (VPN connected; 0 = until Ctrl-C)
set -euo pipefail

# Never 1.1.1.1: it is the engine's own DoH upstream and would false-positive.
TARGETS=(8.8.8.8 9.9.9.9 208.67.222.222)
DURATION="${1:-0}"

red()   { printf '\033[31m%s\033[0m\n' "$*"; }
green() { printf '\033[32m%s\033[0m\n' "$*"; }
bold()  { printf '\033[1m%s\033[0m\n' "$*"; }

[ "$(id -u)" -eq 0 ] || { red "tcpdump needs root: run with sudo"; exit 2; }

NWI="$(scutil --nwi)"
TUN_IF="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
PHY_IF="$(echo "$NWI" | grep -oE 'en[0-9]+' | head -1)"

case "$TUN_IF" in
  utun*) ;;
  *) red "default route is on '${TUN_IF:-?}', not a utun — connect the VPN first"; exit 2 ;;
esac
[ -n "$PHY_IF" ] || { red "could not find the physical interface"; exit 2; }

LEAKS="$(mktemp -t leakcheck)"
ICMPS="$(mktemp -t leakcheck-icmp)"
INTUN="$(mktemp -t leakcheck-tun)"
: > "$LEAKS"; : > "$ICMPS"; : > "$INTUN"

cleanup() {
  local code=$? p
  trap - INT TERM EXIT
  trap 'rm -f "$LEAKS" "$ICMPS" "$INTUN" "$LEAKS.err" "$ICMPS.err" "$INTUN.err"' EXIT
  if ! captures_alive; then valid=0; fi
  for p in $(jobs -p); do pkill -TERM -P "$p" 2>/dev/null || true; done
  for p in $(jobs -p); do kill -TERM "$p" 2>/dev/null || true; done
  for p in "${captures[@]:-}"; do
    wait "$p" || valid=0
  done
  wait 2>/dev/null || true
  for log in "$LEAKS.err" "$ICMPS.err" "$INTUN.err"; do
    if ! grep -q 'listening on' "$log" || grep -Eq '^[1-9][0-9]* packets dropped' "$log"; then
      valid=0
      cat "$log" >&2
    fi
  done
  echo
  bold "── result ──────────────────────────────"
  local leaked icmp tunneled icmp_in_tun
  leaked="$(wc -l < "$LEAKS" | tr -d ' ')"
  icmp="$(wc -l < "$ICMPS" | tr -d ' ')"
  tunneled="$(wc -l < "$INTUN" | tr -d ' ')"
  icmp_in_tun="$(grep -c ICMP "$INTUN" 2>/dev/null || true)"

  echo "test packets seen inside $TUN_IF: $tunneled"

  if [ "$icmp" -gt 0 ]; then
    echo
    red "ICMP LEAK: $icmp packet(s) via $PHY_IF"
    if [ "${icmp_in_tun:-0}" -gt 0 ]; then
      echo "  $icmp_in_tun ICMP packet(s) also went through $TUN_IF: the engine"
      echo "  forwarded them itself with a DIRECT outbound. Expected to be off via"
      echo "  'disable-icmp-forwarding: true' in the tun section — reconnect so the"
      echo "  current config takes effect, and check it is present."
    else
      echo "  Nothing ICMP inside $TUN_IF: the OS never routed it into the tunnel."
    fi
    head -5 "$ICMPS" | sed 's/^/  /'
  fi

  echo
  if [ "$leaked" -eq 0 ] && [ "$icmp" -eq 0 ]; then
    if [ "$valid" -ne 1 ] || [ "$code" -ne 0 ] || [ "$tunneled" -eq 0 ] ||
       ! grep -Eq '\.443: UDP' "$INTUN"; then
      red "INCONCLUSIVE: capture failed or no UDP/443 control packet reached $TUN_IF"
      exit 2
    fi
    green "CLEAN: nothing escaped via $PHY_IF ($tunneled test packets stayed in the tunnel)"
    exit 0
  fi
  if [ "$leaked" -gt 0 ]; then
    red "LEAK: $leaked TCP/UDP/DNS packet(s) left via $PHY_IF instead of the tunnel:"
    head -40 "$LEAKS" | sed 's/^/  /'
  fi
  exit 1
}
captures=()
valid=0
captures_alive() {
  local p
  [ "${#captures[@]}" -eq 3 ] || return 1
  for p in "${captures[@]}"; do
    kill -0 "$p" 2>/dev/null || return 1
  done
}
trap cleanup EXIT
trap 'exit 0' INT TERM

bold "tunnel: $TUN_IF   physical: $PHY_IF   targets: ${TARGETS[*]}"
echo "route to ${TARGETS[0]}: $(route -n get "${TARGETS[0]}" 2>/dev/null | awk '/interface:/{print $2}')"
bold "switch locations/configurations in the app now; Ctrl-C to finish"

TARGET_HOSTS="host ${TARGETS[0]} or host ${TARGETS[1]} or host ${TARGETS[2]}"
NOT_LOCAL="not dst net 192.168.0.0/16 and not dst net 10.0.0.0/8 and not dst net 172.16.0.0/12 and not dst net 224.0.0.0/4 and not dst net fe80::/10 and not dst net fc00::/7 and not dst net ff00::/8"
PLAIN_DNS="(udp port 53 or tcp port 53 or port 853) and $NOT_LOCAL"

capture() {
  local dest=$1
  shift
  (trap '' INT; exec tcpdump -l -n -U "$@") >"$dest" 2>"$dest.err" &
  captures+=("$!")
}
capture "$LEAKS" -Q out -i "$PHY_IF" "($TARGET_HOSTS or ($PLAIN_DNS)) and not icmp"
capture "$ICMPS" -Q out -i "$PHY_IF" "($TARGET_HOSTS) and icmp"
capture "$INTUN" -i "$TUN_IF" "$TARGET_HOSTS or ($PLAIN_DNS)"
for ((attempt=0; attempt<50; attempt++)); do
  captures_alive || exit 2
  if grep -q 'listening on' "$LEAKS.err" && grep -q 'listening on' "$ICMPS.err" &&
     grep -q 'listening on' "$INTUN.err"; then
    valid=1
    break
  fi
  sleep 0.1
done
[ "$valid" -eq 1 ] || exit 2

for t in "${TARGETS[@]}"; do
  ping -i 0.2 "$t" >/dev/null 2>&1 &
  ( while :; do
      printf probe | nc -u -w 1 "$t" 443 >/dev/null 2>&1 || true
      curl -so /dev/null --connect-timeout 1 "https://$t/" || true
      sleep 0.2 # a fast refusal must not turn the probe into a SYN flood
    done ) &
done
( i=0; while :; do
    for t in "${TARGETS[@]}"; do
      dig +time=1 +tries=1 "@$t" "leaktest-$i.example.com" >/dev/null 2>&1 || true
    done
    i=$((i + 1)); sleep 1
  done ) &
( i=0; while :; do
    dscacheutil -q host -a name "sysres-$i.example.com" >/dev/null 2>&1 || true
    i=$((i + 1)); sleep 1
  done ) &

START="$(date +%s)"
LAST_IP=""
while :; do
  captures_alive || exit 2
  NOW="$(date +%s)"
  [ "$DURATION" -gt 0 ] && [ $((NOW - START)) -ge "$DURATION" ] && break
  IP="$(curl -s --max-time 2 https://api.ipify.org || echo '?')"
  if [ "$IP" != "$LAST_IP" ] && [ "$IP" != "?" ]; then
    bold "exit IP: $IP"
    LAST_IP="$IP"
  fi
  ROUTE_IF="$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')"
  case "$ROUTE_IF" in
    "$TUN_IF") ;;
    *) valid=0; red "WARNING: default route moved to '${ROUTE_IF:-?}' — the session dropped" ;;
  esac
  printf '  %ss elapsed · leaked: %s · icmp outside: %s · inside tunnel: %s\r' \
    "$((NOW - START))" "$(wc -l < "$LEAKS" | tr -d ' ')" \
    "$(wc -l < "$ICMPS" | tr -d ' ')" "$(wc -l < "$INTUN" | tr -d ' ')"
  sleep 3
done
cleanup
