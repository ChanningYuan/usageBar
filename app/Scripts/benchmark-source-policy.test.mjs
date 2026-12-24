import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import { fileURLToPath } from 'node:url';
import { spawn, spawnSync, execFileSync } from 'node:child_process';
import { isIrrelevantCoworkSymlink } from './benchmark-source-policy.mjs';
import { snapshotErrorCategory, snapshotSourceCategory } from './benchmark-snapshot-diagnostics.mjs';

const coworkRoot = 'Library/Application Support/Claude/local-agent-mode-sessions';
const runner = fileURLToPath(new URL('./benchmark-initialization.mjs', import.meta.url));
const ownedRoots = [];
afterEach(() => {
  for (const root of ownedRoots.splice(0)) fs.rmSync(root, { recursive: true, force: true });
});

function fixture(linkRelative) {
  const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'usagebar-source-policy-test-'));
  ownedRoots.push(root);
  const sourceHome = path.join(root, 'source');
  const outside = path.join(root, 'outside-source');
  const bin = path.join(root, 'bin');
  const workspace = path.join(root, 'measurement');
  for (const dir of [sourceHome, outside, bin, path.join(root, 'before'), path.join(root, 'after')]) {
    fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
  }
  // Following this directory link would either leak a source outside the allowlist or
  // trip the credential-like name guard. Neither is allowed, even in a test snapshot.
  fs.writeFileSync(path.join(outside, 'credentials.jsonl'), 'synthetic-do-not-read\n', { mode: 0o600 });
  if (linkRelative) {
    const link = path.join(sourceHome, linkRelative);
    fs.mkdirSync(path.dirname(link), { recursive: true, mode: 0o700 });
    fs.symlinkSync(outside, link);
  }
  for (const version of ['before', 'after']) {
    fs.writeFileSync(path.join(root, version, 'Package.swift'), '// synthetic test project\n');
  }
  // Intercept only this child's measurement command. No Swift toolchain, provider,
  // network, or real user data is invoked by these script-level regression tests.
  fs.writeFileSync(path.join(bin, 'swift'), `#!${process.execPath}
const phase = process.env.USAGEBAR_BENCHMARK_PHASE;
const sample = Number(process.env.USAGEBAR_BENCHMARK_SAMPLE);
const ids = Array.from({length:9}, (_, i) => 'synthetic-'+i);
if (process.cwd().endsWith('/after')) ids.push('dsh','antigravity','pi');
else ids.push('cursor');
const providers = ids.map(provider => ({provider, entryHash:'same', dailyHash:'same', detailHash:'same', seconds:0, result:'success'}));
if (process.env.USAGEBAR_EXPECT_SYNTHETIC_SQLITE_ROWS) {
  const database = require('node:path').join(process.env.USAGEBAR_SOURCE_HOME, process.env.USAGEBAR_SYNTHETIC_DATABASE);
  const count = require('node:child_process').execFileSync('/usr/bin/sqlite3', ['-readonly', database, 'SELECT count(*) FROM probe;'], {encoding:'utf8'}).trim();
  if (count !== process.env.USAGEBAR_EXPECT_SYNTHETIC_SQLITE_ROWS) process.exit(2);
}
console.log('USAGEBAR_BENCHMARK_JSON '+JSON.stringify({phase,sample,providers,networkDisabled:true,scanContextEnabled:process.cwd().endsWith('/after')}));
`, { mode: 0o700 });
  return { root, sourceHome, outside, bin, workspace };
}

function run(f, freeze = true) {
  return spawnSync(process.execPath, [runner,
    '--before-project', path.join(f.root, 'before'), '--after-project', path.join(f.root, 'after'),
    '--source-home', f.sourceHome, '--workspace', f.workspace, '--confirm-read-real-data',
    ...(freeze ? ['--freeze-sources'] : []),
  ], { encoding: 'utf8', timeout: 15000, env: { ...process.env, PATH: f.bin + path.delimiter + process.env.PATH,
    ...(f.expectedRows ? { USAGEBAR_EXPECT_SYNTHETIC_SQLITE_ROWS: String(f.expectedRows),
      USAGEBAR_SYNTHETIC_DATABASE: f.databaseRelative } : {}) } });
}

test('main-only WAL database is normalized privately and a quoted backup path works', () => {
  const f = fixture();
  const original = path.join(f.outside, 'original.db');
  execFileSync('/usr/bin/sqlite3', [original,
    'PRAGMA journal_mode=WAL; CREATE TABLE probe(id INTEGER PRIMARY KEY); INSERT INTO probe VALUES (1); PRAGMA wal_checkpoint(TRUNCATE);']);
  f.databaseRelative = '.local/share/opencode/synthetic "quoted" database.db';
  f.expectedRows = 1;
  const source = path.join(f.sourceHome, f.databaseRelative);
  fs.mkdirSync(path.dirname(source), { recursive: true, mode: 0o700 });
  fs.copyFileSync(original, source); // Deliberately omit sidecars, as in Qoder/Qwen's source state.
  const before = fs.readFileSync(source);
  assert.equal(before[18], 2); // SQLite WAL write-format header.
  assert.equal(fs.existsSync(source + '-wal'), false);
  const result = run(f);
  assert.equal(result.status, 0, result.stderr);
  assert.deepEqual(fs.readFileSync(source), before);
  assert.equal(fs.existsSync(source + '-wal'), false);
  assert.equal(fs.existsSync(source + '-shm'), false);
  const report = JSON.parse(fs.readFileSync(path.join(f.workspace, 'benchmark-report.json'), 'utf8'));
  assert.equal(report.snapshot.sqliteDatabaseCount, 1);
  assert.equal(report.snapshot.productionSQLiteConnections, 0);
});

test('private journal normalization preserves rows committed only to a copied WAL', async () => {
  const f = fixture();
  const original = path.join(f.outside, 'original.db');
  // Keep this synthetic writer open so its committed WAL has not been checkpointed
  // into the main file. No connection ever opens the benchmark source files.
  const writer = spawn('/usr/bin/sqlite3', [original], { stdio: ['pipe', 'pipe', 'pipe'] });
  try {
    await new Promise((resolve, reject) => {
      const timeout = setTimeout(() => reject(new Error('Synthetic SQLite writer did not become ready.')), 5000);
      writer.on('error', error => { clearTimeout(timeout); reject(error); });
      let output = '';
      writer.stdout.on('data', data => {
        output += data;
        if (output.includes('ready')) { clearTimeout(timeout); resolve(); }
      });
      writer.stdin.write("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; CREATE TABLE probe(id INTEGER PRIMARY KEY); INSERT INTO probe VALUES (1),(2); SELECT 'ready';\n");
    });
    f.databaseRelative = '.local/share/opencode/synthetic-wal.db';
    f.expectedRows = 2;
    const source = path.join(f.sourceHome, f.databaseRelative);
    fs.mkdirSync(path.dirname(source), { recursive: true, mode: 0o700 });
    for (const suffix of ['', '-wal']) fs.copyFileSync(original + suffix, source + suffix);
    const mainBefore = fs.readFileSync(source), walBefore = fs.readFileSync(source + '-wal');
    assert.ok(walBefore.length > 32);
    const result = run(f);
    assert.equal(result.status, 0, result.stderr);
    assert.deepEqual(fs.readFileSync(source), mainBefore);
    assert.deepEqual(fs.readFileSync(source + '-wal'), walBefore);
    assert.equal(fs.existsSync(source + '-shm'), false);
  } finally {
    writer.stdin.end();
    await new Promise(resolve => writer.once('close', resolve));
  }
});

test('non-SQLite .db fails once with safe source/stage/category and cleans private work', () => {
  const f = fixture();
  const relative = 'Library/Application Support/Qoder/SharedClientCache/cache/db/private-name.db';
  fs.mkdirSync(path.dirname(path.join(f.sourceHome, relative)), { recursive: true, mode: 0o700 });
  fs.writeFileSync(path.join(f.sourceHome, relative), 'synthetic not a database, private payload');
  const result = run(f);
  assert.equal(result.status, 1);
  assert.match(result.stderr, /source=qoder-ide stage=normalize-private-journal category=notSQLite attempt=1/);
  assert.ok(!result.stderr.includes('private-name') && !result.stderr.includes('private payload'));
  assert.ok(!result.stderr.includes('Retrying'));
  assert.equal(fs.existsSync(f.workspace), false);
});

test('snapshot diagnostics return only fixed categories, not upstream details', () => {
  assert.equal(snapshotErrorCategory({ code: 'EACCES', path: '/private-name' }), 'permissionDenied');
  assert.equal(snapshotErrorCategory({ stderr: 'Error: unable to open private-name secret' }), 'cannotOpen');
  assert.equal(snapshotErrorCategory({ stderr: 'Error: private-name secret custom failure' }), 'unclassifiedFailure');
  assert.equal(snapshotSourceCategory('Library/Application Support/Qoder/SharedClientCache/cache/db/private-name.db'), 'qoder-ide');
});

test('only non-source links strictly below the Cowork root can be excluded', () => {
  assert.equal(isIrrelevantCoworkSymlink(coworkRoot + '/session/artifact'), true);
  assert.equal(isIrrelevantCoworkSymlink(coworkRoot), false);
  assert.equal(isIrrelevantCoworkSymlink(coworkRoot + '-other/artifact'), false);
  assert.equal(isIrrelevantCoworkSymlink(coworkRoot + '/../artifact'), false);
  for (const suffix of ['jsonl', 'db', 'sqlite', 'sqlite3', 'db-wal', 'sqlite-shm', 'sqlite3-journal']) {
    assert.equal(isIrrelevantCoworkSymlink(coworkRoot + '/session/data.' + suffix), false);
  }
  assert.equal(isIrrelevantCoworkSymlink('.claude/projects/artifact'), false);
});

test('snapshot excludes and counts an irrelevant Cowork link without following its external target', () => {
  const f = fixture(coworkRoot + '/session/artifact');
  const result = run(f);
  assert.equal(result.status, 0, result.stderr);
  const report = JSON.parse(fs.readFileSync(path.join(f.workspace, 'benchmark-report.json'), 'utf8'));
  assert.equal(report.snapshot.excludedIrrelevantSymlinkCount, 1);
  assert.equal(report.snapshot.sourceFileCount, 0);
  assert.equal(report.snapshot.frozenBytes, 0);
  assert.equal(report.runs.length, 12);
  assert.ok(report.runs.every(row => row.sourceMetadataCoverageComplete));
  assert.ok(report.comparisons.every(row => row.sourceMetadataComparable));
  assert.equal(fs.readFileSync(path.join(f.outside, 'credentials.jsonl'), 'utf8'), 'synthetic-do-not-read\n');
  assert.deepEqual(fs.readdirSync(f.workspace), ['benchmark-report.json']);
});

test('Pi sessions count as logs and added tools are not compared against a removed tool', () => {
  const f = fixture();
  const agent = path.join(f.sourceHome, '.pi/agent');
  fs.mkdirSync(path.join(agent, 'sessions'), {recursive:true});
  fs.writeFileSync(path.join(agent, 'sessions', 'example.jsonl'), '{}');
  fs.writeFileSync(path.join(agent, 'auth.jsonl'), 'outside the session tree');
  const result = run(f);
  assert.equal(result.status, 0, result.stderr);
  const report = JSON.parse(fs.readFileSync(path.join(f.workspace, 'benchmark-report.json'), 'utf8'));
  assert.equal(report.snapshot.logFileCount, 1);
  for (const comparison of report.comparisons) {
    assert.deepEqual(comparison.addedProviders, ['dsh', 'antigravity', 'pi']);
    assert.deepEqual(comparison.removedProviders, ['cursor']);
    assert.equal(comparison.providers.length, 9);
  }
});

test('live metadata counts the same excluded link without reducing source coverage', () => {
  const f = fixture(coworkRoot + '/session/artifact');
  const result = run(f, false);
  assert.equal(result.status, 0, result.stderr);
  const report = JSON.parse(fs.readFileSync(path.join(f.workspace, 'benchmark-report.json'), 'utf8'));
  assert.ok(report.runs.every(row => row.sourceMetadataCoverageComplete
    && row.excludedIrrelevantSymlinkCount === 1 && row.excludedIrrelevantSymlinkCountAfter === 1));
  assert.ok(report.comparisons.every(row => row.sourceMetadataComparable));
});

for (const [label, relative] of [
  ['Cowork JSONL source', coworkRoot + '/session/.claude/projects/session.jsonl'],
  ['other tool root', '.claude/projects/artifact'],
]) {
  test(`snapshot still rejects a link in ${label} and cleans private work`, () => {
    const f = fixture(relative);
    const result = run(f);
    assert.equal(result.status, 1);
    assert.match(result.stderr, /selected source contains a symbolic link/);
    assert.equal(fs.existsSync(f.workspace), false);
    assert.equal(result.stdout.includes('completed'), false);
  });
}
