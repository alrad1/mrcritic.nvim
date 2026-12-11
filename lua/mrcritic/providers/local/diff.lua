local diffmod = require("mrcritic.diff")
local git = require("mrcritic.providers.local.git").run
local M = {}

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
function M.parse(text)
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
      local old, new = line:match('^diff %-%-git (".-") (".-")$')
      if not old then
        old, new = line:match("^diff %-%-git (a/.*) (b/.*)$")
      end
      cur = {
        patch = {},
        adds = 0,
        dels = 0,
        old = old and strip_prefix(old, "a/"),
        new = new and strip_prefix(new, "b/"),
      }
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
function M.reanchor(comment, file)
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

-- Only the end anchor is verified. Do not invent a shifted multiline range:
-- collapse it to the confirmed line unless it stayed at the original position.
function M.move_anchor(comment, pos)
  if pos ~= comment.line then
    comment.start_line = nil
    comment.line = pos
  end
end

-- A session passes its PR metadata to pin every query to the same endpoints.
-- Omitting it is an explicit request to inspect the latest worktree/branch.
---@param snapshot? { base_sha?: string, head_sha?: string, base?: string, head?: string }
function M.files(self, number, cb, snapshot)
  local function load(err, ep)
    if err then
      cb(err)
      return
    end
    git(
      self,
      {
        "diff",
        "--find-renames",
        "--unified=3",
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        ep.base,
        ep.head,
      },
      nil,
      function(derr, out)
        if derr then
          cb("git diff failed: " .. derr)
          return
        end
        local patches = M.parse(out)
        -- NUL-delimited names are authoritative, including binary/mode-only files
        -- and names containing quotes, spaces or control characters.
        git(self, { "diff", "--find-renames", "--name-status", "-z", ep.base, ep.head }, nil, function(nerr, names)
          if nerr then
            cb("git diff names failed: " .. nerr)
            return
          end
          local fields = vim.split(names, "\0", { plain = true })
          local i, n = 1, 1
          while fields[i] and fields[i] ~= "" do
            local status, path = fields[i], fields[i + 1]
            local old
            i = i + 2
            if status:match("^[RC]") then
              old, path = path, fields[i]
              i = i + 1
            end
            local f = patches[n]
            if not f or not path then
              cb("git diff metadata does not match patches")
              return
            end
            f.path, f.old_path = path, old
            n = n + 1
          end
          if n - 1 ~= #patches then
            cb("git diff metadata does not match patches")
            return
          end
          cb(nil, patches)
        end)
      end
    )
  end
  if snapshot then
    load(nil, { base = snapshot.base_sha or snapshot.base, head = snapshot.head_sha or snapshot.head })
  else
    self:endpoints(number, load)
  end
end

return M
