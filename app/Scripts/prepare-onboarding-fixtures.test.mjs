import test, { afterEach } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { prepareFixture } from './prepare-onboarding-fixtures.mjs';

const ownedRoots = [];
const newRoot = () => {
  const root = path.join(fs.realpathSync('/tmp'), 'usagebar-fixture-selftest-' + crypto.randomUUID());
  ownedRoots.push(root);
  return root;
};
afterEach(() => {
  for (const root of ownedRoots.splice(0)) {
    if (!fs.existsSync(root)) continue;
    const state = path.join(root, 'state');
    if (fs.existsSync(state) && !fs.lstatSync(state).isSymbolicLink()) fs.chmodSync(state, 0o700);
    fs.rmSync(root, { recursive: true }); // Only roots allocated by this test invocation.
  }
});
const create = (scenario, extra = {}) => prepareFixture({ root: newRoot(), scenario, date: '2026-10-03', megabytes: 1, ...extra });
const read = (root, relative) => fs.readFileSync(path.join(root, relative), 'utf8');

test('rejects an existing root without touching it or its permissions', () => {
  const root = newRoot();
  fs.mkdirSync(root, { mode: 0o700 });
  fs.writeFileSync(path.join(root, 'do-not-touch'), 'original', { mode: 0o600 });
  assert.throws(() => prepareFixture({ root, scenario: 'empty' }), /already exists/);
  assert.equal(read(root, 'do-not-touch'), 'original');
  assert.deepEqual(fs.readdirSync(root), ['do-not-touch']);
});
test('rejects paths outside /tmp and symlinked parents pointing outside /tmp', () => {
  assert.throws(() => prepareFixture({ root: '/usagebar-fixture-never-create', scenario: 'empty' }), /inside the real/);
  const owner = newRoot();
  fs.mkdirSync(owner, { mode: 0o700 });
  fs.symlinkSync('/', path.join(owner, 'outside'));
  assert.throws(() => prepareFixture({ root: path.join(owner, 'outside', 'usagebar-never-create'), scenario: 'empty' }), /inside the real/);
});
test('empty has private directories, ten absent tools and no successful result', () => {
  const { root, manifest } = create('empty');
  assert.equal(fs.statSync(root).mode & 0o777, 0o700);
  assert.equal(fs.statSync(path.join(root, 'fixture-expectations.json')).mode & 0o777, 0o600);
  assert.equal(Object.keys(manifest.expectedProviders).length, 10);
  assert.ok(Object.values(manifest.expectedProviders).every(p => p.outcome === 'notFound'));
  assert.equal(manifest.expectedFirstResultMilestone, false);
});
test('single uses real Claude field shapes and a 1250-token fixed synthetic amount', () => {
  const { root, manifest } = create('single');
  const row = read(root, manifest.files[0].path).trim().split('\n').map(JSON.parse).find(r => r.type === 'assistant');
  const u = row.message.usage;
  assert.equal(u.input_tokens + u.output_tokens + u.cache_creation_input_tokens + u.cache_read_input_tokens, 1250);
  assert.ok(row.sessionId && row.timestamp && row.message.model !== '<synthetic>');
  assert.equal(manifest.expectedTotalTokensAfterSuccessfulCompletion, 1250);
});
test('mixed has valid large JSONL, a completed small Codex session, and exact completion totals', () => {
  const { root, manifest } = create('mixed');
  const large = manifest.files.find(file => file.syntheticPaddingRows);
  assert.ok(large.bytes >= 1024 * 1024);
  const lines = read(root, large.path).trim().split('\n').map(JSON.parse);
  assert.equal(lines[0].type, 'session_meta');
  assert.equal(lines.at(-1).payload.type, 'token_count');
  assert.equal(lines.at(-1).payload.info.total_token_usage.total_tokens, 2300);
  assert.equal(manifest.expectedProviders.codex.smallConfirmedSessionTokens, 700);
  assert.equal(manifest.expectedTotalTokensAfterSuccessfulCompletion, 4250);
});
test('configuration scenario detects zero-usage tools but does not enable either setting', () => {
  const { root, manifest } = create('config');
  for (const id of ['qoder-cli', 'qwen-work']) assert.equal(manifest.expectedProviders[id].outcome, 'needsConfiguration');
  for (const profile of ['.zshrc', '.bash_profile']) assert.ok(!read(root, 'configuration-home/' + profile).includes('EXPOSE_TOKEN_USAGE'));
  assert.equal(manifest.expectedFirstResultMilestone, false);
});
test('malformed source is newer/different from valid confirmed 4200-token history', () => {
  const { root, manifest } = create('malformed');
  const cache = JSON.parse(read(root, 'state/file-cache.json'));
  assert.equal(cache.schemaVersion, 9);
  assert.equal(cache.entries[0].records[0].token, 4200);
  const content = fs.readFileSync(cache.entries[0].filePath, 'utf8');
  assert.throws(() => JSON.parse(content.trim().split('\n').at(-1)));
  assert.notEqual(Buffer.byteLength(content), cache.entries[0].size);
  assert.equal(manifest.expectedProviders['claude-code'].failure, 'malformedData');
  assert.equal(manifest.expectedFirstResultMilestone, false);
});
test('future schema is explicit and the original bytes have a verifiable fingerprint', () => {
  const { root, manifest } = create('incompatible');
  const bytes = read(root, 'state/file-cache.json');
  assert.equal(JSON.parse(bytes).schemaVersion, 999);
  assert.equal(crypto.createHash('sha256').update(bytes).digest('hex'), manifest.originalLedgerSHA256);
  assert.equal(manifest.expectedPersistenceFailure, 'cacheIncompatible');
});
test('save-failed only blocks its newly created state directory and leaves a readable valid ledger', { skip: process.getuid?.() === 0 }, () => {
  const { root, manifest } = create('save-failed');
  assert.equal(fs.statSync(path.join(root, 'state')).mode & 0o777, 0o500);
  assert.equal(JSON.parse(read(root, 'state/file-cache.json')).schemaVersion, 9);
  assert.throws(() => fs.writeFileSync(path.join(root, 'state', 'write-probe'), 'synthetic', { flag: 'wx' }), error => ['EACCES', 'EPERM'].includes(error.code));
  assert.equal(manifest.cleanup.restoreDirectoryPermissions.path, path.join(root, 'state'));
  fs.chmodSync(path.join(root, 'state'), 0o700);
  fs.writeFileSync(path.join(root, 'state', 'write-probe'), 'synthetic', { flag: 'wx', mode: 0o600 });
});
