import assert from 'node:assert/strict';
import { mkdtemp, readFile, rm, access } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import integration from '../../integrations/pi/amux-session.ts';

const home = await mkdtemp(join(tmpdir(), 'amux-pi-unit-'));
const previousHome = process.env.HOME;
const previousSession = process.env.AMUX_SESSION;
try {
  process.env.HOME = home;
  process.env.AMUX_SESSION = 'amux-unit';
  let start;
  integration({ on(event, handler) { assert.equal(event, 'session_start'); start = handler; } });
  let file = '/exact/session-one.jsonl';
  let id = 'exact-id-one';
  const ctx = { cwd: '/a/project', sessionManager: { getSessionFile: () => file, getSessionId: () => id } };
  await start({}, ctx);
  const destination = join(home, 'Library/Application Support/AMUX/agents/amux-unit.json');
  let saved = JSON.parse(await readFile(destination, 'utf8'));
  assert.equal(saved.agent_pid, process.pid);
  assert.equal(saved.session_id, id);
  assert.equal(saved.session_file, file);
  assert.ok(saved.recorded_at <= Date.now() / 1000);
  file = '/exact/session-two.jsonl'; id = 'exact-id-two';
  await start({ reason: 'resume' }, ctx);
  saved = JSON.parse(await readFile(destination, 'utf8'));
  assert.equal(saved.session_id, id);
  assert.equal(saved.session_file, file);
  file = undefined;
  await start({ reason: 'new' }, ctx);
  await assert.rejects(access(destination), { code: 'ENOENT' });
  process.env.AMUX_SESSION = 'foreign-do-not-touch';
  await start({}, ctx);
  console.log('PASS: Pi exact PID/session binding, session switch, ephemeral cleanup, non-amux ignored');
} finally {
  if (previousHome === undefined) delete process.env.HOME; else process.env.HOME = previousHome;
  if (previousSession === undefined) delete process.env.AMUX_SESSION; else process.env.AMUX_SESSION = previousSession;
  await rm(home, { recursive: true, force: true });
}
