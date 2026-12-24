// Runs the built Mac app and command line tool in a temporary folder, on this Mac only.
// Usage: mac/build.sh --no-install && node --test test/transfer.test.mjs
import { after, before, test } from "node:test";
import assert from "node:assert/strict";
import { spawn } from "node:child_process";
import { createHash, randomBytes, randomUUID } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { connect, createServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { setTimeout as sleep } from "node:timers/promises";

const contents = join(import.meta.dirname, "../mac/dist/MySend.app/Contents");
const home = mkdtempSync(join(tmpdir(), "mysend-")), source = join(home, "source"), downloads = join(home, "Downloads");
const appPort = 4031;
const env = (extra) => ({
  ...process.env, MYSEND_HOME: home, MYSEND_ADDRESS: "127.0.0.1", MYSEND_PORT: `${appPort}`, MYSEND_PEER_PORT: "4039",
  MYSEND_DEVICES: JSON.stringify([{ address: "127.0.0.1", name: "Test Phone", kind: "android" }]), ...extra,
});
const hash = (data) => createHash("sha256").update(data).digest("hex");
const read = (...path) => readFileSync(join(downloads, ...path));
const wait = async (check, ms = 8000) => {
  for (const end = Date.now() + ms; Date.now() < end; await sleep(30)) {
    const value = await check();
    if (value) return value;
  }
  assert.fail("Timed out");
};

/** Runs the tool. It sends to the app unless another port is given. */
function cli(args, port = appPort) {
  const child = spawn(join(contents, "Helpers/mysend"), args, { env: env({ MYSEND_PEER_PORT: `${port}` }), cwd: source });
  let out = "", err = "";
  child.stdout.on("data", (d) => (out += d));
  child.stderr.on("data", (d) => (err += d));
  const done = new Promise((resolve) => child.on("close", (code) => resolve({ code, out, err })));
  return Object.assign(done, { child });
}

/** A connection that reads lines of JSON. */
function link(port = appPort) {
  const socket = connect(port, "127.0.0.1"), lines = [];
  let text = "";
  const it = { socket, lines, closed: false, send: (m) => socket.write(JSON.stringify(m) + "\n") };
  socket.on("data", (d) => { text += d; const parts = text.split("\n"); text = parts.pop(); lines.push(...parts.map((l) => JSON.parse(l))); });
  socket.on("close", () => (it.closed = true));
  socket.on("error", () => {});
  it.next = () => wait(() => lines.shift());
  return it;
}

/** A device that handles each connection with `run`, after reading the first line. */
async function device(run) {
  const server = createServer((socket) => {
    socket.on("error", () => {});
    let head = Buffer.alloc(0);
    const first = (data) => {
      head = Buffer.concat([head, data]);
      const end = head.indexOf(10);
      if (end < 0) return;
      socket.off("data", first);
      const message = JSON.parse(head.subarray(0, end)), say = (m) => socket.write(JSON.stringify(m) + "\n");
      if (message.type === "hello") return say({ type: "hello", name: "Test Phone", kind: "android", allowed: true });
      run({ socket, message, say, rest: head.subarray(end + 1) });
    };
    socket.on("data", first);
  });
  await new Promise((done) => server.listen(0, "127.0.0.1", done));
  return { port: server.address().port, close: () => server.close() };
}

let app;
before(async () => {
  mkdirSync(source);
  app = spawn(join(contents, "MacOS/MySend"), { env: env(), stdio: "ignore" });
  await wait(async () => { const l = link(); await sleep(50); const ok = !l.closed; l.socket.destroy(); return ok; });
});
after(() => { app.kill(); rmSync(home, { recursive: true, force: true }); });

test("sends files, folders, empty files and unusual names", async () => {
  mkdirSync(join(source, "trip/día 1"), { recursive: true });
  const big = randomBytes(12_345_678);
  writeFileSync(join(source, "trip/big.bin"), big);
  writeFileSync(join(source, "trip/día 1/📷 it's.txt"), "hi");
  writeFileSync(join(source, "empty.txt"), "");
  const result = await cli(["trip", "empty.txt", "--to", "phone", "--json"]);
  assert.equal(result.code, 0, result.out);
  const sent = JSON.parse(result.out);
  assert.equal(sent.files, 3);
  assert.equal(sent.bytes, big.length + 2);
  assert.equal(hash(read("trip/big.bin")), hash(big));
  assert.equal(read("trip/día 1/📷 it's.txt").toString(), "hi");
  assert.equal(read("empty.txt").length, 0);
});

test("never replaces a file that is already there", async () => {
  writeFileSync(join(source, "same.txt"), "one");
  assert.equal((await cli(["same.txt"])).code, 0);
  writeFileSync(join(source, "same.txt"), "two");
  assert.equal((await cli(["same.txt"])).code, 0);
  assert.deepEqual([read("same.txt").toString(), read("same 2.txt").toString()], ["one", "two"]);
});

test("the Mac continues a transfer after the connection drops", async () => {
  const id = randomUUID(), data = randomBytes(3_000_000);
  const send = { type: "send", id, name: "Test Phone", kind: "android", files: [{ path: "a.bin", size: 1_000_000 }, { path: "b.bin", size: 2_000_000 }] };
  const first = link();
  first.send(send);
  assert.deepEqual(await first.next(), { type: "ready", file: 0, offset: 0 });
  first.socket.write(data.subarray(0, 1_500_000));
  await wait(() => { try { return readFileSync(join(downloads, `.mysend-${id}`, "b.bin")).length === 500_000; } catch { return false; } });
  first.socket.destroy();
  assert.ok(!existsSync(join(downloads, "a.bin")));
  const second = link();
  second.send(send);
  assert.deepEqual(await second.next(), { type: "ready", file: 1, offset: 500_000 });
  second.socket.write(data.subarray(1_500_000));
  assert.equal((await second.next()).type, "done");
  assert.equal(hash(Buffer.concat([read("a.bin"), read("b.bin")])), hash(data));
  // The answer can get lost too.
  const third = link();
  third.send(send);
  assert.equal((await third.next()).file, 2);
  assert.equal((await third.next()).type, "done");
  assert.ok(!existsSync(join(downloads, "a 2.bin")));
});

test("the tool continues a transfer after the connection drops", async () => {
  const data = randomBytes(5_000_000), got = [];
  writeFileSync(join(source, "resume.bin"), data);
  let visits = 0, size = 0;
  const phone = await device(({ socket, say, rest }) => {
    const visit = ++visits;
    say({ type: "ready", file: 0, offset: size });
    const take = (d) => {
      if (socket.destroyed) return;
      got.push(d); size += d.length;
      if (visit === 1 && size > 1_000_000) socket.destroy();
      if (size === data.length) say({ type: "done" });
    };
    if (rest.length) take(rest);
    socket.on("data", take);
  });
  const result = await cli(["resume.bin"], phone.port);
  phone.close();
  assert.equal(result.code, 0, result.err);
  assert.equal(visits, 2);
  assert.equal(hash(Buffer.concat(got)), hash(data));
});

test("cancelling on either side discards the files", async () => {
  const id = randomUUID(), l = link();
  l.send({ type: "send", id, name: "Test Phone", files: [{ path: "gone.bin", size: 1_000_000 }] });
  await l.next();
  l.socket.write(randomBytes(1000));
  const folder = join(downloads, `.mysend-${id}`);
  await wait(() => existsSync(folder));
  const other = link();
  other.send({ type: "cancel", id });
  await wait(() => !existsSync(folder));
  l.socket.destroy();

  writeFileSync(join(source, "refused.bin"), randomBytes(9_000_000));
  const phone = await device(({ socket, say }) => {
    socket.resume();
    say({ type: "ready", file: 0, offset: 0 });
    say({ type: "cancel" });
  });
  const result = await cli(["refused.bin", "--json"], phone.port);
  phone.close();
  assert.equal(result.code, 1);
  assert.match(JSON.parse(result.out).error, /Cancelled/);
});

test("Ctrl-C tells the other device to stop", async () => {
  writeFileSync(join(source, "stopped.bin"), randomBytes(50_000_000));
  const seen = [];
  const phone = await device(({ message, say }) => {
    seen.push(message);
    // Never reads, so the transfer can't finish.
    if (message.type === "send") say({ type: "ready", file: 0, offset: 0 });
  });
  const running = cli(["stopped.bin"], phone.port);
  await wait(() => seen.length === 1);
  running.child.kill("SIGINT");
  const result = await running;
  phone.close();
  assert.equal(result.code, 130);
  assert.match(result.err, /Cancelled/);
  assert.deepEqual(seen.map((m) => [m.type, m.id === seen[0].id]), [["send", true], ["cancel", true]]);
});

test("refuses paths that leave the folder", async () => {
  for (const path of ["../evil.txt", "/tmp/evil.txt", "a/../../evil.txt", "a//b", "", "."]) {
    const l = link();
    l.send({ type: "send", id: randomUUID(), files: [{ path, size: 1 }] });
    assert.equal((await l.next()).type, "error", path);
  }
  const l = link();
  l.send({ type: "send", id: "../evil", files: [{ path: "a", size: 1 }] });
  assert.equal((await l.next()).type, "error");
  assert.ok(!existsSync(join(home, "evil.txt")));
});

test("refuses more than the disk can hold", async () => {
  const l = link();
  l.send({ type: "send", id: randomUUID(), files: [{ path: "huge", size: 2 ** 52 }] });
  assert.match((await l.next()).message, /space/);
});

test("explains why it can't send", async () => {
  writeFileSync(join(source, "x.txt"), "x");
  const check = async (args, code, text, port) => {
    const result = await cli(args, port);
    assert.equal(result.code, code, args.join(" "));
    assert.match(result.err, text);
  };
  await Promise.all([
    check(["nothing.txt"], 1, /doesn't exist/),
    check(["x.txt", "--to", "tablet"], 1, /No device matches "tablet". Your devices: Test Phone|No device matches/),
    check(["x.txt", "--too", "phone"], 2, /Unknown option --too/),
    check(["x.txt", "--to"], 2, /needs a value/),
    check(["x.txt", "--to", "phone"], 1, /isn't running/, 4038),
    check(["send"], 2, /at least one file/),
  ]);
});

test("wait prints the next files to arrive, and received lists them", async () => {
  writeFileSync(join(source, "awaited.txt"), "x");
  const waiting = cli(["wait", "--json", "--timeout", "20"]);
  await sleep(700);
  assert.equal((await cli(["awaited.txt"])).code, 0);
  const next = JSON.parse((await waiting).out);
  assert.deepEqual(next.paths, [join(downloads, "awaited.txt")]);
  assert.equal(JSON.parse((await cli(["received", "--json"])).out)[0].id, next.id);
  assert.equal((await cli(["wait", "--timeout", "0.3"])).code, 1);
});

test("leaves no unfinished files behind", () => {
  assert.deepEqual(readdirSync(downloads).filter((n) => n.startsWith(".mysend")), []);
});
