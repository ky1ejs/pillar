// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the simulator boots after the
// builds, beside the modules' tests once their build has ended on 6 cores or more and after them on fewer, the boot is awaited before any test,
// each mode builds from its own scheme, unit tests run once, only the UI test target is retried,
// neither test run collects diagnostics, the UI tests run on clones of the simulator only when asked,
// the launch check's Release build starts in the background before the Debug build, what --no-ui and --ui-only
// each run, that only the UI tests have a time limit per test, and that a UI run logs each test as it finishes, in
// both forms of xcodebuild's lines. scripts/test-test-ios checks that those lines come while xcodebuild runs.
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
// script's arguments. uiLines: what the UI tests' xcodebuild prints. cores: how many the machine has. failBuild: the
// build for testing fails.
function run(uiFailsTwice, withRetry = false, withAttachment = false, { env = {}, clones = '{"devices":{}}', args = [], uiLines = '', cores = 8, failBuild = false } = {}) {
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
  const uiOutput = path.join(dir, 'ui-output.txt');
  fs.writeFileSync(uiOutput, uiLines);
  // Every other script test-ios can call (the project generator, the generated API check, the Release launch
  // check and any it gains later) is a stand-in that records its call and passes. These tests are of how test-ios
  // drives simctl and xcodebuild; each of those scripts has its own test.
  for (const name of otherScripts()) {
    const standIn = path.join(dir, 'root', 'scripts', name);
    fs.mkdirSync(path.dirname(standIn), { recursive: true });
    fs.writeFileSync(standIn, `#!/bin/bash\necho "${name} $*" >> "${calls}"\n`, { mode: 0o755 });
  }
  // The modules' tests: as the real script does, they create their tests' log once their build has passed, which is
  // where a boot beside them starts (decision 0153). They then wait up to 3 s for that boot, so a boot that starts
  // only after them is recorded after them.
  fs.writeFileSync(path.join(dir, 'root', 'scripts', 'test-modules'), `#!/bin/bash
echo "modules built" >> "${calls}"
mkdir -p "${path.join(dir, 'root', 'ios', 'build')}" && : > "${path.join(dir, 'root', 'ios', 'build', 'modules-tests.log')}"
for _ in $(seq 30); do grep -q '^xcrun simctl bootstatus' "${calls}" && break; sleep 0.1; done
echo "test-modules $*" >> "${calls}"
`, { mode: 0o755 });
  const write = (name, body) => fs.writeFileSync(path.join(dir, name), `#!/bin/bash\n${body}\n`, { mode: 0o755 });
  write('xcodegen', 'echo 2.44.1');
  // The machine's cores, as macOS's sysctl gives them: 8 unless the test says otherwise. The host sampler's other
  // questions get no answer, as on Linux.
  write('sysctl', `[ "$*" = "-n hw.ncpu" ] && { echo "${cores}"; exit 0; }
exit 1`);
  write('xcodebuild', `echo "xcodebuild $*" >> "${calls}"
if [ "$1" = build-for-testing ] && [ "${failBuild}" = true ]; then exit 65; fi
if [ "$1" = test-without-building ]; then cat "${uiOutput}"; fi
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
  const result = spawnSync('bash', [script, ...args], {
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, CI: '', PILLAR_FETCH_XCODEGEN: '0', PILLAR_UI_TEST_WORKERS: '', PILLAR_BOOT_BESIDE_MODULES: '', ...env },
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

test('on fewer than 6 cores, builds and runs the modules\' tests before booting the simulator, and waits for the boot before any test', () => {
  for (const options of [{ cores: 3 }, { cores: 16, env: { PILLAR_BOOT_BESIDE_MODULES: '0' } }]) {
    const { result, log } = run(0, false, false, options);
    assert.strictEqual(result.status, 0, result.stderr);
    const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
    const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
    const modules = log.findIndex((l) => l.startsWith('test-modules'));
    const firstTest = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
    assert.ok(boot >= 0, 'bootstatus was not called');
    assert.ok(build >= 0 && modules >= 0 && firstTest >= 0, log.join('\n'));
    // On GitHub's 3 cores a booted simulator slowed the build about threefold (PILLAR-111).
    assert.ok(build < modules && modules < boot, `the build and the modules' tests must come before the boot:\n${log.join('\n')}`);
    assert.ok(log.indexOf('booted') < firstTest, 'the boot must end before the first test');
    assert.ok(result.stderr.includes('in the background, alone'), result.stderr);
  }
});

test('on 6 cores or more, boots the simulator in the background once the modules\' build has ended, beside their tests, and waits for it before any test', () => {
  for (const options of [{ cores: 6 }, { cores: 3, env: { PILLAR_BOOT_BESIDE_MODULES: '1' } }]) {
    const { result, log } = run(0, false, false, options);
    assert.strictEqual(result.status, 0, result.stderr);
    const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
    const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
    const firstTest = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
    assert.strictEqual(log.filter((l) => l.startsWith('xcrun simctl bootstatus')).length, 1, log.join('\n'));
    // Never beside the tests' build: on the Mac Studio that slowed it from 61 s to 163 s (job 161444265555).
    assert.ok(build >= 0 && build < boot && log.indexOf('booted') < firstTest, log.join('\n'));
    // Nor beside the modules' build: on the Mac Studio that slowed it from about 36 s to 163 s (job 161500459593).
    // Started once it has ended, and before their tests.
    const modulesBuilt = log.indexOf('modules built');
    const modules = log.findIndex((l) => l.startsWith('test-modules'));
    assert.ok(modulesBuilt >= 0 && modulesBuilt < boot && boot < modules, log.join('\n'));
    const built = result.stderr.indexOf('test-ios: built for testing in');
    const booting = result.stderr.indexOf('test-ios: booting "');
    assert.ok(built >= 0 && built < booting, result.stderr);
    assert.ok(result.stderr.includes('in the background, beside the modules\' tests, once their build has ended'), result.stderr);
    assert.ok(/test-ios: waited \d+ s for the boot/.test(result.stderr), result.stderr);
  }
});

test('a failed build boots nothing, on any number of cores', () => {
  for (const cores of [3, 8]) {
    const { result, log } = run(0, false, false, { cores, failBuild: true });
    assert.strictEqual(result.status, 65, result.stderr);
    assert.ok(!log.some((l) => l.startsWith('xcrun simctl bootstatus')), `${cores} cores: ${log.join('\n')}`);
  }
});

test('a PILLAR_BOOT_BESIDE_MODULES other than 1 or 0 stops the run before anything is built', () => {
  for (const value of ['yes', '2', 'true']) {
    const { result, log } = run(0, false, false, { env: { PILLAR_BOOT_BESIDE_MODULES: value } });
    assert.strictEqual(result.status, 1, `${value}: ${result.stderr}`);
    assert.ok(result.stderr.includes('PILLAR_BOOT_BESIDE_MODULES must be 1 or 0'), result.stderr);
    assert.ok(!log.some((l) => l.startsWith('xcodebuild')), `${value}: xcodebuild ran`);
  }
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

test('--no-ui builds with the Release build beside it, runs the unit tests and the launch check, and no UI tests', () => {
  // Two workers asked for, which --no-ui ignores: it has no UI tests to clone the simulator for.
  const { result, log } = run(0, false, false, { args: ['--no-ui'], env: { PILLAR_UI_TEST_WORKERS: '2' } });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(log.some((l) => l.startsWith('generate-api --check-hashes')), log.join('\n'));
  assert.strictEqual(log.filter((l) => l.startsWith('generate-ios-project')).length, 1, log.join('\n'));
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const release = log.indexOf('check-ios-launch --build --generated unknown');
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const unit = unitRuns(log);
  const launch = log.indexOf('check-ios-launch FAKE-UDID');
  assert.ok(release >= 0 && release < debug && boot >= 0, log.join('\n'));
  assert.strictEqual(unit.length, 1, log.join('\n'));
  assert.ok(unit[0].includes('-collect-test-diagnostics never') && !unit[0].includes('-retry-tests-on-failure'), unit[0]);
  assert.ok(log.indexOf('booted') < log.indexOf(unit[0]) && log.indexOf(unit[0]) < launch, log.join('\n'));
  // The scheme with only the unit tests, so the build makes no UI test bundle (decision 0153).
  assert.ok(allFromScheme(log, 'Pillar-NoUI'), log.join('\n'));
  assert.strictEqual(uiRuns(log).length, 0, 'a UI test run started');
  assert.ok(!log.some((l) => l.includes('-parallel-testing')), 'xcodebuild was asked for clones');
  assert.ok(!log.some((l) => l.startsWith('xcrun simctl --set testing')), 'it looked for clones');
  assert.ok(!shutDownBeforeTheLaunch(log), 'the simulator was shut down before the launch check');
  assert.ok(!result.stderr.includes('UI tests took'), 'the host sampler ran');
  const check = warningCheck(log);
  assert.ok(check.includes('build-for-testing.log') && check.includes('LaunchCheck/build.log'), check);
  assert.ok(check.includes('TestResults.xcresult') && !check.includes('UITestResults.xcresult'), check);
  assert.ok(check.includes('--touched'), check);
  assert.ok(log.indexOf(check) > launch, 'the warning check came before the launch');
  const exported = log.filter((l) => l.startsWith('xcrun xcresulttool export attachments'));
  assert.ok(exported.length === 1 && exported[0].includes('/TestResults.xcresult'), exported.join('\n'));
  assert.ok(result.stderr.includes('test-ios: passed'), result.stderr);
});

test('--ui-only builds and runs the UI tests as today, with no unit tests, Release build or launch check', () => {
  const { result, log } = run(0, false, false, { args: ['--ui-only'] });
  assert.strictEqual(result.status, 0, result.stderr);
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  const boot = log.findIndex((l) => l.startsWith('xcrun simctl bootstatus FAKE-UDID -b'));
  const ui = uiRuns(log);
  assert.ok(debug >= 0 && boot >= 0, log.join('\n'));
  assert.strictEqual(ui.length, 1, log.join('\n'));
  assert.ok(debug < log.indexOf(ui[0]) && log.indexOf('booted') < log.indexOf(ui[0]), 'the UI tests started before the build or the boot');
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
  assert.ok(!check.includes('--touched'), check);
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
  for (const args of [['--bogus'], ['--no-ui', '--ui-only'], ['--ui-only', '--no-ui'], ['--no-ui', '--no-ui'], ['--no-ui', '--update-packages']]) {
    const { result, log } = run(0, false, false, { args });
    assert.strictEqual(result.status, 2, `${args}: ${result.stderr}`);
    assert.ok(result.stderr.includes('usage: scripts/test-ios [--no-ui | --ui-only | --update-packages]'), result.stderr);
    assert.deepStrictEqual(log, [], `${args}: something ran`);
  }
});

test('the modules\' tests run once, on the Mac, after the build and before the first test, and not with --ui-only', () => {
  for (const args of [[], ['--no-ui']]) {
    const { result, log } = run(0, false, false, { args });
    assert.strictEqual(result.status, 0, result.stderr);
    assert.strictEqual(log.filter((l) => l.startsWith('test-modules')).length, 1, log.join('\n'));
    const modules = log.findIndex((l) => l.startsWith('test-modules'));
    const build = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
    const firstTest = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
    assert.ok(build < modules && modules < firstTest, log.join('\n'));
    assert.ok(/test-ios: the modules' tests took \d+ s/.test(result.stderr), result.stderr);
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
