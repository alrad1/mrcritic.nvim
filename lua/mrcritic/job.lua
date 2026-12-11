-- Async process helpers on top of vim.system. Commands are always argv lists (no shell, no escaping issues).
local util = require("mrcritic.util")

local M = {}

---@param cmd string[]
---@param opts? { cwd?: string, stdin?: string, timeout?: integer, env?: table<string,string> }
---@param cb fun(err: string|nil, stdout: string, res: table)
---@return vim.SystemObj|nil
function M.run(cmd, opts, cb)
  opts = opts or {}
  local ok, handle = pcall(vim.system, cmd, {
    text = true,
    cwd = opts.cwd,
    stdin = opts.stdin,
    timeout = opts.timeout,
    env = opts.env,
  }, function(res)
    vim.schedule(function()
      local stdout = res.stdout or ""
      if res.code == 0 and res.signal == 0 then
        cb(nil, stdout, res)
        return
      end
      local err = vim.trim((res.stderr or "") .. "\n" .. stdout)
      if res.code == 124 then
        err = "timed out" .. (err ~= "" and (": " .. err) or "")
      elseif res.signal ~= 0 and err == "" then
        err = "killed by signal " .. res.signal
      end
      if err == "" then
        err = "exit code " .. tostring(res.code)
      end
      cb(err, stdout, res)
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb(string.format("failed to run %s: %s", cmd[1], tostring(handle)), "", { code = -1 })
    end)
    return nil
  end
  return handle
end

---@param cb fun(err: string|nil, data: any)
function M.json(cmd, opts, cb)
  return M.run(cmd, opts, function(err, out)
    if err then
      cb(err)
      return
    end
    local data, derr = util.json_decode(out)
    if data == nil then
      cb("invalid JSON from " .. cmd[1] .. ": " .. tostring(derr))
      return
    end
    cb(nil, data)
  end)
end

-- Coalesce concurrent (err, value) operations by key. Results are not cached;
-- a later call starts a new operation. Clear the entry before invoking waiters
-- so a callback can safely start the next flight.
function M.single_flight(owner, key, fn, cb)
  owner._flights = owner._flights or {}
  local entry = owner._flights[key]
  if entry then
    entry[#entry + 1] = cb
    return
  end
  entry = { cb }
  owner._flights[key] = entry
  local finished = false
  fn(function(err, value)
    if finished then
      return
    end
    finished = true
    owner._flights[key] = nil
    for _, waiter in ipairs(entry) do
      waiter(err, value)
    end
  end)
end

-- Run named tasks in parallel. Each task is fun(done) where done(err, value).
-- cb receives { [name] = { err = ..., value = ... } }.
function M.parallel(tasks, cb)
  local results, pending = {}, 0
  for _ in pairs(tasks) do
    pending = pending + 1
  end
  if pending == 0 then
    cb(results)
    return
  end
  for name, task in pairs(tasks) do
    task(function(err, value)
      if results[name] then
        return
      end
      results[name] = { err = err, value = value }
      pending = pending - 1
      if pending == 0 then
        cb(results)
      end
    end)
  end
end

-- Map over items with bounded concurrency. fn(item, done) where done(value).
function M.map_limit(items, limit, fn, cb)
  local results, next_idx, active, finished = {}, 1, 0, 0
  if #items == 0 then
    cb(results)
    return
  end
  local function launch()
    while active < limit and next_idx <= #items do
      local idx = next_idx
      next_idx = next_idx + 1
      active = active + 1
      fn(items[idx], function(value)
        results[idx] = value
        active = active - 1
        finished = finished + 1
        if finished == #items then
          cb(results)
        else
          launch()
        end
      end)
    end
  end
  launch()
end

return M
