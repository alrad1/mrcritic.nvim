-- Line-level actions inside the diff view: comment, suggest, reply, edit/delete pending, accept/dismiss AI findings.
local util = require("mrcritic.util")
local ui = require("mrcritic.ui")
local diff = require("mrcritic.diff")

local M = {}

local function R()
  return require("mrcritic.review")
end

local function V()
  return require("mrcritic.view")
end

local function pick_one(items, prompt, fmt, cb)
  if #items == 0 then
    return false
  end
  if #items == 1 then
    cb(items[1])
    return true
  end
  ui.select(items, { prompt = prompt, format_item = fmt }, cb)
  return true
end

local function here()
  local ctx = V().cursor_ctx()
  if not ctx or not R().session then
    return nil
  end
  return ctx, ctx.line, R().items_at(ctx.path, ctx.side, ctx.line)
end

local function range_str(start_line, line)
  if start_line and start_line < line then
    return string.format("%d-%d", start_line, line)
  end
  return tostring(line)
end

---@param kind "comment"|"suggestion"
function M.add(kind)
  local s = R().session
  if not s then
    util.warn("No active review")
    return
  end
  local ctx = V().cursor_ctx()
  if not ctx then
    return
  end
  if kind == "suggestion" and ctx.side ~= "RIGHT" then
    util.warn("Suggestions are possible only on the HEAD (right) side")
    return
  end
  local f = s.by_path[ctx.path]
  for _, l in ipairs({ ctx.start_line, ctx.line }) do
    if not diff.is_commentable(f, ctx.side, l) then
      util.warn(
        string.format(
          "Line %d is outside the diff hunks: the server accepts comments only on changed lines and their context (use ]c / [c)",
          l
        )
      )
      return
    end
  end

  local lines, cursor = {}, nil
  if kind == "suggestion" then
    lines = { "```suggestion" }
    local body = vim.api.nvim_buf_get_lines(ctx.buf, ctx.buf_start_line - 1, ctx.buf_line, false)
    if ctx.unified then
      -- a visual range may cover spliced-in removed lines; they are not part of the HEAD content
      local u = V().unified[ctx.buf]
      if u then
        local kept = {}
        for i = ctx.buf_start_line, ctx.buf_line do
          local e = u.map[i]
          if e and e.kind ~= "removed" then
            kept[#kept + 1] = body[i - ctx.buf_start_line + 1]
          end
        end
        body = kept
      end
    end
    vim.list_extend(lines, body)
    lines[#lines + 1] = "```"
    cursor = { 2, 0 }
  end
  ui.editor({
    title = string.format(
      "%s %s:%s",
      kind == "suggestion" and "Suggestion" or "Comment",
      ctx.path,
      range_str(ctx.start_line, ctx.line)
    ),
    lines = lines,
    cursor = cursor,
    insert = kind ~= "suggestion",
    on_submit = function(body)
      R().add_pending({
        path = ctx.path,
        side = ctx.side,
        line = ctx.line,
        start_line = ctx.start_line < ctx.line and ctx.start_line or nil,
        body = body,
        source = "manual",
      })
    end,
  })
end

function M.edit_pending(p)
  ui.editor({
    title = string.format("Edit %s:%s", p.path, range_str(p.start_line, p.line or 0)),
    lines = util.split_lines(p.body),
    insert = false,
    on_submit = function(body)
      p.body = body
      R().save()
      V().refresh()
    end,
  })
end

-- Drafts and AI recommendations on the cursor line, as one list for edit / delete.
local function line_items()
  local info, _, items = here()
  if not info then
    return nil
  end
  local list = {}
  for _, p in ipairs(items.pending) do
    list[#list + 1] = { kind = "pending", item = p }
  end
  for _, f in ipairs(items.findings) do
    list[#list + 1] = { kind = "finding", item = f }
  end
  return list
end

local function item_label(e)
  return (e.kind == "finding" and "⚑ AI: " or "✎ ") .. util.first_line(e.item.body, 80)
end

-- `e`: edit your draft, or turn an AI recommendation into your draft (it is sent only if you keep it).
function M.edit()
  local list = line_items()
  if not list then
    return
  end
  local found = pick_one(list, "Edit", item_label, function(e)
    if e.kind == "finding" then
      M.accept(e.item)
    else
      M.edit_pending(e.item)
    end
  end)
  if not found then
    util.notify("No draft or AI recommendation on this line")
  end
end

function M.delete_pending(p)
  local s = R().session
  if R().remove_pending(p.id) then
    if p.finding and s then
      -- a deleted AI-based draft must not come back as a recommendation
      for _, f in ipairs(s.findings) do
        if f.id == p.finding.id then
          f.accepted = nil
          M.dismiss(f, { silent = true })
        end
      end
      require("mrcritic.ai").save_cache(s)
    end
    util.notify("Draft deleted")
  end
end

-- `x`: delete your draft or an AI recommendation.
function M.delete()
  local list = line_items()
  if not list then
    return
  end
  local found = pick_one(list, "Delete", item_label, function(e)
    if e.kind == "finding" then
      M.dismiss(e.item)
    else
      M.delete_pending(e.item)
    end
  end)
  if not found then
    util.notify("No draft or AI recommendation on this line")
  end
end

function M.reply_to(root)
  local s = R().session
  if not s then
    return
  end
  ui.editor({
    title = string.format("Reply to @%s", root.author),
    on_submit = function(body)
      s.provider:reply(s.number, root.id, body, function(err)
        if err then
          util.error("Reply failed: " .. err)
          return
        end
        util.notify("Reply posted")
        R().reload_threads()
      end)
    end,
  })
end

function M.reply()
  local info, _, items = here()
  if not info then
    return
  end
  local found = pick_one(items.threads, "Reply to thread", function(t)
    return "@" .. t.author .. ": " .. util.first_line(t.body)
  end, M.reply_to)
  if not found then
    util.notify("No thread on this line")
  end
end

-- Resolve/unresolve a thread upstream; the state is updated in place from the mutation result.
---@param cb? fun() called after a successful toggle (e.g. to refresh a picker)
function M.set_resolved(t, resolved, cb)
  local s = R().session
  if not s then
    return
  end
  if type(s.provider.set_thread_resolved) ~= "function" then
    util.warn("Resolving threads is not supported by this provider")
    return
  end
  if not t.thread_id then
    util.warn("Cannot resolve: the thread id is unknown (thread states failed to load)")
    return
  end
  s.provider:set_thread_resolved(t.thread_id, resolved, function(err, server)
    if err then
      util.error((resolved and "Resolve" or "Unresolve") .. " failed: " .. err)
      return
    end
    t.is_resolved = type(server) == "boolean" and server or resolved
    V().refresh()
    util.notify(t.is_resolved and "Thread resolved ✓" or "Thread unresolved")
    if cb then
      cb()
    end
  end)
end

-- `gr`: toggle the resolved state of the thread on the cursor line.
function M.toggle_resolve()
  local info, _, items = here()
  if not info then
    return
  end
  local found = pick_one(items.threads, "Resolve / unresolve thread", function(t)
    return (t.is_resolved and "✓ " or "") .. "@" .. t.author .. ": " .. util.first_line(t.body)
  end, function(t)
    M.set_resolved(t, not t.is_resolved)
  end)
  if not found then
    util.notify("No thread on this line")
  end
end

function M.accept(finding)
  local s = R().session
  if not s then
    return
  end
  local body = finding.body or ""
  if finding.suggestion and finding.suggestion ~= "" and finding.side == "RIGHT" and not finding.general then
    body = body .. "\n\n```suggestion\n" .. finding.suggestion .. "\n```"
  end
  ui.editor({
    title = string.format(
      "AI → your draft %s:%s (save = keep, cancel = leave as AI)",
      finding.path,
      range_str(finding.start_line, finding.line or 0)
    ),
    lines = util.split_lines(body),
    insert = false,
    on_submit = function(text)
      finding.accepted = true
      require("mrcritic.ai").save_cache(s)
      R().add_pending({
        path = finding.path,
        side = finding.side,
        line = finding.line,
        start_line = finding.start_line,
        body = text,
        general = finding.general,
        source = "ai",
        finding = { id = finding.id, rule = finding.rule, title = finding.title, original = finding.body },
      })
    end,
  })
end

function M.dismiss(finding, opts)
  local s = R().session
  if not s then
    return
  end
  s.dismissed[finding.id] = true
  R().save()
  V().refresh()
  require("mrcritic.ai.memory").record_dismissed(s, finding)
  if not (opts and opts.silent) then
    util.notify("AI recommendation deleted (remembered as negative feedback)")
  end
end

local function finding_label(f)
  return util.first_line(f.body or f.title or "", 80)
end

function M.accept_here()
  local info, _, items = here()
  if not info then
    return
  end
  if not pick_one(items.findings, "Accept recommendation", finding_label, M.accept) then
    util.notify("No AI recommendation on this line")
  end
end

function M.dismiss_here()
  local info, _, items = here()
  if not info then
    return
  end
  if not pick_one(items.findings, "Dismiss recommendation", finding_label, M.dismiss) then
    util.notify("No AI recommendation on this line")
  end
end

-- Popup with everything attached to the cursor line.
function M.show()
  local info, line, items = here()
  if not info then
    return
  end
  local lines = {}
  local function add_body(body)
    vim.list_extend(lines, util.split_lines(body))
    lines[#lines + 1] = ""
  end
  for _, t in ipairs(items.threads) do
    for _, c in ipairs(R().thread_chain(t)) do
      local resolved = c.id == t.id and t.is_resolved and " · ✓ resolved" or ""
      lines[#lines + 1] = string.format("**💬 @%s** · %s%s", c.author, (c.created_at or ""):sub(1, 10), resolved)
      add_body(c.body)
    end
    lines[#lines + 1] = "---"
    lines[#lines + 1] = ""
  end
  for _, p in ipairs(items.pending) do
    lines[#lines + 1] = string.format("**✎ draft** (%s)", p.source == "ai" and "from AI" or "you")
    add_body(p.body)
  end
  for _, f in ipairs(items.findings) do
    lines[#lines + 1] =
      string.format("**⚑ AI, not sent** · %s%s", f.severity or "warning", f.rule and (" · " .. f.rule) or "")
    add_body(f.body)
    if f.suggestion and f.suggestion ~= "" then
      lines[#lines + 1] = "```" .. (vim.bo.filetype or "")
      vim.list_extend(lines, util.split_lines(f.suggestion))
      lines[#lines + 1] = "```"
      lines[#lines + 1] = ""
    end
  end
  if #lines == 0 then
    util.notify("Nothing on this line")
    return
  end
  local function after(fn)
    return function(close)
      close()
      vim.schedule(fn)
    end
  end
  ui.markdown(string.format("%s:%d", info.path, line), lines, {
    r = after(M.reply),
    z = after(M.toggle_resolve),
    e = after(M.edit),
    x = after(M.delete),
    a = after(M.accept_here),
    X = after(M.dismiss_here),
  }, "r reply · z resolve/unresolve · e edit (AI → your draft) · x delete · q close")
end

return M
