-- Persistent per-MR state (pending comments, reviewed files, dismissed AI findings) and the AI result cache.
local config = require("mrcritic.config")
local util = require("mrcritic.util")

local M = {}

local function key(repo, number)
  return util.safe_name(repo) .. "__" .. tostring(number) .. ".json"
end

local function review_file(repo, number)
  return config.get().data_dir .. "/reviews/" .. key(repo, number)
end

local function ai_file(repo, number)
  return config.get().data_dir .. "/ai/" .. key(repo, number)
end

function M.load(repo, number)
  return util.read_json(review_file(repo, number)) or {}
end

function M.save(s)
  util.write_json(review_file(s.repo, s.number), {
    pending = s.pending,
    reviewed = s.reviewed,
    dismissed = s.dismissed,
    updated_at = os.time(),
  })
end

-- Delete every stored review, e.g. before re-importing.
function M.wipe()
  util.shell("rm -rf " .. config.get().data_dir .. "/reviews")
end

function M.load_ai(repo, number)
  return util.read_json(ai_file(repo, number)) or {}
end

function M.save_ai(repo, number, data)
  util.write_json(ai_file(repo, number), data)
end

return M
