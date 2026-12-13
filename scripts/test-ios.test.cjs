// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the simulator is booted and
// awaited before any test, unit tests run once, and only the UI test target is retried.
const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const realScript = path.join(__dirname, 'test-ios');
const realProject = path.join(__dirname, '..', 'ios', 'project.yml');
const realResolved = path.join(__dirname, '..', 'ios', 'Package.resolved');

// What `xcresulttool get test-results tests` prints for a UI run in which testFlaky failed once and then passed.
const RESULTS = JSON.stringify({
  testNodes: [{ nodeType: 'Test Plan', children: [{ nodeType: 'Test Suite', name: 'S', children: [
    { nodeType: 'Test Case', name: 'testSteady()', result: 'Passed' },
    { nodeType: 'Test Case', name: 'testFlaky()', result: 'Passed', children: [
      { nodeType: 'Repetition', name: 'First Run', result: 'Failed' },
      { nodeType: 'Repetition', name: 'Retry 1', result: 'Passed' },
    ] },
  ] }] }],
});

function run(uiFailsTwice, withRetry = false) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'test-ios-'));
  // Run a copy of the script in a root of its own, so its rm -rf of ios/build never touches the checkout's.
  fs.mkdirSync(path.join(dir, 'root', 'scripts'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'root', 'ios'));
  const script = path.join(dir, 'root', 'scripts', 'test-ios');
  fs.copyFileSync(realScript, script);
  fs.copyFileSync(realProject, path.join(dir, 'root', 'ios', 'project.yml'));
  fs.copyFileSync(realResolved, path.join(dir, 'root', 'ios', 'Package.resolved'));
  // A stand-in project generator: the test is of how the script drives xcodebuild, not of XcodeGen.
  fs.writeFileSync(path.join(dir, 'root', 'scripts', 'generate-ios-project'), '#!/bin/bash\nexit 0\n', { mode: 0o755 });
  const results = path.join(dir, 'results.json');
  fs.writeFileSync(results, withRetry ? RESULTS : '{}');
  const calls = path.join(dir, 'calls.log');
  // A stand-in Release launch check, as in scripts/test-test-ios: that script covers when test-ios runs it.
  fs.writeFileSync(path.join(dir, 'root', 'scripts', 'check-ios-launch'), `#!/bin/bash\necho "check-ios-launch $*" >> "${calls}"\n`, { mode: 0o755 });
  const write = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  write('xcodegen', 'echo 2.44.1');
  write('xcodebuild', `echo "xcodebuild $*" >> "${calls}"
if [ "$1" = test-without-building ] && [[ "$*" == *-only-testing:PillarUITests* ]] && [ "${uiFailsTwice}" = 1 ]; then exit 65; fi`);
  write('xcrun', `echo "xcrun $*" >> "${calls}"
case "$*" in
  *--show-sdk-version*) echo 27.1 ;;
  "simctl list devices available -j") echo '{"devices":{}}' ;;
  "simctl list runtimes available -j") echo '{"runtimes":[{"platform":"iOS","isAvailable":true,"version":"27.1","identifier":"rt.iOS-27-1","supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone"}]}]}' ;;
  "simctl create"*) echo FAKE-UDID ;;
  "xcresulttool get test-results tests"*) cat "${results}" ;;
  "simctl bootstatus"*) echo "booted" >> "${calls}" ;;
esac
exit 0`);
  const result = spawnSync('bash', [script], {
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, CI: '', PILLAR_FETCH_XCODEGEN: '0' },
    encoding: 'utf8',
  });
  const log = fs.readFileSync(calls, 'utf8').split('\n').filter(Boolean);
  fs.rmSync(dir, { recursive: true, force: true });
  return { result, log };
}

test('waits for the simulator to boot before building and testing', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  assert.ok(boot >= 0, 'bootstatus was not called');
  assert.ok(boot < build, 'bootstatus must come before the first xcodebuild');
});

test('unit tests run once, without a retry, and UI tests get one retry', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const unit = log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-skip-testing:PillarUITests'));
  const ui = log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-only-testing:PillarUITests'));
  assert.strictEqual(unit.length, 1);
  assert.ok(!unit[0].includes('-retry-tests-on-failure'), 'unit tests must not be retried');
  assert.strictEqual(ui.length, 1);
  assert.ok(ui[0].includes('-retry-tests-on-failure'));
  assert.ok(ui[0].includes('-test-iterations 2'), 'exactly one retry');
});

test('a UI test that fails after its retry fails the run', () => {
  const { result } = run(1);
  assert.notStrictEqual(result.status, 0);
});

test('says which UI tests ran again, and not the ones that passed first time', () => {
  const { result } = run(0, true);
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes('UI tests that ran again after a failure: testFlaky()'), result.stderr);
  assert.ok(!result.stderr.includes('testSteady'), 'a test that passed first time was named');
});

test('says which UI tests ran again even when one fails both runs, and still fails', () => {
  const { result } = run(1, true);
  assert.notStrictEqual(result.status, 0);
  assert.ok(result.stderr.includes('UI tests that ran again after a failure: testFlaky()'), result.stderr);
});

test('leaves the checkout\'s own ios/build alone', () => {
  // A fake result bundle, which the script deletes if it runs in the checkout.
  const bundle = path.join(__dirname, '..', 'ios', 'build', 'TestResults.xcresult');
  const marker = path.join(bundle, 'marker');
  const existed = fs.existsSync(bundle);
  fs.mkdirSync(bundle, { recursive: true });
  fs.writeFileSync(marker, 'keep');
  try {
    run(0);
    assert.strictEqual(fs.readFileSync(marker, 'utf8'), 'keep');
  } finally {
    fs.rmSync(existed ? marker : bundle, { recursive: true, force: true });
  }
});
