/// Pi extension installed in ~/.pi/agent/extensions for Pi users. Same text as
/// integrations/pi/amux-session.ts, which its tests run (a test checks they match).
public enum PiExtension {
    public static let source = #"""
import type { ExtensionAPI } from "@earendil-works/pi-coding-agent";
import { homedir } from "node:os";
import { join } from "node:path";
import { mkdir, rename, writeFile, rm } from "node:fs/promises";
import { randomUUID } from "node:crypto";

export default function (pi: ExtensionAPI) {
  pi.on("session_start", async (_event, ctx) => {
    const amuxSession = process.env.AMUX_SESSION;
    if (!amuxSession || !/^amux-[A-Za-z0-9._-]{1,80}$/.test(amuxSession)) return;
    const sessionFile = ctx.sessionManager.getSessionFile();
    const directory = join(homedir(), "Library/Application Support/AMUX/agents");
    const destination = join(directory, `${amuxSession}.json`);
    const temporary = join(directory, `.${amuxSession}.${randomUUID()}.tmp`);
    if (!sessionFile) {
      // A switch to an ephemeral session must not leave an older resumable record.
      await rm(destination, { force: true });
      return;
    }
    const record = {
      agent: "pi",
      session_id: ctx.sessionManager.getSessionId(),
      session_file: sessionFile,
      cwd: ctx.cwd,
      agent_pid: process.pid,
      recorded_at: Date.now() / 1000,
    };
    try {
      await mkdir(directory, { recursive: true, mode: 0o700 });
      await writeFile(temporary, `${JSON.stringify(record)}\n`, { mode: 0o600 });
      await rename(temporary, destination);
    } catch (error) {
      console.error("AMUX could not save Pi session metadata:", error);
    } finally {
      await rm(temporary, { force: true }).catch(() => {});
    }
  });
}

"""#
}
