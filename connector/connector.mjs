#!/usr/bin/env node

import { access, readFile, realpath, stat } from "node:fs/promises";
import { constants } from "node:fs";
import os from "node:os";
import path from "node:path";
import { spawn } from "node:child_process";
import readline from "node:readline";

const AGENT_VERSION = "0.1.5";
const MAX_LINE_BYTES = 16_000_000;
const CONNECT_TIMEOUT_MS = 15_000;
const channels = new Map();
let websocket = null;
let heartbeat = null;
let reconnectTimer = null;
let stopping = false;
let reconnectAttempt = 0;
let lastGatewayMessageAt = 0;

const config = await loadConfiguration();
const codexBin = await discoverCodex(config.codexBin);
const projectPath = await validateProjectPath(config.projectPath);

connect();

process.once("SIGTERM", shutdown);
process.once("SIGINT", shutdown);

function connect() {
  if (stopping) return;
  clearReconnect();
  let socket;
  try {
    socket = new WebSocket(connectorUrl(config.cloudUrl));
  } catch (error) {
    scheduleReconnect(error instanceof Error ? error.message : "No se pudo abrir la conexión");
    return;
  }
  websocket = socket;
  const connectTimer = setTimeout(() => {
    if (stopping || websocket !== socket || socket.readyState === WebSocket.OPEN) return;
    reconnectSocket(socket, "La conexión cifrada no terminó de abrirse");
  }, CONNECT_TIMEOUT_MS);
  connectTimer.unref();

  socket.addEventListener("open", () => {
    if (websocket !== socket) {
      try { socket.close(); } catch {}
      return;
    }
    clearTimeout(connectTimer);
    lastGatewayMessageAt = Date.now();
    send({ type: "authenticate", token: config.token });
  });

  socket.addEventListener("message", (event) => {
    if (websocket !== socket) return;
    lastGatewayMessageAt = Date.now();
    void handleMessage(event.data).catch((error) => {
      safeLog("error", error instanceof Error ? error.message : "Mensaje inválido del servidor");
    });
  });

  socket.addEventListener("close", (event) => {
    clearTimeout(connectTimer);
    if (websocket !== socket) return;
    websocket = null;
    clearHeartbeat();
    stopAllChannels();
    if (stopping) return;
    const reason = String(event.reason || "").trim();
    scheduleReconnect(
      reason
        ? `El gateway cerró la conexión (${event.code}): ${reason}`
        : `La conexión con el gateway se cerró (${event.code})`,
    );
  });

  socket.addEventListener("error", () => {
    clearTimeout(connectTimer);
    if (stopping || websocket !== socket) return;
    safeLog("warn", "No se pudo mantener la conexión cifrada con el gateway");
    reconnectSocket(socket, "La conexión cifrada falló");
  });
}

async function handleMessage(raw) {
  const message = JSON.parse(String(raw));
  if (!message || typeof message !== "object" || Array.isArray(message)) return;
  if (message.type === "authenticated") {
    reconnectAttempt = 0;
    startHeartbeat(Number(message.heartbeatSeconds) || 30);
    const version = await capture(codexBin, ["--version"], projectPath, 15_000);
    const login = await capture(codexBin, ["login", "status"], projectPath, 15_000);
    send({
      type: "ready",
      projectPath,
      codexBin,
      codexVersion: (version.stdout || version.stderr).trim().slice(0, 100),
      loginStatus: (login.stdout || login.stderr).trim().slice(0, 500),
      loginCode: login.code,
      agentVersion: AGENT_VERSION,
      platform: `${process.platform}/${process.arch} · ${os.release()}`.slice(0, 120),
    });
    return;
  }
  if (message.type === "heartbeat.ack") return;
  if (message.type === "ready.ack") {
    if (message.configured === false) {
      safeLog(
        "error",
        typeof message.error === "string"
          ? message.error
          : "El gateway rechazó la configuración de esta VM",
      );
    }
    return;
  }
  if (message.type === "request") {
    await handleRequest(message);
    return;
  }
  if (message.type === "app.input") {
    const channel = channels.get(safeId(message.channelId));
    const line = typeof message.line === "string" ? message.line : null;
    if (channel?.stdin.writable && line !== null && Buffer.byteLength(line) <= MAX_LINE_BYTES) {
      channel.stdin.write(`${line}\n`);
    }
  }
}

async function handleRequest(message) {
  const id = safeId(message.id);
  const operation = typeof message.operation === "string" ? message.operation : "";
  const payload = message.payload && typeof message.payload === "object" ? message.payload : {};
  if (!id) return;
  try {
    let result;
    if (operation === "codex.version") {
      const output = await capture(codexBin, ["--version"], projectPath, 15_000);
      if (output.code !== 0) throw new Error(output.stderr || "No se pudo consultar Codex");
      result = output.stdout.trim();
    } else if (operation === "codex.loginStatus") {
      result = await capture(codexBin, ["login", "status"], projectPath, 15_000);
    } else if (operation === "app.start") {
      result = await startAppServer(safeId(payload.channelId), payload.projectPath);
    } else if (operation === "app.stop") {
      result = stopChannel(safeId(payload.channelId));
    } else if (operation === "cloud.list") {
      result = await capture(
        codexBin,
        [
          "cloud",
          "list",
          "--json",
          "--limit",
          "20",
          "--env",
          safeEnvironment(payload.environmentId),
        ],
        projectPath,
        30_000,
        500_000,
      );
    } else if (operation === "cloud.status") {
      result = await capture(
        codexBin,
        ["cloud", "status", safeTask(payload.taskId)],
        projectPath,
        30_000,
        500_000,
      );
    } else if (operation === "cloud.diff") {
      result = await capture(
        codexBin,
        ["cloud", "diff", safeTask(payload.taskId)],
        projectPath,
        60_000,
        5_000_000,
      );
    } else if (operation === "cloud.create") {
      result = await capture(
        codexBin,
        [
          "cloud",
          "exec",
          "--env",
          safeEnvironment(payload.environmentId),
          safeInstruction(payload.instruction),
        ],
        projectPath,
        60_000,
        500_000,
      );
    } else {
      throw new Error("Operación no permitida por el conector");
    }
    send({ type: "response", id, ok: true, result });
  } catch (error) {
    send({
      type: "response",
      id,
      ok: false,
      error: (error instanceof Error ? error.message : "Operación fallida").slice(0, 500),
    });
  }
}

async function startAppServer(channelId, requestedPath) {
  if (!channelId) throw new Error("Canal de app-server inválido");
  if (channels.has(channelId)) throw new Error("El canal de app-server ya existe");
  const workingDirectory = await validateProjectPath(
    typeof requestedPath === "string" ? requestedPath : projectPath,
  );
  if (workingDirectory !== projectPath) {
    throw new Error("La ruta solicitada no coincide con el proyecto autorizado");
  }
  const child = spawn(codexBin, ["app-server", "--listen", "stdio://"], {
    cwd: workingDirectory,
    shell: false,
    stdio: ["pipe", "pipe", "pipe"],
    env: process.env,
  });
  channels.set(channelId, child);
  const lines = readline.createInterface({ input: child.stdout, crlfDelay: Infinity });
  lines.on("line", (line) => {
    if (Buffer.byteLength(line, "utf8") > MAX_LINE_BYTES) {
      child.kill("SIGTERM");
      return;
    }
    send({ type: "app.line", channelId, line });
  });
  let stderr = "";
  child.stderr.setEncoding("utf8").on("data", (chunk) => {
    stderr = `${stderr}${chunk}`.slice(-4_000);
  });
  child.once("error", (error) => {
    if (channels.delete(channelId)) {
      send({ type: "app.exit", channelId, error: error.message.slice(0, 1_000) });
    }
  });
  child.once("close", (code) => {
    lines.close();
    if (channels.delete(channelId)) {
      send({
        type: "app.exit",
        channelId,
        error: `Codex app-server terminó (${code ?? "signal"}): ${stderr.trim()}`.slice(0, 1_000),
      });
    }
  });
  child.stdin.on("error", () => undefined);
  return { started: true };
}

function stopChannel(channelId) {
  if (!channelId) throw new Error("Canal inválido");
  const child = channels.get(channelId);
  if (!child) return { stopped: true };
  channels.delete(channelId);
  child.stdin.end();
  child.kill("SIGTERM");
  return { stopped: true };
}

function stopAllChannels() {
  for (const child of channels.values()) {
    child.stdin.end();
    child.kill("SIGTERM");
  }
  channels.clear();
}

function startHeartbeat(seconds) {
  clearHeartbeat();
  const intervalMs = Math.max(5, seconds) * 1_000;
  lastGatewayMessageAt = Date.now();
  heartbeat = setInterval(() => {
    const socket = websocket;
    if (!socket) return;
    if (Date.now() - lastGatewayMessageAt > intervalMs * 3) {
      reconnectSocket(socket, "El gateway dejó de responder");
      return;
    }
    send({ type: "heartbeat", at: Date.now() });
  }, intervalMs);
  heartbeat.unref();
}

function clearHeartbeat() {
  if (heartbeat) clearInterval(heartbeat);
  heartbeat = null;
}

function scheduleReconnect(reason) {
  if (stopping || reconnectTimer) return;
  const base = Math.min(30_000, 500 * 2 ** reconnectAttempt);
  const delay = Math.min(30_000, Math.floor(base * (0.75 + Math.random() * 0.5)));
  reconnectAttempt += 1;
  safeLog("warn", `${reason}. Reintentando en ${Math.ceil(delay / 1_000)} s.`);
  reconnectTimer = setTimeout(() => {
    reconnectTimer = null;
    connect();
  }, delay);
}

function clearReconnect() {
  if (reconnectTimer) clearTimeout(reconnectTimer);
  reconnectTimer = null;
}

function reconnectSocket(socket, reason) {
  if (stopping || websocket !== socket) return;
  websocket = null;
  clearHeartbeat();
  stopAllChannels();
  try { socket.close(); } catch {}
  scheduleReconnect(reason);
}

function send(message) {
  const socket = websocket;
  if (socket?.readyState !== WebSocket.OPEN) return;
  try {
    socket.send(JSON.stringify(message));
  } catch {
    reconnectSocket(socket, "No se pudo enviar información al gateway");
  }
}

function connectorUrl(cloudUrl) {
  const url = new URL("/api/connector/ws", cloudUrl);
  url.protocol = url.protocol === "https:" ? "wss:" : "ws:";
  return url.toString();
}

async function loadConfiguration() {
  const argument = process.argv.indexOf("--config");
  const filename = argument >= 0 ? process.argv[argument + 1] : process.env.CWG_CONNECTOR_CONFIG;
  let source = {};
  if (filename) source = JSON.parse(await readFile(filename, "utf8"));
  const cloudUrl = process.env.CWG_CLOUD_URL ?? source.cloudUrl;
  const token = process.env.CWG_VM_TOKEN ?? source.token;
  const project = process.env.CWG_PROJECT_PATH ?? source.projectPath ?? process.cwd();
  const configuredCodex = process.env.CWG_CODEX_BIN ?? source.codexBin;
  if (typeof cloudUrl !== "string" || !/^https:\/\//u.test(cloudUrl)) {
    throw new Error("CWG_CLOUD_URL debe ser una URL HTTPS");
  }
  if (typeof token !== "string" || !/^cwg_vm_[A-Za-z0-9_-]{32,}$/u.test(token)) {
    throw new Error("El token de VM no es válido");
  }
  return {
    cloudUrl,
    token,
    projectPath: String(project),
    codexBin: typeof configuredCodex === "string" ? configuredCodex : null,
  };
}

async function discoverCodex(configured) {
  if (configured) {
    await access(configured, constants.X_OK);
    return await realpath(configured);
  }
  const candidates = [
    ...String(process.env.PATH ?? "").split(path.delimiter).map((directory) => path.join(directory, "codex")),
    path.join(os.homedir(), ".local/bin/codex"),
    path.join(os.homedir(), ".npm-global/bin/codex"),
    path.join(os.homedir(), ".volta/bin/codex"),
    path.join(os.homedir(), ".local/share/mise/shims/codex"),
    "/usr/local/bin/codex",
    "/usr/bin/codex",
  ];
  for (const candidate of [...new Set(candidates)]) {
    try {
      await access(candidate, constants.X_OK);
      return await realpath(candidate);
    } catch {}
  }
  throw new Error("No se encontró Codex. Instálalo e inicia sesión antes de activar el conector.");
}

async function validateProjectPath(value) {
  if (!path.isAbsolute(value) || path.normalize(value) !== value) {
    throw new Error("La ruta del proyecto debe ser absoluta");
  }
  const resolved = await realpath(value);
  const information = await stat(resolved);
  if (!information.isDirectory()) throw new Error("La ruta del proyecto no es un directorio");
  return resolved;
}

function capture(executable, args, cwd, timeoutMs, maxOutputChars = 20_000) {
  return new Promise((resolve, reject) => {
    const child = spawn(executable, args, {
      cwd,
      shell: false,
      stdio: ["ignore", "pipe", "pipe"],
      env: process.env,
    });
    let stdout = "";
    let stderr = "";
    let settled = false;
    const timer = setTimeout(() => {
      child.kill("SIGTERM");
      if (!settled) reject(new Error("La operación local excedió el tiempo permitido"));
      settled = true;
    }, timeoutMs);
    timer.unref();
    child.stdout.setEncoding("utf8").on("data", (chunk) => {
      stdout = `${stdout}${chunk}`.slice(-maxOutputChars);
    });
    child.stderr.setEncoding("utf8").on("data", (chunk) => {
      stderr = `${stderr}${chunk}`.slice(-Math.min(maxOutputChars, 100_000));
    });
    child.once("error", (error) => {
      clearTimeout(timer);
      if (!settled) reject(error);
      settled = true;
    });
    child.once("close", (code) => {
      clearTimeout(timer);
      if (!settled) resolve({ stdout, stderr, code: code ?? 1 });
      settled = true;
    });
  });
}

function safeId(value) {
  return typeof value === "string" && /^[A-Za-z0-9-]{1,100}$/u.test(value) ? value : null;
}

function safeEnvironment(value) {
  if (typeof value !== "string" || !/^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$/u.test(value)) {
    throw new Error("Environment de Cloud inválido");
  }
  return value;
}

function safeTask(value) {
  if (typeof value !== "string" || !/^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$/u.test(value)) {
    throw new Error("Task de Cloud inválido");
  }
  return value;
}

function safeInstruction(value) {
  if (typeof value !== "string") throw new Error("Instrucción de Cloud inválida");
  const instruction = value.trim();
  if (!instruction || instruction.length > 12_000 || instruction.includes("\u0000")) {
    throw new Error("Instrucción de Cloud inválida");
  }
  return instruction;
}

function safeLog(level, message) {
  process.stderr.write(`[connector:${level}] ${String(message).replace(/cwg_vm_[A-Za-z0-9_-]+/gu, "[TOKEN]")}\n`);
}

function shutdown() {
  stopping = true;
  clearHeartbeat();
  clearReconnect();
  stopAllChannels();
  websocket?.close();
  setTimeout(() => process.exit(0), 250).unref();
}
