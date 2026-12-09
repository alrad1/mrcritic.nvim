# Roadmap

Feature ideas ranked by value, with design notes from the 2025-11 analysis session.
Implemented since then: comment-activity notifications, thread resolve/unresolve.

Legend: value / rough effort.

---

## 1. Interdiff — "what changed since my last review" ★ top priority

Value: very high / effort: medium-high. Already referenced in README plans.

**Problem:** when new commits arrive, `U` reloads the whole diff and AI re-reviews everything
(expensive, and you re-read code you already reviewed).

**Design:**
- Store the sha at which the review was last submitted (or each file was marked reviewed).
  `state.lua` already persists per-repo/number data — extend the schema.
- On refresh, fetch `gh api repos/{repo}/compare/{old_head}...{new_head}` — it returns the
  inter-commit diff (files + patches) without extra plumbing.
- New view mode "since my last review": file list limited to files touched in the delta,
  winbar note. The existing `◐ changed` mechanism already detects exactly these files —
  interdiff makes them the *only* thing you look at.
- AI reviews only the delta diff (cheaper, fewer repeated findings on old code). Cache key
  must incorporate the delta range, not just head sha.
- Edge: force-push rewrites history → compare may be empty or huge; fall back to full diff
  with a warning.
- GitHub UI prior art: "view changes since your last review" link.

## 2. Cross-repo review inbox

Value: high for multi-repo users / effort: low-medium.

**Problem:** the PR list is scoped to the current repo; people working across many repos
need a single "reviews requested of me" entry point.

**Design:**
- `:MRCritic inbox` (or a tab/section in the PR list): `gh search prs review-requested:@me
  --state open` (or `search/issues` API with `is:pr review-requested:@me`).
- Selecting an entry opens the review with an explicit `owner/repo#N` ref — `M.open` already
  supports cross-repo refs; the session root/cwd needs care (agent runs in repo root — for
  a foreign repo there may be no local checkout; degrade gracefully or clone-less mode).
- Open question: file content fetching currently prefers local git objects — works fine
  via API fallback for repos without a local checkout.

## 3. Interactive AI chat about the diff

Value: high / effort: medium.

**Problem:** AI is strictly one-shot (summary + findings). The natural next step is asking
questions: "explain this hunk", "why did you flag this?", "is this nil-safe given the caller
in file X?".

**Design:**
- `ga` on a line/range (or in the `<CR>` popup) opens a prompt; the agent gets the diff input
  (already built by `diff.build_input`) plus the specific file/line context.
- Conversation buffer (markdown float or a dedicated tab) with follow-up questions —
  agents are one-shot CLIs, so "conversation" = resending context + history in the prompt.
- Also: "justify finding" action on AI findings — ask the agent to verify its own finding
  with read access to the full repo (cheap false-positive reduction, see also verified findings).

## 4. Conversation view (PR timeline)

Value: medium-high / effort: low-medium.

**Problem:** only inline review comments are visible. The general PR conversation (issue
comments, other people's review summaries with approve/request-changes) often holds half
the context ("I did this deliberately because…").

**Design:**
- `:MRCritic conversation` / key in info float: merged timeline of `issues/comments` and
  `pulls/reviews` endpoints, sorted by created_at, markdown float.
- Cheap version: extend `p` (PR description) with the timeline below the description.
- Replying to the conversation = plain issue comment POST (separate from review comments).

## 5. Verified AI findings (agent runs tests in a worktree)

Value: high differentiator / effort: high.

**Problem:** the agent is read-only and hallucinates about runtime behavior; false positives
are the main pain of AI review.

**Design:**
- Create a git worktree at the PR head sha, let the agent compile/run tests there
  (opt-in per repo — `.mrcritic.md` could carry the test command).
- Findings become "verified" / "unverified" — different icon, sorted first.
- Depends on the worktree infrastructure of the checkout feature.
- Security: running arbitrary PR code locally is risky — needs explicit opt-in,
  possibly sandboxing instructions.

## 6. PR checkout into a worktree

Value: medium-high / effort: medium.

**Problem:** `gd` opens the working-tree file, which may have nothing to do with the PR head
(there is already a warning). Real navigation needs the actual PR code.

**Design:**
- `git fetch origin pull/N/head` + `git worktree add .git/mrcritic-pr-N <sha>` (or under
  stdpath("cache")); reuse across files/sessions, clean up when stale.
- `gd` then opens the worktree file with full LSP (definitions/references) at the correct sha.
- Enables local application of AI suggestions before sending them, running tests, etc.

## 7. Commit-by-commit review mode

Value: medium / effort: medium-high.

For large PRs with atomic commits: pick a commit range, review per-commit diffs.
`pulls/N/commits` endpoint lists commits; per-commit diffs come from the compare API.
Open questions: how reviewed-tracking maps onto commits; comments must still anchor to
the full-PR diff positions (GitHub comments on commit views don't port to the PR diff).

## 8. Word-level diff highlighting

Value: medium / effort: low-medium.

Native vim diff highlights whole lines only. Use `vim.diff(old, new, { result_type = "indices" })`
on counterpart changed lines and add intra-line extmark highlights for changed character ranges
(deleted text can't be shown inline in split mode, but unified mode could strikethrough it).
Pure-UX feature, no API surface.

## 9. CI / check-run status

Value: medium / effort: low.

- `commits/{sha}/check-runs` (or `gh pr checks`) in `:MRCritic info` and as an icon in the
  PR list; `mergeable` state from the PR payload.
- Optionally a winbar note when CI fails — affects whether re-review is even needed.

## 10. Smaller quality-of-life items

Value: low-medium / effort: low each.

- **Open in browser / copy permalink** — currently only a text URL in `:MRCritic info`;
  add `gx`-style opener for the PR and for individual comment threads (`t.url` is already loaded).
- **Merge after approve** — `:MRCritic merge` wrapping `gh pr merge` (with method choice).
- **Batch operations in the findings picker** — accept-all / dismiss-all visible/filtered.
- **Multiple concurrent sessions** — `M.session` is a singleton; reviewing two PRs at once
  means finishing one first. Session-per-tab refactor.
- **AI precision stats in `learn stats`** — accept/dismiss rates per rule; which rules
  produce noise (the journal already records enough data).
- **Whitespace-insensitive diff toggle** — native `diffopt` iwhite for split mode;
  note the API patch itself still contains whitespace changes.

## Providers

- **GitLab** — stub in `providers/gitlab.lua`, interface documented there. `glab api` for
  REST; note GitLab resolves discussions via REST (`/discussions/:id/resolve`), unlike GitHub.
- **Local** — implemented in `providers/local.lua` (2025-12): review uncommitted worktree
  changes (incl. untracked files) or the branch diff without pushing. The worktree is snapshotted
  as a deterministic commit-tree over a persistent shadow index, so head-movement detection,
  the diff view and content fetching reuse the stock machinery. Submit renders feedback for
  the code author (an LLM agent) into the clipboard instead of POSTing; submitted comments live
  on as rounds in `data/rounds/`, synthesized back into threads with content-based re-anchoring,
  and unresolved items are carried over into every new export until resolved.
  Natural next steps: piping the feedback straight into an agent CLI (the loop is one step away),
  a rounds history picker, explicit range targets (`HEAD~3…`), interdiff “what changed since
  the previous round” — which is also the cheapest test bed for idea #1 above.
- Optional-provider methods added 2025-11: `thread_activity` (comment-activity probe),
  `set_thread_resolved` — providers may omit them, features degrade gracefully.
