import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { once } from "node:events";
import { chmodSync, lstatSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";
import { setTimeout } from "node:timers/promises";
import { fileURLToPath } from "node:url";
import { parseJSONL, proveExternalEndpoint, proveNativeCreates, validateStreams } from "./compare.mjs";

const project = "ocref-i-01234567";
const incusProject = "native-accept";
const shim = "f".repeat(64);
const named = `${project}_dbdata`;
const label = "com.docker.compose.";

function fixture() {
  const trace = [];
  const ownership = [];
  const cache = [];
  const add = (kind, field, name, extra = {}, metadata = {}) => {
    const id = kind === "volumes" ? named : createHash("sha256").update(String(trace.length)).digest("hex");
    const labels = { [label + "project"]: project, [label + field]: name };
    trace.push({
      method: "POST", path: `/v1.57/${kind}/create`, status: 201, created: id, body: { Labels: labels, ...extra },
    });
    const incusName = {
      containers: "oc-" + id.slice(0, 12),
      networks: "ocn-" + id.slice(0, 10),
      volumes: "ocv-" + createHash("sha256").update(id).digest("hex").slice(0, 12),
    };
    ownership.push({
      kind, id, labels, name: `${project}_${name}`, project: incusProject,
      verified: true, incus_name: incusName[kind], ...metadata,
    });
  };
  for (let cycle = 0; cycle < 2; cycle++) {
    const anonymous = [String(cycle).repeat(64)];
    cache.push(...anonymous);
    add("networks", "network", "front", { Internal: false }, { internal: false });
    add("networks", "network", "back", { Internal: true }, { internal: true });
    for (const service of ["cache", "db", "migrate", "web", "worker", "worker"]) {
      const mounts = { cache: anonymous.map((name) => ({ name, anonymous: true })), db: [{ name: named, anonymous: false }] };
      add("containers", "service", service, {}, { shim, image: "sha256:fixture", mounts: mounts[service] ?? [] });
    }
  }
  add("volumes", "volume", "dbdata", {}, { anonymous: false });
  for (const service of ["egress-control", "flaky", "tools", "tools"]) {
    add("containers", "service", service, { HostConfig: { AutoRemove: service === "tools" } },
      { shim, image: "sha256:fixture", mounts: [] });
  }
  return {
    trace,
    ownership,
    prove: () => proveNativeCreates(trace, ownership, project, incusProject, shim, { cache, migrate: [] }),
  };
}

test("correlates create responses with all scoped native evidence including auto-remove and image volumes", () => {
  const { ownership, prove } = fixture();
  ownership.reverse();
  const facts = prove();
  assert.deepEqual(facts.networks, { front: 2, back: 2 });
  assert.equal(facts.containers.tools, 2);
  assert.deepEqual(facts.volumes, { dbdata: 1 });
});

test("a 201 whose exact object is absent cannot count as native", () => {
  const { ownership, prove } = fixture();
  ownership.pop();
  assert.throws(prove, /possible nested fallback/);
});

test("rejects foreign Incus scope and observations without verified backing", () => {
  const { ownership, prove } = fixture();
  ownership[0].project = "different-project";
  assert.throws(prove, /another Incus project/);
  ownership[0].project = incusProject;
  ownership[0].verified = false;
  assert.throws(prove, /Incus did not prove/);
});

test("rejects a fallback volume attached under a different exact identity", () => {
  const { ownership, prove } = fixture();
  ownership.find((row) => row.labels[label + "service"] === "cache").mounts[0].name = "d".repeat(64);
  assert.throws(prove, /did not match their Incus container attachments/);
});

test("strict JSONL skips blank rows and rejects malformed observations", () => {
  assert.deepEqual(parseJSONL('{"id":1}\n\n{"id":2}\n'), [{ id: 1 }, { id: 2 }]);
  assert.throws(() => parseJSONL('{"id":1}\n{"id":\n'), SyntaxError);
});

test("rejects an egress fixture in either Compose subnet", () => {
  const networks = [
    { Name: `${project}_front`, Internal: false, IPAM: { Config: [{ Subnet: "172.20.0.0/16" }] } },
    { Name: `${project}_back`, Internal: true, IPAM: { Config: [{ Subnet: "172.21.0.0/24" }] } },
  ];
  proveExternalEndpoint("10.59.21.3", networks, project);
  assert.throws(() => proveExternalEndpoint("172.20.40.2", networks, project), /inside a Compose bridge/);
  assert.throws(() => proveExternalEndpoint("172.21.0.200", networks, project), /inside a Compose bridge/);
});

test("dry run prints two private lanes without touching a socket or executing Docker", () => {
  const scratch = mkdtempSync(join(tmpdir(), "compose-dry-"));
  try {
    const script = fileURLToPath(new URL("differential.sh", import.meta.url));
    const output = join(scratch, "absent-output");
    const listener = join(scratch, "absent-listener");
    const env = {
      ...process.env,
      OPSMARU_DOCKER_ACCEPTANCE: "isolated",
      OPSMARU_COMPOSE_DIFFERENTIAL: "isolated",
      OPSMARU_COMPOSE_NONCE: "01234567",
      OPSMARU_LISTENER_DIR: listener,
      OPSMARU_COMPOSE_OUT: output,
      OPSMARU_DOCKER_CLI: join(scratch, "must-not-execute"),
      OPSMARU_DOCKER_PLUGIN_DIR: join(scratch, "absent-plugins"),
    };
    const run = (replace = {}) => spawnSync("/bin/sh", [script, "--dry-run"], {
      encoding: "utf8", env: { ...env, ...replace },
    });
    const result = run();
    assert.equal(result.status, 0, result.stderr);
    assert.ok(result.stdout.includes(`nested ocref-n-01234567 ${listener}/nested.sock ${output}/nested\n`));
    assert.ok(result.stdout.includes(`native ocref-i-01234567 ${listener}/native.sock ${output}/native\n`));
    assert.throws(() => lstatSync(output), { code: "ENOENT" });
    assert.throws(() => lstatSync(listener), { code: "ENOENT" });
    assert.equal(run({ OPSMARU_COMPOSE_NONCE: "../outside" }).status, 2);
    assert.equal(run({ OPSMARU_DOCKER_ACCEPTANCE: "unapproved" }).status, 2);
  } finally {
    rmSync(scratch, { recursive: true, force: true });
  }
});

test("live command preflight recognizes separate owner-private sockets", async () => {
  const scratch = mkdtempSync(join("/tmp", "compose-preflight-"));
  const sockets = [];
  try {
    for (const lane of ["nested", "native"]) {
      const path = join(scratch, `${lane}.sock`);
      const socket = createServer();
      sockets.push(socket);
      socket.listen(path);
      await once(socket, "listening");
      chmodSync(path, 0o600);
    }
    const manifest = join(scratch, "compose-differential.json");
    writeFileSync(manifest, JSON.stringify({ version: 1, nested_project: "macus-docker-spike",
      native_project: incusProject, shim, compose_projects: { nested: "ocref-n-01234567", native: project } }));
    const cli = fileURLToPath(new URL("compare.mjs", import.meta.url));
    const run = (native = project) => spawnSync(process.execPath,
      [cli, "preflight", scratch, "ocref-n-01234567", native], { encoding: "utf8" });
    const result = run();
    assert.equal(result.status, 0, result.stderr);
    assert.match(run("ocref-i-another1").stderr, /listener and runner Compose projects differ/);
    chmodSync(join(scratch, "native.sock"), 0o644);
    assert.match(run().stderr, /expected an owner-private fixture/);
  } finally {
    for (const socket of sockets) socket.close();
    rmSync(scratch, { recursive: true, force: true });
  }
});

test("overlapping start is excluded from replay even when its event reaches the subscriber", {
  timeout: 5_000,
}, async () => {
  const scratch = mkdtempSync(join("/tmp", "compose-record-"));
  const upstream = join(scratch, "fixture.sock");
  const downstream = join(scratch, "record.sock");
  const output = join(scratch, "records.jsonl");
  const id = "1".repeat(64);
  const startReached = Promise.withResolvers();
  const fixture = createServer((socket) => {
    socket.once("data", (request) => {
      if (request.toString().includes("/start ")) {
        startReached.resolve(socket);
        return;
      }
      if (request.toString().startsWith("POST ")) {
        const body = JSON.stringify({ Id: id, Warnings: ["should not be recorded"] });
        return socket.end(`HTTP/1.1 201 Created\r\nContent-Length: ${body.length}\r\n\r\n${body}`);
      }
      startReached.promise.then((startSocket) => {
        startSocket.end("HTTP/1.1 204 No Content\r\n\r\n");
        const body = JSON.stringify({ Action: "start", Actor: { ID: id, Attributes: { private: "fixture" } } }) + "\n";
        socket.end(`HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n${body.length.toString(16)}\r\n${body}\r\n`);
      });
    });
  });
  let recorder;
  try {
    fixture.listen(upstream);
    await once(fixture, "listening");
    recorder = spawn(process.execPath, [fileURLToPath(new URL("record.mjs", import.meta.url))], {
      env: { ...process.env, OPSMARU_DOCKER_ACCEPTANCE: "isolated", OPSMARU_COMPOSE_DIFFERENTIAL: "isolated",
        OPSMARU_RECORD_SOCKET: downstream, OPSMARU_RECORD_UPSTREAM: upstream, OPSMARU_RECORD_OUT: output },
      stdio: ["ignore", "pipe", "inherit"],
    });
    await once(recorder.stdout, "data");
    const request = (line) => {
      const socket = connect(downstream);
      socket.resume();
      socket.write(`${line} HTTP/1.1\r\nHost: fixture\r\nContent-Length: 0\r\n\r\n`);
      return once(socket, "close");
    };
    await request("POST /v1.57/containers/create");
    const startResponse = request(`POST /v1.57/containers/${id}/start`);
    await startReached.promise;
    await Promise.all([startResponse, request("GET /v1.57/events")]);
    let raw, records;
    for (let attempts = 0; attempts < 100; attempts++) {
      raw = readFileSync(output, "utf8");
      records = parseJSONL(raw);
      if (records.length >= 3) break;
      await setTimeout(5);
    }
    assert.equal(records.length, 3);
    const create = records.find((row) => row.path.endsWith("/create"));
    const start = records.find((row) => row.path.endsWith("/start"));
    const events = records.find((row) => row.path.endsWith("/events"));
    assert.equal(create.created, id);
    assert.deepEqual(events.eventStarts, [id]);
    assert.ok(events.order > create.order);
    assert.ok(start.order < events.order && events.order < start.responseOrder);
    assert.equal(events.note, "response unfinished at close");
    assert.doesNotMatch(raw, /should not be recorded|Attributes/);

    const earlier = [
      { method: "DELETE", path: "/networks/" + "a".repeat(64), status: 204, order: -5, responseOrder: -4 },
      { method: "DELETE", path: "/networks/" + "b".repeat(64), status: 204, order: -3, responseOrder: -2 },
      { method: "GET", path: "/info", status: 200 },
      { method: "POST", path: "/containers/" + id + "/attach", status: 101, raw: { down: 7 } },
      { method: "POST", path: "/containers/" + id + "/attach", status: 101, raw: { down: 8 } },
      { ...create, body: { Labels: { [label + "project"]: project, [label + "oneoff"]: "False" } } },
    ];
    events.query = { since: "1", filters: { label: [label + "project=" + project] } };
    assert.throws(() => validateStreams([...earlier, start, events], project), /completed before subscription/);
    const completed = { ...start, order: create.responseOrder, responseOrder: start.order };
    validateStreams([...earlier, completed, events], project);
  } finally {
    if (recorder) {
      const closed = once(recorder, "close");
      recorder.kill("SIGTERM");
      await closed;
    }
    fixture.close();
    rmSync(scratch, { recursive: true, force: true });
  }
});
