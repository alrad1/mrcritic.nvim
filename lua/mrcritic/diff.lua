-- Unified-diff patch parsing: hunks, commentable lines, annotated diff for AI agents.
local M = {}

---@class mrcritic.DiffLine
---@field kind "+"|"-"|" "
---@field text string
---@field old? integer
---@field new? integer

---@param patch string|nil
---@return table[] hunks
function M.parse_patch(patch)
  local hunks = {}
  if not patch or patch == "" then
    return hunks
  end
  local h, old_ln, new_ln
  for _, raw in ipairs(vim.split(patch, "\n", { plain = true })) do
    local a, b, c, d = raw:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    if a then
      h = {
        old_start = tonumber(a),
        old_count = b == "" and 1 or tonumber(b),
        new_start = tonumber(c),
        new_count = d == "" and 1 or tonumber(d),
        header = raw,
        lines = {},
      }
      hunks[#hunks + 1] = h
      old_ln, new_ln = h.old_start, h.new_start
    elseif h then
      local kind, text = raw:sub(1, 1), raw:sub(2)
      if kind == "+" then
        h.lines[#h.lines + 1] = { kind = "+", text = text, new = new_ln }
        new_ln = new_ln + 1
      elseif kind == "-" then
        h.lines[#h.lines + 1] = { kind = "-", text = text, old = old_ln }
        old_ln = old_ln + 1
      elseif kind == " " then
        h.lines[#h.lines + 1] = { kind = " ", text = text, old = old_ln, new = new_ln }
        old_ln, new_ln = old_ln + 1, new_ln + 1
      end
      -- "\ No newline at end of file" and empty trailing lines are ignored
    end
  end
  return hunks
end

-- GitHub only accepts review comments on lines that are part of the diff hunks.
---@return { RIGHT: table<integer, boolean>, LEFT: table<integer, boolean> }
function M.commentable(hunks)
  local res = { RIGHT = {}, LEFT = {} }
  for _, h in ipairs(hunks) do
    for _, l in ipairs(h.lines) do
      if l.new then
        res.RIGHT[l.new] = true
      end
      if l.old and l.kind ~= "+" then
        res.LEFT[l.old] = true
      end
    end
  end
  return res
end

function M.is_commentable(file, side, line)
  return file.commentable and file.commentable[side] and file.commentable[side][line] == true
end

function M.nearest_commentable(file, side, line, max_dist)
  for d = 0, max_dist or 3 do
    if M.is_commentable(file, side, line - d) then
      return line - d
    end
    if M.is_commentable(file, side, line + d) then
      return line + d
    end
  end
  return nil
end

-- Line on the other side that corresponds to an UNCHANGED line `line` of `side`; nil for added/removed lines.
function M.counterpart(file, side, line)
  local key, other = "new", "old"
  if side == "LEFT" then
    key, other = "old", "new"
  end
  local delta = 0
  for _, h in ipairs(file.hunks or {}) do
    local start = side == "LEFT" and h.old_start or h.new_start
    local count = side == "LEFT" and h.old_count or h.new_count
    local ostart = side == "LEFT" and h.new_start or h.old_start
    local ocount = side == "LEFT" and h.new_count or h.old_count
    -- a zero-count range "-0,0" / "+0,0" starts after line `start`
    local first = count == 0 and start + 1 or start
    if line < first then
      break
    end
    if line < first + count then
      for _, l in ipairs(h.lines) do
        if l[key] == line then
          return l.kind == " " and l[other] or nil
        end
      end
      return nil
    end
    local oend = (ocount == 0 and ostart + 1 or ostart) + ocount
    delta = oend - (first + count)
  end
  return line + delta
end

-- Changed (added/removed) line numbers per side; used for navigation and AI context.
function M.changed_lines(hunks)
  local res = { RIGHT = {}, LEFT = {} }
  for _, h in ipairs(hunks) do
    for _, l in ipairs(h.lines) do
      if l.kind == "+" then
        res.RIGHT[#res.RIGHT + 1] = l.new
      elseif l.kind == "-" then
        res.LEFT[#res.LEFT + 1] = l.old
      end
    end
  end
  return res
end

-- Interleaved single-buffer rendering of a file diff ("unified" view): the HEAD content with removed
-- lines spliced in as real lines at their patch positions, so the cursor can rest on them and every
-- line keeps a stable identity.
-- Returns:
--   lines  — buffer lines
--   map    — bufline -> { kind = "context"|"added"|"removed", new?, old? }
--            (`new` is the HEAD file line for context/added, `old` the BASE file line for removed;
--            unchanged lines outside hunks carry only `new`)
--   rpos   — HEAD file line -> bufline (inverse map; every new-file line appears exactly once)
--   lpos   — BASE file line -> bufline (for removed lines)
--   near   — bufline -> true when the line is changed or within `radius` lines of a change
---@param file table  file entry with parsed hunks
---@param head_lines string[]
---@param base_lines string[]
---@param radius? integer  context radius for `near` (default 3)
function M.interleave(file, head_lines, base_lines, radius)
  radius = radius or 3
  local lines, map, rpos, lpos = {}, {}, {}, {}
  local function emit(text, entry)
    lines[#lines + 1] = text
    map[#lines] = entry
    if entry.new then
      rpos[entry.new] = #lines
    end
    if entry.kind == "removed" and entry.old then
      lpos[entry.old] = #lines
    end
  end
  local pos = 1 -- next un-emitted HEAD file line
  for _, h in ipairs(file.hunks or {}) do
    -- fill unchanged lines up to where the hunk sits in the new file; a hunk that starts with
    -- removals has no new-line anchor of its own, and a zero-count range points at the line
    -- before the splice point (`+3,0` = after line 3)
    local anchor = h.new_count == 0 and (h.new_start + 1) or h.new_start
    while pos < anchor do
      emit(head_lines[pos] or "", { kind = "context", new = pos })
      pos = pos + 1
    end
    for _, l in ipairs(h.lines) do
      if l.kind == "-" then
        emit(base_lines[l.old] or "", { kind = "removed", old = l.old })
      else
        while pos < l.new do
          emit(head_lines[pos] or "", { kind = "context", new = pos })
          pos = pos + 1
        end
        emit(head_lines[l.new] or "", { kind = l.kind == "+" and "added" or "context", new = l.new, old = l.old })
        pos = l.new + 1
      end
    end
  end
  while pos <= #head_lines do
    emit(head_lines[pos], { kind = "context", new = pos })
    pos = pos + 1
  end
  -- changed lines and their neighborhood stay unfolded / get highlighted
  local near = {}
  for i, e in ipairs(map) do
    if e.kind ~= "context" then
      for k = math.max(1, i - radius), math.min(#map, i + radius) do
        near[k] = true
      end
    end
  end
  return lines, map, rpos, lpos, near
end

-- Diff lines around `line` on `side`, prefixed with +/-/space. Used as code context in the learning journal.
function M.snippet(file, side, line, radius)
  radius = radius or 3
  local out = {}
  local key = side == "LEFT" and "old" or "new"
  for _, h in ipairs(file.hunks or {}) do
    -- take the contiguous slice of the hunk between the first and the last line inside the window,
    -- so interleaved lines of the other side are kept too
    local first, last
    for i, l in ipairs(h.lines) do
      local n = l[key]
      if n and n >= line - radius and n <= line + radius then
        first = first or i
        last = i
      end
    end
    if first then
      -- include the lines of the other side that were replaced right before the window
      local other = side == "LEFT" and "+" or "-"
      while first > 1 and h.lines[first - 1].kind == other do
        first = first - 1
      end
      for i = first, last do
        out[#out + 1] = h.lines[i].kind .. h.lines[i].text
      end
    end
  end
  return table.concat(out, "\n")
end

-- Diff of one file with explicit line numbers so an LLM never has to count lines itself:
--   R<n>  = line n in the new version (side RIGHT)
--   L<n>  = line n in the old version (side LEFT, removed lines)
function M.annotate(file)
  local out = {}
  local title = string.format(
    "### %s (%s, +%d -%d)",
    file.path,
    file.status or "modified",
    file.additions or 0,
    file.deletions or 0
  )
  if file.old_path and file.old_path ~= file.path then
    title = title .. " renamed from " .. file.old_path
  end
  out[#out + 1] = title
  if not file.hunks or #file.hunks == 0 then
    out[#out + 1] = "(no textual diff: binary, too large or pure rename)"
    return out
  end
  for _, h in ipairs(file.hunks) do
    out[#out + 1] = h.header
    for _, l in ipairs(h.lines) do
      if l.kind == "+" then
        out[#out + 1] = string.format("R%-5d+ %s", l.new, l.text)
      elseif l.kind == "-" then
        out[#out + 1] = string.format("L%-5d- %s", l.old, l.text)
      else
        out[#out + 1] = string.format("R%-5d  %s", l.new, l.text)
      end
    end
  end
  return out
end

local function ignored(path, patterns)
  for _, p in ipairs(patterns or {}) do
    if path:match(p) then
      return true
    end
  end
  return false
end

-- Annotated diff of the whole MR, bounded by max_chars.
---@return string text, string[] included, string[] omitted
function M.build_input(files, opts)
  opts = opts or {}
  local max_chars = opts.max_chars or 150000
  local parts, included, omitted, used = {}, {}, {}, 0
  for _, f in ipairs(files) do
    if ignored(f.path, opts.ignore) then
      omitted[#omitted + 1] = f.path .. " (ignored)"
    else
      local block = table.concat(M.annotate(f), "\n")
      if used + #block > max_chars then
        omitted[#omitted + 1] = f.path .. " (size limit)"
      else
        parts[#parts + 1] = block
        included[#included + 1] = f.path
        used = used + #block
      end
    end
  end
  return table.concat(parts, "\n\n"), included, omitted
end

return M
