# Run jcode inside the bwrap sandbox by default.
#
# The daemon runs the tools, and jcode spawns that daemon from whichever client
# starts first, so "sandboxed sessions" only holds if every entry point starts
# inside the sandbox. This makes that the default and the unsandboxed CLI the
# explicit exception:
#
#   jcode                       # same as jcode-sandbox
#   JCODE_HOST=1 jcode ...      # host level: dotfiles, systemd, package work
#   JCODE_HOST=1 jcode update   # updates only work outside the sandbox
#
# The sandbox refuses a working directory outside ~/Dev instead of running
# unconfined, so start sessions from the workspace. Why this exists, and what
# the sandbox does and does not buy, is in the README.
function jcode --description 'jcode, sandboxed unless JCODE_HOST=1'
  if set -q JCODE_HOST; and test "$JCODE_HOST" = 1
    command jcode $argv
  else
    command "$HOME/.local/bin/jcode-sandbox" $argv
  end
end
