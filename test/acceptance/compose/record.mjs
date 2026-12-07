// Recording proxy for add-native-compose task 1.2: what Compose sends.
//
// It listens on one Unix socket and relays every byte, unchanged, to another
// (the library's host listener), and writes one JSON line per HTTP exchange:
// method, path, query, the headers that shape the exchange, the decoded JSON
// request body, its key shape, and the response status and content type.
// The response status is kept from the moment its head arrives, so a stream
// that is still open when the connection closes (`/events`, logs with
// `follow`) is recorded with its status and marked unfinished. After a 101
// response (attach, exec start), both directions are relayed raw and only
// their byte counts are recorded.
//
// Run it only in front of an isolated listener with disposable fixtures:
//
//   OPSMARU_DOCKER_ACCEPTANCE=isolated \
//   OPSMARU_RECORD_SOCKET=/absolute/record.sock \
//   OPSMARU_RECORD_UPSTREAM=/absolute/nested.sock \
//   OPSMARU_RECORD_OUT=/absolute/requests.jsonl \
//   mise exec -- node test/acceptance/compose/record.mjs
//
// Bodies are written as sent, so keep the output with the run's other
// ignored acceptance state.

import assert from "node:assert/strict";
import { appendFileSync, chmodSync, rmSync } from "node:fs";
import { connect, createServer } from "node:net";
import { isAbsolute } from "node:path";

const environment = process.env;
if (environment.OPSMARU_DOCKER_ACCEPTANCE !== "isolated") {
  throw new Error("Opt in with OPSMARU_DOCKER_ACCEPTANCE=isolated for disposable fixtures");
}

const listenPath = absolute("OPSMARU_RECORD_SOCKET");
const upstreamPath = absolute("OPSMARU_RECORD_UPSTREAM");
const outPath = absolute("OPSMARU_RECORD_OUT");
assert.notEqual(listenPath, upstreamPath);

const headerNames = ["upgrade", "connection", "content-type", "transfer-encoding"];
const bodyLimit = 4 * 1024 * 1024;
const differential = environment.OPSMARU_COMPOSE_DIFFERENTIAL === "isolated";
let connections = 0;
let exchangeOrder = 0;

rmSync(listenPath, { force: true });
// Half-open on both sides: the CLI half-closes an exec or attach without
// stdin as soon as the stream is hijacked, and the output that follows must
// still reach it. Node would otherwise end the other direction at that FIN.
const server = createServer({ allowHalfOpen: true }, (client) => {
  const id = ++connections;
  const upstream = connect({ path: upstreamPath, allowHalfOpen: true });
  const pending = [];
  let sequence = 0;
  let raw = false;
  const rawBytes = { up: 0, down: 0 };
  let upgraded = null;

  const requests = parser("request", (message) => {
    const record = request(id, ++sequence, message);
    pending.push(record);
  });

  // The head answers the oldest pending request; the message ends it.
  const responses = parser("response", {
    head(message) {
      const record = pending[0];
      if (!record) return;
      record.status = message.status;
      record.response = pick(message.headers, ["content-type", "upgrade", "transfer-encoding"]);
    },
    message(message) {
      const record = pending.shift();
      if (!record) return;
      if (differential) record.responseOrder = ++exchangeOrder;
      if (message.status === 101) {
        raw = true;
        upgraded = record;
        return "raw";
      }
      if (differential) {
        const resource = record.path.match(/^\/(?:v\d+\.\d+\/)?(containers|networks|volumes)\/create$/)?.[1];
        if (record.method === "POST" && message.status === 201 && resource) {
          const field = resource === "volumes" ? "Name" : "Id";
          const id = parseJSON(message.body.toString())?.[field];
          if (typeof id === "string" && id.length <= 255) record.created = id;
        }
        if (record.method === "GET" && message.status === 200 && /^\/(?:v\d+\.\d+\/)?info$/.test(record.path)) {
          const clock = parseJSON(message.body.toString())?.SystemTime;
          if (typeof clock === "string" && clock.length <= 40) record.daemonTime = clock;
        }
        recordStarts(record, message.body);
      }
      write(record);
    },
  }, () => pending[0]?.method);

  client.on("data", (bytes) => {
    if (raw) rawBytes.up += bytes.length;
    else requests.push(bytes);
    upstream.write(bytes);
  });
  upstream.on("data", (bytes) => {
    if (raw) rawBytes.down += bytes.length;
    else if (responses.push(bytes) === "raw") rawBytes.down += responses.rest();
    client.write(bytes);
  });

  const finish = () => {
    if (upgraded) write({ ...upgraded, raw: rawBytes });
    for (const [index, record] of pending.entries()) {
      if (differential && index === 0) recordStarts(record, responses.body());
      if (record.status === undefined) write({ ...record, status: null, note: "no response before close" });
      else write({ ...record, note: "response unfinished at close" });
    }
    pending.length = 0;
    upgraded = null;
  };

  client.on("end", () => upstream.end());
  upstream.on("end", () => {
    // A response without a length or chunking ends with the connection.
    if (!raw) responses.end();
    client.end();
  });
  client.on("close", () => { finish(); upstream.destroy(); });
  upstream.on("close", () => client.destroy());
  client.on("error", () => upstream.destroy());
  upstream.on("error", () => client.destroy());
});

server.listen(listenPath, () => {
  chmodSync(listenPath, 0o600);
  console.log(`recording ${listenPath} -> ${upstreamPath}`);
});

for (const signal of ["SIGINT", "SIGTERM"]) {
  process.on(signal, () => server.close(() => process.exit(0)));
}

function request(connection, sequence, message) {
  const url = new URL(message.target, "http://docker");
  const query = {};
  for (const [key, value] of url.searchParams) {
    query[key] = key === "filters" ? parseJSON(value) : value;
  }

  const record = {
    at: new Date().toISOString(),
    connection,
    sequence,
    method: message.method,
    path: url.pathname,
    query,
    headers: pick(message.headers, headerNames),
  };
  if (differential) record.order = ++exchangeOrder;

  if (message.body.length > 0) {
    const text = message.body.toString();
    const body = parseJSON(text);
    if (body === undefined) record.bodyBytes = message.body.length;
    else {
      record.body = body;
      record.shape = shape(body);
    }
  }

  return record;
}

function write(record) {
  appendFileSync(outPath, JSON.stringify(record) + "\n", { mode: 0o600 });
}

// Preserve only complete start-event IDs in the bounded response prefix.
// No event attributes or body bytes leave the recorder.
function recordStarts(record, body) {
  if (record.method !== "GET" || record.status !== 200 || !/^\/(?:v\d+\.\d+\/)?events$/.test(record.path)) return;
  record.eventStarts = [];
  const lines = body.toString().split("\n");
  lines.pop();
  for (const line of lines) {
    const event = parseJSON(line);
    const id = event?.Actor?.ID;
    if (event?.Action === "start" && /^[0-9a-f]{64}$/.test(id)) record.eventStarts.push(id);
  }
}

// An incremental HTTP/1.1 parser for one direction of a connection. It finds
// message boundaries by Content-Length, chunked encoding or, for responses,
// the end of the connection (end()), and keeps at most bodyLimit bytes of a
// body. A callback is a function called with each message, or an object
// with `head` (called once the head is parsed) and `message`.
function parser(kind, callbacks, requestMethod = () => null) {
  const onHead = typeof callbacks === "function" ? () => {} : callbacks.head;
  const onMessage = typeof callbacks === "function" ? callbacks : callbacks.message;
  let buffer = Buffer.alloc(0);
  let state = { phase: "head" };
  let mode = "http";
  let leftover = 0;

  const emit = (message) => {
    if (onMessage(message) === "raw") {
      mode = "raw";
      leftover = buffer.length;
      buffer = Buffer.alloc(0);
    }
  };

  const step = () => {
    while (mode === "http") {
      if (state.phase === "head") {
        const end = buffer.indexOf("\r\n\r\n");
        if (end < 0) return;
        const lines = buffer.subarray(0, end).toString("latin1").split("\r\n");
        buffer = buffer.subarray(end + 4);
        const message = { headers: {}, body: Buffer.alloc(0) };
        const first = lines.shift().split(" ");
        if (kind === "request") [message.method, message.target] = first;
        else message.status = Number(first[1]);
        for (const line of lines) {
          const colon = line.indexOf(":");
          if (colon > 0) message.headers[line.slice(0, colon).trim().toLowerCase()] = line.slice(colon + 1).trim();
        }
        onHead(message);
        const length = message.headers["content-length"];
        const chunked = /chunked/i.test(message.headers["transfer-encoding"] || "");
        const bodiless = kind === "response" &&
          (requestMethod() === "HEAD" || message.status === 101 || message.status === 204 || message.status === 304);
        if (bodiless) emit(message);
        else if (chunked) state = { phase: "chunked", message, size: null };
        else if (length !== undefined) state = { phase: "length", message, remaining: Number(length) };
        else if (kind === "response") state = { phase: "close", message };
        else emit(message);
        if (state.phase === "head") continue;
      }

      if (state.phase === "length") {
        const take = Math.min(state.remaining, buffer.length);
        keep(state.message, buffer.subarray(0, take));
        buffer = buffer.subarray(take);
        state.remaining -= take;
        if (state.remaining > 0) return;
        const { message } = state;
        state = { phase: "head" };
        emit(message);
        continue;
      }

      if (state.phase === "chunked") {
        if (state.size === null) {
          const end = buffer.indexOf("\r\n");
          if (end < 0) return;
          state.size = parseInt(buffer.subarray(0, end).toString("latin1"), 16);
          buffer = buffer.subarray(end + 2);
        }
        if (state.size === 0) {
          const end = buffer.indexOf("\r\n");
          if (end < 0) return;
          buffer = buffer.subarray(end + 2);
          const { message } = state;
          state = { phase: "head" };
          emit(message);
          continue;
        }
        if (buffer.length < state.size + 2) return;
        keep(state.message, buffer.subarray(0, state.size));
        buffer = buffer.subarray(state.size + 2);
        state.size = null;
        continue;
      }

      if (state.phase === "close") {
        keep(state.message, buffer);
        buffer = Buffer.alloc(0);
        return;
      }
    }
  };

  return {
    push(bytes) {
      buffer = Buffer.concat([buffer, bytes]);
      step();
      return mode === "raw" ? "raw" : null;
    },
    rest() {
      const bytes = leftover;
      leftover = 0;
      return bytes;
    },
    body() {
      return state.message?.body ?? Buffer.alloc(0);
    },
    end() {
      if (mode !== "http" || state.phase !== "close") return;
      const { message } = state;
      state = { phase: "head" };
      emit(message);
    },
  };
}

function keep(message, bytes) {
  if (message.body.length < bodyLimit) {
    message.body = Buffer.concat([message.body, bytes.subarray(0, bodyLimit - message.body.length)]);
  }
}

function shape(value) {
  if (Array.isArray(value)) return value.length === 0 ? [] : [shape(value[0])];
  if (value === null) return "null";
  if (typeof value === "object") {
    return Object.fromEntries(Object.keys(value).sort().map((key) => [key, shape(value[key])]));
  }
  return typeof value;
}

function pick(headers, names) {
  return Object.fromEntries(names.filter((name) => headers[name] !== undefined).map((name) => [name, headers[name]]));
}

function parseJSON(text) {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

function absolute(key) {
  const path = environment[key] || "";
  assert(isAbsolute(path), `${key} must be an explicit absolute path`);
  return path;
}
