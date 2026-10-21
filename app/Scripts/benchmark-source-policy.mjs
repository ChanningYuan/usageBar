// Keep snapshot collection and metadata comparison on the same source boundary.
// This predicate only examines the link's own relative name; never resolve or follow it.
export const selectedSourceExtension = /\.(jsonl|db|sqlite|sqlite3)(-(wal|shm|journal))?$/;

const coworkRoot = 'Library/Application Support/Claude/local-agent-mode-sessions';

export function isIrrelevantCoworkSymlink(relative) {
  // Both measured Cowork implementations enumerate JSONL transcripts without following
  // directory links. Exclude only non-source links below that exact root. Preserve the
  // stricter rejection of every potentially selected file and every other tool's links.
  return relative.startsWith(coworkRoot + '/')
    && !relative.split('/').some(component => component === '.' || component === '..')
    && !selectedSourceExtension.test(relative);
}
