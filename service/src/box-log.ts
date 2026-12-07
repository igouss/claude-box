// BoxLog: what a box said about itself, one object per box. Commands inside a box reach it through
// the Restate ingress with claude-box-report (or claude-box-call), each with an idempotency key, so a
// report that is sent twice is kept once. A separate object from ClaudeBox on purpose: that one is
// busy for as long as a prompt runs, and this is how the prompt is watched.

import * as restate from "@restatedev/restate-sdk";

const KEPT = 500;

export type Entry = { at: string; message: string; data?: unknown };
type State = { entries: Entry[] };

export const boxLog = restate.object({
  name: "BoxLog",
  handlers: {
    /** Add a line; returns how many are kept. */
    append: async (ctx: restate.ObjectContext<State>, req: { message: string; data?: unknown }): Promise<number> => {
      if (typeof req?.message !== "string" || req.message === "") throw new restate.TerminalError("append needs { message }");
      const at = new Date(await ctx.date.now()).toISOString();
      const entries = [...((await ctx.get("entries")) ?? []), { at, message: req.message, data: req.data }].slice(-KEPT);
      ctx.set("entries", entries);
      return entries.length;
    },

    /** The lines so far, oldest first; with { last: n }, only the newest n. */
    list: restate.handlers.object.shared(
      async (ctx: restate.ObjectSharedContext<State>, req?: { last?: number }): Promise<Entry[]> => {
        const entries = (await ctx.get("entries")) ?? [];
        return typeof req?.last === "number" ? entries.slice(-req.last) : entries;
      }
    ),

    clear: async (ctx: restate.ObjectContext<State>): Promise<void> => {
      ctx.clearAll();
    },
  },
});
export type BoxLog = typeof boxLog;
