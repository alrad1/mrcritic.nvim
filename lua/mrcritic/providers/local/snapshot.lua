local job = require("mrcritic.job")
local plumbing = require("mrcritic.providers.local.git")
local git, rev_parse = plumbing.run, plumbing.rev_parse
local M = {}

-- Per-process scratch indexes, shared only by instances in this Neovim.
local snapshots = {}

local EMPTY_TREE = "4b825dc642cb6eb9a060e54bf8d69288fbee4904"

-- Fixed identity makes `git commit-tree` deterministic: the snapshot commit hash is a pure
-- function of (tree, parent), so it moves exactly when the reviewed content or HEAD moves.
local SNAPSHOT_ENV = {
  GIT_AUTHOR_NAME = "mrcritic",
  GIT_AUTHOR_EMAIL = "mrcritic@localhost",
  GIT_AUTHOR_DATE = "1970-01-01T00:00:00Z",
  GIT_COMMITTER_NAME = "mrcritic",
  GIT_COMMITTER_EMAIL = "mrcritic@localhost",
  GIT_COMMITTER_DATE = "1970-01-01T00:00:00Z",
}

-- Snapshot the whole worktree (tracked modifications + untracked files, minus gitignored ones)
-- as a deterministic commit whose parent is HEAD. Uses a persistent shadow index so unchanged
-- files are not rehashed on every poll. Nothing in the user's index or worktree is touched;
-- the only side effect is a few small dangling git objects, eventually collected by gc.
---@param cb fun(err: string|nil, snap?: { base: string, head: string, head_commit: string|nil })
function M.worktree(self, cb)
  local cache = snapshots[self.root]
  if not cache then
    cache = { index = vim.fn.tempname() .. ".index" }
    snapshots[self.root] = cache
  end
  job.single_flight(cache, "snapshot", function(done)
    local idx = cache.index
    local env = { GIT_INDEX_FILE = idx }
    rev_parse(self, "HEAD", function(_, head)
      local function seed(fn)
        if cache.seeded and cache.head == head then
          fn()
          return
        end
        git(self, { "read-tree", head or "--empty" }, { env = env }, function(err)
          if err then
            done("snapshot: read-tree failed: " .. err)
            return
          end
          cache.seeded, cache.head = true, head
          fn()
        end)
      end
      seed(function()
        -- Never remove a lock: it may belong to a live Git process.
        git(self, { "add", "-A" }, { env = env }, function(err)
          if err then
            done("snapshot: git add failed: " .. err)
            return
          end
          git(self, { "write-tree" }, { env = env }, function(err, tree)
            if err then
              done("snapshot: write-tree failed: " .. err)
              return
            end
            tree = vim.trim(tree)
            if cache.snap and cache.snap.tree == tree and cache.snap.head_commit == head then
              done(nil, cache.snap.value)
              return
            end
            local cmd = { "commit-tree", tree, "-m", "mrcritic worktree snapshot" }
            if head then
              vim.list_extend(cmd, { "-p", head })
            end
            local snap_env = vim.tbl_extend("force", { GIT_INDEX_FILE = idx }, SNAPSHOT_ENV)
            git(self, cmd, { env = snap_env, stdin = "" }, function(err, commit)
              if err then
                done("snapshot: commit-tree failed: " .. err)
                return
              end
              local value = { base = head or EMPTY_TREE, head = vim.trim(commit), head_commit = head }
              cache.snap = { tree = tree, head_commit = head, value = value }
              done(nil, value)
            end)
          end)
        end)
      end)
    end)
  end, cb)
end

local BASE_REFS = { "origin/HEAD", "origin/main", "origin/master", "main", "master" }

-- merge-base(base branch, HEAD) .. HEAD — what the MR will look like.
---@param cb fun(err: string|nil, ep?: { base: string, head: string, branch: string, base_ref: string })
function M.branch(self, cb)
  job.single_flight(self, "branch_ep", function(done)
    rev_parse(self, "HEAD", function(_, head)
      if not head then
        done("no commits yet — nothing to diff against")
        return
      end
      local function probe(i)
        if i > #BASE_REFS then
          done("no base branch found (looked for " .. table.concat(BASE_REFS, ", ") .. ")")
          return
        end
        rev_parse(self, BASE_REFS[i], function(_, sha)
          if not sha then
            probe(i + 1)
            return
          end
          git(self, { "merge-base", BASE_REFS[i], "HEAD" }, nil, function(err, mb)
            if err or vim.trim(mb) == "" then
              probe(i + 1)
              return
            end
            git(self, { "rev-parse", "--abbrev-ref", "HEAD" }, nil, function(_, branch)
              done(nil, {
                base = vim.trim(mb),
                head = head,
                branch = vim.trim(branch or "") ~= "" and vim.trim(branch) or "HEAD",
                base_ref = BASE_REFS[i],
              })
            end)
          end)
        end)
      end
      probe(1)
    end)
  end, cb)
end

return M
