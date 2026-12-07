// The SDK binding of ClaudeBox; what its handlers do is in box.ts.

import * as restate from "@restatedev/restate-sdk";
import {
  type Box,
  type ExecRequest,
  type ExecResult,
  type PromptRequest,
  type PromptResult,
  type State,
  type Status,
  type UpRequest,
  exec,
  prompt,
  remove,
  status,
  stop,
  up,
} from "./box.js";

const MINUTE = 60_000;
// A handler is silent towards Restate while its command runs, and Restate takes silence for a stall
// unless told how long it may last: the first VM of a machine downloads for a long time, and an
// agent's turn can run for hours.
const slow = { inactivityTimeout: 12 * 60 * MINUTE, abortTimeout: 10 * MINUTE };
const quick = { inactivityTimeout: 30 * MINUTE, abortTimeout: MINUTE };

export const claudeBox = restate.object({
  name: "ClaudeBox",
  handlers: {
    /** Make and start the box for a directory from an environment. Safe to repeat. */
    up: restate.handlers.object.exclusive(slow, async (ctx: restate.ObjectContext<State>, req: UpRequest): Promise<Box> => up(ctx, req)),

    /** One turn of Claude Code with its Bash tool in the box; continues the box's conversation. */
    prompt: restate.handlers.object.exclusive(
      slow,
      async (ctx: restate.ObjectContext<State>, req: PromptRequest): Promise<PromptResult> => prompt(ctx, req)
    ),

    /** A shell command in the box. Shared: it does not wait for a prompt in progress. */
    exec: restate.handlers.object.shared(
      quick,
      async (ctx: restate.ObjectSharedContext<State>, req: ExecRequest): Promise<ExecResult> => exec(ctx, req)
    ),

    status: restate.handlers.object.shared(async (ctx: restate.ObjectSharedContext<State>): Promise<Status> => status(ctx)),

    /** Stop the box's VM; up starts it again, with its home and conversation. */
    stop: restate.handlers.object.exclusive(quick, async (ctx: restate.ObjectContext<State>): Promise<void> => stop(ctx)),

    /** Delete the box and forget it. */
    remove: restate.handlers.object.exclusive(quick, async (ctx: restate.ObjectContext<State>): Promise<void> => remove(ctx)),
  },
});
export type ClaudeBox = typeof claudeBox;
