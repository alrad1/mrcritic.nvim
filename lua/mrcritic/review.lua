-- Review session: loading an MR, pending comments, reviewed files, submitting.
local util = require("mrcritic.util")
local job = require("mrcritic.job")
local diff = require("mrcritic.diff")
local state = require("mrcritic.state")
local ui = require("mrcritic.ui")
local providers = require("mrcritic.providers")
local TARGET = require("mrcritic.providers.local.targets").TARGET

local M = {}

---@class mrcritic.Session
---@field provider table
---@field repo string
---@field number integer
---@field pr table
---@field root string
---@field head_sha string
---@field base_sha string
---@field files table[]
---@field by_path table<string, table>
---@field threads table[]
---@field pending table[]
---@field reviewed table<string, boolean>
---@field dismissed table<string, boolean>
---@field findings table[]
---@field summary string|nil
---@field content table<string, string>
---@field tab integer|nil
---@field view table|nil
---@field upstream { head_sha: string|nil, state: string|nil }|nil  -- diverged upstream state, once detected
---@field checking_updates boolean|nil
---@field threads_sig string|nil  -- newest updated_at across loaded threads (comment-activity baseline)

---@type mrcritic.Session|nil
M.session = nil

local function prepare_files(files)
  local by_path = {}
  for i, f in ipairs(files) do
    f.index = i
    f.hunks = diff.parse_patch(f.patch)
    f.commentable = diff.commentable(f.hunks)
    by_path[f.path] = f
  end
  return by_path
end

local function label(s)
  -- local reviews have no meaningful number; the target (worktree / branch) says more
  if s and providers.is_local(s.provider) and s.pr and s.pr.head then
    return "local · " .. s.pr.head
  end
  return (s and s.provider.label or "MR") .. " #" .. (s and s.number or "?")
end
M.label = label

---------------------------------------------------------------------------
-- Upstream freshness: background + on-demand checks for new commits / state changes.
-- The check is one lightweight API call; it stays silent while nothing changes and reports
-- each new upstream state exactly once. The `s.upstream` marker feeds winbars, the statusline
-- and picker titles until the review is reloaded with :MRCritic refresh.
---------------------------------------------------------------------------

local MIN_INTERVAL = 30 -- seconds; shorter configured intervals are clamped to this

local update_timer = nil

local function str(x)
  return type(x) == "string" and x or ""
end

-- Newest updated_at across the loaded threads. The comment-activity probe compares its timestamp
-- against this signature: anything newer means a comment was added or edited upstream.
local function threads_sig(threads)
  local sig = ""
  for _, t in ipairs(threads or {}) do
    local ts = str(t.updated_at) ~= "" and str(t.updated_at) or str(t.created_at)
    if ts > sig then
      sig = ts
    end
  end
  return sig
end

local function stop_update_timer()
  if update_timer then
    update_timer:stop()
    update_timer:close()
    update_timer = nil
  end
end

local function start_update_timer()
  stop_update_timer()
  local interval = require("mrcritic.config").get().update_check_interval or 0
  if interval <= 0 then
    return
  end
  interval = math.max(interval, MIN_INTERVAL)
  update_timer = vim.uv.new_timer()
  if not update_timer then
    return
  end
  update_timer:start(
    interval * 1000,
    interval * 1000,
    vim.schedule_wrap(function()
      M.check_updates()
    end)
  )
end

-- Head/state part of the freshness check. Returns true when an auto-refresh was triggered
-- (it reloads threads as well, so the comment-activity probe would be redundant work).
function M.handle_pr_update(s, pr)
  local head_moved = pr.head_sha ~= nil and pr.head_sha ~= s.head_sha
  local state_changed = pr.state ~= nil and s.pr.state ~= nil and pr.state ~= s.pr.state
  if not head_moved and not state_changed then
    return false
  end
  if s.upstream and s.upstream.head_sha == pr.head_sha and s.upstream.state == pr.state then
    return false -- exactly this upstream state was already reported
  end
  s.upstream = { head_sha = pr.head_sha, state = pr.state }
  if head_moved and pr.state == "OPEN" and require("mrcritic.config").get().auto_refresh then
    local what = providers.is_local(s.provider) and "changed — reloading…"
      or "has new commits upstream — reloading…"
    util.notify(label(s) .. " " .. what)
    M.refresh({ auto = true, pr = pr })
    return true
  end
  local how = "reload with :MRCritic refresh"
  local key = require("mrcritic.config").get().keymaps.refresh
  if key then
    how = "press " .. key .. " in the review to reload"
  end
  local msg
  if state_changed and pr.state ~= "OPEN" then
    msg = string.format("%s was %s upstream", label(s), pr.state:lower())
  elseif state_changed then
    msg = string.format("%s was reopened upstream — %s", label(s), how)
  else
    -- local reviews watch the working tree / the local branch, not a remote
    if providers.is_local(s.provider) then
      local what = s.number == TARGET.worktree and "the working tree changed" or "the branch moved"
      msg = string.format("%s: %s — %s", label(s), what, how)
    else
      msg = string.format("%s has new commits upstream — %s", label(s), how)
    end
  end
  util.warn(msg)
  pcall(function()
    require("mrcritic.view").update_winbar()
  end)
  return false
end

-- Every call hits the API (overlap-guarded): the timer self-limits by its interval and manual
-- triggers (`<leader>mr`, reopening the same MR) are deliberate user gestures.
-- Besides head/state, a lightweight probe watches comment activity: a new or edited comment
-- upstream resyncs the threads in place and is reported once.
function M.check_updates()
  local s = M.session
  if not s or s.checking_updates then
    return
  end
  s.checking_updates = true
  local tasks = {
    pr = function(done)
      s.provider:get(s.number, done)
    end,
  }
  if type(s.provider.thread_activity) == "function" then
    tasks.activity = function(done)
      s.provider:thread_activity(s.number, done)
    end
  end
  job.parallel(tasks, function(res)
    if M.session ~= s then
      return
    end
    s.checking_updates = false
    if not res.pr.err and type(res.pr.value) == "table" then
      if M.handle_pr_update(s, res.pr.value) then
        return -- auto-refresh in flight: it re-fetches threads anyway
      end
    end
    -- a failed check is not worth noise (offline, rate limit, …)
    local act = res.activity and not res.activity.err and res.activity.value or nil
    if type(act) == "table" and str(act.updated_at) > (s.threads_sig or "") then
      M.sync_comments(s)
    end
  end)
end

-- Threads-only resync after the probe reported comment activity. Threads are reloaded in place
-- (drafts, reviewed marks and the diff itself are untouched) and the change is reported once;
-- the viewer's own comments don't count as news — posting from the plugin refreshes threads anyway.
function M.sync_comments(s)
  if s.reloading_threads then
    return
  end
  s.reloading_threads = true
  local before = {}
  for _, t in ipairs(s.threads) do
    if t.id ~= nil then
      before[t.id] = str(t.updated_at)
    end
  end
  local function reload(me)
    s.provider:threads(s.number, function(err, threads)
      if M.session ~= s then
        return
      end
      s.reloading_threads = false
      if err or type(threads) ~= "table" then
        return -- silent: the probe retries on the next tick
      end
      s.threads = threads
      s.threads_sig = threads_sig(threads)
      require("mrcritic.view").refresh()
      local new, edited, authors = 0, 0, {}
      for _, t in ipairs(threads) do
        local mine = me ~= nil and t.author == me
        if t.id ~= nil and before[t.id] == nil then
          if not mine then
            new = new + 1
            authors[t.author] = true
          end
        elseif t.id ~= nil and before[t.id] ~= str(t.updated_at) then
          if not mine then
            edited = edited + 1
          end
        end
      end
      if new == 0 and edited == 0 then
        return
      end
      local parts = {}
      if new > 0 then
        parts[#parts + 1] = string.format("%d new comment%s", new, new > 1 and "s" or "")
      end
      if edited > 0 then
        parts[#parts + 1] = edited == 1 and "a comment was edited" or string.format("%d comments were edited", edited)
      end
      local who = vim.tbl_keys(authors)
      local suffix = #who == 1 and (" · @" .. tostring(who[1])) or ""
      util.notify(string.format("💬 %s: %s%s", label(s), table.concat(parts, ", "), suffix))
    end, s.pr)
  end
  if type(s.provider.viewer) == "function" then
    s.provider:viewer(function(_, me)
      if M.session == s then
        reload(me)
      end
    end)
  else
    reload(nil)
  end
end

-- Short persistent note about upstream divergence for winbars, picker titles and the statusline
-- ("" while the review is up to date).
function M.upstream_note()
  local s = M.session
  local up = s and s.upstream
  if not up then
    return ""
  end
  if up.state == "MERGED" or up.state == "CLOSED" then
    return (up.state == "MERGED" and "✔" or "✗") .. " " .. up.state:lower() .. " upstream"
  end
  if up.head_sha ~= s.head_sha then
    if providers.is_local(s.provider) then
      return s.number == TARGET.worktree and "↑ worktree changed" or "↑ branch moved"
    end
    return "↑ new commits upstream"
  end
  return ""
end

function M.open(arg)
  local cwd = vim.fn.getcwd()
  local root = util.git_root(cwd) or cwd
  local ref = type(arg) == "table" and arg or providers.parse_ref(root, tostring(arg))
  if not ref then
    util.error("Cannot parse MR reference: " .. tostring(arg))
    return
  end
  local cur = M.session
  -- the provider must match too: a hosted PR and a local review target can share a number
  if
    cur
    and cur.number == ref.number
    and (not ref.repo or ref.repo == cur.repo)
    and (not ref.provider or not cur.provider.name or ref.provider == cur.provider.name)
  then
    M.check_updates()
    require("mrcritic.picker").files()
    return
  end

  providers.resolve(root, ref, function(err, prov)
    if err then
      util.error(err)
      return
    end
    util.notify(string.format("Loading %s #%d (%s)…", prov.label or "MR", ref.number, prov.repo))
    prov:get(ref.number, function(perr, pr)
      if perr then
        util.error("Failed to load: " .. perr)
        return
      end
      job.parallel({
        files = function(done)
          prov:files(pr.number, done, pr)
        end,
        threads = function(done)
          prov:threads(pr.number, done, pr)
        end,
        merge_base = function(done)
          prov:merge_base(pr.base_sha, pr.head_sha, done)
        end,
      }, function(res)
        if res.files.err then
          util.error("Failed to load files: " .. res.files.err)
          return
        end
        if res.threads.err then
          util.warn("Failed to load threads: " .. res.threads.err)
        end
        if res.merge_base.err then
          util.warn("Merge base unknown, using base branch tip (diff may contain unrelated changes)")
        end
        if M.session then
          M.close({ silent = true })
        end
        local saved = state.load(prov.repo, pr.number)
        local files = res.files.value or {}
        local s = {
          provider = prov,
          repo = prov.repo,
          number = pr.number,
          pr = pr,
          root = root,
          head_sha = pr.head_sha,
          base_sha = res.merge_base.value or pr.base_sha,
          files = files,
          by_path = prepare_files(files),
          threads = res.threads.value or {},
          pending = saved.pending or {},
          reviewed = saved.reviewed or {},
          dismissed = saved.dismissed or {},
          findings = {},
          content = {},
        }
        s.threads_sig = threads_sig(s.threads)
        M.session = s
        start_update_timer()

        local stale = 0
        for _, p in ipairs(s.pending) do
          if p.head_sha and p.head_sha ~= s.head_sha then
            stale = stale + 1
          end
        end
        local msg = string.format(
          "%s: %d files, %d comments, %d pending · %s",
          label(s),
          #files,
          #s.threads,
          #s.pending,
          M.progress_text()
        )
        util.notify(msg)
        if stale > 0 then
          util.warn(string.format("%d pending comments were written for an older commit, check their lines", stale))
        end

        vim.api.nvim_exec_autocmds("User", { pattern = "MRCriticOpened", modeline = false })
        require("mrcritic.picker").files()
        require("mrcritic.ai").on_open(s)
      end)
    end)
  end)
end

function M.save()
  if M.session then
    state.save(M.session)
  end
end

function M.close(opts)
  opts = opts or {}
  local s = M.session
  if not s then
    return
  end
  stop_update_timer()
  M.save()
  require("mrcritic.ai").cancel({ silent = true, tasks = { "summary", "review" } })
  M.session = nil
  if s.tab and vim.api.nvim_tabpage_is_valid(s.tab) then
    if #vim.api.nvim_list_tabpages() > 1 then
      vim.cmd("tabclose " .. vim.api.nvim_tabpage_get_number(s.tab))
    else
      vim.api.nvim_set_current_tabpage(s.tab)
      vim.cmd("silent! diffoff!")
      vim.cmd("enew")
      vim.cmd("silent! only")
    end
  end
  if not opts.silent then
    util.notify(label(s) .. " closed")
  end
end

-- In-place reload at the current upstream head: files/threads/merge-base are re-fetched and the
-- session is updated without closing the tab. Drafts, reviewed marks and dismissed findings survive
-- (reviewed files whose patch changed flip to "changed" via their stored hash, drafts written for
-- older commits are reported as stale); the file being viewed is re-rendered at the new position.
-- opts.auto: background mode — never opens pickers and never recreates a closed review tab.
---@param opts? { auto?: boolean, pr?: table }  pr: a fresh provider:get result, skips the extra fetch
function M.refresh(opts)
  opts = opts or {}
  local s = M.session
  if not s then
    util.warn("No active review")
    return
  end
  if s.reloading then
    return
  end
  s.reloading = true
  if not opts.auto then
    util.notify("Reloading " .. label(s) .. "…")
  end
  local path = s.view and s.view.path
  local pos = path and require("mrcritic.view").file_pos(s) or nil

  local function apply(pr)
    job.parallel({
      files = function(done)
        s.provider:files(pr.number, done, pr)
      end,
      threads = function(done)
        s.provider:threads(pr.number, done, pr)
      end,
      merge_base = function(done)
        s.provider:merge_base(pr.base_sha, pr.head_sha, done)
      end,
    }, function(res)
      if M.session ~= s then
        return
      end
      s.reloading = false
      if res.files.err then
        util.error("Reload failed: " .. res.files.err)
        return
      end
      if res.threads.err then
        util.warn("Failed to reload threads: " .. res.threads.err)
      end
      s.pr = pr
      s.head_sha = pr.head_sha
      s.base_sha = res.merge_base.value or pr.base_sha
      s.files = res.files.value or {}
      s.by_path = prepare_files(s.files)
      if not res.threads.err then
        s.threads = res.threads.value or {}
        s.threads_sig = threads_sig(s.threads)
      end
      s.content = {}
      s.findings = {}
      s.summary = nil
      s.ai_rules_hash = nil
      s.upstream = nil
      M.save()

      local stale = 0
      for _, p in ipairs(s.pending) do
        if p.head_sha and p.head_sha ~= s.head_sha then
          stale = stale + 1
        end
      end

      -- in-flight agent runs hold results for the old head; the new runs replace them
      local ai = require("mrcritic.ai")
      ai.cancel({ silent = true, tasks = { "summary", "review" } })
      ai.on_open(s)

      local tab_ok = s.tab and vim.api.nvim_tabpage_is_valid(s.tab)
      local gone = path and not s.by_path[path]
      if gone then
        -- the viewed file left the diff: the stale buffers stay but lose their chrome
        s.view = nil
      end
      if path and not gone and (tab_ok or not opts.auto) then
        local show_opts = pos or {}
        show_opts.preserve_focus = opts.auto or nil
        require("mrcritic.view").show(path, show_opts)
      elseif not opts.auto then
        require("mrcritic.picker").files()
      end

      local msg = string.format("%s reloaded: %d files · %s", label(s), #s.files, M.progress_text())
      if gone then
        msg = msg .. string.format(" · %s is no longer in the diff", path)
      end
      util.notify(msg)
      if stale > 0 then
        util.warn(string.format("%d pending comments were written for an older commit, check their lines", stale))
      end
    end)
  end

  if opts.pr then
    apply(opts.pr)
    return
  end
  s.provider:get(s.number, function(gerr, pr)
    if M.session ~= s then
      return
    end
    if gerr then
      s.reloading = false
      util.error("Reload failed: " .. gerr)
      return
    end
    apply(pr)
  end)
end

function M.reload_threads(cb)
  local s = M.session
  if not s then
    return
  end
  s.provider:threads(s.number, function(err, threads)
    if err then
      util.warn("Failed to reload threads: " .. err)
      return
    end
    if M.session ~= s then
      return
    end
    s.threads = threads
    s.threads_sig = threads_sig(threads)
    require("mrcritic.view").refresh()
    if cb then
      cb()
    end
  end, s.pr)
end

---------------------------------------------------------------------------
-- Queries
---------------------------------------------------------------------------

function M.thread_roots(path, side)
  local s = M.session
  local out = {}
  if not s then
    return out
  end
  for _, t in ipairs(s.threads) do
    if not t.in_reply_to and (not path or t.path == path) and (not side or t.side == side) then
      out[#out + 1] = t
    end
  end
  return out
end

function M.thread_chain(root)
  local chain = { root }
  for _, t in ipairs(M.session and M.session.threads or {}) do
    if t.in_reply_to == root.id then
      chain[#chain + 1] = t
    end
  end
  table.sort(chain, function(a, b)
    return (a.created_at or "") < (b.created_at or "")
  end)
  return chain
end

function M.active_findings(path)
  local s = M.session
  local out = {}
  if not s then
    return out
  end
  for _, f in ipairs(s.findings) do
    if not s.dismissed[f.id] and not f.accepted and (not path or f.path == path) then
      out[#out + 1] = f
    end
  end
  return out
end

function M.pending_for(path, side)
  local out = {}
  for _, p in ipairs(M.session and M.session.pending or {}) do
    if not p.general and p.path == path and (not side or p.side == side) then
      out[#out + 1] = p
    end
  end
  return out
end

-- Everything attached to a line: thread roots, pending comments and AI findings.
function M.items_at(path, side, line)
  local res = { threads = {}, pending = {}, findings = {} }
  for _, t in ipairs(M.thread_roots(path, side)) do
    if not t.outdated and t.line == line then
      res.threads[#res.threads + 1] = t
    end
  end
  for _, p in ipairs(M.pending_for(path, side)) do
    if p.line == line or (p.start_line and line >= p.start_line and line <= p.line) then
      res.pending[#res.pending + 1] = p
    end
  end
  for _, f in ipairs(M.active_findings(path)) do
    if
      not f.general
      and f.side == side
      and (f.line == line or (f.start_line and line >= f.start_line and line <= f.line))
    then
      res.findings[#res.findings + 1] = f
    end
  end
  return res
end

function M.counts(path)
  local threads = 0
  for _, t in ipairs(M.thread_roots(path)) do
    if not t.outdated then
      threads = threads + 1
    end
  end
  return {
    threads = threads,
    pending = #M.pending_for(path),
    findings = #M.active_findings(path),
  }
end

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

function M.add_pending(item)
  local s = M.session
  if not s then
    return
  end
  item.id = item.id or util.uid()
  item.head_sha = s.head_sha
  item.created_at = os.time()
  s.pending[#s.pending + 1] = item
  M.save()
  require("mrcritic.view").refresh()
  util.notify(string.format("Pending comment saved (%d pending)", #s.pending))
end

function M.remove_pending(id)
  local s = M.session
  if not s then
    return
  end
  for i, p in ipairs(s.pending) do
    if p.id == id then
      table.remove(s.pending, i)
      M.save()
      require("mrcritic.view").refresh()
      return true
    end
  end
  return false
end

---------------------------------------------------------------------------
-- Reviewed files
-- s.reviewed[path] stores a hash of the file's patch at the moment it was marked, so a file that
-- receives new changes after you reviewed it is reported as "changed" instead of silently staying reviewed.
---------------------------------------------------------------------------

local function file_hash(f)
  return util.hash((f.old_path or "") .. "\0" .. (f.status or "") .. "\0" .. (f.patch or ""))
end

---@return "reviewed"|"changed"|nil
function M.review_state(path)
  local s = M.session
  local mark = s and s.reviewed[path]
  if not mark then
    return nil
  end
  local f = s.by_path[path]
  if not f then
    return nil
  end
  if mark == true or mark == file_hash(f) then
    return "reviewed"
  end
  return "changed"
end

M.REVIEW_ICON = { reviewed = "●", changed = "◐" }

---@return { done: integer, changed: integer, left: integer, total: integer }
function M.progress()
  local s = M.session
  local p = { done = 0, changed = 0, left = 0, total = 0 }
  if not s then
    return p
  end
  p.total = #s.files
  for _, f in ipairs(s.files) do
    local st = M.review_state(f.path)
    if st == "reviewed" then
      p.done = p.done + 1
    elseif st == "changed" then
      p.changed = p.changed + 1
    end
  end
  p.left = p.total - p.done
  return p
end

function M.progress_text()
  local p = M.progress()
  if p.total > 0 and p.left == 0 then
    return string.format("✓ all %d files reviewed", p.total)
  end
  local text = string.format("✓ %d/%d reviewed, %d left", p.done, p.total, p.left)
  if p.changed > 0 then
    text = text .. string.format(" (%d changed since review)", p.changed)
  end
  return text
end

-- Next file that is not reviewed (or changed since review), cycling from the current one.
function M.next_unreviewed(delta)
  local s = M.session
  if not s or #s.files == 0 then
    return
  end
  delta = delta or 1
  local cur = s.view and s.by_path[s.view.path]
  local idx = cur and cur.index or (delta > 0 and 0 or 1)
  for _ = 1, #s.files do
    idx = ((idx - 1 + delta) % #s.files) + 1
    local f = s.files[idx]
    if M.review_state(f.path) ~= "reviewed" then
      require("mrcritic.view").show(f.path)
      return
    end
  end
  util.notify(M.progress_text())
end

function M.toggle_reviewed(path)
  local s = M.session
  if not s then
    util.warn("No active review")
    return
  end
  path = path or (s.view and s.view.path)
  local f = path and s.by_path[path]
  if not f then
    util.warn("Open a file of the review first (or press <C-r> in the files picker)")
    return
  end
  local now_reviewed = M.review_state(path) ~= "reviewed"
  s.reviewed[path] = now_reviewed and file_hash(f) or nil
  M.save()
  require("mrcritic.view").update_winbar()
  util.notify(string.format("%s %s — %s", now_reviewed and "✓" or "○", path, M.progress_text()))
  local cfg = require("mrcritic.config").get()
  if now_reviewed and cfg.advance_on_reviewed and s.view and s.view.path == path and M.progress().left > 0 then
    M.next_unreviewed(1)
  end
end

-- Float with files grouped by review state.
function M.show_progress()
  local s = M.session
  if not s then
    util.warn("No active review")
    return
  end
  local groups = { left = {}, changed = {}, done = {} }
  for _, f in ipairs(s.files) do
    local st = M.review_state(f.path)
    local key = st == "reviewed" and "done" or (st == "changed" and "changed" or "left")
    groups[key][#groups[key] + 1] = string.format("- `%s` +%d −%d", f.path, f.additions, f.deletions)
  end
  local lines = { "# " .. M.progress_text(), "" }
  for _, g in ipairs({
    { "changed", "◐ Changed since you reviewed" },
    { "left", "○ Left to review" },
    { "done", "● Reviewed" },
  }) do
    if #groups[g[1]] > 0 then
      lines[#lines + 1] = string.format("## %s (%d)", g[2], #groups[g[1]])
      vim.list_extend(lines, groups[g[1]])
      lines[#lines + 1] = ""
    end
  end
  ui.markdown(label(s) .. " · progress", lines)
end

function M.step_file(delta)
  local s = M.session
  if not s or #s.files == 0 then
    return
  end
  local cur = s.view and s.by_path[s.view.path]
  local idx = cur and cur.index or 0
  idx = ((idx - 1 + delta) % #s.files) + 1
  require("mrcritic.view").show(s.files[idx].path)
end

local EVENTS = {
  { label = "Comment", value = "COMMENT" },
  { label = "Approve", value = "APPROVE" },
  { label = "Request changes", value = "REQUEST_CHANGES" },
}

local EVENT_ALIASES = {
  comment = "COMMENT",
  approve = "APPROVE",
  request_changes = "REQUEST_CHANGES",
  ["request-changes"] = "REQUEST_CHANGES",
}

function M.submit(event)
  local s = M.session
  if not s then
    util.warn("No active review")
    return
  end
  if event then
    event = EVENT_ALIASES[event] or event:upper()
  end

  local function go(ev)
    local inline, general = {}, {}
    for _, p in ipairs(s.pending) do
      if p.general then
        general[#general + 1] = p
      else
        inline[#inline + 1] = p
      end
    end
    local lines = {}
    for _, g in ipairs(general) do
      vim.list_extend(lines, util.split_lines(g.body))
      lines[#lines + 1] = ""
    end
    ui.editor({
      title = string.format(
        "%s · %s · %d comment(s) to send%s · review summary (optional), :w send, q cancel",
        label(s),
        ev,
        #inline,
        #M.active_findings() > 0
            and string.format(" · %d AI recommendation(s) not kept = not sent", #M.active_findings())
          or ""
      ),
      lines = lines,
      allow_empty = true,
      insert = #lines == 0,
      on_submit = function(body)
        if ev == "REQUEST_CHANGES" and body == "" then
          util.error("Request changes requires a summary")
          return
        end
        if ev == "COMMENT" and body == "" and #inline == 0 then
          util.error("Nothing to submit")
          return
        end
        util.notify("Submitting review…")
        s.provider:submit_review(s.number, {
          commit_id = s.head_sha,
          base_sha = s.base_sha,
          title = s.pr and s.pr.title,
          event = ev,
          body = body,
          comments = inline,
        }, function(err)
          if err then
            util.error("Submit failed: " .. err)
            return
          end
          local submitted = s.pending
          s.pending = {}
          M.save()
          util.notify(string.format("Review submitted (%s, %d comments)", ev, #inline))
          require("mrcritic.ai.memory").record_submitted(s, submitted)
          M.reload_threads()
        end)
      end,
    })
  end

  if event then
    go(event)
  else
    ui.select(EVENTS, {
      prompt = string.format("Submit review (%d draft(s) will be sent)", #s.pending),
      format_item = function(e)
        return e.label
      end,
    }, function(e)
      go(e.value)
    end)
  end
end

function M.info()
  local s = M.session
  if not s then
    util.warn("No active review")
    return
  end
  local pr = s.pr
  local lines = {
    "# " .. pr.title,
    "",
    string.format("- **%s** by @%s%s", label(s), pr.author, pr.draft and " (draft)" or ""),
    string.format("- `%s` → `%s`", pr.head or "?", pr.base or "?"),
    string.format("- %d files, +%d −%d", #s.files, pr.additions or 0, pr.deletions or 0),
    string.format("- %s", pr.url or s.provider:web_url(s.number)),
    "",
    "---",
    "",
  }
  vim.list_extend(lines, pr.body ~= "" and util.split_lines(pr.body) or { "_No description_" })
  ui.markdown(label(s), lines)
end

function M.status()
  local s = M.session
  if not s then
    return ""
  end
  local parts = { label(s) }
  local note = M.upstream_note()
  if note ~= "" then
    parts[#parts + 1] = note
  end
  parts[#parts + 1] = string.format("✓%d/%d", M.progress().done, #s.files)
  if #s.pending > 0 then
    parts[#parts + 1] = #s.pending .. " ✎"
  end
  local findings = #M.active_findings()
  if findings > 0 then
    parts[#parts + 1] = findings .. " ⚑"
  end
  local ai = require("mrcritic.ai").status()
  if ai ~= "" then
    parts[#parts + 1] = ai
  end
  return table.concat(parts, " · ")
end

return M
