---
name: brain-council
description: Run a review council. Send the same diff, design or decision to a three-seat panel (Fable 5.2, Opus 5.5 and brain-neon on Gemini 4 Neon, or brain-sol, brain-grok and brain-neon when Claude is at its usage reserve) in parallel, check every finding against the code, fix what holds up, and loop until no real defect remains. Use for a risky diff, a contested design, "council review", "interrogate this", "get a second opinion from other models", or before calling high-stakes work done.
---

# Run a review council

pstack's `interrogate` and `arena` panels (pstack 0.15.51), run on Claude subagents and claude-brain's consultants. Agreement between seats is signal, more so across families. A lone finding is a lead to check, not a verdict.

## 1. Prepare one prompt

- Save the whole change to a private file: `umask 077; f="$(mktemp "${TMPDIR:-/tmp}/council.XXXXXX")"; git diff "$(git merge-base origin/main HEAD)" > "$f"`. That covers committed, staged and unstaged changes; plain `git diff` misses the first two. Add new files too: `git ls-files -o --exclude-standard | while IFS= read -r n; do git diff --no-index /dev/null "$n"; done >> "$f"`. A design doc works the same way.
- Read the file before it leaves the machine. Remove secrets, tokens, `.env` contents and customer data; consultants are outside services.
- Reviewers attach the file with `brain-ask --context-file` (native applet, the default install; the legacy fallback has no `--context-file`, so paste the text into the prompt there).
- State the intent in two or three sentences, the repo constraints (language versions, platforms, hard rules), and what "done" means.
- Ask for real defects only: `file:line`, a concrete failure scenario (state and steps, then the wrong behavior), and severity. Then test gaps. No style comments.
- Do not include your own conclusions or suspicions. An independent read is the point.

## 2. Pick the panel

Default, as pstack runs it: three seats plus your own read.

- **Fable 5.2 at high.** RC lane: an `Agent` call with `subagent_type: general-purpose`, `model: fable`. `brain multi`: the `brain-fable` agent.
- **Opus 5.5 at high.** An `Agent` call with `subagent_type: general-purpose`, `model: opus`.
- **Gemini 4 Neon at xhigh.** The `brain-neon` agent.

The two Claude seats can open the diff file and the repo themselves; give them the path, not the text.

Use the cross-family panel instead, `brain-sol` (GPT), `brain-grok` (Grok) and `brain-neon` (Gemini), when Claude is at the usage reserve (the guard hook blocks Claude subagents; that block is deliberate, do not work around it) or the user asks for one. `brain-muse` takes the Gemini seat when Gemini is not linked, and `brain-astra` fits hard logic, `brain-kimi` very large inputs.

Every panel keeps at least one seat outside the author's family. A vendor that is not linked drops out of the panel; say so, and do not put a second lane from a family already on it. Effort: the seats above keep their listed level; on the cross-family panel use `xhigh` for subtle logic and concurrency, `high` otherwise. No seat runs above `xhigh`.

## 3. Run it in parallel, in the background

Start all three seats in one message with `run_in_background: true`. While they run, poll with `brain consult wait` and tell the user in one line what each seat is arguing. A consultant that answers `QUESTIONS:` gets the files it asked for and the same prompt once more, but only files inside the change's scope. Never send credentials, `.env` files, keys or unrelated private files, whoever asks.

## 4. Consolidate

Make one table with these columns: finding, which reviewers raised it, verdict, reason. For each finding:

- Read the cited code yourself before you decide.
- **Real:** you can state the failure scenario from the code. Fix it, and add a test that fails without the fix.
- **Not real:** say why in one line (the code path that rules it out).
- **Real but out of scope or very unlikely:** record it as a known limit.

Two or more families raising the same finding is high signal. A finding only one raised needs the code check before you act. You own every seat's output: never paste their text as your conclusion.

## 5. Loop

After the fixes, run the full test suites, save a new diff, and send it to the panel again with the same prompt. Stop when a round finds no new real defect, or after three rounds; then report what remains. Report each round: findings, verdicts, fixes, and test results.

## Arena mode: choosing between designs

Use this when several designs are viable and the choice matters (a data model, an API shape, a state machine).

1. Write the problem, the constraints, and the axes that decide it (for example correctness risk, migration cost, reader load, runtime cost).
2. Ask each seat for one complete design sketch, in parallel. Use `brain-luna` for extra mechanical drafts.
3. Compare the sketches in one table, one column per axis, with evidence for each cell.
4. Pick one, and graft the best parts of the others into it. Say what you rejected and why.
5. Prototype the riskiest part when a quick experiment can settle the choice. Build it in a scratch folder or a throwaway branch, never mixed into uncommitted work, and check `git status` before you delete it after it decides.
