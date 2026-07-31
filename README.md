# Codex Gateway VM Connector

Conector mínimo para vincular una VM con Codex Gateway sin compartir contraseñas SSH, claves
privadas `.pem` ni credenciales del repositorio.

La VM inicia una conexión WebSocket cifrada saliente por HTTPS/443. El agente no abre puertos
entrantes y no ofrece una operación de shell remoto.

## Requisitos

- Linux.
- Node.js 22 o posterior.
- `curl`.
- Codex CLI instalado y con una sesión iniciada para el usuario que ejecutará el conector.
- Un token de VM generado por un panel Codex Gateway.

## Instalación

Use el comando que muestra el panel. Para `codexgw.wavelinktech.com`:

```bash
curl -fsSL https://raw.githubusercontent.com/wavemartinuf/codex-gateway-connector/main/scripts/install-connector.sh \
  | CWG_CLOUD_URL='https://codexgw.wavelinktech.com' sh
```

El instalador solicita el token sin mostrarlo y pregunta el directorio local del proyecto. Después:

1. valida el token con el gateway antes de modificar la VM;
2. localiza Codex y comprueba `codex --version` y `codex login status`;
3. guarda la ruta absoluta de Codex y la configuración con permisos `0600`;
4. valida e instala un servicio systemd del usuario;
5. comprueba que el servicio continúe activo y habilita su arranque persistente;
6. mantiene la conexión con reintentos automáticos si la red se interrumpe.

El token no se incluye en el comando ni debe guardarse en el historial del shell.

Cuando el gateway acepta el token, el panel cambia a **Token validado** mientras el servicio termina
de instalarse. No genere otro token durante esa fase. Si la VM tarda en aparecer en línea, el panel
ofrece un diagnóstico listo para copiar.

Si el panel reemplazó el token, vuelva a ejecutar el mismo comando y pegue el token nuevo cuando
aparezca **Paso 1 de 2 · Token de conexión**. El instalador no conserva silenciosamente un token
anterior en modo interactivo.

Si Codex está en una ubicación no habitual, indique su ruta explícitamente:

```bash
curl -fsSL https://raw.githubusercontent.com/wavemartinuf/codex-gateway-connector/main/scripts/install-connector.sh \
  | CWG_CLOUD_URL='https://codexgw.wavelinktech.com' \
    CWG_CODEX_BIN='/ruta/absoluta/codex' sh
```

## Operaciones permitidas

El protocolo solo admite:

- consultar `codex --version`;
- consultar `codex login status`;
- iniciar y detener `codex app-server`;
- transportar JSONL de esa instancia.

No existe una operación para ejecutar comandos arbitrarios.

## Archivos instalados

```text
~/.local/lib/codex-gateway/connector.mjs
~/.config/codex-gateway/config.json
~/.config/systemd/user/codex-gateway-connector.service
```

Estado y logs:

```bash
systemctl --user status codex-gateway-connector
journalctl --user -u codex-gateway-connector -f
```

Una instalación correcta termina con `Conector instalado y ejecutándose.`. Si no puede validar o
iniciar el servicio, el instalador finaliza con error y muestra el diagnóstico; no anuncia una
instalación incompleta como exitosa.

## Seguridad

La configuración contiene un secreto exclusivo para una VM. No la copie a repositorios, tickets
ni chats. Si un token se expone, rótelo desde el panel y vuelva a ejecutar el instalador.

Para reportar una vulnerabilidad, consulte [SECURITY.md](SECURITY.md).
