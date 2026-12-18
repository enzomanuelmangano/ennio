import { describe, it, expect } from 'vitest';

import { resilientProfile } from '../settle/profile';

import type { MaestroCondition } from '../maestro-parser';

import type { RunContext } from './context';
import { evaluateCondition } from './conditions';

// A RunContext stub for `when.true` expression evaluation: only platform,
// outputs, and copiedText are touched (visible/notVisible branches aren't
// exercised here).
function ctxFor(platform: 'ios' | 'android', outputs: Record<string, unknown> = {}): RunContext {
  return {
    platform: { name: platform },
    outputs,
    copiedText: '',
  } as unknown as RunContext;
}

describe('evaluateCondition — when.true expression', () => {
  it('exposes maestro.platform so a platform guard evaluates per-backend', async () => {
    const cond = { true: "${maestro.platform == 'android' || maestro.platform == 'ios'}" };
    expect(await evaluateCondition(ctxFor('android'), cond)).toBe(true);
    expect(await evaluateCondition(ctxFor('ios'), cond)).toBe(true);

    const androidOnly = { true: "${maestro.platform == 'android'}" };
    expect(await evaluateCondition(ctxFor('android'), androidOnly)).toBe(true);
    expect(await evaluateCondition(ctxFor('ios'), androidOnly)).toBe(false);
  });

  it('exposes output.* from prior runScript steps', async () => {
    const cond = { true: '${output.ready === "yes"}' };
    expect(await evaluateCondition(ctxFor('ios', { ready: 'yes' }), cond)).toBe(true);
    expect(await evaluateCondition(ctxFor('ios', { ready: 'no' }), cond)).toBe(false);
  });

  it('treats a malformed expression as false (guard does not run)', async () => {
    const cond = { true: '${this is not valid js}' };
    expect(await evaluateCondition(ctxFor('ios'), cond)).toBe(false);
  });
});

// A RunContext stub for visible/notVisible: flow env vars plus a fake screen
// that shows exactly the labels in `onScreen`. find_by_text answers like the
// in-app finder (found iff the text is on screen); the alert / AX fallbacks
// miss. Records every text the condition asked for.
function screenCtx(onScreen: string[], flowEnv: Record<string, string>) {
  const asked: string[] = [];
  const ctx = {
    udid: 'sim',
    platform: { name: 'ios' },
    outputs: {},
    copiedText: '',
    flowEnv,
    profile: resilientProfile,
    client: {
      call: async (op: string, args: Record<string, unknown> = {}) => {
        if (op === 'find_by_text') {
          asked.push(String(args.text));
          return onScreen.includes(String(args.text)) ? { ok: true, data: {} } : { ok: false };
        }
        return { ok: false };
      },
    },
  } as unknown as RunContext;
  return { ctx, asked };
}

// YAML gives a bare string for `visible: "Label"`; the type only names the
// object form, so cast as the parser's output would arrive.
const yaml = (c: Record<string, unknown>) => c as MaestroCondition;

describe('evaluateCondition — visible / notVisible resolve ${VAR} first', () => {
  it('visible: "${LABEL}" checks the value of LABEL, not the literal text', async () => {
    const { ctx, asked } = screenCtx(['Continue'], { LABEL: 'Continue' });
    expect(await evaluateCondition(ctx, yaml({ visible: '${LABEL}' }))).toBe(true);
    expect(asked[0]).toBe('Continue');
  });

  it('notVisible: "${LABEL}" is false while that label is on screen (repeat.while runs 0 times)', async () => {
    const { ctx } = screenCtx(['Continue'], { LABEL: 'Continue' });
    expect(await evaluateCondition(ctx, yaml({ notVisible: '${LABEL}' }))).toBe(false);
  });

  it('notVisible holds when the resolved label is absent', async () => {
    const { ctx } = screenCtx(['Continue'], { LABEL: 'Nothing like this' });
    expect(await evaluateCondition(ctx, yaml({ notVisible: '${LABEL}' }))).toBe(true);
  });

  it('resolves variables inside an object selector too', async () => {
    const { ctx, asked } = screenCtx(['Continue'], { LABEL: 'Continue' });
    expect(await evaluateCondition(ctx, { visible: { text: '${LABEL}' } })).toBe(true);
    expect(asked[0]).toBe('Continue');
  });

  it('resolves platform: "${PLATFORM}"', async () => {
    const { ctx } = screenCtx([], { PLATFORM: 'iOS' });
    expect(await evaluateCondition(ctx, { platform: '${PLATFORM}' })).toBe(true);
  });
});
