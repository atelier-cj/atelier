#!/usr/bin/env node
// 把 atelier Release 里的三平台二进制塞进 npm 平台包，并把版本号/optionalDependencies 对齐。
// 用法：node npm/scripts/prepare.mjs --version 0.1.25 --dist dist
// 工作流在运行 npm publish 之前调用；本地可用假二进制验证。

import { chmodSync, copyFileSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const NPM_ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const REPO_URL = 'https://github.com/atelier-cj/atelier';
const PLATFORMS = [
  { dir: 'cli-linux-x64', sub: 'linux-x64', bin: 'atelier', executable: true },
  { dir: 'cli-darwin-arm64', sub: 'darwin-arm64', bin: 'atelier', executable: true },
  { dir: 'cli-win32-x64', sub: 'win32-x64', bin: 'atelier.exe', executable: false },
];

export function parseArgs(argv) {
  const out = { version: '', dist: '' };
  for (let i = 0; i < argv.length; i++) {
    if (argv[i] === '--version') out.version = argv[++i] ?? '';
    else if (argv[i] === '--dist') out.dist = argv[++i] ?? '';
    else throw new Error(`unknown argument: ${argv[i]}`);
  }
  if (!/^\d+\.\d+\.\d+([-+][0-9A-Za-z.-]+)?$/.test(out.version)) {
    throw new Error('--version must be semver (e.g. 0.1.25)');
  }
  if (!out.dist) throw new Error('--dist is required');
  return out;
}

function writeJson(path, value) {
  writeFileSync(path, JSON.stringify(value, null, 2) + '\n');
}

export function prepare({ version, dist, root = NPM_ROOT, license = resolve(root, '..', 'LICENSE') }) {
  if (!existsSync(license)) throw new Error(`LICENSE not found: ${license}`);
  const published = [];
  for (const p of PLATFORMS) {
    const pkgDir = join(root, p.dir);
    const pkgPath = join(pkgDir, 'package.json');
    const pkg = JSON.parse(readFileSync(pkgPath, 'utf8'));
    pkg.version = version;
    pkg.repository = { type: 'git', url: REPO_URL };
    const src = join(dist, p.sub, p.bin);
    const binDir = join(pkgDir, 'bin');
    rmSync(binDir, { recursive: true, force: true });
    if (!existsSync(src)) {
      // 这一平台没有产物（例如 Windows 构建失败）：不发布它的包，也不写进 launcher 依赖
      writeJson(pkgPath, pkg);
      continue;
    }
    mkdirSync(binDir, { recursive: true });
    const dst = join(binDir, p.bin);
    copyFileSync(src, dst);
    if (p.executable) chmodSync(dst, 0o755);
    copyFileSync(license, join(pkgDir, 'LICENSE'));
    writeJson(pkgPath, pkg);
    published.push({ dir: p.dir, name: pkg.name, version });
  }
  const cliDir = join(root, 'cli');
  const cliPkgPath = join(cliDir, 'package.json');
  const cliPkg = JSON.parse(readFileSync(cliPkgPath, 'utf8'));
  cliPkg.version = version;
  cliPkg.repository = { type: 'git', url: REPO_URL };
  cliPkg.optionalDependencies = {};
  for (const p of published) cliPkg.optionalDependencies[p.name] = version;
  copyFileSync(license, join(cliDir, 'LICENSE'));
  writeJson(cliPkgPath, cliPkg);
  return { cli: { name: cliPkg.name, version }, platforms: published };
}

function main() {
  const args = parseArgs(process.argv.slice(2));
  const result = prepare({ version: args.version, dist: resolve(args.dist) });
  console.log(JSON.stringify(result, null, 2));
}

if (process.argv[1] && resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(); } catch (err) { console.error(`prepare: ${err.message}`); process.exit(1); }
}
