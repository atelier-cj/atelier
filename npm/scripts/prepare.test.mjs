import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, readFileSync, writeFileSync, existsSync, statSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { prepare, parseArgs } from './prepare.mjs';

function fixture() {
  const root = mkdtempSync(join(tmpdir(), 'atelier-npm-'));
  mkdirSync(join(root, 'cli'));
  mkdirSync(join(root, 'cli-linux-x64'));
  mkdirSync(join(root, 'cli-darwin-arm64'));
  mkdirSync(join(root, 'cli-win32-x64'));
  mkdirSync(join(root, 'dist', 'linux-x64'), { recursive: true });
  mkdirSync(join(root, 'dist', 'win32-x64'), { recursive: true });
  writeFileSync(join(root, 'LICENSE'), 'MIT\n');
  writeFileSync(join(root, 'cli', 'package.json'), JSON.stringify({ name: '@atelier-cj/cli', version: '0.0.0' }));
  for (const n of ['cli-linux-x64', 'cli-darwin-arm64', 'cli-win32-x64']) {
    writeFileSync(join(root, n, 'package.json'), JSON.stringify({ name: `@atelier-cj/${n}`, version: '0.0.0' }));
  }
  writeFileSync(join(root, 'dist', 'linux-x64', 'atelier'), '#!/bin/sh\necho linux\n');
  writeFileSync(join(root, 'dist', 'win32-x64', 'atelier.exe'), 'MZ');
  return root;
}

test('prepare aligns versions and only includes built platforms', () => {
  const root = fixture();
  const result = prepare({ version: '1.2.3', dist: join(root, 'dist'), root, license: join(root, 'LICENSE') });
  assert.equal(result.cli.version, '1.2.3');
  assert.deepEqual(result.platforms.map((p) => p.name), ['@atelier-cj/cli-linux-x64', '@atelier-cj/cli-win32-x64']);
  const cli = JSON.parse(readFileSync(join(root, 'cli', 'package.json'), 'utf8'));
  assert.equal(cli.version, '1.2.3');
  assert.deepEqual(cli.optionalDependencies, {
    '@atelier-cj/cli-linux-x64': '1.2.3',
    '@atelier-cj/cli-win32-x64': '1.2.3',
  });
  assert.equal(cli.repository.url, 'https://github.com/atelier-cj/atelier');
  const linux = JSON.parse(readFileSync(join(root, 'cli-linux-x64', 'package.json'), 'utf8'));
  assert.equal(linux.version, '1.2.3');
  assert.equal(existsSync(join(root, 'cli-linux-x64', 'bin', 'atelier')), true);
  assert.equal(statSync(join(root, 'cli-linux-x64', 'bin', 'atelier')).mode & 0o111, 0o111);
  assert.equal(existsSync(join(root, 'cli-darwin-arm64', 'bin', 'atelier')), false);
  assert.equal(existsSync(join(root, 'cli-win32-x64', 'bin', 'atelier.exe')), true);
  assert.equal(existsSync(join(root, 'cli-linux-x64', 'LICENSE')), true);
});

test('parseArgs validates version and requires dist', () => {
  assert.throws(() => parseArgs(['--version', 'v1.0.0', '--dist', 'd']), /semver/);
  assert.throws(() => parseArgs(['--version', '1.0.0']), /--dist/);
  assert.deepEqual(parseArgs(['--version', '0.1.25', '--dist', 'd']), { version: '0.1.25', dist: 'd' });
});
