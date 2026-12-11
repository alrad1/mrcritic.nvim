local util = require("mrcritic.util")

local M = {}

local function R()
  return require("mrcritic.review")
end
local function P()
  return require("mrcritic.picker")
end
local function AI()
  return require("mrcritic.ai")
end
local function MEM()
  return require("mrcritic.ai.memory")
end

M.subcommands = {
  list = function(args)
    P().mrs({ search = table.concat(args, " ") })
  end,
  -- local review: uncommitted worktree changes or the branch diff, no pushing involved.
  -- `:MRCritic local` picks the sensible target itself (dirty worktree → worktree, clean → branch).
  ["local"] = function(args)
    local cwd = vim.fn.getcwd()
    local root = util.git_root(cwd)
    if not root then
      util.error("Not a git repository: " .. cwd)
      return
    end
    require("mrcritic.providers").resolve(root, { provider = "local" }, function(err, prov)
      if err then
        util.error(err)
        return
      end
      local sub = args[1]
      local function open(number)
        R().open({ number = number, repo = prov.repo, provider = "local" })
      end
      if sub == "worktree" then
        open(require("mrcritic.providers.local").TARGET.worktree)
      elseif sub == "branch" then
        open(require("mrcritic.providers.local").TARGET.branch)
      elseif sub == "list" then
        P().mrs({ provider = "local" })
      else
        prov:auto_target(function(aerr, number)
          if aerr then
            util.warn(aerr .. " (try `:MRCritic local list`)")
            return
          end
          open(number)
        end)
      end
    end)
  end,
  open = function(args)
    if not args[1] then
      P().mrs()
      return
    end
    R().open(args[1])
  end,
  files = function()
    P().files()
  end,
  threads = function()
    P().threads()
  end,
  pending = function()
    P().pending()
  end,
  findings = function()
    P().findings()
  end,
  reviewed = function()
    R().toggle_reviewed()
  end,
  progress = function()
    R().show_progress()
  end,
  summary = function()
    AI().show_summary()
  end,
  info = function()
    R().info()
  end,
  submit = function(args)
    R().submit(args[1])
  end,
  refresh = function()
    R().refresh()
  end,
  settings = function()
    require("mrcritic.settings").open()
  end,
  close = function()
    R().close()
  end,
  help = function()
    require("mrcritic.keymaps").help()
  end,
  ai = function(args)
    local sub = args[1] or "status"
    if sub == "summary" then
      AI().summary(nil, { show = true })
    elseif sub == "review" then
      AI().review()
    elseif sub == "cancel" then
      AI().cancel()
    elseif sub == "log" then
      AI().show_log()
    elseif sub == "status" then
      local st = AI().status()
      util.notify(st ~= "" and st or ("AI: idle (" .. require("mrcritic.ai.agent").label() .. ")"))
    elseif sub == "use" then
      local cfg = require("mrcritic.config").get().ai
      local name = args[2]
      if not name or not cfg.agents[name] then
        local names = vim.tbl_keys(cfg.agents)
        table.sort(names)
        util.error("Unknown agent '" .. tostring(name) .. "'. Available: " .. table.concat(names, ", "))
        return
      end
      cfg.agent = name
      pcall(function()
        require("mrcritic.view").update_winbar()
      end)
      util.notify("AI agent: " .. require("mrcritic.ai.agent").label(name))
    else
      util.error("Unknown: ai " .. sub)
    end
  end,
  learn = function(args)
    local sub = args[1] or "stats"
    if sub == "import" then
      -- :MRCritic learn import [repo|all] [limit]
      local scope, limit = "repo", 30
      for _, a in ipairs(vim.list_slice(args, 2)) do
        if tonumber(a) then
          limit = tonumber(a)
        elseif a == "all" or a == "repo" then
          scope = a
        end
      end
      MEM().import({ scope = scope, limit = limit })
    elseif sub == "distill" then
      MEM().distill()
    elseif sub == "rules" then
      MEM().open_rules()
    elseif sub == "stats" then
      MEM().stats()
    else
      util.error("Unknown: learn " .. sub)
    end
  end,
}

local COMPLETIONS = {
  ai = { "summary", "review", "cancel", "log", "status", "use" },
  learn = { "import", "distill", "rules", "stats" },
  submit = { "comment", "approve", "request_changes" },
  ["local"] = { "worktree", "branch", "list" },
}

-- `:MRCritic` / <leader>mr: with an open review outside its tab — go back to it (files picker if the tab
-- is gone); otherwise (no review, or already in the review tab) — the MR list. With an open review it also
-- checks whether the MR moved upstream (new commits / merged / closed) and warns if it did.
function M.home()
  local s = R().session
  if s then
    R().check_updates()
    local in_tab = s.tab and vim.api.nvim_tabpage_is_valid(s.tab) and vim.api.nvim_get_current_tabpage() == s.tab
    if not in_tab then
      if s.tab and vim.api.nvim_tabpage_is_valid(s.tab) then
        vim.api.nvim_set_current_tabpage(s.tab)
      else
        P().files()
      end
      return
    end
  end
  P().mrs()
end

function M.run(opts)
  local args = vim.split(vim.trim(opts.args or ""), "%s+", { trimempty = true })
  local sub = table.remove(args, 1)
  if not sub then
    M.home()
    return
  end
  local fn = M.subcommands[sub]
  if fn then
    fn(args)
    return
  end
  -- :MRCritic 123 / owner/repo#123 / URL
  R().open(sub)
end

function M.complete(arglead, cmdline)
  local args = vim.split(cmdline, "%s+", { trimempty = true })
  local n = #args + (cmdline:match("%s$") and 1 or 0)
  local candidates = {}
  if n <= 2 then
    candidates = vim.tbl_keys(M.subcommands)
    table.sort(candidates)
  elseif n == 3 then
    candidates = COMPLETIONS[args[2]] or {}
  elseif n == 4 and args[2] == "learn" and args[3] == "import" then
    candidates = { "repo", "all" }
  elseif n == 4 and args[2] == "ai" and args[3] == "use" then
    candidates = vim.tbl_keys(require("mrcritic.config").get().ai.agents)
    table.sort(candidates)
  end
  return vim.tbl_filter(function(c)
    return vim.startswith(c, arglead)
  end, candidates)
end

return M
