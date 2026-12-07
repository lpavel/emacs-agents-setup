import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { join } from 'node:path';

const home = process.env.CODEX_HOME || join(homedir(), '.codex');
const sql = `select id, cwd as dir, rollout_path as transcript, coalesce(nullif(name,''),nullif(title,''),'Untitled') as title,
                    coalesce(updated_at_ms,updated_at*1000) as updated,creator_account_id,creator_user_id
               from threads
              where archived=0 and (thread_source in ('user','agent_created_thread')
                 or (thread_source is null and source in ('cli','vscode','exec','appServer')))
              order by updated desc`;
const rows = JSON.parse(execFileSync('/usr/bin/sqlite3', ['-readonly','-json',join(home,'state_5.sqlite'),sql],
  {encoding:'utf8',maxBuffer:64*1024*1024}).trim() || '[]');

let identity = {};
try {
  const token = JSON.parse(readFileSync(join(home,'auth.json'),'utf8')).tokens?.id_token;
  if (token) identity = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8'));
} catch { /* Signed-out and API-key-only profiles still have local history. */ }
const auth = identity['https://api.openai.com/auth'] || {};
function owner(account,user) {
  if (!account && !user) return 'Account unrecorded';
  const person = user && user === (auth.chatgpt_user_id || auth.user_id) && identity.email
    ? identity.email : user ? 'User ' + user.slice(-8) : '';
  return [person, account ? 'Account ' + account.slice(0,8) : ''].filter(Boolean).join(' / ');
}
console.log(JSON.stringify(rows.map(({creator_account_id,creator_user_id,...row}) =>
  ({...row,account:owner(creator_account_id,creator_user_id)}))));
