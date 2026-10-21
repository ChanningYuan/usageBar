#!/usr/bin/env node
// Prepare a pinned Git revision + runtime isolation only. Does not build or run anything.
// The output is exclusively for UsageBenchmarkTests, never for GUI/app installation.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { execFileSync } from 'node:child_process';

const args = process.argv.slice(2);
const options = {};
for (let i = 0; i < args.length; i += 2) {
  if (!['--repo', '--destination', '--ref'].includes(args[i]) || !args[i + 1]) {
    throw new Error('Use --repo and --destination, with optional --ref (default HEAD).');
  }
  options[args[i].slice(2)] = args[i + 1];
}
if (![options.repo, options.destination].every(value => value && path.isAbsolute(value))) {
  throw new Error('Both paths must be absolute.');
}
const repo = fs.realpathSync(options.repo);
function canonicalNewPath(input) {
  let parent = path.resolve(input);
  const suffix = [];
  while (!fs.existsSync(parent)) { suffix.unshift(path.basename(parent)); parent = path.dirname(parent); }
  return path.join(fs.realpathSync(parent), ...suffix);
}
const destination = canonicalNewPath(options.destination);
if (fs.existsSync(destination)) throw new Error('Destination must not already exist. No existing files are overwritten.');
if (destination.startsWith(repo + path.sep)) throw new Error('Keep the disposable baseline outside the source repository.');
const requestedRef = options.ref ?? 'HEAD';
if (requestedRef.startsWith('-')) throw new Error('The baseline ref must be a Git revision, not an option.');
const revision = execFileSync('git', ['rev-parse', '--verify', `${requestedRef}^{commit}`], { cwd: repo, encoding: 'utf8' }).trim();
console.log(`Baseline revision resolved to ${revision}${options.ref ? ' (explicit --ref)' : ' (default HEAD)'}.`);
const archived = execFileSync('git', ['archive', '--format=tar', revision, 'app'], { cwd: repo, maxBuffer: 128 * 1024 * 1024 });
const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const changes = [];
fs.mkdirSync(destination, { recursive: true, mode: 0o700 });
try {
  execFileSync('/usr/bin/tar', ['-xf', '-', '-C', destination], { input: archived, maxBuffer: 1024 * 1024 });
  const app = path.join(destination, 'app');
  const source = path.join(app, 'Sources');
  if (fs.existsSync(path.join(source, 'usageBarCore/ScanContext.swift'))
      || fs.existsSync(path.join(source, 'usageBarCore/ScanCheckpointStore.swift'))) {
    throw new Error('Selected revision already contains the new scan implementation; choose and review an earlier baseline.');
  }
  function rewrite(relative, rule, transform) {
    const file = path.join(source, relative);
    const before = fs.readFileSync(file, 'utf8');
    const after = transform(before);
    if (after === before) throw new Error(`Isolation rule did not match: ${rule}`);
    fs.writeFileSync(file, after);
    changes.push({ file: 'app/Sources/' + relative, rule, beforeHash: sha(before), afterHash: sha(after) });
  }
  function exact(relative, rule, old, replacement) {
    rewrite(relative, rule, sourceText => {
      if (sourceText.split(old).length !== 2) throw new Error(`Isolation rule must match exactly once: ${rule}`);
      return sourceText.replace(old, replacement);
    });
  }
  // Only identifiers for the source home and settings domain change; parsing code is not copied.
  for (const module of ['usageBarCore', 'usageBarProviders', 'usageBar']) {
    for (const name of fs.readdirSync(path.join(source, module)).filter(name => name.endsWith('.swift'))) {
      const relative = module + '/' + name;
      const old = fs.readFileSync(path.join(source, relative), 'utf8');
      if (!/FileManager\.default\.homeDirectoryForCurrentUser|fm\.homeDirectoryForCurrentUser|UserDefaults\.standard/.test(old)) continue;
      rewrite(relative, 'runtime-home-and-preferences-only', text => {
        let result = text.replaceAll('FileManager.default.homeDirectoryForCurrentUser', 'UsageRuntime.sourceHomeDirectory')
          .replaceAll('fm.homeDirectoryForCurrentUser', 'UsageRuntime.sourceHomeDirectory')
          .replaceAll('UserDefaults.standard', 'UsageRuntime.defaults');
        if (module !== 'usageBarCore' && !result.includes('import usageBarCore')) {
          const firstImport = result.match(/^import (Foundation|SwiftUI|AppKit)$/m);
          if (!firstImport) throw new Error('No safe import insertion point.');
          result = result.replace(firstImport[0], firstImport[0] + '\nimport usageBarCore');
        }
        return result;
      });
    }
  }
  for (const name of ['FileMtimeCache', 'RateLimitStore']) {
    exact(`usageBarCore/${name}.swift`, `${name}-state-path`,
      '        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!\n        let dir = appSupport.appendingPathComponent("usageBar", isDirectory: true)',
      '        let dir = UsageRuntime.stateDirectory');
  }
  exact('usageBarCore/QuotaHistoryStore.swift', 'quota-history-state-path',
    '        let appSupport = FileManager.default\n            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!\n        return appSupport.appendingPathComponent("usageBar", isDirectory: true)',
    '        return UsageRuntime.stateDirectory');
  exact('usageBarCore/RemotePricing.swift', 'pricing-state-path',
    '        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]\n            .appendingPathComponent("usageBar", isDirectory: true)',
    '        UsageRuntime.stateDirectory');
  exact('usageBarCore/RemotePricing.swift', 'pricing-network-gate',
    '    public func refreshIfNeeded() async {',
    '    public func refreshIfNeeded() async {\n        guard UsageRuntime.allowsNetwork else { return }');
  exact('usageBarProviders/QwenWorkBillingStore.swift', 'qwen-mirror-state-path',
    '        let base = FileManager.default\n            .urls(for: .applicationSupportDirectory, in: .userDomainMask).first!\n        return base.appendingPathComponent("usageBar", isDirectory: true)',
    '        return UsageRuntime.stateDirectory');
  exact('usageBarProviders/DoubaoWorkStore.swift', 'doubao-mirror-state-path',
    '        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!\n            .appendingPathComponent("usageBar", isDirectory: true)',
    '        UsageRuntime.stateDirectory');
  exact('usageBarProviders/CursorProvider.swift', 'cursor-mirror-state-path',
    '        UsageRuntime.sourceHomeDirectory\n            .appendingPathComponent("Library/Application Support/usageBar/cursor-usage-capture.jsonl")',
    '        UsageRuntime.stateDirectory\n            .appendingPathComponent("cursor-usage-capture.jsonl")');
  exact('usageBarProviders/OpenCodeProvider.swift', 'isolated-source-home-instead-of-ambient-xdg',
    '        if let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {',
    '        if !UsageRuntime.isIsolated, let xdg = ProcessInfo.processInfo.environment["XDG_DATA_HOME"], !xdg.isEmpty {');
  // These are the only two files copied from the working tree, both test infrastructure.
  for (const relative of ['app/Sources/usageBarCore/UsageRuntime.swift', 'app/Tests/usageBarCoreTests/UsageBenchmarkTests.swift']) {
    const target = path.join(destination, relative);
    if (fs.existsSync(target)) throw new Error('Selected revision already contains a benchmark support file; review the baseline strategy.');
    const bytes = fs.readFileSync(path.join(repo, relative));
    fs.writeFileSync(target, bytes, { flag: 'wx' });
    changes.push({ file: relative, rule: 'benchmark-infrastructure-only', afterHash: sha(bytes) });
  }
  // Only the old test target gets this flag. No new scan implementation is copied or compiled here.
  const packagePath = path.join(app, 'Package.swift');
  const packageBefore = fs.readFileSync(packagePath, 'utf8');
  const testTargetPath = '            path: "Tests/usageBarCoreTests"';
  if (packageBefore.includes('USAGEBAR_BASELINE_BENCHMARK') || packageBefore.split(testTargetPath).length !== 2) {
    throw new Error('Cannot safely scope the baseline flag to exactly one test target.');
  }
  const packageAfter = packageBefore.replace(testTargetPath,
    testTargetPath + ',\n            swiftSettings: [.define("USAGEBAR_BASELINE_BENCHMARK")]');
  fs.writeFileSync(packagePath, packageAfter);
  changes.push({ file: 'app/Package.swift', rule: 'old-benchmark-test-target-only-compile-flag',
    beforeHash: sha(packageBefore), afterHash: sha(packageAfter) });
  fs.writeFileSync(path.join(destination, 'baseline-manifest.json'), JSON.stringify({
    formatVersion: 1, requestedRef, revision, archiveHash: sha(archived), purpose: 'local-provider-benchmark-only-never-launch-gui',
    copiedWorkingTreeFiles: ['UsageRuntime.swift', 'UsageBenchmarkTests.swift'],
    benchmarkTestCompileFlag: 'USAGEBAR_BASELINE_BENCHMARK', expectedScanContextEnabled: false,
    parsingCancellationCheckpointAndUIChangesIncluded: false, changes,
  }, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
  console.log(`Prepared baseline ${revision}; only runtime isolation and benchmark support were applied. No build or execution performed.`);
} catch (error) {
  // Only this invocation's new disposable tree is removed. Never touch the source repository.
  fs.rmSync(destination, { recursive: true, force: true });
  throw error;
}
