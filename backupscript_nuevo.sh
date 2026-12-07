#!/bin/bash
# -*- ENCODING: UTF-8 -*-
# ==============================================================================
# backupscript.sh — Envía el respaldo más reciente de cPanel al servidor de respaldos
#
# Requisitos:
#   - Usuario restringido bk_<SERVER_NAME> en el servidor de respaldos (rrsync -wo)
#   - Llave privada /root/.ssh/backup_<SERVER_NAME> en este servidor
#   - backupscript.conf (en la misma carpeta que este script) con:
#         SERVER_NAME="nombre-de-la-carpeta"
#
# Este archivo es IDÉNTICO en todos los servidores. Lo que cambia va en el .conf
# ==============================================================================
set -uo pipefail

# ==============================================================================
# CONFIGURACIÓN COMÚN (cualquiera de estos valores se puede cambiar en el .conf)
# ==============================================================================
REMOTE_IP="209.126.85.103"
REMOTE_PORT="2222"
EMAIL="mastergiganet@gmail.com"

BACKUP_ROOT="/backup"                    # Carpeta de respaldos de cPanel
LOG_DIR="/var/log/backupscript"          # Aquí quedan los logs de cada ejecución
LOG_KEEP_DAYS=30                         # Días que se guardan los logs locales
LOCK_FILE="/var/lock/backupscript.lock"

WAIT_MAX_MIN=240     # Minutos máximos esperando a que cPanel termine su respaldo
MAX_AGE_DAYS=2       # Avisa si el respaldo más nuevo de cPanel es más viejo que esto
MAX_DELETE=20        # Si hubiera que borrar más archivos que esto en el destino, no los borra y avisa
WHOLE_FILE="yes"     # yes = envía archivos completos (más rápido con .tar.gz) | no = usa delta de rsync
BWLIMIT=""           # Límite de ancho de banda, ej. "50M" (vacío = sin límite)
HEALTHCHECK_URL=""   # Opcional: URL de healthchecks.io / Uptime Kuma (vacío = desactivado)

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
CONF_FILE="$SCRIPT_DIR/backupscript.conf"   # El .conf va en la misma carpeta que este script
SERVER_NAME=""

# ==============================================================================
# CARGAR CONFIGURACIÓN DEL SERVIDOR
# ==============================================================================
if [ -f "$CONF_FILE" ]; then
    # shellcheck source=/dev/null
    source "$CONF_FILE"
fi
[ -z "$SERVER_NAME" ] && SERVER_NAME="$(hostname -s)"

REMOTE_USER="bk_${SERVER_NAME}"
SSH_KEY="/root/.ssh/backup_${SERVER_NAME}"
DEST="${REMOTE_USER}@${REMOTE_IP}:/"     # rrsync ya encierra al usuario en /respaldos/<SERVER_NAME>
MARKER_NAME="ULTIMO_RESPALDO.txt"

SSH_CMD="ssh -i $SSH_KEY -p $REMOTE_PORT -o BatchMode=yes -o IdentitiesOnly=yes \
-o ConnectTimeout=30 -o ServerAliveInterval=30 -o ServerAliveCountMax=10 \
-o Compression=no -c aes128-gcm@openssh.com,chacha20-poly1305@openssh.com,aes128-ctr"

# ==============================================================================
# FUNCIONES
# ==============================================================================
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/backup_$(date +%F_%H%M%S).log"
WARN_COUNT=0
MARKER_DIR=""
dirname=""

log()  { echo "[$(date '+%F %T')] $*" | tee -a "$LOG_FILE"; }
warn() { log "ADVERTENCIA: $*"; WARN_COUNT=$((WARN_COUNT + 1)); }

send_mail() {   # $1 = asunto; el cuerpo es el log completo
    if command -v mail >/dev/null 2>&1; then
        mail -s "$1" "$EMAIL" < "$LOG_FILE"
    else
        log "AVISO: no existe el comando 'mail'; no se pudo enviar el correo."
    fi
}

ping_health() { # $1 = "" (éxito) o "/fail"
    [ -n "$HEALTHCHECK_URL" ] || return 0
    curl -fsS -m 10 --retry 3 -o /dev/null "${HEALTHCHECK_URL}${1:-}" \
        || log "AVISO: no se pudo avisar a HEALTHCHECK_URL"
}

finish() {      # $1 = OK | WARN | FAIL    $2 = detalle para el asunto
    local estado="$1" detalle="$2" asunto
    trap - INT TERM HUP
    [ -n "$MARKER_DIR" ] && rm -rf "$MARKER_DIR"
    case "$estado" in
        OK)   asunto="✅ Respaldo COMPLETO ${SERVER_NAME} (${detalle})";              ping_health ""      ;;
        WARN) asunto="⚠️ Respaldo con ADVERTENCIAS ${SERVER_NAME} (${detalle})";      ping_health ""      ;;
        *)    asunto="❌ RESPALDO FALLIDO ${SERVER_NAME} (${detalle})";               ping_health "/fail" ;;
    esac
    log "Resultado: $asunto"
    send_mail "$asunto"
    find "$LOG_DIR" -name 'backup_*.log' -mtime +"$LOG_KEEP_DAYS" -delete 2>/dev/null
    [ "$estado" = "FAIL" ] && exit 1
    exit 0
}

fail() {        # $1 = mensaje para el log   $2 = detalle corto para el asunto
    log "ERROR: $1"
    finish FAIL "$2"
}

trap 'fail "El script fue interrumpido (se recibió una señal de parada)." "interrumpido"' INT TERM HUP

# ==============================================================================
# 1. VALIDACIONES
# ==============================================================================
log "=== Respaldo de ${SERVER_NAME} hacia ${REMOTE_IP} ==="

[[ "$SERVER_NAME" =~ ^[a-z0-9_-]+$ ]] \
    || fail "Nombre de servidor inválido: '$SERVER_NAME'. Revisa $CONF_FILE." "configuración"

[ -f "$SSH_KEY" ] \
    || fail "No existe la llave $SSH_KEY. ¿Se creó la llave y el usuario $REMOTE_USER? Revisa $CONF_FILE." "configuración"

# Evitar dos respaldos al mismo tiempo
exec 9>"$LOCK_FILE"
flock -n 9 || fail "Ya hay otro respaldo en ejecución; se canceló esta ejecución." "ya estaba en ejecución"

# ==============================================================================
# 2. ESPERAR A QUE cPanel TERMINE SU RESPALDO
# ==============================================================================
waited=0
while pgrep -f 'cpbackup|pkgacct' >/dev/null; do
    [ "$waited" -ge "$WAIT_MAX_MIN" ] \
        && fail "cPanel sigue generando su respaldo después de ${WAIT_MAX_MIN} minutos de espera." "cPanel no terminó"
    [ "$waited" -eq 0 ] && log "cPanel está generando su respaldo; esperando a que termine..."
    sleep 60
    waited=$((waited + 1))
done
[ "$waited" -gt 0 ] && log "cPanel terminó (se esperó ${waited} min)."

# ==============================================================================
# 3. UBICAR Y VALIDAR EL RESPALDO MÁS RECIENTE
# ==============================================================================
dirname=$(find "$BACKUP_ROOT" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
            -regex '.*/[0-9]{4}-[0-9]{2}-[0-9]{2}' -printf '%f\n' 2>/dev/null | sort | tail -n 1)

[ -n "$dirname" ] \
    || fail "No se encontró ningún respaldo con fecha (AAAA-MM-DD) en $BACKUP_ROOT." "no hay origen"

SRC="$BACKUP_ROOT/$dirname"

[ -e "$SRC/backup_incomplete" ] \
    && fail "cPanel marcó el respaldo $dirname como incompleto (existe $SRC/backup_incomplete)." "$dirname incompleto"

ACCOUNTS=$(find "$SRC/accounts" -mindepth 1 -maxdepth 1 2>/dev/null | wc -l)
[ "$ACCOUNTS" -gt 0 ] \
    || fail "$SRC/accounts no existe o está vacía. No se envía nada para no borrar el respaldo remoto." "$dirname vacío"

AGE_DAYS=$(( ( $(date +%s) - $(date -d "$dirname" +%s) ) / 86400 ))
[ "$AGE_DAYS" -gt "$MAX_AGE_DAYS" ] \
    && warn "El respaldo más reciente de cPanel ($dirname) tiene ${AGE_DAYS} días. ¿cPanel dejó de generar respaldos?"

CP_LOG=$(ls -1t /usr/local/cpanel/logs/cpbackup/*.log 2>/dev/null | head -n 1)
if [ -n "$CP_LOG" ]; then
    if grep -q 'Final state is Backup::Success' "$CP_LOG"; then
        log "Log de cPanel: su último respaldo terminó con éxito."
    else
        warn "El último log de cPanel ($CP_LOG) no indica 'Backup::Success'. Conviene revisarlo."
    fi
fi

log "Origen: $SRC ($ACCOUNTS cuentas, $(du -sh "$SRC" 2>/dev/null | cut -f1))"

# ==============================================================================
# 4. TRANSFERENCIA
# ==============================================================================
RSYNC_OPTS=(
    -a -i --stats
    --delete --delete-delay --max-delete="$MAX_DELETE"
    --delay-updates --partial-dir=.rsync-partial
    --filter="P $MARKER_NAME"
)
[ "$WHOLE_FILE" = "yes" ] && RSYNC_OPTS+=(--whole-file)
[ -n "$BWLIMIT" ]         && RSYNC_OPTS+=(--bwlimit="$BWLIMIT")
[ -t 1 ]                  && RSYNC_OPTS+=(--info=progress2)   # progreso solo si se ejecuta a mano

log "Enviando a $DEST ..."
START=$(date +%s)

nice -n 19 ionice -c2 -n7 rsync "${RSYNC_OPTS[@]}" -e "$SSH_CMD" "$SRC/" "$DEST" 2>&1 | tee -a "$LOG_FILE"
RC=${PIPESTATUS[0]}

sed -i 's/.*\r//' "$LOG_FILE"   # quita del log las líneas intermedias de progreso
DUR=$(( ($(date +%s) - START) / 60 ))

case "$RC" in
    0)  log "rsync terminó correctamente en ${DUR} min." ;;
    24) warn "Algunos archivos desaparecieron del origen durante la copia (código 24). La copia terminó en ${DUR} min." ;;
    25) fail "rsync no borró archivos en el destino porque eran más de $MAX_DELETE (protección --max-delete). \
Revisa si faltan cuentas en $SRC/accounts. Si el cambio es esperado, sube MAX_DELETE en $CONF_FILE para una ejecución." \
             "$dirname: demasiados borrados" ;;
    *)  fail "rsync falló con código $RC (ver detalle arriba)." "$dirname: error rsync $RC" ;;
esac

# ==============================================================================
# 5. MARCA DEL ÚLTIMO RESPALDO EN EL DESTINO
# ==============================================================================
MARKER_DIR=$(mktemp -d)
cat > "$MARKER_DIR/$MARKER_NAME" <<EOM
servidor:        $SERVER_NAME
respaldo_cpanel: $dirname
cuentas:         $ACCOUNTS
enviado:         $(date '+%F %T %Z')
duracion_min:    $DUR
EOM

if rsync -a -e "$SSH_CMD" "$MARKER_DIR/$MARKER_NAME" "$DEST" >>"$LOG_FILE" 2>&1; then
    log "Marca $MARKER_NAME actualizada en el destino."
else
    warn "No se pudo actualizar $MARKER_NAME en el destino."
fi

# ==============================================================================
# 6. RESULTADO
# ==============================================================================
if [ "$WARN_COUNT" -gt 0 ]; then
    finish WARN "$dirname"
else
    finish OK "$dirname"
fi
