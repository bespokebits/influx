#!/usr/bin/env node
// Manages Influx's committed real-app Today renders (`private/design/today/`):
//   check           - verify tokens + UI tree hash + every listed render exist (Linux/Mac)
//   export-tokens   - regenerate tokens.json + tokens.css from Broadsheet.swift / RowLayout.swift
//   ui-hash         - print the composite git tree hash of Influx's UI paths (survives squash merges)
//   import          - convert exported xcresult PNGs to WebP and write manifest.json
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const TODAY_DIR = join(ROOT, 'private', 'design', 'today');
const IMAGES_DIR = join(TODAY_DIR, 'images');
const MANIFEST_PATH = join(TODAY_DIR, 'manifest.json');

const UI_PATHS = ['Influx', 'InfluxKit/Sources/InfluxKit/Store/SeedFeed.swift', 'project.yml'];
const EXPECTED_SCREENS = [
  'ios:ios-timeline', 'ios:ios-view-menu', 'ios:ios-view-editor',
  'ios:ios-settings', 'ios:ios-settings-cloud', 'ios:ios-cloud-compare',
  'ios:ipad-desk', 'ios:ipad-desk-open', 'ios:ipad-desk-sidebar',
  'ios:ipad-settings', 'ios:ipad-settings-cloud', 'ios:ipad-cloud-compare',
  'mac:mac-wide', 'mac:mac-wide-open', 'mac:mac-narrow', 'mac:mac-narrow-open',
];

function git(...args) {
  return execFileSync('git', ['-C', ROOT, ...args], { encoding: 'utf8' }).trim();
}

function computeUiTreeHash(ref = 'HEAD') {
  const entries = UI_PATHS.map((p) => {
    try {
      const hash = git('rev-parse', `${ref}:${p}`);
      return `${p}:${hash}`;
    } catch {
      return `${p}:missing`;
    }
  });
  return createHash('sha256').update(entries.join('\n') + '\n').digest('hex').slice(0, 16);
}

function parseFlags(argv) {
  const flags = {};
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg.startsWith('--')) {
      const key = arg.slice(2);
      const next = argv[i + 1];
      if (!next || next.startsWith('--')) {
        flags[key] = true;
      } else {
        flags[key] = next;
        i += 1;
      }
    }
  }
  return flags;
}

function runTokenExport(checkOnly) {
  const args = [join(ROOT, 'scripts', 'export-design-tokens.mjs')];
  if (checkOnly) args.push('--check');
  execFileSync(process.execPath, args, { stdio: 'inherit' });
}

function findCwebp() {
  for (const candidate of ['/opt/homebrew/bin/cwebp', '/usr/local/bin/cwebp', 'cwebp']) {
    if (candidate === 'cwebp' || existsSync(candidate)) return candidate;
  }
  return 'cwebp';
}

function cmdCheck() {
  let ok = true;
  try {
    runTokenExport(true);
  } catch {
    ok = false;
  }

  if (!existsSync(MANIFEST_PATH)) {
    console.error('STALE: private/design/today/manifest.json does not exist.');
    console.error('Run on a Mac: scripts/today-pictures.sh refresh');
    process.exit(1);
  }

  const manifest = JSON.parse(readFileSync(MANIFEST_PATH, 'utf8'));
  const currentHash = computeUiTreeHash('HEAD');

  if (!Array.isArray(manifest.images) || manifest.images.length === 0) {
    console.error('STALE: private/design/today/manifest.json lists zero images.');
    ok = false;
  } else {
    const byScreen = new Map();
    for (const img of manifest.images) {
      if (!existsSync(join(IMAGES_DIR, img.file))) {
        console.error(`MISSING: private/design/today/images/${img.file}`);
        ok = false;
      }
      const key = `${img.platform}:${img.screen}`;
      if (!byScreen.has(key)) byScreen.set(key, new Set());
      byScreen.get(key).add(img.appearance);
    }
    for (const expectedKey of EXPECTED_SCREENS) {
      if (!byScreen.has(expectedKey)) {
        console.error(`INCOMPLETE: private/design/today/manifest.json is missing expected screen ${expectedKey}.`);
        ok = false;
      }
    }
    for (const [key, appearances] of [...byScreen.entries()].sort(([a], [b]) => a.localeCompare(b))) {
      for (const appearance of ['light', 'dark']) {
        if (!appearances.has(appearance)) {
          console.error(`INCOMPLETE: private/design/today/manifest.json is missing ${appearance} capture for ${key}.`);
          ok = false;
        }
      }
    }
  }

  if (manifest.uiTreeHash !== currentHash) {
    console.error(`STALE: Today renders uiTreeHash=${manifest.uiTreeHash} != HEAD uiTreeHash=${currentHash}`);
    console.error('Refresh on a Mac before drawing in Doop: scripts/today-pictures.sh refresh');
    ok = false;
  }

  if (!ok) process.exit(1);
  console.log(`OK: Influx Today renders are fresh (${manifest.images.length} images, uiTreeHash=${currentHash})`);
}

function readExportedShots(exportedDirs, platform, defaultMethod) {
  const namePattern = /^([a-z0-9][a-z0-9-]*)-(light|dark)$/;
  const shots = [];
  for (const dir of exportedDirs.split(',').filter(Boolean)) {
    const xcManifest = JSON.parse(readFileSync(join(dir, 'manifest.json'), 'utf8'));
    for (const test of xcManifest) {
      for (const a of test.attachments ?? []) {
        const human = (a.suggestedHumanReadableName ?? '').replace(/\.[a-z]+$/i, '');
        const raw = human.replace(/_\d+_[0-9A-F-]{36}$/i, '');
        const m = namePattern.exec(raw);
        if (!m || !/\.png$/i.test(a.exportedFileName)) continue;
        shots.push({
          name: raw,
          screen: m[1],
          appearance: m[2],
          platform,
          method: defaultMethod,
          source: join(dir, a.exportedFileName),
          capturedAt: a.timestamp ? new Date(a.timestamp * 1000).toISOString() : null,
          test: test.testIdentifier,
        });
      }
    }
  }
  return shots;
}

function cmdImport(argv) {
  const flags = parseFlags(argv);
  if (!flags.mac && !flags.ios) {
    console.error('Usage: today-pictures.mjs import [--mac <dir>] [--ios <dir>] [--mac-device <text>] [--ios-device <text>] [--xcode <text>]');
    process.exit(2);
  }
  const allShots = [];
  if (flags.mac) allShots.push(...readExportedShots(flags.mac, 'mac', 'in-process'));
  if (flags.ios) allShots.push(...readExportedShots(flags.ios, 'ios', 'simulator-screenshot'));
  if (allShots.length === 0) {
    console.error('No <screen>-<light|dark> PNG attachments found.');
    process.exit(1);
  }
  const seen = new Set();
  const byScreen = new Map();
  for (const s of allShots) {
    if (seen.has(s.name)) {
      console.error(`Duplicate attachment name: ${s.name}`);
      process.exit(1);
    }
    seen.add(s.name);
    const key = `${s.platform}:${s.screen}`;
    if (!byScreen.has(key)) byScreen.set(key, new Set());
    byScreen.get(key).add(s.appearance);
  }
  for (const expectedKey of EXPECTED_SCREENS) {
    if (!byScreen.has(expectedKey)) {
      console.error(`Incomplete render pack: missing expected screen ${expectedKey}.`);
      process.exit(1);
    }
  }
  for (const [key, appearances] of [...byScreen.entries()].sort(([a], [b]) => a.localeCompare(b))) {
    for (const appearance of ['light', 'dark']) {
      if (!appearances.has(appearance)) {
        console.error(`Incomplete render pack: missing ${appearance} capture for ${key}.`);
        process.exit(1);
      }
    }
  }

  const cwebp = findCwebp();
  rmSync(IMAGES_DIR, { recursive: true, force: true });
  mkdirSync(IMAGES_DIR, { recursive: true });

  const capturedAtFallback = new Date().toISOString();
  const images = [];
  for (const s of allShots.sort((a, b) => a.name.localeCompare(b.name))) {
    const file = `${s.name}.webp`;
    execFileSync(cwebp, ['-quiet', '-q', '86', s.source, '-o', join(IMAGES_DIR, file)]);
    images.push({
      file,
      platform: s.platform,
      screen: s.screen,
      appearance: s.appearance,
      method: s.method,
      test: s.test,
      capturedAt: s.capturedAt ?? capturedAtFallback,
    });
  }

  runTokenExport(false);

  const uiTreeHash = computeUiTreeHash('HEAD');
  const manifest = {
    schemaVersion: 1,
    app: 'Influx',
    uiTreeHash,
    uiPaths: UI_PATHS,
    xcode: flags.xcode || 'unknown',
    devices: {
      mac: flags['mac-device'] || null,
      ios: flags['ios-device'] || null,
    },
    generatedAt: capturedAtFallback,
    images,
  };
  writeFileSync(MANIFEST_PATH, `${JSON.stringify(manifest, null, 2)}\n`);
  console.log(`Imported ${images.length} Influx Today renders (uiTreeHash=${uiTreeHash})`);
}

const [cmd, ...rest] = process.argv.slice(2);
switch (cmd) {
  case 'check':
    cmdCheck();
    break;
  case 'export-tokens':
    runTokenExport(false);
    break;
  case 'ui-hash':
    console.log(computeUiTreeHash(rest[0] || 'HEAD'));
    break;
  case 'import':
    cmdImport(rest);
    break;
  default:
    console.error('Usage: today-pictures.mjs <check|export-tokens|ui-hash|import>');
    process.exit(2);
}
