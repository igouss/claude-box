// Solve: one composite of the patterns. Race a task across environments, verify every attempt in a
// clean box, let a judge choose among those that pass, and ask a person when none does. The key is
// the id every box, copy and branch of the run is named after.

import * as restate from "@restatedev/restate-sdk";
import type { Backend } from "./box.js";
import { type Choice, type Outcome, type Patterns, type Task, type Verdict } from "./patterns.js";

const PATTERNS: Patterns = { name: "Patterns" };

export type SolveRequest = {
  task: Task;
  envs: string[];
  /** A shell command that exits 0 when an attempt is good. */
  check: string;
  /** The environment the check runs in; default: default. */
  checkEnv?: string;
  /** What the check runs in; default: vm. namespace is much quicker and runs no services. */
  checkBackend?: Backend;
  rubric?: string;
};
export type Question = { question: string; awakeableId: string };
export type SolveResult = {
  winner: Outcome | null;
  reason: string;
  outcomes: Outcome[];
  verdicts: Verdict[];
};

export const solve = restate.workflow({
  name: "Solve",
  handlers: {
    run: async (ctx: restate.WorkflowContext, req: SolveRequest): Promise<SolveResult> => {
      const id = ctx.key;
      const p = ctx.serviceClient(PATTERNS);
      const checkEnv = req.checkEnv ?? "default";
      const check = (o: Outcome) =>
        p.verify({ id: o.id, repo: req.task.repo, commit: o.commit, check: req.check, env: checkEnv, backend: req.checkBackend });

      let outcomes = await p.race({ id, envs: req.envs, task: req.task });
      let verdicts = await restate.RestatePromise.all(outcomes.map(check));
      let passing = outcomes.filter((_, i) => verdicts[i].ok);
      let reason = "the only attempt that passed the check";

      if (passing.length === 0) {
        // Park until a person answers: resolve the awakeable with { "answer": "..." }.
        const { id: awakeableId, promise } = ctx.awakeable<{ answer: string }>();
        const question: Question = {
          question: `No attempt passed "${req.check}". Answer with guidance for one more try, or "stop".`,
          awakeableId,
        };
        ctx.set("question", question);
        const { answer } = await promise;
        ctx.clear("question");
        if (answer.trim().toLowerCase() !== "stop") {
          const first = outcomes[0];
          const again = await p.more({
            id: first.id,
            env: first.env,
            model: req.task.model,
            prompt: `Your change did not pass the check \`${req.check}\`. Its output ended with:\n\n${verdicts[0].output}\n\nGuidance from the operator: ${answer}`,
          });
          const verdict = await check(again);
          outcomes = [again, ...outcomes.slice(1)];
          verdicts = [verdict, ...verdicts.slice(1)];
          passing = verdict.ok ? [again] : [];
          reason = "passed the check after the operator's guidance";
        }
      }

      let winner: Outcome | null = passing[0] ?? null;
      if (passing.length > 1) {
        const choice: Choice = await p.judge({
          id,
          repo: req.task.repo,
          outcomes: passing,
          rubric: req.rubric ?? "Prefer the smallest change that fixes the cause.",
          env: checkEnv,
          model: req.task.model,
        });
        winner = passing.find((o) => o.id === choice.winner) ?? null;
        reason = choice.reason;
      }
      await p.discard({ ids: outcomes.map((o) => o.id) });
      return { winner, reason: winner === null ? "no attempt passed the check" : reason, outcomes, verdicts };
    },

    /** The question the run is parked on, if any. */
    question: async (ctx: restate.WorkflowSharedContext): Promise<Question | null> =>
      (await ctx.get<Question>("question")) ?? null,
  },
});
