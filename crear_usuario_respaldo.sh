cat > /root/crear_usuario_respaldo.sh <<'EOF'
#!/bin/bash
# Uso: ./crear_usuario_respaldo.sh <servidor> <ip_origen> "<llave_publica>"
# Ej.: ./crear_usuario_respaldo.sh servergiganet 203.0.113.10 "ssh-ed25519 AAAA... backup-servergiganet"
set -euo pipefail

if [ $# -ne 3 ]; then
    echo "Uso: $0 <servidor> <ip_origen> \"<llave_publica>\""
    exit 1
fi

SRV="$1"; ORIGEN_IP="$2"; PUBKEY="$3"
USUARIO="bk_${SRV}"
DIR="/respaldos/${SRV}"
RRSYNC="$(command -v rrsync)" || { echo "rrsync no está instalado"; exit 1; }

# Validaciones básicas
[[ "$SRV" =~ ^[a-z0-9_-]+$ ]] || { echo "Nombre de servidor inválido: $SRV"; exit 1; }
[[ "$PUBKEY" == ssh-* ]]      || { echo "La llave pública no parece válida"; exit 1; }

# Usuario sin contraseña utilizable (solo entra con llave).
# La shell debe ser válida: sshd ejecuta el command= a través de ella.
id "$USUARIO" &>/dev/null || useradd --create-home --shell /bin/bash "$USUARIO"
usermod -p '*' "$USUARIO"

# Carpeta del servidor: solo su usuario puede entrar
mkdir -p "$DIR"
chown -R "$USUARIO:$USUARIO" "$DIR"
chmod 700 "$DIR"
chmod 711 /respaldos      # se puede atravesar, pero no listar

# authorized_keys propiedad de root: el usuario no puede modificar sus restricciones
HOME_U=$(getent passwd "$USUARIO" | cut -d: -f6)
install -d -m 755 -o root -g root "$HOME_U/.ssh"
echo "command=\"$RRSYNC -wo $DIR\",restrict,from=\"$ORIGEN_IP\" $PUBKEY" > "$HOME_U/.ssh/authorized_keys"
chown root:root "$HOME_U/.ssh/authorized_keys"
chmod 644 "$HOME_U/.ssh/authorized_keys"

echo "OK: $USUARIO -> $DIR (solo desde $ORIGEN_IP)"
EOF
chmod 700 /root/crear_usuario_respaldo.sh
echo "Script creado en /root/crear_usuario_respaldo.sh"
