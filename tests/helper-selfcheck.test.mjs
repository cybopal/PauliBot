// Runs the Swift client's pure-logic and isolation self-check (`paulibot selfcheck`).
// Does not touch the screen or require macOS Accessibility permissions.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_CLIENT_SUBDIR = 'client';
const clientDir = existsSync(join(ROOT, 'client/Package.swift')) ? 'client' : DEFAULT_CLIENT_SUBDIR;
const bin = process.env.PAULIBOT_BIN || join(ROOT, clientDir, '.build', 'release', 'paulibot');
const skip = existsSync(bin) ? false : `Build client first: (cd ${clientDir} && swift build -c release)`;

test('client self-check: never targets its own windows; a screenshot that names a process never falls back to another app or the whole screen; the input-source hint is not a dialog', { skip }, () => {
  const r = spawnSync(bin, ['selfcheck'], { encoding: 'utf8', timeout: 20000 });
  assert.equal(r.status, 0, r.stdout + r.stderr);
  assert.match(r.stdout, /selfcheck: ok/);
});
