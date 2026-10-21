// Diagnostics deliberately expose only these fixed categories, never filesystem paths,
// SQLite messages, database names, table names, or values from the selected sources.
const categories = new Set(['sourceChanged', 'sourceMissing', 'permissionDenied', 'diskFull',
  'readOnlyFilesystem', 'databaseBusy', 'timeout', 'notSQLite', 'invalidDatabase',
  'cannotOpen', 'readOnlyDatabase', 'ioFailure', 'unsupportedSQLiteFeature',
  'invalidSQLiteCommand', 'unexpectedJournalMode', 'unsafeSource', 'unclassifiedFailure']);

export class SnapshotIssue extends Error {
  constructor(category) {
    super('A private snapshot operation failed.');
    this.snapshotCategory = categories.has(category) ? category : 'unclassifiedFailure';
  }
}

export function snapshotErrorCategory(error) {
  if (error instanceof SnapshotIssue) return error.snapshotCategory;
  const codes = { EACCES: 'permissionDenied', EPERM: 'permissionDenied', ENOSPC: 'diskFull',
    EROFS: 'readOnlyFilesystem', ENOENT: 'sourceMissing', ETIMEDOUT: 'timeout', EIO: 'ioFailure' };
  if (codes[error?.code]) return codes[error.code];
  const message = String(error?.stderr ?? ''); // Match locally; never return the original text.
  for (const [pattern, category] of [
    [/not a database/i, 'notSQLite'], [/malformed|corrupt/i, 'invalidDatabase'],
    [/locked|busy/i, 'databaseBusy'], [/permission denied/i, 'permissionDenied'],
    [/database or disk is full|no space left/i, 'diskFull'],
    [/unable to open/i, 'cannotOpen'], [/readonly|read-only/i, 'readOnlyDatabase'],
    [/disk I\/O/i, 'ioFailure'], [/no such function|unknown function|no such collation/i, 'unsupportedSQLiteFeature'],
    [/syntax error|unknown command/i, 'invalidSQLiteCommand'],
  ]) if (pattern.test(message)) return category;
  return 'unclassifiedFailure';
}

export const isRetryableSnapshotError = category => ['sourceChanged', 'databaseBusy', 'timeout'].includes(category);

export function snapshotSourceCategory(relative) {
  const roots = [
    ['.claude/projects', 'claude-code'],
    ['Library/Application Support/Claude/local-agent-mode-sessions', 'cowork'],
    ['.qoder/projects', 'qoder-cli-transcripts'], ['.qoder/logs/sessions', 'qoder-cli-segments'],
    ['.qwenworkcn/logs/sessions', 'qwen-work-segments'], ['.qwenworkcn/projects', 'qwen-work-transcripts'],
    ['.codex/sessions', 'codex-active'], ['.codex/archived_sessions', 'codex-archived'],
    ['.codex/session_index.jsonl', 'codex-index'], ['.workbuddy/projects', 'workbuddy'],
    ['.local/share/opencode', 'opencode'],
    ['Library/Application Support/Qoder/SharedClientCache/cache/db', 'qoder-ide'],
    ['Library/Application Support/QwenWorkCN/data/agents.db', 'qwen-work-agents'],
  ];
  return roots.find(([root]) => relative === root || relative.startsWith(root + '/'))?.[1]
    ?? 'unclassified-allowlisted-source';
}
