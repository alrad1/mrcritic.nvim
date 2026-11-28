-- Review session: loading an MR, pending comments, reviewed files, submitting.
local util = require("mrcritic.util")
local job = require("mrcritic.job")
local diff = require("mrcritic.diff")
local state = require("mrcritic.state")
local ui = require("mrcritic.ui")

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
  return (s and s.provider.label or "MR") .. " #" .. (s and s.number or "?")
end
M.label = label

function M.open(arg)
  local cwd = vim.fn.getcwd()
  local root = util.git_root(cwd) or cwd
  local providers = require("mrcritic.providers")
  local ref = type(arg) == "table" and arg or providers.parse_ref(root, tostring(arg))
  if not ref then
    util.error("Cannot parse MR reference: " .. tostring(arg))
    return
  end
  local cur = M.session
  if cur and cur.number == ref.number and (not ref.repo or ref.repo == cur.repo) then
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
          prov:files(pr.number, done)
        end,
        threads = function(done)
          prov:threads(pr.number, done)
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
        M.session = s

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

function M.refresh()
  local s = M.session
  if not s then
    return
  end
  local ref = { number = s.number, repo = s.repo, host = s.provider.host }
  M.close({ silent = true })
  M.open(ref)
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
    require("mrcritic.view").refresh()
    if cb then
      cb()
    end
  end)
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
    if not f.general and f.side == side and (f.line == line or (f.start_line and line >= f.start_line and line <= f.line)) then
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
        #M.active_findings() > 0 and string.format(" · %d AI recommendation(s) not kept = not sent", #M.active_findings()) or ""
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
  local parts = {
    label(s),
    string.format("✓%d/%d", M.progress().done, #s.files),
  }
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
