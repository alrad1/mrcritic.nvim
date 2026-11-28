local M = {}

M.version = "0.1.0"

function M.setup(opts)
  require("mrcritic.config").setup(opts)
  -- saved defaults from the settings panel (:MRCritic settings, key `s`) override setup()
  require("mrcritic.settings").apply_saved()
  require("mrcritic.keymaps").apply_global()
end

-- :MRCritic entry point (also usable from Lua: require("mrcritic").command("files"))
function M.command(args)
  require("mrcritic.commands").run({ args = args or "" })
end

function M.open(ref)
  require("mrcritic.review").open(ref)
end

-- For statuslines, e.g. lualine: { require("mrcritic").status }
function M.status()
  return require("mrcritic.review").status()
end

function M.session()
  return require("mrcritic.review").session
end

return M
