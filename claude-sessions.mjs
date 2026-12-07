import { glob, readFile } from 'node:fs/promises';
import { homedir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const home = homedir();
const desktop = join(home, 'Library/Application Support/Claude');
const root = join(desktop, 'claude-code-sessions');
const sdk = process.argv[2] || join(home, '.emacs.d/agent-tools/lib/node_modules/@agentclientprotocol/claude-agent-acp/node_modules/@anthropic-ai/claude-agent-sdk/sdk.mjs');
const { listSessions } = await import(pathToFileURL(sdk).href);

async function readJson(file) {
  try {
    return JSON.parse(await readFile(file, 'utf8'));
  } catch (error) {
    if (error.code === 'ENOENT') return null;
    throw new Error('Cannot read Claude session metadata', { cause: error });
  }
}

const activeAccount = (await readJson(join(desktop, 'config.json')))?.lastKnownAccountUuid;
const accounts = new Map();
for (const name of ['.claude.json', '.claude.json.backup']) {
  const identity = (await readJson(join(home, name)))?.oauthAccount;
  if (identity?.accountUuid && identity.emailAddress && !accounts.has(identity.accountUuid)) {
    accounts.set(identity.accountUuid, identity.emailAddress);
  }
}

const sessions = new Map((await listSessions()).map(s => [s.sessionId, s]));
const byDir = new Map();
const records = new Map();
for await (const file of glob('*/*/local_*.json', { cwd: root })) {
  const record = await readJson(join(root, file));
  if (!record?.cliSessionId) continue;
  const accountId = file.split('/')[0];
  const key = accountId + '/' + record.cliSessionId;
  const previous = records.get(key);
  if (!previous || record.lastActivityAt > previous.record.lastActivityAt) {
    records.set(key, { record, accountId });
  }
}

const historyCopies = new Map();
const projects = join(process.env.CLAUDE_CONFIG_DIR || join(home, '.claude'), 'projects');
for await (const file of glob('*/*.jsonl', { cwd: projects })) {
  const id = file.split('/').pop().slice(0, -6);
  const copies = historyCopies.get(id) || [];
  copies.push(file);
  historyCopies.set(id, copies);
}
const rows = [];
for (const { record, accountId } of records.values()) {
  const session = sessions.get(record.cliSessionId);
  if (record.isArchived !== false || !record.title || !session?.cwd || session.archived) continue;
  let dir = session.cwd;
  // Migrated accounts can have a copy of one session under a newer worktree.
  if (record.cwd && record.cwd !== dir) {
    if (!byDir.has(record.cwd)) {
      const exact = await listSessions({ dir: record.cwd, includeWorktrees: false });
      byDir.set(record.cwd, new Set(exact.map(s => s.sessionId)));
    }
    if (byDir.get(record.cwd).has(session.sessionId)) dir = record.cwd;
  }
  const copies = historyCopies.get(session.sessionId) || [];
  const encoded = dir.replace(/[^a-zA-Z0-9]/g, '-');
  const transcript = copies.length === 1 ? copies[0] : copies.find(file => file.split('/')[0] === encoded);
  rows.push({
    title: record.title,
    dir,
    id: session.sessionId,
    updated: record.lastActivityAt || session.lastModified,
    account: accounts.get(accountId) || ('Profile ' + accountId.slice(0, 8)),
    active: accountId === activeAccount,
    historyCopies: copies.length,
    transcript: transcript ? join(projects, transcript) : undefined,
  });
}
console.log(JSON.stringify(rows.sort((a, b) => b.updated - a.updated)));
