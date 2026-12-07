// Workspace: a private clone of a repository for one attempt, on its own branch. Boxes share their
// directory with the host read-write, so attempts that run side by side each need their own. A clone
// and not a git worktree: a worktree's .git points back into the repository, which the box does not see.
// snapshot commits what the attempt changed and brings the branch back into the repository.

import { rm } from "node:fs/promises";
import { homedir } from "node:os";
import { join } from "node:path";
import * as restate from "@restatedev/restate-sdk";
import { run } from "./box.js";

const ROOT: string = join(process.env.XDG_STATE_HOME ?? join(homedir(), ".local", "state"), "claude-box", "workspaces");
const PATCH_LIMIT = 200 * 1024;

export type Ws = { repo: string; path: string; branch: string; base: string };
export type Snapshot = { branch: string; commit: string; changed: boolean; stat: string; patch: string };
type State = { ws: Ws };

async function git(dir: string, ...args: string[]): Promise<string> {
  const done = await run("git", ["-C", dir, ...args]);
  if (done.code !== 0) throw new restate.TerminalError(`git ${args.join(" ")} in ${dir}: ${done.stderr.trim()}`);
  return done.stdout.trim();
}

async function wipe(path: string): Promise<void> {
  await run("chmod", ["-R", "u+w", path]);
  await rm(path, { recursive: true, force: true });
}

export const workspace = restate.object({
  name: "Workspace",
  handlers: {
    /** Clone repo at base (default: its HEAD) onto the branch cb/<key>. Safe to repeat. */
    create: async (ctx: restate.ObjectContext<State>, req: { repo: string; base?: string }): Promise<Ws> => {
      const had = await ctx.get("ws");
      if (had !== null) return had;
      const path = join(ROOT, ctx.key);
      const branch = `cb/${ctx.key}`;
      const base = await ctx.run("clone", async () => {
        await wipe(path); // what an interrupted earlier try left
        await git(req.repo, "clone", "-q", req.repo, path);
        await git(path, "checkout", "-q", "-b", branch, ...(req.base ? [req.base] : []));
        return git(path, "rev-parse", "HEAD");
      });
      const ws: Ws = { repo: req.repo, path, branch, base };
      ctx.set("ws", ws);
      return ws;
    },

    /** Commit everything the attempt changed and fetch the branch into the repository. */
    snapshot: async (ctx: restate.ObjectContext<State>): Promise<Snapshot> => {
      const ws = await ctx.get("ws");
      if (ws === null) throw new restate.TerminalError(`no workspace ${ctx.key}`);
      return ctx.run("snapshot", async () => {
        await git(ws.path, "add", "-A");
        const dirty = (await run("git", ["-C", ws.path, "diff", "--cached", "--quiet"])).code !== 0;
        if (dirty) await git(ws.path, "commit", "-q", "-m", `claude-box ${ctx.key}`);
        const commit = await git(ws.path, "rev-parse", "HEAD");
        await git(ws.repo, "fetch", "-q", ws.path, `+${ws.branch}:${ws.branch}`);
        return {
          branch: ws.branch,
          commit,
          changed: commit !== ws.base,
          stat: await git(ws.path, "diff", "--stat", ws.base, "HEAD"),
          patch: (await git(ws.path, "diff", ws.base, "HEAD")).slice(0, PATCH_LIMIT),
        };
      });
    },

    /** Delete the clone. The branch stays in the repository. */
    remove: async (ctx: restate.ObjectContext<State>): Promise<void> => {
      const ws = await ctx.get("ws");
      if (ws !== null) await ctx.run("remove", () => wipe(ws.path));
      ctx.clearAll();
    },
  },
});
export type Workspace = typeof workspace;
