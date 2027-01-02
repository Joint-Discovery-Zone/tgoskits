#!/usr/bin/env node
'use strict';
/*
 * dsh-fs-async-repro.js — discriminate why `fs.promises.readFile` hangs forever
 * on StarryOS while `fs.readFileSync` works (DSH `serveStatic` symptom).
 *
 * Root-cause hunt: the hang is NOT in the fs syscall layer (sync fs works in the
 * same process). It must be in the async plumbing, which has exactly two
 * cross-thread handoffs:
 *   (A) main thread -> libuv threadpool worker:  uv_queue_work -> post() ->
 *       pthread_cond_signal (musl: FUTEX_WAKE on a waiter-STACK word)
 *   (C) worker -> main loop: w->work done -> uv_async_send (eventfd write) ->
 *       epoll wake -> uv__work_done -> FSReqPromise resolve
 *
 * This script separates them with pure Node (no C toolchain needed):
 *   T1  Atomics.wait/notify across worker_threads  — raw kernel FUTEX_WAIT/WAKE
 *       on a MAP_SHARED (SharedArrayBuffer) word.  Tests the kernel futex wake
 *       path WITHOUT musl condvars and WITHOUT COW private pages.
 *   T2  worker_threads postMessage roundtrip       — uv_async/eventfd + epoll
 *       completion path (hypothesis C) alone.
 *   T3  fs.promises.readFile with watchdog         — the original symptom
 *       (threadpool cond wake on a stack word + completion).
 *   T4  fs.promises.stat / fs.promises.writeFile   — threadpool without bulk
 *       read I/O.
 *   T5  zlib.deflate (async, promisified)          — threadpool work with NO fs
 *       syscall inside the worker at all.
 *   T6  fs.readFileSync baseline                   — must always pass.
 *
 * v2 note (T1 protocol): v1 acked via "store 0 then re-arm wait", which raced
 * with the next round's "store 1 + notify" — a stale re-arm could clobber the
 * new value and burn the notify, faking a "lost futex wake" on a healthy
 * kernel.  v2 uses a monotonic seq-counter protocol (wait with expected = last
 * observed seq, same trick as musl cond's `seq`): any write inside the
 * wait-entry window makes Atomics.wait return 'not-equal' immediately, so the
 * test itself cannot lose a notify.  A round FAIL in v2 is therefore a real
 * kernel-side lost wake (the worker's 5 s wait timeout exceeds the 2 s round
 * budget on purpose).
 *
 * Decision matrix (see verify/README.md):  T1 fail => kernel futex wake broken
 * outright.  T1 ok + T3/T5 fail => threadpool handoff broken (cond wake on
 * freshly-COWed stack words points at the COW/TLB memory-visibility defect).
 * T2 fail => eventfd/epoll completion path broken.
 *
 * Run:  node dsh-fs-async-repro.js            (single run, ~30 s budget)
 * Exit code 0 iff all tests pass (NODE_FS_REPRO_OK printed).
 */

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { Worker, isMainThread, parentPort, workerData } = require('node:worker_threads');
const { promisify } = require('node:util');
const zlib = require('node:zlib');

const TIMEOUT_MS = parseInt(process.env.FS_REPRO_TIMEOUT_MS || '8000', 10);
let PASS = 0, FAIL = 0;
const FAILURES = [];

function ok(name, cond, detail) {
  if (cond) { PASS++; console.log('PASS ' + name); }
  else { FAIL++; FAILURES.push(name + (detail ? ' :: ' + detail : '')); console.log('FAIL ' + name + (detail ? ' :: ' + detail : '')); }
}

function watchdog(name, promise) {
  let timer;
  const timeout = new Promise((resolve) => {
    timer = setTimeout(() => resolve({ __timeout: true }), TIMEOUT_MS);
  });
  return Promise.race([promise, timeout]).then((v) => {
    clearTimeout(timer);
    return v;
  });
}

// ---------------------------------------------------------------------------
// Worker-thread roles
// ---------------------------------------------------------------------------
if (!isMainThread) {
  const role = workerData && workerData.role;
  if (role === 'futex') {
    // Seq-counter protocol (lost-notify safe):
    //   ia[0] = seq  (main increments per round),
    //   ia[1] = acks (worker increments per observed new seq),
    //   ia[2] = ready.
    const sab = workerData.sab;
    const ia = new Int32Array(sab);
    Atomics.store(ia, 2, 1); // ready
    let seen = 0;
    const deadline = Date.now() + 120000;
    while (Date.now() < deadline) {
      const cur = Atomics.load(ia, 0);
      if (cur > seen) {
        seen = cur;
        Atomics.add(ia, 1, 1);
        continue;
      }
      // Wait while word == cur: a seq increment inside the wait-entry window
      // makes this return 'not-equal' immediately — no lost-notify window.
      // Timeout (5 s) deliberately exceeds the 2 s round budget so a genuine
      // lost wake shows up as a round FAIL, not a silent self-heal.
      Atomics.wait(ia, 0, cur, 5000);
    }
    parentPort.postMessage('done');
    return;
  }
  if (role === 'ping') {
    parentPort.on('message', (m) => parentPort.postMessage('pong:' + m));
    return;
  }
  return;
}

// ---------------------------------------------------------------------------
// Tests (main thread)
// ---------------------------------------------------------------------------
const tmp = path.join(os.tmpdir(), 'dsh-fs-repro');
fs.mkdirSync(tmp, { recursive: true });
const smallFile = path.join(tmp, 'small.txt');
fs.writeFileSync(smallFile, 'hello starryos ' + 'x'.repeat(4096));
const outFile = path.join(tmp, 'out.txt');

async function testT1_futex_wake() {
  const name = 'T1_atomics_wait_notify_cross_thread';
  const sab = new SharedArrayBuffer(16);
  const ia = new Int32Array(sab); // ia[0]=seq ia[1]=acks ia[2]=ready
  const w = new Worker(__filename, { workerData: { role: 'futex', sab } });
  try {
    for (let i = 0; i < 100 && Atomics.load(ia, 2) < 1; i++) await new Promise(r => setTimeout(r, 50));
    ok(name + '_worker_ready', Atomics.load(ia, 2) >= 1);
    let allOk = true;
    for (let round = 1; round <= 200; round++) {
      Atomics.store(ia, 0, round);
      Atomics.notify(ia, 0); // wake the waiter (or it notices the counter)
      const r = await watchdog(name + '_round' + round,
        new Promise((resolve) => {
          const t0 = Date.now();
          (function poll() {
            if (Atomics.load(ia, 1) >= round) return resolve('ok');
            if (Date.now() - t0 > 2000) return resolve({ __timeout: true });
            setImmediate(poll);
          })();
        }));
      if (r && r.__timeout) {
        allOk = false;
        ok(name, false, 'lost futex wake at round ' + round + ' (acks=' + Atomics.load(ia, 1) + ')');
        break;
      }
    }
    if (allOk) ok(name, true, '200 cross-thread futex wakes delivered (seq-counter protocol)');
  } finally {
    await w.terminate();
  }
}

async function testT2_eventfd_completion() {
  const name = 'T2_worker_postMessage_roundtrip';
  const w = new Worker(__filename, { workerData: { role: 'ping' } });
  try {
    let allOk = true;
    for (let i = 0; i < 20; i++) {
      const r = await watchdog(name + '_round' + i, new Promise((resolve) => {
        w.once('message', (m) => resolve(m));
        w.postMessage('ping' + i);
      }));
      if (!r || r.__timeout || r !== 'pong:ping' + i) { allOk = false; ok(name, false, 'round ' + i + ' got ' + JSON.stringify(r)); break; }
    }
    if (allOk) ok(name, true, '20 uv_async completions delivered');
  } finally {
    await w.terminate();
  }
}

async function testT3_fs_promises_readfile() {
  const name = 'T3_fs_promises_readFile';
  const r = await watchdog(name, (async () => {
    const body = await fs.promises.readFile(smallFile, 'utf8');
    return body.length > 0 ? 'ok' : 'empty';
  })());
  ok(name, r === 'ok', r && r.__timeout ? 'HUNG (reproduces the DSH serveStatic symptom)' : 'r=' + r);
}

async function testT4_fs_promises_meta() {
  const name = 'T4a_fs_promises_stat';
  const r = await watchdog(name, (async () => {
    const st = await fs.promises.stat(smallFile);
    return st.size > 0 ? 'ok' : 'bad';
  })());
  ok(name, r === 'ok', r && r.__timeout ? 'HUNG' : 'r=' + r);

  const name2 = 'T4b_fs_promises_writeFile';
  const r2 = await watchdog(name2, (async () => {
    await fs.promises.writeFile(outFile, 'data ' + 'y'.repeat(2048));
    return 'ok';
  })());
  ok(name2, r2 === 'ok', r2 && r2.__timeout ? 'HUNG' : 'r=' + r2);
}

async function testT5_zlib_threadpool() {
  const name = 'T5_zlib_deflate_async_threadpool';
  const deflate = promisify(zlib.deflate);
  const r = await watchdog(name, (async () => {
    const buf = await deflate(Buffer.from('z'.repeat(65536)));
    return buf.length > 0 ? 'ok' : 'bad';
  })());
  ok(name, r === 'ok', r && r.__timeout ? 'HUNG (threadpool handoff broken even without fs)' : 'r=' + r);
}

async function testT6_sync_baseline() {
  const name = 'T6_fs_readFileSync_baseline';
  try {
    const body = fs.readFileSync(smallFile, 'utf8');
    ok(name, body.length > 0);
  } catch (e) {
    ok(name, false, String(e));
  }
}

async function main() {
  console.log('== dsh-fs-async-repro  node=' + process.versions.node +
    '  uv_threadpool=' + (process.env.UV_THREADPOOL_SIZE || 'default(4)') + ' ==');
  await testT6_sync_baseline();
  await testT1_futex_wake();
  await testT2_eventfd_completion();
  await testT5_zlib_threadpool();
  await testT3_fs_promises_readfile();
  await testT4_fs_promises_meta();

  console.log('== result: PASS=' + PASS + ' FAIL=' + FAIL + ' ==');
  if (FAIL === 0) console.log('NODE_FS_REPRO_OK');
  else {
    console.log('FAILURES:');
    for (const f of FAILURES) console.log('  ' + f);
  }
  process.exit(FAIL === 0 ? 0 : 1);
}

main().catch((e) => { console.error('FATAL', e); process.exit(2); });
