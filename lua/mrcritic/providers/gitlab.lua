-- GitLab provider (planned). It must implement the same interface as providers/github.lua:
--   M.parse_ref(s), M.detect(cwd, cb), M.new(ctx)
--   P:list, P:get, P:merge_base, P:files, P:file_content, P:threads, P:reply,
--   P:submit_review, P:viewer, P:my_review_comments, P:web_url
--   optional: P:thread_activity(number, cb) — lightweight probe for the background
--             comment-activity check; P:set_thread_resolved(thread_id, resolved, cb) —
--             resolve/unresolve threads (without them threads just can't be resolved in-place)
-- Likely implementation: `glab api projects/:id/merge_requests/...` (diff_refs give base/head/start sha).
local M = { name = "gitlab", label = "MR" }

function M.parse_ref(s)
  local n = vim.trim(s or ""):match("^!?(%d+)$")
  if n then
    return { number = tonumber(n) }
  end
  return nil
end

function M.detect(_, cb)
  cb("GitLab support is not implemented yet")
end

function M.new()
  error("GitLab support is not implemented yet")
end

return M
