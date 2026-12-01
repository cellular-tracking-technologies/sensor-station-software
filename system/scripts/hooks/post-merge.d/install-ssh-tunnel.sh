#!/bin/bash
# CTT OTA hook: make the autossh reverse tunnel recover from a refused forward.
#
#   Source: $REPO/system/ssh/ssh_config.d/ctt-*.conf
#   Dest:   /etc/ssh/ssh_config.d/                       (root:root 0644)
#   Reload: none — ssh reads it on every new connection, so autossh's next
#           session picks it up.
#
#   Source: $REPO/system/ssh/autossh-ssh-tunnel.service.d/ctt-*.conf
#   Dest:   /etc/systemd/system/autossh-ssh-tunnel.service.d/   (root:root 0644)
#   Reload: systemctl daemon-reload. Restart= applies at once; the Environment=
#           line applies at the unit's next start. The running tunnel is NOT
#           restarted: this hook may be running over that tunnel.
#
# autossh-ssh-tunnel.service itself is not in this repo: Django writes it when an
# admin queues an AutoSSH script (HZ-010). The drop-in is harmless on a station
# that has no such unit yet and takes effect when one is written.
set -e

source "${CTT_HOOK_LIB:-$(dirname "$(readlink -f "$0")")/../_lib.sh}"
require_root

SRC="${REPO:-/usr/lib/ctt/sensor-station-software}/system/ssh"
SSH_DST="${CTT_SSH_CONFIG_D:-/etc/ssh/ssh_config.d}"
DROPIN_DST="${CTT_SYSTEMD_DIR:-/etc/systemd/system}/autossh-ssh-tunnel.service.d"

mkdir -p "$SSH_DST" "$DROPIN_DST"

deploy_dir "$SRC/ssh_config.d" "$SSH_DST" 'ctt-*.conf' 644 '' ''
deploy_dir "$SRC/autossh-ssh-tunnel.service.d" "$DROPIN_DST" 'ctt-*.conf' 644 '' \
  'systemctl daemon-reload'
