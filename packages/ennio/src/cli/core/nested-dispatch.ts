// Dispatch for commands that run INSIDE another command: `repeat.commands`,
// `retry.commands`, `runFlow.commands`, a `runFlow: file:` subflow, the
// `onFlowStart` / `onFlowComplete` hooks.
//
// The top-level step loop (flow-executor) splits each command's per-command
// modifiers off with extractModifiers and honours them there. Nested commands
// used to reach the registry raw, so:
//   - `optional: true` was ignored: a failed optional wait inside a repeat or
//     a subflow threw out of the loop and failed the whole flow;
//   - a sibling `when:` was ignored: the command ran unconditionally;
//   - `optional` / `label` written inside the arguments stayed there.
// Maestro honours all three at any depth. This applies the same rules to
// every nested command, so a step behaves the same wherever it sits.

import type { MaestroCommand } from '../maestro-parser';
import { extractModifiers } from '../maestro-parser';
import { evaluateCondition } from '../runner/conditions';
import type { RunContext } from '../runner/context';

/** Maestro lets some commands be bare strings (`- back`); give them map form. */
export function normalizeBareString(cmd: MaestroCommand | string): MaestroCommand {
  if (typeof cmd === 'string') {
    return { [cmd]: true } as unknown as MaestroCommand;
  }
  return cmd;
}

export interface NestedDispatchOptions {
  ctx: RunContext;
  /** Run the bare command (modifiers already removed). */
  run: (cmd: MaestroCommand) => Promise<void>;
  /** Told when an optional command failed and was skipped. */
  onOptionalSkip?: (cmd: MaestroCommand, err: unknown) => void;
}

/**
 * Run one nested command with its modifiers: skip it when its `when:` does
 * not hold, and swallow its failure when it is `optional: true`.
 */
export async function dispatchNested(
  raw: MaestroCommand | string,
  { ctx, run, onOptionalSkip }: NestedDispatchOptions,
): Promise<void> {
  const { command, modifiers } = extractModifiers(normalizeBareString(raw));
  if (modifiers.when && !(await evaluateCondition(ctx, modifiers.when))) return;
  try {
    await run(command);
  } catch (err) {
    if (!modifiers.optional) throw err;
    onOptionalSkip?.(command, err);
  }
}
