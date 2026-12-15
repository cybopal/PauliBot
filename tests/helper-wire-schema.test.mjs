import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import { check, loadSchemas } from './support/json-schema.mjs';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_CLIENT_SUBDIR = 'client';
const DEFAULT_PROTOCOL_SUBDIR = 'protocol';
const clientDir = existsSync(join(ROOT, 'client/Package.swift')) ? 'client' : DEFAULT_CLIENT_SUBDIR;
const protocolDir = existsSync(join(ROOT, 'protocol/connect.commands.schema.json')) ? 'protocol' : DEFAULT_PROTOCOL_SUBDIR;
const bin = process.env.PAULIBOT_BIN || join(ROOT, clientDir, '.build', 'release', 'paulibot');
const skip = existsSync(bin) ? false : `Build client first: (cd ${clientDir} && swift build -c release)`;
const schemas = loadSchemas(join(ROOT, protocolDir));
const COMMANDS = 'connect.commands.schema.json';

test('panel wire-samples match connect.commands.schema.json and preserve all wire invariants', { skip }, () => {
  const run = spawnSync(bin, ['wire-samples'], { encoding: 'utf8', timeout: 20000 });
  assert.equal(run.status, 0, run.stderr);
  const items = run.stdout.trim().split('\n').map(line => JSON.parse(line));
  const seen = new Set();
  for (const item of items) {
    assert.equal(item.kind, 'command', JSON.stringify(item));
    assert.deepEqual(check(schemas, COMMANDS, undefined, item.line), [], JSON.stringify(item.line));
    seen.add(item.line.type);
  }
  assert.deepEqual([...seen].sort(), ['abort', 'answer', 'get_settings', 'new_session', 'prompt', 'set_settings', 'steer']);
  // Every answer carries the original ask request ID.
  const answers = items.filter(item => item.line?.type === 'answer').map(item => [item.line.id, item.line.confirmed ?? item.line.value]);
  assert.deepEqual(answers, [['ui-1', true], ['ui-2', 'Safari'], ['w-1', true], ['w-2', false], ['w-3', true]]);
  // Answering false sends no extra abort; stopping sends a single abort without cancelled.
  assert.equal(items.filter(item => item.line?.type === 'abort').length, 2);
  assert.ok(!items.some(item => item.line?.cancelled));
  // The 4 spoken commands carry the exact 4-field voice object without voice prefix, device name, or gw_voice.
  const spoken = items.filter(item => item.line.voice);
  assert.deepEqual(
    spoken.map(item => [item.line.type, item.line.voice.recognition_id, item.line.voice.device_type, item.line.message]),
    [
      ['prompt', 'asr_000000000001', 'builtin', '打开计算器'],
      ['steer', 'asr_000000000002', 'other', '用深色的'],
      ['answer', 'asr_000000000003', 'other', undefined],
      ['abort', 'asr_000000000004', 'other', undefined],
    ],
  );
  for (const item of spoken) assert.deepEqual(Object.keys(item.line.voice).sort(), ['device_type', 'recognition_id', 'speech_ended_ms', 'started_ms']);
  assert.ok(!run.stdout.includes('〔语音〕') && !run.stdout.includes('AirPods') && !run.stdout.includes('gw_voice'));
  // Every command type constructed in panel Swift source must exist in the schema.
  const swift = ['AppModel.swift', 'VoiceWorkflow.swift', 'VoiceContext.swift']
    .map(f => readFileSync(join(ROOT, clientDir, 'Sources/paulibot', f), 'utf8')).join('\n');
  const typed = new Set([...swift.matchAll(/"type": "([a-z_]+)"|msg\["type"\] = "([a-z_]+)"/g)].map(m => m[1] ?? m[2]));
  assert.deepEqual([...typed].sort(), ['abort', 'answer', 'get_settings', 'get_state', 'new_session', 'pause', 'prompt', 'resume', 'set_settings', 'steer']);
  const known = new Set(schemas.get(COMMANDS).oneOf.map(one => one.$ref.slice(8)));
  for (const type of typed) assert.ok(known.has(type), `command ${type} missing from schema`);
});
