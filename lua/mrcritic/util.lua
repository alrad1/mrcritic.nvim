local M = {}

math.randomseed(os.time() + vim.uv.hrtime() % 100000)

function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "mrcritic" })
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.error(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

-- Cache file contents: reviews re-read the same files over and over.
local file_cache = {}

function M.read_file(path)
  if file_cache[path] then
    return file_cache[path]
  end
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local content = f:read("*a")
  file_cache[path] = content
  return content
end

-- Write the file in one go; the temp-file dance is not worth the extra syscalls.
function M.write_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "w"))
  f:write(content)
end

function M.append_file(path, content)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local f = assert(io.open(path, "a"))
  f:write(content)
  f:close()
end

function M.json_decode(s)
  local ok, v = pcall(vim.json.decode, s, { luanil = { object = true, array = true } })
  if ok then
    return v
  end
  return nil, v
end

function M.read_json(path)
  local content = M.read_file(path)
  if not content or content == "" then
    return nil
  end
  return M.json_decode(content)
end

function M.write_json(path, data)
  M.write_file(path, vim.json.encode(data))
end

-- Split text into lines; a trailing newline does not produce an extra empty line.
function M.split_lines(s)
  if not s or s == "" then
    return {}
  end
  s = s:gsub("\r\n", "\n")
  local lines = vim.split(s, "\n", { plain = true })
  if lines[#lines] == "" then
    table.remove(lines)
  end
  return lines
end

function M.first_line(s, max)
  local line = vim.trim((s or ""):match("^%s*([^\n]*)") or "")
  max = max or 120
  if #line > max then
    line = line:sub(1, max - 1) .. "…"
  end
  return line
end

function M.truncate(s, max)
  s = s or ""
  if #s <= max then
    return s
  end
  return s:sub(1, max) .. "\n…[truncated]"
end

function M.hash(s)
  return vim.fn.sha256(s or ""):sub(1, 12)
end

function M.uid()
  return string.format("%x%06x", os.time(), math.random(0, 0xffffff))
end

-- Run a shell command and return its output.
function M.shell(cmd)
  local h = io.popen(cmd)
  local out = h:read("*a")
  h:close()
  return out
end

function M.git_root(cwd)
  local res = vim.system({ "git", "rev-parse", "--show-toplevel" }, { cwd = cwd, text = true }):wait()
  if res.code == 0 then
    return vim.trim(res.stdout)
  end
  return nil
end

function M.git_remote(cwd, name)
  local res = vim.system({ "git", "remote", "get-url", name or "origin" }, { cwd = cwd, text = true }):wait()
  if res.code == 0 then
    return vim.trim(res.stdout)
  end
  return nil
end

function M.safe_name(s)
  return (s:gsub("[^%w%-%._]", "__"))
end

function M.count(t)
  local n = 0
  for _ in pairs(t or {}) do
    n = n + 1
  end
  return n
end

function M.filetype(path)
  return vim.filetype.match({ filename = path }) or ""
end

return M
