#!/bin/bash
set -e

# The cores this container actually got. compose drops a cpuset that never
# reached it without saying so, so the affinity is read back here rather than
# trusted from the configuration.
echo "[cpuset] moq receiver on $(awk '/Cpus_allowed_list/{print $2}' /proc/self/status) ($(nproc) cores)"

if [ -n "$MOQ_ROUTE_TO" ] && [ -n "$MOQ_ROUTE_VIA" ]; then
    ip route add "$MOQ_ROUTE_TO" via "$MOQ_ROUTE_VIA" 2>/dev/null || true
fi

MOQ_TLS_CERT="${MOQ_TLS_CERT:-/tls/cert.pem}"
MOQ_TLS_KEY="${MOQ_TLS_KEY:-/tls/key.pem}"
export MOQ_TLS_CERT MOQ_TLS_KEY

if [ ! -f "$MOQ_TLS_CERT" ] || [ ! -f "$MOQ_TLS_KEY" ]; then
    mkdir -p "$(dirname "$MOQ_TLS_CERT")" "$(dirname "$MOQ_TLS_KEY")"
    openssl req -x509 -newkey rsa:2048 -nodes -days 365 \
        -keyout "$MOQ_TLS_KEY" -out "$MOQ_TLS_CERT" \
        -subj "/CN=${MOQ_TLS_HOSTNAME:-moq-receiver}" \
        -addext "subjectAltName=DNS:${MOQ_TLS_HOSTNAME:-moq-receiver},IP:${MOQ_TLS_IP:-10.0.2.30}" \
        >/dev/null 2>&1
fi

# The receiver checks that the binary log's directory is writable; it does
# not create it.
if [ -n "$MOQ_BINLOG_DIR" ]; then
    mkdir -p "$MOQ_BINLOG_DIR"
fi

exec /usr/bin/moq-receiver
