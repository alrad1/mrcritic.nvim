-- Minimal Neovim config used to record the demo GIF (assets/demo.gif) with vhs.
-- Not needed to use the plugin — see README.md for installation instructions.
--
-- Everything (lazy.nvim, telescope, review data) lives in ~/.cache/mrcritic-demo
-- so the recording never touches real user state.

local root = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h")
local base = vim.fn.expand("~/.cache/mrcritic-demo")
local lazypath = base .. "/lazy.nvim"
if not (vim.uv or vim.loop).fs_stat(lazypath) then
  vim.fn.system({
    "git",
    "clone",
    "--filter=blob:none",
    "--branch=stable",
    "https://github.com/folke/lazy.nvim.git",
    lazypath,
  })
end
vim.opt.rtp:prepend(lazypath)

vim.opt.signcolumn = "yes"
vim.opt.termguicolors = true
vim.opt.shortmess:append("I")
-- never block on hit-enter: long echo messages would otherwise eat the typed keys
pcall(function()
  vim.opt.messagesopt = "history:500,wait:0"
end)
vim.cmd.colorscheme("habamax")

require("lazy").setup({
  { "nvim-telescope/telescope.nvim", dependencies = { "nvim-lua/plenary.nvim" } },
  -- the plugin itself, loaded from this repository (lazy.nvim resets the runtimepath,
  -- so a plain rtp:prepend would be wiped)
  { "alrad1/mrcritic.nvim", dir = root },
}, {
  root = base .. "/plugins",
  change_detection = { enabled = false },
  checker = { enabled = false },
})

require("mrcritic").setup({
  data_dir = base .. "/data",
  ai = {
    enabled = true,
    agent = "pi",
    summary_language = "English",
    comment_language = "English",
  },
})
