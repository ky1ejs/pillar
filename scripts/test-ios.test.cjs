// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the tests are built before the
// simulator boots, the boot is awaited before any test, unit tests run once, only the UI test target is retried,
// neither test run collects diagnostics, the UI tests run on clones of the simulator only when asked, and
// the launch check's Release build starts in the background before the Debug build.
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

// What `simctl --set testing list devices -j` prints with clones left behind: two of the simulator "Pillar Tests", one
// of a simulator whose name only ends the same way, and a device that is no clone.
const CLONES = JSON.stringify({
  devices: { 'rt.iOS-27-1': [
    { name: 'Clone 1 of Pillar Tests', udid: 'CLONE-1' },
    { name: 'Clone 2 of Pillar Tests', udid: 'CLONE-2' },
    { name: 'Clone 1 of Other Pillar Tests', udid: 'OTHER-CLONE' },
    { name: 'Clone of Pillar Tests', udid: 'NOT-NUMBERED' },
    { name: 'Pillar Tests', udid: 'NOT-A-CLONE' },
  ] },
});

// env: variables for the run, over the defaults below. clones: what the parallel testing device set holds.
function run(uiFailsTwice, withRetry = false, withAttachment = false, { env = {}, clones = '{"devices":{}}' } = {}) {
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
  const cloneList = path.join(dir, 'clones.json');
  fs.writeFileSync(cloneList, clones);
  const calls = path.join(dir, 'calls.log');
  fs.writeFileSync(calls, '');
  // Every other script test-ios can call (the project generator, the generated API check, the Release launch
  // check and any it gains later) is a stand-in that records its call and passes. These tests are of how test-ios
  // drives simctl and xcodebuild; each of those scripts has its own test.
  for (const name of otherScripts()) {
    const standIn = path.join(dir, 'root', 'scripts', name);
    fs.mkdirSync(path.dirname(standIn), { recursive: true });
    fs.writeFileSync(standIn, `#!/bin/bash\necho "${name} $*" >> "${calls}"\n`, { mode: 0o755 });
  }
  const write = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  write('xcodegen', 'echo 2.44.1');
  write('xcodebuild', `echo "xcodebuild $*" >> "${calls}"
if [ "$1" = test-without-building ] && [[ "$*" == *-only-testing:PillarUITests* ]] && [ "${uiFailsTwice}" = 1 ]; then exit 65; fi`);
  write('xcrun', `echo "xcrun $*" >> "${calls}"
case "$*" in
  *--show-sdk-version*) echo 27.1 ;;
  "simctl list devices available -j") echo '{"devices":{}}' ;;
  "simctl --set testing list devices -j") cat "${cloneList}" ;;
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
  "simctl bootstatus"*) echo "booted" >> "${calls}" ;;
esac
exit 0`);
  // Off CI and with no worker count unless the test gives one, whatever the machine running these tests sets.
  const result = spawnSync('bash', [script], {
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, CI: '', PILLAR_FETCH_XCODEGEN: '0', PILLAR_UI_TEST_WORKERS: '', ...env },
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

const unitRuns = (log) => log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-skip-testing:PillarUITests'));
const uiRuns = (log) => log.filter((l) => l.startsWith('xcodebuild test-without-building') && l.includes('-only-testing:PillarUITests'));
// Whether the simulator was shut down before the launch check, which needs it booted. The script also shuts down the
// simulator it made as it ends, after the launch check, whatever the UI tests ran on.
const shutDownBeforeTheLaunch = (log) => {
  const shutdown = log.indexOf('xcrun simctl shutdown FAKE-UDID');
  return shutdown >= 0 && shutdown < log.indexOf('check-ios-launch FAKE-UDID');
};

test('unit tests run once, without a retry, UI tests get one retry, and neither collects diagnostics', () => {
  const { result, log } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  const unit = unitRuns(log);
  const ui = uiRuns(log);
  assert.strictEqual(unit.length, 1);
  assert.ok(!unit[0].includes('-retry-tests-on-failure'), 'unit tests must not be retried');
  // PILLAR-110: a passing unit-test run waited 10 minutes for diagnostics that never came.
  assert.ok(unit[0].includes('-collect-test-diagnostics never'), 'unit tests must not wait to collect diagnostics');
  assert.strictEqual(ui.length, 1);
  assert.ok(ui[0].includes('-retry-tests-on-failure'));
  // Decision 0101: every CI run with a failed UI test waited 10 minutes for them after the last test.
  assert.ok(ui[0].includes('-collect-test-diagnostics never'), 'UI tests must not wait to collect diagnostics');
  assert.ok(ui[0].includes('-test-iterations 2'), 'exactly one retry');
});

test('unless asked, the UI tests run on the one simulator, which stays booted, on CI too', () => {
  for (const env of [{}, { CI: 'true' }]) {
    const { result, log } = run(0, false, false, { env });
    assert.strictEqual(result.status, 0, result.stderr);
    const ui = uiRuns(log);
    assert.ok(ui[0].includes('-parallel-testing-enabled NO'), ui[0]);
    assert.ok(!ui[0].includes('-parallel-testing-worker-count'), ui[0]);
    assert.ok(!shutDownBeforeTheLaunch(log), 'the simulator was shut down for a run with no clones');
    assert.ok(!log.some((l) => l.startsWith('xcrun simctl --set testing')), 'a run with no clones looked for clones to delete');
    // How long they took, and how much room the machine had left while they ran.
    assert.ok(/test-ios: UI tests took \d+ s \(lowest memory free /.test(result.stderr), result.stderr);
  }
});

test('with PILLAR_UI_TEST_WORKERS=2 the UI tests run on two clones of the simulator, which is shut down for them', () => {
  const { result, log } = run(0, false, false, { env: { PILLAR_UI_TEST_WORKERS: '2' } });
  assert.strictEqual(result.status, 0, result.stderr);
  const ui = uiRuns(log);
  assert.strictEqual(ui.length, 1);
  assert.ok(ui[0].includes('-parallel-testing-enabled YES -parallel-testing-worker-count 2'), ui[0]);
  assert.ok(ui[0].includes('-retry-tests-on-failure') && ui[0].includes('-collect-test-diagnostics never'), ui[0]);
  // The unit tests keep the one simulator, booted: only the UI tests' run names the clones.
  assert.ok(!unitRuns(log)[0].includes('-parallel-testing'), unitRuns(log)[0]);
  const shutdown = log.indexOf('xcrun simctl shutdown FAKE-UDID');
  const unitAt = log.indexOf(unitRuns(log)[0]);
  const uiAt = log.indexOf(ui[0]);
  const launch = log.indexOf('check-ios-launch FAKE-UDID');
  assert.ok(shutdown >= 0, log.join('\n'));
  assert.ok(unitAt < shutdown && shutdown < uiAt, 'the simulator is shut down after the unit tests and before the UI tests');
  assert.ok(uiAt < launch, 'the launch check, which boots the simulator again, comes after the UI tests');
  assert.ok(/test-ios: UI tests took \d+ s on 2 clones \(lowest memory free /.test(result.stderr), result.stderr);
});

test('PILLAR_UI_TEST_WORKERS sets the number of clones, on CI and off it', () => {
  const four = run(0, false, false, { env: { CI: 'true', PILLAR_UI_TEST_WORKERS: '4' } });
  assert.strictEqual(four.result.status, 0, four.result.stderr);
  assert.ok(uiRuns(four.log)[0].includes('-parallel-testing-enabled YES -parallel-testing-worker-count 4'), uiRuns(four.log)[0]);
  const one = run(0, false, false, { env: { CI: 'true', PILLAR_UI_TEST_WORKERS: '1' } });
  assert.strictEqual(one.result.status, 0, one.result.stderr);
  assert.ok(uiRuns(one.log)[0].includes('-parallel-testing-enabled NO'), uiRuns(one.log)[0]);
  assert.ok(!shutDownBeforeTheLaunch(one.log), 'one worker still shut the simulator down');
  const local = run(0, false, false, { env: { PILLAR_UI_TEST_WORKERS: '3' } });
  assert.strictEqual(local.result.status, 0, local.result.stderr);
  assert.ok(uiRuns(local.log)[0].includes('-parallel-testing-enabled YES -parallel-testing-worker-count 3'), uiRuns(local.log)[0]);
});

test('a PILLAR_UI_TEST_WORKERS that is no count from 1 up stops the run before anything is built', () => {
  for (const workers of ['0', 'three', '-1', '2.5', '03']) {
    const { result, log } = run(0, false, false, { env: { PILLAR_UI_TEST_WORKERS: workers } });
    assert.strictEqual(result.status, 1, `${workers}: ${result.stderr}`);
    assert.ok(result.stderr.includes('PILLAR_UI_TEST_WORKERS must be a whole number'), result.stderr);
    assert.ok(!log.some((l) => l.startsWith('xcodebuild')), `${workers}: xcodebuild ran`);
  }
});

test('deletes the clones of its own simulator that a stopped UI run left, and no other device', () => {
  const { result, log } = run(1, false, false, { env: { PILLAR_UI_TEST_WORKERS: '2' }, clones: CLONES });
  assert.strictEqual(result.status, 65, result.stderr);
  for (const udid of ['CLONE-1', 'CLONE-2']) {
    const shutdown = log.indexOf(`xcrun simctl --set testing shutdown ${udid}`);
    const deleted = log.indexOf(`xcrun simctl --set testing delete ${udid}`);
    assert.ok(shutdown >= 0 && shutdown < deleted, `${udid} wasn't shut down and then deleted:\n${log.join('\n')}`);
  }
  for (const udid of ['OTHER-CLONE', 'NOT-NUMBERED', 'NOT-A-CLONE']) {
    assert.ok(!log.some((l) => l.includes(udid)), `${udid} was touched:\n${log.join('\n')}`);
  }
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
