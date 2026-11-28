-- Prompt templates. Instructions are in English (best instruction-following); output language is configurable.
local util = require("mrcritic.util")

local M = {}

local function pr_header(s)
  local pr = s.pr
  return table.concat({
    string.format("Repository: %s", s.repo),
    string.format("%s: %s", require("mrcritic.review").label(s), pr.title),
    string.format("Author: @%s", pr.author),
    string.format("Branches: %s -> %s", pr.head or "?", pr.base or "?"),
    "",
    "Description:",
    util.truncate(pr.body ~= "" and pr.body or "(none)", 4000),
  }, "\n")
end

local function omitted_note(omitted)
  if #omitted == 0 then
    return ""
  end
  return "\nFiles not included in the diff below: " .. table.concat(omitted, ", ") .. "\n"
end

local DIFF_LEGEND = [[
Diff format: every line is prefixed with its line number.
  `R<n>  ` context line, line n of the NEW file
  `R<n>+ ` added line, line n of the NEW file (side RIGHT)
  `L<n>- ` removed line, line n of the OLD file (side LEFT)
The working directory is the repository, but the checked-out branch may differ from the PR head:
treat this diff as the source of truth; you may read other files only for context.]]

function M.summary(s, diff_text, omitted, language)
  return table.concat({
    "You are helping a developer review a pull/merge request. Write a concise summary for the reviewer.",
    "",
    pr_header(s),
    omitted_note(omitted),
    DIFF_LEGEND,
    "",
    "<diff>",
    diff_text,
    "</diff>",
    "",
    "Write the answer in " .. language .. ", as Markdown.",
    "",
    "Start with a single risk-assessment line in exactly this format (no heading):",
    "<emoji> **Risk: <level>** — <one short sentence: why, and how carefully a human should review>",
    "Levels:",
    "  🟢 low — routine, local changes; a quick skim is enough",
    "  🟡 medium — non-trivial logic or a wider blast radius; normal attention",
    "  🟠 high — careful review required: concurrency, migrations, security-sensitive or hard-to-test paths",
    "  🔴 critical — a human must examine very closely: possible data loss, auth/payments, destructive or breaking changes",
    "Judge by the worst thing that could happen if a bug slips in, not by the change size.",
    "",
    "Then continue with exactly these sections:",
    "## TL;DR — 1-3 sentences: what and why.",
    "## Changes — bullet list grouped by area, mention key files.",
    "## Risks — what could break, edge cases, migrations, compatibility, security, performance. Say 'none noticed' if none.",
    "## Review order — the order of files to read for the fastest understanding.",
    "No preamble, no closing remarks.",
  }, "\n")
end

function M.review(s, diff_text, omitted, opts)
  local rules = opts.rules ~= "" and opts.rules
    or "(no learned rules yet — report only clear defects: bugs, crashes, data loss, security issues; be conservative)"
  local language = opts.language
  local examples = opts.style_examples or {}
  local parts = {
    "You pre-review a pull/merge request on behalf of a specific reviewer.",
    "Goal: find places in THIS diff that the reviewer would most likely comment on, based on the checklist",
    "learned from their past reviews. Each finding must be ready to post as the reviewer's own comment.",
    "",
    "<reviewer_checklist>",
    rules,
    "</reviewer_checklist>",
  }
  if #examples > 0 then
    parts[#parts + 1] = ""
    parts[#parts + 1] = "Real review comments written by this reviewer (style reference — NOT findings for this diff):"
    parts[#parts + 1] = "<reviewer_comments>"
    for _, e in ipairs(examples) do
      parts[#parts + 1] = "<comment>" .. e .. "</comment>"
    end
    parts[#parts + 1] = "</reviewer_comments>"
  end
  if opts.project_rules and opts.project_rules ~= "" then
    vim.list_extend(parts, { "", "<project_rules>", opts.project_rules, "</project_rules>" })
  end
  vim.list_extend(parts, {
    "",
    pr_header(s),
    omitted_note(omitted),
    DIFF_LEGEND,
    "",
    "<diff>",
    diff_text,
    "</diff>",
    "",
    "Rules for findings:",
    "- Only lines that appear in the diff. Prefer side RIGHT (R<n>); use side LEFT (L<n>) only for removed code.",
    "- `line` is the last line of the commented range, `start_line` the first one (or null for a single line).",
    "- Follow the checklist first (set `rule` to its id, e.g. \"R3\"); use rule \"general\" only for real defects.",
    "- No praise, no restating the code, no style nitpicks unless the checklist asks for them.",
    "- `body` is the exact text of a review comment that will be posted under the reviewer's name, as is.",
    "  Write it ONLY in " .. language .. " (code identifiers stay as they are), even if the code or the PR is in",
    "  another language. Imitate the reviewer: the same length, tone, formality, phrasing, punctuation and",
    "  typical openings as in <reviewer_comments> and the checklist examples. A colleague must not be able",
    "  to tell it was not written by the reviewer: no AI phrasing (\"Consider…\", \"It might be worth…\"),",
    "  no headings, no bold labels, no rule ids, no severity, no greetings.",
    "- `title` is a 3-7 word label in " .. language .. " (shown only to the reviewer).",
    "- `suggestion` (optional) is the exact replacement code for lines start_line..line (no markdown fences);",
    "  only when the fix is obvious and local. Otherwise null.",
    "- At most " .. opts.max_findings .. " findings, most important first. An empty list is a valid answer.",
    "",
    "Answer with ONLY a JSON object in a ```json fenced block:",
    "```json",
    '{"findings": [{"path": "src/a.go", "side": "RIGHT", "start_line": null, "line": 42,',
    '  "severity": "error|warning|info", "rule": "R3", "title": "short title",',
    '  "body": "comment text", "suggestion": null}]}',
    "```",
  })
  return table.concat(parts, "\n")
end

function M.distill(current_rules, observations, max_rules)
  return table.concat({
    "You maintain a compact personal code-review checklist learned from ONE reviewer's real behaviour.",
    "The checklist is later used to pre-check new pull requests for exactly the things this reviewer flags.",
    "",
    "Current checklist:",
    "<rules>",
    current_rules ~= "" and current_rules or "(empty)",
    "</rules>",
    "",
    "New observations. Kinds:",
    "- comment: the reviewer wrote this comment themselves (strong signal)",
    "- imported: a historical comment of the reviewer (strong signal)",
    "- accepted: the reviewer accepted an AI finding for this rule (reinforce the rule)",
    "- dismissed: the reviewer rejected an AI finding (weaken or narrow the rule; drop it if repeatedly dismissed)",
    "",
    "<observations>",
    observations,
    "</observations>",
    "",
    "Update the checklist:",
    "- Generalize observations into concrete, checkable rules (what to look for in a diff), merge duplicates.",
    "- Ignore one-off remarks that cannot be generalized (questions, thanks, discussion, MR-specific facts).",
    "- Keep rule ids stable; new rules get the next free id. Keep `weight` = number of supporting observations.",
    "- Do not invent rules without supporting observations. At most " .. max_rules .. " rules, by weight desc.",
    "- Keep `example` in the reviewer's own language and tone.",
    "",
    "Answer with the full updated checklist inside <rules></rules>, strictly in this format:",
    "<rules>",
    "## R1. <short title>",
    "- weight: <int>",
    "- scope: <languages / paths / any>",
    "- check: <what exactly to look for in a diff>",
    "- why: <why the reviewer cares>",
    '- example: "<typical comment wording>"',
    "</rules>",
  }, "\n")
end

return M
