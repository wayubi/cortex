# OpenCode agents and commands

The engineer, its subagents and the commands in `opencode/agents/` and `opencode/commands/`:
what each does, why it is built that way, what has been verified, and what is still open. Update it
when the design changes; the history of changes is in git.

## Goal

- An **engineer** primary agent owns a task end to end: reads the governing documents, plans,
  has fast **coder** subagents make the changes, verifies, and has the **advisor** and
  **reviewer** check the work automatically when it is done.
- Subtasks of one stage go out **in one batch**, so the engineer wakes once per stage, not once
  per subtask.
- The **advisor** is a critical second opinion from first principles: it finds the source
  documents itself, treats the caller's claims as claims, and checks the work against them. It
  needs **no project-specific instructions**.
- **Project-agnostic.** Used across many projects; nothing depends on one project's `AGENTS.md`.
- **Few model swaps** on the single GPU: the coordinator unloads the resident model whenever the
  requested model changes.
- A **triage** primary agent writes work orders: it triages open issues into ranked work orders.
  An **auditor** subagent, called by the engineer at the end, audits each finished work order and
  accepts and commits it or returns it with findings; the builder never closes its own work.
- **The primary is expected to make mistakes.** The advisor and reviewer exist to catch them, so
  the checkers' quality matters more than the engineer's.

## The agents and commands

Tracked in `opencode/agents/` and `opencode/commands/`, bind-mounted read-write over
`/root/.config/opencode/agents` and `/commands` in the `opencode` container (edits made from inside
OpenCode land in the working tree; review them with git). The rest of the config (`opencode.json`,
machine-specific skills) stays in the config volume.

| File | Kind | Model | What |
|---|---|---|---|
| `agents/engineer.md` | primary | inkling-2-mini-q4-128k-strata-think | plans, has coders write the bulk of the code and makes the surgical edits itself, quick-checks their work, then advisor until PASS, then reviewer, then (work orders) auditor until accepted |
| `agents/coder.md` | subagent | groot-19b-a3b-iq3m-128k-think-coder | makes file changes (code, data, documents) from a complete brief; only the named files |
| `agents/scout.md` | subagent | groot (same entry) | read-only search; answers with `path:line` evidence |
| `agents/vision.md` | subagent | gemma-4-12b-q4-64k-vision | reads images for the text-only agents |
| `agents/advisor.md` | subagent | nail-qwen3.6-35b-a3b-q4-128k-strata-think-coder | checks work and plans against the source documents; verdict `PASS` / `NOT PASSED` / `CAN'T VERIFY` |
| `agents/reviewer.md` | subagent | qwen-4-35b-a3b-q4-256k-strata-think | reviews the code changes for defects |
| `agents/triage.md` | primary | groot-19b-a3b-iq3m-128k-think-coder | triages issues into ranked work orders and keeps the triage index |
| `agents/auditor.md` | subagent | cyber-tiel-coder-35b-a3b-q4-128k-strata-think-coder | audits a finished work order: accepted and committed, returned, amended, or needs the user |
| `commands/implement.md` | `/implement <work order, issue or task>` | | the engineer implements it; a work order or issue ends with the auditor |
| `commands/review.md` | `/review [focus]` | | reviewer on uncommitted changes (else branch vs base) |
| `commands/verify.md` | `/verify [docs / focus]` | | advisor against the source documents |
| `commands/triage.md` | `/triage [scope]` | | the triage agent proposes work orders and a ranking; writes on approval |
| `commands/audit.md` | `/audit <work order> [decision]` | | the auditor by hand (the engineer calls it itself after a build) |
| `commands/handoff.md` | `/handoff [topic]` | | the current agent writes a `handoff-<topic>.md` in the project's planning folder (no swap) |

### Permissions

Kept short on purpose: earlier pattern lists (read-only git allow-lists, anchored deny lists,
special-character denies) kept refusing the agents' real work. Safety rests on the instructions
("change nothing") plus git, which shows any change.

| Agent | Edit tool | Shell | Also denied |
|---|---|---|---|
| advisor, reviewer, scout | no | **allowed**, except `rm`, `git push`, `git reset`, `git checkout`, `git restore`, `git clean`, `sudo`, `docker` | subagent; `question` (would block a batch); repeated failing calls (`doom_loop`) |
| coder | yes | none (it edits to a brief; the engineer runs the checks) | subagent; `question` (would block a batch); `doom_loop` |
| vision | no | none | subagent; `question`; `doom_loop` |
| triage | yes, by instruction only tracker records | **allowed**, except `rm`, `git push`, `git clean`, `sudo`, `docker`, any `git reset` (it would undo a commit as `--amend` does) and the bulk forms `git add -A`/`-u`/`.`, `git commit -a`/`--amend`, `git stash` | subagent; `doom_loop` |
| auditor | yes, by instruction only tracker records | as triage | subagent; `question` (it returns `NEEDS YOUR DECISION` instead); `doom_loop` |
| engineer | yes | **allowed**, except `git add`, `git commit`, `git reset`, `git push` (records and commits belong to the auditor) | |

OpenCode checks each part of a chained command (`a && b`, `a | b`, `a; b`) on its own; the last
matching rule wins. A `git push` or `git clean` deny, and the checkers' `reset`, `checkout` and
`restore` denies, are repeated for the `git -C <repo> …` form. The advisor and reviewer record `git -C <repo> status --porcelain` before and
after running project code and report any change a command made.

## Flow

1. Select `engineer` (Tab) in a **fresh session**, or run `/implement <task>`. Switching a
   long `build` session to the engineer mid-way led it to keep editing everything itself.
2. It reads the governing documents and the code; broad searches go to `scout` batches, images to
   `vision` (its own message).
3. It lists every fix and groups them by file, one coder per file, each with a complete brief
   (files, change, for data fixes the rule and source text, constraints, done-when). Independent
   groups go in one batch; dependent work (tests on new code, callers) in a later batch. It makes a
   change itself only when it is small (a few lines, a coder's missed item, wiring), and its report
   says who made each change.
4. Every coder task of a batch goes **in one message**; it waits for all of them.
5. **Quick check, not a review:** each coder's report and diff against its brief (only its files,
   every item done, nothing extra, no placeholders). Small gaps it fixes itself; larger ones go back
   as a follow-up batch. Then it runs the project's quick checks so their output can go to the
   advisor.
6. When it believes it is done: the **advisor alone**, with document and data paths, the diff,
   the full output of every script, scorer or test the documents name, and its claims; it fixes
   findings until the verdict is `PASS` (at most three rounds, else it reports the open findings
   and skips the reviewer). Then the **reviewer alone**; it passes when no Critical or High
   finding is open (at most two rounds), every other finding is fixed or answered in the report, and
   the advisor is asked once more if a fix changes behaviour a requirement covers. Each audit
   return allows one more round of each for its fixes.
7. Its report answers or escalates every item of the latest review.

### Work orders

Two runs, each in a **fresh session** (`/new`): `/triage`, then `/implement <work order>`. The
work order file is the hand-off, so the engineer needs no earlier chat (one that does shows the work
order is incomplete), and switching agents in one session would send its whole history to the
other model.

1. `/triage [scope]`: the triage agent reads the open issues (plans only when named) and the code they
   touch, leaves out what needs a decision, lacks evidence or should be closed, groups the rest
   (shared files or area, dependencies, shared checks; about five issues or one coherent change per
   work order; overlapping work orders made sequential), and ranks all open work orders (severity,
   then unblocking, then cost). It proposes and waits; on approval it writes the work orders from the
   template, adds the `**Work order:**` back-links and updates `tracker/work-orders/triage.md`.
   Before saving a work order it checks it: named files and functions exist at `Base`, quotes match
   the issues, every checklist command runs, and every issue criterion has a check the work order's
   rules allow (a conflict goes to the user in the proposal); and any two open work orders that
   change the same file, or whose checks measure what the other changes, are linked as
   predecessors. Approvals the user gives are written into the work order; commands are the ones
   the agents can run (no `docker exec`), and measurements write to an untracked scratch path. The
   agents' roles override older examples it copies (the builder never commits or closes an issue).
   Then it commits the records. A work order nobody has started it may revise
   (`/triage revise work-order-NNNNNN …`).
2. `/implement <work order>`: the engineer builds, has the advisor and then the reviewer check it,
   writes `Report back, round N` into the work order (starting with `Started from: <sha>`, the commit
   it began from: `Base` is only the state at triage), and calls the **auditor** with only the work
   order's path. A work order it cannot build as written gets a `stopped: work-order defect` report
   instead, and goes to the auditor at once; one that would do harm goes to the user; a doubtful one
   is followed literally, with the question in the report.
3. The auditor (inside step 2, or by hand with `/audit <work order>`) runs the PASS CHECKLIST
   itself, checks the diff from `Started from` against the scope and every included issue's
   acceptance criteria, and rules on the builder's questions.
   - **Accepted:** a review round with the results; the work order and the items it fully covered
     move to `resolved/`; each nit left unfixed becomes a new issue; the index is updated; and it
     **commits**, by explicit path: the work, then the records (the new issues among them).
   - **Returned:** a review round with numbered blocker and nit findings, rulings and any
     amendments, nothing committed. The engineer fixes the findings and calls it again, without
     stopping.
   - **Amended** (answering a stopped report): each claimed defect ruled amended or stands; the
     engineer builds from the amended work order.
   - **Needs your decision:** a criterion that was never checked or that the work order forbade
     checking, a check needing a model run or restart, a second stop, or a fourth return. The
     engineer stops and asks the user; the answer goes into `/audit <work order> <decision>`.
   New defects outside the scope become new issues too, so a later `/triage` can fold them and
   the nits into work orders.
4. `/implement issue-NNNNNN` skips triage for one issue: the issue is the record (its criteria are
   the checklist, reports and reviews go into it), the auditor audits it the same way, and a wrong
   issue goes to the user rather than to an amendment. An issue in an open work order is refused.

## Why it is built this way

- **Batches.** Each delegation swaps the engineer's model out and the coders' in, and back. The
  coordinator saves the evicted model's conversation and restores it after the next load (poly-strata
  included), so the engineer reads only what is new (measured 2026-12-28 on the inkling entry: 67 of 59470
  tokens, 1.6 s instead of 82 s; `polystrata.md`). Subagents sharing a model in one batch take turns in a
  single slot without re-reading: llama.cpp's RAM prompt cache (`--cache-ram`) keeps each one's
  prompt (measured on mellum: 21 tokens re-processed instead of 19K). One batch per stage means one
  wake-up instead of one per task.
- **One model per message.** Mixing models in one message swaps between requests. Coder + scout
  share groot; advisor, reviewer, vision and auditor each have their own entry. Two differently
  named models.ini entries swap even with the same weights, so agents that share a model use the
  identical entry name.
- **The engineer's model differs from every subagent's**; the batching rules assume each
  subagent call is a swap away from it.
- **Coders write the bulk of the code, even in one file; the engineer makes the surgical edits.**
  It kept failing to delegate. Under the first wording ("tiny edits" allowed, "code writing"
  delegated) groot made every fix itself, because the fixes were labels and records. The next rule
  (a single file, or fixes that build on each other, the engineer makes itself) still meant it never
  delegated: in the first work orders run
  (2026-11-26/27) every change was in one or two files, and the engineer, on inkling at 21 t/s
  decode, wrote everything itself through shell edits, with no coder or scout call at all. A
  batch costs two swaps; writing hundreds of lines at 21 t/s instead of mellum's 121 costs more.
  Delegation was then required for every change, with dependent work in a later batch.
- **Coders get the tasks with leverage, in small briefs.** The first coder model, Mellum (2.5B active), was fast but small. Its first real
  brief (2026-11-27) was one coder for three files, line numbers instead of text, and "read the
  work order first": in 12 minutes and ~39k output tokens it made two edits, one of which broke the
  file, spent turns on `execute` (sandboxed JavaScript, no `fs`), and reported the rest not done.
  A brief that spells out the code is no cheaper than the engineer writing it, so the split is by
  leverage: coders get tasks whose brief is much shorter than their output (new files and tests
  from an outline, a function from its behaviour, repeated changes); the engineer makes the
  surgical edits. A brief is one file and one task, self-contained, located by a quoted anchor, in
  behaviour rather than code. The coder searches with escaped regexes, reads each edit back and
  stops after two failed edits. How groot does as coder under these rules is unmeasured.
- **Advisor before reviewer, never together.** Reviewing code that does not yet meet the
  requirements is wasted, and its findings can conflict with the advisor's fixes. (Speed is not
  the reason: on one model both would keep their prompts, with the same two swaps.)
- **Advisor and reviewer only at the end**, never while planning or between batches: each call is
  a swap to a CPU-placed 35B. The cost is that a wrong plan is caught after the coders built on it;
  if the engineer often mis-plans, one advisor plan check before the first batch would cost one swap.
- **Advisor and reviewer run checks themselves.** Read-only, the advisor answered "can't verify"
  for every claim that needs a script's or test's output, exactly the claims an independent check
  matters most for. They run them without changing anything, and compare with the engineer's
  output; a difference is a finding.
- **Model-independent file access.** An advisor (qwen, later nail) reported existing files missing:
  paths relative to a folder the engineer had `cd`'d into, file search honouring `.gitignore`,
  shell commands refused, the repository in a subfolder. Fixed with absolute paths in every
  subagent prompt, a shell for the checkers, "a failed search is not proof of absence" (report
  **can't verify** and ask for the absolute path), and `git -C <folder>`. The coder reports a missing
  file as a question instead of creating it at the wrong path.
- **A refused command is never retried.** nail repeated one refused command ~60 times; the agents
  are told to do it another way or report it, and `doom_loop` is denied as a backstop.
- **Advisor re-derives and covers every review request.** An external review of a real round found
  a label "fixed" by applying the rule backwards, and a requested ruling left unanswered. The
  advisor now applies the rule itself to the underlying data for each corrected item (all up to
  ~20, else a stated sample) and gives `NOT PASSED` for any request of the latest review the work
  does not answer.
- **Advisor rules for records and process** (general, so no project needs its own): later reviews
  supersede earlier lists, counts do not satisfy per-item requirements, output files must hold real
  output, records (status, checkboxes, folder, name) must agree, the implementer must not close what
  a reviewer approves or edit a reviewer's text, uncommitted work is not done when commits are
  required.
- **Reviewer covers code defects, advisor covers requirements;** their descriptions point at each
  other. Both, and the engineer, read untracked files (`git status`), since coders create files
  `git diff` does not show.
- **Coder has minimal tools.** chosen when the coder was a small model that was poor at agentic work: the engineer
  explores, runs and verifies; the coder follows a brief and puts questions in its report.
- **Jobs that call cortex.** Any engineer turn is a request to its own model, so a turn while a
  script or test is sending requests to cortex swaps models under it. The engineer recognises
  such jobs (cortex URLs, `/v1/chat/completions`, an LLM client, a model setting; unknown = treat as
  one), runs them in one blocking call, and takes no turns or subagent calls until they end. A job
  that may outlast the shell timeout is not started by an agent: the user runs it and sends the
  output, since every call to wait for it would be another turn.
  Bot-marked scripts may be held up to `HUMAN_HOLD` (120 s) after its last request; that is expected.
- **Inkling as engineer** (inkling-2-mini, the user's choice on 2026-11-27; groot before). Now the
  poly-strata 128k entry: benched 2026-12-23 at 49.9 t/s decode and 656 t/s prefill. A fresh session
  that reads ~50K tokens spends about 75 s reading (computed); the slot cache spares it that after
  each subagent swap. It differs from every subagent's model, which the batching rules assume. Its planning quality
  as engineer is unmeasured. groot (61 / 1453 t/s, GPU) was the previous choice: fastest
  large-context model, 1 of 2 right on a hard benchmark.
- **The engineer does not commit or push** unless asked or the documents require it; work orders are committed by the auditor.
- **Triage and audit are separate agents.** Triage is many-to-many (every open issue, grouping,
  ranking) and needs a fast large-context model: groot (61 / 1453 t/s, on the GPU, proven at tool
  use; 2026-11-27). Its hardest job is a complete work order with an exact checklist, which keeps
  the audit mostly mechanical. The audit is one work order in depth, on a model different from the
  builder (inkling) and the checkers (nail-qwen, qwen-4) so it does not share their blind spots:
  cyber-tiel-coder 128k (37.4 / 1161 t/s; the user's choice, 2026-11-27; its judgement unmeasured).
- **The auditor is a subagent the builder calls, and stays independent.** The engineer passes only
  the work order's path; the auditor treats anything else it is told as a claim, reads the record
  and the repository itself and runs the checks itself. Its verdict lives in the work order, not in
  the engineer's word: a work order without an accepted review round is not accepted. A subagent
  cannot ask the user, so decisions come back as `NEEDS YOUR DECISION` and the engineer stops.
  Calling it from the engineer makes one `/implement` run the whole build-audit-fix loop, and the
  auditor's commit leaves the next work order a clean start.
- **Both may run shell commands and commit tracker records by explicit path;** bulk `git add` /
  `commit` forms are denied so neither can sweep up other work. Only the auditor commits code, and
  only on acceptance, only the files in the scope diff.
- **A check must exercise the change.** A test that reads saved output (a snapshot, a JSON file)
  passes whatever the change does if that output was made before it. A work order's tests read a
  tracked extraction whose stamps matched the code from before the change, written by the very
  guessing logic the work order removed, so they passed without proving its criteria. The first
  rule ("reads saved output instead of running the changed code") left a loophole the auditor
  used: the test ran the new code *on* the old output, so it leaned to accepting, with the gap as a
  nit. The rule is now one sentence in all three agents: a criterion is proven only by output the
  changed code produced from the input the criterion names. Triage includes the run that proves it
  (with approval) or says it cannot be proven; the engineer reports a check that cannot prove its
  criterion; the auditor records it as not met and puts it to the user, and an unmet criterion is
  never a nit.
- **Work-order records are append-only.** Builder reports and auditor reviews are added as numbered
  rounds and never edited; a wrong work order is corrected by an amendment in a review round. The
  history of what was asked, claimed and ruled stays readable, as the advisor's record rules expect.
- **A wrong work order is the auditor's to rule on, not the builder's.** The builder stops with
  evidence rather than building around a defect or editing the contract; the auditor rules with an
  amendment, which may correct the work order but never widen it or drop a criterion. A criterion the work order cannot check is settled by the user, because
  the fix (allow a model run, drop the criterion) is a decision, not a correction.
- **Three returned rounds, then the user.** A work order that fails three reviews is usually wrong
  itself (too big, or a bad rule); another round would not fix that.

## Verified

From the OpenCode v2.2.5 binary (2026-11-26; the container now runs a later v2):
- Permission rules: the **last matching rule wins**.
- Agents load from `{agent,agents}/**/*.md`; `mode: primary` is supported. Commands load from
  `{command,commands}/**/*.md` with `template`, `description`, `agent`, `model`, `subagent`;
  `$ARGUMENTS` is substituted (appended if absent).
- Shell commands are split at unquoted `;`, `&&`, `|`, and each part is checked separately.
- File search (glob) honours `.gitignore`.
- A running OpenCode session may need a restart to pick up changed agent files.

Measured:
- Two sessions on one model keep their prompts between turns (RAM prompt cache, mellum).
- A raw tool-call round trip through cortex works for groot and mellum on llama.cpp b12785.

## Unverified (check in real sessions)

Session data for checking these is in the config volume (`share/opencode/opencode.db`: tables
`session_v2` for subagent sessions by `agent`, `session_message` for tool calls and their status);
copy it out before reading. The openresty log shows the swaps:
`docker logs cortex-openresty-1 2>&1 | grep "switch:" | tail`.

- The engineer sends changes to coders (look for `switch:` to groot, and coder child sessions),
  and OpenCode runs a batch's subagent calls together (one switch per batch, not per task).
- Subagents get absolute paths (advisor sessions no longer open with `File not found` reads).
- groot's tool calls work inside OpenCode.
- The `read` tool passes images to the vision model as images.
- `doom_loop: deny` stops a subagent that repeats a failing call, and after how many.
- `/implement` leaves the session on the engineer afterwards, or only that one message.
- A `/model` choice on the engineer persists across Tab switches.
- The shell tool's maximum timeout (the cortex-job rule depends on it).
- The triage agent on groot: whether its work orders are complete enough for the builder, the
  grouping and ranking quality of `/triage`, whether it keeps to tracker records with the edit tool
  allowed, and whether its commits hold only its own files.
- The auditor on cyber-tiel: whether it catches a planted defect (a work order with a known missed
  check), whether it stays independent of what the engineer tells it, whether its commits hold only
  the scope's files, and whether the engineer really loops on `RETURNED` without stopping.

## Open items

### Models

- **The reviewer runs qwen-4, the advisor nail-qwen** (poly-strata; 75.1 / 2167 and 59.2 / 1898 t/s
  decode / prefill, both benched at 128k). Chosen on one past change with two known faults (2026-12-31, one
  run each): qwen-4 found both in 42 min and 172K output tokens; nail-qwen found neither in about
  3 min and 9K, with or without the prompt lines that ask for a worked example. qwen-4 ran at temp
  1.0 and nail-qwen at 0.6, so this is a hint, not a ranking. The same review by qwen-4 at
  `reasoning-effort = low` took 3.5 min and 12K tokens and found neither fault (one run). At 256k context the same review, at the default level, took 31 min and
  131K output tokens without compacting (the 128k run compacted twice), found both faults, and loaded
  with 11.6 of 12 GB VRAM in use (one run; the 256k entry is not benched, and restoring its slot after a
  swap is untested). As advisor, qwen-4 had been replaced
  on 2026-12-29: on audit reviews it wrote hundreds of thousands of tokens and often hit the engine's
  thinking limit, also at temp 0.6. Try candidates on a past review with known findings (give a
  candidate the state before the review and count the findings it catches), and check by running it
  that a known finding is real.
- **Nail and cyber-tiel need `kv = q8_0` on poly-strata.** With `q4_0` a restored slot gave garbage
  (`polystrata.md`), so in the first agent run on them (2026-12-30) the advisor, reviewer and auditor
  all failed: a pass without checking, a loop on one command, a tracker update claimed and never made.
  With `q8_0` restored turns are correct, and advisor, reviewer and auditor run there. The auditor's
  own test was two short audits with forced swaps (one correct change accepted and committed, one
  faulty one returned); a long audit is untested. The poly-strata decode / prefill figures above and for
  cyber-tiel (82.6 / 1708) were benched with `q4_0`, not since.
- **Advisor alternative:** gpt-oss-20b 128k-think-high (faster, a different family). Quality
  unmeasured, and it crashed in a benchmark on b10622 (cortex could not parse a reply: "does not
  match the expected peg-native format"); re-test on b12785.
- **Vision uses the 64k-vision entry**, untuned with the projector and unbenched (32k-vision is
  benched). Bench it, or fall back to 32k-vision.
- **Coder/scout:** groot 128k-think-coder (61 t/s decode). Quality in these roles is unmeasured.

### Hard-coder / thinker subagent on raon (planned, not added)

One subagent on **raon-1-mini** with two modes: **hard-coder** (the coder's rules, for tasks the
engineer marks hard or that failed verification after the default coder) and **thinker** (a decision on a
short, self-contained hard problem; no edits). groot stays the default coder (61 vs 27 t/s decode).

- **Evidence** (two private agentic fix benchmarks, one run per row unless noted): on the hard fix
  (the issue's own plan is wrong and must be checked against real data) raon Q4 4/4 and Q5 2/2
  right, cyber-tiel-coder-35b 3/3, groot IQ3_M 1/2, nail-qwen 0/1; raon took 24-42 min per run,
  groot 13-16 min. On the easier set raon Q5 passed both fixes, Q4 failed one.
- **Entry:** `raon-1-mini-q5-64k-think-coder`, copied from the 128k `-think-coder` section with
  `ctx-size 65536`, then bisected and benched. 64k budget: prompt and brief ~4-8K, files ~10-20K,
  reasoning ~8-16K, tool results ~3-6K; output cap 16,384. A smaller ctx lets `-fit` move more of
  the model to the GPU (gain unmeasured).
- **Unverified:** raon's tool calls inside OpenCode (the benchmarks used a different agent); raon
  on upstream b12785 was 21-30% slower at prefill (one sample), so it stays on its own router.

### Inkling (thinker candidate, second to raon)

inkling-2-mini is the slowest at prefill (64k 98 pp / 20 tg). A thinker role only if it beats raon
on non-coding reasoning: no tools, problem under ~4K tokens, always alone in its message. Entry
`inkling-2-mini-q4-32k-think-high` (`reasoning_effort` 0.9, `model-meta.json` `output: 16384`,
`override-tensor` re-tuned by hand for the freed VRAM), then bisected and benched.

**Before adding either:** a few hard problems from real work, same prompt, on raon Q5 64k, inkling
32k high, nail-qwen think and gpt-oss-20b think-high.

### qwen3.8-27B (saluki, swift, dirk): fallback only

Good but slow reasoning on the hard fix (often out of time before testing and committing), and a
sixth model to swap to. Fallback: swift 114k as hard-coder if raon's tool calls fail in OpenCode.

### Other

- If the end check (advisor ≤ 3 rounds, reviewer ≤ 2) is too slow, lower the caps or skip the
  reviewer when no code changed.
- Project-specific rules could live in a project's own OpenCode config folder rather than its
  `AGENTS.md`; where v2 looks for one is unverified.
- Not recommended: a long-context reader on qwen-3.5-9b 256k (a full read ~5 min); project-specific
  skills (the setup is project-agnostic).
