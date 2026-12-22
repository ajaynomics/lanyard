import assert from 'node:assert/strict';
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { chromiumArgs, prepareProfile } from '../guest/server.js';

const AGENT = join(dirname(fileURLToPath(import.meta.url)), '..');

function tempProfile(t) {
  const dir = mkdtempSync(join(tmpdir(), 'chromium-args-'));
  t.after(() => rmSync(dir, { recursive: true, force: true }));
  return dir;
}

// The environment once turned the sandbox off; now only cdp.mjs's --no-sandbox
// does, through chromiumArgs({ noSandbox }). This sets the old name, to show it is ignored.
function withOldSetting(fn) {
  const had = Object.prototype.hasOwnProperty.call(process.env, 'PI_DESKTOP_NO_SANDBOX');
  const previous = process.env.PI_DESKTOP_NO_SANDBOX;
  process.env.PI_DESKTOP_NO_SANDBOX = '1';
  try {
    return fn();
  } finally {
    if (had) process.env.PI_DESKTOP_NO_SANDBOX = previous;
    else delete process.env.PI_DESKTOP_NO_SANDBOX;
  }
}

const desktopArgs = (profileDir, { noSandbox = false } = {}) => [
  `--user-data-dir=${profileDir}`,
  '--window-size=1280,800',
  '--window-position=0,0',
  '--no-first-run',
  '--no-default-browser-check',
  '--disable-default-apps',
  '--disable-dev-shm-usage',
  '--use-angle=gl-egl',
  '--disable-gpu-shader-disk-cache',
  '--disk-cache-size=104857600',
  '--hide-crash-restore-bubble',
  '--disable-features=PersistentHistograms',
  ...(noSandbox ? ['--no-sandbox'] : []),
];

// WebGL on the screen: SwiftShader fails on the Alpine Sprite image (Vulkan -7),
// so ANGLE draws through EGL instead, one flag for every image, and the GPU is no longer turned off.
test('the screen\'s Chromium draws through ANGLE on EGL and does not turn the GPU off', (t) => {
  const args = chromiumArgs({ profileDir: tempProfile(t) });
  assert.ok(args.includes('--use-angle=gl-egl'));
  assert.ok(!args.includes('--disable-gpu'));
  assert.equal(args.filter((arg) => arg.startsWith('--use-angle=') || arg.startsWith('--use-gl=')).length, 1, 'one GL choice, no fallback');
  assert.ok(!args.some((arg) => /swiftshader/i.test(arg)));
  assert.ok(args.includes('--disable-gpu-shader-disk-cache'), 'the shader cache stays off (aports MR !108402)');
});

test('a returning Chromium profile starts without a command-line startup override', (t) => {
  const profileDir = tempProfile(t);
  mkdirSync(join(profileDir, 'Default'));
  writeFileSync(join(profileDir, 'Default', 'Preferences'), JSON.stringify({ session: { restore_on_startup: 1 } }));
  const { restore } = prepareProfile(profileDir);
  assert.deepEqual(chromiumArgs({ profileDir, restore }), desktopArgs(profileDir, { noSandbox: false }));
  assert.deepEqual(chromiumArgs({ profileDir, restore, noSandbox: true }), desktopArgs(profileDir, { noSandbox: true }));
});

test('a new Chromium profile starts on about:blank', (t) => {
  const profileDir = tempProfile(t);
  const { restore } = prepareProfile(profileDir);
  assert.deepEqual(chromiumArgs({ profileDir, restore }), [...desktopArgs(profileDir, { noSandbox: false }), 'about:blank']);
  assert.deepEqual(chromiumArgs({ profileDir, restore, noSandbox: true }), [...desktopArgs(profileDir, { noSandbox: true }), 'about:blank']);
});

test('no setting in the environment turns Chromium\'s sandbox off', (t) => {
  const profileDir = tempProfile(t);
  const { restore } = prepareProfile(profileDir);
  withOldSetting(() => {
    assert.deepEqual(chromiumArgs({ profileDir, restore }), [...desktopArgs(profileDir, { noSandbox: false }), 'about:blank']);
  });
});

// The screen's Chromium loads no extension of ours: the one that drew codes as dots is gone.
test('chromiumArgs loads no extension', (t) => {
  const profileDir = tempProfile(t);
  const { restore } = prepareProfile(profileDir);
  assert.ok(!chromiumArgs({ profileDir, restore }).some(flag => flag.startsWith('--load-extension')));
});

test('Chromium managed policy blocks chrome://extensions and does not block sideloaded extensions', () => {
  const agentPolicy = JSON.parse(readFileSync(join(AGENT, 'guest/chromium-policy.json'), 'utf8'));
  assert.ok(Array.isArray(agentPolicy.URLBlocklist) && agentPolicy.URLBlocklist.includes('chrome://extensions'));
  assert.equal(Object.hasOwn(agentPolicy, 'ExtensionInstallBlocklist'), false);
  assert.equal(Object.hasOwn(agentPolicy, 'ExtensionSettings'), false);
});

// Its metrics kept on disk (BrowserMetrics/*.pma in the profile) are for an
// upload this computer never makes. One whose screen died left 16.6 GB of
// them and crash files: none is kept.
test('Chromium keeps no metrics files in its profile', () => {
  const args = chromiumArgs({ profileDir: '/tmp/profile', restore: true });
  const features = args.filter(arg => arg.startsWith('--disable-features='));
  assert.deepEqual(features, ['--disable-features=PersistentHistograms'], 'one list, since Chromium reads only the last');
});
