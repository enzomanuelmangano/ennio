import { describe, it, expect } from 'vitest';

import { registerControlFlowHandlers } from '../commands/handlers/control-flow';
import type { MaestroCommand } from '../maestro-parser';
import type { RunContext } from '../runner/context';
import { resilientProfile } from '../settle/profile';

import { CommandRegistry, type DispatchContext } from './command-registry';
import { dispatchNested } from './nested-dispatch';

// A registry with the real repeat / retry / runFlow handlers plus two fake
// leaf commands: `mark: X` records X, `failWait: X` throws the timeout a
// missed wait throws. Nested dispatch is wired the way flow-executor wires it.
function setup(onScreen: string[] = []) {
  const marks: string[] = [];
  const skipped: string[] = [];
  const ctx = {
    udid: 'sim',
    platform: { name: 'ios' },
    outputs: {},
    copiedText: '',
    flowEnv: {},
    profile: resilientProfile,
    client: {
      call: async (op: string, args: Record<string, unknown> = {}) =>
        op === 'find_by_text' && onScreen.includes(String(args.text))
          ? { ok: true, data: {} }
          : { ok: false },
    },
  } as unknown as RunContext;
  const registry = new CommandRegistry();
  registry.register(
    (c): c is MaestroCommand & { mark: string } => typeof c === 'object' && 'mark' in c,
    async (c) => {
      marks.push(c.mark);
    },
  );
  registry.register(
    (c): c is MaestroCommand & { failWait: unknown } => typeof c === 'object' && 'failWait' in c,
    async (c) => {
      // A handler that saw `optional` still in its arguments would be the old
      // bug: modifiers must be stripped before the command runs.
      if (typeof c.failWait === 'object' && c.failWait && 'optional' in c.failWait) {
        throw new Error('optional leaked into the arguments');
      }
      throw new Error('assertVisible/waitFor timeout: {"text":"Next"}');
    },
  );
  registerControlFlowHandlers(registry);
  const dctx = (): DispatchContext => ({
    ctx,
    nextCmd: undefined,
    dispatch: (c) =>
      dispatchNested(c, {
        ctx,
        run: (bare) => registry.dispatch(bare, dctx()),
        onOptionalSkip: (bare) => skipped.push(Object.keys(bare)[0]),
      }),
  });
  const run = (cmd: unknown) => registry.dispatch(cmd as MaestroCommand, dctx());
  return { run, marks, skipped };
}

describe('nested commands honour per-command modifiers, like top-level steps', () => {
  it('an optional failure inside repeat.commands is skipped and the loop goes on', async () => {
    const { run, marks, skipped } = setup();
    await run({
      repeat: {
        times: 3,
        commands: [{ mark: 'tap' }, { failWait: { text: 'Next', optional: true } }],
      },
    });
    expect(marks).toEqual(['tap', 'tap', 'tap']);
    expect(skipped).toEqual(['failWait', 'failWait', 'failWait']);
  });

  it('accepts optional as a sibling key too', async () => {
    const { run, marks } = setup();
    await run({
      runFlow: { commands: [{ failWait: { text: 'Next' }, optional: true }, { mark: 'after' }] },
    });
    expect(marks).toEqual(['after']);
  });

  it('a non-optional failure still fails the enclosing command', async () => {
    const { run, marks } = setup();
    await expect(
      run({ repeat: { times: 2, commands: [{ mark: 'tap' }, { failWait: { text: 'Next' } }] } }),
    ).rejects.toThrow(/waitFor timeout/);
    expect(marks).toEqual(['tap']);
  });

  it('a sibling when: on a nested command gates it', async () => {
    const { run, marks } = setup(['Shown']);
    await run({
      runFlow: {
        commands: [
          { mark: 'gated-out', when: { visible: 'Hidden' } },
          { mark: 'gated-in', when: { visible: 'Shown' } },
        ],
      },
    });
    expect(marks).toEqual(['gated-in']);
  });

  it('retry still sees a non-optional failure and retries it', async () => {
    const { run, marks } = setup();
    await expect(
      run({
        retry: { maxRetries: 1, commands: [{ mark: 'try' }, { failWait: { text: 'Next' } }] },
      }),
    ).rejects.toThrow(/waitFor timeout/);
    expect(marks).toEqual(['try', 'try']);
  });
});
