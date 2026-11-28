if vim.g.loaded_mrcritic then
  return
end
vim.g.loaded_mrcritic = true

if vim.fn.has("nvim-0.10") ~= 1 then
  vim.notify("mrcritic.nvim requires Neovim >= 0.10", vim.log.levels.ERROR)
  return
end

vim.api.nvim_create_user_command("MRCritic", function(opts)
  require("mrcritic.commands").run(opts)
end, {
  nargs = "*",
  desc = "mrcritic: review merge/pull requests",
  complete = function(arglead, cmdline)
    return require("mrcritic.commands").complete(arglead, cmdline)
  end,
})

-- Default global keymaps (<leader>mr). setup() re-applies them with the user's config.
require("mrcritic.keymaps").apply_global()

vim.api.nvim_create_autocmd("VimLeavePre", {
  group = vim.api.nvim_create_augroup("mrcritic", { clear = true }),
  callback = function()
    local ok, review = pcall(require, "mrcritic.review")
    if ok then
      review.save()
    end
  end,
})
