#!/bin/bash
set -e

# The cores this container actually got. compose drops a cpuset that never
# reached it without saying so, so the affinity is read back here rather than
# trusted from the configuration.
echo "[cpuset] srt receiver on $(awk '/Cpus_allowed_list/{print $2}' /proc/self/status) ($(nproc) cores)"

ip route replace 10.0.1.0/24 via 10.0.2.20

echo "=== SRT GStreamer Receiver Starting ==="

export GST_DEBUG="srtsrc:5,tsdemux:3"
exec /usr/bin/srt-subscriber
