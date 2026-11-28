-- Settings panel: a float with rows for the active agent, its provider/model/thinking and the main
-- AI behavior knobs. <CR> on a row opens a menu (or input) to change the value.
-- Edits apply to the live config immediately; `s` snapshots them as startup defaults
-- (data_dir/settings.json, applied after setup()), `r` drops the snapshot and reverts to setup().
local config = require("mrcritic.config")
local util = require("mrcritic.util")
local job = require("mrcritic.job")

local M = {}

local function agent_mod()
  return require("mrcritic.ai.agent")
end

---------------------------------------------------------------------------
-- argv flag helpers
---------------------------------------------------------------------------

local function pat_esc(s)
  return (s:gsub("(%W)", "%%%1"))
end

-- Value of `--flag x` or `--flag=x` in an argv list (last occurrence wins).
function M.get_flag(cmd, flag)
  local value
  for i, a in ipairs(cmd) do
    if a == flag and type(cmd[i + 1]) == "string" then
      value = cmd[i + 1]
    elseif type(a) == "string" then
      local m = a:match("^" .. pat_esc(flag) .. "=(.+)$")
      if m then
        value = m
      end
    end
  end
  return value
end

-- Set `--flag value` in an argv list (in place): replaces the first occurrence, drops duplicates,
-- appends when missing, removes when value is nil.
function M.set_flag(cmd, flag, value)
  local found = false
  local out = {}
  local i = 1
  while i <= #cmd do
    local a = cmd[i]
    if a == flag then
      if not found and value ~= nil then
        out[#out + 1] = flag
        out[#out + 1] = value
      end
      found = true
      i = i + 2 -- skip the flag and its value
    elseif type(a) == "string" and a:match("^" .. pat_esc(flag) .. "=") then
      if not found and value ~= nil then
        out[#out + 1] = flag
        out[#out + 1] = value
      end
      found = true
      i = i + 1
    else
      out[#out + 1] = a
      i = i + 1
    end
  end
  if not found and value ~= nil then
    out[#out + 1] = flag
    out[#out + 1] = value
  end
  for k = 1, #out do
    cmd[k] = out[k]
  end
  for k = #out + 1, #cmd do
    cmd[k] = nil
  end
  return cmd
end

---------------------------------------------------------------------------
-- persistence
---------------------------------------------------------------------------

local function settings_path()
  return config.get().data_dir .. "/settings.json"
end

local AI_KEYS = { "enabled", "agent", "auto_summary", "auto_review", "summary_language", "comment_language" }
local GENERAL_KEYS = { "diff_mode", "inline_comments", "advance_on_reviewed" }

-- Apply data_dir/settings.json on top of the merged config. Called once from setup().
function M.apply_saved()
  local saved = util.read_json(settings_path())
  if type(saved) ~= "table" or type(saved.ai) ~= "table" then
    return false
  end
  local cfg = config.get()
  local ai = cfg.ai
  for _, k in ipairs(AI_KEYS) do
    if saved.ai[k] ~= nil then
      ai[k] = saved.ai[k]
    end
  end
  for name, ospec in pairs(saved.ai.agents or {}) do
    if type(ospec) == "table" and type(ospec.cmd) == "table" then
      ai.agents[name] = ai.agents[name] or {}
      ai.agents[name].cmd = vim.deepcopy(ospec.cmd)
      ai.agents[name].label = ospec.label ~= vim.NIL and ospec.label or nil
    end
  end
  if type(saved.general) == "table" then
    for _, k in ipairs(GENERAL_KEYS) do
      if saved.general[k] ~= nil then
        cfg[k] = saved.general[k]
      end
    end
  end
  return true
end

-- Snapshot the current effective settings as startup defaults.
function M.save()
  local cfg = config.get()
  local ai = cfg.ai
  local agents = {}
  for name, spec in pairs(ai.agents) do
    agents[name] = { cmd = vim.deepcopy(spec.cmd), label = spec.label }
  end
  local data = { version = 1, ai = { agents = agents }, general = {} }
  for _, k in ipairs(AI_KEYS) do
    data.ai[k] = ai[k]
  end
  for _, k in ipairs(GENERAL_KEYS) do
    data.general[k] = cfg[k]
  end
  util.write_json(settings_path(), data)
end

-- Drop the snapshot and revert the live config to the user's setup() opts.
function M.reset()
  os.remove(settings_path())
  config.setup(require("mrcritic.config").user_opts or {})
end

function M.has_saved()
  return vim.fn.filereadable(settings_path()) == 1
end

---------------------------------------------------------------------------
-- pi model catalog (pi --list-models)
---------------------------------------------------------------------------

M.pi_catalog = nil -- cached for the session: { { provider, id, context, thinking } }

local function parse_pi_models(out)
  local models = {}
  for _, line in ipairs(util.split_lines(out)) do
    local provider, id, ctx, thinking = line:match("^(%S+)%s+(%S+)%s+(%S+)%s+%S+%s+(%S+)%s+%S+%s*$")
    if provider and provider ~= "provider" then
      models[#models + 1] = { provider = provider, id = id, context = ctx, thinking = thinking == "yes" }
    end
  end
  return models
end

M._parse_pi_models = parse_pi_models

---@param cb fun(models: table|nil, err: string|nil)
local function pi_models(cb)
  if M.pi_catalog then
    cb(M.pi_catalog)
    return
  end
  if vim.fn.executable("pi") ~= 1 then
    cb(nil, "pi executable not found")
    return
  end
  job.run({ "pi", "--list-models" }, { timeout = 30000 }, function(err, out)
    if err then
      cb(nil, err)
      return
    end
    local models = parse_pi_models(out)
    if #models == 0 then
      cb(nil, "could not parse `pi --list-models` output")
      return
    end
    M.pi_catalog = models
    cb(models)
  end)
end

---------------------------------------------------------------------------
-- row actions
---------------------------------------------------------------------------

local function ai()
  return config.get().ai
end

local function active_spec()
  local c = ai()
  return c.agents[c.agent] or {}, c.agent
end

-- Pick one of the configured agents.
local function choose_agent(redraw)
  local c = ai()
  local names = vim.tbl_keys(c.agents)
  table.sort(names)
  vim.ui.select(names, {
    prompt = "AI agent",
    format_item = function(n)
      return string.format("%s%s — %s", n, n == c.agent and " (current)" or "", agent_mod().label(n))
    end,
  }, function(choice)
    if choice then
      c.agent = choice
    end
    redraw()
  end)
end

-- Write both --provider and --model into the agent cmd (they only make sense together).
local function apply_pi_model(spec, provider, id)
  M.set_flag(spec.cmd, "--provider", provider)
  M.set_flag(spec.cmd, "--model", id)
end

local function model_menu(spec, models, provider, redraw)
  local list = vim.tbl_filter(function(m)
    return not provider or m.provider == provider
  end, models)
  table.sort(list, function(a, b)
    return (a.provider .. "/" .. a.id) < (b.provider .. "/" .. b.id)
  end)
  if #list == 0 then
    util.warn("No models" .. (provider and (" for provider " .. provider) or ""))
    redraw()
    return
  end
  local items = { { custom = true } }
  vim.list_extend(items, list)
  require("mrcritic.picker").pick({
    title = provider and (provider .. " models") or "pi models",
    items = function()
      return items
    end,
    format = function(m)
      if m.custom then
        return "✎ custom model id…"
      end
      local cur = M.get_flag(spec.cmd, "--model")
      return string.format(
        "%s%s/%s · %s ctx%s",
        m.id == cur and "● " or "  ",
        m.provider,
        m.id,
        m.context,
        m.thinking and " · thinking" or ""
      )
    end,
    ordinal = function(m)
      return m.custom and "custom" or (m.provider .. "/" .. m.id)
    end,
    on_select = function(m)
      if m.custom then
        vim.ui.input({ prompt = "Model id: ", default = M.get_flag(spec.cmd, "--model") or "" }, function(inp)
          if inp and vim.trim(inp) ~= "" then
            M.set_flag(spec.cmd, "--model", vim.trim(inp))
          end
          redraw()
        end)
        return
      end
      apply_pi_model(spec, m.provider, m.id)
      redraw()
    end,
  })
end

local function choose_pi_model(redraw)
  local spec = active_spec()
  util.notify("Loading pi models…")
  pi_models(function(models, err)
    if not models then
      util.warn("pi models unavailable (" .. tostring(err) .. "), entering the id manually")
      vim.ui.input({ prompt = "Model id: ", default = M.get_flag(spec.cmd, "--model") or "" }, function(inp)
        if inp and vim.trim(inp) ~= "" then
          M.set_flag(spec.cmd, "--model", vim.trim(inp))
        end
        redraw()
      end)
      return
    end
    model_menu(spec, models, M.get_flag(spec.cmd, "--provider"), redraw)
  end)
end

local function choose_pi_provider(redraw)
  local spec = active_spec()
  util.notify("Loading pi models…")
  pi_models(function(models, err)
    if not models then
      util.warn("pi providers unavailable (" .. tostring(err) .. ")")
      vim.ui.input({ prompt = "Provider: ", default = M.get_flag(spec.cmd, "--provider") or "" }, function(inp)
        if inp and vim.trim(inp) ~= "" then
          M.set_flag(spec.cmd, "--provider", vim.trim(inp))
        end
        redraw()
      end)
      return
    end
    local seen, providers = {}, {}
    for _, m in ipairs(models) do
      if not seen[m.provider] then
        seen[m.provider] = true
        providers[#providers + 1] = m.provider
      end
    end
    table.sort(providers)
    vim.ui.select(providers, {
      prompt = "Provider (then pick a model)",
      format_item = function(p)
        return p .. (p == M.get_flag(spec.cmd, "--provider") and " (current)" or "")
      end,
    }, function(p)
      if not p then
        redraw()
        return
      end
      -- provider and model only make sense together: the model menu writes both
      model_menu(spec, models, p, redraw)
    end)
  end)
end

local THINKING_LEVELS = { "off", "minimal", "low", "medium", "high", "xhigh", "max" }

local function choose_thinking(redraw)
  local spec = active_spec()
  local cur = M.get_flag(spec.cmd, "--thinking")
  local items = { "(default — remove flag)" }
  vim.list_extend(items, THINKING_LEVELS)
  vim.ui.select(items, {
    prompt = "Thinking level",
    format_item = function(l)
      return l .. (l == cur and " (current)" or "")
    end,
  }, function(choice)
    if choice then
      -- NB: `cond and nil or x` is broken in Lua (nil is falsy) — branch explicitly
      M.set_flag(spec.cmd, "--thinking", choice ~= items[1] and choice or nil)
    end
    redraw()
  end)
end

-- Free-form flag edit for non-pi agents; empty input removes the flag.
local function edit_flag_input(flag, prompt, redraw)
  local spec = active_spec()
  if not spec.cmd then
    util.warn("The active agent has no cmd to edit")
    redraw()
    return
  end
  vim.ui.input({
    prompt = prompt,
    default = M.get_flag(spec.cmd, flag) or "",
  }, function(inp)
    if inp then
      M.set_flag(spec.cmd, flag, vim.trim(inp) ~= "" and vim.trim(inp) or nil)
    end
    redraw()
  end)
end

local function edit_model_input(redraw)
  edit_flag_input("--model", "Model (empty removes --model): ", redraw)
end

local function edit_provider_input(redraw)
  edit_flag_input("--provider", "Provider (empty removes --provider): ", redraw)
end

-- Current cursor position of the open review file, in file-line space (for re-rendering after a mode switch).
local function view_file_pos(s)
  local v = s and s.view
  if not v then
    return nil
  end
  if v.unified then
    if not vim.api.nvim_win_is_valid(v.win) then
      return nil
    end
    local e = v.map[vim.api.nvim_win_get_cursor(v.win)[1]]
    if e and e.kind == "removed" then
      return { side = "LEFT", line = e.old }
    elseif e then
      return { side = "RIGHT", line = e.new }
    end
  elseif v.right and vim.api.nvim_win_is_valid(v.right.win) then
    return { side = "RIGHT", line = vim.api.nvim_win_get_cursor(v.right.win)[1] }
  end
  return nil
end

local DIFF_MODES = {
  { id = "split", desc = "two panes: BASE left, HEAD right (native diff)" },
  { id = "unified", desc = "one pane: HEAD file with removed lines spliced in" },
}

local function choose_diff_mode(redraw)
  local cfg = config.get()
  vim.ui.select(DIFF_MODES, {
    prompt = "Diff mode",
    format_item = function(m)
      return string.format("%s%s — %s", m.id, m.id == cfg.diff_mode and " (current)" or "", m.desc)
    end,
  }, function(choice)
    if choice and choice.id ~= cfg.diff_mode then
      cfg.diff_mode = choice.id
      -- re-render the open file in the new mode, keeping the cursor position
      local s = require("mrcritic.review").session
      if s and s.view then
        local pos = view_file_pos(s)
        require("mrcritic.view").show(s.view.path, pos and { line = pos.line, side = pos.side } or {})
      end
    end
    redraw()
  end)
end

local function toggle(key, redraw)
  local c = ai()
  c[key] = not c[key]
  redraw()
end

local function edit_text(key, prompt, redraw)
  vim.ui.input({ prompt = prompt, default = tostring(ai()[key] or "") }, function(inp)
    if inp and vim.trim(inp) ~= "" then
      ai()[key] = vim.trim(inp)
    end
    redraw()
  end)
end

---------------------------------------------------------------------------
-- panel
---------------------------------------------------------------------------

local function is_pi_exe(spec)
  local exe = spec.cmd and spec.cmd[1] or ""
  return exe == "pi" or exe:match("/pi$") ~= nil
end

-- Rows for the current state. A row is { key, label, value, action } or { section = name } or { text = line }.
function M.rows()
  local c = ai()
  local spec, name = active_spec()
  local cmd = spec.cmd or {}
  local rows = {
    { section = "Agent" },
    {
      key = "agent",
      label = "Agent",
      value = agent_mod().label(name),
      action = choose_agent,
    },
  }
  if is_pi_exe(spec) then
    rows[#rows + 1] = {
      key = "provider",
      label = "Provider",
      value = M.get_flag(cmd, "--provider") or "(none)",
      action = choose_pi_provider,
    }
    rows[#rows + 1] = {
      key = "model",
      label = "Model",
      value = M.get_flag(cmd, "--model") or "(pi default)",
      action = choose_pi_model,
    }
    local th = M.get_flag(cmd, "--thinking")
    if not th then
      local suffix = (M.get_flag(cmd, "--model") or ""):match(":([a-z]+)$")
      th = suffix and (suffix .. " (from model suffix)") or "(cli default)"
    end
    rows[#rows + 1] = {
      key = "thinking",
      label = "Thinking",
      value = th,
      action = choose_thinking,
    }
  else
    rows[#rows + 1] = {
      key = "model",
      label = "Model",
      value = M.get_flag(cmd, "--model") or "(cli default)",
      action = edit_model_input,
    }
    if M.get_flag(cmd, "--provider") then
      rows[#rows + 1] = {
        key = "provider",
        label = "Provider",
        value = M.get_flag(cmd, "--provider"),
        action = edit_provider_input,
      }
    end
  end

  rows[#rows + 1] = { section = "View" }
  rows[#rows + 1] = {
    key = "diff_mode",
    label = "Diff mode",
    value = config.get().diff_mode or "split",
    action = choose_diff_mode,
  }

  rows[#rows + 1] = { section = "Behavior" }
  local function onoff(v)
    return v and "on" or "off"
  end
  rows[#rows + 1] = {
    key = "enabled",
    label = "AI enabled",
    value = onoff(c.enabled),
    action = function(redraw)
      toggle("enabled", redraw)
    end,
  }
  rows[#rows + 1] = {
    key = "auto_summary",
    label = "Auto summary",
    value = onoff(c.auto_summary),
    action = function(redraw)
      toggle("auto_summary", redraw)
    end,
  }
  rows[#rows + 1] = {
    key = "auto_review",
    label = "Auto pre-review",
    value = onoff(c.auto_review),
    action = function(redraw)
      toggle("auto_review", redraw)
    end,
  }
  rows[#rows + 1] = {
    key = "summary_language",
    label = "Summary language",
    value = tostring(c.summary_language or ""),
    action = function(redraw)
      edit_text("summary_language", "Summary language: ", redraw)
    end,
  }
  rows[#rows + 1] = {
    key = "comment_language",
    label = "Comment language",
    value = tostring(c.comment_language or ""),
    action = function(redraw)
      edit_text("comment_language", "Comment language (auto = summary language): ", redraw)
    end,
  }
  return rows, spec
end

M.ns = vim.api.nvim_create_namespace("mrcritic.settings")

function M.open()
  local buf, win, close = require("mrcritic.ui").float({
    title = "mrcritic settings",
    lines = { "" },
    width = 72,
    height = 24,
    pin = true,
    footer = "<CR> change · s save as default · r reset to config · q close",
  })
  vim.wo[win].cursorline = true

  local row_at = {} -- line number (1-based) -> row

  local function render(keep_key)
    local rows, spec = M.rows()
    local lines, kinds = {}, {}
    row_at = {}
    local cursor_line, first_row_line = nil, nil
    for _, row in ipairs(rows) do
      if row.section then
        lines[#lines + 1] = ""
        kinds[#kinds + 1] = "blank"
        lines[#lines + 1] = "  " .. row.section
        kinds[#kinds + 1] = "section"
      else
        lines[#lines + 1] = string.format("    %-18s %s", row.label, row.value)
        kinds[#kinds + 1] = "row"
        row_at[#lines] = row
        first_row_line = first_row_line or #lines
        if row.key == keep_key then
          cursor_line = #lines
        end
      end
    end
    lines[#lines + 1] = ""
    kinds[#kinds + 1] = "blank"
    local cmdline = spec.cmd and table.concat(spec.cmd, " ") or ""
    lines[#lines + 1] = "  cmd: " .. util.first_line(cmdline, 66)
    kinds[#kinds + 1] = "info"
    lines[#lines + 1] = M.has_saved()
        and "  ● saved defaults active — they override setup() (r reverts)"
      or "  ○ session values — press s to make them the startup defaults"
    kinds[#kinds + 1] = "info"

    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
    for i, kind in ipairs(kinds) do
      if kind == "section" then
        vim.api.nvim_buf_add_highlight(buf, M.ns, "Title", i - 1, 0, -1)
      elseif kind == "row" then
        vim.api.nvim_buf_add_highlight(buf, M.ns, "Comment", i - 1, 4, 22)
      elseif kind == "info" then
        vim.api.nvim_buf_add_highlight(buf, M.ns, "Comment", i - 1, 0, -1)
      end
    end
    if vim.api.nvim_win_is_valid(win) then
      pcall(vim.api.nvim_win_set_cursor, win, { cursor_line or first_row_line or 1, 0 })
    end
  end

  local function current_row_key()
    if not vim.api.nvim_win_is_valid(win) then
      return nil
    end
    local row = row_at[vim.api.nvim_win_get_cursor(win)[1]]
    return row and row.key or nil
  end

  local function redraw()
    if not vim.api.nvim_buf_is_valid(buf) then
      return
    end
    render(current_row_key())
    -- the winbar shows the active agent label; keep it in sync with panel edits
    pcall(function()
      require("mrcritic.view").update_winbar()
    end)
  end

  vim.keymap.set("n", "<CR>", function()
    local row = row_at[vim.api.nvim_win_get_cursor(win)[1]]
    if row and row.action then
      row.action(redraw)
    end
  end, { buffer = buf, nowait = true })

  vim.keymap.set("n", "s", function()
    local ok, err = pcall(M.save)
    util.notify(ok and "Settings saved as startup defaults (" .. settings_path() .. ")" or ("Save failed: " .. tostring(err)))
    redraw()
  end, { buffer = buf, nowait = true })

  vim.keymap.set("n", "r", function()
    M.reset()
    util.notify("Reverted to your setup() config")
    redraw()
  end, { buffer = buf, nowait = true })

  render(nil)
  return buf, win, close
end

return M
