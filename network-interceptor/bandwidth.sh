#!/bin/bash
# Bandwidth control script for the network emulator.
# Applies tc inside the network-interceptor container, on its server-net
# interface (the one with a 10.0.2.x address), which every profile routes through.
#
# Usage:
#   ./network-interceptor/bandwidth.sh set [bandwidth <rate>] [delay <val>] [loss <val>] [jitter <val>]
#                                          [loss_burst <packets>] [queue_limit <packets>] [preserve_order] [seed <n>]
#                                          [outages <file>]
#   ./network-interceptor/bandwidth.sh reset
#   ./network-interceptor/bandwidth.sh status
#   ./network-interceptor/bandwidth.sh scenario
#   ./network-interceptor/bandwidth.sh disconnect
#   ./network-interceptor/bandwidth.sh reconnect

INTERCEPTOR_CONTAINER="network-interceptor"

_interceptor_server_iface() {
  docker exec "$INTERCEPTOR_CONTAINER" \
    ip -4 -brief addr show | awk '/10\.0\.2\./{print $1; exit}' | cut -d@ -f1
}

# Wall clock of the host, at nanosecond resolution, in UTC so it lines up with
# the docker timestamps the rest of run.log carries. BSD date has no %N, and the
# benchmark already depends on python3.
_now_stamp() {
  python3 -c 'import datetime, time
ns = time.time_ns()
dt = datetime.datetime.fromtimestamp(ns // 1000000000, datetime.timezone.utc)
print(dt.strftime("%Y-%m-%dT%H:%M:%S") + ".%09dZ (ns=%d)" % (ns % 1000000000, ns))' 2>/dev/null \
    || date -u +%Y-%m-%dT%H:%M:%SZ
}

# Write an event to the interceptor's own container log. PID 1 is the entrypoint
# tail, so its stdout is the container stream docker compose captures: the line
# lands in the per-protocol run.log, next to metrics.csv. It carries the host
# instant the change took effect, which docker's own timestamp does not -- the
# docker exec round trip adds ~100ms on top of it.
# NET_LOG_LABEL, when set by the caller, tags the line with the benchmark phase.
log_event() {
  local event="$1" details="${2:-}"
  local msg="${event} at $(_now_stamp)"
  [ -n "${NET_LOG_LABEL:-}" ] && msg="${msg} phase=\"${NET_LOG_LABEL}\""
  [ -n "$details" ] && msg="${msg} ${details}"
  docker exec -e "NET_LOG_MSG=[netem] ${msg}" "$INTERCEPTOR_CONTAINER" \
    bash -c 'echo "$NET_LOG_MSG" > /proc/1/fd/1' >/dev/null 2>&1 || true
}

detect_target() {
  local iface
  iface=$(_interceptor_server_iface)
  echo "$INTERCEPTOR_CONTAINER $iface network-interceptor"
}

# Every command that changes the network (set, reset, disconnect, reconnect)
# prints one machine-readable line on stdout:
#   APPLIED_NS=<ns>
# the instant the change took effect, read with `date +%s%N` inside the same
# `docker exec` that ran tc/iptables, right after they returned. It leaves out
# the docker exec round trip and the other execs of the command, which a host
# clock read before or after the call would include. benchmark/network.py takes
# it as the instant a phase starts.
# reconnect also prints RULES_REMOVED=1 when it removed a disconnect's rules
# (forwarding came back at its APPLIED_NS) and RULES_REMOVED=0 when there were
# none.
# Assumption: the interceptor and the subscribers run on one host (one VM per
# cell), so they read the same kernel CLOCK_REALTIME and APPLIED_NS is
# comparable with the receivers' t1_ns.

# Defined inside the container ahead of every stamped script. Runs a command
# that deletes a tc qdisc or an iptables rule and tells "removed" (returns 0)
# from "there was nothing to remove" (returns 1), which is how reset and
# reconnect stay idempotent. Any other failure (no permission, unknown device,
# bad option) prints the command's error and exits the whole script non-zero,
# so no applied instant is stamped. Matches the kernel/tool messages for a
# missing root qdisc and a missing rule (iptables-legacy and iptables-nft).
# The outage toggler keeps its schedule and pidfile in OUTAGE_RUN_DIR and logs to
# OUTAGE_LOG, the interceptor's /run and stdout; tests/test_bandwidth_sh.py runs
# these helpers on the host and points both at a directory of its own.
_CONTAINER_HELPERS='
remove_if_present() {
  local err
  err=$("$@" 2>&1 >/dev/null) && return 0
  case "$err" in
    *"Cannot delete qdisc with handle of zero"* \
    | *"RTNETLINK answers: No such file or directory"* \
    | *"does a matching rule exist in that chain"*)
      return 1 ;;
  esac
  echo "$* failed: $err" >&2
  exit 1
}

is_running() {
  local state
  state=$(awk "{print \$3}" "/proc/$1/stat" 2>/dev/null || true)
  [ -n "$state" ] && [ "$state" != Z ]
}

OUTAGE_RUN_DIR="${OUTAGE_RUN_DIR:-/run}"
OUTAGE_LOG="${OUTAGE_LOG:-/proc/1/fd/1}"

start_outages() {
  local pid waited=0
  outage-toggler "$OUTAGE_RUN_DIR/outage-toggler.pid" "$@" < "$OUTAGE_RUN_DIR/outages" > "$OUTAGE_LOG" 2>&1 &
  pid=$!
  until [ -e "$OUTAGE_RUN_DIR/outage-toggler.pid" ]; do
    if ! is_running "$pid"; then
      wait "$pid" && return 0  # a short schedule can start and end between two checks
      echo "the outage toggler did not start (its error is in the interceptor log)" >&2
      exit 1
    fi
    waited=$((waited + 1))
    if [ "$waited" -gt 200 ]; then
      echo "the outage toggler did not start within 2 s" >&2
      exit 1
    fi
    sleep 0.01
  done
}

remove_reverse_netem() {
  if tc qdisc show dev "$PUB" root | grep -q "^qdisc netem"; then
    tc qdisc del dev "$PUB" root
  fi
}

stop_outages() {
  local pid waited=0
  [ -e "$OUTAGE_RUN_DIR/outage-toggler.pid" ] || return 0
  pid=$(cat "$OUTAGE_RUN_DIR/outage-toggler.pid")
  if ! is_running "$pid"; then
    rm -f "$OUTAGE_RUN_DIR/outage-toggler.pid"
    return 0
  fi
  kill "$pid" 2>/dev/null || true
  while [ -e "$OUTAGE_RUN_DIR/outage-toggler.pid" ]; do
    waited=$((waited + 1))
    if [ "$waited" -gt 200 ]; then
      echo "the outage toggler (pid ${pid}) did not stop within 2 s" >&2
      exit 1
    fi
    sleep 0.01
  done
}
'

# Runs a bash script in a container under `set -e` and, only when the script
# succeeds, appends the container's wall clock in ns as the last stdout line:
# the instant the script left in APPLIED_AT, or the clock read once it ended.
_exec_stamped() {
  local container="$1" script="$2"
  docker exec "$container" bash -c "set -e
${_CONTAINER_HELPERS}
${script}
APPLIED_AT=\${APPLIED_AT:-\$(date +%s%N)}
echo \"\$APPLIED_AT\""
}

# Prints the stamp _exec_stamped appended to its output (its last line).
# Fails, printing nothing on stdout, when that line is not an integer: the
# script did not run to the end.
_applied_stamp() {
  local output="$1"
  local stamp="${output##*$'\n'}"
  if [[ ! "$stamp" =~ ^[0-9]+$ ]]; then
    echo "Error: the interceptor returned no applied instant (last line: '${stamp}')" >&2
    return 1
  fi
  echo "$stamp"
}

# Runs a network change with _exec_stamped and prints its instant as the
# APPLIED_NS=<ns> line. Leaves the instant in APPLIED_STAMP and the script's
# own stdout, the stamp left out, in SCRIPT_OUTPUT. Fails, printing nothing on
# stdout, when the exec fails or does not end with a stamp: an exec that dies
# after the script printed something must not pass for a change that applied.
_apply_stamped() {
  local container="$1" script="$2" output status
  output=$(_exec_stamped "$container" "$script")
  status=$?
  if [ "$status" -ne 0 ]; then
    echo "Error: the change failed in ${container} (exit status ${status}); no applied instant" >&2
    return 1
  fi
  APPLIED_STAMP=$(_applied_stamp "$output") || return 1
  SCRIPT_OUTPUT=""
  [[ "$output" == *$'\n'* ]] && SCRIPT_OUTPUT="${output%$'\n'*}"
  echo "APPLIED_NS=${APPLIED_STAMP}"
}

# Defines PUB and SERVER inside the interceptor: its interfaces on the
# publisher network (10.0.1.x) and on the server network (10.0.2.x).
_FORWARD_IFACES='
PUB=$(ip -4 -brief addr show | awk "/10\.0\.1\./{print \$1; exit}" | cut -d@ -f1)
SERVER=$(ip -4 -brief addr show | awk "/10\.0\.2\./{print \$1; exit}" | cut -d@ -f1)
'

# netem's loss for the phase: independent per packet, or, with a burst length,
# Gilbert-Elliott (gemodel) with the same average loss and bursts of that many
# packets on average (p/(p+r) = loss, 1/r = burst length, every packet of the
# bad state lost).
_loss_spec() {
  local loss="$1" burst="$2"
  if [ -z "$burst" ]; then
    echo "loss ${loss}"
    return
  fi
  awk -v l="${loss%\%}" -v n="$burst" 'BEGIN {
    r = 100 / n; p = l * r / (100 - l)
    printf "loss gemodel %.6f%% %.6f%%", p, r
  }'
}

# Whether _loss_spec can turn this loss into bursts of this many packets: a
# loss above 0% and at most burst/(burst+1), past which gemodel's p exceeds
# 100% and tc refuses it ("Illegal loss gemodel p").
_loss_burst_fits() {
  local loss="$1" burst="$2"
  [[ "$burst" =~ ^[1-9][0-9]*$ ]] && [[ "$loss" =~ ^[0-9]+(\.[0-9]+)?%$ ]] || return 1
  awk -v l="${loss%\%}" -v n="$burst" 'BEGIN { exit !(l > 0 && l <= 100 * n / (n + 1)) }'
}

# Starts the outage toggler on a schedule file (see outage-toggler.pl): it cuts
# the link with `loss 100%` for each outage and restores `loss 0%` after it, in
# both directions at once, on the two netems the change just applied (see
# tc_apply). The script anchors the schedule on the instant it leaves in
# APPLIED_AT, which _exec_stamped reports as the change's applied instant, so
# the outages are counted from APPLIED_NS.
_outages_script() {
  local schedule_file="$1" forward_line="$2" reverse_line="$3"
  [ -s "$schedule_file" ] || return 0
  echo "
    cat > \"\$OUTAGE_RUN_DIR/outages\" <<'OUTAGES'
$(cat "$schedule_file")
OUTAGES
    APPLIED_AT=\$(date +%s%N)
    start_outages \"\$APPLIED_AT\" '${forward_line}' \"${reverse_line}\"
  "
}

# Whether every line of an outages file is `<start_us> <duration_us>`.
_outages_file_valid() {
  local file="$1"
  [ -r "$file" ] && ! grep -Evq '^[0-9]+ [1-9][0-9]*$' "$file"
}

tc_apply() {
  local container="$1" iface="$2" rate="$3"
  local delay="${4:-0ms}" loss="${5:-0%}" jitter="${6:-0ms}" distribution="${7:-}"
  local loss_burst="${8:-}" seed="${9:-}" outages_file="${10:-}" queue_limit="${11:-}"
  local preserve_order="${12:-}"

  local dist_flag=""
  if [ -n "$distribution" ] && [ "$delay" != "0ms" ] && [ "$jitter" != "0ms" ]; then
    dist_flag="distribution $distribution"
  fi

  # queue_limit (packets) bounds the queue behind a rate cap; unset, netem's
  # default of 1000 packets holds about 5 s at 2 Mbps. `set` takes it only with
  # a bandwidth, the only case with a queue to bound.
  #
  # The bound must not count the packets that are only waiting out the delay:
  # netem's own limit covers its whole time queue, so a 30 ms delay at the
  # source's rate (about 11 packets) plus an IDR burst overflowed 40 packets
  # even at 100mbit. The netem leaf therefore keeps its
  # default limit and holds only the delay line, and a pfifo child of it
  # (handle 20:) is the bottleneck's queue: netem hands a packet to its child
  # when the packet's delay is over (sch_netem.c, netem_dequeue), and the htb
  # class pulls from that child at the cap's rate, so the child holds exactly
  # the packets waiting for the cap and drops at its tail once it holds
  # queue_limit of them. Delay then queue is the same pipeline as a router
  # queue followed by propagation, as the delay is the same for every packet.
  # preserve_order: netem draws a delay per packet, so with jitter a packet can
  # leave before the one sent ahead of it (tc-netem(8)): with 30 ms +- J the
  # interceptor reordered 56-76 % of the packets in our measurements, and QUIC
  # and TCP read reordering as loss. A netem with a rate queues each packet
  # behind the previous one, so none overtakes another; 1gbit is far above any
  # lane, so the rate itself shapes nothing, but the jitter then accumulates
  # like a queue's delay instead of staying uniform +- J, and the measured
  # delay is what to report.
  local order_flag=""
  if [ -n "$preserve_order" ]; then
    order_flag="rate 1gbit"
  fi

  local leaf_queue=""
  if [ -n "$queue_limit" ]; then
    leaf_queue="pfifo limit ${queue_limit}"
  fi

  # A replace that names no seed carries on netem's random sequence; naming
  # the same seed again restarts it, so a phase draws the same sequence every run.
  # A host kernel without netem's seed attribute drops it without an error, so
  # the change reads it back and fails, stamping no instant, when it did not stick.
  local loss_spec seed_flag="" seed_check=""
  loss_spec=$(_loss_spec "$loss" "$loss_burst")
  if [ -n "$seed" ]; then
    seed_flag="seed ${seed}"
    seed_check="tc qdisc show dev ${iface} | grep -Eq 'netem .* seed ${seed}( |\$)' \
      || { echo 'netem did not keep seed ${seed}: the host kernel ignores it, so the phase would not repeat' >&2; exit 1; }"
  fi

  # A qdisc shapes only what leaves its interface, so the netem on iface (the
  # server side) holds the publisher -> subscriber path, and the subscriber's
  # feedback (ACKs, NAKs, RTCP) leaves through the publisher-side interface,
  # PUB. The phase's delay and jitter apply there too, so both are one way and
  # the RTT grows by twice the delay, as on a real path; an outage cuts there
  # too. Rate and loss stay on the publisher -> subscriber path. The reverse
  # jitter draws from its own seed, the phase's with bit 31 flipped: phase seeds
  # are below 2^31, so it never repeats a forward sequence. With no delay,
  # jitter or outages, PUB has no qdisc.
  local reverse_netem="" reverse_seed_flag="" reverse_seed_check=""
  if [ "$delay" != "0ms" ] || [ "$jitter" != "0ms" ] || [ -n "$outages_file" ]; then
    reverse_netem="netem delay ${delay} ${jitter} ${dist_flag} ${order_flag}"
    if [ -n "$seed" ]; then
      local reverse_seed=$(( seed ^ 2147483648 ))
      reverse_seed_flag="seed ${reverse_seed}"
      reverse_seed_check="tc qdisc show dev \"\$PUB\" | grep -Eq 'netem .* seed ${reverse_seed}( |\$)' \
        || { echo 'netem did not keep seed ${reverse_seed} on the reverse path' >&2; exit 1; }"
    fi
  fi

  # The toggler of a previous outages phase stops (restoring the link) before
  # the qdiscs change, so it never toggles the new netems; with outages, this
  # change starts its own on the netems it applies, which then always exist.
  local leaf="parent 1:10 handle 10:" outages_script="" outage_count=0 outage_ms=0
  [ -z "$rate" ] && leaf="root"
  if [ -n "$outages_file" ]; then
    outages_script=$(_outages_script "$outages_file" \
      "qdisc change dev ${iface} ${leaf} netem delay ${delay} ${jitter} ${dist_flag} ${order_flag}" \
      "qdisc change dev \$PUB root ${reverse_netem}")
    read -r outage_count outage_ms < <(awk '{ n++; us += $2 } END { printf "%d %.3f", n, us / 1000 }' "$outages_file")
  fi

  # The new condition replaces the old one in place: no step removes the
  # shaping first, so a transition never leaves the link unimpaired, also
  # between two impaired phases. `tc qdisc replace` swaps a root qdisc
  # atomically (and changes a netem in place), but it cannot change an htb, so
  # an htb root that is already there is kept and only its class and its netem
  # leaf are replaced. Residual: going from no htb root (unlimited or netem
  # only) to a rate, the new htb has no class 1:10 until the next tc call in
  # this exec, and htb sends unclassified traffic unshaped in the meantime.
  _apply_stamped "$container" "
    ${_FORWARD_IFACES}
    stop_outages
    if [ -n '${reverse_netem}' ]; then
      tc qdisc replace dev \"\$PUB\" root ${reverse_netem} ${reverse_seed_flag}
      ${reverse_seed_check}
    else
      remove_reverse_netem
    fi
    if [ -n '${rate}' ]; then
      if ! tc qdisc show dev ${iface} root | grep -q '^qdisc htb 1: root'; then
        tc qdisc replace dev ${iface} root handle 1: htb default 10
      fi
      tc class replace dev ${iface} parent 1: classid 1:10 htb rate ${rate} ceil ${rate}
      if [ '${delay}' != '0ms' ] || [ '${loss}' != '0%' ] || [ '${jitter}' != '0ms' ] || [ -n '${leaf_queue}' ] \
          || [ -n '${outages_file}' ]; then
        tc qdisc replace dev ${iface} parent 1:10 handle 10: netem delay ${delay} ${jitter} ${dist_flag} ${order_flag} ${loss_spec} ${seed_flag}
        ${seed_check}
        # The bottleneck's queue, replaced in place so a step keeps what it
        # holds; without queue_limit, a child left by an earlier phase goes
        # back to netem's default bound instead of being removed, which would
        # leave netem a noop child that drops everything.
        if [ -n '${leaf_queue}' ]; then
          tc qdisc replace dev ${iface} parent 10:1 handle 20: ${leaf_queue}
        elif tc qdisc show dev ${iface} | grep -q '^qdisc pfifo 20: parent 10:1'; then
          tc qdisc replace dev ${iface} parent 10:1 handle 20: pfifo limit 1000
        fi
      else
        remove_if_present tc qdisc del dev ${iface} parent 1:10 || true  # 1: no netem leaf
      fi
    else
      tc qdisc replace dev ${iface} root netem delay ${delay} ${jitter} ${dist_flag} ${order_flag} ${loss_spec} ${seed_flag}
      ${seed_check}
    fi
    ${outages_script}
  " || return 1

  log_event "applied" "rate=${rate:-unlimited} delay=${delay} jitter=${jitter} loss=${loss}${loss_burst:+ loss_burst=${loss_burst}} distribution=${distribution:-none}${leaf_queue:+ queue_limit=${queue_limit}}${order_flag:+ preserve_order=1}${seed:+ seed=${seed}}${outages_file:+ outages=${outage_count} outage_ms=${outage_ms}} applied_ns=${APPLIED_STAMP}"
}

tc_clear() {
  local container="$1" iface="$2"

  local had_shaping
  had_shaping=$(docker exec "$container" bash -c \
    "tc qdisc show dev ${iface} 2>/dev/null | grep -cE ' (htb|netem) ' || true")
  _apply_stamped "$container" "
    ${_FORWARD_IFACES}
    stop_outages
    remove_reverse_netem
    remove_if_present tc qdisc del dev ${iface} root || true  # 1: nothing to remove
  " || return 1

  # Inside a benchmark phase (NET_LOG_LABEL set) always log, so a phase that
  # applies no restrictions still shows up in run.log. Off the benchmark, stay
  # quiet when there was nothing to remove.
  if [ "${had_shaping:-0}" -gt 0 ] 2>/dev/null; then
    log_event "cleared" "shaping removed, now unlimited applied_ns=${APPLIED_STAMP}"
  elif [ -n "${NET_LOG_LABEL:-}" ]; then
    log_event "cleared" "nothing to remove, already unlimited applied_ns=${APPLIED_STAMP}"
  fi
}

tc_status_human() {
  local container="$1" iface="$2"

  local class_out netem_out
  class_out=$(docker exec "$container" tc class show dev "$iface" 2>/dev/null)
  netem_out=$(docker exec "$container" tc qdisc show dev "$iface" 2>/dev/null | grep netem || true)

  local rate
  rate=$(echo "$class_out" | awk '/rate/{for(i=1;i<=NF;i++) if($i=="rate"){print $(i+1); exit}}')

  local delay jitter loss
  delay=$(echo  "$netem_out" | awk '/delay/{for(i=1;i<=NF;i++) if($i=="delay"){print $(i+1); exit}}')
  jitter=$(echo "$netem_out" | awk '/delay/{for(i=1;i<=NF;i++) if($i=="delay"){print $(i+2); exit}}')
  loss=$(echo   "$netem_out" | awk '/loss/{for(i=1;i<=NF;i++) if($i=="loss"){print $(i+1); exit}}')

  if [ -z "$rate" ]; then
    echo "  No active tc rules (unlimited)"
  else
    echo "  rate:   ${rate}"
    echo "  delay:  ${delay:-0ms}"
    echo "  jitter: ${jitter:-0ms}"
    echo "  loss:   ${loss:-0%}"
  fi

  local reverse_delay reverse_jitter
  read -r reverse_delay reverse_jitter < <(docker exec "$container" bash -c "${_FORWARD_IFACES}"' tc qdisc show dev "$PUB" root' \
    2>/dev/null | awk '/netem/{for(i=1;i<=NF;i++) if($i=="delay"){j=$(i+2); print $(i+1), (j ~ /^[0-9.]+(us|ms|s)$/ ? j : ""); exit}}')
  echo "  reverse path (subscriber -> publisher): delay ${reverse_delay:-0ms}, jitter ${reverse_jitter:-0ms}"
}

case "$1" in
  set)
    shift
    rate="" delay="0ms" loss="0%" jitter="0ms" distribution="" loss_burst="" queue_limit="" seed="" outages="" preserve_order=""
    while [ $# -gt 0 ]; do
      case "$1" in
        bandwidth)    rate="$2";         shift 2 ;;
        delay)        delay="$2";        shift 2 ;;
        loss)         loss="$2";         shift 2 ;;
        jitter)       jitter="$2";       shift 2 ;;
        distribution) distribution="$2"; shift 2 ;;
        loss_burst)   loss_burst="$2";   shift 2 ;;
        queue_limit)  queue_limit="$2";  shift 2 ;;
        preserve_order) preserve_order=1; shift ;;
        seed)         seed="$2";         shift 2 ;;
        outages)      outages="$2";      shift 2 ;;
        *) echo "Unknown keyword: $1"; echo "Usage: $0 set [bandwidth <rate>] [delay <val>] [loss <val>] [jitter <val>] [distribution <dist>] [loss_burst <packets>] [queue_limit <packets>] [preserve_order] [seed <n>] [outages <file>]"; exit 1 ;;
      esac
    done
    if [ -n "$loss_burst" ] && ! _loss_burst_fits "$loss" "$loss_burst"; then
      echo "Error: loss_burst takes a whole number of packets N and a loss above 0% and at most N/(N+1) (83.3% for 5)"
      exit 1
    fi
    if [ -n "$outages" ] && { [ "$loss" != "0%" ] || [ -n "$loss_burst" ]; }; then
      echo "Error: outages is the phase's loss; it takes no loss or loss_burst"
      exit 1
    fi
    if [ -n "$outages" ] && ! _outages_file_valid "$outages"; then
      echo "Error: outages takes a readable file of '<start_us> <duration_us>' lines (duration above 0)"
      exit 1
    fi
    if [ -n "$queue_limit" ] && [[ ! "$queue_limit" =~ ^[1-9][0-9]*$ ]]; then
      echo "Error: queue_limit must be a whole number of packets above 0"
      exit 1
    fi
    if [ -n "$queue_limit" ] && [ -z "$rate" ]; then
      echo "Error: queue_limit bounds the queue behind a rate cap; it needs a bandwidth"
      exit 1
    fi
    if [ -n "$seed" ] && [[ ! "$seed" =~ ^[0-9]+$ ]]; then
      echo "Error: seed must be a non-negative integer"
      exit 1
    fi
    if [ -n "$distribution" ] && [ "$delay" = "0ms" ]; then
      echo "Error: distribution requires delay to be set (netem needs a non-zero base delay)"
      exit 1
    fi
    if [ -z "$rate" ] && [ "$delay" = "0ms" ] && [ "$loss" = "0%" ] && [ "$jitter" = "0ms" ] && [ -z "$outages" ]; then
      echo "Usage: $0 set [bandwidth <rate>] [delay <val>] [loss <val>] [jitter <val>] [distribution <dist>] [loss_burst <packets>] [queue_limit <packets>] [preserve_order] [seed <n>] [outages <file>]"
      echo "  bandwidth:    bandwidth limit (e.g., 2mbit, 500kbit)"
      echo "  delay:        one-way latency, applied to both directions (e.g., 50ms adds 100ms to the RTT)"
      echo "                (delay and jitter shape both directions; rate and loss only publisher -> subscriber)"
      echo "  loss:         packet loss percentage (e.g., 1%)"
      echo "  jitter:       delay variation (e.g., 10ms), drawn independently in each direction"
      echo "  distribution: jitter distribution: normal, uniform, pareto, paretonormal (requires delay and jitter)"
      echo "  loss_burst:   lose the loss in bursts of this many packets on average (netem gemodel)"
      echo "  queue_limit:  packets the queue behind the bandwidth cap holds before it drops (needs bandwidth;"
      echo "                netem's default is 1000)"
      echo "  preserve_order: keep the packets in order under jitter (adds rate 1gbit to netem in both directions)"
      echo "  seed:         seed for netem's random sequence (reapplied on every change)"
      echo "  outages:      file of '<start_us> <duration_us>' lines: cut the link (loss 100%) in both"
      echo "                directions for each, counted from the instant the change takes effect"
      echo "At least one keyword is required."
      exit 1
    fi
    read -r target_container target_iface target_method <<< "$(detect_target)"
    echo "Interception method: ${target_method} (${target_container}:${target_iface})"
    echo "Setting bandwidth to ${rate}, delay ${delay}, loss ${loss}, jitter ${jitter}${distribution:+, distribution ${distribution}}"
    tc_apply "$target_container" "$target_iface" "$rate" "$delay" "$loss" "$jitter" "$distribution" "$loss_burst" "$seed" "$outages" "$queue_limit" "$preserve_order" || exit 1
    echo "Done."
    ;;

  reset)
    read -r target_container target_iface target_method <<< "$(detect_target)"
    echo "Interception method: ${target_method} (${target_container}:${target_iface})"
    echo "Removing all traffic shaping rules..."
    tc_clear "$target_container" "$target_iface" || exit 1
    echo "Done."
    ;;

  status)
    read -r target_container target_iface target_method <<< "$(detect_target)"
    echo "Interception method: ${target_method} (${target_container}:${target_iface})"
    echo ""
    echo "=== Current network conditions ==="
    tc_status_human "$target_container" "$target_iface"
    ;;

  scenario)
    read -r target_container target_iface target_method <<< "$(detect_target)"
    echo "Interception method: ${target_method} (${target_container}:${target_iface})"
    trap 'echo ""; echo "Interrupted - resetting network..."; tc_clear "$target_container" "$target_iface"; exit 1' INT TERM

    echo "=== Running bandwidth degradation scenario ==="
    echo ""
    echo "[Phase 1] Normal: 5 Mbps for 30s"
    tc_apply "$target_container" "$target_iface" "5mbit"
    sleep 30

    echo ""
    echo "[Phase 2] Degraded: 2 Mbps for 30s"
    tc_apply "$target_container" "$target_iface" "2mbit"
    sleep 30

    echo ""
    echo "[Phase 3] Severely limited: 500 Kbps for 30s"
    tc_apply "$target_container" "$target_iface" "500kbit"
    sleep 30

    echo ""
    echo "[Phase 4] Near-zero: 100 Kbps + 200ms delay + 5% loss for 30s"
    tc_apply "$target_container" "$target_iface" "100kbit" "200ms" "5%"
    sleep 30

    echo ""
    echo "[Phase 5] Recovery: back to 5 Mbps for 30s"
    tc_apply "$target_container" "$target_iface" "5mbit"
    sleep 30

    echo ""
    echo "=== Scenario complete ==="
    tc_clear "$target_container" "$target_iface"
    ;;

  disconnect)
    echo "Blocking all forwarded traffic (ICMP network unreachable)..."
    _apply_stamped "$INTERCEPTOR_CONTAINER" "${_FORWARD_IFACES}"'
      iptables -I FORWARD -i "$PUB"    -o "$SERVER" -j REJECT --reject-with icmp-net-unreachable
      iptables -I FORWARD -i "$SERVER" -o "$PUB"    -j REJECT --reject-with icmp-net-unreachable
    ' || exit 1
    log_event "disconnected" "all forwarded traffic rejected (icmp-net-unreachable) applied_ns=${APPLIED_STAMP}"
    echo "Done."
    ;;

  reconnect)
    echo "Restoring forwarded traffic..."
    _apply_stamped "$INTERCEPTOR_CONTAINER" "${_FORWARD_IFACES}"'
      removed=0
      remove_if_present iptables -D FORWARD -i "$PUB"    -o "$SERVER" -j REJECT --reject-with icmp-net-unreachable && removed=1
      remove_if_present iptables -D FORWARD -i "$SERVER" -o "$PUB"    -j REJECT --reject-with icmp-net-unreachable && removed=1
      echo "$removed"
    ' || exit 1
    rules_removed="${SCRIPT_OUTPUT##*$'\n'}"
    echo "RULES_REMOVED=${rules_removed}"
    if [ "$rules_removed" = "1" ]; then
      log_event "reconnected" "forwarded traffic restored applied_ns=${APPLIED_STAMP}"
    fi
    echo "Done."
    ;;

  *)
    echo "Usage: $0 {set|reset|status|scenario|disconnect|reconnect}"
    echo ""
    echo "Commands:"
    echo "  set [bandwidth <rate>] [delay <val>] [loss <val>] [jitter <val>] [distribution <dist>] [loss_burst <packets>] [queue_limit <packets>] [preserve_order] [seed <n>] [outages <file>]  - Set network conditions (auto-detects target)"
    echo "  reset                               - Remove all traffic shaping rules (auto-detects target)"
    echo "  status                              - Show current network conditions (auto-detects target)"
    echo "  scenario                            - Run degradation scenario"
    echo "  disconnect                          - Block all traffic (ICMP unreachable)"
    echo "  reconnect                           - Restore traffic after disconnect"
    echo ""
    echo "All shaping is applied on the network-interceptor, which every profile routes through."
    ;;
esac
