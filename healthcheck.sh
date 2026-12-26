#!/bin/sh
# Saudável = daemon responde E o último sync com sucesso é recente (tudo em uptime)
set -eu
STATE_DIR=${STATE_DIR:-/run/relay}
max_age=$(( ${SYNC_INTERVAL:-900} * 3 ))
last=$(cat "$STATE_DIR/last_sync")
now=$(cut -d. -f1 /proc/uptime)
[ $(( now - last )) -le "$max_age" ]
chronyc -n tracking > /dev/null
