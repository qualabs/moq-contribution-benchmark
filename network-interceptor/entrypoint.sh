#!/bin/bash
set -e

echo "=== Network Emulator Starting ==="
echo "IP forwarding enabled via sysctls"

# This container's own process sleeps and the shaping runs in softirq, which no
# cpuset reaches. What the affinity does hold is the tc invoked here through
# docker exec on every phase change, which is why it stays off the measured cores.
echo "[cpuset] interceptor on $(awk '/Cpus_allowed_list/{print $2}' /proc/self/status) ($(nproc) cores)"

PUB_IFACE=$(ip -4 -brief addr show | awk '/10\.0\.1\./{print $1; exit}' | cut -d@ -f1)
SERVER_IFACE=$(ip -4 -brief addr show | awk '/10\.0\.2\./{print $1; exit}' | cut -d@ -f1)

iptables -A FORWARD -i "$PUB_IFACE"    -o "$SERVER_IFACE" -j ACCEPT
iptables -A FORWARD -i "$SERVER_IFACE" -o "$PUB_IFACE"    -j ACCEPT

tc qdisc add dev "$SERVER_IFACE" root handle 1: htb default 10
tc class add dev "$SERVER_IFACE" parent 1: classid 1:10 htb rate 100mbit ceil 100mbit

echo "=== Network Emulator Ready ==="
echo "Default: 100 Mbps (no restriction)"
echo "Use the control script to change bandwidth settings."

exec tail -f /dev/null
