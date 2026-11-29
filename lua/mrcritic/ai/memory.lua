-- Learning memory: a journal of what you actually flag in reviews, distilled by the agent into a rules file
-- (a personal checklist) that is used to pre-check new MRs.
--
--   <data_dir>/memory/journal.jsonl  append-only observations (your comments, accepted / dismissed AI findings)
--   <data_dir>/memory/rules.md       distilled checklist (plain Markdown, safe to edit by hand)
--   <data_dir>/memory/meta.json      bookkeeping (how much of the journal is distilled, imported ids)
local config = require("mrcritic.config")
local util = require("mrcritic.util")
local diff = require("mrcritic.diff")

local M = {}

M.distilling = false

function M.paths()
  local d = config.get().data_dir .. "/memory"
  return { dir = d, journal = d .. "/journal.jsonl", rules = d .. "/rules.md", meta = d .. "/meta.json" }
end

local function load_meta()
  return util.read_json(M.paths().meta) or {}
end

local function save_meta(m)
  util.write_json(M.paths().meta, m)
end

function M.journal()
  local out = {}
  for line in (util.read_file(M.paths().journal) or ""):gmatch("[^\n]+") do
    local e = util.json_decode(line)
    if type(e) == "table" then
      out[#out + 1] = e
    end
  end
  return out
end

function M.rules()
  return vim.trim(util.read_file(M.paths().rules) or "")
end

function M.project_rules(root)
  local name = config.get().memory.project_rules_file
  if not name or name == "" or not root then
    return ""
  end
  return vim.trim(util.read_file(root .. "/" .. name) or "")
end

-- Append observations. Entries with `external_id` are de-duplicated (imported history).
---@return integer added
function M.record(entries)
  if not config.get().memory.enabled or #entries == 0 then
    return 0
  end
  local m = load_meta()
  m.seen = m.seen or {}
  local lines = {}
  for _, e in ipairs(entries) do
    if not (e.external_id and m.seen[e.external_id]) then
      if e.external_id then
        m.seen[e.external_id] = true
      end
      e.ts = e.ts or os.time()
      lines[#lines + 1] = vim.json.encode(e)
    end
  end
  if #lines > 0 then
    util.append_file(M.paths().journal, table.concat(lines, "\n") .. "\n")
    save_meta(m)
  end
  return #lines
end

-- Your own recent review comments, used as tone/wording samples for AI findings.
-- Comments from the same repository go first; very short ("+1", "ok") and very long ones are skipped.
---@return string[]
function M.style_examples(repo, n)
  n = n or 15
  local same, other, seen = {}, {}, {}
  local journal = M.journal()
  for i = #journal, 1, -1 do
    local e = journal[i]
    local body = vim.trim(e.body or "")
    if
      (e.kind == "comment" or e.kind == "imported" or e.kind == "accepted")
      and #body >= 15
      and #body <= 600
      and not body:find("```suggestion", 1, true)
      and not seen[body]
    then
      seen[body] = true
      local list = (repo and e.repo == repo) and same or other
      list[#list + 1] = body
    end
  end
  local out = vim.list_slice(same, 1, n)
  vim.list_extend(out, vim.list_slice(other, 1, n - #out))
  return out
end

function M.undistilled_count()
  return #M.journal() - (load_meta().distilled or 0)
end

function M.maybe_distill()
  local cfg = config.get()
  if not (cfg.memory.enabled and cfg.memory.auto_distill and cfg.ai.enabled) then
    return
  end
  if M.undistilled_count() >= cfg.memory.distill_every then
    M.distill({ silent = true })
  end
end

local function code_for(s, p)
  local f = s.by_path[p.path]
  if not f or p.general or not p.line then
    return nil
  end
  local code = diff.snippet(f, p.side or "RIGHT", p.line, 3)
  return code ~= "" and code or nil
end

-- Called after a successful submit with the comments that were posted.
function M.record_submitted(s, items)
  local entries = {}
  for _, p in ipairs(items) do
    entries[#entries + 1] = {
      kind = p.source == "ai" and "accepted" or "comment",
      repo = s.repo,
      path = p.path,
      lang = p.path and util.filetype(p.path) or nil,
      body = p.body,
      code = code_for(s, p),
      rule = p.finding and p.finding.rule or nil,
    }
  end
  M.record(entries)
  M.maybe_distill()
end

function M.record_dismissed(s, finding)
  if not config.get().memory.record_dismissed then
    return
  end
  M.record({
    {
      kind = "dismissed",
      repo = s.repo,
      path = finding.path,
      lang = util.filetype(finding.path),
      body = (finding.title or "") .. ": " .. (finding.body or ""),
      code = code_for(s, finding),
      rule = finding.rule,
    },
  })
  M.maybe_distill()
end

local function format_observations(entries)
  local out = {}
  for i, e in ipairs(entries) do
    local head = string.format(
      "--- #%d [%s] %s:%s%s%s",
      i,
      e.kind or "comment",
      e.repo or "?",
      e.path or "?",
      (e.lang and e.lang ~= "") and (" (" .. e.lang .. ")") or "",
      e.rule and (" rule " .. e.rule) or ""
    )
    out[#out + 1] = head
    if e.code and e.code ~= "" then
      out[#out + 1] = "code:"
      out[#out + 1] = util.truncate(e.code, 1500)
    end
    out[#out + 1] = "comment:"
    out[#out + 1] = util.truncate(e.body or "", 1500)
  end
  return table.concat(out, "\n")
end

-- Feed undistilled observations to the agent and rewrite rules.md. Processes the journal in batches.
function M.distill(opts)
  opts = opts or {}
  if M.distilling then
    util.notify("Learning is already running")
    return
  end
  local cfg = config.get().memory
  local journal = M.journal()
  local done_n = load_meta().distilled or 0
  local batch = vim.list_slice(journal, done_n + 1, math.min(#journal, done_n + cfg.distill_batch))
  if #batch == 0 then
    if not opts.silent then
      util.notify("Nothing new to learn from")
    end
    return
  end

  local agent = require("mrcritic.ai.agent")
  local prompt = require("mrcritic.ai.prompts").distill(M.rules(), format_observations(batch), cfg.max_rules)
  M.distilling = true
  util.notify(string.format("Learning from %d new observation(s)…", #batch))
  vim.fn.mkdir(M.paths().dir, "p")
  agent.run("distill", prompt, { cwd = M.paths().dir }, function(err, text)
    M.distilling = false
    if err then
      util.error("Learning failed: " .. err)
      return
    end
    local rules = agent.extract_tag(text, "rules")
    if not rules or not rules:find("##", 1, true) then
      util.error("Learning failed: the answer has no <rules> block")
      return
    end
    local paths = M.paths()
    local old = util.read_file(paths.rules)
    if old then
      util.write_file(paths.rules .. ".bak", old)
    end
    util.write_file(paths.rules, rules .. "\n")
    local m = load_meta() -- re-read: records may have been appended meanwhile
    m.distilled = done_n + #batch
    m.distilled_at = os.time()
    save_meta(m)
    local n_rules = select(2, rules:gsub("\n##%s", "")) + (rules:match("^##%s") and 1 or 0)
    util.notify(string.format("Review rules updated: %d rule(s). :MRCritic learn rules to view", n_rules))
    if #M.journal() > m.distilled then
      vim.defer_fn(function()
        M.distill({ silent = true })
      end, 100)
    end
  end)
end

-- Bootstrap memory from your past review comments on the forge.
---@param opts { scope?: "repo"|"all", limit?: integer }
function M.import(opts)
  opts = opts or {}
  local function with_provider(cb)
    local s = require("mrcritic.review").session
    if s then
      cb(s.provider)
      return
    end
    local cwd = vim.fn.getcwd()
    require("mrcritic.providers").resolve(util.git_root(cwd) or cwd, nil, function(err, prov)
      if err then
        util.error(err)
        return
      end
      cb(prov)
    end)
  end
  with_provider(function(prov)
    util.notify(
      string.format(
        "Importing your review comments (%s, last %d reviewed MRs)…",
        opts.scope or "repo",
        opts.limit or 30
      )
    )
    prov:my_review_comments(opts, function(err, comments, n_prs)
      if err then
        util.error("Import failed: " .. err)
        return
      end
      local entries = {}
      for _, c in ipairs(comments) do
        local hunk = c.diff_hunk and util.split_lines(c.diff_hunk) or {}
        entries[#entries + 1] = {
          external_id = (prov.label or "x") .. ":" .. tostring(c.id),
          kind = "imported",
          repo = c.repo,
          path = c.path,
          lang = c.path and util.filetype(c.path) or nil,
          body = c.body,
          code = #hunk > 0 and table.concat(vim.list_slice(hunk, math.max(1, #hunk - 11), #hunk), "\n") or nil,
        }
      end
      local added = M.record(entries)
      util.notify(string.format("Imported %d new comment(s) from %d MR(s)", added, n_prs or 0))
      if added > 0 then
        if config.get().ai.enabled then
          M.distill()
        else
          util.notify("Run :MRCritic learn distill to build rules (ai.enabled is false)")
        end
      end
    end)
  end)
end

function M.open_rules()
  local p = M.paths().rules
  if vim.fn.filereadable(p) == 0 then
    util.write_file(
      p,
      table.concat({
        "## R1. <short title>",
        "- weight: 1",
        "- scope: any",
        "- check: <what to look for in a diff>",
        "- why: <why it matters>",
        '- example: "<typical comment>"',
        "",
      }, "\n")
    )
  end
  vim.cmd("tabedit " .. vim.fn.fnameescape(p))
end

function M.stats()
  local journal = M.journal()
  local kinds = {}
  for _, e in ipairs(journal) do
    kinds[e.kind or "?"] = (kinds[e.kind or "?"] or 0) + 1
  end
  local m = load_meta()
  local rules = M.rules()
  local n_rules = 0
  for _ in rules:gmatch("##%s") do
    n_rules = n_rules + 1
  end
  local lines = {
    "# mrcritic memory",
    "",
    string.format("- observations: **%d** (undistilled: %d)", #journal, #journal - (m.distilled or 0)),
  }
  for k, n in pairs(kinds) do
    lines[#lines + 1] = string.format("  - %s: %d", k, n)
  end
  lines[#lines + 1] = string.format(
    "- rules: **%d**%s",
    n_rules,
    m.distilled_at and (" (updated " .. os.date("%Y-%m-%d %H:%M", m.distilled_at) .. ")") or ""
  )
  lines[#lines + 1] = "- files: `" .. M.paths().dir .. "`"
  lines[#lines + 1] = ""
  if rules ~= "" then
    lines[#lines + 1] = "---"
    lines[#lines + 1] = ""
    vim.list_extend(lines, util.split_lines(rules))
  end
  require("mrcritic.ui").markdown("memory", lines)
end

return M
