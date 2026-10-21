#!/usr/bin/env node
// Synthetic UI acceptance inputs only. Never reads production data, changes an existing
// fixture, launches an app, sets global environment variables, or touches real preferences.
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const scenarios = ['empty', 'single', 'mixed', 'config', 'malformed', 'incompatible', 'save-failed'];
const providers = ['claude-code', 'cowork', 'qoder-cli', 'qoder-ide', 'qwen-work',
  'doubao-work', 'codex', 'workbuddy', 'cursor', 'opencode'];
const schemaVersion = 9;
const sha = bytes => crypto.createHash('sha256').update(bytes).digest('hex');
const jsonLine = value => JSON.stringify(value) + '\n';
const currentShanghaiDate = () => new Intl.DateTimeFormat('en-CA', {
  timeZone: 'Asia/Shanghai', year: 'numeric', month: '2-digit', day: '2-digit',
}).format(new Date());

export function prepareFixture({ root: requestedRoot, scenario, megabytes = 256, date = currentShanghaiDate() }) {
  if (!scenarios.includes(scenario)) throw new Error('Choose one of: ' + scenarios.join(', ') + '.');
  if (!requestedRoot || !path.isAbsolute(requestedRoot)) throw new Error('--root must be an absolute new directory inside /tmp.');
  if (!Number.isInteger(megabytes) || megabytes < 1 || megabytes > 2048) {
    throw new Error('--megabytes must be an integer from 1 through 2048 (mixed scenario only).');
  }
  if (!/^\d{4}-\d{2}-\d{2}$/.test(date) || new Date(`${date}T00:00:00Z`).toISOString().slice(0, 10) !== date) {
    throw new Error('--date must be a real YYYY-MM-DD date.');
  }
  const tmp = fs.realpathSync('/tmp');
  // The parent must already exist. Resolve it before creating anything so a symlink
  // cannot redirect fixture creation to the user's home or production state.
  const normalized = path.resolve(requestedRoot);
  const parent = fs.realpathSync(path.dirname(normalized));
  const root = path.join(parent, path.basename(normalized));
  if (root === tmp || !root.startsWith(tmp + path.sep)) throw new Error('Fixture root must remain inside the real /tmp directory.');
  try {
    fs.lstatSync(root);
    throw new Error('Fixture root already exists. Nothing is changed or removed; choose a new root.');
  } catch (error) { if (error.code !== 'ENOENT') throw error; }
  fs.mkdirSync(root, { mode: 0o700 }); // Exclusive creation: never use recursive here.
  const sourceHome = path.join(root, 'sources');
  const state = path.join(root, 'state');
  const configurationHome = path.join(root, 'configuration-home');
  for (const directory of [sourceHome, state, configurationHome]) fs.mkdirSync(directory, { mode: 0o700 });
  const timestamp = `${date}T04:00:00Z`; // Fixed noon in the product's Asia/Shanghai date bucket.
  const fileList = [];
  const expectedProviders = Object.fromEntries(providers.map(id => [id, { outcome: 'notFound', tokens: 0 }]));
  const manifest = {
    formatVersion: 1, synthetic: true, label: 'SYNTHETIC UI ACCEPTANCE DATA — NOT REAL USAGE',
    scenario, date, timestamp, timeZone: 'Asia/Shanghai', ledgerSchemaVersion: schemaVersion,
    registeredProviders: providers, expectedProviders, files: fileList,
    expectedTotalTokensAfterSuccessfulCompletion: 0, expectedPersistenceFailure: null,
    expectedFirstResultMilestone: false,
    isolation: { rootMode: '0700', fileMode: '0600', sourceHome: 'sources', state: 'state',
      configurationHome: 'configuration-home', networkAllowed: false, realCredentialsIncluded: false,
      realPreferencesTouched: false, appLaunchPerformed: false },
    launch: { independentAppRequired: true, testRootArgument: root, sourceHomeArgument: sourceHome,
      note: 'Embed this root with make-dev-app --test-root. Omit --source-home to use this root/sources.' },
    acceptance: [],
    cleanup: { quitIndependentTestAppFirst: true, restoreDirectoryPermissions: null,
      deleteOnlyThisNewFixtureRoot: root },
  };

  function write(relative, content) {
    const target = path.join(root, relative);
    fs.mkdirSync(path.dirname(target), { recursive: true, mode: 0o700 });
    fs.writeFileSync(target, content, { flag: 'wx', mode: 0o600 });
    fileList.push({ path: relative, bytes: Buffer.byteLength(content), sha256: sha(content) });
    return target;
  }
  function claudeRows(sessionId, zero = false) {
    return [
      { type: 'custom-title', sessionId, customTitle: `SYNTHETIC ${scenario} acceptance session` },
      { type: 'assistant', sessionId, timestamp, synthetic: true,
        message: { id: `msg_synthetic_${sessionId}`, model: 'claude-sonnet-4-5',
          content: [{ type: 'text', text: 'SYNTHETIC fixture. No real conversation.' }],
          usage: { input_tokens: zero ? 0 : 1000, output_tokens: zero ? 0 : 100,
            cache_creation_input_tokens: zero ? 0 : 50, cache_read_input_tokens: zero ? 0 : 100,
            cache_creation: { ephemeral_5m_input_tokens: zero ? 0 : 40, ephemeral_1h_input_tokens: zero ? 0 : 10 } } } },
    ];
  }
  const claudeRelative = 'sources/.claude/projects/synthetic-acceptance/synthetic-claude.jsonl';
  function addClaude() {
    write(claudeRelative, claudeRows('synthetic-claude').map(jsonLine).join(''));
    expectedProviders['claude-code'] = { outcome: 'ready', tokens: 1250, cachedTokens: 100,
      detail: { input: 1000, output: 100, cacheCreate5m: 40, cacheCreate1h: 10, cacheRead: 100, reasoning: 0 } };
    manifest.expectedTotalTokensAfterSuccessfulCompletion += 1250;
    manifest.expectedFirstResultMilestone = true;
  }
  function ledger(entries, version = schemaVersion) {
    return JSON.stringify({ schemaVersion: version, savedAt: timestamp, entries }, null, 2) + '\n';
  }
  function confirmedClaudeHistory() {
    return { filePath: path.join(root, claudeRelative), mtime: `${date}T03:00:00Z`, size: 1,
      records: [{ provider: 'claude-code', date, token: 4200, cachedToken: 1000 }],
      details: [{ provider: 'claude-code', date, sessionId: 'synthetic-claude',
        title: 'SYNTHETIC previously confirmed history', model: 'claude-sonnet-4-5', lastActivity: timestamp,
        input: 3000, output: 200, cacheCreate5m: 0, cacheCreate1h: 0, cacheRead: 1000,
        reasoning: 0, source: 'official' }] };
  }
  function codexRows(id, minute, input, output, cached) {
    const at = `${date}T04:${minute}:00Z`;
    const usage = { input_tokens: input, output_tokens: output, cached_input_tokens: cached,
      reasoning_output_tokens: 0, total_tokens: input + output };
    return [
      { timestamp: at, type: 'session_meta', payload: { id, source: 'cli', synthetic: true } },
      { timestamp: at, type: 'turn_context', payload: { model: 'synthetic-codex-model' } },
      { timestamp: at, type: 'event_msg', payload: { type: 'user_message', message: 'SYNTHETIC acceptance session; no real user content.' } },
      { timestamp: at, type: 'event_msg', payload: { type: 'token_count', info: {
        total_token_usage: usage, last_token_usage: usage } } },
    ];
  }
  function addLargeCodex() {
    const smallID = '00000000-0000-4000-8000-000000000001';
    const largeID = '00000000-0000-4000-8000-000000000002';
    const directory = `sources/.codex/sessions/${date.replaceAll('-', '/')}`;
    write(`${directory}/rollout-${date}T04-01-00-${smallID}.jsonl`, codexRows(smallID, '01', 600, 100, 50).map(jsonLine).join(''));
    const relative = `${directory}/rollout-${date}T04-02-00-${largeID}.jsonl`;
    const target = path.join(root, relative);
    const rows = codexRows(largeID, '02', 2000, 300, 200);
    const start = rows.slice(0, -1).map(jsonLine).join('');
    const end = jsonLine(rows.at(-1));
    const padding = jsonLine({ type: 'event_msg', synthetic: true,
      payload: { type: 'synthetic_padding', message: 'SYNTHETIC_NOT_REAL_DATA '.repeat(160) } });
    const count = Math.max(1, Math.ceil((megabytes * 1024 * 1024 - Buffer.byteLength(start + end)) / Buffer.byteLength(padding)));
    const descriptor = fs.openSync(target, 'wx', 0o600);
    const hash = crypto.createHash('sha256');
    let bytes = 0;
    function append(value) {
      const buffer = Buffer.from(value);
      let offset = 0;
      while (offset < buffer.length) offset += fs.writeSync(descriptor, buffer, offset, buffer.length - offset);
      hash.update(buffer); bytes += buffer.length;
    }
    try {
      append(start);
      // Bounded memory, no sparse file or malformed giant line: every filler row is valid JSONL.
      const batchSize = 256;
      const batch = padding.repeat(batchSize);
      for (let i = 0; i < Math.floor(count / batchSize); i++) append(batch);
      append(padding.repeat(count % batchSize));
      append(end);
    } finally { fs.closeSync(descriptor); }
    fileList.push({ path: relative, bytes, sha256: hash.digest('hex'), syntheticPaddingRows: count });
    write('sources/.codex/session_index.jsonl', [smallID, largeID].map((id, i) => jsonLine({
      id, thread_name: `SYNTHETIC ${i ? 'large' : 'small'} Codex acceptance session`, updated_at: timestamp,
    })).join(''));
    expectedProviders.codex = { outcome: 'ready', tokens: 3000, cachedTokens: 250,
      smallConfirmedSessionTokens: 700, largeSessionTokens: 2300 };
    manifest.expectedTotalTokensAfterSuccessfulCompletion += 3000;
    manifest.mixed = { requestedMegabytes: megabytes, actualLargeFileBytes: bytes,
      stopWhileLargeFileIsReading: { claudeTokensMustRemain: 1250,
        codexTokensIfSmallSessionAlreadyConfirmed: 700, largeIncompleteSessionMustNotCommit: true,
        expectedCodexOutcome: 'stopped' },
      afterRetryCompletes: { totalTokens: 4250, codexTokens: 3000, noDoubleCounting: true },
      note: 'Duration is not asserted. Increase --megabytes if this machine finishes before a manual stop can be clicked.' };
  }

  try {
    switch (scenario) {
      case 'empty':
        manifest.acceptance.push('No provider is reported as successfully read; no invented zero-usage success.',
          'The guide may be dismissed without setting the first-success milestone.');
        break;
      case 'single':
        addClaude();
        manifest.acceptance.push('Claude Code list and detail totals both equal 1250 synthetic tokens.',
          'Other nine providers remain absent, not failed.');
        break;
      case 'mixed':
        addClaude(); addLargeCodex();
        manifest.acceptance.push('Claude Code becomes usable while the large Codex source is still reading.',
          'Stop must cancel real reading, retain completed history, and allow a later retry without double counting.');
        break;
      case 'config': {
        write('sources/.qoder/projects/synthetic-acceptance/synthetic-qoder.jsonl',
          claudeRows('synthetic-qoder', true).map(jsonLine).join(''));
        write('sources/.qwenworkcn/projects/synthetic-acceptance/synthetic-qwen.jsonl',
          claudeRows('synthetic-qwen', true).map(jsonLine).join(''));
        write('sources/.qwenworkcn/logs/sessions/synthetic-project/synthetic-qwen/segments/synthetic-segment.jsonl',
          jsonLine({ type: 'model.response.completed', ts: timestamp, request_id: 'synthetic-qwen-request',
            synthetic: true, data: { model: 'synthetic-qwen-model', input_tokens: 0, output_tokens: 0,
              cache_read_input_tokens: 0, cache_creation_input_tokens: 0 } }));
        for (const profile of ['.zshrc', '.bash_profile']) {
          write('configuration-home/' + profile, '# SYNTHETIC fixture: usage recording is deliberately not enabled.\n');
        }
        for (const id of ['qoder-cli', 'qwen-work']) expectedProviders[id] = { outcome: 'needsConfiguration', tokens: 0 };
        manifest.acceptance.push('Qoder CLI and Qwen Work are detected but explicitly need configuration.',
          'Enabling in the UI may modify only configuration-home; no production profile or launchctl changes.',
          'Opening configuration is not itself a first successful usage read.');
        break;
      }
      case 'malformed': {
        write(claudeRelative, claudeRows('synthetic-claude').map(jsonLine).join('') + '{"type":"assistant","SYNTHETIC_BROKEN":\n');
        const originalLedger = ledger([confirmedClaudeHistory()]);
        write('state/file-cache.json', originalLedger);
        expectedProviders['claude-code'] = { outcome: 'failed', failure: 'malformedData',
          tokens: 4200, cachedTokens: 1000, preservedConfirmedHistory: true };
        manifest.expectedTotalTokensAfterSuccessfulCompletion = null;
        manifest.expectedDisplayedConfirmedTokens = 4200;
        manifest.expectedFirstResultMilestone = false; // Restoring history is not a successful new read.
        manifest.originalLedgerSHA256 = sha(originalLedger);
        manifest.acceptance.push('Report malformedData and retain the previously confirmed 4200-token list/detail entry.',
          'Do not replace history with the 1250-token partial parse or zero. The new read is not successful.',
          'With new isolated preferences, restored history alone must not set the first-success milestone.');
        break;
      }
      case 'incompatible': {
        addClaude();
        const future = JSON.stringify({ schemaVersion: 999, savedAt: timestamp, entries: [],
          syntheticFutureData: 'SYNTHETIC future ledger; must remain byte-for-byte unchanged.' }, null, 2) + '\n';
        write('state/file-cache.json', future);
        manifest.originalLedgerSHA256 = sha(future);
        manifest.expectedPersistenceFailure = 'cacheIncompatible';
        manifest.acceptance.push('Show the incompatible-history warning; never reset or overwrite the future-version file.',
          'Newly read synthetic data may be shown in memory, but must not be described as safely persisted.');
        break;
      }
      case 'save-failed': {
        if (process.getuid?.() === 0) throw new Error('The save-failed scenario must run as a normal user, not root.');
        addClaude();
        const originalLedger = ledger([]);
        write('state/file-cache.json', originalLedger);
        manifest.originalLedgerSHA256 = sha(originalLedger);
        manifest.expectedPersistenceFailure = 'saveFailed';
        manifest.isolation.stateMode = '0500';
        manifest.cleanup.restoreDirectoryPermissions = { path: path.join(root, 'state'), mode: '0700' };
        manifest.acceptance.push('Load the valid empty ledger, display 1250 newly read tokens, and report saveFailed.',
          'Do not say that this new result survives a restart. The original empty ledger must remain unchanged.',
          'After restoring only this fixture state directory to 0700, retry and verify successful persistence.');
        break;
      }
    }
    // Do not alter log dates to make them appear recent: the content date above is the explicit test date.
    const expectationPath = path.join(root, 'fixture-expectations.json');
    fs.writeFileSync(expectationPath, JSON.stringify(manifest, null, 2) + '\n', { flag: 'wx', mode: 0o600 });
    if (scenario === 'save-failed') fs.chmodSync(state, 0o500); // Only this invocation's freshly created state.
    return { root, expectationPath, manifest };
  } catch (error) {
    // Do not delete roots here, even on failure. The caller can inspect and remove only
    // this newly created synthetic root; no existing data or permissions were touched.
    throw new Error(`Fixture generation failed inside its newly created temporary root (${scenario}). No existing root was modified.`, { cause: error });
  }
}

function main() {
  const args = process.argv.slice(2);
  const options = {};
  for (let i = 0; i < args.length; i += 2) {
    if (!['--root', '--scenario', '--megabytes', '--date'].includes(args[i]) || !args[i + 1]) {
      throw new Error('Use --root /tmp/NEW_NAME --scenario empty|single|mixed|config|malformed|incompatible|save-failed [--megabytes 256] [--date YYYY-MM-DD].');
    }
    options[args[i].slice(2)] = args[i + 1];
  }
  if (options.megabytes !== undefined) options.megabytes = Number(options.megabytes);
  const result = prepareFixture(options);
  console.log(JSON.stringify({ synthetic: true, scenario: result.manifest.scenario,
    root: result.root, expectations: result.expectationPath,
    totalTokens: result.manifest.expectedTotalTokensAfterSuccessfulCompletion,
    expectedPersistenceFailure: result.manifest.expectedPersistenceFailure,
    restoreStatePermissionsBeforeCleanup: result.manifest.cleanup.restoreDirectoryPermissions }, null, 2));
}

if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  try { main(); }
  catch (error) { console.error(error.message); process.exitCode = 1; }
}
