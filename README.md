# mrcritic.nvim

[![test](https://github.com/alrad1/mrcritic.nvim/actions/workflows/test.yml/badge.svg)](https://github.com/alrad1/mrcritic.nvim/actions/workflows/test.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-yellow.svg)](LICENSE)

Review GitHub pull requests — or **local, uncommitted changes** — in Neovim: merge-base ↔ head
diffs over full files, comments and suggestions submitted as one atomic review, per-file progress
tracking — plus a local AI agent (Claude Code, Codex, pi, any CLI) that learns from your past
reviews and pre-checks new PRs for the things you usually flag.

The local mode is built for reviewing LLM output: your agent writes code into the working tree,
you review it with the exact same mechanics as a GitHub PR, and `S` copies structured feedback
to the clipboard — paste it back to the agent and re-review its fixes round after round,
without pushing anything anywhere.

![demo](assets/demo.gif)

Rewritten ideas of [pr.nvim](https://github.com/0xKitsune/pr.nvim).

## Requirements

- Neovim ≥ 0.10, `git`, [`gh`](https://cli.github.com/) (`gh auth login`)
- optional [telescope.nvim](https://github.com/nvim-telescope/telescope.nvim) (falls back to `vim.ui.select`)
- for AI: `claude`, `codex` or `pi` — or your own CLI

## Installation (lazy.nvim)

```lua
{
  "alrad1/mrcritic.nvim",
  dependencies = { "nvim-telescope/telescope.nvim" },
  opts = {
    ai = {
      enabled = true,
      agent = "claude", -- "claude" | "codex" | "pi" | key of your own agent
      summary_language = "English",
    },
  },
}
```

Environment check: `:checkhealth mrcritic`.

Want to poke around first? [PR #2](https://github.com/alrad1/mrcritic.nvim/pull/2) in this repo is a
permanent demo playground: `cd` into the plugin directory (e.g. `~/.local/share/nvim/lazy/mrcritic.nvim`),
run `:MRCritic 2` and try the whole workflow — reviews posted there are fair game.

## Usage

`<leader>mr` works out of the box (`global_keymaps.open`): with no review — the PR list; from another
tab — jump back to the review tab; pressed inside the review tab — the PR list again. It also checks
for new upstream commits along the way. Inside a review `-` goes back to the PR list at any time —
the session stays open in the background; picking another PR replaces it (drafts and progress are
kept per PR, so nothing is lost).

1. `:MRCritic` — open the review list with **provider tabs** in the title (`github`/`gitlab`/`local`,
   depending on the repo's remote, plus `local` always). `<Tab>`/`<S-Tab>` switch tabs in place,
   the choice sticks for the session. ★ marks PRs where your review is requested.
2. Selecting one → file picker (`●` reviewed, `💬` threads, `✎` drafts, `⚑` AI) with patch preview.
3. A file opens in a tab: BASE on the left, HEAD on the right (or unified — see `diff_mode`).
4. Comments accumulate locally (`✎`) and survive restarts.
5. `S` — submit everything as one review (Comment / Approve / Request changes) with a summary.

Comments are only accepted on lines inside diff hunks — the plugin warns you elsewhere.

### Keymaps in diff buffers

| Key | Action |
|---|---|
| `c` / `s` | comment / suggestion (visual — range) |
| `r` | reply to the thread on the line (posted immediately) |
| `gr` | resolve / unresolve the thread on the line |
| `e` / `x` | edit / delete a draft or AI recommendation on the line |
| `<CR>` | everything on the line: threads, drafts, AI |
| `a` / `X` | same, restricted to AI recommendations |
| `gA` | show / collapse full comment text under the lines |
| `]a` / `[a` | next / previous AI recommendation |
| `]t` / `[t` | next / previous comment |
| `]c` / `[c` | next / previous change |
| `]f` / `[f` / `f` | next / previous file / file picker |
| `R` / `]u` / `[u` | mark reviewed / next / previous unreviewed file |
| `gs` / `gF` | AI summary / findings picker (`<C-a>` accept, `<C-x>` dismiss) |
| `p` / `gd` | PR description / open working-tree file in a new tab |
| `U` | reload the review at the upstream head (new commits) |
| `-` | back to the PR list (the review stays open) |
| `S` / `Q` / `g?` | submit / close review / help |

In the comment editor: `<C-s>` or `:w` — save, `q` / `<C-c>` — cancel.
Every keymap can be remapped or disabled (`false`) in `keymaps`.

### Commands

```
:MRCritic                         PR list
:MRCritic list <search>           list with search (gh search syntax)
:MRCritic 123 | owner/repo#123 | <url>
:MRCritic local [worktree|branch|list]   review uncommitted/branch changes (no pushing)
:MRCritic files | threads | pending | findings | summary | info | progress | reviewed
:MRCritic submit [comment|approve|request_changes]
:MRCritic refresh | close | help
:MRCritic ai summary | review | cancel | log | status | use <agent>
:MRCritic settings                agent, provider, model, behavior (s — save as default)
:MRCritic learn import [repo|all] [N] | distill | rules | stats
```

For statuslines: `require("mrcritic").status()` → `PR #42 · ✓3/10 · 2 ✎ · 4 ⚑ · AI: review 12s`.

## Local reviews: the LLM feedback loop

`:MRCritic local` opens a review of what exists nowhere but your working directory — no push,
no MR, no hosting (also reachable as the `local` tab of the plain `:MRCritic` list). Two targets:

- **worktree** — HEAD vs a snapshot of the working tree (`git add -A` semantics: untracked files
  included, gitignored excluded). This is the mode for reviewing what a coding agent is writing
  *right now*. With a dirty worktree it's what `:MRCritic local` picks automatically.
- **branch** — merge-base(base, HEAD) vs HEAD, i.e. what the MR will look like
  (`:MRCritic local branch`; auto-picked when the worktree is clean).

Everything works the same as in a hosted review — the diff view, drafts, `R` progress, the AI
pre-review, watched updates (a cheap local poll notices worktree edits and offers `U` to reload).
Two things differ:

1. **`S` doesn't POST anything.** Submitting renders the review as feedback for the code author
   — an LLM agent — and copies it to the clipboard (a copy is kept in `…/mrcritic/exports/`).
   Paste it into your agent, let it fix the code, re-review. Every export is self-contained:
   open items from previous rounds are carried over with fresh line numbers, so `gr` (resolve)
   is how you say "this question is closed" and stop it from being re-sent.
2. **Submitted comments become threads** (`💬`) of the next round. They re-anchor when the agent
   shifts lines around and go `[outdated]` when the code they point at changes — a verification
   checklist of your past feedback, right in the diff.

`provider = "local"` in setup() makes it the default for bare `:MRCritic` too.

## Review progress

`R` marks a file as reviewed (stored locally). Icons: `●` reviewed, `○` not,
`◐` changed since review (new commits arrived — the mark no longer counts).
Progress is shown in the winbar, the file picker (`<C-u>` — unreviewed only) and the statusline.
`advance_on_reviewed = true` — open the next unreviewed file right after `R`.

## New commits and comments in an open PR

A background check runs every `update_check_interval` seconds (60 by default, `0` — off) plus on every
`<leader>mr`. New commits, a merge or a close — a one-time warning and a sticky note
`↑ new commits upstream` / `✔ merged` in the winbar, statusline and picker title.

The same check watches comment activity: when someone posts or edits a review comment upstream,
threads are reloaded in place (drafts and the diff are untouched) with a one-time notification
`💬 PR #42: 2 new comments · @alice`. Your own comments don't count as news — posting a reply
or a review from the plugin refreshes the threads anyway.

`U` / `:MRCritic refresh` — reload **in place**: the file is re-rendered at the new head keeping the
cursor position, drafts and reviewed marks survive, AI is recomputed for the new head.
`auto_refresh = true` — reload automatically when new commits arrive, without distracting you
(but note: every reload is a new AI agent run). Toggleable live in `:MRCritic settings`
(the Auto-refresh row, `s` to keep it as a startup default).

## Resolving threads

`gr` on a thread's line toggles its resolved state upstream (a picker if several threads share the
line); `<C-z>` does the same in the `:MRCritic threads` picker, and `z` in the line popup (`<CR>`).
Resolved threads stay visible but dimmed, with a `✓` marker and a `[resolved]` prefix in the picker.
Resolution is per-thread server-side state — no local bookkeeping to get out of sync.

## AI: summary and pre-review

With `ai.enabled = true`, opening a PR starts in the background:

- **summary** (`gs`) — risk assessment (🟢🟡🟠🔴), TL;DR, risks, suggested file reading order;
- **pre-review** — recommendations `⚑` right in the code, validated against the real diff (lines snap
  to the nearest commentable one). Written in your language (`ai.comment_language`) and style — the style
  is copied from your past comments, so the more you import (`:MRCritic learn import`), the closer it gets.

Ground rules:

- `e`/`a` — turn a recommendation into your draft (editable); `x`/`X` — delete (remembered as negative feedback);
- **AI never sends anything by itself** — `S` submits only your drafts;
- summaries and findings are cached per head sha: reruns happen on new commits, rule changes or manually;
- `inline_comments = false` — compact look, `gA` toggles it live.

The agent runs non-interactively in the repository root with read-only tools.
Configuration — `:MRCritic settings`: agent, provider, model (for pi — a live list from `pi --list-models`),
thinking level, languages; `s` snapshots as startup defaults, `r` reverts to your `setup()` config.

Your own agent is just an argv:

```lua
ai = {
  agent = "my",
  agents = {
    my = { cmd = { "my-llm", "--json" }, label = "my-llm · v2" },
    -- the prompt goes to stdin, the answer is read from stdout;
    -- "{output_file}" — read the answer from a file, "{prompt}" — pass the prompt as an argument
  },
}
```

### pi + swe-2.1

[pi](https://pi.dev) gives access to the swe model family through the `devin` provider:

```sh
pi install npm:pi-devin-local   # requires a logged-in devin CLI
```

then `ai = { agent = "pi" }` or switch live with `:MRCritic ai use pi`. Another model — copy the spec
with a different `--model` (`swe-2-flash` is cheaper, `swe-2.1:max` is stronger).

### Diff modes

`diff_mode = "split"` (default) — two panes BASE/HEAD, native diff; `"unified"` — one pane:
the HEAD file with removed lines spliced in, regions far from changes folded. In both, buffer line
numbers match the file, and comments work on any line, including removed ones.

## Memory: what the plugin learns

- Your submitted comments and accepted/dismissed AI recommendations go into a journal.
- Every `memory.distill_every` observations the agent rewrites `rules.md` — your personal checklist,
  fed into the pre-review of every new PR.
- Bootstrap: `:MRCritic learn import` — import your past comments (`all 100` — across all repositories).
- `:MRCritic learn rules` — open the checklist (hand-editable); team rules — `.mrcritic.md` in the repo root.

Data lives in `stdpath("data")/mrcritic/` (`memory/`, `reviews/` — drafts and progress, `ai/` — cache).

## Development

```sh
nvim --headless -u NONE -l tests/run.lua
```

## Plans

GitLab (`glab api`, interface stub in `providers/gitlab.lua`), "what changed since my last review"
(interdiff). The full ranked list with design notes lives in [ROADMAP.md](ROADMAP.md).
