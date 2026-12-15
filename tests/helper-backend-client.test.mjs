// Deterministic concurrency/release regression tests compiling the real BackendClient.swift
// against a stub DeviceClient that delivers responses and events in controlled order.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import test, { after, before } from 'node:test';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_CLIENT_SUBDIR = 'client';
const clientDir = existsSync(join(ROOT, 'client/Package.swift')) ? 'client' : DEFAULT_CLIENT_SUBDIR;

let dir, probe;
before(() => {
  dir = mkdtempSync(join(tmpdir(), 'paulibot-backend-test-'));
  probe = join(dir, 'probe');
  // Isolate probe output while reusing the Swift module cache keyed by SDK and compiler flags.
  const built = spawnSync('swiftc', ['-swift-version', '5',
    join(ROOT, clientDir, 'Sources/paulibot/BackendClient.swift'), join(ROOT, 'tests/support/backend-client/main.swift'), '-o', probe],
  { encoding: 'utf8', timeout: 60000 });
  assert.equal(built.status, 0, built.stdout + built.stderr);
});
after(() => { if (dir) rmSync(dir, { recursive: true, force: true }); });

function run(scenario) {
  const result = spawnSync(probe, [scenario], { encoding: 'utf8', timeout: 10000 });
  assert.equal(result.status, 0, result.stdout + result.stderr);
  return JSON.parse(result.stdout);
}

test('backend replacement fails old pending commands even when the old device never ends', () => {
  assert.deepEqual(run('replace-pending'), { replies: { old: [false], new: [true] }, records: [], exits: [], links: [] });
});

test('backend stop only fails old commands when a replacement sends in the same main-queue turn', () => {
  assert.deepEqual(run('stop-restart'), { replies: { old: [false], new: [true] }, records: [], exits: [], links: [] });
});

for (const scenario of ['stopped-records', 'replaced-records']) {
  test(`backend discards queued and late records from ${scenario}`, () => {
    assert.deepEqual(run(scenario).records, []);
  });
}

test('backend stop fails a pending command whose successful reply has not reached the main queue yet', () => {
  assert.deepEqual(run('queued-response').replies, { old: [false] });
});

test('backend still delivers the current connection while ignoring the old device after release', () => {
  assert.deepEqual(run('current-events'), { replies: { new: [true] }, records: ['current'], exits: [], links: [true] });
});
