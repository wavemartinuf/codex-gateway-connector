#!/bin/sh
set -eu

REPOSITORY_RAW_URL="${CWG_CONNECTOR_REPOSITORY_RAW_URL:-https://raw.githubusercontent.com/wavemartinuf/codex-gateway-connector/main}"
AGENT_URL="${CWG_CONNECTOR_AGENT_URL:-$REPOSITORY_RAW_URL/connector/connector.mjs}"
INSTALL_ROOT="${CWG_CONNECTOR_INSTALL_ROOT:-$HOME/.local/lib/codex-gateway}"
CONFIG_ROOT="${CWG_CONNECTOR_CONFIG_ROOT:-$HOME/.config/codex-gateway}"
UNIT_ROOT="${CWG_CONNECTOR_UNIT_ROOT:-$HOME/.config/systemd/user}"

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

CLOUD_URL="${CWG_CLOUD_URL:-}"
VM_TOKEN="${CWG_VM_TOKEN:-}"
PROJECT_PATH="${CWG_PROJECT_PATH:-}"
CODEX_BIN="${CWG_CODEX_BIN:-}"

if [ -z "$CLOUD_URL" ]; then
  printf "URL de Codex Gateway: " >/dev/tty
  IFS= read -r CLOUD_URL </dev/tty
fi
if [ -z "$VM_TOKEN" ]; then
  printf "Token de conexión (no se mostrará): " >/dev/tty
  stty -echo </dev/tty
  trap 'stty echo </dev/tty 2>/dev/null || true' EXIT HUP INT TERM
  IFS= read -r VM_TOKEN </dev/tty
  stty echo </dev/tty
  trap - EXIT HUP INT TERM
  printf "\n" >/dev/tty
fi
if [ -z "$PROJECT_PATH" ]; then
  printf "Ruta absoluta del proyecto [%s]: " "$PWD" >/dev/tty
  IFS= read -r PROJECT_PATH </dev/tty
  PROJECT_PATH="${PROJECT_PATH:-$PWD}"
fi

case "$CLOUD_URL" in
  https://*) ;;
  *) echo "La URL debe comenzar con https://." >&2; exit 1 ;;
esac
case "$VM_TOKEN" in
  cwg_vm_*) ;;
  *) echo "El token no tiene el formato esperado." >&2; exit 1 ;;
esac
case "$PROJECT_PATH" in
  /*) ;;
  *) echo "La ruta del proyecto debe ser absoluta." >&2; exit 1 ;;
esac
[ -d "$PROJECT_PATH" ] || {
  echo "La ruta del proyecto no existe o no es un directorio." >&2
  exit 1
}
PROJECT_PATH="$(cd "$PROJECT_PATH" && pwd -P)"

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
"$CODEX_BIN" --version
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
  const quote = (value) => JSON.stringify(value);
  const unit = [
    "[Unit]",
    "Description=Codex Gateway VM Connector",
    "After=network-online.target",
    "Wants=network-online.target",
    "",
    "[Service]",
    "Type=simple",
    `ExecStart=${quote(process.env.CWG_UNIT_NODE)} ${quote(process.env.CWG_UNIT_AGENT)} --config ${quote(process.env.CWG_UNIT_CONFIG)}`,
    `WorkingDirectory=${quote(process.env.CWG_UNIT_PROJECT)}`,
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
chmod 0600 "$UNIT_FILE"

if command -v systemctl >/dev/null 2>&1 && systemctl --user daemon-reload >/dev/null 2>&1; then
  systemctl --user enable --now codex-gateway-connector.service
  if command -v loginctl >/dev/null 2>&1; then
    loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || true
  fi
  echo "Conector instalado y ejecutándose."
  echo "Estado: systemctl --user status codex-gateway-connector"
else
  LOG_FILE="$CONFIG_ROOT/connector.log"
  nohup "$NODE_BIN" "$INSTALL_ROOT/connector.mjs" --config "$CONFIG_ROOT/config.json" \
    >>"$LOG_FILE" 2>&1 </dev/null &
  echo "$!" >"$CONFIG_ROOT/connector.pid"
  echo "Conector instalado y ejecutándose en segundo plano."
  echo "systemd de usuario no está disponible; revisa $LOG_FILE si necesitas diagnosticarlo."
fi
