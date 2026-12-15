import { execFileSync } from 'node:child_process';
import { existsSync, realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';

const MAX_BYTES = 10 * 1024 * 1024;
const ARTIFACT = /\.(?:deb|rpm|whl|jar|war|ear|zip|7z|tar(?:\.(?:gz|bz2|xz))?|tgz|tbz2|txz|dmg|pkg|msi|exe|apk|ipa|appimage)$/i;

export function checkSourceFile(path, bytes) {
  if (ARTIFACT.test(path)) throw new Error(`Archive or installer in source tree: ${JSON.stringify(path)}`);
  if (!Number.isSafeInteger(bytes) || bytes < 0) throw new Error(`Unknown file size: ${JSON.stringify(path)}`);
  if (bytes > MAX_BYTES) throw new Error(`File exceeds 10 MiB: ${JSON.stringify(path)} (${bytes} bytes)`);
}

// Read staged blob sizes, even when the working tree differs. NUL framing keeps unusual filenames intact.
export function checkIndex(cwd) {
  const index = execFileSync('git', [
    'ls-files', '--cached', '--full-name', '-z', '--format=%(objectsize)%x09%(path)', '--', ':/',
  ], { cwd, encoding: 'utf8' });
  for (const entry of index.split('\0')) {
    if (!entry) continue;
    const tab = entry.indexOf('\t');
    checkSourceFile(entry.slice(tab + 1), Number(entry.slice(0, tab)));
  }
}

if (process.argv[1] && existsSync(process.argv[1]) && realpathSync(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try {
    checkIndex(process.cwd());
    console.log('Source file check passed.');
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
