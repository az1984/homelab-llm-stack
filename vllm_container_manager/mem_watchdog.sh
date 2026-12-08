#!/usr/bin/env bash
# mem_watchdog.sh — node-local OOM guard for GB10 (unified memory) nodes.  v2
#
# Why node-local: when a Spark runs out of unified memory, userspace starves
# and SSH dies (ping still answers), so a watchdog on another host can't act.
#
# v2 (2026-11-17), after v1 tripped at 920 MiB and docker kill took 8 s:
#   - Runs as root. Kill path is the kernel: write "1" to each container's
#     cgroup v2 cgroup.kill (resolved ahead of time) — a builtin redirect,
#     no fork, no docker daemon round-trip. docker kill is the fallback.
#   - Exempt from the kernel OOM killer (oom_score_adj -1000).
#   - Polls every 0.25 s with no per-tick fork (read -t on an idle fd).
#   - Two levels so tight-but-working configs survive: WARN (log only) at
#     4 GiB, KILL at 2 GiB. System services use ~2-3 GiB on these nodes, so
#     4+ GiB free at steady state is fine. Kernel kill is ms-fast; phosphorus
#     survived a dip to 920 MiB, so 2 GiB is still a safe trigger.
#
# Usage:  sudo mem_watchdog.sh [NAME_PATTERN] [KILL_GIB] [INTERVAL_S] [WARN_GIB]
#   e.g.  sudo nohup ~/mem_watchdog.sh vllm--qwen38-flash-next-- 2 0.25 4 >/dev/null 2>&1 &
# Log:    /tmp/mem_watchdog.log (override with WATCHDOG_LOG)
# Stop:   sudo pkill -f mem_watchdog.sh
# One-shot: exits 2 after tripping; re-run it before the next load attempt.
set -u

PATTERN="${1:-vllm--}"
MIN_GIB="${2:-2}"
INTERVAL="${3:-0.25}"
WARN_GIB="${4:-4}"
LOG="${WATCHDOG_LOG:-/tmp/mem_watchdog.log}"
CGROUP_ROOT="${CGROUP_ROOT:-/sys/fs/cgroup}"
HEARTBEAT_S=30
DISCOVER_S=5

min_kb=$(( MIN_GIB * 1024 * 1024 ))
warn_kb=$(( WARN_GIB * 1024 * 1024 ))
in_warn=0

log() { printf '%(%F %T)T %s\n' -1 "$*" >>"$LOG"; }

if [[ $EUID -ne 0 && "${WATCHDOG_ALLOW_NONROOT:-0}" != "1" ]]; then
  echo "mem_watchdog: run as root (sudo) — needed for cgroup.kill and oom_score_adj" >&2
  exit 1
fi
command -v docker >/dev/null 2>&1 || { echo "mem_watchdog: docker not found" >&2; exit 1; }

# Sets AVAIL_KB (global) — no command substitution, so no subshell fork per tick.
AVAIL_KB=0
read_avail_kb() {
  local k v _
  while read -r k v _; do
    if [[ $k == MemAvailable: ]]; then AVAIL_KB=$v; return 0; fi
  done </proc/meminfo
  return 1
}

# Idle fd for fork-free sleeping: read -t times out because nothing ever writes.
if exec {IDLE_FD}<> <(:) 2>/dev/null; then
  nap() { read -r -t "$INTERVAL" -u "$IDLE_FD" _ || true; }
else
  nap() { sleep "$INTERVAL"; }
fi

# Container id -> cgroup.kill path ("" if unresolvable).
declare -A KILLF=()
sig=""

discover() {
  local -a ids=()
  local id pid rel line f newsig=""
  mapfile -t ids < <(docker ps -q --no-trunc --filter "name=${PATTERN}" 2>/dev/null)
  KILLF=()
  for id in "${ids[@]}"; do
    [[ -n $id ]] || continue
    f=""
    pid=$(docker inspect -f '{{.State.Pid}}' "$id" 2>/dev/null) || pid=""
    if [[ -n $pid && -r /proc/$pid/cgroup ]]; then
      rel=""
      while IFS= read -r line; do
        [[ $line == 0::* ]] && rel=${line#0::}
      done <"/proc/$pid/cgroup"
      [[ -n $rel && -w "${CGROUP_ROOT}${rel}/cgroup.kill" ]] && f="${CGROUP_ROOT}${rel}/cgroup.kill"
    fi
    KILLF[$id]=$f
    newsig+="${id:0:12}:${f:+cg} "
  done
  if [[ $newsig != "$sig" ]]; then
    sig=$newsig
    log "tracking ${#KILLF[@]} container(s): ${sig:-none} (cg=kernel kill ready; blank=docker fallback)"
  fi
}

trip() {
  local avail_kb=$1 id f n_cg=0 n_dk=0
  local -a rest=()
  local -A done_cg=() todo=()
  # 1) Kernel kill first: builtin writes, no forks.
  for id in "${!KILLF[@]}"; do
    f=${KILLF[$id]}
    if [[ -n $f ]] && { echo 1 >"$f"; } 2>/dev/null; then
      n_cg=$(( n_cg + 1 )); done_cg[$id]=1
    else
      todo[$id]=1
    fi
  done
  log "TRIP avail=$(( avail_kb / 1024 ))MiB < ${MIN_GIB}GiB — cgroup.kill sent to ${n_cg} container(s)"
  # 2) Unresolved ones, plus any started since last discovery: docker kill (deduped).
  mapfile -t rest < <(docker ps -q --no-trunc --filter "name=${PATTERN}" 2>/dev/null)
  for id in "${rest[@]}"; do
    [[ -n $id && -z ${done_cg[$id]:-} ]] && todo[$id]=1
  done
  for id in "${!todo[@]}"; do
    docker kill "$id" >>"$LOG" 2>&1 && n_dk=$(( n_dk + 1 ))
  done
  log "docker kill fallback: ${n_dk}; lowest avail seen $(( low_kb / 1024 ))MiB; exiting"
  exit 2
}

if { echo -1000 >/proc/$$/oom_score_adj; } 2>/dev/null; then oomnote="oom_score_adj=-1000"; else oomnote="oom_score_adj NOT set"; fi
log "start v2 host=$(hostname) pattern=${PATTERN} warn=${WARN_GIB}GiB kill=${MIN_GIB}GiB interval=${INTERVAL}s ${oomnote}"

read_avail_kb || { log "cannot read MemAvailable"; exit 1; }
low_kb=$AVAIL_KB
discover
last_disc=$SECONDS
last_hb=-$HEARTBEAT_S

while :; do
  read_avail_kb || { log "cannot read MemAvailable"; exit 1; }
  avail_kb=$AVAIL_KB
  TICKS=$(( ${TICKS:-0} + 1 ))
  (( avail_kb < low_kb )) && low_kb=$avail_kb
  (( avail_kb < min_kb )) && trip "$avail_kb"
  if (( avail_kb < warn_kb && ! in_warn )); then
    in_warn=1; log "WARN avail=$(( avail_kb / 1024 ))MiB < ${WARN_GIB}GiB (kill at ${MIN_GIB}GiB)"
  elif (( avail_kb >= warn_kb && in_warn )); then
    in_warn=0; log "recovered avail=$(( avail_kb / 1024 ))MiB >= ${WARN_GIB}GiB"
  fi

  if (( SECONDS - last_disc >= DISCOVER_S )); then discover; last_disc=$SECONDS; fi
  if (( SECONDS - last_hb >= HEARTBEAT_S )); then
    log "ok avail=$(( avail_kb / 1024 ))MiB low=$(( low_kb / 1024 ))MiB tracked=${#KILLF[@]}"
    last_hb=$SECONDS
  fi
  nap
done
