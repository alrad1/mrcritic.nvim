# Demo tape for assets/demo.gif — run from the repository root:
#
#   rm -rf ~/.cache/mrcritic-demo/data           # clean slate: drafts AND the AI cache
#   nvim --headless -u NONE -l assets/warmup.lua  # rewarm the cache (~25s, one agent run)
#   vhs < demo.tape
#
# The full wipe matters: accepted findings are persisted in the AI cache, so a
# partial reset leaves the demo in a state where `]a` cannot jump to them.
#
# Requires: gh authenticated and demo deps installed once
# (nvim --headless -u assets/demo_init.lua "+Lazy! sync" +qa).
#
# Waits synchronize on screen content, so variable gh/AI latency does not
# desynchronize the script; if something genuinely breaks, the Wait times
# out and the recording aborts instead of producing a garbage GIF.
Output assets/demo.gif

Set Shell zsh
Set FontSize 16
Set Width 1300
Set Height 850
Set Padding 12
Set TypingSpeed 50ms
Set Framerate 24
Set Theme "Catppuccin Mocha"

Hide
Type "nvim -u assets/demo_init.lua"
Enter
Show
Wait+Screen /No Name/
Sleep 1500ms

# PR list with description preview
Type ":MRCritic"
Enter
Wait+Screen /PRs . alrad1/
Sleep 2500ms

# open PR #2 → file picker
Enter
Wait+Screen /reviewed, . left/
Sleep 1500ms

# filter to util.lua (deterministic regardless of API ordering) and open it:
# split diff, an AI recommendation is already inline
Type "util"
Sleep 1500ms
Enter
Wait+Screen /mark reviewed/
Sleep 2500ms

# jump to an AI finding, accept it into a draft.
# (several findings can share a line — then a selection menu appears instead of the
# editor; typing 1+Enter picks the first, and in the already-open editor the same keys
# are a harmless count+cursor-move in normal mode — both branches converge)
Type "]a"
Sleep 1500ms
Type "a"
Sleep 2s
Type "1"
Enter
Wait+Screen /save = keep/
Sleep 2s
Escape
Type ":w"
Enter
Sleep 2s

# search to the write_file hunk, leave a manual comment
Type "/in one go"
Enter
Sleep 1500ms
Type "c"
Wait+Screen /Comment lua/
Sleep 500ms
Type "losing the atomic write here — a kill mid-write leaves a truncated file"
Sleep 400ms
Escape
Type ":w"
Enter
Sleep 2s

# next file: state.lua — accept the rm -rf finding
Type "]f"
Sleep 2500ms
Type "]a"
Sleep 1500ms
Type "a"
Sleep 2s
Type "1"
Enter
Wait+Screen /save = keep/
Sleep 2s
Escape
Type ":w"
Enter
Sleep 2s

# AI summary: risk assessment, TL;DR, reading order
Type "gs"
Wait+Screen /Risk/
Sleep 4s
Type "q"
Sleep 800ms

# file picker: progress, draft and AI icons (<C-c> closes telescope from insert mode)
Type "f"
Wait+Screen /reviewed, . left/
Sleep 2500ms
Ctrl+C
Sleep 1200ms

# submit: pick the event, the summary editor explains the rules — then cancel
Type "S"
Wait+Screen /will be sent/
Sleep 1500ms
Type "1"
Enter
Wait+Screen /:w send/
Sleep 3s
Escape
Type "q"
Sleep 2s
