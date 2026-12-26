#!/bin/sh
# 1) sincroniza via HTTPS (não serve nada sem hora válida); 2) gera o chrony.conf;
# 3) mantém o sync periódico em segundo plano; 4) roda o chronyd sob libfaketime.
set -eu

export STATE_DIR=${STATE_DIR:-/run/relay} TZ=UTC
SYNC_INTERVAL=${SYNC_INTERVAL:-900}
MAX_STALE=${MAX_STALE:-21600}      # sem sync por tanto tempo => encerra (fail-closed)
NTP_ALLOW=${NTP_ALLOW:-"192.168.0.0/16 10.0.0.0/8 172.16.0.0/12"}
NTP_STRATUM=${NTP_STRATUM:-3}      # precisão real: dezenas de ms (HTTPS), não é stratum 1
export SYNC_INTERVAL

log() { echo "[entrypoint] $*"; }
SU="su-exec chrony"
$SU mkdir -p "$STATE_DIR"
$SU mkdir -m 0750 /run/chrony

# --- 1) sync inicial, com backoff
delay=5
until $SU /usr/local/bin/sync-time.sh; do
    log "sync inicial falhou; nova tentativa em ${delay}s"
    sleep "$delay"
    delay=$(( delay < 60 ? delay * 2 : 60 ))
done

# --- 2) chrony.conf
conf="$STATE_DIR/chrony.conf"
$SU sh -c 'cat > "$1"' sh "$conf" <<CONF
# Fonte local (hora do libfaketime, derivada do HTTPS)
local stratum $NTP_STRATUM
cmdport 0
pidfile /run/pid/chronyd.pid
ratelimit interval 3 burst 8 leak 2
$(for net in $NTP_ALLOW; do echo "allow $net"; done)
CONF

# --- 3) sync periódico (com jitter para não criar um padrão fixo de tráfego)
main=$$
(
    while :; do
        jitter=$(( $(od -An -N2 -tu2 /dev/urandom) % (SYNC_INTERVAL / 5 + 1) ))
        sleep $(( SYNC_INTERVAL + jitter ))
        $SU /usr/local/bin/sync-time.sh || true
        last=$(cat "$STATE_DIR/last_sync")
        if [ $(( $(cut -d. -f1 /proc/uptime) - last )) -gt "$MAX_STALE" ]; then
            log "sem sync há mais de ${MAX_STALE}s; encerrando"
            kill -TERM "$main"
            exit 0
        fi
    done
) &

# --- 4) chronyd sob libfaketime (-x: não controla o relógio do kernel, sem CAP_SYS_TIME)
# A hora inicial do processo é gravada em função do uptime em que ele vai iniciar. A primeira
# chamada mede a própria latência (fork/exec) para prever o instante do exec.
t_a=$(cut -d' ' -f1 /proc/uptime)
$SU /usr/local/bin/sync-time.sh --spec-only "$t_a"
t_b=$(cut -d' ' -f1 /proc/uptime)
m_start=$(awk -v a="$t_a" -v b="$t_b" 'BEGIN { printf "%.2f", b + (b - a) }')
$SU /usr/local/bin/sync-time.sh --spec-only "$m_start"

export LD_PRELOAD=/usr/lib/faketime/libfaketime.so.1
export FAKETIME_TIMESTAMP_FILE="$STATE_DIR/spec"
# relê o arquivo a cada chamada: a troca do spec vale no instante exato da leitura
export FAKETIME_NO_CACHE=1 DONT_FAKE_MONOTONIC=1 FAKETIME_DONT_FAKE_MONOTONIC=1
log "iniciando chronyd"
exec chronyd -d -x -u chrony -f "$conf"
