#!/bin/sh
# Hora exclusivamente via HTTPS (cabeçalho "Date" de vários servidores). O relógio de
# parede do host NUNCA é lido: só o contador monotônico (/proc/uptime) é usado para medir
# intervalos entre as requisições.
#
# Método: para cada amostra, o instante em que o servidor gerou o Date está entre o envio
# da requisição e o primeiro byte da resposta (tempos do curl, em uptime), e a hora real
# nesse instante está em [Date, Date+1). Isso dá uma janela para "âncora = hora real -
# uptime". A interseção das janelas de várias amostras (em fases diferentes do segundo)
# estreita a âncora a dezenas de ms; a mediana entre fontes descarta uma fonte errada.
#
# Uso: sync-time.sh               mede a âncora e atualiza a especificação do libfaketime
#      sync-time.sh --spec-only M regrava a especificação para um chronyd iniciado em uptime M
set -eu

STATE_DIR=${STATE_DIR:-/run/relay}
SOURCES=${TIME_SOURCES:-"https://www.google.com https://www.microsoft.com https://www.apple.com https://www.amazon.com"}
SAMPLES=${SAMPLES:-12}
MIN_SOURCES=${MIN_SOURCES:-2}
MAX_SPREAD_MS=${MAX_SPREAD_MS:-1500}

log() { echo "[sync-time] $*"; }
mono() { cut -d' ' -f1 /proc/uptime; }
rand() { od -An -N2 -tu2 /dev/urandom | tr -d ' '; }

atomic_write() {  # arquivo, conteúdo
    tmp="$STATE_DIR/.tmp.$$"
    printf '%s\n' "$2" > "$tmp"
    mv -f "$tmp" "$1"
}

# Especificação do libfaketime: "@HORA" faz o relógio do chronyd valer HORA no momento em que
# o libfaketime lê o arquivo (e seguir a partir dali). Como a leitura ocorre na primeira
# chamada de relógio após a troca do arquivo, a HORA gravada é a hora real prevista para
# esse instante (âncora + uptime). Por isso, ao trocar o arquivo, o sync "cutuca" o chronyd
# (chronyc) para forçar a leitura imediata.
spec_for() {  # âncora, uptime alvo
    out=$(awk -v a="$1" -v m="$2" 'BEGIN {
        s = a + m; sec = int(s); ms = int((s - sec) * 1000 + 0.5)
        if (ms >= 1000) { sec++; ms -= 1000 }
        printf "%d %03d\n", sec, ms }')
    echo "@$(date -u -d "@${out% *}" '+%Y-%m-%d %H:%M:%S').${out#* }"
}

apply_now() {  # âncora: aplica no chronyd em execução, com o instante de leitura controlado
    tgt=$(awk -v m="$(mono)" 'BEGIN { printf "%.2f", m + 0.30 }')
    tmp="$STATE_DIR/.tmp.$$"
    spec_for "$1" "$tgt" > "$tmp"
    sleep 0.25
    while awk -v t="$tgt" -v n="$(mono)" 'BEGIN { exit !(n < t - 0.01) }'; do sleep 0.01; done
    mv -f "$tmp" "$STATE_DIR/spec"
    chronyc -n tracking > /dev/null 2>&1 || true
}

if [ "${1:-}" = "--spec-only" ]; then   # início do chronyd previsto para o uptime $2
    atomic_write "$STATE_DIR/spec" "$(spec_for "$(cat "$STATE_DIR/anchor")" "$2")"
    touch "$STATE_DIR/started"
    exit 0
fi

sample_source() {  # url, arquivo de saída
    url=$1 out=$2 n=0
    while [ "$n" -lt "$SAMPLES" ]; do
        n=$((n + 1))
        m0=$(mono)
        res=$(curl -sI -o /dev/null -D - --proto '=https' --tlsv1.2 --max-time 10 \
            -w 'T %{time_pretransfer} %{time_starttransfer} %{time_total}\n' "$url" 2>/dev/null) || res=""
        m1=$(mono)
        hdr=$(printf '%s\n' "$res" | tr -d '\r' | sed -n 's/^[Dd]ate: //p' | head -n 1)
        tm=$(printf '%s\n' "$res" | sed -n 's/^T //p')
        [ -n "$hdr" ] && [ -n "$tm" ] && echo "$m0 $m1 $tm | $hdr" >> "$out"
        sleep "0.$(( $(rand) % 6 + 1 ))"   # fases variadas do segundo
    done
}

work=$(mktemp -d "$STATE_DIR/.sync.XXXXXX")
trap 'rm -rf "$work"' EXIT
i=0
for url in $SOURCES; do
    i=$((i + 1))
    sample_source "$url" "$work/$i" &
done
wait

# âncora por fonte: "âncora largura"
results=$(awk -v min=$((SAMPLES / 3)) '
BEGIN { split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", mn, " "); for (i = 1; i <= 12; i++) mon[mn[i]] = i }
function days(y, m, d,   era, yoe, mp, doy, doe) {
    y -= (m <= 2); era = int((y >= 0 ? y : y - 399) / 400); yoe = y - era * 400
    mp = (m + 9) % 12; doy = int((153 * mp + 2) / 5) + d - 1
    doe = yoe * 365 + int(yoe / 4) - int(yoe / 100) + doy
    return era * 146097 + doe - 719468 }
{
    split($0, p, "|"); split(p[1], f, " "); split(p[2], h, " ")
    if (h[6] != "GMT" || !(h[3] in mon)) next
    split(h[5], t, ":")
    D = days(h[4], mon[h[3]], h[2]) * 86400 + t[1] * 3600 + t[2] * 60 + t[3]
    glo = f[1] + f[3] - 0.01                    # início do envio (uptime)
    ghi = f[2] - (f[5] - f[4]) + 0.01           # chegada do primeiro byte (uptime)
    if (ghi < glo) ghi = f[2] + 0.01
    lo = D - ghi; hi = D + 1 - glo
    k = FILENAME
    if (!(k in cnt)) { L[k] = lo; H[k] = hi }
    cnt[k]++
    if (lo > L[k]) L[k] = lo
    if (hi < H[k]) H[k] = hi
}
END { for (k in cnt) {
    if (cnt[k] < min || L[k] - H[k] > 0.05) continue       # amostras insuficientes/inconsistentes
    w = H[k] - L[k]; if (w < 0) w = 0
    printf "%.3f %.3f\n", (L[k] + H[k]) / 2, w } }' "$work"/* 2>/dev/null || true)

count=$(printf '%s' "$results" | grep -c . || true)
if [ "$count" -lt "$MIN_SOURCES" ]; then
    log "apenas $count fonte(s) válida(s) (mínimo $MIN_SOURCES); mantendo estado atual"
    exit 1
fi

# mediana entre fontes e dispersão (max - min), em segundos
set -- $(printf '%s\n' "$results" | cut -d' ' -f1 | sort -n | awk '
    { a[NR] = $1 }
    END { m = (NR % 2) ? a[(NR + 1) / 2] : (a[NR / 2] + a[NR / 2 + 1]) / 2
          printf "%.3f %.3f\n", m, a[NR] - a[1] }')
anchor=$1
spread=$2
width=$(printf '%s\n' "$results" | cut -d' ' -f2 | sort -n | head -n 1)

if awk -v s="$spread" -v max="$MAX_SPREAD_MS" 'BEGIN { exit !(s * 1000 > max) }'; then
    log "fontes divergentes (dispersão ${spread}s > ${MAX_SPREAD_MS}ms); mantendo estado atual"
    exit 1
fi

old=$(cat "$STATE_DIR/anchor" 2>/dev/null || echo "")
atomic_write "$STATE_DIR/anchor" "$anchor"
atomic_write "$STATE_DIR/last_sync" "$(mono | cut -d. -f1)"

delta=""
[ -n "$old" ] && delta=$(awk -v a="$anchor" -v o="$old" 'BEGIN { printf ", variação %+.3fs", a - o }')
log "âncora ${anchor} (${count} fontes, melhor janela ${width}s, dispersão ${spread}s${delta})"

if [ ! -f "$STATE_DIR/started" ]; then
    atomic_write "$STATE_DIR/anchor_applied" "$anchor"
    exit 0
fi

# chronyd em execução: só corrige se o erro (âncora aplicada x medida) passar da tolerância,
# para não injetar o ruído da própria medição (deriva do oscilador do host, por exemplo)
applied=$(cat "$STATE_DIR/anchor_applied")
if awk -v a="$anchor" -v o="$applied" -v t="${STEP_THRESHOLD_MS:-150}" 'BEGIN { d = a - o; if (d < 0) d = -d; exit !(d * 1000 > t) }'; then
    apply_now "$anchor"
    atomic_write "$STATE_DIR/anchor_applied" "$anchor"
    log "hora do relay corrigida em $(awk -v a="$anchor" -v o="$applied" 'BEGIN { printf "%+.3f", o - a }')s"
fi
