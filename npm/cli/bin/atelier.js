#!/usr/bin/env node
'use strict';

const { spawnSync } = require('node:child_process');
const { chmodSync } = require('node:fs');
const path = require('node:path');

function platformPackage(platform = process.platform, arch = process.arch) {
  return `@atelier-cj/cli-${platform}-${arch}`;
}

function binaryName(platform = process.platform) {
  return platform === 'win32' ? 'atelier.exe' : 'atelier';
}

function resolveBinary(platform = process.platform, arch = process.arch) {
  const pkg = platformPackage(platform, arch);
  let pkgJson;
  try {
    pkgJson = require.resolve(`${pkg}/package.json`);
  } catch {
    throw new Error(
      `no prebuilt binary for ${platform}-${arch} (published: linux-x64, darwin-arm64, win32-x64)`,
    );
  }
  return path.join(path.dirname(pkgJson), 'bin', binaryName(platform));
}

function main() {
  let bin;
  try {
    bin = resolveBinary();
  } catch (err) {
    console.error(`atelier: ${err.message}`);
    process.exit(1);
  }
  if (process.platform !== 'win32') {
    try { chmodSync(bin, 0o755); } catch { /* best effort */ }
  }
  const result = spawnSync(bin, process.argv.slice(2), { stdio: 'inherit' });
  if (result.error) {
    console.error(`atelier: failed to start ${bin}: ${result.error.message}`);
    process.exit(1);
  }
  if (result.signal) {
    process.kill(process.pid, result.signal);
    return;
  }
  process.exit(result.status === null ? 1 : result.status);
}

if (require.main === module) {
  main();
}

module.exports = { platformPackage, binaryName, resolveBinary };
