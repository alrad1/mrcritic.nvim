local job = require("mrcritic.job")
local M = {}

function M.run(self, args, opts, cb)
  opts = opts or {}
  opts.cwd = self.root
  return job.run(vim.list_extend({ "git" }, args), opts, cb)
end

function M.rev_parse(self, ref, cb)
  M.run(self, { "rev-parse", "--verify", "--quiet", ref }, nil, function(err, out)
    if err then
      cb(nil, nil) -- missing ref is normal control flow here, not an error
      return
    end
    cb(nil, vim.trim(out))
  end)
end

return M
