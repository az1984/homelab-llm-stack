#!/usr/bin/env bash
# spark_node_hygiene.sh - run on helium.
#
# For each Spark node, over ssh:
#   1. NetworkManager: stop it managing the ConnectX "twin" interfaces (enP2p...),
#      and delete any profile bound to or active on a twin (the stray DHCP loop).
#      The static fabric profile on enp1s0f0np0 is never touched.
#   2. memlog: install the generic memory logger as a systemd service
#      (/usr/local/bin/memlog.sh -> /var/log/memlog/memlog.log, 14-day rotation),
#      and stop the old manual dsv4-memlog.sh loop if it is running.
#
# Usage:
#   ./spark_node_hygiene.sh                 # plan only: shows what would change, changes nothing
#   ./spark_node_hygiene.sh --apply         # make the changes on all four nodes
#   ./spark_node_hygiene.sh --apply silicon aluminium   # only the named nodes
#
# Safety:
#   - Plan mode is the default.
#   - A node is skipped for step 1 if any twin interface carries an IPv4 address.
#   - Profiles whose name starts with spark_ are never deleted.
#   - If the fabric port's IPv4 address changes during step 1, the run stops there
#     and does not continue to the remaining nodes.
#   - Needs passwordless sudo for admin on the nodes (the orchestrator already relies on it).
#
# Works with macOS's bash 3.2.

set -u

SSH_USER="admin"
NODES="magnesium:192.168.2.42 aluminium:192.168.2.43 silicon:192.168.2.44 phosphorus:192.168.2.45"
SSH_OPTS="-o BatchMode=yes -o ConnectTimeout=8"
REMOTE_PATH="/tmp/spark_node_hygiene_remote.sh"

MODE="plan"
WANT=""
for arg in "$@"; do
  case "$arg" in
    --apply) MODE="apply" ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    -*) echo "Unknown option: $arg" >&2; exit 2 ;;
    *) WANT="$WANT $arg" ;;
  esac
done

# ---------------------------------------------------------------------------
# Payload that runs on each node. Arg 1: plan | apply
# ---------------------------------------------------------------------------
remote_payload() {
cat <<'REMOTE_EOF'
#!/usr/bin/env bash
set -u
MODE="${1:-plan}"
HOST="$(hostname -s)"
say() { echo "  [$HOST] $*"; }
NM_RESULT="skip"
MEM_RESULT="skip"
finish() { echo "RESULT nm=${NM_RESULT} memlog=${MEM_RESULT}"; exit "${1:-0}"; }

if ! sudo -n true 2>/dev/null; then
  say "FAIL: sudo wants a password on this node. Nothing changed."
  NM_RESULT="fail"; MEM_RESULT="fail"; finish 3
fi

# ======================= 1. NetworkManager twins =======================
# Rule: only ever ADD twins to NetworkManager's unmanaged list; never replace
# what other config files already say. Nodes differ: some let networkd own the
# fabric (90-mellanox-unmanaged.conf: driver:mlx5_core), some use an NM profile.
CONF=/etc/NetworkManager/conf.d/99-unmanage-fabric-twins.conf
BAK=/etc/NetworkManager/conf.d/.99-unmanage-fabric-twins.conf.bak

dev_state() { nmcli -g GENERAL.STATE device show "$1" 2>/dev/null; }
eff_list() {  # effective unmanaged-devices as one token per line, sorted
  sudo NetworkManager --print-config 2>/dev/null \
    | awk '/^\[keyfile\]/{k=1;next} /^\[/{k=0} k && /^unmanaged-devices=/{sub(/^unmanaged-devices=/,""); print}' \
    | tr ';,' '\n\n' | sed '/^[[:space:]]*$/d' | sort -u
}
fabric_ip() { ip -4 -o addr show enp1s0f0np0 2>/dev/null | awk '{print $4}'; }

fabric_before="$(fabric_ip)"
fab_state="$(dev_state enp1s0f0np0)"
fab_conn="$(nmcli -g GENERAL.CONNECTION device show enp1s0f0np0 2>/dev/null)"
networkd_file="$(ls /etc/systemd/network/*enp1s0f0np0*.network 2>/dev/null | head -1)"
case "$fab_state" in
  *unmanaged*) fab_owner="networkd${networkd_file:+ ($networkd_file)}" ;;
  *connected*) fab_owner="NetworkManager profile '${fab_conn}'" ;;
  *)           fab_owner="unclear (NM state '${fab_state}')" ;;
esac
say "fabric enp1s0f0np0: ${fabric_before:-NO IPv4}, owned by $fab_owner"
say "NM: unmanaged-devices lines in config files:"
sudo grep -Hn '^unmanaged-devices' /usr/lib/NetworkManager/conf.d/*.conf /run/NetworkManager/conf.d/*.conf \
  /etc/NetworkManager/NetworkManager.conf /etc/NetworkManager/conf.d/*.conf 2>/dev/null | sed "s/^/  [$HOST]     /"

twins="$(ip -o link show | awk -F': ' '{print $2}' | sed 's/@.*//' \
          | grep -E '^enP2p[0-9]+s[0-9]+f[0-9]+np[0-9]+$' | sort -u)"

restore_fabric() {
  if [ -n "$networkd_file" ]; then sudo networkctl reconfigure enp1s0f0np0 >/dev/null 2>&1; fi
  case "$fab_owner" in NetworkManager*) sudo nmcli connection up "$fab_conn" >/dev/null 2>&1 ;; esac
}

if [ -z "$twins" ]; then
  say "NM: no enP2p twin interfaces on this node, skipping step 1"
elif [ -z "$fabric_before" ]; then
  say "NM: SKIP step 1, fabric port has no IPv4 right now; fix that first"
else
  guard=""; need=""
  for t in $twins; do
    ip -4 -o addr show "$t" 2>/dev/null | grep -q . && guard="$t has an IPv4 address"
    st="$(dev_state "$t")"
    say "NM: twin $t state: ${st:-unknown}"
    case "$st" in *unmanaged*) ;; *) need="$need $t" ;; esac
  done

  # Stray profiles bound to / active on a twin (never spark_*)
  victims=""
  for uuid in $(nmcli -g UUID connection show 2>/dev/null); do
    name="$(nmcli -g connection.id connection show "$uuid" 2>/dev/null)"
    ifname="$(nmcli -g connection.interface-name connection show "$uuid" 2>/dev/null)"
    devs="$(nmcli -g GENERAL.DEVICES connection show "$uuid" 2>/dev/null)"
    case "$name" in spark_*) continue ;; esac
    for t in $twins; do
      if [ "$ifname" = "$t" ] || [ "$devs" = "$t" ]; then
        victims="$victims $uuid"; say "NM: stray profile '$name' ($uuid) on $t"
      fi
    done
  done

  if [ -n "$guard" ]; then
    say "NM: SKIP step 1, $guard. Not a plain twin; check this node by hand."
  elif [ -z "$need" ] && [ -z "$victims" ]; then
    say "NM: twins already unmanaged by existing config, nothing to do"
    NM_RESULT="ok"
  elif [ "$MODE" != "apply" ]; then
    [ -n "$need" ] && say "NM: would set aside $CONF (if present) and write: unmanaged-devices+=$(echo $need | sed 's/\([^ ]*\)/interface-name:\1/g; s/ /;/g')"
    [ -n "$need" ] || say "NM: twins already unmanaged; config left alone"
    [ -n "$victims" ] && say "NM: would delete the stray profile(s) above"
    NM_RESULT="planned"
  else
    if [ -n "$need" ]; then
      # Base = effective list WITHOUT our file
      [ -f "$CONF" ] && sudo mv "$CONF" "$BAK"
      base="$(eff_list)"
      add=""; for t in $need; do add="${add:+$add;}interface-name:$t"; done
      printf '[keyfile]\nunmanaged-devices+=%s\n' "$add" | sudo tee "$CONF" >/dev/null
      merged="$(eff_list)"
      # Check: merged must contain every base token and every needed twin
      missing="$( { printf '%s\n' "$base"; for t in $need; do echo "interface-name:$t"; done; } \
                  | sed '/^$/d' | sort -u | comm -23 - <(printf '%s\n' "$merged" | sort -u) )"
      if [ -n "$missing" ]; then
        say "NM: '+=' did not merge as expected (missing: $(echo $missing)); restoring and skipping node"
        sudo rm -f "$CONF"; [ -f "$BAK" ] && sudo mv "$BAK" "$CONF"
        NM_RESULT="fail"; finish 4
      fi
      say "NM: merged list checked: $(echo $merged | tr ' ' ';')"
      sudo nmcli general reload conf
      say "NM: wrote $CONF and reloaded NetworkManager config"
    fi
    for uuid in $victims; do
      sudo nmcli connection delete "$uuid" >/dev/null && say "NM: deleted stray profile $uuid"
    done

    # Fabric must still hold its address; poll up to 15 s
    fabric_after=""
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do
      fabric_after="$(fabric_ip)"; [ "$fabric_after" = "$fabric_before" ] && break; sleep 1
    done
    if [ "$fabric_after" != "$fabric_before" ]; then
      say "NM: fabric IPv4 changed '${fabric_before}' -> '${fabric_after:-NONE}'. Rolling back."
      sudo rm -f "$CONF"; [ -f "$BAK" ] && sudo mv "$BAK" "$CONF"
      sudo nmcli general reload conf; sleep 2; restore_fabric; sleep 3
      say "NM: after rollback fabric is '$(fabric_ip)'"
      NM_RESULT="fail"; finish 4
    fi
    sudo rm -f "$BAK"
    NM_RESULT="ok"
    for t in $twins; do
      st="$(dev_state "$t")"
      case "$st" in *unmanaged*) say "NM: $t is unmanaged" ;; *) say "NM: WARN $t state is '$st'"; NM_RESULT="warn" ;; esac
    done
    say "NM: fabric enp1s0f0np0 still ${fabric_after}"
  fi
fi

# ======================= 2. memlog service =======================
TMPD="$(mktemp -d)"
trap 'rm -rf "$TMPD"' EXIT

cat > "$TMPD/memlog.sh" <<'MEMLOG_SH'
#!/usr/bin/env bash
# memlog: host memory (Ray-style used %) plus every running vLLM container, one line per sample
set -u
LOG=${MEMLOG_FILE:-/var/log/memlog/memlog.log}
INTERVAL=${MEMLOG_INTERVAL:-30}
mkdir -p "$(dirname "$LOG")"
while true; do
  read -r total avail swap_used < <(awk '/^MemTotal:/{t=$2} /^MemAvailable:/{a=$2} /^SwapTotal:/{st=$2} /^SwapFree:/{sf=$2} END{printf "%d %d %d\n", t/1024, a/1024, (st-sf)/1024}' /proc/meminfo)
  used_pct=$(awk -v t="$total" -v a="$avail" 'BEGIN{printf "%.1f", (t-a)*100/t}')
  ctrs=""
  for c in $(docker ps --filter name=vllm --format '{{.Names}}' 2>/dev/null); do
    m=$(docker stats --no-stream --format '{{.MemUsage}}' "$c" 2>/dev/null | cut -d/ -f1 | tr -d ' ')
    ctrs+=" ctr=${c} ctr_mem=${m:-na}"
  done
  echo "$(date -Is) total_mb=${total} avail_mb=${avail} used_pct=${used_pct} swap_used_mb=${swap_used}${ctrs:- ctr=none}" >> "$LOG"
  sleep "$INTERVAL"
done
MEMLOG_SH

cat > "$TMPD/memlog.service" <<'MEMLOG_UNIT'
[Unit]
Description=Host and vLLM container memory logger
After=docker.service
Wants=docker.service

[Service]
Type=simple
EnvironmentFile=-/etc/default/memlog
ExecStart=/usr/local/bin/memlog.sh
Restart=always
RestartSec=10
Nice=10

[Install]
WantedBy=multi-user.target
MEMLOG_UNIT

cat > "$TMPD/memlog.logrotate" <<'MEMLOG_ROTATE'
/var/log/memlog/memlog.log {
  daily
  rotate 14
  compress
  delaycompress
  missingok
  notifempty
}
MEMLOG_ROTATE

echo 'MEMLOG_INTERVAL=30' > "$TMPD/memlog.default"

changed=""
pair() {  # src dest
  if ! sudo cmp -s "$1" "$2" 2>/dev/null; then changed="$changed $2"; fi
}
pair "$TMPD/memlog.sh"        /usr/local/bin/memlog.sh
pair "$TMPD/memlog.service"   /etc/systemd/system/memlog.service
pair "$TMPD/memlog.logrotate" /etc/logrotate.d/memlog
# Keep an existing interval setting; only create the file if missing
[ -f /etc/default/memlog ] || changed="$changed /etc/default/memlog"

active="$(systemctl is-active memlog.service 2>/dev/null || true)"
enabled="$(systemctl is-enabled memlog.service 2>/dev/null || true)"
oldpid="$(pgrep -f dsv4-memlog.sh 2>/dev/null | tr '\n' ' ')"
say "memlog: service is ${active:-unknown}/${enabled:-unknown}; files to install/update:${changed:- none}"
[ -n "$oldpid" ] && say "memlog: old dsv4-memlog.sh loop running (pid $oldpid)"

if [ -z "$changed" ] && [ "$active" = "active" ] && [ "$enabled" = "enabled" ] && [ -z "$oldpid" ]; then
  say "memlog: already installed and running"
  MEM_RESULT="ok"
elif [ "$MODE" != "apply" ]; then
  say "memlog: would install the files above, enable at boot, and (re)start"
  [ -n "$oldpid" ] && say "memlog: would stop the old dsv4-memlog.sh loop (its log file stays)"
  MEM_RESULT="planned"
else
  if [ -n "$oldpid" ]; then
    sudo pkill -f dsv4-memlog.sh && say "memlog: stopped old dsv4-memlog.sh loop (log file kept)"
  fi
  sudo install -m 755 "$TMPD/memlog.sh"        /usr/local/bin/memlog.sh
  sudo install -m 644 "$TMPD/memlog.service"   /etc/systemd/system/memlog.service
  sudo install -m 644 "$TMPD/memlog.logrotate" /etc/logrotate.d/memlog
  [ -f /etc/default/memlog ] || sudo install -m 644 "$TMPD/memlog.default" /etc/default/memlog
  start_epoch="$(date +%s)"
  sudo systemctl daemon-reload
  sudo systemctl enable memlog.service >/dev/null 2>&1
  sudo systemctl restart memlog.service
  sleep 4
  last="$(sudo tail -1 /var/log/memlog/memlog.log 2>/dev/null)"
  last_epoch="$(date -d "$(echo "$last" | awk '{print $1}')" +%s 2>/dev/null || echo 0)"
  if [ "$(systemctl is-active memlog.service)" = "active" ] && [ "$last_epoch" -ge $((start_epoch - 1)) ]; then
    say "memlog: running; first sample: $last"
    MEM_RESULT="ok"
  else
    say "memlog: FAIL service=$(systemctl is-active memlog.service) last_line='${last:-none}'"
    MEM_RESULT="fail"
  fi
fi

finish 0
REMOTE_EOF
}

# ---------------------------------------------------------------------------
# Main loop on helium
# ---------------------------------------------------------------------------
echo "spark_node_hygiene: mode=$MODE  ($(date -u '+%Y-%m-%d %H:%M:%S UTC'))"
[ "$MODE" = "plan" ] && echo "Plan only. Re-run with --apply to make changes."
echo

SUMMARY=""
TMPOUT="$(mktemp -t spark_hygiene.XXXXXX)"
trap 'rm -f "$TMPOUT"' EXIT

for entry in $NODES; do
  name="${entry%%:*}"; ip="${entry#*:}"
  if [ -n "$WANT" ]; then
    case " $WANT " in *" $name "*) ;; *) continue ;; esac
  fi

  echo "== $name ($ip)"
  if ! remote_payload | ssh $SSH_OPTS "${SSH_USER}@${ip}" "cat > ${REMOTE_PATH}" 2>/dev/null; then
    echo "  [$name] FAIL: could not reach ${SSH_USER}@${ip} over ssh"
    SUMMARY="${SUMMARY}${name}|unreachable|unreachable\n"
    echo; continue
  fi

  ssh $SSH_OPTS "${SSH_USER}@${ip}" "bash ${REMOTE_PATH} ${MODE}; rc=\$?; rm -f ${REMOTE_PATH}; exit \$rc" < /dev/null | tee "$TMPOUT"
  rc=${PIPESTATUS[0]}

  res="$(grep '^RESULT ' "$TMPOUT" | tail -1)"
  nm="$(echo "$res" | sed -n 's/.*nm=\([a-z]*\).*/\1/p')"
  ml="$(echo "$res" | sed -n 's/.*memlog=\([a-z]*\).*/\1/p')"
  SUMMARY="${SUMMARY}${name}|${nm:-?}|${ml:-?}\n"
  echo

  if [ "$rc" -eq 4 ] || [ "$nm" = "fail" ]; then
    echo "STOPPING: step 1 failed on $name. Remaining nodes not touched. Check its fabric port before going on."
    break
  fi
done

echo "== Summary ($MODE)"
printf "%-12s %-12s %-12s\n" "node" "networkmgr" "memlog"
printf "$SUMMARY" | while IFS='|' read -r n a b; do
  [ -n "$n" ] && printf "%-12s %-12s %-12s\n" "$n" "$a" "$b"
done
