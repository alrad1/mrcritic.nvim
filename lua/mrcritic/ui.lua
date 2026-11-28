local util = require("mrcritic.util")

local M = {}

local function longest(lines)
  local w = 0
  for _, l in ipairs(lines) do
    w = math.max(w, vim.fn.strdisplaywidth(l))
  end
  return w
end

---@param opts { title?: string, lines?: string[], filetype?: string, width?: integer, height?: integer,
---              relative?: "editor"|"cursor", modifiable?: boolean, keys?: table<string, function>, footer?: string }
---@return integer buf, integer win, fun() close
function M.float(opts)
  local lines = opts.lines or {}
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].bufhidden = "wipe"
  if opts.filetype then
    vim.bo[buf].filetype = opts.filetype
  end
  vim.bo[buf].modifiable = opts.modifiable == true

  local max_w = math.floor(vim.o.columns * 0.8)
  local max_h = math.floor(vim.o.lines * 0.75)
  local width = opts.width or math.min(math.max(longest(lines) + 2, 60), max_w)
  local height = opts.height or math.min(math.max(#lines, 3), max_h)
  width = math.min(width, max_w)
  height = math.min(height, max_h)

  local win_opts = {
    style = "minimal",
    border = "rounded",
    width = width,
    height = height,
    title = opts.title and (" " .. opts.title .. " ") or nil,
    title_pos = opts.title and "center" or nil,
    footer = opts.footer and (" " .. opts.footer .. " ") or nil,
    footer_pos = opts.footer and "right" or nil,
  }
  if opts.relative == "cursor" then
    win_opts.relative = "cursor"
    win_opts.row = 1
    win_opts.col = 0
  else
    win_opts.relative = "editor"
    win_opts.row = math.floor((vim.o.lines - height) / 2) - 1
    win_opts.col = math.floor((vim.o.columns - width) / 2)
  end
  local win = vim.api.nvim_open_win(buf, true, win_opts)
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  if opts.filetype == "markdown" then
    vim.wo[win].conceallevel = 2
  end

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  if not opts.modifiable then
    vim.keymap.set("n", "q", close, { buffer = buf, nowait = true })
    vim.keymap.set("n", "<Esc>", close, { buffer = buf, nowait = true })
  end
  for lhs, fn in pairs(opts.keys or {}) do
    vim.keymap.set("n", lhs, function()
      fn(close)
    end, { buffer = buf, nowait = true })
  end
  -- pin: keep the float open when focus moves elsewhere (e.g. a submenu opens on top of it)
  if not opts.modifiable and not opts.pin then
    vim.api.nvim_create_autocmd("WinLeave", { buffer = buf, once = true, callback = close })
  end
  return buf, win, close
end

M.markdown = function(title, lines, keys, footer)
  return M.float({ title = title, lines = lines, filetype = "markdown", keys = keys, footer = footer })
end

local editor_seq = 0

-- Multi-line text editor in a float. Save with <C-s> or :w, cancel with q / <C-c>.
---@param opts { title: string, lines?: string[], cursor?: integer[], insert?: boolean, on_submit: fun(body: string), allow_empty?: boolean }
function M.editor(opts)
  local lines = opts.lines or {}
  local buf, win, close = M.float({
    title = opts.title,
    lines = lines,
    filetype = "markdown",
    modifiable = true,
    relative = "cursor",
    width = math.max(70, math.min(110, longest(lines) + 4)),
    height = math.max(#lines + 4, 8),
    footer = "<C-s>/:w save · q cancel",
  })
  editor_seq = editor_seq + 1
  vim.bo[buf].buftype = "acwrite"
  vim.api.nvim_buf_set_name(buf, "mrcritic://editor/" .. editor_seq)
  vim.bo[buf].modified = false

  local done = false
  local function submit()
    if done then
      return
    end
    done = true
    local body = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    vim.bo[buf].modified = false
    vim.cmd("stopinsert")
    close()
    if body == "" and not opts.allow_empty then
      util.notify("Empty text, nothing saved")
      return
    end
    opts.on_submit(body)
  end
  local function cancel()
    done = true
    vim.bo[buf].modified = false
    vim.cmd("stopinsert")
    close()
  end

  vim.keymap.set({ "n", "i" }, "<C-s>", submit, { buffer = buf })
  vim.keymap.set("n", "q", cancel, { buffer = buf, nowait = true })
  vim.keymap.set({ "n", "i" }, "<C-c>", cancel, { buffer = buf })
  vim.api.nvim_create_autocmd("BufWriteCmd", { buffer = buf, callback = submit })

  if opts.cursor then
    pcall(vim.api.nvim_win_set_cursor, win, opts.cursor)
  elseif #lines > 0 then
    pcall(vim.api.nvim_win_set_cursor, win, { #lines, 0 })
  end
  if opts.insert ~= false then
    vim.cmd(#lines > 0 and not opts.cursor and "startinsert!" or "startinsert")
  end
  return buf, win
end

function M.select(items, opts, cb)
  vim.ui.select(items, opts, function(item, idx)
    if item then
      cb(item, idx)
    end
  end)
end

return M
