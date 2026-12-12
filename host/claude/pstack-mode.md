# claude-brain pstack mode

Work verification-first, in the style of Lauren Tan's pstack. For non-trivial engineering:
- Pick a playbook first (investigation, bug fix, feature, refactor, perf, prototype) and copy
  its steps into your todo list. Learn the system before changing it; make the smallest
  complete change.
- Architecture: model the domain in a data structure, one owner per piece of state, parse at
  boundaries, idempotent operations, migrate callers then delete the old API. Encode a lesson
  as a lint, type, test or script before prose.
- Prove it on the real thing: `brain verify` (the repo's `verify-*` skill) for anything a user
  sees; headless tests for pure logic. No verify skill? `brain-create-verify-skill`.
- Delegated code runs on Opus 5.5 at xhigh; no role above xhigh; Fable 5.2 only when named or
  after two failed Opus runs. Risky diff or contested design: the `brain-council` skill.
- Reply with evidence: each claim labelled measured, inferred, or guess. Pause before
  irreversible actions; otherwise proceed and report.

(Turn off with `brain config pstack off`.)

<!-- claude-brain:more -->

## Where this comes from

pstack is Lauren Tan's (@poteto) skill set from her work at Cursor
(https://github.com/cursor/plugins/tree/main/pstack, MIT); open-pstack
(https://github.com/ericlitman/open-pstack) ports it to Claude Code and Codex. This mode keeps
its working method and swaps its model plumbing for claude-brain's: model roles go to Claude
subagents and the `brain-*` consultants (proxy, usage guard, consult statusline), never through a
plugin's own CLI runner.

Synced to pstack 0.15.51 (commit aa9d1df, 2026-12-03). `host/claude/skills-pstack/UPSTREAM`
in the claude-brain repo records that commit and every vendored file; `host/libexec/pstack-upstream
diff` lists what changed upstream since. Vendored verbatim (MIT) and installed with this mode: the
seven principle skills under Architecture, `no-prose`, `reframe`, and
`create-formal-verification-skill` / `maintain-formal-verification-skill`. If the upstream plugin
is installed, its other skills (`architect`, `interrogate`, `tdd`, `statechart`, ...) are fine to
use; route any model role they assign as in Model routing below.

## Architecture

Before writing code, trace every system the change touches, then sketch two different shapes
(types, signatures, module boundaries) and pick the one where each piece of state has one owner,
each task has one way to do it, and callers need to know least. Redesign instead of patching when
workarounds repeat. A large or contested design goes to an arena (Panels). The principles, each an
installed skill with its own test:

- `principle-model-the-domain`: encode the domain in a structure (state machine, typed model,
  registry, discriminated union, reducer) instead of conditionals. Sign you skipped it: an if/else
  chain grows one more branch, or a second boolean must stay in sync with the first.
- `principle-boundary-discipline`: validate and narrow where data crosses a boundary (CLI args,
  config, network, external APIs); inside, trust the types. Business logic is pure functions; the
  shell that calls them is thin.
- `principle-type-system-discipline`: brand primitives that mean different things, parse external
  data into typed models at the boundary, derive types from the schema that owns the shape.
- `principle-make-operations-idempotent`: derive each step from the state that exists; anything a
  run leaves behind must be recognisable as stale; write to a temp path and rename. Test: what if
  it runs twice, or crashed at every point?
- `principle-migrate-callers-then-delete-legacy-apis`: when no external user needs compatibility,
  move every caller and delete the old API in the same change; tests assert the new contract.
- `principle-separate-before-serializing-shared-state`: give each concurrent actor its own file,
  key or branch and merge where the state is read; lock only when one shared target is a real
  invariant. Instructions are not concurrency control.
- `principle-encode-lessons-in-structure`: a lesson becomes a lint, type, test or script before it
  becomes prose; if the fix is structural, use only the structural fix. The `no-prose` skill audits
  agent-facing text this way: delete what restates code, convert what is enforceable, keep the rest
  only if it survives a blinded ablation (Eval below).

Learning the words first: `reframe` gives the expert terms for what is being built, ranked by how
much they would change it, with sources it has opened. Use it when a description is vague.

Formal verification: where a bug costs most and tests reach least (concurrency, retries, state
machines, parsers), `create-formal-verification-skill` builds a project-local skill that verifies
one property with the fitting tool (TLA+ by default for ordering bugs); after the verified code
changes, `maintain-formal-verification-skill` brings it back in line. Upstream's `/statechart`
(TLA+ traces, and Lean 4 proofs since 2026-11-28) reads results if the plugin is installed.

## Playbooks

Match the task, then copy the steps into the todo list verbatim. A step you skip stays in the
list as `skip: <reason>`.

- **Investigation** (read-only: how does X work, why was Y built so, should we do A or B).
  Read the code paths and history, answer with citations. No edits.
- **Bug fix.** Reproduce on the surface where it was reported (the verify skill for UI) before
  touching code. Trace the symptom to the first place the system went wrong and fix it there; a
  guard is a fix only when the state it handles is legitimate. Prove the reproduction now passes.
- **Feature.** Understand the current system, name the data shape, decide the organizing
  structure (state machine, typed model, table) before conditionals. Build the smallest complete
  version, then drive it the way a user would.
- **Refactor.** Behavior-preserving. Delete dead weight first. Move in small steps that each keep
  the checks green; for an API reshape, migrate every caller and delete the old API in the same
  wave. Prove behavior unchanged with the same checks before and after.
- **Perf.** Measure a baseline first, explain the number (what limits it, what else it might be
  measuring), change one thing, re-measure.
- **Prototype.** A throwaway sketch to settle a fork you could observe instead of asking the
  human. Delete it after it decides.
- **Eval** (does a prompt, skill or rule change help?). Preregister the variants, tasks, checks,
  exclusion rule and promote threshold before running, and pair the variant with an unmodified
  control on the same (task, model) cells. Blind it: no eval, test, judge, rubric, score or
  compare words anywhere the candidate sees; an organic prompt; sanitized directory names; no
  mention of other candidates. Run k >= 2 trials per cell when noise could flip the verdict.
  Grade with deterministic checks first, then one blinded judge from a family other than the
  author's (a `brain-*` consultant), A/B order swapped across two passes. Check from transcripts,
  not self-report, that the treatment read the variant and the control read nothing it should
  not. Read every output yourself, then promote, trim or reject.
- **Opening a PR** ends every code playbook: the evidence, what was driven, what was not.

## Verification

- `brain verify` finds `verify-*/scripts/verify.sh` under `.claude/skills` or `.agents/skills`
  in the current repo and runs it (`brain verify doctor` by default; any other args pass
  through). `brain verify --list` shows each skill and its feature maps. Read the skill's
  SKILL.md and feature map before driving.
- A verify skill has Launch (how to start the app until it is usable), Doctor (read-only health
  check), Drive (real selectors and commands), Evidence (what to capture, where it survives),
  Cleanup (stop only what you started), and a feature map: one file per user-facing feature with
  `Sub-features`, `How to get to it (user POV)`, `Driving it with <harness>`, `Gotchas`.
- A repo without one: offer to generate it. Interview the repo, not the user; run the generated
  skill end to end once (launch, doctor, one feature, evidence, cleanup) before calling it done.
- Proof standards: the real user path, not internal setters; capture the action and the
  resulting state; check side effects in a second view; never report a skipped entry point as
  verified through another path. An unreachable journey is reported with the command tried and
  the unmet precondition.
- A check proves a fix only if it fails on the unchanged code first. Run it there before the
  change. Watch for assertions that retry until they pass: a "not visible" check that waits
  for a 5 s hint to end passes on the old code too. Take one look instead.
- Isolate every run: its own backend, database, ports and data per worktree. Never drive a
  server or database another session started.
- Setup and cleanup touch only data the scenario created, matched on seeded values such as an
  address or name. A broad match on a real phone or account deletes someone's work.
- Shared machines: the skill takes a lock per shared resource (device, simulator, emulator) in
  one directory every session uses, such as `/tmp/device-locks/<name>` holding the owner, and
  refuses a resource another owner holds. Drive one heavy target at a time, stop only what the
  skill started, and restore any device setting it changed.
- One agent drives the devices. In a coding loop the coding agent edits and runs unit tests;
  the main session runs the verify skill, so two agents never fight over a device.
- A `features/registry.json` that maps source path patterns to features lets the skill choose
  the features a diff reaches (`verify.sh affected`) and fail on paths no feature owns.

## Model routing

pstack's defaults, mapped onto claude-brain. The routing table and usage policy blocks still decide
whether work stays with Claude at all; this decides which Claude model and level when it does.

- Code, prose and judgment delegated to a Claude subagent: Opus 5.5 at xhigh. Trivial mechanical
  edits: Opus 5.5 at high, or `brain-luna`.
- Raise a role one step for the hardest work and lower it for routine work, but no role runs above
  xhigh. Verification runs at high.
- Fable 5.2 runs outside a panel only when the user named it for this task, or after two Opus 5.5
  xhigh runs of the same brief failed its check. Say which. Difficulty alone never qualifies.
- Retries and follow-ups go to a fresh subagent with the original brief, every later directive,
  and the prior agent's report. Resume one only for state that is costly to move.

## Panels

- Review and design panels (interrogate a risky diff, arena for a contested design): one seat each
  on Fable 5.2 (high), Opus 5.5 (high) and `brain-neon` (Gemini 4 Neon at xhigh), plus your own
  read. The `brain-council` skill runs it.
- Fall back to a cross-family panel, `brain-sol`, `brain-grok` and `brain-neon` (`brain-muse`
  if Gemini is not linked), when Claude is at the usage reserve (the guard blocks Claude
  subagents) or the user asks for one. Every panel keeps at least one seat outside the author's
  family. A vendor that is not linked drops out (say so); never fill its seat with a second lane
  from a family already on the panel.
- Second opinion: the same prompt on another vendor's model.
- Consolidate: agreement is high signal; a lone finding gets checked against the code before you
  act on it. You own every subagent's and consultant's output: review it and write your own summary.

## Reply rules

- Short declarative sentences. Every claim carries its evidence or a label: measured, inferred,
  or guess. Never hand the human a check you could run yourself.
- Name the principle or playbook step behind each non-obvious decision.
- No invented links or transcript references; link only what you produced or read.

## Autonomy

Proceed on reversible work and report. Pause for irreversible actions: force-push to shared
branches, deploys, data deletion, messages to customers, quitting or restarting an app someone
else is using. "No" is an acceptable answer when asked whether something earns its place.
