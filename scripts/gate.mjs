#!/usr/bin/env node
// Acceptance checks for Mac2Tab. Each gate performs every assertion itself,
// exits nonzero on the first failure, and prints "GATE <name> verified" only
// after all of them pass.
//
//   node scripts/gate.mjs <mac-build|mac-test|android-build|android-test|vectors|
//                          display|loopback|capture|bundle|doctor>

import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from 'node:fs';
import { homedir, tmpdir } from 'node:os';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = join(dirname(fileURLToPath(import.meta.url)), '..');
const mac = join(root, 'mac');
const android = join(root, 'android');
const extendctl = join(mac, '.build', 'release', 'extendctl');
const apk = join(android, 'app', 'build', 'outputs', 'apk', 'debug', 'app-debug.apk');
const vectorsFile = join(root, 'protocol', 'vectors.tsv');

class GateFailure extends Error {}

function fail(message) {
  throw new GateFailure(message);
}

function check(condition, message) {
  if (!condition) fail(message);
}

function tail(text, lines = 40) {
  return text.trimEnd().split('\n').slice(-lines).join('\n');
}

/** Runs a command, returning combined output. Fails the gate on a nonzero exit unless told otherwise. */
function run(command, args, { cwd = root, allowFailure = false } = {}) {
  const result = spawnSync(command, args, {
    cwd, encoding: 'utf8', maxBuffer: 64 * 1024 * 1024, timeout: 15 * 60 * 1000,
  });
  const output = `${result.stdout ?? ''}${result.stderr ?? ''}`;
  if (result.error) fail(`${command} could not run: ${result.error.message}`);
  if (result.status !== 0 && !allowFailure) {
    fail(`${command} ${args.join(' ')} exited with ${result.status}\n${tail(output)}`);
  }
  return { status: result.status, output, stdout: result.stdout ?? '' };
}

function sha256(path) {
  return createHash('sha256').update(readFileSync(path)).digest('hex');
}

function walk(dir, predicate, found = []) {
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const path = join(dir, entry.name);
    if (entry.isDirectory()) walk(path, predicate, found);
    else if (predicate(path)) found.push(path);
  }
  return found;
}

/** Counts test declarations in source, as an independent check on what the runner reports. */
function countDeclaredTests(dir, extension) {
  return walk(dir, (path) => path.endsWith(extension))
    .map((path) => (readFileSync(path, 'utf8').match(/^\s*@Test\b/gm) ?? []).length)
    .reduce((a, b) => a + b, 0);
}

function buildMacRelease() {
  run('swift', ['build', '-c', 'release'], { cwd: mac });
}

function lastJSONLine(stdout, what) {
  const line = stdout.trim().split('\n').filter((l) => l.startsWith('{')).pop();
  check(line, `${what} printed no JSON result`);
  return JSON.parse(line);
}

function ffprobe(path) {
  const { stdout } = run('ffprobe', [
    '-v', 'error', '-count_frames', '-select_streams', 'v:0',
    '-show_entries', 'stream=codec_name,width,height,nb_read_frames', '-of', 'json', path,
  ]);
  const stream = JSON.parse(stdout).streams?.[0];
  check(stream, `ffprobe found no video stream in ${path}`);
  return { codec: stream.codec_name, width: stream.width, height: stream.height, frames: Number(stream.nb_read_frames) };
}

function aapt2() {
  const sdk = process.env.ANDROID_HOME || process.env.ANDROID_SDK_ROOT || join(homedir(), 'Library', 'Android', 'sdk');
  const tools = join(sdk, 'build-tools');
  check(existsSync(tools), `Android build-tools not found under ${sdk}`);
  const versions = readdirSync(tools).sort((a, b) => a.localeCompare(b, undefined, { numeric: true }));
  const path = join(tools, versions[versions.length - 1], 'aapt2');
  check(existsSync(path), `aapt2 not found at ${path}`);
  return path;
}

function apkBadging() {
  const { stdout } = run(aapt2(), ['dump', 'badging', apk]);
  return {
    packageName: stdout.match(/package: name='([^']+)'/)?.[1],
    versionCode: stdout.match(/versionCode='(\d+)'/)?.[1],
    minSdk: stdout.match(/(?:sdkVersion|minSdkVersion):'(\d+)'/)?.[1],
    activity: stdout.match(/launchable-activity: name='([^']+)'/)?.[1],
  };
}

function runAndroidTests() {
  // --rerun makes the tests actually execute; otherwise Gradle may report them
  // up to date or restore an old result from its build cache.
  run('sh', ['build.sh', ':app:testDebugUnitTest', '--rerun'], { cwd: android });
  const dir = join(android, 'app', 'build', 'test-results', 'testDebugUnitTest');
  check(existsSync(dir), 'no Android test results were written');
  const totals = { tests: 0, failures: 0, errors: 0, skipped: 0 };
  for (const file of readdirSync(dir).filter((f) => f.endsWith('.xml'))) {
    const header = readFileSync(join(dir, file), 'utf8').match(/<testsuite\b[^>]*>/)?.[0] ?? '';
    for (const key of Object.keys(totals)) {
      totals[key] += Number(header.match(new RegExp(`\\b${key}="(\\d+)"`))?.[1] ?? 0);
    }
  }
  return totals;
}

const gates = {
  'mac-build'() {
    buildMacRelease();
    for (const name of ['Extend', 'extendctl']) {
      const path = join(mac, '.build', 'release', name);
      check(existsSync(path), `${name} binary was not produced`);
      const description = run('file', [path]).stdout;
      check(/Mach-O 64-bit executable/.test(description), `${name} is not a Mach-O executable: ${description.trim()}`);
    }
  },

  'mac-test'() {
    const { output } = run('sh', ['scripts/test.sh'], { cwd: mac });
    const summary = output.match(/Test run with (\d+) tests? in (\d+) suites? passed/);
    check(summary, `no passing Swift Testing summary was printed\n${tail(output, 15)}`);
    const ran = Number(summary[1]);
    const declared = countDeclaredTests(join(mac, 'Tests'), '.swift');
    check(declared > 0, 'no @Test declarations were found in mac/Tests');
    check(ran === declared, `${ran} tests ran but ${declared} are declared in mac/Tests`);
    check(!/✘/.test(output), 'the test output contains a failure marker');
    console.log(`${ran} Swift tests passed`);
  },

  'android-build'() {
    run('sh', ['build.sh', ':app:assembleDebug'], { cwd: android });
    check(existsSync(apk), 'app-debug.apk was not produced');
    const listing = run('unzip', ['-l', apk]).stdout;
    check(/\bclasses\.dex\b/.test(listing), 'the APK contains no compiled code (classes.dex)');
    check(/\bAndroidManifest\.xml\b/.test(listing), 'the APK contains no manifest');
    const badge = apkBadging();
    check(badge.packageName === 'dev.extend.tablet', `unexpected package id ${badge.packageName}`);
    check(badge.activity === 'dev.extend.tablet.MainActivity', `unexpected launch activity ${badge.activity}`);
    check(Number(badge.versionCode) >= 1, `unexpected versionCode ${badge.versionCode}`);
    console.log(`APK ${badge.packageName} versionCode ${badge.versionCode}, minSdk ${badge.minSdk}`);
  },

  'android-test'() {
    const totals = runAndroidTests();
    const declared = countDeclaredTests(join(android, 'app', 'src', 'test'), '.kt');
    check(declared > 0, 'no @Test declarations were found in android/app/src/test');
    check(totals.tests === declared, `${totals.tests} tests ran but ${declared} are declared`);
    check(totals.failures === 0 && totals.errors === 0, `Android tests failed: ${JSON.stringify(totals)}`);
    check(totals.skipped === 0, `${totals.skipped} Android tests were skipped`);
    console.log(`${totals.tests} Android tests passed`);
  },

  vectors() {
    const expected = readFileSync(vectorsFile, 'utf8');
    const names = expected.trimEnd().split('\n').map((line) => line.split('\t')[0]);
    const types = new Set(expected.trimEnd().split('\n').map((line) => line.split('\t')[1].slice(0, 2)));
    check(types.size === 7, `vectors cover ${types.size} of 7 message types`);

    // 1. The file matches the independent reference encoder.
    run('node', ['scripts/make-vectors.mjs', '--check']);

    // 2. Swift decodes and re-encodes every vector to the same line.
    buildMacRelease();
    const swift = run(extendctl, ['vectors', vectorsFile]).stdout;
    check(swift === expected, 'Swift output differs from protocol/vectors.tsv');

    // 3. Kotlin does the same. Its unit test writes what it produced.
    const results = join(android, 'app', 'build', 'vector-results.tsv');
    const startedAt = Date.now();
    const totals = runAndroidTests();
    check(totals.failures === 0 && totals.errors === 0, `Android tests failed: ${JSON.stringify(totals)}`);
    check(existsSync(results), 'the Kotlin vector test wrote no results');
    check(statSync(results).mtimeMs >= startedAt - 1000, 'the Kotlin vector results are stale');
    check(readFileSync(results, 'utf8') === expected, 'Kotlin output differs from protocol/vectors.tsv');
    console.log(`${names.length} vectors agree across the reference encoder, Swift and Kotlin`);
  },

  display() {
    buildMacRelease();
    const result = lastJSONLine(run(extendctl, ['display-probe']).stdout, 'display-probe');
    check(result.during === result.before + 1, `expected one extra display, saw ${result.before} -> ${result.during}`);
    check(result.listed === true, 'the new display was not in the active display list');
    check(result.after === result.before, `display count did not return: ${result.before} -> ${result.after}`);
    check(result.pointWidth === result.requestedPointWidth && result.pointHeight === result.requestedPointHeight,
      `mode is ${result.pointWidth}x${result.pointHeight} pt, wanted ${result.requestedPointWidth}x${result.requestedPointHeight}`);
    check(result.pixelWidth === result.requestedPixelWidth && result.pixelHeight === result.requestedPixelHeight,
      `mode is ${result.pixelWidth}x${result.pixelHeight} px, wanted ${result.requestedPixelWidth}x${result.requestedPixelHeight}`);
    console.log(`display ${result.pointWidth}x${result.pointHeight} pt at ${result.pixelWidth}x${result.pixelHeight} px appeared and was removed`);

    // The reconnect path: the display survives a short gap and is reused.
    const kept = lastJSONLine(run(extendctl, ['keeper-probe']).stdout, 'keeper-probe');
    check(kept.heldCount === kept.before + 1, 'the display was not kept alive after release');
    check(kept.reused === true, 're-acquiring within the grace period created a different display');
    check(kept.countAfterCancelledRemoval === kept.before + 1, 'a cancelled removal still removed the display');
    check(kept.countAfterReplace === kept.before + 1, `changing the size left ${kept.countAfterReplace - kept.before} extra displays`);
    check(kept.replacedPointWidth === kept.wantedReplacedPointWidth, 'changing the size did not replace the display');
    check(kept.afterGrace === kept.before && kept.stillHolding === false, 'the display was not removed after the grace period');
    console.log('display is reused across a reconnect and removed after the grace period');

    // Changing resolution for the same tablet: each size must come up in its
    // own mode and be removable (a same-identity display of a different size
    // cannot be removed on macOS, so the identity has to follow the geometry).
    const identity = lastJSONLine(run(extendctl, ['identity-probe']).stdout, 'identity-probe');
    check(identity.steps.length >= 5, 'identity-probe ran too few steps');
    for (const step of identity.steps) {
      check(step.modeMatches === true, `${step.shape} did not come up in its requested mode`);
      check(step.removed === true && step.activeAfter === identity.before, `${step.shape} could not be removed`);
    }
    check(identity.after === identity.before, 'identity-probe left a display behind');
    console.log(`${identity.steps.length} resolution changes for one tablet each appeared and were removed`);
  },

  loopback() {
    buildMacRelease();
    const width = 1280;
    const height = 800;
    const frames = 60;
    const dir = mkdtempSync(join(tmpdir(), 'extend-gate-'));
    try {
      const out = join(dir, 'loopback.h264');
      const result = lastJSONLine(run(extendctl, [
        'loopback', '--out', out, '--width', String(width), '--height', String(height), '--frames', String(frames),
      ]).stdout, 'loopback');
      check(result.width === width && result.height === height, `session streamed ${result.width}x${result.height}`);
      check(result.configBeforeFirstFrame === true, 'decoder configuration did not precede the first frame');
      check(result.firstFrameWasKeyframe === true, 'the stream did not start with a keyframe');
      check(result.frames >= frames, `only ${result.frames} of ${frames} frames arrived`);
      check(result.keyframes >= 2, 'the keyframe request sent by the tablet side produced no new keyframe');
      check(result.pings >= 1, 'no ping arrived');
      check(JSON.stringify(result.pointerActions) === JSON.stringify(['move', 'down', 'up']),
        `a tap mapped to ${JSON.stringify(result.pointerActions)}`);

      const probe = ffprobe(out);
      check(probe.codec === 'h264', `ffprobe sees codec ${probe.codec}`);
      check(probe.width === width && probe.height === height, `ffprobe sees ${probe.width}x${probe.height}`);
      check(probe.frames === result.frames, `ffprobe decoded ${probe.frames} frames, the session sent ${result.frames}`);
      console.log(`${probe.frames} frames of ${probe.width}x${probe.height} H.264 verified by ffprobe`);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  },

  capture() {
    buildMacRelease();
    const width = 1920;
    const height = 1200;
    const dir = mkdtempSync(join(tmpdir(), 'extend-gate-'));
    try {
      const out = join(dir, 'capture.h264');
      const attempt = run(extendctl, [
        'capture-probe', '--out', out, '--width', String(width), '--height', String(height), '--dpi', '240',
      ], { allowFailure: true });
      check(attempt.status === 0, `capture-probe exited with ${attempt.status}\n${tail(attempt.output, 10)}`);
      const result = lastJSONLine(attempt.stdout, 'capture-probe');
      check(result.captured >= 1 && result.frames >= 1, 'no frame was captured from the virtual display');
      const probe = ffprobe(out);
      check(probe.codec === 'h264', `ffprobe sees codec ${probe.codec}`);
      check(probe.width === width && probe.height === height, `ffprobe sees ${probe.width}x${probe.height}, wanted ${width}x${height}`);
      check(probe.frames >= 1, 'ffprobe decoded no frames');
      console.log(`captured ${probe.frames} frame(s) of ${probe.width}x${probe.height} from a live virtual display`);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  },

  bundle() {
    run('sh', ['mac/scripts/bundle.sh']);
    const app = join(mac, 'build', 'Mac2Tab.app');
    const plist = join(app, 'Contents', 'Info.plist');
    check(existsSync(join(app, 'Contents', 'MacOS', 'Extend')), 'the bundle has no executable');
    run('codesign', ['--verify', '--strict', app]);
    const read = (key) => run('plutil', ['-extract', key, 'raw', '-o', '-', plist]).stdout.trim();
    check(read('LSUIElement') === 'true', 'the app is not marked as a menu bar (agent) app');
    check(read('CFBundleExecutable') === 'Extend', 'unexpected bundle executable');
    check(read('CFBundleIdentifier') === 'dev.extend.mac', 'unexpected bundle identifier');

    const embedded = join(app, 'Contents', 'Resources', 'extend-tablet.apk');
    check(existsSync(embedded), 'the tablet APK is not embedded');
    check(sha256(embedded) === sha256(apk), 'the embedded APK differs from the Android build output');
    // Read the version from the APK itself rather than trusting the build metadata bundle.sh used.
    const badge = apkBadging();
    check(read('ExtendTabletVersionCode') === badge.versionCode,
      `Info.plist says tablet versionCode ${read('ExtendTabletVersionCode')}, the APK says ${badge.versionCode}`);
    console.log(`Mac2Tab.app is signed and embeds tablet app versionCode ${badge.versionCode}`);
  },

  doctor() {
    const { output } = run('sh', ['scripts/doctor.sh']);
    for (const label of ['adb', 'tablet', 'tablet app', 'screen recording', 'accessibility', 'displays']) {
      check(new RegExp(`^${label}: \\S`, 'm').test(output), `doctor did not report "${label}"\n${tail(output, 15)}`);
    }
    check(/^doctor finished$/m.test(output), 'doctor did not run to the end');
    process.stdout.write(output);
  },
};

const name = process.argv[2];
if (!Object.hasOwn(gates, name ?? '')) {
  console.error(`usage: node scripts/gate.mjs <${Object.keys(gates).join('|')}>`);
  process.exit(2);
}
try {
  gates[name]();
} catch (error) {
  if (!(error instanceof GateFailure)) throw error;
  console.error(`GATE ${name} FAILED: ${error.message}`);
  process.exit(1);
}
console.log(`GATE ${name} verified`);
