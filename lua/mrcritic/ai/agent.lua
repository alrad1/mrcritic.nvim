-- Runs a local CLI agent (claude, codex, anything else) non-interactively and returns its final answer.
local config = require("mrcritic.config")
local util = require("mrcritic.util")
local job = require("mrcritic.job")

local M = {}

M.running = {} -- task name -> { handle, started, agent }

---@param task string   logical task name ("summary", "review", "distill")
---@param prompt string
---@param opts { cwd?: string, agent?: string }
---@param cb fun(err: string|nil, text: string|nil)
function M.run(task, prompt, opts, cb)
  local cfg = config.get().ai
  local name = opts.agent or cfg.agent
  local spec = cfg.agents[name]
  if not spec or not spec.cmd then
    cb("unknown agent '" .. tostring(name) .. "' (see ai.agents)")
    return
  end

  local out_file
  local use_stdin = true
  local argv = {}
  for _, a in ipairs(spec.cmd) do
    if a == "{output_file}" then
      out_file = out_file or vim.fn.tempname()
      a = out_file
    elseif a == "{prompt}" then
      a = prompt
      use_stdin = false
    end
    argv[#argv + 1] = a
  end
  if vim.fn.executable(argv[1]) ~= 1 then
    cb("agent executable not found: " .. argv[1])
    return
  end

  M.cancel(task)
  local entry = { started = vim.uv.now(), agent = name }
  M.running[task] = entry
  entry.handle = job.run(argv, {
    cwd = opts.cwd,
    stdin = use_stdin and prompt or nil,
    timeout = cfg.timeout_ms,
    env = spec.env,
  }, function(err, out)
    if M.running[task] == entry then
      M.running[task] = nil
    end
    if entry.cancelled then
      return
    end
    if out_file then
      local content = util.read_file(out_file)
      os.remove(out_file)
      if content and vim.trim(content) ~= "" then
        out = content
      end
    end
    if err then
      cb(string.format("%s failed: %s", name, util.truncate(err, 800)))
      return
    end
    cb(nil, out)
  end)
end

-- Display name of an agent for the UI: the spec's `label`, or the key plus the model parsed from
-- cmd flags (`--model x`, `--model=x`, `-m x`). Falls back to the bare key.
---@param name? string  agent key (default: the active one)
function M.label(name)
  local ai = config.get().ai
  name = name or ai.agent
  local spec = ai.agents[name]
  if type(spec) ~= "table" then
    return tostring(name)
  end
  if spec.label then
    return spec.label
  end
  local model
  local cmd = spec.cmd or {}
  for i, a in ipairs(cmd) do
    if (a == "--model" or a == "-m") and type(cmd[i + 1]) == "string" then
      model = cmd[i + 1]
    elseif type(a) == "string" then
      local m = a:match("^%-%-model=(.+)$")
      if m then
        model = m
      end
    end
  end
  if model and model ~= "" then
    return name .. " · " .. model
  end
  return tostring(name)
end

function M.cancel(task)
  local tasks = task and { task } or vim.tbl_keys(M.running)
  local n = 0
  for _, t in ipairs(tasks) do
    local e = M.running[t]
    if e then
      e.cancelled = true
      if e.handle then
        pcall(e.handle.kill, e.handle, 15)
      end
      M.running[t] = nil
      n = n + 1
    end
  end
  return n
end

function M.status()
  local parts = {}
  for task, e in pairs(M.running) do
    parts[#parts + 1] = string.format("%s %ds", task, math.floor((vim.uv.now() - e.started) / 1000))
  end
  table.sort(parts)
  return table.concat(parts, ", ")
end

-- Extract a JSON value from an LLM answer (fenced ```json block, any fenced block, or the outermost {...}).
function M.extract_json(text)
  if not text then
    return nil
  end
  local candidates = {}
  for block in text:gmatch("```json%s*(.-)```") do
    candidates[#candidates + 1] = block
  end
  for block in text:gmatch("```%w*%s*(.-)```") do
    candidates[#candidates + 1] = block
  end
  local first = text:find("{", 1, true)
  local last = text:match(".*()}")
  if first and last and last > first then
    candidates[#candidates + 1] = text:sub(first, last)
  end
  candidates[#candidates + 1] = text
  for _, c in ipairs(candidates) do
    local v = util.json_decode(vim.trim(c))
    if type(v) == "table" then
      return v
    end
  end
  return nil
end

function M.extract_tag(text, tag)
  if not text then
    return nil
  end
  local body = text:match("<" .. tag .. ">%s*(.-)%s*</" .. tag .. ">")
  return body
end

return M
