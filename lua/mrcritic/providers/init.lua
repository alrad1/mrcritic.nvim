local config = require("mrcritic.config")
local util = require("mrcritic.util")

local M = {}

-- Capability predicate used by sessions and UI; absent means hosted provider.
function M.is_local(provider)
  return provider ~= nil and provider.is_local == true
end

function M.get(name)
  return require("mrcritic.providers." .. name)
end

local function name_for(cwd, host)
  local name = config.get().provider
  if name ~= "auto" then
    return name
  end
  host = host or (require("mrcritic.providers.github").parse_remote(util.git_remote(cwd)))
  if host and host:find("gitlab", 1, true) then
    return "gitlab"
  end
  return "github"
end

-- Resolve a provider instance for the repository in `cwd`, or for an explicit ref like "owner/repo#12" / URL.
---@param cwd string
---@param ref? { repo?: string, host?: string }
---@param cb fun(err: string|nil, provider: table|nil)
function M.resolve(cwd, ref, cb)
  -- an explicit provider in the ref (e.g. "local") wins over config/auto-detection
  local mod = M.get((ref and ref.provider) or name_for(cwd, ref and ref.host))
  if ref and ref.repo then
    local ok, inst = pcall(mod.new, { repo = ref.repo, host = ref.host, cwd = cwd })
    if not ok then
      cb(tostring(inst))
      return
    end
    cb(nil, inst)
    return
  end
  mod.detect(cwd, cb)
end

function M.parse_ref(cwd, s)
  return M.get(name_for(cwd)).parse_ref(s) or require("mrcritic.providers.github").parse_ref(s)
end

return M
