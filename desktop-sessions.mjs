import { glob, readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';

const desktop = join(homedir(), 'Library/Application Support/Claude');
const { lastKnownAccountUuid } = JSON.parse(await readFile(join(desktop, 'config.json'), 'utf8'));
if (!/^[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(lastKnownAccountUuid))
  throw new Error('Cannot identify the active Claude Desktop account');
const root = join(desktop, 'claude-code-sessions', lastKnownAccountUuid);
const { listSessions } = await import(process.argv[2]);
const local = new Map((await listSessions()).map(s => [s.sessionId, s]));
const rows = new Map();
for await (const file of glob('*/local_*.json', { cwd: root })) {
  let record;
  try { record = JSON.parse(await readFile(join(root, file), 'utf8')); }
  catch { continue; }
  if (record.isArchived !== false || !record.title) continue;
  const session = local.get(record.cliSessionId);
  if (!session?.cwd) continue;
  const updated = record.lastActivityAt || session.lastModified;
  const previous = rows.get(session.sessionId);
  if (!previous || updated > previous[3])
    rows.set(session.sessionId, [record.title, session.cwd, session.sessionId, updated]);
}
console.log(JSON.stringify([...rows.values()].sort((a,b) => b[3]-a[3])));
