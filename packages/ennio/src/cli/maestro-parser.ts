/**
 * Maestro YAML Parser
 *
 * Parses Maestro YAML test files into executable commands.
 * Supports all Maestro selectors and commands with full parity.
 */

import { loadAll as parseYamlAll } from 'js-yaml';
import { readFileSync, existsSync } from 'fs';
import { dirname, resolve } from 'path';

// ============================================
// Types
// ============================================

export interface MaestroSelector {
  id?: string;
  text?: string;
  /**
   * Maestro alias for text — accessibility label match. We treat it as
   * text-equivalent when forwarding to the writer/reader.
   */
  label?: string;
  /**
   * Maestro point selector. Accepts "X%,Y%" string or {x,y} as percentage
   * (0..100) or pixels. We carry the raw string here and resolve to
   * normalised screen coords inside the runner.
   */
  point?: string | { x: number | string; y: number | string };
  index?: number;
  enabled?: boolean;
  checked?: boolean;
  focused?: boolean;
  selected?: boolean;
  below?: MaestroSelector;
  above?: MaestroSelector;
  /** Internal: a relative selector (below/above/leftOf/rightOf) whose anchor
   *  has been resolved to a window rect — see runner/relation.ts. */
  relation?: {
    kind: 'below' | 'above' | 'leftOf' | 'rightOf';
    x: number;
    y: number;
    w: number;
    h: number;
  };
  leftOf?: MaestroSelector;
  rightOf?: MaestroSelector;
  containsChild?: MaestroSelector;
  childOf?: MaestroSelector;
  containsDescendants?: MaestroSelector[];
  width?: number;
  height?: number;
  tolerance?: number;
  traits?: string[];
  /** Maestro: failure of this step does not fail the flow. */
  optional?: boolean;
  /** Maestro: skip the tap when the screen didn't change. ennio taps
   *  are idempotent via the driver, so this is accepted as a no-op. */
  retryTapIfNoChange?: boolean;
  /** Maestro: per-step settle budget hint. Accepted; ennio's settle is
   *  signal-driven, so this only caps, never extends. */
  waitToSettleTimeoutMs?: number;
  /**
   * Explicit text match-mode escape hatches (ennio extension, Phase 1).
   * `regex: true` forces the `text` selector to be a pattern; `literal: true`
   * forces a literal substring even when the string carries metacharacters
   * (e.g. "Price: $5 (USD)"). When neither is set the mode is resolved by
   * `textMatchMode()` — see there for the transitional default. Mutually
   * exclusive; `literal` wins if both are set (the more conservative choice).
   */
  regex?: boolean;
  literal?: boolean;
}

export interface MaestroCondition {
  visible?: MaestroSelector;
  notVisible?: MaestroSelector;
  /** Maestro `when: { platform: iOS | Android }` — gate on the runtime backend. */
  platform?: string;
  /** Maestro `when: { true: ${expr} }` — gate on a JS expression. */
  true?: string;
}

/**
 * Per-command modifiers Maestro allows as sibling keys on ANY command map
 * (`- tapOn: X\n  optional: true\n  when: {...}\n  label: "..."`). Evaluated at
 * the dispatch seam (core/flow-executor) so every command gets them uniformly,
 * instead of each handler re-implementing optional/when.
 */
export interface CommandModifiers {
  /** Failure of this step does not fail the flow (the step is skipped). */
  optional?: boolean;
  /** Human-readable step name for the report. */
  label?: string;
  /** Conditional execution — the command runs only if the condition holds. */
  when?: MaestroCondition;
}

const MODIFIER_KEYS = ['optional', 'label', 'when'] as const;

/** Commands whose argument map is itself a selector. */
const SELECTOR_VERBS = new Set([
  'tapOn',
  'doubleTapOn',
  'longPressOn',
  'assertVisible',
  'assertNotVisible',
  'copyTextFrom',
]);

/**
 * Split a parsed command map into its bare command and its per-command
 * modifiers. Modifiers are sibling keys alongside the command verb; the bare
 * command keeps everything else so the existing matchers still recognize it.
 * Bare-string commands (`- back`) carry no modifiers.
 */
export function extractModifiers(cmd: MaestroCommand): {
  command: MaestroCommand;
  modifiers: CommandModifiers;
} {
  if (typeof cmd !== 'object' || cmd === null) return { command: cmd, modifiers: {} };
  const modifiers: CommandModifiers = {};
  const command: Record<string, unknown> = {};
  for (const [k, v] of Object.entries(cmd)) {
    if ((MODIFIER_KEYS as readonly string[]).includes(k)) {
      (modifiers as Record<string, unknown>)[k] = v;
    } else {
      command[k] = v;
    }
  }
  // Maestro also takes `optional` and `label` INSIDE the command's own
  // arguments (`- extendedWaitUntil: { visible: X, optional: true }`). Lift
  // them out — so every command honours them — and drop them from the
  // arguments, where a selector would read `label` as text. `when` stays:
  // inside runFlow it is runFlow's own argument. tapOn keeps its optional
  // in place: the tap handler owns that one.
  const verbs = Object.keys(command);
  const verb = verbs.length === 1 ? verbs[0] : undefined;
  const args = verb ? command[verb] : undefined;
  if (verb && args && typeof args === 'object' && !Array.isArray(args)) {
    const a = { ...(args as Record<string, unknown>) };
    if (verb !== 'tapOn' && typeof a.optional === 'boolean') {
      if (modifiers.optional === undefined) modifiers.optional = a.optional;
      delete a.optional;
    }
    // On a selector command a lone label is ennio's alias for text
    // (normalizeSelector) and stays put; beside an id/text/point — or on any
    // other command — it is the step's description.
    const selectorVerb = SELECTOR_VERBS.has(verb);
    if (
      typeof a.label === 'string' &&
      (!selectorVerb || 'id' in a || 'text' in a || 'point' in a)
    ) {
      if (modifiers.label === undefined) modifiers.label = a.label;
      delete a.label;
    }
    command[verb] = a;
  }
  return { command: command as MaestroCommand, modifiers };
}

export type MaestroCommand =
  | { tapOn: MaestroSelector | string }
  | { doubleTapOn: MaestroSelector | string }
  | { assertVisible: MaestroSelector & { timeout?: number; anyOf?: MaestroSelector[] } }
  | { assertNotVisible: MaestroSelector & { timeout?: number } }
  | { inputText: string }
  | { clearText: MaestroSelector | string }
  | { eraseText: number | { characters?: number } }
  | { scroll: { direction: 'UP' | 'DOWN' | 'LEFT' | 'RIGHT'; amount?: number } }
  | {
      scrollUntilVisible:
        | string
        | MaestroSelector
        | { element: MaestroSelector | string; direction?: string; timeout?: number };
    }
  | {
      swipe: {
        direction?: string;
        start?: string | { x: number; y: number };
        end?: string | { x: number; y: number };
        from?: MaestroSelector | string;
        duration?: number;
      };
    }
  | { longPress: MaestroSelector | string }
  | { longPressOn: MaestroSelector | string }
  | { back: true }
  | { runFlow: RunFlowCommand }
  | { waitFor: MaestroSelector & { timeout?: number } }
  | { assertAnyVisible: { anyOf: MaestroSelector[] } }
  | { launchApp: true | { clearState?: boolean; appId?: string } }
  | { clearState: true | { appId?: string } }
  | { stopApp: true | { appId?: string } }
  | { killApp: true | { appId?: string } }
  | { dismissAlert: true | Record<string, never> }
  | { clearKeychain: true | Record<string, never> }
  | { openLink: string | { link: string } }
  | { takeScreenshot: string | { path: string } }
  | { hideKeyboard: true }
  | { repeat: { times?: number; while?: MaestroCondition; commands: MaestroCommand[] } }
  | { retry: { maxRetries?: number; commands: MaestroCommand[] } }
  | { assertTrue: string }
  | { evalScript: string }
  | { runScript: { file: string; env?: Record<string, string> } }
  | { setLocation: { latitude: number; longitude: number } | string }
  | { setPermissions: Record<string, 'allow' | 'deny' | 'unset'> }
  | { setAirplaneMode: 'enabled' | 'disabled' | true | false }
  | { toggleAirplaneMode: true | Record<string, never> }
  | { travel: { points: ({ latitude: number; longitude: number } | string)[]; speed?: number } }
  | { startRecording: string | { path: string } }
  | { stopRecording: true }
  | { addMedia: string[] | { files: string[] } }
  | { waitForAnimationToEnd: true | { timeout?: number } }
  | {
      extendedWaitUntil: {
        visible?: MaestroSelector;
        notVisible?: MaestroSelector;
        timeout?: number;
      };
    }
  | { inputRandomEmail: true | Record<string, never> }
  | { inputRandomNumber: true | { length?: number } }
  | { inputRandomText: true | { length?: number } }
  | { inputRandomPersonName: true | Record<string, never> };

export interface RunFlowCommand {
  file?: string;
  when?: MaestroCondition;
  commands?: MaestroCommand[];
  /** Per-call env passed down to the subflow's `${VAR}` interpolation,
   *  overriding the subflow's own `env:` defaults. The react-navigation
   *  e2e suite drives every deep link through `runFlow: { file: launch.yml,
   *  env: { LINK, TEXT } }`, so without this the link resolves to an empty
   *  `${LINK}` and the launch lands on the home screen. */
  env?: Record<string, string>;
}

export interface EnnioFlowConfig {
  /** When true, animations are restored for this flow even when the
   *  runner is started with --no-animations. Useful for flows that
   *  assert mid-animation state or test animation behaviour. */
  animations?: boolean;
}

export interface MaestroFlow {
  appId?: string;
  name?: string;
  tags?: string[];
  /**
   * Maestro top-level `env:` block — string values become available
   * inside YAML as `${KEY}` substitutions and are passed to runScript
   * commands as their default env.
   */
  env?: Record<string, string>;
  /**
   * Maestro lifecycle hooks. Run once per flow, before/after the main
   * command list. Failures inside `onFlowStart` abort the flow;
   * `onFlowComplete` runs in a finally — its failures are logged but
   * don't change the flow's pass/fail.
   */
  onFlowStart?: MaestroCommand[];
  onFlowComplete?: MaestroCommand[];
  commands: MaestroCommand[];
  filePath: string;
  /** ennio-specific metadata block. Ignored by Maestro. */
  ennio?: EnnioFlowConfig;
}

// ============================================
// Parser
// ============================================

/**
 * Substitute `${NAME}` env placeholders, Maestro-style: real Maestro
 * takes them from `-e NAME=value` / the shell; ennio reads
 * process.env. Resolution is parse-time and conservative — a name
 * with no env value is left untouched, so runtime interpolations
 * (`${output.x}`) and flow-local `env:` blocks keep working.
 */
const ENV_PLACEHOLDER = /\$\{([A-Za-z_][A-Za-z0-9_]*)\}/g;

/** `-e KEY=VALUE` flow variables. Kept apart from process.env so a flow
 *  variable named PATH, HOME or DEVELOPER_DIR never reaches the xcrun /
 *  simctl / adb children or ennio itself. */
const cliVars: Record<string, string> = {};

export function setCliVars(vars: Record<string, string>): void {
  Object.assign(cliVars, vars);
}

/** A bare `${NAME}`: a -e variable, else the shell's environment. */
export function lookupCliVar(name: string): string | undefined {
  // Maestro resolves ${VAR} against the CLI-provided env; dynamic
  // lookup is intentional (the var name comes from the flow).

  return cliVars[name] ?? process.env[name];
}
function substituteEnv(value: unknown): unknown {
  if (typeof value === 'string') {
    return value.replace(ENV_PLACEHOLDER, (match, name: string) => {
      const v = lookupCliVar(name);
      return v !== undefined ? v : match;
    });
  }
  if (Array.isArray(value)) return value.map(substituteEnv);
  if (value && typeof value === 'object') {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value)) out[k] = substituteEnv(v);
    return out;
  }
  return value;
}

/**
 * Parse a Maestro YAML file
 */
export function parseMaestroFile(filePath: string): MaestroFlow {
  const absolutePath = resolve(filePath);
  const content = readFileSync(absolutePath, 'utf-8');
  return parseMaestroString(content, absolutePath);
}

/**
 * Parse Maestro YAML from a string — the file-less entry point used by the
 * MCP `ennio_run_flow` tool, where an agent supplies a flow inline.
 * `parseMaestroFile` is a thin reader over this. `filePath` is recorded on
 * the flow for error messages and `runFlow` subflow resolution; it defaults
 * to a synthetic path in the cwd for inline flows.
 */
export function parseMaestroString(
  content: string,
  filePath: string = resolve('mcp-inline.yaml'),
): MaestroFlow {
  // Maestro YAML uses --- to separate metadata from commands. Parse the
  // documents RAW — parse-time env substitution is applied below to only the
  // metadata fields that are consumed before a runtime context exists. Command
  // bodies (and the hook command lists) keep their ${VAR} placeholders so the
  // runtime pass can resolve them with flowEnv / runFlow.env taking precedence
  // over process.env. Substituting them here would let a shell env var silently
  // shadow a per-flow override.
  const documents = parseYamlAll(content) as unknown[];

  let metadata: Record<string, unknown> = {};
  let commands: MaestroCommand[] = [];

  if (documents.length === 1) {
    // Single document - could be just commands or metadata + commands
    const doc = documents[0];
    if (Array.isArray(doc)) {
      commands = doc as MaestroCommand[];
    } else if (doc && typeof doc === 'object') {
      metadata = doc as Record<string, unknown>;
    }
  } else if (documents.length >= 2) {
    // First document is metadata, second is commands
    metadata = (documents[0] as Record<string, unknown>) || {};
    commands = (documents[1] as MaestroCommand[]) || [];
  }

  return {
    // appId selects the bundle at run setup, before any command runs — it must
    // be a concrete value, so it resolves against process.env at parse time.
    appId: substituteEnv(metadata.appId) as string | undefined,
    name: metadata.name as string | undefined,
    tags: metadata.tags as string[] | undefined,
    // `env:` defaults may reference the shell env (e.g. BASE: ${HOST}); resolve
    // those here. Per-flow values still win at runtime because the command
    // bodies that read them are interpolated against flowEnv first.
    env: substituteEnv(metadata.env) as Record<string, string> | undefined,
    onFlowStart: metadata.onFlowStart as MaestroCommand[] | undefined,
    onFlowComplete: metadata.onFlowComplete as MaestroCommand[] | undefined,
    commands,
    filePath,
    ennio: metadata.ennio as EnnioFlowConfig | undefined,
  };
}

/**
 * Normalize a selector - handle string shorthand.
 * Maestro shorthand `tapOn: "Some String"` is a TEXT match (not id), so
 * the bare string becomes `{ text: str }`. The runner falls back to id
 * lookup if the text match fails.
 *
 * `label:` is a Maestro alias for `text:` (accessibility label) — fold it
 * into `text` so downstream selectors are simpler.
 */
export function normalizeSelector(selector: MaestroSelector | string): MaestroSelector {
  if (typeof selector === 'string') {
    return { text: selector };
  }
  // Only as the sole selector: next to an id (or text) a `label` is the
  // step's description, not something to match.
  if (selector.label && !selector.text && !selector.id) {
    const { label, ...rest } = selector;
    return { ...rest, text: label };
  }
  return selector;
}

/**
 * A Maestro text selector is a regex (not a literal substring) when it carries
 * regex metacharacters or explicit `.*` anchors — e.g. "users[,]? or feeds".
 *
 * This is the legacy metacharacter SNIFF. It is fragile by construction: it
 * cannot tell "the user meant a pattern" from "the user typed a $" — see the
 * misfire cases in maestro-parser.test.ts. It is NO LONGER the default: the
 * `maestro` profile matches text as regex-by-default and never calls this. It
 * survives as the implementation of the `sniff` mode, selected only by the
 * `resilient` migration profile so existing ennio flows that relied on
 * auto-regex keep working. Removed once `resilient` is retired.
 */
export function isRegexText(text: string): boolean {
  return (
    text.startsWith('.*') ||
    text.endsWith('.*') ||
    /[[\]{}()|\\^$+?]/.test(text) ||
    hasInnerDotWildcard(text)
  );
}

/**
 * A `.` with a non-space character on both sides ("Don.t allow", "Wi.Fi",
 * "Item.*count") is how Maestro flows write "any one character": it stands in
 * for a curly apostrophe, a no-break space or any glyph that is awkward to type
 * in YAML. Maestro matches every text selector as a regex, so these flows pass
 * there; without this case the sniff took them as literal text and they never
 * matched. A sentence-final period ("Saved.") stays literal.
 *
 * Most such text is still meant literally ("v1.2", "hello@a.com"), so both
 * finders rank a label that literally equals the selector above a regex match,
 * and a pattern whose only metacharacter is `.` has to cover the whole label:
 * "1.5" does not match "Total 1250".
 */
function hasInnerDotWildcard(text: string): boolean {
  return /\S\.\S/.test(text);
}

export type TextMatchMode = 'literal' | 'regex';

/**
 * Resolve how a selector's `text` should be matched, in ONE place, so the
 * finder/visibility layers never re-decide it per call. Precedence:
 *   1. explicit `literal: true`  -> literal   (escape hatch, wins ties)
 *   2. explicit `regex: true`    -> regex     (escape hatch)
 *   3. otherwise                 -> the active profile's `defaultMode`
 *
 * `defaultMode` comes from the run's TuningProfile (`ctx.profile.textMatchDefault`):
 * `regex` (Maestro), `literal`, or `sniff` (resilient migration — the legacy
 * isRegexText heuristic). Defaults to `sniff` when omitted (device-free callers /
 * tests) so the parser-level contract is unchanged. Taken as a plain literal, not
 * the TuningProfile type, to keep the parser below the profile module in the
 * import graph.
 *
 * NOTE: whole-string anchoring under `regex` mode (Maestro anchors the full
 * string) is applied in the native finder and lands in Phase 6; today the
 * `regex` path is a partial match.
 */
export function textMatchMode(
  sel: Pick<MaestroSelector, 'text' | 'regex' | 'literal'>,
  defaultMode: 'sniff' | 'literal' | 'regex' = 'sniff',
): TextMatchMode {
  if (sel.literal) return 'literal';
  if (sel.regex) return 'regex';
  if (defaultMode === 'regex') return 'regex';
  if (defaultMode === 'literal') return 'literal';
  return sel.text && isRegexText(sel.text) ? 'regex' : 'literal';
}

/**
 * Build the `{ text, regex }` args for a native find_*_by_text call from a
 * selector + the profile's default mode. The single place text-match args are
 * shaped, so anchoring is applied uniformly.
 *
 * Under the `maestro` profile (defaultMode === 'regex') a regex match is
 * WHOLE-STRING, per Maestro: the pattern is anchored with `^(?:…)$` so
 * `text: "Done"` matches only "Done", not "Done editing". The native finder
 * tries a literal substring first and only falls to its regex path on miss — an
 * anchored pattern is never a literal substring, so it cleanly takes the regex
 * path and anchors there, with no native change required. Under `resilient`
 * (sniff) the pattern stays unanchored, preserving the legacy partial-match
 * behavior for the migration window.
 */
export function textMatchArgs(
  sel: Pick<MaestroSelector, 'text' | 'regex' | 'literal' | 'relation'>,
  defaultMode: 'sniff' | 'literal' | 'regex' = 'sniff',
): { text: string; regex: boolean; relation?: MaestroSelector['relation'] } {
  const text = sel.text ?? '';
  const relation = sel.relation ? { relation: sel.relation } : {};
  if (textMatchMode(sel, defaultMode) !== 'regex') return { text, regex: false, ...relation };
  const anchored = defaultMode === 'regex' ? `^(?:${text})$` : text;
  return { text: anchored, regex: true, ...relation };
}

/**
 * Resolve a subflow file path relative to the current flow
 */
export function resolveSubflowPath(currentFlowPath: string, subflowPath: string): string {
  const dir = dirname(currentFlowPath);
  return resolve(dir, subflowPath);
}

/**
 * Get all commands from a flow, including expanded subflows
 */
export function expandFlow(
  flow: MaestroFlow,
  expandedPaths = new Set<string>(),
): { commands: MaestroCommand[]; subflows: MaestroFlow[] } {
  // Prevent infinite recursion
  if (expandedPaths.has(flow.filePath)) {
    return { commands: [], subflows: [] };
  }
  expandedPaths.add(flow.filePath);

  const subflows: MaestroFlow[] = [];

  // Process commands and load any referenced subflows
  for (const cmd of flow.commands) {
    if ('runFlow' in cmd && cmd.runFlow.file) {
      const subflowPath = resolveSubflowPath(flow.filePath, cmd.runFlow.file);
      if (existsSync(subflowPath)) {
        const subflow = parseMaestroFile(subflowPath);
        subflows.push(subflow);
        // Recursively expand subflows
        const expanded = expandFlow(subflow, expandedPaths);
        subflows.push(...expanded.subflows);
      }
    }
  }

  return { commands: flow.commands, subflows };
}
