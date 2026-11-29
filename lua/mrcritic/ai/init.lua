-- AI orchestration: MR summary and pre-review against the learned rules.
local config = require("mrcritic.config")
local util = require("mrcritic.util")
local diff = require("mrcritic.diff")
local state = require("mrcritic.state")
local agent = require("mrcritic.ai.agent")
local prompts = require("mrcritic.ai.prompts")
local memory = require("mrcritic.ai.memory")

local M = {}

M.last_raw = {} -- task -> last raw agent answer (for :MRCritic ai log)

local function cfg()
  return config.get().ai
end

local function R()
  return require("mrcritic.review")
end

-- Prompt version: bump when the review prompt changes so cached findings are rebuilt.
local PROMPT_VERSION = "2"

-- Summary prompt version: bump when the summary prompt changes so cached summaries are rebuilt.
local SUMMARY_PROMPT_VERSION = "1"

function M.comment_language()
  local lang = cfg().comment_language
  if not lang or lang == "" or lang == "auto" then
    return cfg().summary_language
  end
  return lang
end

-- Everything that changes the findings: learned rules, project rules, output language, prompt version.
local function rules_hash(s)
  return util.hash(
    table.concat({ memory.rules(), memory.project_rules(s.root), M.comment_language(), PROMPT_VERSION }, "\0")
  )
end

local function input(s)
  return diff.build_input(s.files, { max_chars = cfg().max_diff_chars, ignore = cfg().ignore_files })
end

local function key_hint(name, fallback)
  local lhs = config.get().keymaps[name]
  return lhs and ("press " .. lhs) or fallback
end

function M.save_cache(s)
  state.save_ai(s.repo, s.number, {
    head_sha = s.head_sha,
    summary = s.summary,
    summary_v = s.summary and SUMMARY_PROMPT_VERSION or nil,
    findings = s.ai_rules_hash and s.findings or nil,
    rules_hash = s.ai_rules_hash,
  })
end

function M.on_open(s)
  local c = cfg()
  local cache = state.load_ai(s.repo, s.number)
  local same_head = cache.head_sha == s.head_sha
  if same_head then
    if cache.summary_v == SUMMARY_PROMPT_VERSION then
      s.summary = cache.summary
    end
    if cache.findings and cache.rules_hash then
      s.findings = cache.findings
      s.ai_rules_hash = cache.rules_hash
      require("mrcritic.view").refresh()
    end
  end
  if not c.enabled then
    return
  end
  if c.auto_summary and not s.summary then
    M.summary(s)
  end
  if c.auto_review and not (same_head and cache.findings and cache.rules_hash == rules_hash(s)) then
    M.review(s)
  end
end

function M.summary(s, opts)
  opts = opts or {}
  s = s or R().session
  if not s then
    util.warn("No active review")
    return
  end
  local text, _, omitted = input(s)
  util.notify(string.format("AI (%s): building summary…", agent.label()))
  agent.run("summary", prompts.summary(s, text, omitted, cfg().summary_language), { cwd = s.root }, function(err, out)
    if err then
      util.error("AI summary: " .. err)
      return
    end
    M.last_raw.summary = out
    s.summary = vim.trim(out)
    M.save_cache(s)
    if R().session ~= s then
      return
    end
    if opts.show then
      M.show_summary()
    else
      util.notify("AI summary ready (" .. key_hint("summary", ":MRCritic summary") .. ")")
    end
  end)
end

-- Validate agent findings against the real diff: known files, commentable lines, stable ids.
function M.normalize(s, raw)
  local out, seen = {}, {}
  for _, r in ipairs(type(raw) == "table" and raw or {}) do
    if type(r) == "table" and type(r.path) == "string" and (r.body or r.title) then
      local path = r.path:gsub("^[ab]/", "")
      local f = s.by_path[path]
      if f then
        local side = r.side == "LEFT" and "LEFT" or "RIGHT"
        local line, start = tonumber(r.line), tonumber(r.start_line)
        local item = {
          path = path,
          side = side,
          severity = type(r.severity) == "string" and r.severity:lower() or "warning",
          rule = (r.rule and r.rule ~= "general" and r.rule ~= vim.NIL) and tostring(r.rule) or nil,
          title = r.title and tostring(r.title) or util.first_line(tostring(r.body)),
          body = tostring(r.body or r.title),
          suggestion = type(r.suggestion) == "string" and r.suggestion ~= "" and r.suggestion or nil,
        }
        local snapped = line and diff.nearest_commentable(f, side, line, 3)
        if snapped then
          item.line = snapped
          if snapped ~= line then
            item.suggestion = nil -- the replacement was written for other lines
          elseif start and start < snapped and diff.is_commentable(f, side, start) then
            item.start_line = start
          end
        else
          -- outside the diff: can only go to the review summary
          item.general = true
          item.line = line
          item.suggestion = nil
          item.body = string.format("`%s%s`: %s", path, line and (":" .. line) or "", item.body)
        end
        item.id = util.hash(table.concat({ path, side, tostring(item.line), item.title, item.body }, "|"))
        if not seen[item.id] then
          seen[item.id] = true
          out[#out + 1] = item
        end
      end
    end
  end
  return out
end

function M.review(s)
  s = s or R().session
  if not s then
    util.warn("No active review")
    return
  end
  local rules = memory.rules()
  local project = memory.project_rules(s.root)
  local hash = rules_hash(s)
  local text, _, omitted = input(s)
  util.notify(
    string.format(
      "AI (%s): %s",
      agent.label(),
      rules == "" and "pre-review (no learned rules yet, only clear defects)…" or "pre-review with your rules…"
    )
  )
  local prompt = prompts.review(s, text, omitted, {
    rules = rules,
    project_rules = project,
    language = M.comment_language(),
    style_examples = memory.style_examples(s.repo, cfg().style_examples),
    max_findings = cfg().max_findings,
  })
  agent.run("review", prompt, { cwd = s.root }, function(err, out)
    if err then
      util.error("AI review: " .. err)
      return
    end
    M.last_raw.review = out
    local data = agent.extract_json(out)
    if type(data) ~= "table" or type(data.findings) ~= "table" then
      util.error("AI review: cannot parse the answer (:MRCritic ai log)")
      return
    end
    -- keep the accepted state of findings that survived a re-run
    local accepted = {}
    for _, f in ipairs(s.findings or {}) do
      if f.accepted then
        accepted[f.id] = true
      end
    end
    s.findings = M.normalize(s, data.findings)
    for _, f in ipairs(s.findings) do
      f.accepted = accepted[f.id]
    end
    s.ai_rules_hash = hash
    M.save_cache(s)
    if R().session ~= s then
      return
    end
    require("mrcritic.view").refresh()
    local n = #R().active_findings()
    util.notify(
      string.format(
        "AI: %d recommendation(s)%s",
        n,
        n > 0 and (" (" .. key_hint("findings", ":MRCritic findings") .. ")") or ""
      )
    )
  end)
end

function M.show_summary()
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  if not s.summary then
    if agent.running.summary then
      util.notify("AI summary is still running…")
      return
    end
    M.summary(s, { show = true })
    return
  end
  require("mrcritic.ui").markdown("AI summary · " .. R().label(s), util.split_lines(s.summary), {
    r = function(close)
      close()
      M.summary(s, { show = true })
    end,
  }, "r regenerate · q close")
end

function M.show_log()
  local lines = {}
  for task, raw in pairs(M.last_raw) do
    lines[#lines + 1] = "# " .. task
    lines[#lines + 1] = ""
    vim.list_extend(lines, util.split_lines(raw))
    lines[#lines + 1] = ""
  end
  if #lines == 0 then
    util.notify("No agent output yet")
    return
  end
  require("mrcritic.ui").markdown("agent output", lines)
end

function M.cancel(opts)
  opts = opts or {}
  local n = 0
  if opts.tasks then
    for _, t in ipairs(opts.tasks) do
      n = n + agent.cancel(t)
    end
  else
    n = agent.cancel()
    memory.distilling = false
  end
  if not opts.silent then
    util.notify(n > 0 and ("Cancelled " .. n .. " agent run(s)") or "No agent runs")
  end
end

function M.status()
  local st = agent.status()
  return st ~= "" and string.format("AI: %s (%s)", st, agent.label()) or ""
end

return M
