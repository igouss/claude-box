// What the ClaudeBox handlers do, apart from the SDK binding in claude-box-object.ts: each is one run
// of the claude-box command, journaled, so a handler that is replayed does not start the box or the agent again.

import { spawn } from "node:child_process";
import { stat } from "node:fs/promises";
import * as restate from "@restatedev/restate-sdk";

const CLAUDE_BOX: string = process.env.CLAUDE_BOX_BIN ?? "claude-box";
const STDOUT_LIMIT = 16 * 1024 * 1024;
const TAIL = 8 * 1024;

/** What the object remembers: which environment and directory the box is for, and its conversation. */
export type Box = {
  env: string;
  dir: string;
  backend?: Backend;
  /** Run all of Claude Code in the box, its file tools too, instead of only its Bash tool. */
  inside?: boolean;
};
/** vm: a NixOS microVM. namespace: the same environment in a bubblewrap namespace, started per command, without services. */
export type Backend = "vm" | "namespace";
export type State = { box: Box; session: string };

export type UpRequest = Box;
export type PromptRequest = {
  prompt: string;
  /** Resume this session instead of the box's last one. */
  sessionId?: string;
  /** Start a new conversation instead of continuing the box's last one. */
  newSession?: boolean;
  model?: string;
  /** Tools the agent may use without asking. Bash runs in the box; the others act on the project on the host. */
  allowedTools?: string[];
  /** Further arguments for claude. */
  claudeArgs?: string[];
};
export type PromptResult = {
  result: string;
  sessionId: string;
  isError: boolean;
  costUsd?: number;
  durationMs?: number;
  turns?: number;
};
export type ExecRequest = { command: string };
export type ExecResult = { exitCode: number; stdout: string; stderr: string };
export type Status = { box: Box | null; session: string | null; vm: string };

export type Done = { code: number; stdout: string; stderr: string };

/** Never rejects for a failing command: the exit code is a result, journaled like any other. */
export function run(program: string, args: string[], opts: { cwd?: string; box?: string; backend?: Backend; inside?: boolean } = {}): Promise<Done> {
  return new Promise((resolve, reject) => {
    const child = spawn(program, args, {
      cwd: opts.cwd,
      env: {
        ...process.env,
        ...(opts.box === undefined ? {} : { CLAUDE_BOX_NAME: opts.box }),
        ...(opts.backend === undefined ? {} : { CLAUDE_BOX_BACKEND: opts.backend }),
        ...(opts.inside ? { CLAUDE_BOX_INSIDE: "1" } : {}),
      },
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk: Buffer) => {
      if (stdout.length < STDOUT_LIMIT) stdout += chunk.toString();
    });
    child.stderr.on("data", (chunk: Buffer) => {
      stderr = (stderr + chunk.toString()).slice(-TAIL);
    });
    child.on("error", (err: Error) => reject(new restate.TerminalError(`${program} did not start: ${err.message}`)));
    child.on("close", (code: number | null) => resolve({ code: code ?? -1, stdout, stderr }));
  });
}

function failed(what: string, done: Done): restate.TerminalError {
  return new restate.TerminalError(`${what} failed with exit code ${done.code}: ${done.stderr.trim() || done.stdout.slice(-TAIL).trim()}`);
}

async function known(ctx: restate.ObjectContext<State> | restate.ObjectSharedContext<State>): Promise<Box> {
  const box = await ctx.get("box");
  if (box === null) throw new restate.TerminalError(`the box ${ctx.key} is not up; call up with { env, dir } first`);
  return box;
}

export async function up(ctx: restate.ObjectContext<State>, req: UpRequest): Promise<Box> {
  if (typeof req?.env !== "string" || typeof req?.dir !== "string" || !req.dir.startsWith("/")) {
    throw new restate.TerminalError("up needs { env, dir } with an absolute dir");
  }
  const had = await ctx.get("box");
  const backend: Backend = req.backend ?? "vm";
  const inside: boolean = req.inside === true;
  if (backend !== "vm" && backend !== "namespace") throw new restate.TerminalError("backend is vm or namespace");
  if (had !== null && (had.env !== req.env || had.dir !== req.dir || (had.backend ?? "vm") !== backend || (had.inside ?? false) !== inside)) {
    throw new restate.TerminalError(`the box ${ctx.key} is for ${had.env} in ${had.dir}; remove it first, or use another key`);
  }
  const done = await ctx.run("claude-box up", async () => {
    const isDir = await stat(req.dir).then((s) => s.isDirectory(), () => false);
    if (!isDir) throw new restate.TerminalError(`no directory ${req.dir} on this host`);
    return run(CLAUDE_BOX, ["up", req.env], { cwd: req.dir, box: ctx.key, backend, inside });
  });
  if (done.code !== 0) throw failed("claude-box up", done);
  const box: Box = { env: req.env, dir: req.dir, backend, inside };
  ctx.set("box", box);
  return box;
}

export async function prompt(ctx: restate.ObjectContext<State>, req: PromptRequest): Promise<PromptResult> {
  if (typeof req?.prompt !== "string" || req.prompt === "") throw new restate.TerminalError("prompt needs { prompt }");
  const box = await known(ctx);
  const session = req.sessionId ?? (req.newSession ? null : await ctx.get("session"));
  const args = [
    "run", box.env, ...(session ? [session] : []),
    "-p", req.prompt, "--output-format", "json",
    "--allowedTools", (req.allowedTools ?? ["Bash", "Read", "Edit", "Write", "Glob", "Grep"]).join(","),
    ...(req.model ? ["--model", req.model] : []),
    ...(req.claudeArgs ?? []),
  ];
  // Once this has returned, a replay reads the answer from the journal. A crash of this process in
  // the middle of it does run the agent again.
  const done = await ctx.run("claude", () => run(CLAUDE_BOX, args, { cwd: box.dir, box: ctx.key }));
  const line = done.stdout.trim().split("\n").reverse().find((l) => l.startsWith("{"));
  let out: Record<string, unknown> | undefined;
  try {
    out = line === undefined ? undefined : (JSON.parse(line) as Record<string, unknown>);
  } catch {
    out = undefined;
  }
  if (out === undefined || typeof out.session_id !== "string") throw failed("claude", done);
  ctx.set("session", out.session_id);
  return {
    result: typeof out.result === "string" ? out.result : "",
    sessionId: out.session_id,
    isError: out.is_error === true || done.code !== 0,
    costUsd: typeof out.total_cost_usd === "number" ? out.total_cost_usd : undefined,
    durationMs: typeof out.duration_ms === "number" ? out.duration_ms : undefined,
    turns: typeof out.num_turns === "number" ? out.num_turns : undefined,
  };
}

export async function exec(ctx: restate.ObjectSharedContext<State>, req: ExecRequest): Promise<ExecResult> {
  if (typeof req?.command !== "string") throw new restate.TerminalError("exec needs { command }");
  await known(ctx);
  const done = await ctx.run("claude-box shell", () => run(CLAUDE_BOX, ["shell", ctx.key, "sh", "-c", req.command]));
  return { exitCode: done.code, stdout: done.stdout, stderr: done.stderr };
}

export async function status(ctx: restate.ObjectSharedContext<State>): Promise<Status> {
  const box = await ctx.get("box");
  if (box?.backend === "namespace") return { box, session: await ctx.get("session"), vm: "namespace" };
  const vm = await ctx.run("vm state", () => run("systemctl", ["--user", "is-active", `claude-box-${ctx.key}`]));
  return { box, session: await ctx.get("session"), vm: vm.stdout.trim() || "unknown" };
}

export async function stop(ctx: restate.ObjectContext<State>): Promise<void> {
  await known(ctx);
  const done = await ctx.run("claude-box stop", () => run(CLAUDE_BOX, ["stop", ctx.key]));
  if (done.code !== 0) throw failed("claude-box stop", done);
}

export async function remove(ctx: restate.ObjectContext<State>): Promise<void> {
  if ((await ctx.get("box")) !== null) {
    const done = await ctx.run("claude-box rm", () => run(CLAUDE_BOX, ["rm", "-f", ctx.key]));
    // Gone already is as good as removed.
    if (done.code !== 0 && !done.stderr.includes("no box named")) throw failed("claude-box rm", done);
  }
  ctx.clearAll();
}
