#!/bin/bash
# modem-watchdog.sh — cellular watchdog: detect a wedged cellular data path and
# recover it with a slow, capped escalation ladder.
#
# Supports both station modems:
#   Quectel EC25   (2c7c:0125)  QMI bearer via ModemManager + NM 'station-modem' -> wwan0
#   Telit LE910Q1  (1bc7:7021)  CDC-ECM, modem-internal NAT, DHCP'd by
#                               ctt-modem-ecm-up                             -> mdm0
#
# Driven by ctt-modem-watchdog.timer (every 5 min, first run 10 min after boot);
# one check per run. Deployed by the OTA (install-systemd.sh deploys the unit and
# timer; the unit runs this file from the checkout). CLI: `modem-watchdog --status`.
#
# Rules this implements (the watchdog spec):
#  1. Health = real traffic BOUND TO THE CELLULAR INTERFACE (ping -I / curl
#     --interface on wwan0|mdm0), never link state. If cellular fails but the
#     station is online through another uplink (Ethernet / Wi-Fi), cellular is
#     idle by design: record it once ("standby") and DO NOTHING.
#  2. Escalate slowly: 2 consecutive failed checks before the first step, one step
#     at a time, re-check between steps, with a wait after each step that doubles
#     every full ladder cycle (capped at 4 h).
#  3. Before EVERY step: snapshot the modem state (AT, registration, network type,
#     qmicli for Quectel; MM state, bearer and module-gateway reachability for
#     Telit) to $SNAP_DIR, and a compact copy into the event log.
#  4. Reboots are capped (1 per 6 h, 2 per 24 h, never before 1 h uptime, never
#     with an untrustworthy clock) and the counters persist in $STATE_DIR across
#     reboots, so a dead modem/SIM cannot cause a reboot loop. Past the cap the
#     ladder keeps doing USB resets on a growing backoff.
#  5. Exits without acting when the operator disabled the modem
#     (/etc/ctt/modem-disabled), during boot (first 15 min / system still starting),
#     or while provisioning / another modem script is running (ctt-modem-provision,
#     provision-modem-apn, enable/disable-modem, a Telit still in RNDIS, ...).
#  6. Every action goes to syslog (tag ctt-modem-watchdog) and to
#     $STATE_DIR/events.jsonl; station-radio-interface ships unacknowledged events
#     and status.json in the checkin under "modem_watchdog".
#
# Ladder (levels; each step only after the previous step's wait has elapsed):
#   1 datapath    Quectel: nmcli station-modem down/up.  Telit: re-run ctt-modem-ecm-up
#                 (never dial PPP on a Telit).  No modem on USB: re-run ctt-modem-wake.
#   2 mm-restart  restart ModemManager (fresh QMI session); Telit: then ecm-up again
#   3 modem-reset Quectel whose AT port answers: AT+CFUN=1,1. Otherwise (and always on
#                 Telit, which can drop into ON_OFF# shutdown after a firmware reset):
#                 USB reset of just the modem (re-enumerates; udev re-runs ecm-up on Telit)
#   4 usb-reset   USB reset of just the modem
#   5 reboot      if the reboot cap allows; otherwise USB reset + longer backoff
# Quectel, before each of steps 1-4: put back a network mode / band lock kept in the
# modem's NV (no reset clears it), unless /etc/ctt/modem-radio-config is present
# (radio_config_check; event radio-config-restored).
# Nothing here cuts modem power.
#
# Test overrides (env): CTT_WD_DRYRUN=1, CTT_WD_STATE_DIR, CTT_WD_SNAP_DIR,
# CTT_WD_RUN_DIR, CTT_WD_SYSFS_USB, CTT_WD_SYSFS_NET, CTT_WD_PROC, CTT_WD_DISABLED_MARKER, CTT_WD_RADIO_MARKER, CTT_WD_URL, CTT_WD_PING,
# CTT_WD_NOW (epoch), CTT_WD_UPTIME (s), CTT_WD_BOOT_ID, CTT_WD_BOOT_GRACE,
# CTT_WD_MIN_REBOOT_UPTIME.

set -u
umask 022
export LC_ALL=C

TAG=ctt-modem-watchdog
VERSION=1
STATE_DIR="${CTT_WD_STATE_DIR:-/var/lib/ctt-modem-watchdog}"
SNAP_DIR="${CTT_WD_SNAP_DIR:-/var/log/ctt-modem-watchdog}"
RUN_DIR="${CTT_WD_RUN_DIR:-/run/ctt-modem-watchdog}"
SYSFS_USB="${CTT_WD_SYSFS_USB:-/sys/bus/usb/devices}"
SYSFS_NET="${CTT_WD_SYSFS_NET:-/sys/class/net}"
PROC_DIR="${CTT_WD_PROC:-/proc}"
DISABLED_MARKER="${CTT_WD_DISABLED_MARKER:-/etc/ctt/modem-disabled}"
RADIO_MARKER="${CTT_WD_RADIO_MARKER:-/etc/ctt/modem-radio-config}"  # present = keep a deliberate mode/band setting
URL="${CTT_WD_URL:-https://station.internetofwildlife.com/}"
PING_TARGETS="${CTT_WD_PING:-1.1.1.1 8.8.8.8}"
BOOT_GRACE="${CTT_WD_BOOT_GRACE:-900}"                 # no checks in the first 15 min
MIN_REBOOT_UPTIME="${CTT_WD_MIN_REBOOT_UPTIME:-3600}"  # never reboot before 1 h uptime
DRYRUN="${CTT_WD_DRYRUN:-0}"

FAILS_BEFORE_ACTION=2      # 2 failed checks (~10 min) before the first step
REBOOT_WINDOW=21600        # 6 h
REBOOTS_PER_WINDOW=1
REBOOTS_PER_DAY=2
MAX_BACKOFF=14400          # 4 h
SANE_EPOCH=1735689600      # 2025-01-01: a clock before this is not trusted for the cap
SNAP_KEEP=40
EVENTS_KEEP=200
HOURLY_EVERY=12            # healthy telemetry line every 12 checks (~1 h)
# Base wait (s) after taking step N before step N+1 may run; doubled per cycle.
STEP_WAIT=(0 600 900 1200 1800 1800)
STEP_NAME=(none datapath mm-restart modem-reset usb-reset reboot)

STATUS_JSON="$STATE_DIR/status.json"
EVENTS="$STATE_DIR/events.jsonl"
STATE_F="$STATE_DIR/state"

now()      { echo "${CTT_WD_NOW:-$(date +%s)}"; }
uptime_s() { echo "${CTT_WD_UPTIME:-$(cut -d. -f1 /proc/uptime)}"; }
boot_id()  { echo "${CTT_WD_BOOT_ID:-$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)}"; }
iso()      { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || echo "$1"; }
log()      { logger -t "$TAG" -- "$*" 2>/dev/null; [ -t 1 ] && echo "$TAG: $*"; return 0; }
# Values that go into JSON / key=value files: keep a safe character set only.
clean()    { printf '%s' "$*" | tr -c '[:alnum:] ._:;/%+=,()@-' ' ' | tr -s ' ' | sed 's/^ //; s/ $//'; }

# ---------------------------------------------------------------------------
# persistent state ($STATE_DIR/state, key=value). Loaded by parsing, never sourced.
ST_KEYS="seq fails level next_at cycle outage_start last_action last_action_at boot_id
seen_modem mode skip_reason reboots checks last_ok mm_down usb_path tech tech_fam tech_pend tech_since"
load_state() {
  local k v
  for k in $ST_KEYS; do printf -v "S_$k" '%s' ""; done
  if [ -r "$STATE_F" ]; then
    while IFS='=' read -r k v; do
      case " $(echo $ST_KEYS) " in *" $k "*) printf -v "S_$k" '%s' "$v" ;; esac
    done <"$STATE_F"
  fi
  for k in seq fails level next_at cycle outage_start last_action_at seen_modem checks last_ok mm_down tech_since; do
    v="S_$k"; [[ "${!v}" =~ ^[0-9]+$ ]] || printf -v "$v" '%s' 0
  done
}
save_state() {
  local k v tmp="$STATE_F.tmp"
  { for k in $ST_KEYS; do v="S_$k"; printf '%s=%s\n' "$k" "${!v}"; done; } >"$tmp" && mv -f "$tmp" "$STATE_F"
}
reset_ladder() { S_fails=0; S_level=0; S_next_at=0; S_outage_start=0; S_last_action=""; S_last_action_at=0; }

# ---------------------------------------------------------------------------
# events: one JSON object per line; station-radio-interface ships seq > acked.
event() {  # event <type> <detail>  (uses the P_* probe globals when set)
  local type="$1" detail="$(clean "${2:-}")" ts
  S_seq=$((S_seq + 1)); ts="$(iso "$(now)")"
  printf '{"seq":%d,"ts":"%s","type":"%s","modem":"%s","iface":"%s","level":%d,"step":"%s","fails":%d,"cycle":%d,"uptime":%d,"state":{"mm":"%s","reg":"%s","tech":"%s","signal":"%s","at":"%s","qmi":"%s","gw":"%s","ip":"%s"},"snapshot":"%s","detail":"%s"}\n' \
    "$S_seq" "$ts" "$type" "$MODEM" "${IFACE:-}" "$S_level" "$(clean "$S_last_action")" "$S_fails" "$S_cycle" "$(uptime_s)" \
    "$(clean "${P_mm:-}")" "$(clean "${P_reg:-}")" "$(clean "${P_tech:-}")" "$(clean "${P_sig:-}")" \
    "$(clean "${P_at:-}")" "$(clean "${P_qmi:-}")" "$(clean "${P_gw:-}")" "$(clean "${P_ip:-}")" \
    "$(clean "${SNAP_FILE:-}")" "$detail" >>"$EVENTS"
  log "event $type: $detail"
  if [ "$(wc -l <"$EVENTS")" -gt $((EVENTS_KEEP * 2)) ]; then
    tail -n "$EVENTS_KEEP" "$EVENTS" >"$EVENTS.tmp" && mv -f "$EVENTS.tmp" "$EVENTS"
  fi
}

write_status() {  # write_status <state>
  local t; t="$(now)"
  printf '{"version":%d,"updated_at":"%s","state":"%s","modem":"%s","iface":"%s","fails":%d,"level":%d,"cycle":%d,"last_action":"%s","last_action_at":"%s","outage_start":"%s","next_step_at":"%s","reboots_6h":%d,"reboots_24h":%d,"last_ok":"%s","skip_reason":"%s","tech":"%s","tech_family":"%s","last_seq":%d}\n' \
    "$VERSION" "$(iso "$t")" "$1" "$MODEM" "${IFACE:-}" "$S_fails" "$S_level" "$S_cycle" "$(clean "$S_last_action")" \
    "$([ "$S_last_action_at" -gt 0 ] && iso "$S_last_action_at")" \
    "$([ "$S_outage_start" -gt 0 ] && iso "$S_outage_start")" \
    "$([ "$S_next_at" -gt 0 ] && iso "$S_next_at")" \
    "$(reboots_within "$REBOOT_WINDOW")" "$(reboots_within 86400)" \
    "$([ "$S_last_ok" -gt 0 ] && iso "$S_last_ok")" "$(clean "$S_skip_reason")" "$(clean "$S_tech")" "$S_tech_fam" "$S_seq" >"$STATUS_JSON.tmp" \
    && mv -f "$STATUS_JSON.tmp" "$STATUS_JSON"
}

# ---------------------------------------------------------------------------
# reboot accounting (persisted epochs in S_reboots, space separated)
prune_reboots() {
  local t n out=""; n="$(now)"
  for t in $S_reboots; do
    [[ "$t" =~ ^[0-9]+$ ]] || continue
    # drop entries older than a day, and entries "in the future" (clock stepped back)
    [ $((n - t)) -lt 86400 ] && [ "$t" -le $((n + 300)) ] && out="$out $t"
  done
  S_reboots="${out# }"
}
reboots_within() { local t c=0 n; n="$(now)"; for t in $S_reboots; do [ $((n - t)) -lt "$1" ] && c=$((c + 1)); done; echo "$c"; }
reboot_blocker() {  # prints why a reboot is not allowed now, or nothing
  local up; up="$(uptime_s)"
  [ "$(now)" -lt "$SANE_EPOCH" ] && { echo "clock not set ($(now))"; return; }
  [ "$up" -lt "$MIN_REBOOT_UPTIME" ] && { echo "uptime ${up}s below ${MIN_REBOOT_UPTIME}s"; return; }
  [ "$(reboots_within "$REBOOT_WINDOW")" -ge "$REBOOTS_PER_WINDOW" ] && { echo "cap: $REBOOTS_PER_WINDOW reboot per $((REBOOT_WINDOW / 3600)) h reached"; return; }
  [ "$(reboots_within 86400)" -ge "$REBOOTS_PER_DAY" ] && { echo "cap: $REBOOTS_PER_DAY reboots per 24 h reached"; return; }
}

# ---------------------------------------------------------------------------
# modem discovery (same VID:PIDs as modem-power.sh / modem-wake.sh)
discover_modem() {
  local vidpid p
  MODEM=none; MODEM_DEV=""; MODEM_NAME=none; IFACE=""; CDC=""; AT_PORT=""; TELIT_RNDIS=0
  for vidpid in quectel:2c7c:0125 telit:1bc7:7021 telit-rndis:1bc7:7020; do
    for p in "$SYSFS_USB"/*; do
      [ -r "$p/idVendor" ] || continue
      if [ "$(cat "$p/idVendor" 2>/dev/null):$(cat "$p/idProduct" 2>/dev/null)" = "${vidpid#*:}" ]; then
        MODEM="${vidpid%%:*}"; MODEM_DEV="$p"; break 2
      fi
    done
  done
  [ "$MODEM" = telit-rndis ] && { MODEM=telit; TELIT_RNDIS=1; }
  [ -n "$MODEM_DEV" ] || return 0
  MODEM_NAME="$(basename "$MODEM_DEV")"
  # cellular netdev = the net interface under this USB device (wwan0 / mdm0)
  local n; n="$(ls -d "$MODEM_DEV"/"$MODEM_NAME":*/net/* 2>/dev/null | head -1)"
  [ -n "$n" ] && IFACE="$(basename "$n")"
  [ -z "$IFACE" ] && [ "$MODEM" = telit ] && [ -e "$SYSFS_NET/mdm0" ] && IFACE=mdm0
  if [ "$MODEM" = quectel ]; then
    local c; c="$(ls -d "$MODEM_DEV"/*/usbmisc/cdc-wdm* 2>/dev/null | head -1)"
    [ -n "$c" ] && CDC="/dev/$(basename "$c")"
    # Quectel AT port (iface 02) is ID_MM_DEVICE_IGNORE: idle and ours. On a Telit it
    # is ModemManager's AT port — never open it there.
    if [ -e /dev/ctt-modem-at ]; then AT_PORT=/dev/ctt-modem-at
    else
      local t; t="$(ls -d "$MODEM_DEV:1.2"/ttyUSB* 2>/dev/null | head -1)"
      [ -n "$t" ] && AT_PORT="/dev/$(basename "$t")"
    fi
  fi
  return 0
}

# ---------------------------------------------------------------------------
# connectivity probes
probe_dev() {  # probe_dev <iface>: real traffic bound to that interface
  local dev="$1" t
  for t in $PING_TARGETS; do
    ping -I "$dev" -c 3 -i 1 -W 3 -q "$t" >/dev/null 2>&1 && return 0
  done
  # ICMP can be filtered by the carrier: any HTTP answer (even 4xx/5xx) over this
  # interface proves DNS + TCP + TLS work through it.
  if command -v curl >/dev/null; then
    curl -sS -o /dev/null --max-time 20 --interface "if!$dev" "$URL" >/dev/null 2>&1 && return 0
  fi
  return 1
}
cell_ok() {
  [ -n "$IFACE" ] && [ -e "$SYSFS_NET/$IFACE" ] || { CELL_WHY="no cellular interface"; return 1; }
  P_ip="$(ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | head -1)"
  [ -n "$P_ip" ] || { CELL_WHY="$IFACE has no IPv4 address"; return 1; }
  probe_dev "$IFACE" && return 0
  CELL_WHY="no traffic over $IFACE"; return 1
}
other_uplink() {  # prints the first non-cellular default-route device that passes traffic
  local d
  for d in $(ip -4 route show default 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | sort -u); do
    [ "$d" = "${IFACE:-}" ] && continue
    case "$d" in wwan*|mdm*|ppp*) continue ;; esac
    probe_dev "$d" && { echo "$d"; return 0; }
  done
  return 1
}

# ---------------------------------------------------------------------------
# modem state probes (rule 3)
qmi() {
  command -v qmicli >/dev/null || return 2
  [ -n "$CDC" ] || return 2
  timeout 15 qmicli -p -d "$CDC" "$@" 2>&1
}
at() {  # at <cmd> [timeout s] — Quectel only; reads until OK/ERROR
  [ -n "$AT_PORT" ] || return 2
  timeout $(( ${2:-3} + 2 )) bash -c '
    # The Quectel option-driver tty rejects some termios flags, so stty exits
    # non-zero ("unable to perform all requested operations") while still applying
    # raw/-echo. Not fatal: an unanswered AT shows up as a timeout anyway.
    stty -F "$1" 115200 raw -echo 2>/dev/null
    exec 3<>"$1"; printf "%s\r" "$2" >&3
    end=$((SECONDS + $3))
    while [ $SECONDS -lt $end ]; do
      IFS= read -r -t 1 line <&3 || continue
      line="${line%$'"'"'\r'"'"'}"; [ -n "$line" ] && echo "$line"
      case "$line" in OK|ERROR|*"CME ERROR"*) exit 0 ;; esac
    done' _ "$AT_PORT" "$1" "${2:-3}" 2>/dev/null
}
mm_kv() { timeout 15 mmcli -m any -K 2>/dev/null; }
probe_state() {
  local kv rc
  P_mm=na; P_reg=na; P_tech=na; P_sig=na; P_at=na; P_qmi=na; P_gw=na
  [ -n "${P_ip:-}" ] || P_ip="$( [ -n "$IFACE" ] && ip -4 -o addr show dev "$IFACE" 2>/dev/null | awk '{print $4}' | head -1)"
  if command -v mmcli >/dev/null; then
    kv="$(mm_kv)"; rc=$?
    if [ $rc -eq 124 ]; then P_mm=timeout
    elif [ -z "$kv" ]; then P_mm=no-modem
    else
      P_mm="$(echo "$kv" | sed -n 's/^modem\.generic\.state *: *//p' | head -1)"
      P_reg="$(echo "$kv" | sed -n 's/^modem\.3gpp\.registration-state *: *//p' | head -1)"
      local op; op="$(echo "$kv" | sed -n 's/^modem\.3gpp\.operator-name *: *//p' | head -1)"
      [ -n "$op" ] && [ "$op" != "--" ] && P_reg="$P_reg($op)"
      # MM >= 1.18 lists it as access-technologies.value[1]; 1.14 as a plain key.
      P_tech="$(echo "$kv" | sed -n 's/^modem\.generic\.access-technologies\(\.value\[1\]\)\? *: *//p' | head -1)"
      # The Telit on ECM reports no access technology ("--"): fall back to the
      # modes the modem is allowed to use.
      if [ -z "$P_tech" ] || [ "$P_tech" = "--" ]; then
        P_tech="$(echo "$kv" | sed -n 's/^modem\.generic\.current-modes *: *//p' | head -1)"
      fi
      P_sig="$(echo "$kv" | sed -n 's/^modem\.generic\.signal-quality\.value *: *//p' | head -1)%"
    fi
  fi
  if [ "$MODEM" = quectel ]; then
    local out
    if [ -n "$AT_PORT" ]; then
      out="$(at AT)"; echo "$out" | grep -q '^OK' && P_at=ok || P_at=timeout
      if [ "$P_at" = ok ]; then
        local creg; creg="$(at AT+CEREG? | sed -n 's/.*+CEREG: [0-9],\([0-9]\).*/\1/p')"
        case "$creg" in 1) P_reg="home(at)";; 2) P_reg="searching(at)";; 3) P_reg="denied(at)";; 5) P_reg="roaming(at)";; "") ;; *) P_reg="$creg(at)";; esac
        out="$(at AT+QNWINFO | sed -n 's/^+QNWINFO: //p' | head -1)"; [ -n "$out" ] && P_tech="$out"
        out="$(at AT+CSQ | sed -n 's/^+CSQ: \([0-9]*\),.*/\1/p')"
        [ -n "$out" ] && [ "$out" != 99 ] && P_sig="csq=$out ($(( out * 2 - 113 ))dBm)"
      fi
    fi
    out="$(qmi --dms-get-operating-mode)"; rc=$?
    if [ $rc -eq 2 ]; then P_qmi=na; elif echo "$out" | grep -q "Mode:"; then P_qmi=ok; else P_qmi=timeout; fi
  elif [ "$MODEM" = telit ]; then
    # The Telit AT port belongs to ModemManager: MM's answer (P_mm, timeout = wedged
    # control side) stands in for AT. The module's own NAT gateway answering over mdm0
    # while the internet does not = the radio/PDN side wedged, not the USB link.
    local gw; gw="$( [ -n "$IFACE" ] && ip -4 route show default dev "$IFACE" 2>/dev/null | sed -n 's/.* via \([^ ]*\).*/\1/p' | head -1)"
    gw="${gw:-192.168.225.1}"
    if [ -n "$IFACE" ] && [ -e "$SYSFS_NET/$IFACE" ]; then
      ping -I "$IFACE" -c 2 -W 2 -q "$gw" >/dev/null 2>&1 && P_gw="ok($gw)" || P_gw="timeout($gw)"
    fi
    P_at="mm-owned"
  fi
}

# full snapshot file (before every recovery step)
# ---------------------------------------------------------------------------
# network type (radio access technology) tracking. Every ModemManager access
# technology maps to a generation (tech_family). A `tech-changed` event is recorded
# when the generation changes (e.g. 4G to 3G and back) and holds for two checks in a
# row, so a one-off reading during a reattach does not count. A change of sub-mode
# within a generation (umts to hsdpa, hspa to hspa-plus) is only logged to the
# journal. Unknown readings ("--", empty, MM down) are ignored. The Telit on ECM
# reports no access technology, so it never logs one (it is LTE-only anyway).
tech_family() {  # tech_family <comma list of MM access technologies>: 5G|4G|3G|2G|other (highest wins)
  local t f r best=other rank=0
  for t in ${1//,/ }; do
    case "$t" in
      5gnr) f=5G; r=5 ;;
      lte|lte-cat-m|lte-nb-iot) f=4G; r=4 ;;
      umts|hsdpa|hsupa|hspa|hspa-plus|evdo0|evdoa|evdob) f=3G; r=3 ;;
      gsm|gsm-compact|gprs|edge|1xrtt) f=2G; r=2 ;;
      *) f=other; r=1 ;;   # pots, or a value newer than this list
    esac
    [ "$r" -gt "$rank" ] && { best=$f; rank=$r; }
  done
  echo "$best"
}
tech_now() {  # exact access technologies per ModemManager, comma separated; empty if unknown
  # MM >= 1.18 lists them as access-technologies.value[N]; 1.14 as one comma list.
  mm_kv | sed -n 's/^modem\.generic\.access-technologies\(\.value\[[0-9]*\]\)\? *: *//p' \
    | tr -d ' ' | tr ',' '\n' | grep -v -x -e '' -e '--' -e 'unknown' | paste -sd, -
}
track_tech() {
  local t f n; t="$(tech_now)"; n="$(now)"
  if [ -z "$t" ]; then S_tech_pend=""; return 0; fi
  f="$(tech_family "$t")"
  if [ -z "$S_tech_fam" ]; then S_tech="$t"; S_tech_fam="$f"; S_tech_since="$n"; S_tech_pend=""; return 0; fi
  if [ "$f" = "$S_tech_fam" ]; then
    [ "$t" != "$S_tech" ] && log "network type $f: $S_tech to $t"
    S_tech="$t"; S_tech_pend=""; return 0
  fi
  if [ "$f" != "$S_tech_pend" ]; then S_tech_pend="$f"; return 0; fi
  probe_state
  event tech-changed "network type $S_tech_fam to $f ($S_tech to $t; was on $S_tech_fam for $(( S_tech_since > 0 ? (n - S_tech_since) / 60 : 0 )) min)"
  S_tech="$t"; S_tech_fam="$f"; S_tech_since="$n"; S_tech_pend=""
}

nocolor() { sed 's/\x1b\[[0-9;]*m//g'; }  # mmcli colors its state words
snapshot() {
  local reason="$1" ts
  ts="$(date -u -d "@$(now)" +%Y%m%dT%H%M%SZ)"
  mkdir -p "$SNAP_DIR"; chgrp adm "$SNAP_DIR" 2>/dev/null; chmod 750 "$SNAP_DIR"
  SNAP_FILE="$SNAP_DIR/$ts-$reason.txt"
  {
    echo "ctt-modem-watchdog snapshot  reason=$reason  utc=$ts  uptime=$(uptime_s)s  fails=$S_fails  level=$S_level  cycle=$S_cycle"
    echo "modem=$MODEM usb=$MODEM_NAME iface=${IFACE:-none} ip=${P_ip:-none} cdc=${CDC:-none} at=${AT_PORT:-none}"
    echo "verdict: mm=$P_mm reg=$P_reg tech=$P_tech signal=$P_sig at=$P_at qmi=$P_qmi gw=$P_gw"
    echo "cell probe: ${CELL_WHY:-ok}"
    echo; echo "== mmcli -m any"; timeout 15 mmcli -m any 2>&1 | nocolor
    local b; for b in $(timeout 10 mmcli -m any -K 2>/dev/null | sed -n 's|^modem\.generic\.bearers\.value\[[0-9]*\] *: *||p'); do
      echo; echo "== mmcli -b $b"; timeout 10 mmcli -b "$b" 2>&1 | nocolor
    done
    echo; echo "== mmcli -m any --signal-get"; timeout 10 mmcli -m any --signal-get 2>&1 | nocolor
    if [ "$MODEM" = quectel ]; then
      if [ "$P_qmi" = ok ]; then
        local q
        for q in --dms-get-operating-mode --nas-get-serving-system --nas-get-system-info \
                 --nas-get-signal-info --wds-get-packet-service-status --uim-get-card-status; do
          echo; echo "== qmicli $q"; qmi "$q"
        done
      else
        echo; echo "== qmicli: $P_qmi (remaining QMI queries skipped)"
      fi
      if [ "$P_at" = ok ]; then
        local c
        for c in ATI AT+CFUN? AT+CPIN? AT+QCCID AT+CSQ AT+CREG? AT+CEREG? AT+COPS? AT+QNWINFO \
                 'AT+QENG="servingcell"' AT+CGDCONT? AT+CGACT? 'AT+QCFG="usbnet"' 'AT+QCFG="nwscanmode"' \
                 'AT+QCFG="nwscanseq"' 'AT+QCFG="band"' AT+QSCLK? AT+CPSMS? AT+QTEMP; do
          echo; echo "== $c"; at "$c"
        done
      else
        echo; echo "== AT: $P_at"
      fi
    else
      echo; echo "== AT: $P_at (Telit AT port is owned by ModemManager)"
      echo "== module gateway over ${IFACE:-mdm0}: $P_gw"
      echo; echo "== dhclient lease ($IFACE)"; cat "/run/dhclient-${IFACE:-mdm0}.leases" 2>&1 | tail -20
    fi
    if [ -n "$MODEM_DEV" ]; then
      echo; echo "== USB power ($MODEM_DEV)"
      local a; for a in control runtime_status autosuspend_delay_ms; do
        printf '%-22s %s\n' "$a" "$(cat "$MODEM_DEV/power/$a" 2>/dev/null)"
      done
    fi
    echo; echo "== lsusb -t"; lsusb -t 2>&1
    echo; echo "== ip -br addr / ip route"; ip -br addr; ip route
    echo; echo "== nmcli -t -f DEVICE,TYPE,STATE d"; nmcli -t -f DEVICE,TYPE,STATE d 2>&1
    echo; echo "== journalctl -u ModemManager -n 60"; journalctl -u ModemManager -n 60 --no-pager 2>&1
    echo; echo "== journalctl -u ctt-modem-ecm-up -n 20"; journalctl -u ctt-modem-ecm-up -n 20 --no-pager 2>&1
    echo; echo "== journalctl -k -n 40"; journalctl -k -n 40 --no-pager 2>&1
  } >"$SNAP_FILE" 2>&1
  chgrp adm "$SNAP_FILE" 2>/dev/null; chmod 640 "$SNAP_FILE"
  ls -1t "$SNAP_DIR"/*.txt 2>/dev/null | tail -n +$((SNAP_KEEP + 1)) | xargs -r rm -f
  log "snapshot $SNAP_FILE: mm=$P_mm reg=$P_reg tech=$P_tech sig=$P_sig at=$P_at qmi=$P_qmi gw=$P_gw"
}

# ---------------------------------------------------------------------------
# recovery actions
act() {
  if [ "$DRYRUN" = 1 ]; then log "DRYRUN would run: $*"; return 0; fi
  log "running: $*"; timeout 120 "$@" 2>&1 | logger -t "$TAG"
}
wake_modem() {
  if systemctl cat ctt-modem-wake.service >/dev/null 2>&1; then
    log "no modem on USB bus; re-running ctt-modem-wake (guarded ON_OFF# pulse)"
    act systemctl restart ctt-modem-wake.service
  else
    log "no modem on USB bus and no ctt-modem-wake unit; nothing to try short of reboot"
  fi
}
# recover_missing_modem: the modem is not on the USB bus. It may be powered off (a
# Telit in ON_OFF# shutdown: ctt-modem-wake pulses it on) or powered but dropped off
# the bus (a link fault: only a reset of its hub port brings it back, and without
# the device present usb_reset_modem cannot find that port). Do both: reset the
# last-known port saved in S_usb_path, then run ctt-modem-wake, which waits 10 s for
# a modem to appear before it pulses, so it adds nothing if the port reset worked.
# A 2 s ON_OFF# pulse cannot switch off a running Telit (that needs 5-25 s low).
recover_missing_modem() {
  local parent port portdir
  if [ -n "$S_usb_path" ] && [ "${S_usb_path%.*}" != "$S_usb_path" ]; then
    parent="${S_usb_path%.*}"; port="${S_usb_path##*.}"
    portdir="$SYSFS_USB/$parent/$parent:1.0/$parent-port$port"
    if [ -w "$portdir/disable" ]; then
      log "no modem on USB bus; resetting its last-known port $S_usb_path via $portdir"
      act sh -c "echo 1 > '$portdir/disable'"; [ "$DRYRUN" = 1 ] || sleep 3
      act sh -c "echo 0 > '$portdir/disable'"
      STEP_DESC="USB port reset (last-known $S_usb_path) + ctt-modem-wake"
    else
      log "no modem on USB bus; last-known port $S_usb_path has no writable $portdir/disable"
    fi
  fi
  wake_modem
}
usb_reset_modem() {
  [ -n "$MODEM_DEV" ] || { recover_missing_modem; return; }
  local parent port portdir
  parent="${MODEM_NAME%.*}"; port="${MODEM_NAME##*.}"
  portdir="$SYSFS_USB/$parent/$parent:1.0/$parent-port$port"
  if [ "$parent" != "$MODEM_NAME" ] && [ -w "$portdir/disable" ]; then
    log "USB port reset of modem $MODEM_NAME via $portdir"
    act sh -c "echo 1 > '$portdir/disable'"; [ "$DRYRUN" = 1 ] || sleep 3
    act sh -c "echo 0 > '$portdir/disable'"
  else
    log "USB deauthorize/authorize of modem $MODEM_NAME"
    act sh -c "echo 0 > '$MODEM_DEV/authorized'"; [ "$DRYRUN" = 1 ] || sleep 3
    act sh -c "echo 1 > '$MODEM_DEV/authorized'"
  fi
}
at_restart_modem() {
  if [ "$DRYRUN" = 1 ]; then log "DRYRUN would send AT+CFUN=1,1 on $AT_PORT"; return; fi
  log "sending AT+CFUN=1,1 on $AT_PORT"; at 'AT+CFUN=1,1' 5 | logger -t "$TAG"
}
# ---------------------------------------------------------------------------
# radio config restore (Quectel). The network mode and band settings live in the
# modem's NV (mmcli --set-allowed-modes writes AT+QCFG="nwscanmode"), so nmcli, a
# ModemManager restart, AT+CFUN=1,1, a USB reset and a reboot all keep them. A modem
# left locked to 3G finds no US 3G network and never registers again (bench test
# 2026-11-20: "No Service" for the whole lock). Nothing in the station software sets
# them, so during an outage anything other than the widest supported mode with the
# newest generation preferred, or fewer bands than supported, is put back.
# /etc/ctt/modem-radio-config keeps a deliberate setting.
mode_gen_rank() { case "$1" in 5g) echo 5 ;; 4g) echo 4 ;; 3g) echo 3 ;; 2g) echo 2 ;; *) echo 0 ;; esac; }
mode_allowed()  { sed -n 's/^allowed: *\([^;]*\);.*/\1/p' <<<"$1" | tr -d ' ' | tr ',' ' '; }
mode_pref()     { sed -n 's/.*preferred: *\([^ ;]*\).*/\1/p' <<<"$1"; }
mode_words() {  # mode_words "allowed: 3g, 4g; preferred: 4g" -> "3G+4G, 4G (LTE) preferred"
  local a p out; a="$(mode_allowed "$1")"; p="$(mode_pref "$1")"
  out="$(echo $a | tr 'g ' 'G+')"
  case "$a" in *" "*) ;; *) out="$out only" ;; esac
  [ -n "$p" ] && [ "$p" != none ] && out="$out, $(echo "$p" | tr g G) preferred"
  echo "$out" | sed 's/4G only/4G (LTE) only/; s/4G preferred/4G (LTE) preferred/'
}
radio_target_mode() {  # radio_target_mode <mm -K>: widest supported mode, newest generation preferred
  local m a n p top best="" bn=-1 bt=-1 bp=-1 g t
  while IFS= read -r m; do
    [ -n "$m" ] || continue
    a="$(mode_allowed "$m")"; p="$(mode_rank_pref "$m")"; n=0; top=0
    for g in $a; do n=$((n + 1)); t="$(mode_gen_rank "$g")"; [ "$t" -gt "$top" ] && top=$t; done
    t=$(( p == top ? 1 : 0 ))
    if [ "$n" -gt "$bn" ] || { [ "$n" -eq "$bn" ] && [ "$t" -gt "$bt" ]; } || { [ "$n" -eq "$bn" ] && [ "$t" -eq "$bt" ] && [ "$p" -gt "$bp" ]; }; then
      best="$m"; bn=$n; bt=$t; bp=$p
    fi
  done < <(sed -n 's/^modem\.generic\.supported-modes\(\.value\[[0-9]*\]\)\? *: *//p' <<<"$1")
  echo "$best"
}
mode_rank_pref() { mode_gen_rank "$(mode_pref "$1")"; }
mm_list() {  # mm_list <mm -K> <key>: values of a list key, one per line, sorted
  sed -n "s/^modem\.generic\.$2\(\.value\[[0-9]*\]\)\? *: *//p" <<<"$1" | tr ',' '\n' | tr -d ' ' \
    | grep -v -x -e '' -e '--' | sort
}
radio_config_check() {  # sets RADIO_DESC when it changed something
  RADIO_DESC=""
  [ "$MODEM" = quectel ] || return 0
  if [ -e "$RADIO_MARKER" ]; then log "radio config check skipped: $RADIO_MARKER present"; return 0; fi
  local kv cur tgt cb sb ncb nsb after did=""
  kv="$(mm_kv)"
  if [ -z "$kv" ]; then radio_config_at_fallback; return 0; fi
  # ---- network mode
  cur="$(sed -n 's/^modem\.generic\.current-modes *: *//p' <<<"$kv" | head -1)"
  tgt="$(radio_target_mode "$kv")"
  if [ -n "$cur" ] && [ -n "$tgt" ] && [ "$(tr -d ' ' <<<"$cur")" != "$(tr -d ' ' <<<"$tgt")" ]; then
    local allow pref; allow="$(mode_allowed "$tgt" | tr ' ' '|')"; pref="$(mode_pref "$tgt")"
    log "radio config: modem network mode is $(mode_words "$cur") ($cur); setting it to $(mode_words "$tgt") ($tgt)"
    if [ -n "$pref" ] && [ "$pref" != none ]; then
      act mmcli -m any --set-allowed-modes="$allow" --set-preferred-mode="$pref"
    else
      act mmcli -m any --set-allowed-modes="$allow"
    fi
    after="$tgt"
    if [ "$DRYRUN" != 1 ]; then
      sleep 2; after="$(mm_kv | sed -n 's/^modem\.generic\.current-modes *: *//p' | head -1)"
    fi
    if [ "$(tr -d ' ' <<<"$after")" = "$(tr -d ' ' <<<"$tgt")" ]; then
      log "radio config: network mode now $(mode_words "$after") ($after)"
      did="network mode was $(mode_words "$cur") ($cur), set to $(mode_words "$tgt") ($tgt)"
    else
      log "radio config: setting the network mode did not take (now: ${after:-unknown}); trying AT+QCFG nwscanmode"
      radio_config_at_fallback
      did="network mode was $(mode_words "$cur") ($cur); mmcli set to $(mode_words "$tgt") did not take (now: ${after:-unknown})${RADIO_DESC:+; $RADIO_DESC}"
    fi
  fi
  # ---- band lock
  cb="$(mm_list "$kv" current-bands)"; sb="$(mm_list "$kv" supported-bands)"
  ncb="$(grep -c . <<<"$cb")"; nsb="$(grep -c . <<<"$sb")"
  if [ "$nsb" -gt 0 ] && [ "$ncb" -gt 0 ] && [ "$cb" != "$sb" ]; then
    log "radio config: modem is band-locked to $ncb of $nsb bands ($(paste -sd' ' - <<<"$cb")); enabling all $nsb supported bands"
    act mmcli -m any --set-current-bands=any
    after="$nsb"
    [ "$DRYRUN" = 1 ] || { sleep 2; after="$(mm_list "$(mm_kv)" current-bands | grep -c .)"; }
    log "radio config: $after of $nsb bands enabled"
    did="${did:+$did; }band lock to $ncb of $nsb bands ($(paste -sd' ' - <<<"$cb")) cleared, now $after of $nsb"
  fi
  RADIO_DESC="$did"
}
radio_config_at_fallback() {  # ModemManager did not answer: read and fix nwscanmode on the AT port
  RADIO_DESC=""
  [ -n "$AT_PORT" ] || return 0
  local v w
  v="$(at 'AT+QCFG="nwscanmode"' | sed -n 's/.*"nwscanmode",\([0-9]*\).*/\1/p')"
  [ -n "$v" ] && [ "$v" != 0 ] || return 0
  case "$v" in 1) w="2G (GSM) only" ;; 2) w="3G (WCDMA) only" ;; 3) w="4G (LTE) only" ;; *) w="mode $v" ;; esac
  log "radio config: modem nwscanmode is $v ($w); setting it to 0 (automatic: 4G (LTE), then 3G)"
  if [ "$DRYRUN" = 1 ]; then log "DRYRUN would send AT+QCFG=\"nwscanmode\",0,1 on $AT_PORT"
  else at 'AT+QCFG="nwscanmode",0,1' 5 | logger -t "$TAG"; fi
  RADIO_DESC="nwscanmode was $v ($w), set to 0 (automatic) on the AT port"
}

do_step() {  # do_step <level>; sets STEP_DESC
  case "$1" in
    1) if [ "$MODEM" = none ]; then STEP_DESC="ctt-modem-wake"; recover_missing_modem
       elif [ "$MODEM" = telit ]; then STEP_DESC="ctt-modem-ecm-up"; act systemctl restart ctt-modem-ecm-up.service
       else STEP_DESC="nmcli station-modem down/up"
            act nmcli connection down station-modem; act nmcli connection up station-modem
       fi ;;
    2) if [ "$MODEM" = none ]; then STEP_DESC="ctt-modem-wake"; recover_missing_modem
       else STEP_DESC="restart ModemManager"; act systemctl restart ModemManager
            if [ "$MODEM" = telit ]; then
              [ "$DRYRUN" = 1 ] || sleep 20
              STEP_DESC="$STEP_DESC + ctt-modem-ecm-up"; act systemctl restart ctt-modem-ecm-up.service
            fi
       fi ;;
    3) if [ "$MODEM" = quectel ] && [ "$P_at" = ok ]; then STEP_DESC="AT+CFUN=1,1"; at_restart_modem
       else STEP_DESC="USB reset"; usb_reset_modem; fi ;;
    4) STEP_DESC="USB reset"; usb_reset_modem ;;
  esac
}

# ---------------------------------------------------------------------------
# skip gates (rule 5)

# script_running <name>: true only if a process is EXECUTING that program — its
# argv[0] is <name> (a binary or a script exec'd by path), or argv[0] is a shell
# whose script operand is <name> (`bash .../modem-power.sh off`, `sudo bash
# modem-snapshot.sh X` -> the bash child). Not `pgrep -f`: that matches any command
# line merely MENTIONING the name (`journalctl -fu ctt-modem-provision`, `tail -f
# .../modem-datapath.log`, a concurrent watchdog's own `systemctl show ...`), and a
# forgotten one in an SSH/tmux session would silence the watchdog indefinitely.
script_running() {
  local want="$1" f a skip
  local -a argv
  for f in "$PROC_DIR"/[0-9]*/cmdline; do
    mapfile -d '' -t argv < "$f" 2>/dev/null || continue
    [ "${#argv[@]}" -gt 0 ] || continue
    [ "${argv[0]##*/}" = "$want" ] && return 0
    case "${argv[0]##*/}" in sh|bash|dash) ;; *) continue ;; esac
    skip=0
    for a in "${argv[@]:1}"; do
      [ "$skip" = 1 ] && { skip=0; continue; }
      case "$a" in
        --rcfile|--init-file|-o|+o|-O|+O) skip=1; continue ;;  # option takes an argument
        --*) continue ;;
        -*c*) break ;;                       # -c STRING: a command string, not a script
        -*|+*) continue ;;
      esac
      [ "${a##*/}" = "$want" ] && return 0
      break                                  # the first operand is the script, and it isn't ours
    done
  done
  return 1
}

# mm_guard: keep ModemManager running. A Telit's ECM data path works without it, so
# a stopped ModemManager never fails the traffic check, and the ladder (whose L2
# restarts it) never runs. Meanwhile snapshots, events and the checkin lose the
# modem state (mm=no-modem). Seen on V3033D410180 on 2026-11-17, when a test script
# stopped ModemManager and never restarted it. Runs every check, after the
# disabled / boot / busy gates, so provisioning scripts that stop it on purpose
# are left alone. A unit that is masked or disabled is a deliberate choice and is
# not touched. One event per episode, then log lines, so a crash-looping
# ModemManager cannot flood events.jsonl.
mm_guard() {
  command -v systemctl >/dev/null || return 0
  local en st after
  en="$(systemctl is-enabled ModemManager.service 2>/dev/null)"
  case "$en" in enabled|enabled-runtime|static|alias|indirect) ;; *) return 0 ;; esac
  st="$(systemctl is-active ModemManager.service 2>/dev/null)"
  case "$st" in
    inactive|failed)
      act systemctl start ModemManager.service
      after="$(systemctl is-active ModemManager.service 2>/dev/null)"
      if [ "$S_mm_down" -eq 0 ]; then
        S_mm_down="$(now)"
        event mm-started "ModemManager was $st; started it (now ${after:-unknown})"
      else
        log "ModemManager $st again (first seen down $(iso "$S_mm_down")); started it (now ${after:-unknown})"
      fi
      ;;
    active)
      if [ "$S_mm_down" -gt 0 ]; then
        log "ModemManager running (down since $(iso "$S_mm_down"))"; S_mm_down=0
      fi
      ;;
  esac
}

busy_reason() {
  local u st p
  if command -v systemctl >/dev/null; then
    st="$(systemctl is-system-running 2>/dev/null)"
    case "$st" in starting|initializing) echo "system still booting ($st)"; return ;; esac
    for u in ctt-modem-wake modem-boot-state ctt-modem-provision station-boot ctt-modem-ecm-up; do
      st="$(systemctl show -p ActiveState --value "$u.service" 2>/dev/null)"
      [ "$st" = activating ] && { echo "$u.service is running"; return; }
    done
  fi
  for p in ctt-modem-provision provision-modem-apn.sh modem-datapath.sh enable-modem.sh \
           disable-modem.sh modem-power.sh modem-snapshot.sh; do
    script_running "$p" && { echo "$p is running"; return; }
  done
  [ "${TELIT_RNDIS:-0}" = 1 ] && { echo "Telit still in RNDIS composition (ECM provisioning pending)"; return; }
}

# ---------------------------------------------------------------------------
backoff() {  # backoff <level>: wait after taking that step
  local b="${STEP_WAIT[$1]}" m=$(( S_cycle > 3 ? 3 : S_cycle )) w
  w=$(( b << m )); [ "$w" -gt "$MAX_BACKOFF" ] && w=$MAX_BACKOFF; echo "$w"
}

print_status() {
  echo "== status ($STATUS_JSON)"; cat "$STATUS_JSON" 2>/dev/null || echo "(none yet)"
  echo "== state ($STATE_F)"; cat "$STATE_F" 2>/dev/null
  echo "== last 15 events ($EVENTS)"; tail -n 15 "$EVENTS" 2>/dev/null
  echo "== snapshots ($SNAP_DIR)"; ls -1t "$SNAP_DIR" 2>/dev/null | head -10
}

# ===========================================================================
main() {
  case "${1:-}" in
    --status) print_status; exit 0 ;;
    --dry-run) DRYRUN=1 ;;
    --snapshot|--reset-counters|"") ;;
    -h|--help) sed -n '2,50p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--status|--snapshot|--dry-run|--reset-counters]" >&2; exit 2 ;;
  esac
  [ "$(id -u)" -eq 0 ] || [ -n "${CTT_WD_STATE_DIR:-}" ] || { echo "must run as root" >&2; exit 1; }

  mkdir -p "$STATE_DIR" "$RUN_DIR" || exit 1
  exec 9>"$RUN_DIR/lock"
  flock -n 9 || { log "previous run still active; skipping"; exit 0; }

  load_state
  discover_modem
  prune_reboots

  if [ "${1:-}" = --reset-counters ]; then
    reset_ladder; S_cycle=0; S_reboots=""; save_state; write_status reset
    event counters-reset "operator reset of ladder and reboot counters"; save_state; exit 0
  fi
  if [ "${1:-}" = --snapshot ]; then
    cell_ok; probe_state; snapshot manual; echo "$SNAP_FILE"; exit 0
  fi

  # a new boot starts a fresh ladder; reboot history and cycle (backoff) persist
  local bid; bid="$(boot_id)"
  if [ -n "$bid" ] && [ "$bid" != "$S_boot_id" ]; then
    [ -n "$S_boot_id" ] && [ "$S_level" -gt 0 ] && log "new boot; ladder restarts (was level $S_level, cycle $S_cycle)"
    S_fails=0; S_level=0; S_next_at=0; S_boot_id="$bid"
  fi
  [ "$MODEM" != none ] && S_seen_modem=1
  # remember where the modem sits on USB, for when it drops off the bus
  [ "$MODEM" != none ] && [ "${MODEM_NAME%.*}" != "$MODEM_NAME" ] && S_usb_path="$MODEM_NAME"

  # ---- gate: operator disabled the modem
  if [ -e "$DISABLED_MARKER" ]; then
    [ "$S_mode" != disabled ] && event modem-disabled "operator disabled the modem; watchdog idle"
    S_mode=disabled; reset_ladder; save_state; write_status disabled; exit 0
  fi
  # ---- gate: boot
  if [ "$(uptime_s)" -lt "$BOOT_GRACE" ]; then
    save_state; write_status booting; exit 0
  fi
  # ---- gate: provisioning / other modem tooling
  local why; why="$(busy_reason)"
  if [ -n "$why" ]; then
    [ "$S_skip_reason" != "$why" ] && log "skipping check: $why"
    S_skip_reason="$why"; save_state; write_status skipped; exit 0
  fi
  S_skip_reason=""
  # ---- no modem ever seen on this station: nothing to watch
  if [ "$MODEM" = none ] && [ "$S_seen_modem" = 0 ]; then
    S_mode=no-modem; save_state; write_status no-modem; exit 0
  fi
  # ---- ModemManager must be running (see mm_guard)
  mm_guard
  [ "$MODEM" != none ] && track_tech

  S_checks=$((S_checks + 1))
  local n; n="$(now)"
  CELL_WHY=""

  # ---- healthy
  if cell_ok; then
    if [ "$S_fails" -ge "$FAILS_BEFORE_ACTION" ] || [ "$S_level" -gt 0 ]; then
      probe_state
      event recovered "cellular restored after $S_fails failed checks, outage $(( S_outage_start > 0 ? (n - S_outage_start) / 60 : 0 )) min; last step: ${S_last_action:-none}"
    elif [ "$S_outage_start" -gt 0 ] && [ -n "$S_last_action" ]; then
      # an outage was open when the station rebooted (the new-boot branch zeroes the fail
      # count but keeps outage_start and last_action): close it now. The fail count may
      # already be 1 here (the first check after the boot failed, this one passes), so
      # key on last_action, not on fails: it is set only once the outage was logged and
      # a step ran, which a one-check blip (fails=1, no step) never reaches.
      probe_state
      if [ "$S_last_action" = reboot ]; then
        event recovered "cellular restored after the watchdog reboot, outage $(( (n - S_outage_start) / 60 )) min; last step: reboot"
      else
        event recovered "cellular restored after a reboot, outage $(( (n - S_outage_start) / 60 )) min; last step before it: ${S_last_action:-none}"
      fi
    elif [ "$S_mode" = standby ]; then
      probe_state; event cell-restored "cellular passes traffic again (was in standby)"
    fi
    reset_ladder; S_cycle=0; S_mode=ok; S_last_ok="$n"
    if [ $((S_checks % HOURLY_EVERY)) -eq 0 ]; then
      probe_state; log "hourly: ok iface=$IFACE ip=$P_ip mm=$P_mm reg=$P_reg tech=$P_tech sig=$P_sig at=$P_at qmi=$P_qmi reboots_24h=$(reboots_within 86400)"
    fi
    save_state; write_status ok; exit 0
  fi

  # ---- cellular fails: is the station online through another uplink?
  local up; up="$(other_uplink)"
  if [ -n "$up" ]; then
    if [ "$S_mode" != standby ]; then
      probe_state
      event standby "cellular not passing traffic ($CELL_WHY) but station online via $up; cellular left alone"
    fi
    S_mode=standby; reset_ladder; save_state; write_status standby; exit 0
  fi

  # ---- outage: station offline and cellular is the problem
  S_mode=failing
  S_fails=$((S_fails + 1))
  [ "$S_outage_start" -eq 0 ] && S_outage_start="$n"
  log "check failed ($S_fails in a row): $CELL_WHY; modem=$MODEM iface=${IFACE:-none} level=$S_level"
  if [ "$S_fails" -eq "$FAILS_BEFORE_ACTION" ] && [ "$S_level" -eq 0 ]; then
    probe_state; event outage "station offline: $CELL_WHY"
  fi
  if [ "$S_fails" -lt "$FAILS_BEFORE_ACTION" ]; then save_state; write_status failing; exit 0; fi
  # clock stepped backwards far: don't wait forever
  [ "$S_next_at" -gt $((n + MAX_BACKOFF * 2)) ] && S_next_at="$n"
  if [ "$n" -lt "$S_next_at" ]; then
    log "waiting before next step (level $S_level done at $(iso "$S_last_action_at"), next at $(iso "$S_next_at"))"
    save_state; write_status failing; exit 0
  fi

  local lvl=$(( S_level < 5 ? S_level + 1 : 5 ))
  probe_state
  snapshot "L$lvl-${STEP_NAME[$lvl]}"
  STEP_DESC=""
  if [ "$lvl" -lt 5 ]; then
    # a network mode / band setting that no reset clears is put back first
    radio_config_check
    [ -n "$RADIO_DESC" ] && event radio-config-restored "$RADIO_DESC"
    do_step "$lvl"
    [ -n "$RADIO_DESC" ] && STEP_DESC="radio config restored + $STEP_DESC"
    S_level=$lvl; S_last_action="${STEP_NAME[$lvl]}: $STEP_DESC"; S_last_action_at="$n"
    S_next_at=$(( n + $(backoff "$lvl") ))
    event action "L$lvl ${STEP_NAME[$lvl]}: $STEP_DESC; next step not before $(iso "$S_next_at")"
    save_state; write_status failing; exit 0
  fi

  # level 5: reboot if allowed, otherwise USB reset with a growing backoff
  local block; block="$(reboot_blocker)"
  S_level=5; S_last_action_at="$n"
  if [ -z "$block" ]; then
    S_last_action="reboot"
    S_reboots="${S_reboots:+$S_reboots }$n"; S_cycle=$((S_cycle + 1))
    S_next_at=$(( n + $(backoff 5) ))
    event reboot "still offline after $S_fails checks; rebooting (reboot $(reboots_within 86400) in 24 h)"
    save_state; write_status rebooting; sync
    act systemctl reboot
    exit 0
  fi
  STEP_DESC=""; do_step 4
  S_last_action="usb-reset (reboot blocked)"; S_cycle=$((S_cycle + 1))
  local w=$(( 1800 << (S_cycle > 3 ? 3 : S_cycle) )); [ "$w" -gt "$MAX_BACKOFF" ] && w=$MAX_BACKOFF
  S_next_at=$(( n + w ))
  event reboot-blocked "reboot not allowed ($block); did USB reset instead, next attempt not before $(iso "$S_next_at")"
  save_state; write_status failing; exit 0
}

main "$@"
