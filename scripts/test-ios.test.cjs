// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the tests are built before the
// simulator boots, the boot is awaited before any test, each mode builds from its own scheme, unit tests run once, only the UI test target is retried,
// neither test run collects diagnostics, the UI tests run on clones of the simulator only when asked,
// the launch check's Release build starts in the background before the Debug build, what --no-ui, --ui-only and
// --ui-and-launch each run (only no mode and --ui-and-launch launch the Release build, and a failed launch fails
// --ui-and-launch), that only the UI tests have a time limit per test, and that a UI run logs each test as it finishes, in
// both forms of xcodebuild's lines; and what the run reports about itself (PILLAR-339): each unit test from Swift
// Testing's and XCTest's lines, each test bundle, the slowest tests, the bundles a result bundle holds, the phases and
// the settings of its own limits. scripts/test-test-ios checks that those lines come while xcodebuild runs, and the
// unit tests' allowance and the run's time limit.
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

// env: variables for the run, over the defaults below. clones: what the parallel testing device set holds. args: the
// script's arguments. uiLines: what the UI tests' xcodebuild prints. exits: the status a call of a stand-in for another
// script exits with, by the call as it is logged, such as { 'check-ios-launch FAKE-UDID': 1 }; 0 for the rest.
function run(uiFailsTwice, withRetry = false, withAttachment = false, { env = {}, clones = '{"devices":{}}', args = [], uiLines = '', tests = null, summary = '', exits = {} } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'test-ios-'));
  // Run a copy of the script in a root of its own, so its rm -rf of ios/build never touches the checkout's.
  fs.mkdirSync(path.join(dir, 'root', 'scripts'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'root', 'ios'));
  const script = path.join(dir, 'root', 'scripts', 'test-ios');
  fs.copyFileSync(realScript, script);
  fs.copyFileSync(realProject, path.join(dir, 'root', 'ios', 'project.yml'));
  fs.copyFileSync(realResolved, path.join(dir, 'root', 'ios', 'Package.resolved'));
  const results = path.join(dir, 'results.json');
  fs.writeFileSync(results, tests ?? (withRetry ? RESULTS : '{}'));
  const summaryFile = path.join(dir, 'summary.json');
  fs.writeFileSync(summaryFile, summary);
  const cloneList = path.join(dir, 'clones.json');
  fs.writeFileSync(cloneList, clones);
  const calls = path.join(dir, 'calls.log');
  fs.writeFileSync(calls, '');
  const uiOutput = path.join(dir, 'ui-output.txt');
  fs.writeFileSync(uiOutput, uiLines);
  // Every other script test-ios can call (the project generator, the generated API check, the Release launch
  // check and any it gains later) is a stand-in that records its call and passes, unless exits says otherwise. These
  // tests are of how test-ios drives simctl and xcodebuild; each of those scripts has its own test.
  for (const name of otherScripts()) {
    const standIn = path.join(dir, 'root', 'scripts', name);
    fs.mkdirSync(path.dirname(standIn), { recursive: true });
    const failing = Object.entries(exits).filter(([call]) => call === name || call.startsWith(`${name} `))
      .map(([call, status]) => `[ "${name} $*" != "${call}" ] || exit ${status}\n`).join('');
    fs.writeFileSync(standIn, `#!/bin/bash\necho "${name} $*" >> "${calls}"\n${failing}`, { mode: 0o755 });
  }
  const write = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  write('xcodegen', 'echo 2.44.1');
  write('xcodebuild', `echo "xcodebuild $*" >> "${calls}"
# A test run writes its result bundle, whole with its Info.plist, as the real one does when it ends.
for ((i = 1; i < $#; i++)); do [ "\${!i}" = -resultBundlePath ] && { j=$((i + 1)); mkdir -p "\${!j}"; echo plist > "\${!j}/Info.plist"; }; done
if [ "$1" = test-without-building ]; then cat "${uiOutput}"; fi
if [ "$1" = test-without-building ] && [[ "$*" == *-only-testing:PillarUITests* ]] && [ "${uiFailsTwice}" = 1 ]; then exit 65; fi`);
  write('xcrun', `echo "xcrun $*" >> "${calls}"
case "$*" in
  *--show-sdk-version*) echo 27.1 ;;
  "simctl list devices available -j") echo '{"devices":{}}' ;;
  "simctl --set testing list devices -j") cat "${cloneList}" ;;
  "simctl list runtimes -j") echo '{"runtimes":[{"platform":"iOS","isAvailable":true,"version":"27.1","name":"iOS 27.1","identifier":"rt.iOS-27-1","supportedDeviceTypes":[{"productFamily":"iPhone","name":"iPhone 18 Pro","identifier":"dt.iPhone-18-Pro"}]}]}' ;;
  "simctl create"*) echo FAKE-UDID ;;
  "xcresulttool get test-results tests"*) cat "${results}" ;;
  "xcresulttool get test-results summary"*) cat "${summaryFile}" ;;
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
  const result = spawnSync('bash', [script, ...args], {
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

// Whether every xcodebuild action of a run is from the scheme named.
const allFromScheme = (log, scheme) => log.filter((l) => l.startsWith('xcodebuild ')).every((l) => l.includes(` -scheme ${scheme} `));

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
  // With no mode, the Pillar scheme, which has both test targets.
  assert.ok(allFromScheme(log, 'Pillar'), log.join('\n'));
});

// The warning check's call: the last one, which names the test result bundles.
const warningCheck = (log) => log.filter((l) => l.startsWith('check-ios-warnings') && l.includes('--results')).pop() || '';

test('--no-ui builds, runs the modules\' and unit tests, and no UI tests, Release build, launch check or paste grant', () => {
  // Two workers asked for, which --no-ui ignores: it has no UI tests to clone the simulator for.
  const { result, log } = run(0, false, false, { args: ['--no-ui'], env: { PILLAR_UI_TEST_WORKERS: '2' } });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(log.some((l) => l.startsWith('generate-api --check-hashes')), log.join('\n'));
  assert.strictEqual(log.filter((l) => l.startsWith('generate-ios-project')).length, 1, log.join('\n'));
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const unit = unitRuns(log);
  assert.ok(debug >= 0 && debug < boot, log.join('\n'));
  assert.strictEqual(unit.length, 1, log.join('\n'));
  assert.ok(unit[0].includes('-collect-test-diagnostics never') && !unit[0].includes('-retry-tests-on-failure'), unit[0]);
  assert.ok(boot < log.indexOf(unit[0]), log.join('\n'));
  // A pull request's job builds no Release app and launches nothing: TestFlight's release run does (decision 0168).
  assert.ok(!log.some((l) => l.startsWith('check-ios-launch')), `the launch check, its build or its hash ran: ${log.join('\n')}`);
  assert.ok(!/phase: (Release build|waiting for the background Release build|launch check) /.test(result.stderr), result.stderr);
  // Only the UI tests read the pasteboard.
  assert.ok(!log.some((l) => l.startsWith('xcrun simctl privacy')), `it granted a permission: ${log.join('\n')}`);
  // The scheme with only the unit tests, so the build makes no UI test bundle (decision 0153).
  assert.ok(allFromScheme(log, 'Pillar-NoUI'), log.join('\n'));
  assert.strictEqual(uiRuns(log).length, 0, 'a UI test run started');
  assert.ok(!log.some((l) => l.includes('-parallel-testing')), 'xcodebuild was asked for clones');
  assert.ok(!log.some((l) => l.startsWith('xcrun simctl --set testing')), 'it looked for clones');
  assert.ok(!result.stderr.includes('UI tests took'), 'the host sampler ran');
  // The Release build's log, an earlier run's if there is one, isn't read, and the warned files' list isn't rewritten
  // without it, which would drop a file only the Release build warned about.
  const check = warningCheck(log);
  assert.ok(check.includes('build-for-testing.log') && check.includes('modules-build.log'), check);
  assert.ok(!check.includes('LaunchCheck/build.log'), check);
  assert.ok(check.includes('TestResults.xcresult') && !check.includes('UITestResults.xcresult'), check);
  assert.ok(check.includes('--touched') && !check.includes('warned-files.txt'), check);
  assert.ok(log.indexOf(check) > log.indexOf(unit[0]), 'the warning check came before the unit tests');
  const exported = log.filter((l) => l.startsWith('xcrun xcresulttool export attachments'));
  assert.ok(exported.length === 1 && exported[0].includes('/TestResults.xcresult'), exported.join('\n'));
  assert.ok(result.stderr.includes('test-ios: passed'), result.stderr);
});

test('--ui-and-launch builds with the Release build beside it, runs the UI tests, then launches it, with no unit tests', () => {
  const { result, log } = run(0, false, false, { args: ['--ui-and-launch'] });
  assert.strictEqual(result.status, 0, result.stderr);
  const inputs = log.indexOf('check-ios-launch --inputs');
  const generate = log.findIndex((l) => l.startsWith('generate-ios-project'));
  const release = log.indexOf('check-ios-launch --build --generated unknown');
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const ui = uiRuns(log);
  const launch = log.indexOf('check-ios-launch FAKE-UDID');
  assert.strictEqual(ui.length, 1, log.join('\n'));
  assert.ok(inputs >= 0 && inputs < generate, log.join('\n'));
  // The background build races the tests' build to the log, so it is held only to what test-ios orders: started
  // before the tests' build, and ended before the launch, which waits for it.
  const started = result.stderr.indexOf('building the Release launch check in the background');
  assert.ok(started >= 0 && started < result.stderr.indexOf('phase: build for testing'), result.stderr);
  assert.ok(release >= 0 && release < launch, log.join('\n'));
  assert.ok(debug >= 0 && debug < boot && boot < log.indexOf(ui[0]), log.join('\n'));
  assert.ok(log.indexOf(ui[0]) < launch, `the launch must come after the UI tests: ${log.join('\n')}`);
  assert.strictEqual(log.filter((l) => l.startsWith('check-ios-launch')).length, 3, 'one hash, one background build and one launch');
  assert.ok(log.includes('xcrun simctl privacy FAKE-UDID grant pasteboard dev.kylejs.pillar'), log.join('\n'));
  // The UI tests as --ui-only runs them, from the scheme with only the UI tests.
  assert.ok(allFromScheme(log, 'Pillar-UIOnly'), log.join('\n'));
  for (const arg of ['-retry-tests-on-failure', '-test-iterations 2', '-collect-test-diagnostics never',
    '-test-timeouts-enabled YES', '-default-test-execution-time-allowance 600']) {
    assert.ok(ui[0].includes(arg), `${arg} missing: ${ui[0]}`);
  }
  assert.strictEqual(unitRuns(log).length, 0, 'unit tests ran');
  assert.ok(!log.some((l) => l.startsWith('test-modules')), log.join('\n'));
  // The Release build's warnings count, as its build ran; the modules' and the unit tests', which didn't run, don't.
  const check = warningCheck(log);
  assert.ok(check.includes('build-for-testing.log') && check.includes('LaunchCheck/build.log'), check);
  assert.ok(check.includes('UITestResults.xcresult') && !check.includes('/TestResults.xcresult'), check);
  assert.ok(!check.includes('modules-build.log') && !check.includes('warned-files.txt'), check);
  assert.ok(log.indexOf(check) > launch, 'the warning check came before the launch');
  // The UI jobs' time limit: testflight.yml's ui-tests job has 45 minutes.
  assert.ok(/test-ios: host: .*; time limit 2400 s/.test(result.stderr), result.stderr);
  for (const name of ['Release build (background)', 'UI tests', 'waiting for the background Release build', 'launch check']) {
    assert.ok(result.stderr.includes(`test-ios: phase: ${name} ended after `), `${name}: ${result.stderr}`);
  }
  assert.ok(result.stderr.includes('test-ios: passed'), result.stderr);
});

test('--ui-and-launch fails when the launch fails, when the Release build fails, and when the UI tests fail', () => {
  // A launch that fails, after UI tests that passed: the run exits with the launch's status and lists its warnings.
  const launch = run(0, false, false, { args: ['--ui-and-launch'], exits: { 'check-ios-launch FAKE-UDID': 1 } });
  assert.strictEqual(launch.result.status, 1, launch.result.stderr);
  assert.ok(launch.log.includes('check-ios-launch FAKE-UDID'), launch.log.join('\n'));
  assert.ok(warningCheck(launch.log), 'a failed launch did not list its warnings');
  assert.ok(!launch.result.stderr.includes('test-ios: passed'), launch.result.stderr);
  // A Release build that fails: the run fails with its status, and nothing is launched.
  const build = run(0, false, false, { args: ['--ui-and-launch'], exits: { 'check-ios-launch --build --generated unknown': 1 } });
  assert.strictEqual(build.result.status, 1, build.result.stderr);
  assert.ok(build.result.stderr.includes('the background Release build failed'), build.result.stderr);
  assert.ok(!build.log.includes('check-ios-launch FAKE-UDID'), build.log.join('\n'));
  // UI tests that fail after their retry: their status, and nothing is launched.
  const ui = run(1, false, false, { args: ['--ui-and-launch'] });
  assert.strictEqual(ui.result.status, 65, ui.result.stderr);
  assert.ok(!ui.log.includes('check-ios-launch FAKE-UDID'), ui.log.join('\n'));
});

test('--ui-only builds and runs the UI tests as today, with no unit tests, Release build or launch check', () => {
  const { result, log } = run(0, false, false, { args: ['--ui-only'] });
  assert.strictEqual(result.status, 0, result.stderr);
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const ui = uiRuns(log);
  assert.ok(debug >= 0 && debug < boot, log.join('\n'));
  assert.strictEqual(ui.length, 1, log.join('\n'));
  assert.ok(boot < log.indexOf(ui[0]), 'the UI tests started before the boot');
  // The scheme with only the UI tests, so the build makes no unit test bundle (decision 0153).
  assert.ok(allFromScheme(log, 'Pillar-UIOnly'), log.join('\n'));
  for (const arg of ['-retry-tests-on-failure', '-test-iterations 2', '-collect-test-diagnostics never', '-parallel-testing-enabled NO']) {
    assert.ok(ui[0].includes(arg), `${arg} missing: ${ui[0]}`);
  }
  assert.strictEqual(unitRuns(log).length, 0, 'unit tests ran');
  assert.ok(!log.some((l) => l.startsWith('check-ios-launch')), `the launch check ran: ${log.join('\n')}`);
  assert.ok(/test-ios: UI tests took \d+ s \(lowest memory free /.test(result.stderr), result.stderr);
  // Only what this run built and ran: no Release build's log and no unit test bundle, which would be an earlier run's.
  const check = warningCheck(log);
  assert.ok(check.includes('build-for-testing.log') && check.includes('UITestResults.xcresult'), check);
  assert.ok(!check.includes('LaunchCheck/build.log'), check);
  assert.ok(!check.includes('/TestResults.xcresult'), check);
  assert.ok(!check.includes('warned-files.txt'), check);
  const exported = log.filter((l) => l.startsWith('xcrun xcresulttool export attachments'));
  assert.ok(exported.length === 1 && exported[0].includes('UITestResults.xcresult'), exported.join('\n'));
  assert.ok(result.stderr.includes('test-ios: passed'), result.stderr);
});

test('--ui-only with PILLAR_UI_TEST_WORKERS=2 runs the UI tests on two clones', () => {
  const { result, log } = run(0, false, false, { args: ['--ui-only'], env: { PILLAR_UI_TEST_WORKERS: '2' } });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(uiRuns(log)[0].includes('-parallel-testing-enabled YES -parallel-testing-worker-count 2'), uiRuns(log)[0]);
  assert.ok(log.includes('xcrun simctl shutdown FAKE-UDID'), log.join('\n'));
});

test('--ui-only fails with the UI tests\' status', () => {
  const { result, log } = run(1, false, false, { args: ['--ui-only'] });
  assert.strictEqual(result.status, 65, result.stderr);
  assert.ok(!log.some((l) => l.startsWith('check-ios-launch')), log.join('\n'));
  assert.ok(warningCheck(log), 'a failed run did not list its warnings');
});

test('an unknown argument, or the two modes together, exits 2 with the usage line before anything runs', () => {
  for (const args of [['--bogus'], ['--no-ui', '--ui-only'], ['--ui-only', '--no-ui'], ['--no-ui', '--no-ui'], ['--no-ui', '--update-packages'],
    ['--ui-only', '--ui-and-launch'], ['--no-ui', '--ui-and-launch']]) {
    const { result, log } = run(0, false, false, { args });
    assert.strictEqual(result.status, 2, `${args}: ${result.stderr}`);
    assert.ok(result.stderr.includes('usage: scripts/test-ios [--no-ui | --ui-only | --ui-and-launch | --update-packages]'), result.stderr);
    assert.deepStrictEqual(log, [], `${args}: something ran`);
  }
});

test('the modules\' tests run once, on the Mac, after the build and before the simulator boots, and not with --ui-only', () => {
  for (const args of [[], ['--no-ui']]) {
    const { result, log } = run(0, false, false, { args });
    assert.strictEqual(result.status, 0, result.stderr);
    assert.strictEqual(log.filter((l) => l.startsWith('test-modules')).length, 1, log.join('\n'));
    const modules = log.findIndex((l) => l.startsWith('test-modules'));
    const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
    const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
    assert.ok(build < modules && modules < boot, log.join('\n'));
    assert.ok(warningCheck(log).includes('modules-build.log'), warningCheck(log));
  }
  const { result, log } = run(0, false, false, { args: ['--ui-only'] });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(!log.some((l) => l.startsWith('test-modules')), log.join('\n'));
  assert.ok(!warningCheck(log).includes('modules-build.log'), warningCheck(log));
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

// The time limit per UI test (decision 0143): XCTest's timeouts on, 600 s by default and at most.
const TIME_LIMIT = ['-test-timeouts-enabled YES', '-default-test-execution-time-allowance 600', '-maximum-test-execution-time-allowance 600'];

test('the UI tests run with a time limit of 600 s per test, and the unit tests and the build without one', () => {
  for (const args of [[], ['--ui-only']]) {
    const { result, log } = run(0, false, false, { args });
    assert.strictEqual(result.status, 0, result.stderr);
    for (const arg of TIME_LIMIT) assert.ok(uiRuns(log)[0].includes(arg), `${args}: ${arg} missing: ${uiRuns(log)[0]}`);
  }
  const { result, log } = run(0, false, false, { args: ['--no-ui'] });
  assert.strictEqual(result.status, 0, result.stderr);
  const others = log.filter((l) => l.startsWith('xcodebuild') && !l.includes('-only-testing:PillarUITests'));
  assert.ok(others.length >= 2, log.join('\n'));
  for (const call of others) assert.ok(!call.includes('timeout') && !call.includes('time-allowance'), call);
});

// xcodebuild's lines for a UI run on one simulator in which testFlaky fails and passes its retry and testHangs goes
// over its time limit, and on clones. The clones' form of the time limit's line is the one-simulator form's, by
// analogy with their other lines: no run here has shown it.
const OVER_REST = "The test may have hung; check Xcode's test report for additional diagnostics. If the test requires additional time, use -[XCTestCase executionTimeAllowance] or one of xcodebuild's command-line overrides.";
const ONE_SIMULATOR = [
  "Test Case '-[PillarUITests.InboxTests testArchive]' started (Iteration 1 of 2).",
  '    t =     1.00s Tear Down',
  "Test Case '-[PillarUITests.InboxTests testArchive]' passed (6.903 seconds).",
  "Test Case '-[PillarUITests.ComposeTests testFlaky]' started (Iteration 1 of 2).",
  "Test Case '-[PillarUITests.ComposeTests testFlaky]' failed (12.000 seconds).",
  "Test Case '-[PillarUITests.ComposeTests testFlaky]' started (Iteration 2 of 2).",
  "Test Case '-[PillarUITests.ComposeTests testFlaky]' passed (10.500 seconds).",
  // A test over its time limit, as a real run printed it: no "failed" line follows.
  "Test Case '-[PillarUITests.SignInTests testHangs]' started (Iteration 1 of 2).",
  `Test Case '-[PillarUITests.SignInTests testHangs]' exceeded execution time allowance of 5 minutes. ${OVER_REST}`,
  'Restarting after unexpected exit, crash, or test timeout; summary will include totals from previous launches.',
  // A unit test's line, which a UI run never prints, isn't counted.
  "Test Case '-[PillarTests.MailModelTests testSort]' passed (0.001 seconds).",
].join('\n');
const CLONES_LINES = [
  "Test case 'InboxTests.testArchive()' passed on 'Clone 1 of Pillar Tests - Pillar (4321)' (6.903 seconds)",
  "Test case 'ComposeTests.testFlaky()' failed on 'Clone 2 of Pillar Tests - Pillar (4322)' (12.000 seconds)",
  "Test case 'ComposeTests.testFlaky()' passed on 'Clone 2 of Pillar Tests - Pillar (4322)' (10.500 seconds)",
  `Test case 'SignInTests.testHangs()' exceeded execution time allowance of 5 minutes. ${OVER_REST}`,
].join('\n');

test('logs each UI test run that finishes, a retried test twice, on one simulator and on clones alike', () => {
  for (const [uiLines, workers] of [[ONE_SIMULATOR, '1'], [CLONES_LINES, '2']]) {
    const { result } = run(0, false, false, { args: ['--ui-only'], uiLines, env: { PILLAR_UI_TEST_WORKERS: workers } });
    assert.strictEqual(result.status, 0, result.stderr);
    const lines = result.stderr.split('\n').filter((l) => l.startsWith('test-ios: UI test '))
      .map((l) => l.replace(/ s into the UI tests; .*/, ''));
    assert.deepStrictEqual(lines.map((l) => l.replace(/, \d+$/, '')), [
      'test-ios: UI test passed: InboxTests/testArchive in 6.903 s (1 finished',
      'test-ios: UI test failed: ComposeTests/testFlaky in 12.000 s (2 finished',
      'test-ios: UI test passed: ComposeTests/testFlaky in 10.500 s (3 finished',
      'test-ios: UI test failed: SignInTests/testHangs over its time allowance of 5 minutes (4 finished',
    ], `${workers} worker(s):\n${result.stderr}`);
    assert.ok(/UI test passed: InboxTests\/testArchive in 6\.903 s \(1 finished, \d+ s into the UI tests; memory free \S+%, swap in use \S+ MB, load \S+\)/.test(result.stderr), result.stderr);
    // The summary after the UI tests stays as it was.
    assert.ok(/test-ios: UI tests took \d+ s(?: on 2 clones)? \(lowest memory free /.test(result.stderr), result.stderr);
  }
});

// The stand-in prints the lines in every test run, the unit tests' too, which aren't read for them.
test('the unit tests\' run logs no UI test lines', () => {
  const { result } = run(0, false, false, { args: ['--no-ui'], uiLines: ONE_SIMULATOR });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(!result.stderr.includes('test-ios: UI test'), result.stderr);
});

// The unit tests' lines as xcodebuild prints them (PILLAR-339): Swift Testing's, in two bundles, with a test with
// arguments, a failed and a skipped test, a case's own line, and an XCTest test's lines.
const UNIT_LINES = [
  "Test Suite 'All tests' started at 2026-12-27 12:00:00.000.",
  '◇ Test run started.',
  '↳ Testing Library Version: 2084',
  '◇ Suite MailModelTests started.',
  '◇ Test sortsByDate() started.',
  '✔ Test sortsByDate() passed after 0.001 seconds.',
  '◇ Test aMailFits(viewport:shape:) started.',
  '◇ Test case passing 2 arguments viewport → .small, shape → .wide to aMailFits(viewport:shape:) started.',
  '✔ Test aMailFits(viewport:shape:) with 12 test cases passed after 17.665 seconds.',
  '◇ Test "A named test" started.',
  '✘ Test "A named test" recorded an issue at MailModelTests.swift:5:9: Expectation failed: seen == 1',
  '✘ Test "A named test" failed after 0.020 seconds with 1 issue.',
  '✔ Suite MailModelTests passed after 17.700 seconds.',
  '✘ Test run with 3 tests in 1 suite failed after 17.700 seconds with 1 issue.',
  // An app's log line with no newline, which Swift Testing's next line is glued to, as SQLite's was in a local run.
  '◇ Test glued() started.',
  '2026-12-27 17:19:06.742527-0500 Pillar[30306:326762980] [logging] BUG IN CLIENT OF libsqlite3.dylib: API violation:✔ Test glued() passed after 7.693 seconds.',
  "Test Suite 'PillarSyncTests.xctest' started at 2026-12-27 12:00:20.000.",
  "Test Case '-[PillarSyncTests.SyncTests testDrains]' started.",
  "Test Case '-[PillarSyncTests.SyncTests testDrains]' passed (2.500 seconds).",
  '◇ Test run started.',
  '➜ Test onlyOnADevice() skipped: "needs a device"',
  '✔ Test run with 1 test in 1 suite passed after 0.001 seconds.',
].join('\n');

test('logs each unit test as it finishes, from Swift Testing\'s lines and XCTest\'s, with each test bundle and the slowest', () => {
  const { result } = run(0, false, false, { args: ['--no-ui'], uiLines: UNIT_LINES });
  assert.strictEqual(result.status, 0, result.stderr);
  const lines = result.stderr.split('\n').filter((l) => l.startsWith('test-ios: unit test '))
    .map((l) => l.replace(/ \((\d+) finished, .*/, ' ($1 finished)'));
  assert.deepStrictEqual(lines, [
    'test-ios: unit test passed: sortsByDate() in 0.001 s (1 finished)',
    'test-ios: unit test passed: aMailFits(viewport:shape:) in 17.665 s, 12 cases (2 finished)',
    'test-ios: unit test failed: "A named test" in 0.020 s (3 finished)',
    'test-ios: unit test passed: glued() in 7.693 s (4 finished)',
    'test-ios: unit test passed: SyncTests/testDrains in 2.500 s (5 finished)',
    'test-ios: unit test skipped: onlyOnADevice() without running (6 finished)',
  ], result.stderr);
  assert.ok(/unit test passed: sortsByDate\(\) in 0\.001 s \(1 finished, \d+ s into the unit tests; memory free \S+%, swap in use \S+ MB, load \S+\)/.test(result.stderr), result.stderr);
  for (const want of [
    /unit tests: test bundle 1 started, \d+ s into the unit tests/,
    /unit tests: test bundle 1 ended: 3 tests in 1 suites, failed after 17\.700 s \(/,
    /unit tests: test bundle 2 \(PillarSyncTests\) started, /,
    /unit tests: test bundle 2 \(PillarSyncTests\) ended: 1 tests in 1 suites, passed after 0\.001 s \(/,
    /unit tests: xcodebuild's first line came \d+ s into the unit tests/,
    /unit tests: the first test started \d+ s into the unit tests/,
  ]) assert.ok(want.test(result.stderr), `${want}: ${result.stderr}`);
  const slowest = result.stderr.split('\n').filter((l) => l.startsWith('test-ios: slowest unit test: '));
  assert.deepStrictEqual(slowest, [
    'test-ios: slowest unit test: unit aMailFits(viewport:shape:) 17.665 s',
    'test-ios: slowest unit test: unit glued() 7.693 s',
    'test-ios: slowest unit test: unit SyncTests/testDrains 2.500 s',
    'test-ios: slowest unit test: unit "A named test" 0.020 s',
    'test-ios: slowest unit test: unit sortsByDate() 0.001 s',
  ], result.stderr);
  assert.ok(!result.stderr.includes('a UI test ran in the unit tests'), result.stderr);
});

test('says so when a UI test\'s line comes in the unit tests\' run', () => {
  const { result } = run(0, false, false, { args: ['--no-ui'], uiLines: ONE_SIMULATOR });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes("test-ios: warning: a UI test ran in the unit tests: Test Case '-[PillarUITests.InboxTests testArchive]'"), result.stderr);
});

// What `xcresulttool get test-results tests` and `summary` print for a unit run of three bundles.
const UNIT_TESTS = JSON.stringify({
  testNodes: [{ nodeType: 'Test Plan', name: 'Pillar', children: [
    { nodeType: 'Unit test bundle', name: 'PillarTests', children: [{ nodeType: 'Test Suite', name: 'S', children: [
      { nodeType: 'Test Case', name: 'a()' }, { nodeType: 'Test Case', name: 'b()' }] }] },
    { nodeType: 'Unit test bundle', name: 'PillarStoreTests', children: [{ nodeType: 'Test Case', name: 'c()' }] },
    { nodeType: 'Unit test bundle', name: 'PillarSyncTests', children: [{ nodeType: 'Test Case', name: 'd()' }] },
  ] }],
});
const UNIT_SUMMARY = JSON.stringify({ totalTestCount: 4, passedTests: 3, failedTests: 0, skippedTests: 1 });

test('logs which test bundles the unit run ran, with their counts, from its result bundle, and that no UI bundle did', () => {
  const { result } = run(0, false, false, { args: ['--no-ui'], tests: UNIT_TESTS, summary: UNIT_SUMMARY });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes("test-ios: unit tests' result bundle: Unit test bundle PillarTests: 2 tests; Unit test bundle PillarStoreTests: 1 tests; Unit test bundle PillarSyncTests: 1 tests; 4 tests: 3 passed, 0 failed, 1 skipped"), result.stderr);
  assert.ok(result.stderr.includes('test-ios: unit tests: no UI test bundle ran'), result.stderr);
  const withUi = JSON.parse(UNIT_TESTS);
  withUi.testNodes[0].children.push({ nodeType: 'UI test bundle', name: 'PillarUITests', children: [{ nodeType: 'Test Case', name: 'e()' }] });
  const ui = run(0, false, false, { args: ['--no-ui'], tests: JSON.stringify(withUi), summary: UNIT_SUMMARY });
  assert.ok(ui.result.stderr.includes('test-ios: warning: the unit tests\' run ran a UI test bundle'), ui.result.stderr);
});

test('logs each phase\'s start and end, the background Release build\'s too, and the host as the run starts', () => {
  // No mode, which has every phase.
  const { result } = run(0);
  assert.strictEqual(result.status, 0, result.stderr);
  for (const name of ['generating the project', 'checking the generated API code', 'setting up the simulator',
    'Release build (background)', 'build for testing', 'simulator boot', 'unit tests', 'UI tests',
    'waiting for the background Release build', 'launch check']) {
    const started = new RegExp(`test-ios: phase: ${name.replace(/[()]/g, '\\$&')} started at \\d\\d:\\d\\d:\\d\\d UTC, \\d+ s into the run`);
    const ended = new RegExp(`test-ios: phase: ${name.replace(/[()]/g, '\\$&')} ended after \\d+ s(, status 0)?, \\d+ s into the run \\(memory free `);
    assert.ok(started.test(result.stderr) && ended.test(result.stderr), `${name}: ${result.stderr}`);
  }
  assert.ok(/test-ios: phase: warnings check started at /.test(result.stderr), result.stderr);
  assert.ok(/test-ios: host: \S+ cores, \S+ GB of memory, macOS [^;]+; time limit 3000 s, unit test allowance 300 s/.test(result.stderr), result.stderr);
  assert.ok(/test-ios: passed, \d+ s after the run started/.test(result.stderr), result.stderr);
});

test('a setting of the run\'s limits or reports that is no whole number of seconds stops the run before anything is built', () => {
  for (const [name, value] of [['PILLAR_TEST_IOS_TIME_LIMIT', 'abc'], ['PILLAR_TEST_IOS_TIME_LIMIT', '-1'],
    ['PILLAR_TEST_IOS_TIME_LIMIT', '05'], ['PILLAR_UNIT_TEST_ALLOWANCE', '2.5'], ['PILLAR_TEST_QUIET_SECONDS', '0'],
    ['PILLAR_HOST_LOG_SECONDS', '0']]) {
    const { result, log } = run(0, false, false, { env: { [name]: value } });
    assert.strictEqual(result.status, 1, `${name}=${value}: ${result.stderr}`);
    assert.ok(result.stderr.includes(name), result.stderr);
    assert.ok(!log.some((l) => l.startsWith('xcodebuild')), `${name}=${value}: xcodebuild ran`);
  }
  // 0 turns the time limit and the allowance off.
  const off = run(0, false, false, { args: ['--no-ui'], env: { PILLAR_TEST_IOS_TIME_LIMIT: '0', PILLAR_UNIT_TEST_ALLOWANCE: '0' } });
  assert.strictEqual(off.result.status, 0, off.result.stderr);
  assert.ok(off.result.stderr.includes('time limit 0 s, unit test allowance 0 s'), off.result.stderr);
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
