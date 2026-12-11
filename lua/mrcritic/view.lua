-- Side-by-side diff view built on Neovim's native diff mode.
-- Both buffers contain the complete files (base = merge base, head = PR head), so buffer line == file line
-- and no line-mapping tables are needed.
local util = require("mrcritic.util")

local M = {}

M.ns = vim.api.nvim_create_namespace("mrcritic")
M.ns_ai = vim.api.nvim_create_namespace("mrcritic.ai")

-- unified-mode per-buffer state: buf -> { map, rpos, lpos, near } (see diff.interleave)
M.unified = {}

local function diff_mode()
  return require("mrcritic.config").get().diff_mode or "split"
end

local function session()
  return require("mrcritic.review").session
end

local function review()
  return require("mrcritic.review")
end

function M.buf_info(buf)
  return vim.b[buf or 0].mrcritic
end

local function wipe_named(name)
  for _, b in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_get_name(b) == name then
      pcall(vim.api.nvim_buf_delete, b, { force = true })
    end
  end
end

local function make_buf(s, side, path, content)
  local name = string.format("mrcritic://%s/%d/%s/%s", s.repo, s.number, side == "LEFT" and "base" or "head", path)
  wipe_named(name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, util.split_lines(content))
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  local ft = vim.filetype.match({ filename = path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
  vim.b[buf].mrcritic = { path = path, side = side }
  require("mrcritic.keymaps").attach(buf)
  return buf
end

-- Single interleaved buffer for the unified mode. `lines`/`map` come from diff.interleave.
local function make_unified_buf(s, path, lines, map, rpos, lpos, near)
  local name = string.format("mrcritic://%s/%d/unified/%s", s.repo, s.number, path)
  wipe_named(name)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, name)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].buftype = "nofile"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  local ft = vim.filetype.match({ filename = path, buf = buf })
  if ft then
    vim.bo[buf].filetype = ft
  end
  vim.b[buf].mrcritic = { path = path, unified = true }
  M.unified[buf] = { map = map, rpos = rpos, lpos = lpos, near = near }
  vim.api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      M.unified[buf] = nil
    end,
  })
  require("mrcritic.keymaps").attach(buf)
  -- native ]c/[c are dead without diff mode; jump between changed lines instead
  local function jump_change(delta)
    local cur = vim.fn.line(".")
    local target
    if delta > 0 then
      for i = cur + 1, #map do
        if map[i].kind ~= "context" then
          target = i
          break
        end
      end
    else
      for i = cur - 1, 1, -1 do
        if map[i].kind ~= "context" then
          target = i
          break
        end
      end
    end
    if target then
      vim.api.nvim_win_set_cursor(0, { target, 0 })
      vim.cmd("normal! zvzz")
    else
      util.notify("No more changes")
    end
  end
  vim.keymap.set("n", "]c", function()
    jump_change(1)
  end, { buffer = buf, silent = true, desc = "mrcritic: next change" })
  vim.keymap.set("n", "[c", function()
    jump_change(-1)
  end, { buffer = buf, silent = true, desc = "mrcritic: previous change" })
  return buf
end

-- Gutter number for unified mode: HEAD file line for normal lines, BASE line for removed ones.
function M.stc_num()
  local u = M.unified[vim.api.nvim_get_current_buf()]
  if not u then
    return tostring(vim.v.lnum)
  end
  local e = u.map[vim.v.lnum]
  if not e then
    return ""
  end
  if e.kind == "removed" then
    return "−" .. tostring(e.old or "?")
  end
  return tostring(e.new or "")
end

local function scratch_buf()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  return buf
end

local function ensure_tab(s)
  if s.tab and vim.api.nvim_tabpage_is_valid(s.tab) then
    vim.api.nvim_set_current_tabpage(s.tab)
    return
  end
  vim.cmd("tabnew")
  s.tab = vim.api.nvim_get_current_tabpage()
  local buf = vim.api.nvim_get_current_buf()
  vim.bo[buf].bufhidden = "wipe"
end

-- Close every non-floating window of the review tab except one, which shows an empty scratch buffer.
local function reset_layout()
  vim.cmd("silent! diffoff!")
  local keep = vim.api.nvim_get_current_win()
  for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
    if w ~= keep and vim.api.nvim_win_get_config(w).relative == "" then
      pcall(vim.api.nvim_win_close, w, true)
    end
  end
  vim.api.nvim_win_set_buf(keep, scratch_buf())
  return keep
end

local function content_key(sha, path)
  return sha .. ":" .. path
end

local function fetch(s, sha, path, cb)
  local key = content_key(sha, path)
  if s.content[key] then
    cb(nil, s.content[key])
    return
  end
  s.provider:file_content(sha, path, function(err, out)
    if not err then
      s.content[key] = out
    end
    cb(err, out)
  end)
end

-- Run `fn` and then put the user back where they were (tab + window). The render path is fully
-- synchronous once file content is available, so a background re-render can stay invisible.
local function with_preserved_focus(fn)
  local tab = vim.api.nvim_get_current_tabpage()
  local win = vim.api.nvim_get_current_win()
  fn()
  if vim.api.nvim_tabpage_is_valid(tab) then
    vim.api.nvim_set_current_tabpage(tab)
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_set_current_win(win)
    end
  end
end

---@param opts? { line?: integer, side?: "LEFT"|"RIGHT", preserve_focus?: boolean }
function M.show(path, opts)
  local s = session()
  if not s then
    util.warn("No active review")
    return
  end
  local f = s.by_path[path]
  if not f then
    util.warn("File is not part of this review: " .. path)
    return
  end
  local tasks = {}
  if f.status ~= "added" then
    tasks.base = function(done)
      fetch(s, s.base_sha, f.old_path or f.path, done)
    end
  end
  if f.status ~= "removed" then
    tasks.head = function(done)
      fetch(s, s.head_sha, f.path, done)
    end
  end
  require("mrcritic.job").parallel(tasks, function(res)
    if session() ~= s then
      return
    end
    local base, head = "", ""
    if res.base then
      if res.base.err then
        util.warn("Base version unavailable: " .. res.base.err)
      else
        base = res.base.value
      end
    end
    if res.head then
      if res.head.err then
        util.warn("Head version unavailable: " .. res.head.err)
      else
        head = res.head.value
      end
    end
    if opts and opts.preserve_focus then
      with_preserved_focus(function()
        M.render(s, f, base, head, opts)
      end)
    else
      M.render(s, f, base, head, opts or {})
    end
  end)
end

local function jump_first_change(win)
  vim.api.nvim_win_call(win, function()
    vim.api.nvim_win_set_cursor(win, { 1, 0 })
    if vim.fn.diff_hlID(1, 1) == 0 then
      pcall(vim.cmd, "normal! ]c")
    end
    vim.cmd("normal! zz")
  end)
end

function M.render(s, f, base, head, opts)
  if diff_mode() == "unified" then
    return M.render_unified(s, f, base, head, opts)
  end
  ensure_tab(s)
  local left_win = reset_layout()
  local lbuf = make_buf(s, "LEFT", f.path, base)
  local rbuf = make_buf(s, "RIGHT", f.path, head)
  vim.api.nvim_win_set_buf(left_win, lbuf)
  vim.cmd("rightbelow vsplit")
  local right_win = vim.api.nvim_get_current_win()
  vim.api.nvim_win_set_buf(right_win, rbuf)

  for _, w in ipairs({ left_win, right_win }) do
    vim.wo[w].statuscolumn = "" -- may linger from the unified mode on a reused window
    vim.api.nvim_win_call(w, function()
      vim.cmd("diffthis")
    end)
    vim.wo[w].wrap = false
    vim.wo[w].number = true
    vim.wo[w].signcolumn = "yes:2"
    vim.wo[w].foldlevel = 0
  end

  s.view = {
    path = f.path,
    left = { win = left_win, buf = lbuf },
    right = { win = right_win, buf = rbuf },
  }
  M.refresh()

  local target = (opts.side == "LEFT" or f.status == "removed") and left_win or right_win
  vim.api.nvim_set_current_win(target)
  if opts.line then
    pcall(vim.api.nvim_win_set_cursor, target, { opts.line, 0 })
    vim.cmd("normal! zvzz")
  else
    jump_first_change(target)
  end
  vim.api.nvim_exec_autocmds("User", { pattern = "MRCriticFileOpened", modeline = false })
end

-- Unified mode: one window, HEAD content with removed lines spliced in as real lines.
function M.render_unified(s, f, base, head, opts)
  ensure_tab(s)
  local win = reset_layout()
  local base_lines = util.split_lines(base)
  local head_lines = util.split_lines(head)
  local lines, map, rpos, lpos, near = require("mrcritic.diff").interleave(f, head_lines, base_lines)
  if #lines == 0 then
    lines, map = { "" }, { { kind = "context" } }
  end
  local buf = make_unified_buf(s, f.path, lines, map, rpos, lpos, near)
  vim.api.nvim_win_set_buf(win, buf)
  vim.wo[win].wrap = false
  vim.wo[win].number = true
  vim.wo[win].signcolumn = "yes:2"
  vim.wo[win].statuscolumn = "%s%=%{v:lua.require'mrcritic.view'.stc_num()} "
  vim.wo[win].foldmethod = "manual"
  vim.wo[win].foldenable = true
  vim.wo[win].foldlevel = 99

  -- fold runs of lines that are far from any change (the native-diff folding analogue)
  local n = #map
  vim.api.nvim_win_call(win, function()
    vim.cmd("silent! normal! zE") -- wipe stale manual folds
    local run_start
    local function flush(run_end)
      if run_start and run_end - run_start + 1 >= 6 then
        pcall(vim.cmd, string.format("keepjumps %d,%dfold", run_start, run_end))
      end
      run_start = nil
    end
    for i = 1, n do
      if near[i] then
        flush(i - 1)
      elseif not run_start then
        run_start = i
      end
    end
    flush(n)
  end)

  s.view = {
    path = f.path,
    unified = true,
    win = win,
    buf = buf,
    map = map,
    rpos = rpos,
    lpos = lpos,
  }
  M.refresh()

  vim.api.nvim_set_current_win(win)
  local target
  if opts.line then
    target = (opts.side == "LEFT" and lpos[opts.line]) or rpos[opts.line]
  end
  if not target then
    for i = 1, n do
      if map[i].kind ~= "context" then
        target = i
        break
      end
    end
  end
  if target then
    pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
    vim.cmd("normal! zvzz")
  end
  vim.api.nvim_exec_autocmds("User", { pattern = "MRCriticFileOpened", modeline = false })
end

-- Buffer line of a file position in unified mode; identity in split mode (file line == buffer line).
function M.bufline_of(view, side, line)
  if not view or not view.unified or not line then
    return line
  end
  return (side == "LEFT" and view.lpos[line]) or view.rpos[line]
end

local function esc(s)
  return (s:gsub("%%", "%%%%"))
end

-- Cursor position of the open review file, in file-line space (for re-rendering keeping the position).
---@return { side: "LEFT"|"RIGHT", line: integer }|nil
function M.file_pos(s)
  local v = s and s.view
  if not v then
    return nil
  end
  if v.unified then
    if not vim.api.nvim_win_is_valid(v.win) then
      return nil
    end
    local e = v.map[vim.api.nvim_win_get_cursor(v.win)[1]]
    if e and e.kind == "removed" then
      return { side = "LEFT", line = e.old }
    elseif e then
      return { side = "RIGHT", line = e.new }
    end
  elseif v.right and vim.api.nvim_win_is_valid(v.right.win) then
    return { side = "RIGHT", line = vim.api.nvim_win_get_cursor(v.right.win)[1] }
  end
  return nil
end

-- The "↑ new commits upstream" winbar note plus the reload key hint (no hint for merged/closed).
local function upstream_status()
  local s = session()
  local note = review().upstream_note()
  if note == "" then
    return nil
  end
  local key = require("mrcritic.config").get().keymaps.refresh
  local up = s and s.upstream
  local terminal = up and (up.state == "MERGED" or up.state == "CLOSED")
  if key and not terminal then
    note = note .. " — " .. key .. " reload"
  end
  return note
end

function M.update_winbar()
  local s = session()
  local v = s and s.view
  if not v then
    return
  end
  local f = s.by_path[v.path]
  if not f then
    return -- the viewed file left the diff after a reload
  end
  local c = review().counts(v.path)
  if v.unified then
    if not vim.api.nvim_win_is_valid(v.win) then
      return
    end
    local ai_note = ""
    if require("mrcritic.config").get().ai.enabled then
      ai_note = "  %#Comment#AI: " .. esc(require("mrcritic.ai.agent").label()) .. "%*"
    end
    local status = {}
    local upstream = upstream_status()
    if upstream then
      status[#status + 1] = "%#DiagnosticWarn#" .. esc(upstream) .. "%*"
    end
    local st = review().review_state(v.path)
    if st == "reviewed" then
      status[#status + 1] = "%#DiagnosticOk#✓ reviewed%*"
    elseif st == "changed" then
      status[#status + 1] = "%#DiagnosticWarn#◐ changed since review%*"
    end
    if c.threads > 0 then
      status[#status + 1] = "💬" .. c.threads
    end
    if c.pending > 0 then
      status[#status + 1] = "%#DiagnosticWarn#✎" .. c.pending .. "%*"
    end
    if c.findings > 0 then
      status[#status + 1] = "%#DiagnosticHint#⚑" .. c.findings .. "%*"
    end
    local p = review().progress()
    vim.wo[v.win].winbar = string.format(
      "%%#DiffAdd# HEAD %%* %s %%#Comment#(unified)%%*  %%=%s  [%d/%d] · ✓%d/%d · %d left ",
      esc(f.status == "removed" and "(deleted)" or f.path),
      table.concat(status, "  "),
      f.index,
      #s.files,
      p.done,
      p.total,
      p.left
    ) .. ai_note
    return
  end
  local left_title = f.status == "added" and "(new file)" or (f.old_path or f.path)
  if vim.api.nvim_win_is_valid(v.left.win) then
    vim.wo[v.left.win].winbar = "%#DiffDelete# BASE %* " .. esc(left_title)
  end
  if vim.api.nvim_win_is_valid(v.right.win) then
    local status = {}
    local upstream = upstream_status()
    if upstream then
      status[#status + 1] = "%#DiagnosticWarn#" .. esc(upstream) .. "%*"
    end
    local st = review().review_state(v.path)
    if st == "reviewed" then
      status[#status + 1] = "%#DiagnosticOk#✓ reviewed%*"
    elseif st == "changed" then
      status[#status + 1] = "%#DiagnosticWarn#◐ changed since review%*"
    end
    local toggle = require("mrcritic.config").get().keymaps.toggle_reviewed
    if st ~= "reviewed" and toggle then
      status[#status + 1] = "%#Comment#○ " .. esc(toggle) .. " — mark reviewed%*"
    end
    if c.threads > 0 then
      status[#status + 1] = "💬" .. c.threads
    end
    if c.pending > 0 then
      status[#status + 1] = "%#DiagnosticWarn#✎" .. c.pending .. "%*"
    end
    if c.findings > 0 then
      status[#status + 1] = "%#DiagnosticHint#⚑" .. c.findings .. "%*"
    end
    local p = review().progress()
    local right_title = f.status == "removed" and "(deleted)" or f.path
    local ai_note = ""
    if require("mrcritic.config").get().ai.enabled then
      ai_note = "  %#Comment#AI: " .. esc(require("mrcritic.ai.agent").label()) .. "%*"
    end
    vim.wo[v.right.win].winbar = string.format(
      "%%#DiffAdd# HEAD %%* %s  %%=%s  [%d/%d] · ✓%d/%d · %d left ",
      esc(right_title),
      table.concat(status, "  "),
      f.index,
      #s.files,
      p.done,
      p.total,
      p.left
    ) .. ai_note
  end
end

local SEVERITY_HL = {
  error = "DiagnosticError",
  warning = "DiagnosticWarn",
  info = "DiagnosticInfo",
  hint = "DiagnosticHint",
}

-- Wrap text to `width` display cells, keeping explicit newlines.
local function wrap(text, width)
  local out = {}
  for _, para in ipairs(util.split_lines(text)) do
    if para == "" then
      out[#out + 1] = ""
    else
      local line = ""
      for word in para:gmatch("%S+") do
        if line == "" then
          line = word
        elseif vim.fn.strdisplaywidth(line .. " " .. word) <= width then
          line = line .. " " .. word
        else
          out[#out + 1] = line
          line = word
        end
        while vim.fn.strdisplaywidth(line) > width do
          out[#out + 1] = vim.fn.strcharpart(line, 0, width)
          line = vim.fn.strcharpart(line, width)
        end
      end
      out[#out + 1] = line
    end
  end
  return out
end

-- A comment-like block shown under a code line: header, wrapped body, optional suggestion, footer.
local function block(width, header, header_hl, body, body_hl, suggestion)
  local lines = { { { "╭─ ", header_hl }, { header, header_hl } } }
  for _, l in ipairs(wrap(body, width)) do
    lines[#lines + 1] = { { "│ ", header_hl }, { l, body_hl } }
  end
  if suggestion and suggestion ~= "" then
    lines[#lines + 1] = { { "│ ", header_hl }, { "suggestion:", "Comment" } }
    for _, l in ipairs(util.split_lines(suggestion)) do
      lines[#lines + 1] = { { "│ ", header_hl }, { "+ " .. l, "DiffAdd" } }
    end
  end
  lines[#lines + 1] = { { "╰─", header_hl } }
  return lines
end

local function key(name)
  local lhs = require("mrcritic.config").get().keymaps[name]
  return lhs or nil
end

local function hints(list)
  local out = {}
  for _, h in ipairs(list) do
    local k = key(h[1])
    if k then
      out[#out + 1] = k .. " " .. h[2]
    end
  end
  return #out > 0 and ("   " .. table.concat(out, " · ")) or ""
end

M.inline = nil -- nil = use config, true/false = toggled in this session

function M.inline_enabled()
  if M.inline ~= nil then
    return M.inline
  end
  return require("mrcritic.config").get().inline_comments ~= false
end

function M.toggle_inline()
  M.inline = not M.inline_enabled()
  M.render_marks()
  util.notify(M.inline and "Inline comments: shown" or "Inline comments: collapsed")
end

-- Unified-mode marks: diff highlights plus threads/drafts/findings positioned through the inverse map.
local function render_marks_unified(s)
  local v = s.view
  local buf = v.buf
  if not vim.api.nvim_buf_is_valid(buf) then
    return
  end
  local r = review()
  local inline = M.inline_enabled()
  vim.api.nvim_buf_clear_namespace(buf, M.ns, 0, -1)
  vim.api.nvim_buf_clear_namespace(buf, M.ns_ai, 0, -1)
  vim.diagnostic.reset(M.ns_ai, buf)
  local nlines = vim.api.nvim_buf_line_count(buf)
  local width = 80
  if vim.api.nvim_win_is_valid(v.win) then
    width = math.max(30, math.min(120, vim.api.nvim_win_get_width(v.win) - 14))
  end

  -- diff line highlights: added lines green, spliced-in removed lines red
  for i = 1, nlines do
    local kind = v.map[i] and v.map[i].kind
    if kind == "added" or kind == "removed" then
      pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, i - 1, 0, {
        line_hl_group = kind == "added" and "DiffAdd" or "DiffDelete",
      })
    end
  end

  local function valid(line)
    return line and line >= 1 and line <= nlines
  end
  local function mark(line, sign, hl, text)
    if not valid(line) then
      return
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, line - 1, 0, {
      sign_text = sign,
      sign_hl_group = hl,
      virt_text = text and { { "  " .. text, hl } } or nil,
      virt_text_pos = "eol",
    })
  end
  local function lines_under(line, vlines)
    if not valid(line) then
      return
    end
    pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, line - 1, 0, { virt_lines = vlines })
  end
  local function bufline(side, line)
    return M.bufline_of(v, side, line)
  end

  for _, t in ipairs(r.thread_roots(v.path)) do
    if not t.outdated then
      local bl = bufline(t.side, t.line)
      local replies = #r.thread_chain(t) - 1
      local suffix = replies > 0 and string.format(" (+%d)", replies) or ""
      local side_note = t.side == "LEFT" and " (removed line)" or ""
      mark(
        bl,
        "💬",
        t.is_resolved and "Comment" or "DiagnosticInfo",
        string.format(
          "%s@%s%s%s: %s",
          t.is_resolved and "✓ " or "",
          t.author,
          suffix,
          side_note,
          util.first_line(t.body, 70)
        )
      )
    end
  end

  for _, p in ipairs(r.pending_for(v.path)) do
    local bl = bufline(p.side, p.line)
    if inline then
      mark(bl, "✎", "DiagnosticWarn")
      local who = (p.source == "ai" and "draft (from AI)" or "draft") .. (p.side == "LEFT" and " · removed line" or "")
      lines_under(
        bl,
        block(width, who .. hints({ { "edit", "edit" }, { "delete", "delete" } }), "DiagnosticWarn", p.body, "Normal")
      )
    else
      mark(bl, "✎", "DiagnosticWarn", "draft: " .. util.first_line(p.body, 70))
    end
  end

  for _, fd in ipairs(r.active_findings(v.path)) do
    if not fd.general then
      local bl = bufline(fd.side, fd.line)
      local hl = SEVERITY_HL[fd.severity] or "DiagnosticWarn"
      if inline then
        mark(bl, "⚑", hl)
        local header = "AI suggests (not sent)"
          .. (fd.rule and (" · " .. fd.rule) or "")
          .. hints({ { "edit", "edit & keep" }, { "delete", "delete" } })
        lines_under(bl, block(width, header, hl, fd.body, "Comment", fd.suggestion))
      else
        mark(bl, "⚑", hl, "AI: " .. util.first_line(fd.body, 70))
      end
    end
  end
end

function M.render_marks()
  local s = session()
  local v = s and s.view
  if not v then
    return
  end
  if v.unified then
    return render_marks_unified(s)
  end
  local r = review()
  local f = s.by_path[v.path]
  local inline = M.inline_enabled()
  local parts = { LEFT = v.left, RIGHT = v.right }
  for _, part in pairs(parts) do
    if vim.api.nvim_buf_is_valid(part.buf) then
      vim.api.nvim_buf_clear_namespace(part.buf, M.ns, 0, -1)
      vim.api.nvim_buf_clear_namespace(part.buf, M.ns_ai, 0, -1)
      vim.diagnostic.reset(M.ns_ai, part.buf)
    end
  end

  -- Padding on the other side keeps native-diff rows aligned: n virtual lines under line `line` of `side`
  -- are matched by n empty virtual lines above the counterpart of the next unchanged line.
  local function pad(side, line, n)
    local other = parts[side == "LEFT" and "RIGHT" or "LEFT"]
    if not vim.api.nvim_buf_is_valid(other.buf) then
      return
    end
    local own_total = vim.api.nvim_buf_line_count(parts[side].buf)
    local other_total = vim.api.nvim_buf_line_count(other.buf)
    local empty = {}
    for i = 1, n do
      empty[i] = { { "", "" } }
    end
    for k = line + 1, own_total do
      local c = require("mrcritic.diff").counterpart(f, side, k)
      if c and c >= 1 and c <= other_total then
        pcall(vim.api.nvim_buf_set_extmark, other.buf, M.ns, c - 1, 0, { virt_lines = empty, virt_lines_above = true })
        return
      end
    end
    pcall(vim.api.nvim_buf_set_extmark, other.buf, M.ns, math.max(other_total, 1) - 1, 0, { virt_lines = empty })
  end

  for side, part in pairs(parts) do
    local buf = part.buf
    if vim.api.nvim_buf_is_valid(buf) then
      local nlines = vim.api.nvim_buf_line_count(buf)
      local width = 80
      if vim.api.nvim_win_is_valid(part.win) then
        width = math.max(30, math.min(100, vim.api.nvim_win_get_width(part.win) - 14))
      end
      local function valid(line)
        return line and line >= 1 and line <= nlines
      end
      local function mark(line, sign, hl, text)
        if not valid(line) then
          return
        end
        pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, line - 1, 0, {
          sign_text = sign,
          sign_hl_group = hl,
          virt_text = text and { { "  " .. text, hl } } or nil,
          virt_text_pos = "eol",
        })
      end
      local function lines_under(line, vlines)
        if not valid(line) then
          return
        end
        pcall(vim.api.nvim_buf_set_extmark, buf, M.ns, line - 1, 0, { virt_lines = vlines })
        pad(side, line, #vlines)
      end

      for _, t in ipairs(r.thread_roots(v.path, side)) do
        if not t.outdated then
          local replies = #r.thread_chain(t) - 1
          local suffix = replies > 0 and string.format(" (+%d)", replies) or ""
          mark(
            t.line,
            "💬",
            t.is_resolved and "Comment" or "DiagnosticInfo",
            string.format("%s@%s%s: %s", t.is_resolved and "✓ " or "", t.author, suffix, util.first_line(t.body, 70))
          )
        end
      end

      for _, p in ipairs(r.pending_for(v.path, side)) do
        if inline then
          mark(p.line, "✎", "DiagnosticWarn")
          local who = p.source == "ai" and "draft (from AI)" or "draft"
          lines_under(
            p.line,
            block(
              width,
              who .. hints({ { "edit", "edit" }, { "delete", "delete" } }),
              "DiagnosticWarn",
              p.body,
              "Normal"
            )
          )
        else
          mark(p.line, "✎", "DiagnosticWarn", "draft: " .. util.first_line(p.body, 70))
        end
      end

      for _, fd in ipairs(r.active_findings(v.path)) do
        if not fd.general and fd.side == side then
          local hl = SEVERITY_HL[fd.severity] or "DiagnosticWarn"
          if inline then
            mark(fd.line, "⚑", hl)
            local header = "AI suggests (not sent)"
              .. (fd.rule and (" · " .. fd.rule) or "")
              .. hints({ { "edit", "edit & keep" }, { "delete", "delete" } })
            lines_under(fd.line, block(width, header, hl, fd.body, "Comment", fd.suggestion))
          else
            mark(fd.line, "⚑", hl, "AI: " .. util.first_line(fd.body, 70))
          end
        end
      end
    end
  end
end

function M.refresh()
  M.update_winbar()
  M.render_marks()
end

-- Cursor position (or visual range) inside a review buffer.
-- `line`/`start_line` are always FILE lines on `side`; `buf_line`/`buf_start_line` are buffer positions
-- (they differ in unified mode, where removed lines shift the numbering).
---@return { path: string, side: "LEFT"|"RIGHT", line: integer, start_line: integer,
---          buf: integer, buf_line: integer, buf_start_line: integer, unified?: boolean }|nil
function M.cursor_ctx()
  local info = M.buf_info(0)
  if not info then
    util.warn("Not in a review buffer")
    return nil
  end
  local mode = vim.fn.mode()
  local l1 = vim.fn.line(".")
  local l2 = l1
  if mode == "v" or mode == "V" or mode == "\22" then
    l1 = vim.fn.line("v")
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  local buf = vim.api.nvim_get_current_buf()
  if not info.unified then
    return {
      path = info.path,
      side = info.side,
      line = l2,
      start_line = l1,
      buf = buf,
      buf_line = l2,
      buf_start_line = l1,
    }
  end
  -- unified mode: translate buffer lines to file positions
  local u = M.unified[buf]
  if not u then
    return nil
  end
  local function tr(bl)
    local e = u.map[bl]
    if not e then
      return nil
    end
    if e.kind == "removed" then
      return { side = "LEFT", line = e.old }
    end
    return { side = "RIGHT", line = e.new }
  end
  local e2 = tr(l2)
  if not e2 or not e2.line then
    util.warn("This line has no file position")
    return nil
  end
  local e1 = tr(l1)
  -- a range spanning both sides is ambiguous: collapse it onto the end line
  local start_line = (e1 and e1.side == e2.side and e1.line) or e2.line
  return {
    path = info.path,
    side = e2.side,
    line = e2.line,
    start_line = math.min(start_line, e2.line),
    buf = buf,
    buf_line = l2,
    buf_start_line = l1,
    unified = true,
  }
end

-- Open a file (if needed) and put the cursor on line/side.
function M.jump_to(path, line, side)
  local s = session()
  if not s then
    return
  end
  side = side or "RIGHT"
  if s.view and s.view.path == path and s.tab and vim.api.nvim_tabpage_is_valid(s.tab) then
    vim.api.nvim_set_current_tabpage(s.tab)
    if s.view.unified then
      if vim.api.nvim_win_is_valid(s.view.win) then
        vim.api.nvim_set_current_win(s.view.win)
        local bl = line and M.bufline_of(s.view, side, line) or nil
        if bl then
          pcall(vim.api.nvim_win_set_cursor, s.view.win, { bl, 0 })
          vim.cmd("normal! zvzz")
        end
        return
      end
    else
      local part = side == "LEFT" and s.view.left or s.view.right
      if vim.api.nvim_win_is_valid(part.win) then
        vim.api.nvim_set_current_win(part.win)
        if line then
          pcall(vim.api.nvim_win_set_cursor, part.win, { line, 0 })
          vim.cmd("normal! zvzz")
        end
        return
      end
    end
  end
  M.show(path, { line = line, side = side })
end

local function jump_in_list(lines, delta)
  if #lines == 0 then
    util.notify("Nothing here")
    return
  end
  table.sort(lines)
  local cur = vim.fn.line(".")
  local target
  if delta > 0 then
    for _, l in ipairs(lines) do
      if l > cur then
        target = l
        break
      end
    end
    target = target or lines[1]
  else
    for i = #lines, 1, -1 do
      if lines[i] < cur then
        target = lines[i]
        break
      end
    end
    target = target or lines[#lines]
  end
  vim.api.nvim_win_set_cursor(0, { target, 0 })
  vim.cmd("normal! zvzz")
end

function M.jump_thread(delta)
  local info = M.buf_info(0)
  if not info then
    return
  end
  local r = review()
  local v = session() and session().view
  local lines, seen = {}, {}
  local function push(side, line)
    local bl = info.unified and M.bufline_of(v, side, line) or line
    if bl and not seen[bl] then
      seen[bl] = true
      lines[#lines + 1] = bl
    end
  end
  -- unified mode shows both sides in one buffer, so navigation covers both
  for _, t in ipairs(r.thread_roots(info.path, info.unified and nil or info.side)) do
    if not t.outdated and t.line then
      push(t.side, t.line)
    end
  end
  for _, p in ipairs(r.pending_for(info.path, info.unified and nil or info.side)) do
    push(p.side, p.line)
  end
  jump_in_list(lines, delta)
end

function M.jump_finding(delta)
  local info = M.buf_info(0)
  if not info then
    return
  end
  local v = session() and session().view
  local lines, seen = {}, {}
  for _, f in ipairs(review().active_findings(info.path)) do
    if not f.general and (info.unified or f.side == info.side) and f.line then
      local bl = info.unified and M.bufline_of(v, f.side, f.line) or f.line
      if bl and not seen[bl] then
        seen[bl] = true
        lines[#lines + 1] = bl
      end
    end
  end
  jump_in_list(lines, delta)
end

-- Open the real file from the working tree in a new tab (LSP, navigation, etc.).
function M.goto_file()
  local info = M.buf_info(0)
  local s = session()
  if not info or not s then
    return
  end
  local full = s.root .. "/" .. info.path
  if vim.fn.filereadable(full) == 0 then
    util.warn("File is not present in the working tree: " .. info.path)
    return
  end
  local line = vim.fn.line(".")
  if info.unified then
    -- working tree holds the HEAD version: jump to the new-file position of the cursor line
    local u = M.unified[vim.api.nvim_get_current_buf()]
    local e = u and u.map[line]
    if e and e.new then
      line = e.new
    elseif e then
      -- a removed line: the next real line below
      for i = line + 1, #u.map do
        if u.map[i].new then
          line = u.map[i].new
          break
        end
      end
    end
  end
  vim.cmd("tabedit " .. vim.fn.fnameescape(full))
  pcall(vim.api.nvim_win_set_cursor, 0, { line, 0 })
  vim.cmd("normal! zz")
  -- local reviews track the worktree itself, so the comparison is meaningless there
  if
    s.provider
    and not require("mrcritic.providers").is_local(s.provider)
    and vim.trim(vim.fn.system({ "git", "-C", s.root, "rev-parse", "HEAD" })) ~= s.head_sha
  then
    util.notify("Working tree is not at the PR head; lines may differ")
  end
end

return M
