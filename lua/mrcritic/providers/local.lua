-- Local provider: review uncommitted worktree changes or the branch diff with the same
-- mechanics as a hosted review, without pushing anything anywhere.
--
-- Target model (the "PR number" is synthetic and stable per repository):
--   1 = worktree — HEAD vs a snapshot of the working tree (including untracked files);
--        this is the primary mode: reviewing what an LLM agent is writing right now
--   2 = branch   — merge-base(base branch, HEAD) vs HEAD, i.e. what the MR will look like
--
-- How the GitHub concepts map locally:
--   head sha     — a deterministic commit created with `git commit-tree` over a shadow index
--                  (fixed author/committer/date), so its hash is a pure function of
--                  (worktree content, HEAD). Any change anywhere moves the "head".
--   threads      — synthesized from past review rounds stored in <data_dir>/rounds/
--   resolve      — a toggle inside that same store (your verification checklist)
--   submit       — instead of POSTing, the review is rendered as feedback for the code author
--                  (an LLM agent): copied to the clipboard and written to <data_dir>/exports/.
--                  Open items from previous rounds are carried over, so every export is
--                  self-contained and `resolved` means "this question is closed for good".
local job = require("mrcritic.job")
local util = require("mrcritic.util")
local config = require("mrcritic.config")
local diffmod = require("mrcritic.diff")

local M = { name = "local", label = "local" }

local P = { name = "local", label = "local" }
P.__index = P

M.TARGET = { worktree = 1, branch = 2 }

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

function M.parse_ref(s)
  local n = vim.trim(s or ""):match("^#?(%d+)$")
  if n then
    return { number = tonumber(n) }
  end
  return nil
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
  -- identity is per-clone on purpose: a local review is tied to this working directory,
  -- and the "local:" prefix can never collide with a real hosted PR number in the state files
  local repo = "local:" .. base .. "-" .. util.hash(root):sub(1, 8)
  vim.fn.mkdir(config.get().data_dir .. "/cache", "p")
  return setmetatable({ name = "local", label = "local", repo = repo, root = root, cwd = root }, P)
end

---------------------------------------------------------------------------
-- git plumbing
---------------------------------------------------------------------------

local function git(self, args, opts, cb)
  opts = opts or {}
  opts.cwd = self.root
  return job.run(vim.list_extend({ "git" }, args), opts, cb)
end

-- Run `fn(done)` at most once at a time per key; concurrent callers coalesce onto the
-- in-flight run. Our callbacks are always (err, value).
local function single_flight(self, key, fn, cb)
  self._sf = self._sf or {}
  local entry = self._sf[key]
  if entry then
    entry.waiters[#entry.waiters + 1] = cb
    return
  end
  entry = { waiters = { cb } }
  self._sf[key] = entry
  fn(function(err, value)
    self._sf[key] = nil
    for _, w in ipairs(entry.waiters) do
      w(err, value)
    end
  end)
end

local function rev_parse(self, ref, cb)
  git(self, { "rev-parse", "--verify", "--quiet", ref }, nil, function(err, out)
    if err then
      cb(nil, nil) -- missing ref is normal control flow here, not an error
      return
    end
    cb(nil, vim.trim(out))
  end)
end

-- Snapshot the whole worktree (tracked modifications + untracked files, minus gitignored ones)
-- as a deterministic commit whose parent is HEAD. Uses a persistent shadow index so unchanged
-- files are not rehashed on every poll. Nothing in the user's index or worktree is touched;
-- the only side effect is a few small dangling git objects, eventually collected by gc.
---@param cb fun(err: string|nil, snap?: { base: string, head: string, head_commit: string|nil })
function P:snapshot_worktree(cb)
  single_flight(self, "snapshot", function(done)
    local idx = config.get().data_dir .. "/cache/shadow-" .. util.hash(self.root) .. ".index"
    local env = { GIT_INDEX_FILE = idx }
    rev_parse(self, "HEAD", function(_, head)
      local function seed(fn)
        if self._seeded_head == head then
          fn()
          return
        end
        git(self, { "read-tree", head or "--empty" }, { env = env }, function(err)
          if err then
            done("snapshot: read-tree failed: " .. err)
            return
          end
          self._seeded_head = head
          fn()
        end)
      end
      seed(function()
        -- a crash mid-add leaves <index>.lock behind and every subsequent add fails;
        -- remove the stale lock and retry once
        local function add(retried, fn)
          git(self, { "add", "-A" }, { env = env }, function(err)
            if err and not retried and err:find("lock", 1, true) then
              os.remove(idx .. ".lock")
              add(true, fn)
              return
            end
            fn(err)
          end)
        end
        add(false, function(err)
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
            if self._snap and self._snap.tree == tree and self._snap.head_commit == head then
              done(nil, self._snap.value)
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
              self._snap = { tree = tree, head_commit = head, value = value }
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
function P:branch_endpoints(cb)
  single_flight(self, "branch_ep", function(done)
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

---@param cb fun(err: string|nil, ep?: table)
function P:endpoints(number, cb)
  if number == M.TARGET.worktree then
    self:snapshot_worktree(function(err, snap)
      if err then
        cb(err)
        return
      end
      cb(nil, {
        base = snap.base,
        head = snap.head,
        head_label = "worktree",
        base_label = snap.head_commit and ("HEAD · " .. snap.head_commit:sub(1, 7)) or "empty tree",
        title = "Uncommitted changes (worktree, incl. untracked)",
      })
    end)
    return
  end
  if number == M.TARGET.branch then
    self:branch_endpoints(function(err, ep)
      if err then
        cb(err)
        return
      end
      cb(nil, {
        base = ep.base,
        head = ep.head,
        head_label = ep.branch,
        base_label = ep.base_ref,
        title = string.format("%s → %s (what the MR will be)", ep.branch, ep.base_ref),
      })
    end)
    return
  end
  cb("unknown local review target #" .. tostring(number))
end

-- Which target to open for `:MRCritic local` with no arguments:
-- a dirty worktree means in-progress work (mode 1), a clean one means the branch itself (mode 2).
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

---------------------------------------------------------------------------
-- diff parsing
---------------------------------------------------------------------------

-- core.quotePath wraps unusual paths in double quotes with octal escapes
local function unquote(p)
  if p:sub(1, 1) == '"' and p:sub(-1) == '"' and #p >= 2 then
    p = p:sub(2, -2)
    p = p:gsub("\\(%d%d%d)", function(o)
      return string.char(tonumber(o, 8))
    end)
    p = p:gsub("\\(.)", "%1")
  end
  return p
end

-- paths containing spaces are followed by a disambiguating tab in ---/+++ lines;
-- quoted paths carry the tab after the closing quote, so strip it before unquoting
local function clean_path(p)
  if p:sub(-1) == "\t" then
    p = p:sub(1, -2)
  end
  return unquote(p)
end

local function strip_prefix(p, prefix)
  if p == "/dev/null" then
    return nil
  end
  p = clean_path(p) -- unquote first: in quoted paths the a//b/ prefix is inside the quotes
  if vim.startswith(p, prefix) then
    p = p:sub(#prefix + 1)
  end
  return p
end

-- Parse `git diff` output into the same shape the GitHub API returns for PR files.
-- Pure function, unit-tested.
---@return table[] { path, old_path?, status, additions, deletions, patch? }
function M._parse_diff(text)
  local files = {}
  local cur, in_hunks
  local function finish()
    if not cur then
      return
    end
    local path = cur.rename_to or cur.new or cur.old
    local old_path = cur.rename_from or cur.old
    if not cur.status then
      cur.status = "modified"
    end
    if cur.status == "renamed" and not path then
      path = cur.rename_to
    end
    files[#files + 1] = {
      path = path,
      old_path = old_path ~= path and old_path or nil,
      status = cur.status,
      additions = cur.adds,
      deletions = cur.dels,
      patch = #cur.patch > 0 and table.concat(cur.patch, "\n") or nil,
    }
    cur = nil
  end
  for _, line in ipairs(vim.split(text or "", "\n", { plain = true })) do
    if line:match("^diff %-%-git ") then
      finish()
      cur = { patch = {}, adds = 0, dels = 0 }
      in_hunks = false
    elseif cur then
      if not in_hunks then
        if line:match("^@@") then
          in_hunks = true
          cur.patch[#cur.patch + 1] = line
        elseif line:match("^new file mode") then
          cur.status = "added"
        elseif line:match("^deleted file mode") then
          cur.status = "removed"
        elseif line:match("^rename from ") then
          cur.rename_from = clean_path(line:sub(13))
          cur.status = "renamed"
        elseif line:match("^rename to ") then
          cur.rename_to = clean_path(line:sub(11))
          cur.status = "renamed"
        elseif line:match("^%-%-%- ") then
          cur.old = strip_prefix(line:sub(5), "a/")
        elseif line:match("^%+%+%+ ") then
          cur.new = strip_prefix(line:sub(5), "b/")
        end
      else
        cur.patch[#cur.patch + 1] = line
        local c = line:sub(1, 1)
        if c == "+" then
          cur.adds = cur.adds + 1
        elseif c == "-" then
          cur.dels = cur.dels + 1
        end
      end
    end
  end
  finish()
  -- a trailing "\ No newline at end of file" belongs to the previous line; empty trailing
  -- artifacts of the final newline are dropped like the API does
  for _, f in ipairs(files) do
    if f.patch then
      f.patch = f.patch:gsub("\n$", "")
    end
  end
  return files
end

---------------------------------------------------------------------------
-- review rounds (the local equivalent of hosted threads)
---------------------------------------------------------------------------

local function rounds_file(self, number)
  return config.get().data_dir .. "/rounds/" .. util.safe_name(self.repo) .. "__" .. tostring(number) .. ".json"
end

local function load_rounds(self, number)
  local data = util.read_json(rounds_file(self, number))
  return type(data) == "table" and type(data.rounds) == "table" and data.rounds or {}
end

local function save_rounds(self, number, rounds)
  util.write_json(rounds_file(self, number), { rounds = rounds })
end

-- Side-aware line contents of a file's hunks: line number -> text.
local function hunk_lines(file, side)
  local out = {}
  for _, h in ipairs(diffmod.parse_patch(file.patch)) do
    for _, l in ipairs(h.lines) do
      if side == "RIGHT" and l.new then
        out[l.new] = l.text
      elseif side == "LEFT" and l.old and l.kind ~= "+" then
        out[l.old] = l.text
      end
    end
  end
  return out
end

-- Where does a round comment live in the current diff? Fast path: same line, same content.
-- Otherwise a unique exact-content match elsewhere in the file's hunks (the agent often edits
-- lines above, shifting everything down). Multiple/no matches mean we don't know: outdated.
-- Pure helper, unit-tested. `file` is a files() entry; returns the new line or nil.
function M._reanchor(comment, file)
  if not file or not file.patch then
    return nil
  end
  local lines = hunk_lines(file, comment.side or "RIGHT")
  local cur = lines[comment.line]
  if cur ~= nil and (not comment.line_text or cur == comment.line_text) then
    return comment.line
  end
  if not comment.line_text or comment.line_text == "" then
    return nil
  end
  local found
  for n, text in pairs(lines) do
    if text == comment.line_text then
      if found then
        return nil -- ambiguous: the same content appears in the hunks more than once
      end
      found = n
    end
  end
  return found
end

local function iso(ts)
  return os.date("!%Y-%m-%dT%H:%M:%SZ", ts or os.time())
end

---------------------------------------------------------------------------
-- provider interface
---------------------------------------------------------------------------

function P:list(_, cb)
  local entries = {
    {
      number = M.TARGET.worktree,
      title = "Uncommitted changes (worktree, incl. untracked)",
      author = "you",
      draft = false,
      head = "worktree",
      base = "HEAD",
      requested = {},
      updated_at = iso(),
      url = self.root,
    },
  }
  self:branch_endpoints(function(err, ep)
    if not err and ep and ep.base ~= ep.head then
      entries[#entries + 1] = {
        number = M.TARGET.branch,
        title = string.format("%s → %s (what the MR will be)", ep.branch, ep.base_ref),
        author = "you",
        draft = false,
        head = ep.branch,
        base = ep.base_ref,
        requested = {},
        updated_at = iso(),
        url = self.root,
      }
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
    local body
    if number == M.TARGET.worktree then
      body = table.concat({
        "Review of the uncommitted working tree — everything `git add -A` would capture,",
        "including untracked files, excluding gitignored ones.",
        "",
        "- BASE: `" .. ep.base_label .. "`",
        "- HEAD: a snapshot of the current working tree",
        "",
        "Submitting copies the review feedback to the clipboard — paste it back to your coding agent.",
        "Open items from previous rounds are carried over into every new export until you resolve them (`gr`).",
      }, "\n")
    else
      body = table.concat({
        "Review of the branch diff — what the merge request will look like.",
        "",
        "- BASE: merge-base of `" .. ep.base_label .. "`",
        "- HEAD: `" .. ep.head_label .. "`",
        "",
        "Submitting copies the review feedback to the clipboard.",
      }, "\n")
    end
    cb(nil, {
      number = number,
      title = ep.title,
      body = body,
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

-- The diff endpoints are exact by construction; the "merge base" is the base itself.
function P:merge_base(base_sha, _, cb)
  cb(nil, base_sha)
end

function P:files(number, cb)
  self:endpoints(number, function(err, ep)
    if err then
      cb(err)
      return
    end
    git(self, { "diff", "--find-renames", "--unified=3", "--no-color", ep.base, ep.head }, nil, function(derr, out)
      if derr then
        cb("git diff failed: " .. derr)
        return
      end
      cb(nil, M._parse_diff(out))
    end)
  end)
end

function P:file_content(sha, path, cb)
  git(self, { "cat-file", "blob", sha .. ":" .. path }, nil, function(err, out)
    if err then
      cb("cannot read " .. path .. " at " .. sha:sub(1, 8))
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

-- Threads are synthesized from past review rounds. Unresolved comments are re-anchored
-- against the current diff (positions are persisted back), so they survive the agent
-- shifting lines around; ones we can no longer locate become outdated.
function P:threads(number, cb)
  local rounds = load_rounds(self, number)
  if #rounds == 0 then
    cb(nil, {})
    return
  end
  self:files(number, function(err, files)
    if err then
      cb(err)
      return
    end
    local by_path = {}
    for _, f in ipairs(files or {}) do
      by_path[f.path] = f
    end
    local moved = false
    local out = {}
    for _, round in ipairs(rounds) do
      for _, c in ipairs(round.comments or {}) do
        local pos = M._reanchor(c, by_path[c.path])
        if pos and pos ~= c.line then
          c.line = pos
          moved = true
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
    if moved then
      save_rounds(self, number, rounds)
    end
    table.sort(out, function(a, b)
      return (a.created_at .. a.id) < (b.created_at .. b.id)
    end)
    cb(nil, out)
  end)
end

function P:set_thread_resolved(thread_id, resolved, cb)
  -- scan both targets: the thread id is unique, but we don't know which file holds it
  for _, number in ipairs({ M.TARGET.worktree, M.TARGET.branch }) do
    local rounds = load_rounds(self, number)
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
      save_rounds(self, number, rounds)
      cb(nil, resolved)
      return
    end
  end
  cb("thread not found in local rounds")
end

function P:reply(_, _, _, cb)
  cb("replies are not supported in local reviews — the conversation continues through new rounds of feedback")
end

---------------------------------------------------------------------------
-- submit = render feedback for the author (an LLM agent), copy to clipboard, store the round
---------------------------------------------------------------------------

-- Context lines around the commented line, read from the reviewed snapshot.
local function capture_context(self, commit, base, comments, cb)
  local cache = {}
  local function content_at(sha, path, done)
    local key = sha .. ":" .. path
    if cache[key] ~= nil then
      done(cache[key])
      return
    end
    self:file_content(sha, path, function(err, out)
      cache[key] = not err and out or false
      done(cache[key])
    end)
  end
  job.map_limit(comments, 3, function(c, done)
    local sha = c.side == "LEFT" and base or commit
    content_at(sha, c.path, function(content)
      if not content then
        done(c)
        return
      end
      local lines = util.split_lines(content)
      c.line_text = lines[c.line]
      local first = math.max(1, c.line - 2)
      local last = math.min(#lines, c.line + 2)
      local ctx = {}
      for i = first, last do
        ctx[#ctx + 1] = string.format("%4d%s %s", i, i == c.line and "→" or " ", lines[i])
      end
      c.context = table.concat(ctx, "\n")
      done(c)
    end)
  end, function()
    cb(comments)
  end)
end

-- Pure renderer, unit-tested.
---@param opts { round: integer, event: string, target: string, summary?: string,
---              carry: table[], fresh: table[] }
function M._render_export(opts)
  local lines = {
    string.format("# Review feedback · round %d · %s", opts.round, opts.target),
    "",
    string.format(
      "Verdict: **%s**. Line numbers refer to the current working tree (or the base version where marked [removed]). Address every item below, then reply with a short summary of what you changed.",
      opts.event
    ),
    "",
  }
  local n = 0
  local function emit(items)
    for _, c in ipairs(items) do
      n = n + 1
      local range = c.start_line and c.start_line < c.line and string.format("%d-%d", c.start_line, c.line)
        or tostring(c.line)
      local header = string.format(
        "### %d. `%s:%s`%s%s%s",
        n,
        c.path,
        range,
        c.side == "LEFT" and " [removed line]" or "",
        c._note or "",
        c._outdated and " (line approximate — the code around it changed)" or ""
      )
      lines[#lines + 1] = header
      if c.context and c.context ~= "" then
        lines[#lines + 1] = "```"
        vim.list_extend(lines, util.split_lines(c.context))
        lines[#lines + 1] = "```"
      end
      vim.list_extend(lines, util.split_lines(c.body or ""))
      lines[#lines + 1] = ""
    end
  end
  if #opts.carry > 0 then
    lines[#lines + 1] = string.format("## Carried over — still open from previous rounds (%d)", #opts.carry)
    lines[#lines + 1] = ""
    for _, c in ipairs(opts.carry) do
      c._note = string.format(" (round %s)", c.round or "?")
    end
    emit(opts.carry)
  end
  if #opts.fresh > 0 then
    lines[#lines + 1] = string.format("## New comments (%d)", #opts.fresh)
    lines[#lines + 1] = ""
    emit(opts.fresh)
  end
  if opts.summary and vim.trim(opts.summary) ~= "" then
    lines[#lines + 1] = "## Summary"
    lines[#lines + 1] = ""
    vim.list_extend(lines, util.split_lines(opts.summary))
    lines[#lines + 1] = ""
  end
  return table.concat(lines, "\n")
end

---@param review { commit_id: string, event: string, body?: string, comments: table[] }
function P:submit_review(number, review, cb)
  local rounds = load_rounds(self, number)
  self:endpoints(number, function(eerr, ep)
    if eerr then
      cb(eerr)
      return
    end
    self:viewer(function(_, me)
      local comments = vim.deepcopy(review.comments or {})
      -- open items from previous rounds; they get fresh line context too,
      -- since the export must be self-contained
      local carry = {}
      for _, round in ipairs(rounds) do
        for _, c in ipairs(round.comments or {}) do
          if not c.resolved then
            carry[#carry + 1] = vim.tbl_extend("force", vim.deepcopy(c), { round = round.n })
          end
        end
      end
      -- re-anchor the carry-over against the current diff one more time: positions in the store
      -- are only as fresh as the last threads reload, and pointing the agent at wrong lines
      -- is the worst thing an export can do
      self:files(number, function(ferr, files)
        if not ferr and type(files) == "table" then
          local by_path = {}
          for _, f in ipairs(files) do
            by_path[f.path] = f
          end
          for _, c in ipairs(carry) do
            local pos = M._reanchor(c, by_path[c.path])
            if pos then
              c.line = pos
            else
              c._outdated = true
            end
          end
        end
        local all = vim.list_extend(vim.deepcopy(carry), comments)
        capture_context(self, review.commit_id, ep.base, all, function()
          local carry_ctx = vim.list_slice(all, 1, #carry)
          local enriched = vim.list_slice(all, #carry + 1)
          local text = M._render_export({
            round = #rounds + 1,
            event = review.event or "COMMENT",
            target = ep.title,
            summary = review.body,
            carry = carry_ctx,
            fresh = enriched,
          })

          local dir = config.get().data_dir .. "/exports"
          local file = string.format("%s/%s__%d-round%d.md", dir, util.safe_name(self.repo), number, #rounds + 1)
          local written = pcall(util.write_file, file, text)
          local clipped = pcall(vim.fn.setreg, "+", text)
          pcall(vim.fn.setreg, "*", text)

          local round = {
            n = #rounds + 1,
            submitted_at = os.time(),
            tree = review.commit_id,
            event = review.event or "COMMENT",
            summary = review.body or "",
            comments = {},
          }
          for _, c in ipairs(enriched) do
            round.comments[#round.comments + 1] = {
              id = c.id or util.uid(),
              path = c.path,
              line = c.line,
              start_line = c.start_line,
              side = c.side,
              body = c.body,
              line_text = c.line_text,
              context = c.context,
              author = me or "you",
              created_at = round.submitted_at,
              resolved = false,
            }
          end
          rounds[#rounds + 1] = round
          save_rounds(self, number, rounds)

          local where = clipped and "copied to the clipboard — paste it to your agent"
            or (written and ("written to " .. file .. " (clipboard unavailable)"))
            or "export failed"
          util.notify("Review feedback round " .. round.n .. ": " .. where)
          cb(nil)
        end)
      end)
    end)
  end)
end

return M
