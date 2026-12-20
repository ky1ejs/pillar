// Tests how scripts/test-ios drives xcodebuild and simctl, with fake tools on PATH: the tests are built before the
// simulator boots, the boot is awaited before any test, one xcodebuild runs every test with no retry, only the UI tests
// that failed in it run once more, and the launch check's Release build starts in the background before the Debug build.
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

// What `xcresulttool get test-results tests` prints for the one run of every test, in which the UI test testFlaky
// failed and the rest passed (FIRST.ui), or in which a unit test failed too (FIRST.unit); and, with no
// unit result, for the second run of testFlaky alone. unitResult null leaves the unit bundles out; the options shape
// the first run's tree for the cases that must not retry.
const UNIT_BUNDLES = ['PillarTests', 'PillarStoreTests', 'PillarSyncTests'];
function results(unitResult, flakyResult, { unitBundles = UNIT_BUNDLES, flakyId = 'InboxTests/testFlaky()', suiteFailure = false } = {}) {
  const bundles = [];
  if (unitResult !== null) {
    for (const name of unitBundles) {
      // Only PillarTests fails when the unit tests fail; the others pass.
      const result = name === 'PillarTests' ? unitResult : 'Passed';
      bundles.push({ nodeType: 'Unit test bundle', name, result, children: [
        { nodeType: 'Test Suite', name: 'AppConfigTests', result, children: [
          { nodeType: 'Test Case', name: 'validSettingsLoad()', nodeIdentifier: 'AppConfigTests/validSettingsLoad()', result },
        ] },
      ] });
    }
  }
  const cases = unitResult === null ? [] : [{ nodeType: 'Test Case', name: 'testSteady()', nodeIdentifier: 'InboxTests/testSteady()', result: 'Passed' }];
  cases.push({ nodeType: 'Test Case', name: 'testFlaky()', nodeIdentifier: flakyId, result: flakyResult });
  // A failure the bundle pins on the suite rather than a test case, as a class-level setUp's is.
  if (suiteFailure) cases.push({ nodeType: 'Failure Message', name: 'setUp failed', result: 'Failed' });
  bundles.push({ nodeType: 'UI test bundle', name: 'PillarUITests', result: flakyResult, children: [
    { nodeType: 'Test Suite', name: 'InboxTests', result: flakyResult, children: cases },
  ] });
  return JSON.stringify({ testNodes: [{ nodeType: 'Test Plan', name: 'Pillar', children: bundles }] });
}
const FIRST = {
  pass: '{}',
  ui: results('Passed', 'Failed'),
  unit: results('Failed', 'Failed'),
  // The first runs below must not retry: each fails the run with the first run's status, after one xcodebuild.
  unitOnly: results('Failed', 'Passed'),
  unreadable: '',
  noTests: '{"testNodes":[]}',
  oddId: results('Passed', 'Failed', { flakyId: 'testFlaky()' }),
  unitMissing: results('Passed', 'Failed', { unitBundles: ['PillarTests', 'PillarStoreTests'] }),
  unitUnknown: results('unknown', 'Failed'),
  suiteFailure: results('Passed', 'Failed', { suiteFailure: true }),
};

// Every executable under the real scripts/, other than test-ios itself, as paths relative to scripts/.
function otherScripts(dir = realScripts, rel = '') {
  return fs.readdirSync(dir, { withFileTypes: true }).flatMap((entry) => {
    const name = path.join(rel, entry.name);
    if (entry.isDirectory()) return otherScripts(path.join(dir, entry.name), name);
    if (name === 'test-ios' || (fs.statSync(path.join(dir, entry.name)).mode & 0o111) === 0) return [];
    return [name];
  });
}

// first: a key of FIRST: 'pass', 'ui' (only the UI test testFlaky fails), 'unit' (a unit test fails too) or one of the
// shapes that must not retry; retryFails: testFlaky fails its second run as well; retryRan: how many tests the second
// run's bundle says ran (an -only-testing ID that matches no test runs none, and xcodebuild still exits 0).
function run({ first = 'pass', retryFails = false, retryRan = 1, withAttachment = false } = {}) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'test-ios-'));
  // Run a copy of the script in a root of its own, so its rm -rf of ios/build never touches the checkout's.
  fs.mkdirSync(path.join(dir, 'root', 'scripts'), { recursive: true });
  fs.mkdirSync(path.join(dir, 'root', 'ios'));
  const script = path.join(dir, 'root', 'scripts', 'test-ios');
  fs.copyFileSync(realScript, script);
  fs.copyFileSync(realProject, path.join(dir, 'root', 'ios', 'project.yml'));
  fs.copyFileSync(realResolved, path.join(dir, 'root', 'ios', 'Package.resolved'));
  const firstResults = path.join(dir, 'first.json');
  fs.writeFileSync(firstResults, FIRST[first]);
  const retryResults = path.join(dir, 'retry.json');
  fs.writeFileSync(retryResults, results(null, retryFails ? 'Failed' : 'Passed'));
  const retrySummary = path.join(dir, 'retry-summary.json');
  fs.writeFileSync(retrySummary, JSON.stringify({
    result: retryRan === 0 ? 'unknown' : retryFails ? 'Failed' : 'Passed',
    totalTestCount: retryRan,
    passedTests: retryFails ? 0 : retryRan,
  }));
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
  // The first test run fails as \`first\` says, and the second, of the failed UI tests alone, as retryFails says.
  write('xcodebuild', `echo "xcodebuild $*" >> "${calls}"
if [ "$1" = test-without-building ]; then
  if [[ "$*" == *-only-testing:* ]]; then
    [ "${retryFails}" = true ] && exit 65
  else
    [ "${first}" != pass ] && exit 65
  fi
fi
exit 0`);
  write('xcrun', `echo "xcrun $*" >> "${calls}"
case "$*" in
  *--show-sdk-version*) echo 27.1 ;;
  "simctl list devices available -j") echo '{"devices":{}}' ;;
  "simctl list runtimes available -j") echo '{"runtimes":[{"platform":"iOS","isAvailable":true,"version":"27.1","identifier":"rt.iOS-27-1","supportedDeviceTypes":[{"productFamily":"iPhone","identifier":"dt.iPhone"}]}]}' ;;
  "simctl create"*) echo FAKE-UDID ;;
  "xcresulttool get test-results tests"*UITestRetryResults.xcresult*) cat "${retryResults}" ;;
  "xcresulttool get test-results summary"*UITestRetryResults.xcresult*) cat "${retrySummary}" ;;
  "xcresulttool get test-results tests"*TestResults.xcresult*) cat "${firstResults}" ;;
  "xcresulttool export attachments"*)
    # Only the first run's bundle has an attachment, as the cold launch time's is.
    if [ "${withAttachment}" = true ] && [[ "$*" == */TestResults.xcresult* ]]; then
      out="\${@: -1}"
      echo "cold launch 123 ms" > "\$out/a.txt"
      echo '[{"testIdentifier":"InboxTests/testCold()","attachments":[{"exportedFileName":"a.txt"},{"exportedFileName":"b.png"}]}]' > "\$out/manifest.json"
    fi ;;
  "simctl bootstatus"*) echo "booted" >> "${calls}" ;;
esac
exit 0`);
  const result = spawnSync('bash', [script], {
    env: { ...process.env, PATH: `${dir}:${process.env.PATH}`, CI: '', PILLAR_FETCH_XCODEGEN: '0' },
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
  const { result, log } = run();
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

const testRuns = (log) => log.filter((l) => l.startsWith('xcodebuild test-without-building'));

test('unit tests run once, without a retry, and UI tests get one retry', () => {
  // A passing run: one xcodebuild runs every test target, with no retry and no target left out.
  let { result, log } = run();
  assert.strictEqual(result.status, 0, result.stderr);
  let runs = testRuns(log);
  assert.strictEqual(runs.length, 1, 'a passing run must call test-without-building exactly once');
  assert.ok(!runs[0].includes('-retry-tests-on-failure') && !runs[0].includes('-test-iterations'), 'unit tests must not be retried');
  assert.ok(!runs[0].includes('-only-testing') && !runs[0].includes('-skip-testing'), 'every test target must run');
  // PILLAR-110: a passing unit-test run waited 10 minutes for diagnostics that never came.
  assert.ok(runs[0].includes('-collect-test-diagnostics never'), 'the tests must not wait to collect diagnostics');

  // A UI test that fails runs once more, alone, with no retry of its own: exactly one retry.
  ({ result, log } = run({ first: 'ui' }));
  assert.strictEqual(result.status, 0, result.stderr);
  runs = testRuns(log);
  assert.strictEqual(runs.length, 2, log.join('\n'));
  assert.match(runs[1], /-only-testing:PillarUITests\/InboxTests\/testFlaky( |$)/);
  assert.strictEqual((runs[1].match(/-only-testing:/g) || []).length, 1, 'only the failed UI test runs again');
  assert.ok(!runs[1].includes('-retry-tests-on-failure') && !runs[1].includes('-test-iterations'), 'exactly one retry');
  assert.ok(runs[1].includes('-collect-test-diagnostics never'), runs[1]);

  // A unit test that fails is not run again, and nothing else is either.
  ({ result, log } = run({ first: 'unit' }));
  assert.strictEqual(result.status, 65, result.stderr);
  assert.strictEqual(testRuns(log).length, 1, 'a failed unit test must not be retried');
});

test('a failed run that the result bundle doesn\'t pin on UI test cases alone runs nothing again', () => {
  // A unit test alone failed; the bundle couldn't be read or has no test; a failed UI test's ID isn't
  // bundle/class/test; a unit bundle is missing, or didn't report a result (a crashed test host); or a UI failure sits
  // on the suite, outside any test case. Each fails with the first run's status, after one xcodebuild.
  for (const first of ['unitOnly', 'unreadable', 'noTests', 'oddId', 'unitMissing', 'unitUnknown', 'suiteFailure']) {
    const { result, log } = run({ first });
    assert.strictEqual(result.status, 65, `${first}: ${result.stderr}`);
    assert.strictEqual(testRuns(log).length, 1, `${first} ran tests again:\n${log.join('\n')}`);
    assert.ok(!result.stderr.includes('ran again after a failure'), `${first}: ${result.stderr}`);
  }
});

test('a second run that ran none of the failed UI tests doesn\'t pass the run', () => {
  // xcodebuild exits 0 when an -only-testing ID matches no test, having run nothing.
  const { result, log } = run({ first: 'ui', retryRan: 0 });
  assert.strictEqual(result.status, 65, result.stderr);
  assert.strictEqual(testRuns(log).length, 2, log.join('\n'));
  assert.ok(!result.stderr.includes('ran again after a failure'), 'a second run that ran nothing was named as a run');
  assert.ok(result.stderr.includes('the second run ran 0 of the 1 UI tests that failed'), result.stderr);
});

test('builds the Release launch check in the background from before the Debug build, and launches it after the tests', () => {
  const { result, log } = run();
  assert.strictEqual(result.status, 0, result.stderr);
  const debug = log.findIndex((l) => l.startsWith('xcodebuild build-for-testing'));
  // The stand-in prints no hash for --inputs, so test-ios passes one that matches nothing.
  const inputs = log.indexOf('check-ios-launch --inputs');
  const generate = log.findIndex((l) => l.startsWith('generate-ios-project'));
  const build = log.indexOf('check-ios-launch --build --generated unknown');
  const ui = log.findIndex((l) => l.startsWith('xcodebuild test-without-building'));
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
  const { result } = run({ first: 'ui', retryFails: true });
  assert.notStrictEqual(result.status, 0);
});

test('says which UI tests ran again, and not the ones that passed first time', () => {
  const { result } = run({ first: 'ui' });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes('UI tests that ran again after a failure: testFlaky()'), result.stderr);
  assert.ok(!result.stderr.includes('testSteady'), 'a test that passed first time was named');
});

test('says which UI tests ran again even when one fails both runs, and still fails', () => {
  const { result } = run({ first: 'ui', retryFails: true });
  assert.notStrictEqual(result.status, 0);
  assert.ok(result.stderr.includes('UI tests that ran again after a failure: testFlaky()'), result.stderr);
});

test('prints a UI test\'s text attachments, from the result bundle, when the run passes', () => {
  const { result } = run({ withAttachment: true });
  assert.strictEqual(result.status, 0, result.stderr);
  assert.ok(result.stderr.includes('test-ios: InboxTests/testCold(): cold launch 123 ms'), result.stderr);
  assert.ok(!result.stderr.includes('b.png'), 'a screenshot was printed');
});

test('prints the text attachments when a UI test fails after its retry, and still fails with its status', () => {
  const { result, log } = run({ first: 'ui', retryFails: true, withAttachment: true });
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
    run();
    assert.strictEqual(fs.readFileSync(marker, 'utf8'), 'keep');
  } finally {
    fs.rmSync(existed ? marker : bundle, { recursive: true, force: true });
  }
});
