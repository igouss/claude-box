// Patterns: workflow steps that know the shape of a task and nothing of its content. Each is a
// handler, so each call from another handler is journaled and a composite resumes at the step it
// was on. An attempt is a Workspace and a ClaudeBox under one id.

import * as restate from "@restatedev/restate-sdk";
import type { Backend } from "./box.js";
import type { ClaudeBox } from "./claude-box-object.js";
import type { Workspace } from "./workspace.js";

const BOX: ClaudeBox = { name: "ClaudeBox" };
const WS: Workspace = { name: "Workspace" };

export type Task = {
  prompt: string;
  repo: string;
  base?: string;
  model?: string;
  /** Run all of Claude Code in the box, so the agent's file tools cannot reach the host. */
  inside?: boolean;
};
export type Outcome = {
  id: string;
  env: string;
  result: string;
  isError: boolean;
  sessionId: string;
  costUsd?: number;
  branch: string;
  commit: string;
  changed: boolean;
  stat: string;
  patch: string;
};
export type Verdict = { id: string; ok: boolean; exitCode: number; output: string };
export type Choice = { winner: string; reason: string };

// The workflow is the orchestrator; an attempt does not start agents of its own.
const SOLO = ["--disallowedTools", "Agent"];

async function turn(ctx: restate.Context, id: string, env: string, prompt: string, model?: string): Promise<Outcome> {
  const said = await ctx.objectClient(BOX, id).prompt({ prompt, model, claudeArgs: SOLO });
  const snap = await ctx.objectClient(WS, id).snapshot();
  return { id, env, result: said.result, isError: said.isError, sessionId: said.sessionId, costUsd: said.costUsd, ...snap };
}

export const patterns = restate.service({
  name: "Patterns",
  handlers: {
    /** One agent, one environment, one private copy of the repository. */
    attempt: async (ctx: restate.Context, req: { id: string; env: string; task: Task }): Promise<Outcome> => {
      const ws = await ctx.objectClient(WS, req.id).create({ repo: req.task.repo, base: req.task.base });
      await ctx.objectClient(BOX, req.id).up({ env: req.env, dir: ws.path, inside: req.task.inside });
      return turn(ctx, req.id, req.env, req.task.prompt, req.task.model);
    },

    /** Another turn of an attempt, in its conversation and its copy. */
    more: async (ctx: restate.Context, req: { id: string; env: string; prompt: string; model?: string }): Promise<Outcome> =>
      turn(ctx, req.id, req.env, req.prompt, req.model),

    /** The same task in several environments at once. */
    race: async (ctx: restate.Context, req: { id: string; envs: string[]; task: Task }): Promise<Outcome[]> =>
      restate.RestatePromise.all(
        req.envs.map((env) => ctx.serviceClient(patterns).attempt({ id: `${req.id}-${env}`, env, task: req.task }))
      ),

    /** Run a check on a commit in a box that has seen nothing of the attempt; backend "namespace" when the check needs no services. */
    verify: async (
      ctx: restate.Context,
      req: { id: string; repo: string; commit: string; check: string; env: string; backend?: Backend }
    ): Promise<Verdict> => {
      const room = `${req.id}-verify`;
      const ws = await ctx.objectClient(WS, room).create({ repo: req.repo, base: req.commit });
      await ctx.objectClient(BOX, room).up({ env: req.env, dir: ws.path, backend: req.backend });
      const ran = await ctx.objectClient(BOX, room).exec({ command: req.check });
      await ctx.objectClient(BOX, room).remove();
      await ctx.objectClient(WS, room).remove();
      return { id: req.id, ok: ran.exitCode === 0, exitCode: ran.exitCode, output: (ran.stdout + ran.stderr).slice(-4000) };
    },

    /** Ask a fresh agent to choose among outcomes by a rubric. */
    judge: async (
      ctx: restate.Context,
      req: { id: string; repo: string; outcomes: Outcome[]; rubric: string; env: string; model?: string }
    ): Promise<Choice> => {
      const room = `${req.id}-judge`;
      const ws = await ctx.objectClient(WS, room).create({ repo: req.repo });
      // The judge only reads, so it needs no VM.
      await ctx.objectClient(BOX, room).up({ env: req.env, dir: ws.path, backend: "namespace" });
      const candidates = req.outcomes
        .map((o) => `## Candidate ${o.id}\n\nIts author's summary:\n${o.result}\n\nIts change:\n${o.patch}`)
        .join("\n\n");
      const said = await ctx.objectClient(BOX, room).prompt({
        prompt: `Several candidates changed this repository for the same task. Choose one.\n\nRubric: ${req.rubric}\n\n${candidates}\n\nAnswer with one JSON object and nothing else: {"winner": "<candidate id>", "reason": "<one or two sentences>"}`,
        model: req.model,
        allowedTools: ["Read", "Glob", "Grep"],
        claudeArgs: SOLO,
      });
      await ctx.objectClient(BOX, room).remove();
      await ctx.objectClient(WS, room).remove();
      const json = said.result.match(/\{[\s\S]*\}/)?.[0];
      try {
        const choice = JSON.parse(json ?? "") as Choice;
        if (req.outcomes.some((o) => o.id === choice.winner)) return choice;
      } catch {
        // falls through
      }
      throw new restate.TerminalError(`the judge named no candidate: ${said.result.slice(0, 500)}`);
    },

    /** Delete the boxes and copies of attempts. Their branches stay in the repository. */
    discard: async (ctx: restate.Context, req: { ids: string[] }): Promise<void> => {
      await restate.RestatePromise.all(
        req.ids.flatMap((id) => [ctx.objectClient(BOX, id).remove(), ctx.objectClient(WS, id).remove()])
      );
    },
  },
});
export type Patterns = typeof patterns;
