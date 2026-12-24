#!/usr/bin/env node
// Runs an already-built, opt-in XCTest harness. It never builds, installs, launches the GUI,
// reads account credentials, deliberately writes source files, or keeps raw test ledgers after completion.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import os from 'node:os';
import { execFileSync, spawn } from 'node:child_process';
import { isIrrelevantCoworkSymlink, selectedSourceExtension as selectedExtension } from './benchmark-source-policy.mjs';
import { SnapshotIssue, snapshotErrorCategory, isRetryableSnapshotError, snapshotSourceCategory } from './benchmark-snapshot-diagnostics.mjs';

const args = process.argv.slice(2);
const options = {};
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--confirm-read-real-data') options.confirm = true;
  else if (args[i] === '--freeze-sources') options.freeze = true;
  else if (/^--(before-project|after-project|before-scratch|after-scratch|source-home|workspace)$/.test(args[i])) {
    if (!args[i + 1] || args[i + 1].startsWith('--')) throw new Error('Missing option value.');
    options[args[i].slice(2)] = args[++i];
  } else throw new Error('Unknown benchmark option.');
}
for (const name of ['before-project', 'after-project', 'source-home', 'workspace']) {
  if (!options[name] || !path.isAbsolute(options[name])) throw new Error(`An absolute --${name} is required.`);
}
if (!options.confirm) throw new Error('Pass --confirm-read-real-data only after approving local read-only measurements.');
function canonicalNewPath(input) {
  let parent = path.resolve(input);
  const suffix = [];
  while (!fs.existsSync(parent)) { suffix.unshift(path.basename(parent)); parent = path.dirname(parent); }
  return path.join(fs.realpathSync(parent), ...suffix);
}
const workspace = canonicalNewPath(options.workspace);
if (fs.existsSync(workspace)) throw new Error('The benchmark workspace must not already exist; nothing is overwritten.');
const sourceHome = fs.realpathSync(options['source-home']);
const sourceState = path.join(sourceHome, 'Library/Application Support/usageBar');
if (workspace === '/' || workspace === sourceHome || workspace.startsWith(sourceHome + path.sep)) {
  throw new Error('The benchmark workspace must be separate from production data.');
}
for (const name of ['before-project', 'after-project']) {
  if (!fs.existsSync(path.join(options[name], 'Package.swift'))) throw new Error('Both projects must be prebuilt Swift packages.');
}
fs.mkdirSync(workspace, { recursive: true, mode: 0o700 });
const key = crypto.randomBytes(32);
const digest = value => crypto.createHmac('sha256', key).update(JSON.stringify(value)).digest('hex');

// Allowlisted source roots for the before/after comparison; never crawl the entire home.
// This observes file metadata only. A stable fingerprint is NOT a substitute for immutable inputs.
const sourceRoots = [
  '.claude/projects', 'Library/Application Support/Claude/local-agent-mode-sessions',
  '.qoder/projects', '.qoder/logs/sessions', '.qwenworkcn/logs/sessions', '.qwenworkcn/projects',
  '.codex/sessions', '.codex/archived_sessions', '.codex/session_index.jsonl',
  '.workbuddy/projects', '.local/share/opencode', '.pi/agent/sessions',
  'Library/Application Support/Qoder/SharedClientCache/cache/db',
  'Library/Application Support/QwenWorkCN/data/agents.db',
  'Library/Application Support/QwenWorkCN/data/agents.db-wal',
];
const mirrorNames = ['cursor-usage-capture.jsonl', 'qwen-work-billings.json', 'doubao-work.json'];
const mirrorDirectory = path.join(workspace, 'private-input-mirrors');
const runsDirectory = path.join(workspace, 'private-runs');
const frozenDirectory = path.join(workspace, 'private-frozen-sources');
const sqliteStagingDirectory = path.join(workspace, 'private-sqlite-staging');
fs.mkdirSync(mirrorDirectory, { mode: 0o700 });
fs.mkdirSync(runsDirectory, { mode: 0o700 });
const mirrors = [];
let activeSourceHome = sourceHome;
let snapshotSummary;
const snapshotRetries = 3;
const sqliteMain = /\.(db|sqlite|sqlite3)$/;
const sqliteSidecar = /\.(db|sqlite|sqlite3)-(wal|shm|journal)$/;
const within = (file, root) => file === root || file.startsWith(root + path.sep);

function signature(info) {
  return info ? [info.dev, info.ino, info.size, info.mtimeMs, info.ctimeMs].join(':') : 'missing';
}

function safeSourceStat(file) {
  try {
    const info = fs.lstatSync(file);
    if (!info.isFile() || info.isSymbolicLink() || !within(fs.realpathSync(file), sourceHome)) {
      throw new SnapshotIssue('unsafeSource');
    }
    return info;
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw new SnapshotIssue(snapshotErrorCategory(error));
  }
}

function privateParent(file) {
  fs.mkdirSync(path.dirname(file), { recursive: true, mode: 0o700 });
}

function copyStableFile(source, target) {
  privateParent(target);
  for (let attempt = 0; attempt < snapshotRetries; attempt++) {
    const before = safeSourceStat(source);
    if (!before) throw new Error('A selected source disappeared before its snapshot; nothing was silently omitted.');
    try {
      fs.copyFileSync(source, target, fs.constants.COPYFILE_EXCL | fs.constants.COPYFILE_FICLONE);
      fs.chmodSync(target, 0o600);
      const after = safeSourceStat(source);
      if (signature(before) === signature(after) && fs.statSync(target).size === before.size) {
        fs.utimesSync(target, before.atimeMs / 1000, before.mtimeMs / 1000);
        return before.size;
      }
    } catch {
      // Retry only inside this invocation's private snapshot, never alter the live source.
    }
    fs.rmSync(target, { force: true });
  }
  throw new Error('A source kept changing or could not be copied safely after three attempts; no benchmark was started.');
}

function collectFrozenInputs() {
  const files = new Map();
  let absentRoots = 0;
  let excludedIrrelevantSymlinkCount = 0;
  function visit(relative, root = false) {
    const file = path.join(sourceHome, relative);
    let info;
    try { info = fs.lstatSync(file); }
    catch (error) {
      if (root && error.code === 'ENOENT') { absentRoots++; return; }
      throw new Error('A selected source could not be enumerated; no file was silently skipped.');
    }
    if (info.isSymbolicLink()) {
      if (isIrrelevantCoworkSymlink(relative)) { excludedIrrelevantSymlinkCount++; return; }
      throw new Error('A selected source contains a symbolic link; snapshotting requires review.');
    }
    if (info.isDirectory()) {
      for (const name of fs.readdirSync(file).sort()) visit(path.join(relative, name));
    } else if (info.isFile() && selectedExtension.test(relative)) {
      // These roots contain provider logs/databases, not login files. Refuse credential-like
      // names as an additional boundary instead of silently adding an auth file to the snapshot.
      if (/(^|\/)(auth|credentials?|tokens?|secrets?|keychains?)([._-]|$)/i.test(relative)) {
        throw new Error('A credential-like filename appeared in the source allowlist; review it without reading its contents.');
      }
      safeSourceStat(file);
      files.set(relative, info);
    }
  }
  for (const root of sourceRoots) visit(root, true);
  return { files, absentRoots, excludedIrrelevantSymlinkCount };
}

function sqliteQuote(value) {
  // The sqlite shell accepts C-style escapes in double-quoted dot-command arguments.
  return '"' + value.replaceAll('\\', '\\\\').replaceAll('"', '\\"')
    .replaceAll('\n', '\\n').replaceAll('\r', '\\r') + '"';
}

function freezeSQLite(relative, index) {
  const source = path.join(sourceHome, relative);
  const target = path.join(frozenDirectory, relative);
  const stage = path.join(sqliteStagingDirectory, String(index));
  const stagedDB = path.join(stage, 'source.db');
  // Do not open the production database with SQLite at all: even a read-only connection
  // can need a shared-memory sidecar. First capture stable raw DB/WAL/journal files privately,
  // then normalize only that private copy's journal, back it up read-only and verify it.
  // A WAL-mode main file with no sidecars cannot reliably open read-only on macOS SQLite;
  // DELETE mode materializes/checkpoints the private WAL without touching production.
  const suffixes = ['', '-wal', '-journal'];
  for (let attempt = 0; attempt < snapshotRetries; attempt++) {
    let phase = 'prepare-private-directories';
    try {
      privateParent(target);
      fs.mkdirSync(stage, { recursive: true, mode: 0o700 });
      phase = 'source-metadata';
      const before = suffixes.map(suffix => safeSourceStat(source + suffix));
      if (!before[0]) throw new SnapshotIssue('sourceMissing');
      phase = 'copy-source-files';
      for (let i = 0; i < suffixes.length; i++) {
        if (!before[i]) continue;
        const copied = stagedDB + suffixes[i];
        fs.copyFileSync(source + suffixes[i], copied, fs.constants.COPYFILE_EXCL | fs.constants.COPYFILE_FICLONE);
        fs.chmodSync(copied, 0o600);
        if (fs.statSync(copied).size !== before[i].size) throw new SnapshotIssue('sourceChanged');
      }
      phase = 'verify-source-stability';
      const after = suffixes.map(suffix => safeSourceStat(source + suffix));
      if (before.some((info, i) => signature(info) !== signature(after[i]))) throw new SnapshotIssue('sourceChanged');
      phase = 'normalize-private-journal';
      const stagedJournalMode = execFileSync('/usr/bin/sqlite3', [stagedDB, '.timeout 1000', 'PRAGMA journal_mode=DELETE;'],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 1024 * 1024 }).trim();
      if (stagedJournalMode !== 'delete') throw new SnapshotIssue('unexpectedJournalMode');
      phase = 'backup-private-database';
      execFileSync('/usr/bin/sqlite3', ['-readonly', stagedDB, '.timeout 1000', `.backup ${sqliteQuote(target)}`],
        { stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 1024 * 1024 });
      phase = 'secure-private-output';
      fs.chmodSync(target, 0o600);
      // Only the newly created private database is modified here. DELETE mode prevents
      // provider read-only connections from creating WAL/shared-memory files in the frozen input.
      phase = 'normalize-private-output';
      const journalMode = execFileSync('/usr/bin/sqlite3', [target, 'PRAGMA journal_mode=DELETE;'],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 1024 * 1024 }).trim();
      if (journalMode !== 'delete') throw new SnapshotIssue('unexpectedJournalMode');
      phase = 'verify-private-integrity';
      const check = execFileSync('/usr/bin/sqlite3', ['-readonly', target, 'PRAGMA quick_check;'],
        { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], timeout: 15000, maxBuffer: 1024 * 1024 }).trim();
      if (check !== 'ok') throw new SnapshotIssue('invalidDatabase');
      phase = 'finalize-private-output';
      fs.utimesSync(target, before[0].atimeMs / 1000, before[0].mtimeMs / 1000);
      fs.rmSync(stage, { recursive: true, force: true });
      return fs.statSync(target).size;
    } catch (error) {
      const category = snapshotErrorCategory(error);
      const retrying = isRetryableSnapshotError(category) && attempt + 1 < snapshotRetries;
      const diagnostic = `source=${snapshotSourceCategory(relative)} stage=${phase} category=${category} attempt=${attempt + 1}`;
      fs.rmSync(stage, { recursive: true, force: true });
      fs.rmSync(target, { force: true });
      for (const suffix of ['-wal', '-shm', '-journal']) fs.rmSync(target + suffix, { force: true });
      if (!retrying) throw new Error(`Database snapshot failed: ${diagnostic}; no benchmark was started.`);
      console.error(`Retrying a transient private snapshot failure: ${diagnostic}.`);
    }
  }
  throw new Error('A database could not be snapshotted and verified after three attempts; no benchmark was started.');
}

function freezeSources() {
  fs.mkdirSync(frozenDirectory, { mode: 0o700 });
  fs.mkdirSync(sqliteStagingDirectory, { mode: 0o700 });
  const before = collectFrozenInputs();
  const summary = { sourceFileCount: before.files.size,
    sourceBytes: [...before.files.values()].reduce((sum, info) => sum + info.size, 0),
    excludedIrrelevantSymlinkCount: before.excludedIrrelevantSymlinkCount,
    absentAllowlistedRoots: before.absentRoots, logFileCount: 0, sqliteDatabaseCount: 0,
    sqliteSidecarCount: 0, frozenBytes: 0, retriesPerFileMaximum: snapshotRetries,
    logConsistency: 'stat-verified-before-and-after-each-copy',
    databaseConsistency: 'stable-private-db-wal-capture-private-journal-normalization-readonly-backup-and-quick-check',
    frozenDatabaseJournalMode: 'delete',
    productionSQLiteConnections: 0, globalAtomicSnapshot: false };
  for (const [relative] of before.files) {
    if (relative.endsWith('.jsonl')) {
      summary.frozenBytes += copyStableFile(path.join(sourceHome, relative), path.join(frozenDirectory, relative));
      summary.logFileCount++;
    } else if (sqliteMain.test(relative)) {
      summary.frozenBytes += freezeSQLite(relative, summary.sqliteDatabaseCount);
      summary.sqliteDatabaseCount++;
    } else if (sqliteSidecar.test(relative)) {
      const base = relative.replace(/-(wal|shm|journal)$/, '');
      if (!before.files.has(base)) throw new Error('An orphan database sidecar was found; it was not silently skipped.');
      // WAL/journal changes are merged by backup; shared memory is rebuilt only in private staging.
      summary.sqliteSidecarCount++;
    }
  }
  const after = collectFrozenInputs();
  if (JSON.stringify([...before.files.keys()].sort()) !== JSON.stringify([...after.files.keys()].sort())) {
    throw new Error('The selected source file set changed during snapshotting; rerun explicitly instead of omitting new or removed files.');
  }
  fs.rmSync(sqliteStagingDirectory, { recursive: true, force: true });
  return summary;
}

try { for (const name of mirrorNames) {
  const source = path.join(sourceState, name);
  if (!fs.existsSync(source)) continue;
  const resolved = fs.realpathSync(source);
  if (!resolved.startsWith(sourceHome + path.sep) || !fs.statSync(resolved).isFile()) {
    throw new Error('A source mirror is not a regular file inside the selected source home.');
  }
  copyStableFile(source, path.join(mirrorDirectory, name));
  const bytes = fs.readFileSync(path.join(mirrorDirectory, name));
  mirrors.push([name, crypto.createHmac('sha256', key).update(bytes).digest('hex')]);
}
  if (options.freeze) {
    snapshotSummary = freezeSources();
    activeSourceHome = frozenDirectory;
    console.log(`Frozen inputs ready: ${snapshotSummary.logFileCount} log files, ${snapshotSummary.sqliteDatabaseCount} databases, ${snapshotSummary.frozenBytes} bytes.`);
  }
} catch (error) {
  fs.rmSync(runsDirectory, { recursive: true, force: true });
  fs.rmSync(mirrorDirectory, { recursive: true, force: true });
  fs.rmSync(frozenDirectory, { recursive: true, force: true });
  fs.rmSync(sqliteStagingDirectory, { recursive: true, force: true });
  fs.rmdirSync(workspace);
  // Do not echo Node filesystem errors, which include private names and paths.
  console.error('Unable to prepare the private input snapshot safely; no benchmark was started.');
  if (error instanceof Error && !('code' in error)) console.error(error.message);
  process.exit(1);
}

function sourceInventory() {
  const rows = [];
  let complete = true;
  let excludedIrrelevantSymlinkCount = 0;
  function visit(relative) {
    const file = path.join(activeSourceHome, relative);
    let info;
    try { info = fs.lstatSync(file); }
    catch (error) {
      if (error.code !== 'ENOENT') complete = false;
      rows.push([relative, error.code === 'ENOENT' ? 'missing' : 'unreadable']);
      return;
    }
    if (info.isSymbolicLink()) {
      if (isIrrelevantCoworkSymlink(relative)) { excludedIrrelevantSymlinkCount++; return; }
      complete = false; rows.push([relative, 'symlink-not-followed']); return;
    }
    if (info.isDirectory()) {
      let names;
      try { names = fs.readdirSync(file).sort(); }
      catch { complete = false; rows.push([relative, 'unreadable']); return; }
      for (const name of names) visit(path.join(relative, name));
    } else if (info.isFile() && selectedExtension.test(relative)) {
      rows.push([relative, info.size, info.mtimeMs, info.ctimeMs]);
    }
  }
  for (const root of sourceRoots) visit(root);
  return { hash: digest(rows), complete, excludedIrrelevantSymlinkCount };
}

function runOne(project, scratch, testRoot, phase, sample, version) {
  return new Promise((resolve, reject) => {
    const command = ['test', '-c', 'release', '--skip-build', '--filter', 'UsageBenchmarkTests.testRegisteredProvidersBenchmark'];
    if (scratch) command.push('--scratch-path', scratch);
    const child = spawn('swift', command, {
      cwd: project,
      env: { ...process.env, USAGEBAR_TEST_ROOT: testRoot, USAGEBAR_SOURCE_HOME: activeSourceHome,
        XDG_DATA_HOME: path.join(activeSourceHome, '.local/share'),
        USAGEBAR_ALLOW_NETWORK: '0', USAGEBAR_BENCHMARK: '1', USAGEBAR_BENCHMARK_KEY: key.toString('hex'),
        USAGEBAR_BENCHMARK_PHASE: phase, USAGEBAR_BENCHMARK_SAMPLE: String(sample) },
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let pending = '';
    let report;
    let sawInvalidReport = false;
    // Deliberately do not echo generic XCTest logs, which may contain private filesystem paths.
    child.stdout.on('data', data => {
      pending += data.toString();
      const lines = pending.split('\n'); pending = lines.pop();
      for (const line of lines) if (line.startsWith('USAGEBAR_BENCHMARK_JSON ')) {
        try { report = JSON.parse(line.slice('USAGEBAR_BENCHMARK_JSON '.length)); }
        catch { sawInvalidReport = true; }
      }
    });
    child.stderr.resume();
    child.on('error', () => reject(new Error('Benchmark process could not start.')));
    child.on('close', code => {
      if (code !== 0 || !report || sawInvalidReport) {
        reject(new Error(`Benchmark did not produce a valid report (exit ${code}); build and diagnose separately.`));
      } else if (report.providers.length !== (version === 'before' ? 10 : 12) || !report.networkDisabled) {
        reject(new Error('Benchmark violated provider-count or network-isolation requirements.'));
      } else if (report.scanContextEnabled !== (version === 'after')) {
        reject(new Error('Benchmark build has the wrong scan context mode; rebuild the correct before/after target.'));
      } else resolve(report);
    });
  });
}

const report = { formatVersion: 1, scope: 'local-source-reading-not-ui-or-network',
  coldDefinition: 'fresh-usagebar-ledger-not-a-flushed-operating-system-file-cache',
  environment: { platform: process.platform, osRelease: os.release(), architecture: os.arch(),
    processor: os.cpus()[0]?.model ?? 'unavailable', memoryBytes: os.totalmem(), buildMode: 'release' },
  inputMode: options.freeze ? 'frozen-allowlisted-sources-and-local-mirrors' : 'live-read-only-sources-with-frozen-local-mirrors',
  sourceMetadataIsNotImmutableContentProof: true,
  snapshot: snapshotSummary,
  mirrorSeedHash: digest(mirrors), runs: [], comparisons: [], status: 'running' };
const reportPath = path.join(workspace, 'benchmark-report.json');
try {
  for (let sample = 1; sample <= 3; sample++) {
    // Alternate order so one version is not always favored by the OS filesystem cache.
    const versions = sample % 2 ? ['before', 'after'] : ['after', 'before'];
    for (const version of versions) {
      const testRoot = path.join(runsDirectory, `${version}-${sample}`);
      const state = path.join(testRoot, 'state');
      fs.mkdirSync(state, { recursive: true, mode: 0o700 });
      for (const [name] of mirrors) {
        fs.copyFileSync(path.join(mirrorDirectory, name), path.join(state, name), fs.constants.COPYFILE_EXCL);
        fs.chmodSync(path.join(state, name), 0o600);
      }
      for (const phase of ['cold', 'warm']) {
        const inputBefore = sourceInventory();
        const measurement = await runOne(options[`${version}-project`], options[`${version}-scratch`], testRoot, phase, sample, version);
        const inputAfter = sourceInventory();
        report.runs.push({ version, inputBeforeHash: inputBefore.hash, inputAfterHash: inputAfter.hash,
          sourceMetadataStable: inputBefore.hash === inputAfter.hash,
          excludedIrrelevantSymlinkCount: inputBefore.excludedIrrelevantSymlinkCount,
          excludedIrrelevantSymlinkCountAfter: inputAfter.excludedIrrelevantSymlinkCount,
          sourceMetadataCoverageComplete: inputBefore.complete && inputAfter.complete, ...measurement });
        console.log(`${version} ${phase} sample ${sample}: completed (${measurement.providers.length} tools).`);
      }
    }
  }
  for (const sample of [1, 2, 3]) for (const phase of ['cold', 'warm']) {
    const before = report.runs.find(r => r.version === 'before' && r.sample === sample && r.phase === phase);
    const after = report.runs.find(r => r.version === 'after' && r.sample === sample && r.phase === phase);
    const stableInputs = [before, after].every(r => r.sourceMetadataStable && r.sourceMetadataCoverageComplete)
      && before.inputBeforeHash === after.inputBeforeHash;
    report.comparisons.push({ sample, phase, sourceMetadataComparable: stableInputs,
      addedProviders: after.providers.filter(a => !before.providers.some(b => b.provider === a.provider)).map(a => a.provider),
      removedProviders: before.providers.filter(b => !after.providers.some(a => a.provider === b.provider)).map(b => b.provider),
      providers: before.providers.filter(b => after.providers.some(a => a.provider === b.provider)).map(b => {
        const a = after.providers.find(p => p.provider === b.provider);
        return { provider: b.provider, entryHashEqual: b.entryHash === a.entryHash,
          dailyHashEqual: b.dailyHash === a.dailyHash, detailHashEqual: b.detailHash === a.detailHash,
          beforeSeconds: b.seconds, afterSeconds: a.seconds, beforeResult: b.result, afterResult: a.result };
      }) });
  }
  report.status = 'measured-not-accepted';
} catch (error) {
  report.status = 'incomplete';
  process.exitCode = 1;
  // Errors produced by this runner are fixed safe summaries, never upstream stderr or source contents.
  console.error(error.message);
} finally {
  try {
    fs.writeFileSync(reportPath, JSON.stringify(report, null, 2) + '\n', { mode: 0o600, flag: 'wx' });
  } finally {
    fs.rmSync(runsDirectory, { recursive: true, force: true });
    fs.rmSync(mirrorDirectory, { recursive: true, force: true });
    fs.rmSync(frozenDirectory, { recursive: true, force: true });
    fs.rmSync(sqliteStagingDirectory, { recursive: true, force: true });
  }
}
