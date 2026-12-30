#!/bin/sh
# Installs bikar-relay on a Linux server with systemd (Ubuntu, Debian, Oracle Linux), run from the folder holding the
# bikar-relay binary and this deploy folder:  sudo sh deploy/install.sh [port]
# It copies the binary to /usr/local/bin, installs the service, lets the UDP port through the machine's own firewall
# (iptables, as Oracle Cloud's images use, or ufw or firewalld if that's what's running), and starts it. The cloud's
# own firewall (Oracle's security list) is separate: open the same UDP port there too (docs/relay.md in the repository).
# Run it again to update: the port, and the options in /etc/default/bikar-relay, stay as they were.
set -eu
UNIT=/etc/systemd/system/bikar-relay.service
OPTIONS=/etc/default/bikar-relay
MEMORY=/etc/systemd/system/bikar-relay.service.d/memory.conf
OLD=""
[ ! -f "$UNIT" ] || OLD="$(sed -n 's#^ExecStart=[^ ]*bikar-relay *##p' "$UNIT")"
OLDPORT="$(printf '%s' "$OLD" | sed -n 's/.*--port \([0-9][0-9]*\).*/\1/p')"
PORT="${1:-${OLDPORT:-46881}}"
HERE="$(cd "$(dirname "$0")" && pwd)"
BIN="$HERE/../bikar-relay"
[ -f "$BIN" ] || BIN="$(pwd)/bikar-relay"
[ -f "$BIN" ] || { echo "No bikar-relay binary beside deploy/ or here." >&2; exit 1; }
[ "$(id -u)" = 0 ] || { echo "Run it with sudo." >&2; exit 1; }

install -m 0755 "$BIN" /usr/local/bin/bikar-relay
# Options written into the unit itself (an older service file's) move to their own file.
if [ ! -f "$OPTIONS" ]; then
  ARGS="$(printf '%s' "$OLD" | sed 's/--port [0-9]* *//; s/ *\$BIKAR_RELAY_ARGS//' | tr "'" '"')"
  if [ -n "$ARGS" ]; then printf "BIKAR_RELAY_ARGS='%s'\n" "$ARGS" > "$OPTIONS"; fi
fi
sed "s/--port [0-9]*/--port $PORT/" "$HERE/bikar-relay.service" > "$UNIT"
# A ledger is held in memory: the service may use twice what the ledger may, and half a gigabyte more.
if [ -f "$OPTIONS" ] && grep -q -- '^[^#]*--archive\( \|'"'"'\|"\|$\)' "$OPTIONS"; then
  GB="$(sed -n 's/^[^#]*--archive-gb \([0-9.][0-9.]*\).*/\1/p' "$OPTIONS")"
  mkdir -p "$(dirname "$MEMORY")"
  printf '[Service]\nMemoryMax=%sM\n' "$(awk "BEGIN { printf \"%d\", ${GB:-2} * 2000 + 512 }")" > "$MEMORY"
fi

if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "$PORT/udp"
elif command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="$PORT/udp" && firewall-cmd --reload
else
  # Oracle's Ubuntu images reject everything but SSH at the end of INPUT: let the relay's port in ahead of that,
  # for IPv4 and IPv6, and keep the rule across reboots.
  iptables -C INPUT -p udp --dport "$PORT" -j ACCEPT 2>/dev/null || iptables -I INPUT 1 -p udp --dport "$PORT" -j ACCEPT
  ip6tables -C INPUT -p udp --dport "$PORT" -j ACCEPT 2>/dev/null || ip6tables -I INPUT 1 -p udp --dport "$PORT" -j ACCEPT || true
  if command -v netfilter-persistent >/dev/null 2>&1; then netfilter-persistent save
  else echo "Note: install iptables-persistent (apt install iptables-persistent) to keep the rule after a reboot."; fi
fi

systemctl daemon-reload
systemctl enable bikar-relay
systemctl restart bikar-relay
sleep 2
systemctl --no-pager --lines=5 status bikar-relay || true
echo
echo "Installed. Follow it with: journalctl -u bikar-relay -f"
