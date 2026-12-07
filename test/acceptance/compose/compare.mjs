import assert from "node:assert/strict";
import { lstatSync, readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isIPv4 } from "node:net";

const fullID = /^[0-9a-f]{64}$/;
const label = "com.docker.compose.";
const lineOf = (text, expected) => text.trim().split(/\r?\n/).includes(expected);
const services = {
  cache: 2, db: 2, "egress-control": 1, flaky: 1, migrate: 2, tools: 2, web: 2, worker: 4,
};

const steps = [
  "engine-version", "fresh-project", "pull", "up-wait", "ps", "port-web",
  "port-worker-1", "port-worker-2", "port-worker-udp", "dns-worker", "dns-web",
  "replay-clock", "egress-control", "replay-since", "internal-egress", "http-web", "mounts-web", "mounts-db",
  "logs", "named-volume-seed", "exec-stdin", "run-oneoff", "run-tty", "oneoff-cleanup", "restart", "pause", "unpause",
  "stop", "start", "kill", "flaky-up", "flaky-settle", "flaky-inspect",
  "image-volumes-first", "down", "up-attached", "named-volume-persisted", "image-volumes-second",
  "down-volumes", "cache-volume-lifecycle", "migrate-volume-lifecycle", "leftovers",
];

export function parseJSONL(bytes) {
  return bytes.trim().split(/\r?\n/).filter(Boolean).map((line) => JSON.parse(line));
}

export function parseSteps(bytes) {
  const rows = bytes.trim().split(/\r?\n/).map((line) => line.split("\t"));
  assert.deepEqual(rows.map(([step]) => step), steps, "missing, repeated or reordered workflow steps");
  for (const [step, status, extra] of rows) {
    assert.equal(extra, undefined, `invalid status row for ${step}`);
    assert.ok(status === "0" || (step === "up-attached" && status === "130"), `${step}: exit ${status}`);
  }
  return Object.fromEntries(rows.map(([step], index) => [step, `${String(index + 1).padStart(2, "0")}-${step}.log`]));
}

function pathOf(record) {
  return record.path.replace(/^\/v\d+\.\d+(?=\/)/, "");
}

function summarizeCreates(trace, project) {
  const creates = [];
  const found = { containers: {}, networks: {}, volumes: {} };
  const ids = new Set();
  for (const record of trace) {
    const kind = pathOf(record).match(/^\/(containers|networks|volumes)\/create$/)?.[1];
    if (record.method !== "POST" || !kind) continue;
    assert.equal(record.status, 201, `${kind} create did not complete`);
    const body = record.body;
    assert.equal(body?.Labels?.[label + "project"], project, `${kind} create outside fixture`);
    const id = record.created;
    const field = { containers: "service", networks: "network", volumes: "volume" }[kind];
    const name = body.Labels[label + field];
    const valid = { containers: Object.keys(services), networks: ["back", "front"], volumes: ["dbdata"] };
    assert.ok(valid[kind].includes(name), `unexpected Compose ${kind} ${field}`);
    assert.ok(kind === "volumes" ? id === `${project}_${name}` : fullID.test(id), `missing exact ${kind} ID`);
    const key = `${kind}:${id}`;
    assert.ok(!ids.has(key), `repeated ${kind} create ID ${id}`);
    ids.add(key);
    found[kind][name] = (found[kind][name] ?? 0) + 1;
    if (kind === "containers" && name === "tools") {
      assert.equal(body.HostConfig?.AutoRemove, true, "one-off was not created with AutoRemove");
    }
    creates.push({ kind, id, key, field, name, body });
  }
  assert.deepEqual(found, {
    containers: services, networks: { back: 2, front: 2 }, volumes: { dbdata: 1 },
  });
  return { creates, found };
}

export function proveNativeCreates(trace, ownership, project, incusProject, shim, imageVolumes) {
  const { creates, found } = summarizeCreates(trace, project);
  assert.match(shim, fullID, "unmeasured shim identity in manifest");
  const evidence = new Map();
  for (const row of ownership) {
    const key = `${row.kind}:${row.id}`;
    assert.equal(row.verified, true, `Incus did not prove ${key}`);
    assert.equal(row.project, incusProject, `${key} observed in another Incus project`);
    assert.equal(row.labels?.[label + "project"], project, `${key} is outside the native Compose project`);
    assert.ok(!evidence.has(key), `duplicate Incus observation for ${key}`);
    evidence.set(key, row);
  }
  const attachedAnonymous = { cache: [], migrate: [] };
  for (const { kind, id, key, field, name, body } of creates) {
    const row = evidence.get(key);
    assert.ok(row, `missing exact Incus ownership for ${key}; possible nested fallback`);
    evidence.delete(key);
    assert.equal(row.labels[label + field], name, `Compose identity differs for ${key}`);
    if (kind === "networks") {
      assert.equal(row.incus_name, "ocn-" + id.slice(0, 10));
      assert.equal(row.name, `${project}_${name}`);
      assert.equal(row.internal, body.Internal === true);
    } else if (kind === "volumes") {
      assert.equal(row.name, id);
      assert.equal(row.anonymous, false);
      assert.equal(row.incus_name, "ocv-" + createHash("sha256").update(id).digest("hex").slice(0, 12));
    } else {
      assert.equal(row.incus_name, "oc-" + id.slice(0, 12));
      assert.equal(row.shim, shim);
      assert.ok(row.image, "missing authoritative OCI image identity");
      if (Object.hasOwn(attachedAnonymous, name)) {
        attachedAnonymous[name].push(...row.mounts.filter((mount) => mount.anonymous).map((mount) => mount.name));
      } else if (name === "db") {
        assert.ok(row.mounts.some((mount) => !mount.anonymous && mount.name === `${project}_dbdata`),
          "Postgres did not attach the owned named volume");
      }
    }
  }
  assert.equal(evidence.size, 0, "unexpected native creates outside the recorded workflow");
  for (const service of Object.keys(attachedAnonymous)) {
    assert.deepEqual(attachedAnonymous[service].sort(), imageVolumes[service].toSorted(),
      `${service} volume identities did not match their Incus container attachments`);
  }
  return found;
}

function parsedPs(bytes) {
  const ps = bytes.trim().startsWith("[") ? JSON.parse(bytes) : parseJSONL(bytes);
  const rows = ps.map(({ Service, State, Health, ExitCode }) => [Service, State, Health ?? "", ExitCode])
    .sort((a, b) => a[0].localeCompare(b[0]));
  assert.deepEqual(rows, [
    ["cache", "running", "", 0], ["db", "running", "healthy", 0], ["migrate", "exited", "", 0],
    ["web", "running", "healthy", 0], ["worker", "running", "", 0], ["worker", "running", "", 0],
  ], "service replicas, health or exit status differed");
  return rows;
}

function port(text, fixed) {
  const address = text.trim().match(/^(?:0\.0\.0\.0|\[::\]):([0-9]{1,5})$/);
  assert.ok(address, `missing or changed port binding ${text.trim()}`);
  const value = Number(address[1]);
  assert.ok(fixed ? value === fixed : value > 0 && value <= 65_535, "invalid published port value");
  return value;
}

function ipv4name(text, name, ip) {
  assert.ok(text.split(/\r?\n/).some((line) => {
    const [address, ...names] = line.trim().split(/\s+/);
    return /^(?:\d{1,3}\.){3}\d{1,3}$/.test(address) && names.includes(name) && (!ip || address === ip);
  }), `missing IPv4 answer for ${name}`);
}

function mount(text, path, sizeKiB) {
  const rows = text.split(/\r?\n/).map((line) => line.split(/\s+/));
  const matches = ([, target]) => target === path;
  // Archived v6.18.65 captures enumerate mounts by ascending unique mount
  // ID. The inherited shm mount was created before the shim overmounted it.
  const row = path === "/dev/shm" ? rows.findLast(matches) : rows.find(matches);
  assert.ok(row, `missing mount ${path}`);
  if (sizeKiB) {
    assert.equal(row[2], "tmpfs");
    const size = row[3].match(/(?:^|,)size=(\d+)([km]?)(?:,|$)/);
    assert.ok(size, `missing tmpfs size for ${path}`);
    const [, value, unit] = size;
    assert.equal(Number(value) * ({ k: 1, m: 1024, "": 1 / 1024 }[unit]), sizeKiB);
  }
}

function completedBefore(record, order) {
  return Number.isSafeInteger(record.order) && Number.isSafeInteger(record.responseOrder) &&
    record.responseOrder > record.order && record.responseOrder < order;
}

function selected(filters, field, value) {
  const entries = filters?.[field];
  return Array.isArray(entries) ? entries.length === 1 && entries[0] === value :
    entries?.[value] === true && Object.keys(entries).length === 1;
}

function successfulStarts(trace, id) {
  return trace.filter((record) => record.method === "POST" && record.status === 204 &&
    pathOf(record) === `/containers/${id}/start`);
}

export function daemonSince(clock) {
  const match = clock.match(/^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?(Z|[+-]\d{2}:\d{2})$/);
  assert.ok(match, "daemon clock is not an RFC3339 timestamp");
  const [, whole, fraction = "", offset] = match;
  const seconds = Date.parse(whole + offset) / 1000;
  assert.ok(Number.isSafeInteger(seconds) && seconds > 0, "invalid daemon clock");
  return `${seconds}.${fraction.padEnd(9, "0")}`;
}

export function validateReplay(trace, project, clock, id) {
  assert.match(id, fullID, "replay requires an exact owned workload ID");
  const subscriptions = trace.filter((row) => row.method === "GET" && row.status === 200 &&
    pathOf(row) === "/events" && selected(row.query?.filters, "container", id));
  assert.equal(subscriptions.length, 1, "expected one explicit scoped since subscription");
  const [event] = subscriptions;
  const filters = event.query.filters;
  assert.ok(selected(filters, "type", "container") && selected(filters, "event", "start") &&
    selected(filters, "label", `${label}project=${project}`), "wrong explicit replay filters");
  assert.equal(event.query.since, daemonSince(clock), "replay used a clock other than the recorded daemon time");
  assert.ok(!event.query.until && Number.isSafeInteger(event.order), "invalid bounded replay request");

  const create = trace.find((row) => row.method === "POST" && row.status === 201 &&
    pathOf(row) === "/containers/create" && row.created === id &&
    row.body?.Labels?.[label + "project"] === project &&
    row.body.Labels[label + "service"] === "egress-control");
  assert.ok(create, "replay target was not created as the owned control");
  const [start] = successfulStarts(trace, id);
  assert.ok(start && completedBefore(create, start.order) && completedBefore(start, event.order),
    "target start did not complete before the replay request");
  assert.ok(trace.some((row) => row.method === "GET" && row.status === 200 && pathOf(row) === "/info" &&
    row.daemonTime === clock && completedBefore(row, start.order)),
  "replay did not use a witnessed pre-start daemon clock");
  assert.ok(event.eventStarts?.length > 0 && event.eventStarts.every((seen) => seen === id),
    "replay did not return the completed start of the exact scoped workload");
}

export function validateDbShm(text) {
  const probes = text.split(/\r?\n/).filter((line) => line.startsWith("shm-statfs"));
  if (probes.length === 0) {
    mount(text, "/dev/shm", 128 * 1024);
    return;
  }

  mount(text, "/dev/shm");
  assert.equal(probes.length, 1, "expected one active /dev/shm filesystem measurement");
  const fields = probes[0].match(/^shm-statfs ([0-9a-f]+) ([0-9]+) ([0-9]+)$/);
  assert.ok(fields, "invalid active /dev/shm filesystem measurement");
  const [, magic, blockSize, blocks] = fields;
  assert.equal(BigInt(`0x${magic}`), 0x01021994n, "active /dev/shm is not tmpfs");
  assert.equal(BigInt(blockSize) * BigInt(blocks), 128n * 1024n * 1024n, "active /dev/shm size differs");
}

export function validateStreams(trace, project) {
  const event = trace.find((record) => pathOf(record) === "/events" && record.status === 200 &&
    !record.query?.filters?.container);
  assert.ok(event?.query?.since && Number.isSafeInteger(event.order), "attached up did not request events");
  const filters = event.query.filters?.label;
  const filter = `${label}project=${project}`;
  assert.ok(Array.isArray(filters) ? filters.includes(filter) : filters?.[filter] === true,
    "attached up events were not project-scoped");
  const candidates = trace.filter((record) => record.method === "POST" && record.status === 201 &&
    pathOf(record) === "/containers/create" &&
    record.body?.Labels?.[label + "project"] === project &&
    record.body.Labels[label + "oneoff"] === "False");
  const removed = trace.filter((record) => record.method === "DELETE" && record.status === 204 &&
    completedBefore(record, event.order) && /^\/networks\/[0-9a-f]{64}$/.test(pathOf(record)));
  assert.equal(removed.length, 2, "first down did not remove both networks before the attached up");
  const generation = Math.max(...removed.map((record) => record.responseOrder));
  assert.ok(trace.some((record) => pathOf(record) === "/info" && record.status === 200 &&
    record.order > generation && completedBefore(record, event.order)), "no daemon clock read for attached up");
  const created = new Set(candidates.filter((record) => record.order > generation).map((record) => record.created));
  assert.ok(event.eventStarts?.some((id) => created.has(id) && successfulStarts(trace, id).length > 0),
    "attached up did not deliver a start from its own workloads");
  const output = new Set(trace.filter((record) => record.order > generation &&
    record.status === 101 && record.raw?.down > 0)
    .map((record) => pathOf(record).match(/^\/containers\/([0-9a-f]{64})\/attach$/)?.[1])
    .filter((id) => created.has(id)));
  assert.ok(output.size >= 2, "missing attach output from the attached workloads");
}

function validateLane(directory, project) {
  const logs = parseSteps(readFileSync(join(directory, "steps.tsv"), "utf8"));
  const read = (step) => readFileSync(join(directory, logs[step]), "utf8");
  const trace = parseJSONL(readFileSync(join(directory, "requests.jsonl"), "utf8"));
  assert.ok(trace.every(({ path }) => !/^\/v\d+\.\d+\//.test(path) || path.startsWith("/v1.57/")),
    "workflow used an unexpected Docker API version");
  const ps = parsedPs(read("ps"));
  port(read("port-web"), 18_080);
  const workerOne = port(read("port-worker-1"));
  const workerTwo = port(read("port-worker-2"));
  assert.notEqual(workerOne, workerTwo, "worker TCP allocations collide");
  assert.ok(![workerOne, workerTwo].includes(18_080), "worker TCP overlaps the fixed port");
  port(read("port-worker-udp"));

  for (const name of ["db", "cache", "www", "web", "worker"]) ipv4name(read("dns-worker"), name);
  ipv4name(read("dns-web"), "db");
  ipv4name(read("dns-web"), "upstream.reference.test", "192.0.2.10");
  ipv4name(read("dns-web"), "host.docker.internal");
  assert.match(read("http-web").trim(), /^[a-zA-Z0-9_.-]+$/, "service response did not contain a hostname");
  mount(read("mounts-web"), "/run/cache", 8 * 1024);
  validateDbShm(read("mounts-db"));
  mount(read("mounts-db"), "/var/lib/postgresql/data");
  assert.ok(lineOf(read("internal-egress"), "ordinary control reached external fixture"));
  assert.ok(lineOf(read("internal-egress"), "internal sentinel blocked"));
  assert.match(read("logs"), /\bmigrated\b/);
  assert.ok(lineOf(read("exec-stdin"), "from stdin"));
  assert.equal(read("named-volume-persisted").trim(), "1", "named volume lost its SQL row across down/up");
  assert.ok(lineOf(read("run-oneoff"), "one-off"));
  assert.match(read("run-tty"), /\btty-42\b/);
  assert.equal(read("flaky-inspect").trim(), "exited 3 2");
  assert.equal(read("leftovers").trim(), "");
  const imageVolumes = {};
  for (const service of ["cache", "migrate"]) {
    const names = ["first", "second"].flatMap((phase) => {
      const snapshot = JSON.parse(readFileSync(join(directory, `${service}-${phase}.json`), "utf8"));
      if (snapshot === null && service === "migrate") return [];
      assert.match(snapshot.Name, fullID, `invalid ${service} ${phase} volume ID`);
      assert.equal(snapshot.Driver, "local");
      return [snapshot.Name];
    });
    if (names.length > 0) {
      assert.equal(names.length, 2);
      assert.notEqual(...names);
      assert.ok(lineOf(read(`${service}-volume-lifecycle`),
        `${service}: ordinary down retained first volume; down -v removed second volume`));
    }
    imageVolumes[service] = names;
  }
  const names = Object.values(imageVolumes).flat();
  assert.equal(new Set(names).size, names.length, "anonymous volumes shared across separate workloads");
  validateReplay(trace, project, read("replay-clock").trim(), read("replay-since").trim());
  validateStreams(trace, project);
  return { trace, ps, imageVolumes };
}

function ipv4Number(ip) {
  return ip.split(".").reduce((number, part) => number * 256 + Number(part), 0);
}

export function proveExternalEndpoint(host, networks, project) {
  assert.ok(isIPv4(host), "egress fixture requires a literal IPv4 address");
  assert.deepEqual(networks.map(({ Name, Internal }) => [Name, Internal]).sort(), [
    [`${project}_back`, true], [`${project}_front`, false],
  ], "expected the fixture's ordinary and internal networks");
  for (const network of networks) {
    const subnets = network.IPAM.Config.map(({ Subnet }) => (Subnet || "").split("/"))
      .filter(([ip]) => isIPv4(ip));
    assert.ok(subnets.length > 0, `missing IPv4 subnet for ${network.Name}`);
    for (const [ip, length] of subnets) {
      assert.ok(/^\d{1,2}$/.test(length) && Number(length) <= 32, "invalid IPv4 prefix");
      const block = 2 ** (32 - Number(length));
      assert.notEqual(Math.floor(ipv4Number(host) / block), Math.floor(ipv4Number(ip) / block),
        "egress fixture is inside a Compose bridge subnet");
    }
  }
}

function privateFixture(path, predicate, mode) {
  const stat = lstatSync(path);
  assert.ok(predicate(stat) && stat.uid === process.getuid() && (stat.mode & 0o777) === mode,
    `expected an owner-private fixture at ${path}`);
  return stat;
}

function readManifest(path) {
  const stat = lstatSync(path);
  assert.ok(stat.isFile() && stat.uid === process.getuid(), "invalid listener manifest");
  const fixture = JSON.parse(readFileSync(path, "utf8"));
  const allowed = ["macus-docker-spike", "native-accept"];
  assert.equal(fixture.version, 1);
  assert.deepEqual([fixture.native_project, fixture.nested_project].sort(), allowed);
  assert.match(fixture.shim, fullID);
  const nonce = fixture.compose_projects?.native?.match(/^ocref-i-([a-z0-9]{8,24})$/)?.[1];
  assert.ok(nonce && fixture.compose_projects.nested === `ocref-n-${nonce}`, "invalid fixture Compose projects");
  return fixture;
}

function preflight(directory, nestedProject, nativeProject) {
  privateFixture(directory, (stat) => stat.isDirectory(), 0o700);
  const nested = privateFixture(join(directory, "nested.sock"), (stat) => stat.isSocket(), 0o600);
  const native = privateFixture(join(directory, "native.sock"), (stat) => stat.isSocket(), 0o600);
  assert.notEqual(nested.ino, native.ino, "differential endpoints alias the same socket");
  const fixture = readManifest(join(directory, "compose-differential.json"));
  if (nestedProject) matchProjects(fixture, nestedProject, nativeProject);
}

function matchProjects(fixture, nested, native) {
  assert.deepEqual(fixture.compose_projects, { nested, native }, "listener and runner Compose projects differ");
}

function verify(out, manifest, ownership, nestedProject, nativeProject) {
  const fixture = readManifest(manifest);
  matchProjects(fixture, nestedProject, nativeProject);
  const nested = validateLane(join(out, "nested"), nestedProject);
  const native = validateLane(join(out, "native"), nativeProject);
  assert.deepEqual(nested.ps, native.ps);
  for (const service of ["cache", "migrate"]) {
    assert.equal(nested.imageVolumes[service].length, native.imageVolumes[service].length);
  }
  const expected = summarizeCreates(nested.trace, nestedProject).found;
  const records = parseJSONL(readFileSync(ownership, "utf8"));
  const actual = proveNativeCreates(native.trace, records, nativeProject, fixture.native_project,
    fixture.shim, native.imageVolumes);
  assert.deepEqual(actual, expected);
  writeFileSync(join(out, "comparison.json"), JSON.stringify({
    version: 1, nestedProject, nativeProject, fixture, steps: steps.length, creates: actual,
  }, null, 2) + "\n", { mode: 0o600, flag: "wx" });
  console.log("Reference workflow and scoped native create ownership verified");
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  const [command, ...args] = process.argv.slice(2);
  if (command === "preflight" && [1, 3].includes(args.length)) preflight(...args);
  else if (command === "daemon-since" && args.length === 1) console.log(daemonSince(args[0]));
  else if (command === "egress-endpoint" && args.length === 2) {
    proveExternalEndpoint(args[0], JSON.parse(readFileSync(0, "utf8")), args[1]);
  }
  else if (command === "verify" && args.length === 5) verify(...args);
  else throw new Error("Usage: compare.mjs preflight DIR [NESTED_PROJECT NATIVE_PROJECT] | daemon-since TIMESTAMP | egress-endpoint IPV4 PROJECT | verify OUT MANIFEST OWNERSHIP NESTED_PROJECT NATIVE_PROJECT");
}
