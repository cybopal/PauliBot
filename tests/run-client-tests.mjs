import { execFileSync } from 'node:child_process';
import { accessSync, constants, statSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const bin = process.env.PAULIBOT_BIN
  ? resolve(process.env.PAULIBOT_BIN)
  : resolve(ROOT, 'client/.build/release/paulibot');
try {
  accessSync(bin, constants.X_OK);
  if (!statSync(bin).isFile()) throw new Error('Expected a regular file');
} catch {
  console.error('Missing or non-executable test binary. Run (cd client && swift build -c release) or set PAULIBOT_BIN.');
  process.exit(1);
}
execFileSync(process.execPath, [
  '--test',
  'tests/helper-selfcheck.test.mjs',
  'tests/helper-i18n.test.mjs',
  'tests/helper-backend-client.test.mjs',
  'tests/helper-wire-schema.test.mjs',
], { cwd: ROOT, env: { ...process.env, PAULIBOT_BIN: bin }, stdio: 'inherit' });
