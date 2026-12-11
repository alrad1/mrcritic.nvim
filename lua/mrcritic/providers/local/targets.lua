-- The single source of target identifiers, labels, titles and descriptions.
local M = { TARGET = { worktree = 1, branch = 2 } }

function M.describe(number, source)
  source = source or {}
  if number == M.TARGET.worktree then
    local base = source.head_commit and ("HEAD · " .. source.head_commit:sub(1, 7))
      or (source.base and "empty tree" or "HEAD")
    return {
      title = "Uncommitted changes (worktree, incl. untracked)",
      head_label = "worktree",
      base_label = base,
      body = table.concat({
        "Review of the uncommitted working tree — everything `git add -A` would capture,",
        "including untracked files, excluding gitignored ones.",
        "",
        "- BASE: `" .. base .. "`",
        "- HEAD: a snapshot of the current working tree",
        "",
        "Submitting copies the review feedback to the clipboard — paste it back to your coding agent.",
        "Open items from previous rounds are carried over into every new export until you resolve them (`gr`).",
      }, "\n"),
    }
  end
  if number == M.TARGET.branch then
    local head, base = source.branch or "HEAD", source.base_ref or "base"
    return {
      title = string.format("%s → %s (what the MR will be)", head, base),
      head_label = head,
      base_label = base,
      body = table.concat({
        "Review of the branch diff — what the merge request will look like.",
        "",
        "- BASE: merge-base of `" .. base .. "`",
        "- HEAD: `" .. head .. "`",
        "",
        "Submitting copies the review feedback to the clipboard.",
      }, "\n"),
    }
  end
  return nil
end

return M
