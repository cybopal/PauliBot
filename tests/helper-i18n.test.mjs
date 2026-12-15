// Standalone localization parity and lint check for standard macOS .lproj/Localizable.strings.
// Works identically in both the monorepo layout and the exported OSS layout.
import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join, resolve } from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const DEFAULT_CLIENT_SUBDIR = 'client';
const clientDir = existsSync(join(ROOT, 'client/Package.swift')) ? 'client' : DEFAULT_CLIENT_SUBDIR;
const swiftDir = join(ROOT, clientDir, 'Sources/paulibot');
const resourcesDir = join(swiftDir, 'Resources');
const LOCALES = ['en', 'zh-Hans'];

function loadStringsFile(locale) {
  const filePath = join(resourcesDir, `${locale}.lproj`, 'Localizable.strings');
  assert.equal(existsSync(filePath), true, `Missing localization file: ${filePath}`);
  execFileSync('plutil', ['-lint', filePath], { stdio: 'pipe' });
  const raw = readFileSync(filePath, 'utf8');
  // Detect duplicate keys in source text (plutil -convert json silently deduplicates).
  const seenKeys = new Set();
  const duplicates = [];
  for (const line of raw.split(/\r?\n/)) {
    const m = /^\s*"((?:[^"\\]|\\.)+)"\s*=/.exec(line);
    if (!m) continue;
    if (seenKeys.has(m[1])) duplicates.push(m[1]);
    seenKeys.add(m[1]);
  }
  assert.deepEqual(duplicates, [], `Duplicate keys in ${locale}.lproj/Localizable.strings`);
  const parsed = JSON.parse(execFileSync('plutil', ['-convert', 'json', '-o', '-', filePath], { encoding: 'utf8' }));
  return { filePath, raw, parsed };
}

function extractPlaceholders(value) {
  // Match printf-style placeholders while ignoring literal %%.
  const stripped = value.replace(/%%/g, '');
  const specs = [...stripped.matchAll(/%(\d+\$)?[+#0\- ]*\d*(?:\.\d+)?(?:hh|h|ll|l|q|z|t|j)?[@dDiIuUxXoOfFeEgGcCsSpPaA]/g)];
  const positions = [];
  let implicitIndex = 0;
  for (const m of specs) {
    const full = m[0];
    assert.ok(full === '%@' || /^%\d+\$@$/.test(full), `Unsafe non-object placeholder ${JSON.stringify(full)} in ${JSON.stringify(value)}; use %@ or %n$@`);
    if (m[1]) {
      positions.push(Number(m[1].slice(0, -1)));
    } else {
      implicitIndex++;
      positions.push(implicitIndex);
    }
  }
  return positions;
}

function skipSwiftRawString(src, i, line) {
  const n = src.length;
  let hashes = 0;
  while (i + hashes < n && src[i + hashes] === '#') hashes++;
  if (hashes === 0 || src[i + hashes] !== '"') return null;
  i += hashes;
  const multi = src.slice(i, i + 3) === '"""';
  const close = (multi ? '"""' : '"') + '#'.repeat(hashes);
  i += multi ? 3 : 1;
  while (i < n) {
    if (src.slice(i, i + close.length) === close) return { i: i + close.length, line };
    if (src[i] === '\n') line++;
    i++;
  }
  return { i, line };
}

function skipSwiftString(src, i, line, onInterpolation) {
  const n = src.length;
  const multi = src.slice(i, i + 3) === '"""';
  i += multi ? 3 : 1;
  while (i < n) {
    if (multi && src.slice(i, i + 3) === '"""') { return { i: i + 3, line }; }
    if (!multi && src[i] === '"') { return { i: i + 1, line }; }
    if (src[i] === '\\' && src[i + 1] === '(') {
      i += 2;
      const exprStart = i;
      const exprStartLine = line;
      let depth = 1;
      while (i < n && depth > 0) {
        if (src[i] === '#') {
          const raw = skipSwiftRawString(src, i, line);
          if (raw) { i = raw.i; line = raw.line; continue; }
        }
        if (src[i] === '"') {
          const next = skipSwiftString(src, i, line, null);
          i = next.i; line = next.line;
          continue;
        }
        if (src[i] === '(') { depth++; i++; continue; }
        if (src[i] === ')') { depth--; if (depth === 0) break; i++; continue; }
        if (src[i] === '\n') line++;
        i++;
      }
      if (onInterpolation) onInterpolation(src.slice(exprStart, i), exprStartLine);
      if (i < n && src[i] === ')') i++;
      continue;
    }
    if (src[i] === '\\') { if (src[i + 1] === '\n') line++; i += 2; continue; }
    if (src[i] === '\n') line++;
    i++;
  }
  return { i, line };
}

function extractSwiftLCalls(src, baseLine = 1) {
  const calls = [];
  let i = 0;
  const n = src.length;
  let line = baseLine;
  while (i < n) {
    if (src[i] === '/' && src[i + 1] === '/') { while (i < n && src[i] !== '\n') i++; continue; }
    if (src[i] === '/' && src[i + 1] === '*') {
      i += 2;
      while (i < n && !(src[i] === '*' && src[i + 1] === '/')) { if (src[i] === '\n') line++; i++; }
      i += 2;
      continue;
    }
    if (src[i] === '#') {
      const raw = skipSwiftRawString(src, i, line);
      if (raw) { i = raw.i; line = raw.line; continue; }
    }
    if (src[i] === '"') {
      const next = skipSwiftString(src, i, line, (expr, exprLine) => {
        for (const nested of extractSwiftLCalls(expr, exprLine)) calls.push(nested);
      });
      i = next.i;
      line = next.line;
      continue;
    }
    if (src[i] === '\n') { line++; i++; continue; }
    if (src[i] === 'L' && (i === 0 || !/[A-Za-z0-9_.]/.test(src[i - 1])) && src[i + 1] === '(') {
      if (/\bfunc\s+$/.test(src.slice(Math.max(0, i - 10), i))) { i += 2; continue; }
      const startLine = line;
      i += 2;
      let depth = 1;
      const args = [];
      let segStart = i;
      while (i < n && depth > 0) {
        const ch = src[i];
        if (ch === '"') {
          const next = skipSwiftString(src, i, line, null);
          i = next.i; line = next.line;
          continue;
        }
        if (ch === '(') { depth++; i++; continue; }
        if (ch === ')') {
          depth--;
          if (depth === 0) {
            args.push(src.slice(segStart, i).trim());
          }
          i++;
          continue;
        }
        if (ch === ',' && depth === 1) {
          args.push(src.slice(segStart, i).trim());
          segStart = i + 1;
        }
        if (ch === '\n') line++;
        i++;
      }
      calls.push({ line: startLine, args });
      // Recurse into argument expressions to catch nested L(...) calls (e.g. L("outer", cond ? L("a") : L("b"))).
      for (const argExpr of args.slice(1)) {
        for (const nested of extractSwiftLCalls(argExpr, startLine)) {
          calls.push({ line: nested.line, args: nested.args });
        }
      }
      continue;
    }
    i++;
  }
  return calls;
}

test('en.lproj and zh-Hans.lproj Localizable.strings pass plutil -lint and have identical keys and safe placeholders', () => {
  const tables = Object.fromEntries(LOCALES.map((loc) => [loc, loadStringsFile(loc)]));
  const enKeys = Object.keys(tables.en.parsed).sort();
  const zhKeys = Object.keys(tables['zh-Hans'].parsed).sort();
  assert.ok(enKeys.length > 0, 'en.lproj/Localizable.strings must not be empty');
  assert.deepEqual(zhKeys, enKeys, 'en.lproj and zh-Hans.lproj must have identical key sets');

  for (const key of enKeys) {
    const enVal = tables.en.parsed[key];
    const zhVal = tables['zh-Hans'].parsed[key];
    assert.equal(typeof enVal, 'string');
    assert.equal(typeof zhVal, 'string');
    assert.ok(enVal.length > 0, `Empty en value for ${key}`);
    assert.ok(zhVal.length > 0, `Empty zh-Hans value for ${key}`);
    assert.ok(!/[\u4e00-\u9fff]/.test(enVal), `en.lproj value for ${key} must not contain CJK: ${enVal}`);
    const enPos = extractPlaceholders(enVal).sort((a, b) => a - b);
    const zhPos = extractPlaceholders(zhVal).sort((a, b) => a - b);
    assert.deepEqual(zhPos, enPos, `Placeholder mismatch for ${key}: en=${JSON.stringify(enVal)} zh=${JSON.stringify(zhVal)}`);
  }
});

test('every Swift L(...) call references an existing key with matching placeholder count and zero orphan keys remain', () => {
  const { parsed: enTable } = loadStringsFile('en');
  const expectedArgCounts = new Map();
  for (const [key, val] of Object.entries(enTable)) {
    const positions = extractPlaceholders(val);
    expectedArgCounts.set(key, positions.length === 0 ? 0 : Math.max(...positions));
  }

  const usedKeys = new Set();
  const swiftFiles = readdirSync(swiftDir).filter((f) => f.endsWith('.swift')).sort();
  for (const file of swiftFiles) {
    const src = readFileSync(join(swiftDir, file), 'utf8');
    for (const call of extractSwiftLCalls(src)) {
      assert.ok(call.args.length >= 1, `${file}:${call.line}: empty L() call`);
      const keyArg = call.args[0];
      assert.ok(keyArg.startsWith('"') && keyArg.endsWith('"') && !keyArg.includes('\\('), `${file}:${call.line}: L() key must be a static string literal, got ${keyArg}`);
      const key = JSON.parse(keyArg);
      assert.ok(!/[\u4e00-\u9fff]/.test(key), `${file}:${call.line}: legacy inline Chinese L() call found: ${key}`);
      assert.ok(expectedArgCounts.has(key), `${file}:${call.line}: missing localization key ${JSON.stringify(key)}`);
      const passedArgs = call.args.length - 1;
      const neededArgs = expectedArgCounts.get(key);
      assert.equal(passedArgs, neededArgs, `${file}:${call.line}: key ${JSON.stringify(key)} expects ${neededArgs} format arg(s) but got ${passedArgs}`);
      usedKeys.add(key);
    }
  }

  const orphanKeys = Object.keys(enTable).filter((k) => !usedKeys.has(k)).sort();
  assert.deepEqual(orphanKeys, [], `Unused orphan keys in Localizable.strings: ${orphanKeys.join(', ')}`);
});

test('permission guidance names the installed app across all locales', () => {
  const keys = [
    'permissions.guide.drag_hint', 'permissions.guide.enable_switch', 'permissions.guide.verify_switch',
    'permissions.restart_hint', 'setup.move_to_applications',
  ];
  for (const locale of LOCALES) {
    const { parsed } = loadStringsFile(locale);
    for (const key of keys) {
      assert.doesNotMatch(parsed[key], /PauliBot/i, locale + ': ' + key);
      assert.deepEqual(extractPlaceholders(parsed[key]), [1], locale + ': ' + key);
    }
  }
});

test('relocating the unbundled paulibot binary without PauliBot_paulibot.bundle falls back to English instead of crashing', (t) => {
  const bin = process.env.PAULIBOT_BIN || join(ROOT, clientDir, '.build', 'release', 'paulibot');
  if (!existsSync(bin)) {
    t.skip(`Build client first: (cd ${clientDir} && swift build -c release)`);
    return;
  }
  const isolatedDir = mkdtempSync(join(tmpdir(), 'paulibot-standalone-l10n-'));
  t.after(() => rmSync(isolatedDir, { recursive: true, force: true }));
  const copiedBin = join(isolatedDir, 'paulibot');
  copyFileSync(bin, copiedBin);

  // Even when zh is requested with no .lproj bundle present, the standalone binary must not crash.
  const wire = spawnSync(copiedBin, ['wire-samples'], {
    cwd: isolatedDir,
    env: { ...process.env, PAULIBOT_LANG: 'zh' },
    encoding: 'utf8',
    timeout: 20000,
  });
  assert.equal(wire.signal, null, `standalone binary crashed with signal ${wire.signal}: ${wire.stderr}`);
  assert.equal(wire.status, 0, wire.stderr);

  // Selfcheck without .lproj bundle must not fatalError, and embedded English fallback must satisfy English assertions.
  const check = spawnSync(copiedBin, ['selfcheck'], {
    cwd: isolatedDir,
    env: { ...process.env, PAULIBOT_LANG: 'zh' },
    encoding: 'utf8',
    timeout: 20000,
  });
  assert.equal(check.signal, null, `standalone selfcheck crashed with signal ${check.signal}: ${check.stderr}`);
  assert.doesNotMatch(check.stderr, /could not load resource bundle|fatal error/i);
  assert.doesNotMatch(check.stdout, /English \.lproj lookup/);
});
