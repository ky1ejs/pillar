// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the tests are built before the
// simulator boots, the boot is awaited before any test, unit tests run once, only the UI test target is retried, and
// the launch check's Release build starts in the background before the Debug build. With PILLAR_BOOT_FIRST=1 (the Mac
// Studio's order, decision 0053) the boot starts before both builds and is still awaited before any test.
const { test } = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');

const realScripts = __dirname;
const realScript = path.join(realScripts, 'test-ios');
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

// Every executable under the real scripts/, other than test-ios itself, as paths relative to scripts/.
function otherScripts(dir = realScripts, rel = '') {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const name = path.join(rel, entry.name);
    if (entry.isDirectory()) return otherScripts(path.join(dir, entry.name), name);
    if (name === 'test-ios' || (fs.statSync(path.join(dir, entry.name)).mode & 0o111) === 0) return [];
    return [name];
  });
}

// With bootFirst, the run has PILLAR_BOOT_FIRST=1; the stand-in boot ends a second after the tests' build is called,
// and both builds' stand-ins wait up to 10 s for the boot to be called first, so the order of the calls shows whether
// test-ios started the boot without waiting for either build.
function run(uiFailsTwice, withRetry = false, withAttachment = false, bootFirst = false) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'test-ios-'));
  // Run a copy of the script in a root of its own, so its rm -rf of ios/build never touches the checkout's.
  fs.mkdirSync(path.join(dir, 'root', 'scripts'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'root', 'ios'));
  const script = path.join(dir, 'root', 'scripts', 'test-ios');
  fs.copyFileSync(realScript, script);
  fs.copyFileSync(realProject, path.join(dir, 'root', 'ios', 'project.yml'));
  fs.copyFileSync(realResolved, path.join(dir, 'root', 'ios', 'Package.resolved'));
  const results = path.join(dir, 'results.json');
  fs.writeFileSync(results, withRetry ? RESULTS : '{}');
  const calls = path.join(dir, 'calls.log');
  fs.writeFileSync(calls, '');
  // Every other script test-ios can call (the project generator, the generated API check, the Release launch
  // check and any it gains later) is a stand-in that records its call and passes. These tests are of how test-ios
  // drives simctl and xcodebuild; each of those scripts has its own test.
  for (const name of otherScripts()) {
    const standIn = path.join(dir, 'root', 'scripts', name);
    fs.mkdirSync(path.dirname(standIn), { recursive: true });
    const awaitBoot = bootFirst && name === 'check-ios-launch'
      ? `[ "$1" = --build ] && for _ in $(seq 100); do grep -q '^xcrun simctl bootstatus' "${calls}" && break; sleep 0.1; done\n`
      : '';
    fs.writeFileSync(standIn, `#!/bin/bash\n${awaitBoot}echo "${name} $*" >> "${calls}"\n`, { mode: 0o755 });
  }
  const write = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  write('xcodegen', 'echo 2.44.1');
  write('xcodebuild', `if [ "${bootFirst}" = true ] && [ "$1" = build-for-testing ]; then
  for _ in $(seq 100); do grep -q '^xcrun simctl bootstatus' "${calls}" && break; sleep 0.1; done
fi
echo "xcodebuild $*" >> "${calls}"
if [ "$1" = test-without-building ] && [[ "$*" == *-only-testing:PillarUITests* ]] && [ "${uiFailsTwice}" = 1 ]; then exit 65; fi`);
  write('xcrun', `echo "xcrun $*" >> "${calls}"
case "$*" in
  *--show-sdk-version*) echo 27.1 ;;
  "simctl list devices available -j") echo '{"devices":{}}' ;;
  "simctl list runtimes available -j") echo '{"runtimes":[{"platform":"iOS","isAvailable":true,"version":"27.1","identifier":"rt.iOS-27-1","supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone"}]}]}' ;;
  "simctl create"*) echo FAKE-UDID ;;
  "xcresulttool get test-results tests"*) cat "${results}" ;;
  "xcresulttool export attachments"*)
    # Only the UI run's bundle has an attachment, as the cold launch time's is.
    if [ "${withAttachment}" = true ] && [[ "$*" == *UITestResults.xcresult* ]]; then
      out="\${@: -1}"
      echo "cold launch 123 ms" > "\$out/a.txt"
      echo '[{"testIdentifier":"InboxTests/testCold()","attachments":[{"exportedFileName":"a.txt"},{"exportedFileName":"b.png"}]}]' > "\$out/manifest.json"
    fi ;;
  "simctl bootstatus"*)
    if [ "${bootFirst}" = true ]; then
      for _ in $(seq 100); do grep -q '^xcodebuild build-for-testing' "${calls}" && break; sleep 0.1; done
      sleep 1
    fi
    echo "booted" >> "${calls}" ;;
esac
exit 0`);
  const result = spawnSync('bash', [script], {
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, CI: '', PILLAR_FETCH_XCODEGEN: '0',
      PILLAR_BOOT_FIRST: bootFirst ? '1' : '' },
    encoding: 'utf8',
  });
  const log = fs.readFileSync(calls, 'utf8').split('\n').filter(Boolean);
  fs.rmSync(dir, { recursive: true, force: true });
  // A call to a script the root has no stand-in for: name it, rather than fail later on what the run didn't do.
  const missing = result.stderr.match(/\/root\/scripts\/(\S+?):(?: line \d+:)? No such file or directory/);
  if (missing) {
    throw new Error(`test-ios called scripts/${missing[1]}, which is not in scripts/, so the test has no stand-in for it:\n${result.stderr}`);
  }
  return { result, log };
}

test('builds before booting the simulator, and waits for the boot before any test', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const firstTest = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
  assert.ok(boot >= 0, 'bootstatus was not called');
  assert.ok(build >= 0 && firstTest >= 0, log.join('\n'));
  // A booted simulator slows CI's build about threefold (PILLAR-111), and no test may start on one still booting.
  assert.ok(build < boot, 'the build must come before the simulator boots');
  assert.ok(boot < firstTest, 'bootstatus must come before the first test');
});

test('with PILLAR_BOOT_FIRST=1, starts the boot before both builds, and waits for it before any test', () => {
  const { result, log } = run(0, false, false, true);
  assert.strictEqual(result.status, 0, result.stderr);
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const booted = log.indexOf('booted');
  const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const release = log.findIndex((l) => l.startsWith('check-ios-launch --build'));
  const firstTest = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
  assert.ok(boot >= 0 && booted >= 0 && build >= 0 && release >= 0 && firstTest >= 0, log.join('\n'));
  assert.strictEqual(log.filter((l) => l.startsWith('xcrun simctl bootstatus')).length, 1, 'one boot');
  assert.ok(boot < build, 'the boot must start before the tests\' build');
  assert.ok(boot < release, 'the boot must start before the background Release build');
  assert.ok(build < booted, 'the stand-in boot must end after the build, or this proves nothing');
  assert.ok(booted < firstTest, 'no test may start before the boot has finished');
  assert.match(result.stderr, /test-ios: built for testing in \d+ s/);
  assert.match(result.stderr, /test-ios: waited \d+ s for the boot after the build/);
});

test('unit tests run once, without a retry, and UI tests get one retry', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const unit = log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-skip-testing:PillarUITests'));
  const ui = log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-only-testing:PillarUITests'));
  assert.strictEqual(unit.length, 1);
  assert.ok(!unit[0].includes('-retry-tests-on-failure'), 'unit tests must not be retried');
  // PILLAR-110: a passing unit-test run waited 10 minutes for diagnostics that never came.
  assert.ok(unit[0].includes('-collect-test-diagnostics never'), 'unit tests must not wait to collect diagnostics');
  assert.strictEqual(ui.length, 1);
  assert.ok(ui[0].includes('-retry-tests-on-failure'));
  assert.ok(!ui[0].includes('-collect-test-diagnostics'), 'UI tests keep the default');
  assert.ok(ui[0].includes('-test-iterations 2'), 'exactly one retry');
});

test('builds the Release launch check in the background from before the Debug build, and launches it after the tests', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  // The stand-in prints no hash for --inputs, so test-ios passes one that matches nothing.
  const inputs = log.indexOf('check-ios-launch --inputs');
  const generate = log.findIndex((l) => l.startsWith('generate-ios-project'));
  const build = log.indexOf('check-ios-launch --build --generated unknown');
  const ui = log.findIndex((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-only-testing:PillarUITests'));
  const launch = log.indexOf('check-ios-launch FAKE-UDID');
  assert.ok(inputs >= 0 && generate >= 0 && debug >= 0 && build >= 0 && ui >= 0 && launch >= 0, log.join('\n'));
  assert.ok(inputs < generate, 'the inputs must be hashed before the project is generated from them');
  // Beside the Debug build, before the simulator boots, it has cores to spare (PILLAR-111).
  assert.ok(build < debug, 'the Release build must start before the Debug build, so it runs beside it');
  assert.ok(ui < launch && build < launch, 'the launch must come after the UI tests and the background build');
  assert.strictEqual(log.filter((l) => l.startsWith('check-ios-launch')).length, 3, 'one hash, one background build and one launch');
  assert.strictEqual(log.filter((l) => l.startsWith('generate-ios-project')).length, 1, 'the project is generated once');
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

test('prints a UI test\'s text attachments, from the UI run\'s bundle, when the run passes', () => {
  const { result } = run(0, true, true);
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes('test-ios: InboxTests/testCold(): cold launch 123 ms'), result.stderr);
  assert.ok(!result.stderr.includes('b.png'), 'a screenshot was printed');
});

test('prints the text attachments when a UI test fails after its retry, and still fails with its status', () => {
  const { result, log } = run(1, true, true);
  assert.strictEqual(result.status, 65, result.stderr);
  assert.ok(result.stderr.includes('test-ios: InboxTests/testCold(): cold launch 123 ms'), result.stderr);
  assert.ok(!log.includes('check-ios-launch FAKE-UDID'), 'a failed run still launched the Release build');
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
