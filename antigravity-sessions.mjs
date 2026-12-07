import { execFileSync } from 'node:child_process';
import { existsSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';

function query(includeUnindexed) {
  return `
SELECT s.conversation_id AS id, s.title, s.workspace_uris AS uris,
       CAST((julianday(s.last_modified_time) - 2440587.5) * 86400000 AS INTEGER) AS updated
FROM conversation_summaries AS s
LEFT JOIN (SELECT conversation_id, MIN(CASE WHEN trim(archived) = '0' THEN 1 ELSE 0 END) AS active
           FROM conversations_fts GROUP BY conversation_id) AS visible
ON visible.conversation_id = s.conversation_id
WHERE COALESCE(visible.active, ${includeUnindexed ? 1 : 0}) = 1
ORDER BY s.last_modified_time DESC`;
}
function records(store, openMode) {
  const root = join(homedir(), '.gemini', store);
  const db = join(root, 'conversation_summaries.db');
  if (!existsSync(db)) return [];
  const uri = pathToFileURL(db).href + (existsSync(db + '-wal') ? '?mode=ro' : '?immutable=1');
  const rows = JSON.parse(execFileSync('sqlite3', ['-readonly', '-json', uri, query(store === 'antigravity-cli')],
    { encoding: 'utf8' }) || '[]');
  return rows.filter(({id}) => existsSync(join(root, 'conversations', id + '.db')))
    .map(({id, title, uris, updated}) => {
      const uri = JSON.parse(uris || '[]').find(s => s.startsWith('file://'));
      return {id, title, dir: uri ? fileURLToPath(uri) : '', updated,
              account: 'Account unrecorded', openMode};
    });
}

const cli = records('antigravity-cli', 'antigravity-cli');
const cliIds = new Set(cli.map(row => row.id));
const desktop = records('antigravity', 'antigravity-desktop').filter(row => !cliIds.has(row.id));
console.log(JSON.stringify([...cli, ...desktop]));
