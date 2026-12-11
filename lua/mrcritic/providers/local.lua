-- Offline provider. Git snapshots, diff projection, round storage and feedback
-- rendering live in independent modules; this file adapts them to the provider API.
local util = require("mrcritic.util")
local plumbing = require("mrcritic.providers.local.git")
local snapshot = require("mrcritic.providers.local.snapshot")
local diff = require("mrcritic.providers.local.diff")
local rounds = require("mrcritic.providers.local.rounds")
local export = require("mrcritic.providers.local.export")
local targets = require("mrcritic.providers.local.targets")
local git = plumbing.run

local M = { name = "local", label = "local", is_local = true, TARGET = targets.TARGET }
local P = { name = "local", label = "local", is_local = true }
P.__index = P

-- Kept as aliases for existing callers and tests of the pure helpers.
M._parse_diff, M._reanchor, M._render_export = diff.parse, diff.reanchor, export.render
P.snapshot_worktree, P.branch_endpoints = snapshot.worktree, snapshot.branch
P.files, P.threads, P.set_thread_resolved = diff.files, rounds.threads, rounds.set_resolved
P.submit_review = export.submit

function M.parse_ref(s)
  local n = vim.trim(s or ""):match("^#?(%d+)$")
  return n and { number = tonumber(n) } or nil
end

function M.detect(cwd, cb)
  local root = util.git_root(cwd)
  if not root then
    cb("not a git repository: " .. cwd)
    return
  end
  cb(nil, M.new({ cwd = root }))
end

function M.new(ctx)
  local root = util.git_root(ctx.cwd or ctx.root) or ctx.cwd or ctx.root
  local _, slug = require("mrcritic.providers.github").parse_remote(util.git_remote(root))
  local base = slug or vim.fn.fnamemodify(root, ":t")
  -- Local review identity is deliberately per-clone, not per hosted repository.
  local repo = "local:" .. base .. "-" .. util.hash(root):sub(1, 8)
  return setmetatable({ repo = repo, root = root, cwd = root }, P)
end

function P:endpoints(number, cb)
  local fetch = number == M.TARGET.worktree and self.snapshot_worktree
    or (number == M.TARGET.branch and self.branch_endpoints)
  if not fetch then
    cb("unknown local review target #" .. tostring(number))
    return
  end
  fetch(self, function(err, source)
    if err then
      cb(err)
      return
    end
    local description = targets.describe(number, source)
    description.base, description.head = source.base, source.head
    cb(nil, description)
  end)
end

function P:auto_target(cb)
  git(self, { "status", "--porcelain" }, nil, function(err, out)
    if err then
      cb("git status failed: " .. err)
      return
    end
    if vim.trim(out) ~= "" then
      cb(nil, M.TARGET.worktree)
      return
    end
    self:branch_endpoints(function(berr, ep)
      if berr or not ep or ep.base == ep.head then
        cb("nothing to review: the worktree is clean and the branch has no commits ahead of its base")
        return
      end
      cb(nil, M.TARGET.branch)
    end)
  end)
end

function P:list(_, cb)
  local function entry(number, source)
    local description = targets.describe(number, source)
    return {
      number = number,
      title = description.title,
      head = description.head_label,
      base = description.base_label,
      author = "you",
      draft = false,
      requested = {},
      updated_at = os.date("!%Y-%m-%dT%H:%M:%SZ"),
      url = self.root,
    }
  end
  local entries = { entry(M.TARGET.worktree) }
  self:branch_endpoints(function(err, ep)
    if not err and ep and ep.base ~= ep.head then
      entries[#entries + 1] = entry(M.TARGET.branch, ep)
    end
    cb(nil, entries)
  end)
end

function P:get(number, cb)
  self:endpoints(number, function(err, ep)
    if err then
      cb(err)
      return
    end
    cb(nil, {
      number = number,
      title = ep.title,
      body = ep.body,
      author = "you",
      head = ep.head_label,
      base = ep.base_label,
      head_sha = ep.head,
      base_sha = ep.base,
      url = self.root,
      draft = false,
      state = "OPEN",
    })
  end)
end

function P:merge_base(base_sha, _, cb)
  cb(nil, base_sha)
end

function P:file_content(sha, path, cb)
  git(self, { "cat-file", "blob", sha .. ":" .. path }, nil, function(err, out)
    if err then
      cb("cannot read " .. path .. " at " .. sha:sub(1, 8) .. ": " .. err)
      return
    end
    cb(nil, out)
  end)
end

function P:viewer(cb)
  if self._viewer then
    cb(nil, self._viewer)
    return
  end
  git(self, { "config", "user.name" }, nil, function(_, out)
    self._viewer = vim.trim(out or "") ~= "" and vim.trim(out) or "you"
    cb(nil, self._viewer)
  end)
end

function P:web_url()
  return self.root
end

function P:reply(_, _, _, cb)
  cb("replies are not supported in local reviews — the conversation continues through new rounds of feedback")
end

return M
