local util = require("mrcritic.util")
local config = require("mrcritic.config")
local diff = require("mrcritic.providers.local.diff")
local targets = require("mrcritic.providers.local.targets")
local M = {}

local function rounds_file(self, number)
  return config.get().data_dir .. "/rounds/" .. util.safe_name(self.repo) .. "__" .. tostring(number) .. ".json"
end

function M.load(self, number)
  local data = util.read_json(rounds_file(self, number))
  return type(data) == "table" and type(data.rounds) == "table" and data.rounds or {}
end

-- Atomic mkdir provides a cross-process writer lock. Readers never write back.
-- Fail closed on contention; callers keep their drafts and can retry.
function M.edit(self, number, fn, cb)
  local file = rounds_file(self, number)
  local made, merr = pcall(vim.fn.mkdir, vim.fn.fnamemodify(file, ":h"), "p")
  if not made then
    cb("cannot create rounds directory: " .. tostring(merr))
    return
  end
  local lock = file .. ".lock"
  local ok, err = vim.uv.fs_mkdir(lock, 448)
  if not ok then
    cb("local rounds are busy (or unavailable), retry: " .. tostring(err))
    return
  end
  local finished = false
  local function finish(e, value)
    if finished then
      return
    end
    finished = true
    vim.uv.fs_rmdir(lock)
    cb(e, value)
  end
  local success, failure = pcall(function()
    local text = util.read_file(file)
    local data, derr
    if text then
      data, derr = util.json_decode(text)
    end
    if text and (type(data) ~= "table" or type(data.rounds) ~= "table") then
      finish("cannot read local rounds: " .. tostring(derr or "invalid format"))
      return
    end
    fn(data and data.rounds or {}, function(e, value, rounds)
      if e then
        finish(e)
        return
      end
      local written, werr = pcall(util.write_json, file, { rounds = rounds })
      finish(not written and ("cannot save local rounds: " .. tostring(werr)) or nil, value)
    end)
  end)
  if not success then
    finish(tostring(failure))
  end
end

local function iso(ts)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", ts or os.time())
end

-- Threads are a read-only projection of immutable original anchors onto the
-- requested diff. Resolving a thread is an explicit, serialized store mutation.
function M.threads(self, number, cb, snapshot)
  self:files(number, function(err, files)
    if err then
      cb(err)
      return
    end
    local by_path = {}
    for _, f in ipairs(files or {}) do
      by_path[f.path] = f
    end
    local out = {}
    -- Read after the async diff, so a concurrent resolve is visible. Reanchoring
    -- is a projection only: the original anchor remains immutable on disk.
    for _, round in ipairs(M.load(self, number)) do
      for _, c in ipairs(round.comments or {}) do
        c = vim.deepcopy(c)
        local pos = diff.reanchor(c, by_path[c.path])
        if pos then
          diff.move_anchor(c, pos)
        end
        out[#out + 1] = {
          id = c.id,
          thread_id = c.id,
          path = c.path,
          line = pos or c.line,
          start_line = c.start_line,
          side = c.side or "RIGHT",
          body = c.body or "",
          author = c.author or "you",
          created_at = iso(c.created_at),
          updated_at = iso(c.created_at),
          is_resolved = c.resolved == true,
          outdated = pos == nil,
          round = round.n,
          diff_hunk = c.context, -- frozen at submit time, like GitHub's diff_hunk
        }
      end
    end
    table.sort(out, function(a, b)
      return (a.created_at .. a.id) < (b.created_at .. b.id)
    end)
    cb(nil, out)
  end, snapshot)
end

function M.set_resolved(self, thread_id, resolved, cb)
  -- scan both targets: the thread id is unique, but we don't know which file holds it
  for _, number in ipairs({ targets.TARGET.worktree, targets.TARGET.branch }) do
    local rounds = M.load(self, number)
    local found = false
    for _, round in ipairs(rounds) do
      for _, c in ipairs(round.comments or {}) do
        if c.id == thread_id then
          c.resolved = resolved
          found = true
        end
      end
    end
    if found then
      M.edit(self, number, function(current, done)
        for _, round in ipairs(current) do
          for _, c in ipairs(round.comments or {}) do
            if c.id == thread_id then
              c.resolved = resolved
              done(nil, resolved, current)
              return
            end
          end
        end
        done("thread not found in local rounds")
      end, cb)
      return
    end
  end
  cb("thread not found in local rounds")
end

return M
