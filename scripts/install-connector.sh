#!/bin/sh
set -eu

REPOSITORY_RAW_URL="${CWG_CONNECTOR_REPOSITORY_RAW_URL:-https://raw.githubusercontent.com/wavemartinuf/codex-gateway-connector/main}"
AGENT_URL="${CWG_CONNECTOR_AGENT_URL:-$REPOSITORY_RAW_URL/connector/connector.mjs}"
INSTALL_ROOT="${CWG_CONNECTOR_INSTALL_ROOT:-$HOME/.local/lib/codex-gateway}"
CONFIG_ROOT="${CWG_CONNECTOR_CONFIG_ROOT:-$HOME/.config/codex-gateway}"
UNIT_ROOT="${CWG_CONNECTOR_UNIT_ROOT:-$HOME/.config/systemd/user}"
CONFIG_FILE="$CONFIG_ROOT/config.json"

command -v curl >/dev/null 2>&1 || {
  echo "Se requiere curl." >&2
  exit 1
}
command -v node >/dev/null 2>&1 || {
  echo "Se requiere Node.js 22 o posterior." >&2
  exit 1
}

NODE_MAJOR="$(node -p 'Number(process.versions.node.split(".")[0])')"
[ "$NODE_MAJOR" -ge 22 ] || {
  echo "Se requiere Node.js 22 o posterior." >&2
  exit 1
}

read_config_field() {
  CWG_EXISTING_CONFIG="$CONFIG_FILE" CWG_EXISTING_FIELD="$1" node -e '
    const fs = require("node:fs");
    try {
      const value = JSON.parse(fs.readFileSync(process.env.CWG_EXISTING_CONFIG, "utf8"))[process.env.CWG_EXISTING_FIELD];
      if (typeof value === "string" && value.length > 0 && !/[\r\n]/u.test(value)) process.stdout.write(value);
    } catch {}
  ' 2>/dev/null || true
}

CLOUD_URL="${CWG_CLOUD_URL:-$(read_config_field cloudUrl)}"
VM_TOKEN="${CWG_VM_TOKEN:-$(read_config_field token)}"
PROJECT_PATH="${CWG_PROJECT_PATH:-$(read_config_field projectPath)}"
CODEX_BIN="${CWG_CODEX_BIN:-$(read_config_field codexBin)}"
NONINTERACTIVE="${CWG_NONINTERACTIVE:-0}"

if [ -z "$CLOUD_URL" ]; then
  printf "URL de Codex Gateway: " >/dev/tty
  IFS= read -r CLOUD_URL </dev/tty
fi
if [ "$NONINTERACTIVE" != "1" ]; then
  printf "\nPaso 1 de 2 · Token de conexión\n" >/dev/tty
  if [ -n "$VM_TOKEN" ]; then
    VM_TOKEN_LAST4="${VM_TOKEN#${VM_TOKEN%????}}"
    printf "Hay un token configurado que termina en %s.\n" "$VM_TOKEN_LAST4" >/dev/tty
    printf "Pega un token nuevo o presiona Enter para conservarlo (no se mostrará): " >/dev/tty
  else
    printf "Pega el token nuevo que muestra el panel (no se mostrará): " >/dev/tty
  fi
  stty -echo </dev/tty
  trap 'stty echo </dev/tty 2>/dev/null || true' EXIT HUP INT TERM
  if ! IFS= read -r ENTERED_VM_TOKEN </dev/tty; then
    stty echo </dev/tty 2>/dev/null || true
    trap - EXIT HUP INT TERM
    echo "No se pudo leer el token desde esta terminal." >&2
    exit 1
  fi
  stty echo </dev/tty
  trap - EXIT HUP INT TERM
  printf "\n" >/dev/tty
  if [ -n "$ENTERED_VM_TOKEN" ]; then
    VM_TOKEN="$ENTERED_VM_TOKEN"
  fi
  unset ENTERED_VM_TOKEN
elif [ -z "$VM_TOKEN" ]; then
  echo "CWG_NONINTERACTIVE=1 requiere definir CWG_VM_TOKEN." >&2
  exit 1
fi

if ! CLOUD_URL="$(
  CWG_VALIDATE_CLOUD_URL="$CLOUD_URL" node -e '
    try {
      const url = new URL(process.env.CWG_VALIDATE_CLOUD_URL);
      if (
        url.protocol !== "https:"
        || url.username
        || url.password
        || url.search
        || url.hash
      ) process.exit(1);
      const pathname = url.pathname.replace(/\/+$/u, "");
      process.stdout.write(`${url.origin}${pathname}`);
    } catch {
      process.exit(1);
    }
  '
)"; then
  echo "La URL de Codex Gateway debe ser HTTPS y no incluir credenciales, parámetros ni fragmentos." >&2
  exit 1
fi
case "$VM_TOKEN" in
  cwg_vm_*) ;;
  *) echo "El token no tiene el formato esperado." >&2; exit 1 ;;
esac
VM_TOKEN_SUFFIX="${VM_TOKEN#cwg_vm_}"
case "$VM_TOKEN_SUFFIX" in
  ""|*[!A-Za-z0-9_-]*)
    echo "El token no tiene el formato esperado." >&2
    exit 1
    ;;
esac
[ "${#VM_TOKEN_SUFFIX}" -ge 32 ] || {
  echo "El token no tiene el formato esperado." >&2
  exit 1
}
VM_TOKEN_LAST4="${VM_TOKEN#${VM_TOKEN%????}}"
echo "Token recibido (termina en $VM_TOKEN_LAST4). Validando con el gateway..."
unset VM_TOKEN_LAST4

if ! VM_AUTH_STATUS="$(
  printf '%s\n' \
    "url = \"$CLOUD_URL/api/vm/authenticate\"" \
    'request = "POST"' \
    "header = \"Authorization: Bearer $VM_TOKEN\"" \
    'output = "/dev/null"' \
    'write-out = "%{http_code}"' \
  | curl --silent --show-error --config -
)"; then
  echo "No se pudo validar el token con Codex Gateway." >&2
  echo "Comprueba la conexión HTTPS de esta VM y vuelve a intentarlo." >&2
  exit 1
fi
case "$VM_AUTH_STATUS" in
  200) echo "Token validado correctamente." ;;
  401)
    echo "El token de conexión no es válido o ya fue reemplazado." >&2
    echo "En el panel abre la VM, pulsa “Reinstalar / token nuevo” y pega el token recién generado." >&2
    exit 1
    ;;
  *)
    echo "Codex Gateway no pudo validar el token (HTTP $VM_AUTH_STATUS)." >&2
    echo "Vuelve a intentarlo; si persiste, revisa el estado del servicio en el panel." >&2
    exit 1
    ;;
esac

if [ -n "$PROJECT_PATH" ] && [ ! -d "$PROJECT_PATH" ]; then
  echo "La ruta de proyecto guardada ya no existe; debes seleccionar la ubicación actual." >&2
  PROJECT_PATH=""
fi
if [ -z "$PROJECT_PATH" ] && [ "$NONINTERACTIVE" = "1" ]; then
  echo "CWG_NONINTERACTIVE=1 requiere una ruta de proyecto válida en CWG_PROJECT_PATH o en la configuración guardada." >&2
  exit 1
fi
if [ -z "$PROJECT_PATH" ]; then
  printf "\nPaso 2 de 2 · Proyecto\n" >/dev/tty
  printf "Ruta absoluta del proyecto [%s]: " "$PWD" >/dev/tty
  IFS= read -r PROJECT_PATH </dev/tty
  PROJECT_PATH="${PROJECT_PATH:-$PWD}"
fi
case "$PROJECT_PATH" in
  /*) ;;
  *) echo "La ruta del proyecto debe ser absoluta." >&2; exit 1 ;;
esac
[ -d "$PROJECT_PATH" ] || {
  echo "La ruta del proyecto no existe o no es un directorio." >&2
  exit 1
}
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd -P)"

if [ -n "$CODEX_BIN" ] && [ ! -x "$CODEX_BIN" ]; then
  echo "La ruta guardada de Codex ya no está disponible; buscando la instalación actual..." >&2
  CODEX_BIN=""
fi
if [ -z "$CODEX_BIN" ]; then
  CODEX_BIN="$(command -v codex 2>/dev/null || true)"
fi
if [ -z "$CODEX_BIN" ]; then
  for candidate in \
    "$HOME/.local/bin/codex" \
    "$HOME/.npm-global/bin/codex" \
    "$HOME/.volta/bin/codex" \
    "$HOME/.local/share/mise/shims/codex" \
    /usr/local/bin/codex \
    /usr/bin/codex
  do
    if [ -x "$candidate" ]; then
      CODEX_BIN="$candidate"
      break
    fi
  done
fi
[ -n "$CODEX_BIN" ] && [ -x "$CODEX_BIN" ] || {
  echo "No se encontró Codex CLI para este usuario." >&2
  echo "Instala Codex, ejecuta 'codex login' y vuelve a ejecutar este instalador." >&2
  echo "Si está en una ruta especial, usa CWG_CODEX_BIN=/ruta/absoluta/codex." >&2
  exit 1
}
CODEX_BIN="$(cd "$(dirname "$CODEX_BIN")" && pwd -P)/$(basename "$CODEX_BIN")"
if ! CODEX_VERSION="$("$CODEX_BIN" --version 2>/dev/null)"; then
  echo "Se encontró Codex en $CODEX_BIN, pero no se pudo ejecutar 'codex --version'." >&2
  echo "Corrige la instalación o define CWG_CODEX_BIN con el ejecutable válido." >&2
  exit 1
fi
printf '%s\n' "$CODEX_VERSION"
unset CODEX_VERSION
if ! "$CODEX_BIN" login status >/dev/null 2>&1; then
  echo "Codex está instalado, pero este usuario no tiene una sesión iniciada." >&2
  echo "Ejecuta 'codex login' y después vuelve a ejecutar este instalador." >&2
  exit 1
fi

umask 077
mkdir -p "$INSTALL_ROOT" "$CONFIG_ROOT" "$UNIT_ROOT"
TEMPORARY="$INSTALL_ROOT/.connector.mjs.tmp"
curl -fsSL "$AGENT_URL" -o "$TEMPORARY"
chmod 0700 "$TEMPORARY"
mv "$TEMPORARY" "$INSTALL_ROOT/connector.mjs"

CWG_WRITE_CLOUD_URL="$CLOUD_URL" \
CWG_WRITE_VM_TOKEN="$VM_TOKEN" \
CWG_WRITE_PROJECT_PATH="$PROJECT_PATH" \
CWG_WRITE_CODEX_BIN="$CODEX_BIN" \
CWG_WRITE_CONFIG="$CONFIG_ROOT/config.json" \
node -e '
  const fs = require("fs");
  fs.writeFileSync(process.env.CWG_WRITE_CONFIG, JSON.stringify({
    cloudUrl: process.env.CWG_WRITE_CLOUD_URL,
    token: process.env.CWG_WRITE_VM_TOKEN,
    projectPath: process.env.CWG_WRITE_PROJECT_PATH,
    codexBin: process.env.CWG_WRITE_CODEX_BIN,
  }, null, 2) + "\n", { mode: 0o600 });
'
unset VM_TOKEN CWG_VM_TOKEN

NODE_BIN="$(command -v node)"
UNIT_FILE="$UNIT_ROOT/codex-gateway-connector.service"
CWG_UNIT_FILE="$UNIT_FILE" \
CWG_UNIT_NODE="$NODE_BIN" \
CWG_UNIT_AGENT="$INSTALL_ROOT/connector.mjs" \
CWG_UNIT_CONFIG="$CONFIG_ROOT/config.json" \
CWG_UNIT_PROJECT="$PROJECT_PATH" \
node -e '
  const fs = require("fs");
  const commandQuote = (value) => `"${value
    .replaceAll("\\", "\\\\")
    .replaceAll("\"", "\\\"")
    .replaceAll("%", "%%")}"`;
  const directivePath = (value) => value
    .replaceAll("\\", "\\\\")
    .replaceAll("%", "%%");
  const unit = [
    "[Unit]",
    "Description=Codex Gateway VM Connector",
    "After=network-online.target",
    "Wants=network-online.target",
    "",
    "[Service]",
    "Type=simple",
    `ExecStart=${commandQuote(process.env.CWG_UNIT_NODE)} ${commandQuote(process.env.CWG_UNIT_AGENT)} --config ${commandQuote(process.env.CWG_UNIT_CONFIG)}`,
    `WorkingDirectory=${directivePath(process.env.CWG_UNIT_PROJECT)}`,
    "Restart=always",
    "RestartSec=5",
    "NoNewPrivileges=true",
    "PrivateTmp=true",
    "",
    "[Install]",
    "WantedBy=default.target",
    "",
  ].join("\n");
  fs.writeFileSync(process.env.CWG_UNIT_FILE, unit, { mode: 0o600 });
'
chmod 0644 "$UNIT_FILE"

if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
  if command -v systemd-analyze >/dev/null 2>&1; then
    if ! systemd-analyze --user verify "$UNIT_FILE"; then
      echo "No se pudo validar el servicio del conector." >&2
      echo "Comparte la salida anterior con soporte; no se anunció una instalación incompleta." >&2
      exit 1
    fi
  fi
  if ! systemctl --user enable codex-gateway-connector.service >/dev/null; then
    echo "No se pudo habilitar el servicio del conector." >&2
    exit 1
  fi
  if ! systemctl --user restart codex-gateway-connector.service; then
    echo "No se pudo iniciar el servicio del conector. Diagnóstico:" >&2
    systemctl --user status codex-gateway-connector.service --no-pager -l >&2 || true
    exit 1
  fi
  sleep 2
  if ! systemctl --user is-active --quiet codex-gateway-connector.service; then
    echo "El servicio del conector se detuvo durante el arranque. Diagnóstico:" >&2
    systemctl --user status codex-gateway-connector.service --no-pager -l >&2 || true
    if command -v journalctl >/dev/null 2>&1; then
      journalctl --user -u codex-gateway-connector.service -n 30 --no-pager >&2 || true
    fi
    exit 1
  fi
  if command -v loginctl >/dev/null 2>&1; then
    if ! loginctl enable-linger "$(id -un)" >/dev/null 2>&1; then
      echo "Aviso: no se pudo habilitar el inicio automático fuera de tu sesión." >&2
      echo "Si el conector se detiene al cerrar SSH, ejecuta:" >&2
      echo "  sudo loginctl enable-linger $(id -un)" >&2
    fi
  fi
  echo "Conector instalado y ejecutándose."
  echo "Estado: systemctl --user status codex-gateway-connector"
else
  LOG_FILE="$CONFIG_ROOT/connector.log"
  PID_FILE="$CONFIG_ROOT/connector.pid"
  if [ -f "$PID_FILE" ]; then
    OLD_PID="$(sed -n '1p' "$PID_FILE" 2>/dev/null || true)"
    case "$OLD_PID" in
      ""|*[!0-9]*) ;;
      *)
        OLD_COMMAND="$(ps -p "$OLD_PID" -o args= 2>/dev/null || true)"
        case "$OLD_COMMAND" in
          *"$INSTALL_ROOT/connector.mjs"*)
            kill "$OLD_PID" 2>/dev/null || true
            CONNECTOR_WAIT=0
            while kill -0 "$OLD_PID" 2>/dev/null && [ "$CONNECTOR_WAIT" -lt 20 ]; do
              sleep 1
              CONNECTOR_WAIT=$((CONNECTOR_WAIT + 1))
            done
            ;;
        esac
        ;;
    esac
    rm -f "$PID_FILE"
  fi
  nohup "$NODE_BIN" "$INSTALL_ROOT/connector.mjs" --config "$CONFIG_ROOT/config.json" \
    >>"$LOG_FILE" 2>&1 </dev/null &
  CONNECTOR_PID="$!"
  echo "$CONNECTOR_PID" >"$PID_FILE"
  sleep 2
  if ! kill -0 "$CONNECTOR_PID" 2>/dev/null; then
    echo "El conector se detuvo durante el arranque. Últimas líneas del registro:" >&2
    tail -n 30 "$LOG_FILE" >&2 || true
    rm -f "$PID_FILE"
    exit 1
  fi
  echo "Conector instalado y ejecutándose en segundo plano."
  echo "systemd de usuario no está disponible; revisa $LOG_FILE si necesitas diagnosticarlo."
fi
