/// OpenCode plugin installed in the OpenCode configuration folder. Same text as
/// integrations/opencode/amux-session.ts (a test checks they match).
public enum OpenCodePlugin {
    public static let source = #"""
// AMUX: records which OpenCode session runs in each AMUX session, so that AMUX can resume it
// after a restart. Installed by `amux integrations install`; removed by `amux integrations uninstall`.
import { homedir } from "node:os";
import { join } from "node:path";
import { mkdir, rename, writeFile, rm } from "node:fs/promises";
import { randomUUID } from "node:crypto";

export const AmuxSession = async () => {
  const amuxSession = process.env.AMUX_SESSION;
  if (!amuxSession || !/^amux-[A-Za-z0-9._-]{1,80}$/.test(amuxSession)) return {};
  const support = process.env.AMUX_SUPPORT_DIR || join(homedir(), "Library/Application Support/AMUX");
  const directory = join(support, "agents");
  const destination = join(directory, `${amuxSession}.json`);
  let current: string | undefined;

  return {
    event: async ({ event }: { event: { type: string; properties?: any } }) => {
      const info = event.properties?.info;
      const id = event.properties?.sessionID ?? info?.id;
      // Subagent sessions have a parent: the conversation to resume is the user's.
      if (typeof id !== "string" || !/^ses_[A-Za-z0-9]{1,64}$/.test(id) || info?.parentID) return;
      if (event.type === "session.deleted") {
        if (id === current) {
          current = undefined;
          await rm(destination, { force: true }).catch(() => {});
        }
        return;
      }
      if ((event.type !== "session.created" && event.type !== "session.updated") || id === current) return;
      current = id;
      const record = {
        agent: "opencode",
        session_id: id,
        cwd: typeof info?.directory === "string" ? info.directory : process.cwd(),
        agent_pid: process.pid,
        parent_pid: process.ppid,
        recorded_at: Date.now() / 1000,
      };
      const temporary = join(directory, `.${amuxSession}.${randomUUID()}.tmp`);
      try {
        await mkdir(directory, { recursive: true, mode: 0o700 });
        await writeFile(temporary, `${JSON.stringify(record)}\n`, { mode: 0o600 });
        await rename(temporary, destination);
      } catch (error) {
        console.error("AMUX could not save OpenCode session metadata:", error);
      } finally {
        await rm(temporary, { force: true }).catch(() => {});
      }
    },
  };
};

"""#
}
