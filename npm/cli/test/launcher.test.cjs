const test = require('node:test');
const assert = require('node:assert/strict');
const { platformPackage, binaryName, resolveBinary } = require('../bin/atelier.js');

test('platform package and binary names per platform', () => {
  assert.equal(platformPackage('linux', 'x64'), '@atelier-cj/cli-linux-x64');
  assert.equal(platformPackage('darwin', 'arm64'), '@atelier-cj/cli-darwin-arm64');
  assert.equal(platformPackage('win32', 'x64'), '@atelier-cj/cli-win32-x64');
  assert.equal(binaryName('linux'), 'atelier');
  assert.equal(binaryName('win32'), 'atelier.exe');
});

test('unsupported platform reports published targets', () => {
  assert.throws(
    () => resolveBinary('sunos', 'sparc'),
    /no prebuilt binary for sunos-sparc .*linux-x64, darwin-arm64, win32-x64/,
  );
});
