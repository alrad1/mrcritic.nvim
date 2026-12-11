local util = require("mrcritic.util")
local M = {}

-- Pure renderer, unit-tested.
---@param opts { round: integer, event: string, target: string, summary?: string,
---              carry: table[], fresh: table[] }
function M.render(opts)
  local lines = {
    string.format("# Review feedback · round %d · %s", opts.round, opts.target),
    "",
    string.format(
      "Verdict: **%s**. Line numbers refer to the reviewed snapshot (or the base version where marked [removed]); the working tree may have changed since. Address every item below, then reply with a short summary of what you changed.",
      opts.event
    ),
    "",
  }
  local n = 0
  local function emit(items, carried)
    for _, c in ipairs(items) do
      n = n + 1
      local range = c.start_line and c.start_line < c.line and string.format("%d-%d", c.start_line, c.line)
        or tostring(c.line)
      local header = string.format(
        "### %d. `%s:%s`%s%s%s",
        n,
        c.path,
        range,
        c.side == "LEFT" and " [removed line]" or "",
        carried and string.format(" (round %s)", c.round or "?") or "",
        c._outdated and " (line approximate — the code around it changed)" or ""
      )
      lines[#lines + 1] = header
      if c.context and c.context ~= "" then
        lines[#lines + 1] = "```"
        vim.list_extend(lines, util.split_lines(c.context))
        lines[#lines + 1] = "```"
      end
      vim.list_extend(lines, util.split_lines(c.body or ""))
      lines[#lines + 1] = ""
    end
  end
  if #opts.carry > 0 then
    lines[#lines + 1] = string.format("## Carried over — still open from previous rounds (%d)", #opts.carry)
    lines[#lines + 1] = ""
    emit(opts.carry, true)
  end
  if #opts.fresh > 0 then
    lines[#lines + 1] = string.format("## New comments (%d)", #opts.fresh)
    lines[#lines + 1] = ""
    emit(opts.fresh)
  end
  if opts.summary and vim.trim(opts.summary) ~= "" then
    lines[#lines + 1] = "## Summary"
    lines[#lines + 1] = ""
    vim.list_extend(lines, util.split_lines(opts.summary))
    lines[#lines + 1] = ""
  end
  return table.concat(lines, "\n")
end

return M
