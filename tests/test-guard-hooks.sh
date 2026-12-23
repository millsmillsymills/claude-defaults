#!/usr/bin/env bash
# Guard hooks must block the dangerous command and its trivial variants
# (flag reordering/splitting, refspecs, env-var prefixes) without blocking
# legitimate commands.
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

fail=0
fail_msg() {
  echo "FAIL: $1" >&2
  fail=$((fail + 1))
}

# Run a hook with a synthesized Bash tool-call; echo its exit code. A .py hook
# runs via its shebang (it is executable); .sh hooks run under bash.
hook_rc() {
  local hook="$1" cmd="$2"
  local runner=(bash "$hook")
  [ "${hook##*.}" = "py" ] && runner=("$hook")
  jq -nc --arg c "$cmd" '{tool_name:"Bash", tool_input:{command:$c}}' |
    "${runner[@]}" >/dev/null 2>&1
  echo $?
}

hook_stderr() { # hook cmd
  jq -nc --arg c "$2" '{tool_name:"Bash", tool_input:{command:$c}}' |
    "$1" 2>&1 >/dev/null
}

expect_block() { # hook cmd label
  [ "$(hook_rc "$1" "$2")" = "2" ] || fail_msg "$3: '$2' was allowed (expected block)"
}
expect_allow() { # hook cmd label
  [ "$(hook_rc "$1" "$2")" = "0" ] || fail_msg "$3: '$2' was blocked (expected allow)"
}

# === H2: block-rm-rf.py -- recursive+force in any flag arrangement ===
RMRF="hooks/block-rm-rf.py"
expect_block "$RMRF" 'rm -rf /tmp/foo' "rm-rf combined"
expect_block "$RMRF" 'rm -fr /tmp/foo' "rm-rf reversed flags"
expect_block "$RMRF" 'rm -r -f /tmp/foo' "rm-rf split flags"
expect_block "$RMRF" 'rm --recursive --force /tmp/foo' "rm-rf long options"
expect_block "$RMRF" 'rm -Rf /tmp/foo' "rm-rf capital R"
rmrf_message=$(hook_stderr "$RMRF" 'rm -rf /tmp/foo')
[[ "$rmrf_message" == *'Use `trash <path>` for recoverable deletion.'* ]] ||
  fail_msg "rm-rf rejection does not recommend recoverable deletion"
[[ "$rmrf_message" == *'stop and ask the user to choose a safe alternative.'* ]] ||
  fail_msg "rm-rf rejection does not stop when trash is unavailable"
[[ "$rmrf_message" != *'otherwise `rm -r`'* ]] ||
  fail_msg "rm-rf rejection recommends unguarded rm -r"
[[ "$rmrf_message" != *'find <path> -delete'* ]] ||
  fail_msg "rm-rf rejection recommends unguarded find -delete"
expect_allow "$RMRF" 'ls -la' "rm-rf benign ls"
expect_allow "$RMRF" 'rm file.txt' "rm-rf no flags"
expect_allow "$RMRF" 'rm -f file.txt' "rm-rf force only"
expect_allow "$RMRF" 'echo "rm -rf /tmp"' "rm-rf quoted literal"
# Recursive/force flags from unrelated commands must not combine (false positive).
expect_allow "$RMRF" 'cp -r src dst && rm -f tmp.txt' "rm-rf cp -r then rm -f"
expect_allow "$RMRF" 'ls -R dir; rm -f junk' "rm-rf ls -R then rm -f"
expect_allow "$RMRF" 'grep -r foo . && rm -f out' "rm-rf grep -r then rm -f"
expect_allow "$RMRF" 'rsync -r a b && rm -f c' "rm-rf rsync -r then rm -f"
expect_block "$RMRF" 'cp -r a b && rm -rf /tmp/x' "rm-rf real rm-rf after cp -r"
# Wrapper bypass: a payload inside bash -c must not slip past the guard.
expect_block "$RMRF" "bash -c 'rm -rf ./build'" "rm-rf wrapped in bash -c"
expect_block "$RMRF" "true;rm -rf ./build" "rm-rf after unspaced separator"
# Newline as the sole separator: shlex used to swallow it, hiding line 2 onward.
expect_block "$RMRF" $'echo hi\nrm -rf ./build' "rm-rf after newline"
expect_block "$RMRF" $'echo a\n\nrm -rf ./build' "rm-rf after blank line"
expect_block "$RMRF" $'echo a|\nrm -rf ./build' "rm-rf after pipe then newline"
# A launcher's own option argument used to stop the prefix skip at the flag, so
# the wrapped command went unscanned. `sudo` is backstopped by the Bash(sudo *)
# deny rule; `ionice`/`watch`/`script` are not.
expect_block "$RMRF" 'sudo -u root rm -rf /tmp/foo' "rm-rf behind sudo -u"
expect_block "$RMRF" 'doas -u root rm -rf /tmp/foo' "rm-rf behind doas -u"
expect_block "$RMRF" 'ionice -c3 rm -rf /tmp/foo' "rm-rf behind ionice -c3"
expect_block "$RMRF" 'ionice -c 3 -n 7 rm -rf /tmp/foo' "rm-rf behind ionice -c -n"
expect_block "$RMRF" 'watch rm -rf /tmp/foo' "rm-rf behind watch"
expect_block "$RMRF" 'watch -n 5 rm -rf /tmp/foo' "rm-rf behind watch -n"
expect_block "$RMRF" 'chronic rm -rf /tmp/foo' "rm-rf behind chronic"
expect_block "$RMRF" 'script -q /dev/null rm -rf /tmp/foo' "rm-rf behind script FILE"
expect_block "$RMRF" "script -c 'rm -rf /tmp/foo' /dev/null" "rm-rf inside script -c"
expect_allow "$RMRF" 'watch ls -la' "watch benign command"
expect_allow "$RMRF" 'sudo -u root ls' "sudo -u benign command"
expect_allow "$RMRF" 'script /tmp/typescript' "script with no wrapped command"
# find runs its -exec argv itself, mid-argv rather than at command position.
expect_block "$RMRF" 'find . -name node_modules -exec rm -rf {} +' "rm-rf via find -exec"
expect_block "$RMRF" 'find . -name x -execdir rm -rf {} +' "rm-rf via find -execdir"
expect_block "$RMRF" 'find . -name x -exec rm -rf {} \;' "rm-rf via find -exec semicolon"
expect_block "$RMRF" 'sudo find . -name x -exec rm -rf {} +' "rm-rf via find -exec behind sudo"
expect_allow "$RMRF" 'find . -name node_modules -print' "find without -exec"
expect_allow "$RMRF" 'find . -name x -exec ls -l {} +' "find -exec benign command"
# The -exec argv is re-quoted before re-scanning, so a shell wrapper inside it
# keeps its command string as one token.
expect_block "$RMRF" "find . -exec bash -c 'rm -rf /tmp/x' \\;" "rm-rf via find -exec bash -c"
expect_block "$RMRF" "find . -exec sh -c 'rm -rf \"\$1\"' _ {} \\;" "rm-rf via find -exec sh -c \$1"
expect_allow "$RMRF" 'find . -exec grep foo {} +' "find -exec grep benign"
expect_allow "$RMRF" "find . -exec sh -c 'grep foo \"\$1\"' _ {} \\;" "find -exec sh -c benign"
# watch hands its arguments to `sh -c` unless -x/--exec is given.
expect_block "$RMRF" "watch 'rm -rf /tmp/x'" "rm-rf inside quoted watch"
expect_block "$RMRF" "watch -n 5 'rm -rf /tmp/x'" "rm-rf inside quoted watch -n"
expect_allow "$RMRF" 'watch -n 5 git status' "watch -n benign command"
expect_allow "$RMRF" "watch 'ls -la'" "quoted watch benign command"
# script -c also comes bundled with other short flags or as --command=.
expect_block "$RMRF" "script -qc 'rm -rf /tmp/x' /dev/null" "rm-rf inside script -qc"
expect_block "$RMRF" "script --command='rm -rf /tmp/x' /dev/null" "rm-rf inside script --command="
expect_block "$RMRF" "script --command 'rm -rf /tmp/x' /dev/null" "rm-rf inside script --command"
expect_allow "$RMRF" "script -qc 'ls -la' /dev/null" "script -qc benign command"

# === H1: block-push-main.py -- remotes with digits/dots and refspec forms ===
PUSH="hooks/block-push-main.py"
expect_block "$PUSH" 'git push origin main' "push plain"
expect_block "$PUSH" 'git push origin master' "push master"
expect_block "$PUSH" 'git push origin2 main' "push numbered remote"
expect_block "$PUSH" 'git push origin HEAD:main' "push HEAD refspec"
expect_block "$PUSH" 'git push origin main:main' "push main:main"
expect_block "$PUSH" 'git push origin feature:main' "push feature into main"
# Flags between push and remote, fully-qualified refspecs, and force refspecs.
expect_block "$PUSH" 'git push -u origin main' "push -u set-upstream"
expect_block "$PUSH" 'git push --set-upstream origin main' "push --set-upstream"
expect_block "$PUSH" 'git push origin refs/heads/main' "push fully-qualified ref"
expect_block "$PUSH" 'git push origin HEAD:refs/heads/main' "push HEAD to qualified ref"
expect_block "$PUSH" 'git push origin +main' "push force refspec +main"
expect_block "$PUSH" 'git -C /repo push origin main' "push with git -C"
expect_block "$PUSH" 'cd x && git push -u origin main' "push -u after &&"
expect_allow "$PUSH" 'git push origin feature' "push feature branch"
expect_allow "$PUSH" 'git push origin main:feature' "push main into feature"
expect_allow "$PUSH" 'git push -u origin feature' "push -u feature branch"
expect_allow "$PUSH" 'git status' "push benign status"
# Wrapper bypass: a push to main inside bash -c must not slip past the guard.
expect_block "$PUSH" "bash -c 'git push origin main'" "push main wrapped in bash -c"
expect_block "$PUSH" $'echo x\ngit push origin main' "push main after newline"
expect_allow "$PUSH" $'echo x\ngit push origin feature' "push feature after newline ok"
expect_block "$PUSH" "watch -n 5 'git push origin main'" "push main inside quoted watch"
expect_allow "$PUSH" "watch -n 5 'git status'" "quoted watch git status ok"

# Substitutions: the body of $(...), backticks, <(...) and >(...) runs as a command.
expect_block "$RMRF" 'cat <(rm -rf ./build)' "rm-rf in process substitution"
expect_block "$RMRF" 'tee >(rm -rf ./build)' "rm-rf in output process substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo "$(rm -rf ./build)"' "rm-rf in quoted command substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo "`rm -rf ./build`"' "rm-rf in quoted backticks"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$PUSH" 'echo "$(git push origin main)"' "push main in quoted command substitution"
expect_block "$PUSH" 'cat <(git push origin main)' "push main in process substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" "echo \"\$(echo ')' ; rm -rf ./build)\"" "rm-rf after a quoted ) in a substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo "$(case x in x) rm -rf ./build;; esac)"' "rm-rf in a case arm in a substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo `rm -rf ./build`' "rm-rf in unquoted backticks"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$PUSH" "echo \"\$(echo ')' ; git push origin main)\"" "push main after a quoted ) in a substitution"
# A literal heredoc message or PR body that only mentions a command stays allowed.
expect_allow "$RMRF" $'git commit -m "$(cat <<\'EOF\'\nDocument why rm -rf ./build is blocked.\nEOF\n)"' "rm-rf mentioned in a heredoc commit message"
expect_allow "$RMRF" $'gh pr create --title t --body "$(cat <<\'EOF\'\nThe hook doesn\'t miss `rm -rf ./build` any more.\nEOF\n)"' "rm-rf code span in a heredoc PR body"
expect_allow "$PUSH" $'gh pr create --title t --body "$(cat <<\'EOF\'\ngit push origin main\nEOF\n)"' "push main line in a heredoc PR body"
expect_block "$RMRF" $'bash -c "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc run by bash -c"
expect_block "$RMRF" $'git commit -m "$(cat <<\'EOF\' | sh\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc piped to sh"
# Only the exact single-command shape is treated as text; anything that runs the body is scanned.
expect_block "$RMRF" $'git status; eval "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc passed to eval after git"
expect_block "$PUSH" $'git status; eval "$(cat <<\'EOF\'\ngit push origin main\nEOF\n)"' "push main in a heredoc passed to eval after git"
expect_block "$RMRF" $'git status && bash -c "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc run by bash -c after git"
expect_block "$RMRF" $'git status\ncat <<\'EOF\' > >(sh)\nrm -rf ./build\nEOF' "rm-rf in a heredoc redirected to a shell"
expect_block "$RMRF" $'git status; cat <<\'EOF\' \\\n| sh\nrm -rf ./build\nEOF' "rm-rf in a heredoc piped on a continuation line"
expect_block "$RMRF" $'git status; cat <<\'EOF\' > /tmp/x; sh /tmp/x\nrm -rf ./build\nEOF' "rm-rf in a heredoc written then run"
expect_block "$RMRF" $'git status; source <(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)' "rm-rf in a heredoc sourced after git"
expect_block "$RMRF" $'git commit -m "$(cat <<\'EOF\'\nmsg\nEOF\nrm -rf ./build\nEOF\n)"' "rm-rf after an early heredoc terminator"
expect_block "$RMRF" $'git commit -m "$(cat <<-\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a <<- heredoc"
expect_block "$RMRF" $'git -c "alias.x=sh -c" x "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc passed through a git -c alias"
expect_block "$RMRF" $'git x "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc passed to a git alias"
expect_block "$RMRF" $'gh x "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc passed to a gh alias"
expect_block "$RMRF" $'git -C . commit -m "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc after a git global option"
expect_allow "$RMRF" $'gh pr create --title t --body "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf mentioned in a heredoc PR body"
expect_allow "$RMRF" $'git commit -q -m "$(cat <<\'EOF\'\nWhy rm -rf ./build is blocked.\nEOF\n)"' "rm-rf mentioned in a heredoc commit with flags"
expect_block "$RMRF" $'git commit -m "$(cat <<\'EOF\'\nmsg\nEOF\n)" && rm -rf ./build' "rm-rf after a heredoc commit"
# A literal or escaped backtick must not shift which backticks pair up.
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo '"'"'`'"'"' `rm -rf ./build`' "rm-rf in backticks after a single-quoted backtick"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo "a\`b" `rm -rf ./build`' "rm-rf in backticks after an escaped backtick"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'echo '"'"'`'"'"' "`rm -rf ./build`"' "rm-rf in quoted backticks after a single-quoted backtick"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$PUSH" 'echo '"'"'`'"'"' `git push origin main`' "push main in backticks after a single-quoted backtick"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$RMRF" 'git commit -m '"'"'a `b`'"'"' `rm -rf ./build`' "rm-rf in backticks after a single-quoted code span"
expect_block "$RMRF" $'git commit -m x #\'\n`rm -rf ./build`\n\'' "rm-rf in backticks after a commented quote"
# Text that only mentions a command stays allowed in the common commit and PR shapes.
expect_allow "$RMRF" $'git add -A && git commit -m "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf line in a heredoc commit after git add"
expect_allow "$PUSH" $'git add -A && git commit -m "$(cat <<\'EOF\'\ngit push origin main\nEOF\n)"' "push main line in a heredoc commit after git add"
expect_allow "$RMRF" $'gh pr create --title "fix(cmdscan): scan" --body "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc PR body with a parenthesized title"
expect_allow "$RMRF" $'gh pr create --title \'fix: scan\' --body "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc PR body with a single-quoted title"
# shellcheck disable=SC2016 # backticks inside single quotes are literal
expect_allow "$RMRF" 'git commit -m '"'"'Block `rm -rf ./build` in hooks'"'"'' "rm-rf code span in a single-quoted commit message"
# shellcheck disable=SC2016 # backticks inside single quotes are literal
expect_allow "$PUSH" 'gh pr create --title t --body '"'"'Never `git push origin main`.'"'"'' "push main code span in a single-quoted PR body"
expect_block "$RMRF" $'git add "$(rm -rf ./build)" && git commit -m "$(cat <<\'EOF\'\nmsg\nEOF\n)"' "rm-rf in a substitution in git add before a heredoc commit"
expect_block "$RMRF" $'git add -A; rm -rf ./build && git commit -m "$(cat <<\'EOF\'\nmsg\nEOF\n)"' "rm-rf between git add and a heredoc commit"
expect_block "$RMRF" $'git add -A && bash -c "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc run by bash -c after git add"
expect_block "$RMRF" $'git -c x=y add -A && git commit -m "$(cat <<\'EOF\'\nrm -rf ./build\nEOF\n)"' "rm-rf in a heredoc commit after git add with global options"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_allow "$RMRF" 'echo "$(date)"' "rm-rf benign command substitution"
expect_allow "$RMRF" 'diff <(ls a) <(ls b)' "rm-rf benign process substitution"

# === H2: safety-block.py -- destructive commands, incl. wrapped payloads ===
SAFETY="hooks/safety-block.py"
expect_block "$SAFETY" 'rm -rf /Users/somebody' "safety combined root"
expect_block "$SAFETY" 'rm -r -f /Users/somebody' "safety split-flag root"
expect_block "$SAFETY" 'rm --recursive --force ~' "safety long-option home"
expect_block "$SAFETY" 'rm -rf /home/somebody' "safety linux home child"
expect_block "$SAFETY" 'rm -rf /root' "safety linux root home"
expect_allow "$SAFETY" 'rm -rf /tmp/scratch' "safety non-root path"
expect_allow "$SAFETY" 'echo "rm -rf /"' "safety quoted literal"
# Recursive flag + protected target from unrelated commands must not combine.
expect_allow "$SAFETY" 'cp -r /Users/x dst && rm -f junk' "safety cp -r home then rm -f"
expect_block "$SAFETY" 'cp -r a b && rm -rf /Users/x' "safety real rm-rf home after cp -r"
# Non-rm destructive classes.
expect_block "$SAFETY" 'dd if=/dev/zero of=/dev/disk0' "safety dd to disk"
expect_block "$SAFETY" 'mkfs.ext4 /dev/sda1' "safety mkfs"
expect_block "$SAFETY" 'chmod -R 777 ~' "safety chmod 777 home"
expect_block "$SAFETY" 'git push --force origin main' "safety force-push main"
expect_block "$SAFETY" 'git push --force-with-lease=refs/heads/prod:deadbeef origin HEAD:prod' "safety equals-form lease prod"
expect_block "$SAFETY" 'git push --force-with-lease=refs/heads/production:deadbeef origin HEAD:production' "safety equals-form lease production"
expect_block "$SAFETY" ':(){ :|:& };:' "safety fork bomb"
expect_block "$SAFETY" 'git push --force' "safety bare force-push (current branch)"
expect_allow "$SAFETY" 'dd if=in.img of=out.img' "safety dd to file"
expect_allow "$SAFETY" 'chmod 644 file.txt' "safety benign chmod"
expect_allow "$SAFETY" 'git push --force-with-lease origin feature' "safety force-push feature ok"
expect_allow "$SAFETY" 'git push --force-with-lease=refs/heads/feature:deadbeef origin HEAD:feature' "safety equals-form lease feature ok"
# The #2 bypass class: payloads hidden in bash -c / sh -c / eval must NOT slip past.
expect_block "$SAFETY" "bash -c 'rm -rf /'" "safety bash -c rm-rf"
expect_block "$SAFETY" "watch 'rm -rf /etc'" "safety rm-rf inside quoted watch"
expect_block "$SAFETY" "sh -c 'mkfs.ext4 /dev/sda'" "safety sh -c mkfs"
expect_block "$SAFETY" "eval 'dd if=/dev/zero of=/dev/disk2'" "safety eval dd"
expect_block "$SAFETY" "bash -c ':(){ :|:& };:'" "safety bash -c fork bomb"
expect_block "$SAFETY" 'cat <(rm -rf /etc)' "safety process substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$SAFETY" 'echo "$(rm -rf /etc)"' "safety quoted command substitution"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$SAFETY" 'echo '"'"'`'"'"' `rm -rf /etc`' "safety backticks after a single-quoted backtick"
# shellcheck disable=SC2016 # the hook must see the unexpanded substitution
expect_block "$SAFETY" 'echo "a\`b" `rm -rf /etc`' "safety backticks after an escaped backtick"
# shellcheck disable=SC2016 # backticks inside single quotes are literal
expect_allow "$SAFETY" 'git commit -m '"'"'Block `rm -rf /etc` in hooks'"'"'' "safety code span in a single-quoted commit message"
expect_allow "$SAFETY" $'git add -A && git commit -m "$(cat <<\'EOF\'\nrm -rf /etc\nEOF\n)"' "safety heredoc commit after git add"
# A quoted pattern that is only echoed (not executed) stays allowed even nested.
expect_allow "$SAFETY" "bash -c 'echo \"rm -rf /\"'" "safety bash -c echo literal"
# #52: combined short-flag wrappers (-lc/-ec/-xc/-ic) must not smuggle a payload.
expect_block "$SAFETY" "bash -lc 'rm -rf /'" "safety bash -lc rm-rf"
expect_block "$SAFETY" "sh -ec 'rm -rf ~'" "safety sh -ec rm-rf"
expect_block "$SAFETY" "bash -xc 'mkfs.ext4 /dev/sda'" "safety bash -xc mkfs"
# #142: the command flag need not be last in the bundle -- `-cl` is `-c -l`.
expect_block "$SAFETY" "bash -cl 'rm -rf /'" "safety bash -cl rm-rf"
expect_block "$SAFETY" "bash -cx 'mkfs.ext4 /dev/sda'" "safety bash -cx mkfs"
expect_block "$SAFETY" "bash -cl 'rm -rf /etc" "safety bash -cl unbalanced fallback"
# #146: a wrapper behind a launcher/env prefix must not hide the payload.
expect_block "$SAFETY" "env bash -c 'mkfs.ext4 /dev/sda'" "safety env bash -c mkfs"
expect_block "$SAFETY" "FOO=1 bash -c 'dd if=/dev/zero of=/dev/sda'" "safety env-assign bash -c dd"
expect_block "$SAFETY" "nohup bash -c 'rm -rf /etc'" "safety nohup bash -c rm-rf"
expect_block "$SAFETY" "timeout 5 bash -c 'rm -rf /etc'" "safety timeout bash -c rm-rf"
expect_block "$SAFETY" "env bash -c 'rm -rf /etc" "safety env bash -c unbalanced fallback"
expect_allow "$SAFETY" "bash -lc 'ls -la'" "safety bash -lc benign"
# Newline-separated destructive payloads must not slip past on line 2 onward.
expect_block "$SAFETY" $'echo hi\nrm -rf /Users/x' "safety rm-rf home after newline"
expect_block "$SAFETY" $'echo hi\nmkfs.ext4 /dev/sda' "safety mkfs after newline"
expect_block "$SAFETY" $'echo hi\ndd if=/dev/zero of=/dev/disk0' "safety dd after newline"
# #52: a `+refspec` is a force update even without -f; block protected targets.
expect_block "$SAFETY" 'git push origin +main' "safety +refspec force main"
expect_block "$SAFETY" 'git push origin +HEAD:master' "safety +refspec force master"
expect_allow "$SAFETY" 'git push origin +myfeature' "safety +refspec feature ok"
# #126: leading-path normalization -- /./, //, and /.// must not slip a
# protected target past the literal-prefix check.
expect_block "$SAFETY" 'rm -rf /./etc' "safety /./etc normalized"
expect_block "$SAFETY" 'rm -rf //etc' "safety //etc normalized"
expect_block "$SAFETY" 'rm -rf /.//etc' "safety /.//etc normalized"
expect_block "$SAFETY" 'rm -rf /etc/../usr' "safety /etc/../usr normalized"
# #126: globs whose literal prefix can expand to a protected root.
expect_block "$SAFETY" 'rm -rf /Users*' "safety /Users* glob"
expect_block "$SAFETY" 'rm -rf /Us*' "safety /Us* glob"
expect_block "$SAFETY" 'rm -rf /et*' "safety /et* glob"
expect_block "$SAFETY" 'rm -rf ~*' "safety ~* glob"
# #126: a glob that cannot reach a protected root must stay allowed.
expect_allow "$SAFETY" 'rm -rf /usr-mirror*' "safety /usr-mirror* allowed"
expect_allow "$SAFETY" 'rm -rf ./build/*' "safety ./build/* allowed"
expect_allow "$SAFETY" 'rm -rf /tmp/*' "safety /tmp/* allowed"
# #126: ${HOME} brace form alongside the $HOME form. The literal ${HOME} is the
# input under test -- it must reach the hook unexpanded, so single quotes are
# intentional here.
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf ${HOME}/projects' "safety \${HOME} brace form"
# #126: arg-taking launchers (timeout duration, timeout -k/-s, doas) must not
# hide the wrapped rm.
expect_block "$SAFETY" 'timeout 5 rm -rf /etc' "safety timeout rm-rf"
expect_block "$SAFETY" 'timeout -k 5 5 rm -rf /etc' "safety timeout -k rm-rf"
expect_block "$SAFETY" 'timeout -s TERM -k 5 5 rm -rf /etc' "safety timeout -s -k rm-rf"
expect_block "$SAFETY" 'timeout --signal=TERM 5 rm -rf /etc' "safety timeout --signal= rm-rf"
expect_block "$SAFETY" 'doas rm -rf /etc' "safety doas rm-rf"
expect_block "$SAFETY" 'nice -n 5 rm -rf /etc' "safety nice -n rm-rf"
# #126: launcher false positives -- a non-rm wrapped command stays allowed.
expect_allow "$SAFETY" 'timeout 5 echo hi' "safety timeout echo allowed"
expect_allow "$SAFETY" 'nice -n 5 make' "safety nice make allowed"
expect_allow "$SAFETY" 'echo x | xargs rm -f' "safety xargs rm -f allowed"
# #126 residual: brace expansion that reaches a protected root. The literal brace
# must reach the hook unexpanded, so single quotes are intentional.
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /{etc,usr}' "safety brace /{etc,usr}"
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /{e,u}*' "safety brace+glob /{e,u}*"
# shellcheck disable=SC2016
expect_allow "$SAFETY" 'rm -rf /tmp/{a,b}' "safety brace /tmp allowed"
# #126 residual: brace *sequences* ({a..b}) whose literal prefix only completes
# into a protected root must block; a sequence under /tmp stays allowed.
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /et{c..c}' "safety brace seq /et{c..c}"
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /Librar{y..y}' "safety brace seq /Librar{y..y}"
# shellcheck disable=SC2016
expect_allow "$SAFETY" 'rm -rf /tmp/{0..9}' "safety brace seq /tmp allowed"
# #126 residual: a comma list too large to fully expand must fail closed, not
# silently drop the protected alternative past the bound.
big=$(printf 'x%d,' {0..70})
# shellcheck disable=SC2016
expect_block "$SAFETY" "rm -rf /{${big}etc}" "safety brace overflow fails closed"
# #126 residual: tilde-user forms name a home dir the same as bare ~.
expect_block "$SAFETY" 'rm -rf ~root' "safety ~root"
expect_block "$SAFETY" 'rm -rf ~nobody' "safety ~nobody"
expect_block "$SAFETY" 'rm -rf ~root/.ssh' "safety ~root child"
expect_allow "$SAFETY" 'rm -rf ./tmp~backup' "safety trailing tilde allowed"
# #126 residual: chmod recursive flag and world-writable mode in one bundled token.
expect_block "$SAFETY" 'chmod -R777 ~' "safety chmod -R777 bundle"
expect_block "$SAFETY" 'chmod -R=777 /etc' "safety chmod -R=777 equals"
expect_block "$SAFETY" 'chmod -fR0777 ~' "safety chmod -fR0777 bundle"
expect_allow "$SAFETY" 'chmod -R755 ~' "safety chmod -R755 not world-writable"
# #137: symbolic chmod modes granting world (other) write, separate and bundled.
expect_block "$SAFETY" 'chmod -R a+rwx /etc' "safety chmod a+rwx symbolic"
expect_block "$SAFETY" 'chmod -R o+w /etc' "safety chmod o+w symbolic"
expect_block "$SAFETY" 'chmod -R =rwx /etc' "safety chmod =rwx symbolic"
expect_block "$SAFETY" 'chmod -R ugo+rwx ~' "safety chmod ugo+rwx symbolic"
expect_block "$SAFETY" 'chmod -Ra=rwx /etc' "safety chmod -Ra=rwx bundled symbolic"
# #137: symbolic modes that do NOT grant world-write stay allowed.
expect_allow "$SAFETY" 'chmod -R u+w /etc' "safety chmod u+w owner only"
expect_allow "$SAFETY" 'chmod -R g+w /etc' "safety chmod g+w group only"
expect_allow "$SAFETY" 'chmod -R o-w /etc' "safety chmod o-w removes write"
# #137: a clause with multiple ops still granting world-write must block.
expect_block "$SAFETY" 'chmod -R a-x+w /etc' "safety chmod a-x+w multi-op"
expect_block "$SAFETY" 'chmod -R o+w-x /etc' "safety chmod o+w-x multi-op"
expect_block "$SAFETY" 'chmod -R u-w,o-x+w /etc' "safety chmod multi-clause world"
expect_allow "$SAFETY" 'chmod -R u+w-x /etc' "safety chmod u+w-x owner only"
# #142: reference-copy clauses (`o=u`) copy a source's bits to other/all and may
# carry that source's write bit -- world-write grants this layer must model.
expect_block "$SAFETY" 'chmod -R o=u /etc' "safety chmod o=u ref-copy to other"
expect_block "$SAFETY" 'chmod -R a=g /etc' "safety chmod a=g ref-copy to all"
expect_block "$SAFETY" 'chmod -R o+u /etc' "safety chmod o+u ref-copy add"
# Multi-letter reference copies (BSD chmod) must also be modeled.
expect_block "$SAFETY" 'chmod -R o=ug /etc' "safety chmod o=ug multi-ref to other"
expect_block "$SAFETY" 'chmod -R o=gu /etc' "safety chmod o=gu multi-ref to other"
# A reference copy that does not reach other/all stays allowed (owner/group only).
expect_allow "$SAFETY" 'chmod -R u=g /etc' "safety chmod u=g owner from group"
expect_allow "$SAFETY" 'chmod -R g=u /etc' "safety chmod g=u group from owner"
expect_allow "$SAFETY" 'chmod -R o=o /etc' "safety chmod o=o self ref no grant"
# #148: BSD/macOS chmod accepts an op arg mixing reference and literal-perm
# letters (`o=uw`); the all-ref-or-all-perm regex matched neither alt and let
# the world-write bit through. Mixed forms granting other/all write must block.
expect_block "$SAFETY" 'chmod -R o=uw /etc' "safety chmod o=uw mixed ref+perm"
expect_block "$SAFETY" 'chmod -R o=gw /etc' "safety chmod o=gw mixed ref+perm"
expect_block "$SAFETY" 'chmod -R o=wu /etc' "safety chmod o=wu mixed perm+ref"
expect_block "$SAFETY" 'chmod -R a=uw /etc' "safety chmod a=uw mixed ref+perm all"
expect_block "$SAFETY" 'chmod -R o+uw /etc' "safety chmod o+uw mixed add"
# Mixed forms that do not reach other/all, or grant no write, stay allowed.
expect_allow "$SAFETY" 'chmod -R u=gx /etc' "safety chmod u=gx owner mixed no world"
expect_allow "$SAFETY" 'chmod -R o=rx /etc' "safety chmod o=rx other read/exec only"
# #137: nested braces whose only literal prefix is `/` still resolve to a root.
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /{etc,x{a..b}}' "safety nested brace /{etc,x{a..b}}"
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /{x{1..2},etc}' "safety nested brace /{x{1..2},etc}"
# shellcheck disable=SC2016
expect_allow "$SAFETY" 'rm -rf /tmp/{a,b{1..2}}' "safety nested brace /tmp allowed"
# #137: an enormous range must be bounded (no hang/OOM) and fail closed, not
# materialize the whole sequence. This case returns near-instantly if bounded.
# shellcheck disable=SC2016
expect_block "$SAFETY" 'rm -rf /tmp{1..100000000}' "safety huge range bounded fails closed"
# #140: an expansion exactly `limit` (256) alternatives wide is complete, not
# truncated, so a benign non-protected target stays allowed (no fail-closed).
# shellcheck disable=SC2016
expect_allow "$SAFETY" 'rm -rf /srv/{0..255}' "safety brace exactly-limit benign allowed"

# #52: a non-string command must fail open (exit 0), never crash with rc=1.
[ "$(
  jq -nc '{tool_name:"Bash", tool_input:{command:123}}' | "$SAFETY" >/dev/null 2>&1
  echo $?
)" = "0" ] ||
  fail_msg "safety: non-string command did not fail open (expected rc=0)"

# === #113/#114 bypass forms -- each was allowed (rc=0) before the hardening ===
# Path-qualified / launcher-prefixed rm hides the command behind a token.
expect_block "$SAFETY" '/bin/rm -rf /Users/x' "safety /bin/rm path-qualified"
expect_block "$SAFETY" 'command rm -rf /Users/x' "safety command rm prefix"
expect_block "$SAFETY" 'env rm -rf /Users/x' "safety env rm prefix"
# Unspaced separators hide the destructive command after them.
expect_block "$SAFETY" 'true;mkfs.ext4 /dev/sda' "safety unspaced ; mkfs"
expect_block "$SAFETY" 'echo ok&&mkfs.ext4 /dev/sda' "safety unspaced && mkfs"
# Narrow protected-path set: root glob and system dirs.
expect_block "$SAFETY" "bash -c 'rm -rf /*'" "safety bash -c rm-rf root glob"
expect_block "$SAFETY" 'rm -rf /etc' "safety rm-rf /etc"
expect_block "$SAFETY" 'rm -rf /usr/*' "safety rm-rf /usr glob"
safety_message=$(hook_stderr "$SAFETY" 'rm -rf /home')
[[ "$safety_message" == *'do not retry with another recursive deletion command.'* ]] ||
  fail_msg "safety rejection does not reject recursive deletion substitutes"
[[ "$safety_message" == *'ask the user to review the target.'* ]] ||
  fail_msg "safety rejection does not require protected-target review"
[[ "$safety_message" != *'delete a specific path'* ]] ||
  fail_msg "safety rejection invites deletion of a protected path"
# chmod recursive/mode normalization.
expect_block "$SAFETY" 'chmod -R 0777 ~' "safety chmod -R 0777 octal"
expect_block "$SAFETY" 'chmod --recursive 777 ~' "safety chmod --recursive long"
# Force-push false positive: a branch path ending in a protected name is fine.
expect_allow "$SAFETY" 'git push --force origin hotfix/prod' "safety force-push hotfix/prod ok"
# Redirect target must not be read as an rm operand.
expect_allow "$SAFETY" 'rm -rf /tmp/x > /dev/null' "safety rm-rf tmp with redirect"

# === #114 bare push on a protected branch (resolved from the checked-out repo) ===
# A throwaway repo gives a deterministic current branch independent of CWD.
bare_repo=$(mktemp -d)
git -C "$bare_repo" init -q -b main &&
  git -C "$bare_repo" -c user.email=test@example.com -c user.name=test \
    commit -q --allow-empty -m init
bare_rc() { # branch cmd
  git -C "$bare_repo" checkout -q "$1" 2>/dev/null
  jq -nc --arg c "$2" '{tool_name:"Bash", tool_input:{command:$c}}' |
    (cd "$bare_repo" && "$PWD_HOOK/block-push-main.py") >/dev/null 2>&1
  echo $?
}
PWD_HOOK="$(pwd)/hooks"
[ "$(bare_rc main 'git push')" = "2" ] ||
  fail_msg "push: bare 'git push' on main was allowed (expected block)"
git -C "$bare_repo" checkout -q -b feature
[ "$(bare_rc feature 'git push')" = "0" ] ||
  fail_msg "push: bare 'git push' on feature was blocked (expected allow)"
rm -rf "$bare_repo"

# === push-main allowlist: ~/.claude/push-main-allowlist pairs a repo root with its push URL ===
allow_home=$(mktemp -d)
allowed_repo=$(mktemp -d)
other_repo=$(mktemp -d)
allowed_url=https://example.com/allowed.git
for r in "$allowed_repo" "$other_repo"; do
  git -C "$r" init -q -b main &&
    git -C "$r" -c user.email=test@example.com -c user.name=test \
      commit -q --allow-empty -m init
done
git -C "$allowed_repo" remote add origin "$allowed_url"
git -C "$allowed_repo" remote add elsewhere https://example.com/elsewhere.git
git -C "$other_repo" remote add origin "$allowed_url"
mkdir -p "$allow_home/.claude"
printf '# allowed repos\n  %s  %s  # trailing comment\n' "$allowed_repo" "$allowed_url" \
  >"$allow_home/.claude/push-main-allowlist"
allow_rc() { # repo cmd [session-cwd]
  jq -nc --arg c "$2" --arg d "${3:-$1}" \
    '{tool_name:"Bash", cwd:$d, tool_input:{command:$c}}' |
    (cd "$1" && HOME="$allow_home" "$PWD_HOOK/block-push-main.py") >/dev/null 2>&1
  echo $?
}
expect_allowlisted() { # cmd label
  [ "$(allow_rc "$allowed_repo" "$1")" = "0" ] || fail_msg "allowlist: $2 was blocked"
}
expect_not_allowlisted() { # cmd label
  [ "$(allow_rc "$allowed_repo" "$1")" = "2" ] || fail_msg "allowlist: $2 was allowed"
}
expect_allowlisted "git push origin main" "push to main from a listed repo"
expect_allowlisted "git push -u origin main" "push -u to main from a listed repo"
expect_allowlisted "git push origin HEAD:main" "HEAD:main refspec from a listed repo"
[ "$(allow_rc "$other_repo" "git push origin main")" = "2" ] ||
  fail_msg "allowlist: push to main from an unlisted repo was allowed"
[ "$(allow_rc "$allowed_repo" "git push origin main" "$other_repo")" = "2" ] ||
  fail_msg "allowlist: session cwd in an unlisted repo was allowed"
[ "$(
  jq -nc --arg c "git push origin main" '{tool_name:"Bash", tool_input:{command:$c}}' |
    (cd "$allowed_repo" && HOME="$allow_home" "$PWD_HOOK/block-push-main.py") >/dev/null 2>&1
  echo $?
)" = "2" ] ||
  fail_msg "allowlist: envelope without cwd was allowed"
# Destination: only the listed push URL counts, whatever the remote is called.
expect_not_allowlisted "git push" "bare push (remote comes from config)"
expect_not_allowlisted "git push elsewhere main" "push to a remote with a different URL"
expect_not_allowlisted "git push $other_repo main" "push to a path remote"
expect_not_allowlisted "git push https://example.com/x.git main" "push to a URL remote"
git -C "$allowed_repo" config remote.origin.pushurl https://example.com/elsewhere.git
expect_not_allowlisted "git push origin main" "push after pushurl points elsewhere"
git -C "$allowed_repo" config --unset remote.origin.pushurl
[ "$(GIT_CONFIG_PARAMETERS="'remote.origin.pushurl=x'" allow_rc "$allowed_repo" "git push origin main")" = "2" ] ||
  fail_msg "allowlist: GIT_CONFIG_PARAMETERS in the environment was allowed"
# Shape: anything that could run a second command or add a flag.
expect_not_allowlisted "git push origin main; git -C $other_repo push origin main" "a second push after the plain one"
[ "$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.sshCommand GIT_CONFIG_VALUE_0=true \
  allow_rc "$allowed_repo" "git push origin main")" = "2" ] ||
  fail_msg "allowlist: GIT_CONFIG_COUNT in the environment was allowed"
expect_not_allowlisted "git push origin main \"\$(true)\"" "quoted command substitution argument"
expect_not_allowlisted "git push origin main \"\`true\`\"" "quoted backtick argument"
expect_not_allowlisted "git push origin main <(true)" "process substitution argument"
expect_not_allowlisted "git push origin main {,--force}" "brace expansion argument"
expect_not_allowlisted "git push origin +main" "force refspec"
expect_not_allowlisted "git push --force origin main" "--force flag"
expect_not_allowlisted "git push --repo=origin main" "--repo flag"
expect_not_allowlisted "git push --all origin" "--all flag"
expect_not_allowlisted "git -C $other_repo push origin main" "git -C redirect"
expect_not_allowlisted "git --git-dir=$other_repo/.git push origin main" "--git-dir redirect"
expect_not_allowlisted "git --git-dir $other_repo/.git push origin main" "split --git-dir redirect"
expect_not_allowlisted "git -c core.worktree=$other_repo push origin main" "git -c option"
expect_not_allowlisted "GIT_DIR=$other_repo/.git git push origin main" "GIT_DIR prefix"
expect_not_allowlisted "env GIT_DIR=$other_repo/.git git push origin main" "env GIT_DIR prefix"
expect_not_allowlisted "env -C $other_repo git push origin main" "env -C launcher"
expect_not_allowlisted "cd $other_repo && git push origin main" "cd before the push"
expect_not_allowlisted "(pushd $other_repo; git push origin main)" "pushd before the push"
expect_not_allowlisted "bash -c 'cd $other_repo && git push origin main'" "cd inside bash -c"
# Deleting main is never exempt, in any spelling.
expect_not_allowlisted "git push origin :main" "delete refspec :main"
expect_not_allowlisted "git push origin :refs/heads/main" "delete refspec :refs/heads/main"
expect_not_allowlisted "git push --delete origin main" "--delete flag"
expect_not_allowlisted "git push -d origin main" "-d flag"
expect_not_allowlisted "git push origin --delete main" "--delete flag after the remote"
# Config or environment that takes over the transport disables the exemption.
for key in core.sshCommand remote.origin.vcs remote.origin.receivepack \
  url.https://example.com/.pushInsteadOf http.proxy http.https://example.com/.proxy \
  core.hooksPath; do
  git -C "$allowed_repo" config "$key" x
  expect_not_allowlisted "git push origin main" "push with $key set in repo config"
  git -C "$allowed_repo" config --unset "$key"
done
for var in GIT_SSH GIT_SSH_COMMAND GIT_PROXY_COMMAND; do
  export "$var=x"
  [ "$(allow_rc "$allowed_repo" "git push origin main")" = "2" ] ||
    fail_msg "allowlist: $var in the environment was allowed"
  unset "$var"
done
expect_allowlisted "git push origin main" "plain push after config cleanup"
# The agent cannot write the allowlist through Bash; reading it stays allowed.
expect_allowlist_write_blocked() { # cmd
  [ "$(allow_rc "$allowed_repo" "$1")" = "2" ] ||
    fail_msg "allowlist: write via '$1' was allowed"
}
expect_allowlist_write_blocked "echo x >> ~/.claude/push-main-allowlist"
expect_allowlist_write_blocked "echo x | tee -a ~/.claude/push-main-allowlist"
expect_allowlist_write_blocked "cp /tmp/x ~/.claude/push-main-allowlist"
expect_allowlist_write_blocked "sed -i '' s/a/b/ ~/.claude/push-main-allowlist"
expect_allowlist_write_blocked "bash -c 'echo x >~/.claude/push-main-allowlist'"
expect_allowlist_write_blocked "cat /tmp/x > ~/.claude/push-main-allow\"\"list"
expect_allowlisted "cat ~/.claude/push-main-allowlist" "reading the allowlist with cat"
expect_allowlisted "grep repo ~/.claude/push-main-allowlist" "reading the allowlist with grep"
# The allowlist file itself: absent, or a relative entry, exempts nothing.
empty_home=$(mktemp -d)
[ "$(
  jq -nc --arg c "git push origin main" --arg d "$allowed_repo" \
    '{tool_name:"Bash", cwd:$d, tool_input:{command:$c}}' |
    (cd "$allowed_repo" && HOME="$empty_home" "$PWD_HOOK/block-push-main.py") >/dev/null 2>&1
  echo $?
)" = "2" ] ||
  fail_msg "allowlist: missing allowlist file did not block"
printf '. %s\n' "$allowed_url" >"$allow_home/.claude/push-main-allowlist"
expect_not_allowlisted "git push origin main" "relative allowlist entry"
rm -rf "$allow_home" "$allowed_repo" "$other_repo" "$empty_home"

# === #132: residual fail-open / under-block gaps in the shared tokenizer ===
# Item 1: nesting past _MAX_DEPTH (5) must fail closed, not silently allow. A
# benign command 6 levels deep is the clean signal -- before the fix it was
# allowed (rc=0) because the inner command was never reached.
nested() { # depth inner
  python3 - "$1" "$2" <<'PY'
import sys
def shq(s): return "'" + s.replace("'", "'\\''") + "'"
depth, cmd = int(sys.argv[1]), sys.argv[2]
for _ in range(depth):
  cmd = "bash -c " + shq(cmd)
sys.stdout.write(cmd)
PY
}
expect_block "$RMRF" "$(nested 5 'rm -rf ./x')" "rm-rf nest 5 inner caught"
expect_block "$RMRF" "$(nested 6 'ls -la')" "rm-rf nest 6 benign fails closed"
expect_block "$SAFETY" "$(nested 6 'echo hi')" "safety nest 6 benign fails closed"
# The same boundary must hold on the unbalanced-quote fallback path: a deep
# wrapper shlex cannot parse (odd quote count) must fail closed, not flat-split
# past the bound and silently drop the inner command.
unbalanced() { # count inner -> N unclosed `bash -c '` wrappers around inner
  local n="$1" inner="$2" out="" k
  for ((k = 0; k < n; k++)); do out="bash -c '$out"; done
  printf '%s%s' "$out" "$inner"
}
expect_block "$SAFETY" "$(unbalanced 7 'rm -rf /etc')" "safety deep unbalanced fails closed"
expect_block "$RMRF" "$(unbalanced 7 'rm -rf ./x')" "rm-rf deep unbalanced fails closed"

# timeout with no DURATION must not consume the wrapped command as the duration.
expect_block "$SAFETY" 'timeout rm -rf /etc' "safety timeout no-duration rm"
expect_block "$SAFETY" 'timeout mkfs.ext4 /dev/sda' "safety timeout no-duration mkfs"
expect_block "$RMRF" 'timeout rm -rf ./x' "rm-rf timeout no-duration"

# Item 3: a non-dict tool_input must fail open cleanly (rc=0), not crash to rc=1.
for hook in "$RMRF" "$PUSH" "$SAFETY"; do
  for payload in '{"tool_input":"x"}' '{"tool_input":null}'; do
    rc=$(
      printf '%s' "$payload" | "$hook" >/dev/null 2>&1
      echo $?
    )
    [ "$rc" = "0" ] || fail_msg "$(basename "$hook"): non-dict tool_input rc=$rc (expected 0)"
  done
done

# Item 4: dd/mkfs/fdisk/chmod must skip launcher prefixes and brace groups, the
# way rm/git already do.
expect_block "$SAFETY" 'sudo dd if=/dev/zero of=/dev/disk0' "safety sudo dd"
expect_block "$SAFETY" 'command mkfs.ext4 /dev/sda' "safety command mkfs"
expect_block "$SAFETY" 'env mkfs.ext4 /dev/sda' "safety env mkfs"
expect_block "$SAFETY" 'sudo chmod -R 777 /etc' "safety sudo chmod 777"
expect_block "$SAFETY" '{ rm -rf /etc; }' "safety brace-group rm-rf"
expect_block "$SAFETY" '{ mkfs.ext4 /dev/sda; }' "safety brace-group mkfs"

# Item 5: git push evasions -- --repo supplies the remote (so main is a
# refspec), and --all/--mirror push every branch including main.
expect_block "$PUSH" 'git push --repo=origin main' "push --repo= main"
expect_block "$PUSH" 'git push --repo origin main' "push --repo separate main"
expect_block "$PUSH" 'git push --all origin' "push --all"
expect_block "$PUSH" 'git push --mirror origin' "push --mirror"
expect_allow "$PUSH" 'git push --repo=origin feature' "push --repo= feature ok"

# Item 6: an unbalanced-quote payload inside bash -c must still be re-scanned by
# the fallback, not flat-split and missed.
expect_block "$SAFETY" "bash -c 'rm -rf /etc" "safety unbalanced bash -c rm-rf"
expect_block "$RMRF" "bash -c 'rm -rf ./build" "rm-rf unbalanced bash -c"

# Item 2: a bare `git push` whose branch cannot be resolved must fail closed when
# git itself errored, but stay allowed when simply outside a repo.
fakebin=$(mktemp -d)
cat >"$fakebin/git" <<'EOS'
#!/bin/sh
echo "fatal: kaboom" >&2
exit 128
EOS
chmod +x "$fakebin/git"
norepo=$(mktemp -d)
cat >"$norepo/git" <<'EOS'
#!/bin/sh
echo "fatal: not a git repository (or any of the parent directories)" >&2
exit 128
EOS
chmod +x "$norepo/git"
nogit=$(mktemp -d)
ln -s "$(command -v python3)" "$nogit/python3"
push_with_path() { # pathdir cmd
  jq -nc --arg c "$2" '{tool_name:"Bash", tool_input:{command:$c}}' |
    PATH="$1" "$PWD_HOOK/block-push-main.py" >/dev/null 2>&1
  echo $?
}
[ "$(push_with_path "$fakebin:$PATH" 'git push')" = "2" ] ||
  fail_msg "push: bare push with git erroring did not fail closed (expected block)"
[ "$(push_with_path "$nogit" 'git push')" = "2" ] ||
  fail_msg "push: bare push with git absent did not fail closed (expected block)"
[ "$(push_with_path "$norepo:$PATH" 'git push')" = "0" ] ||
  fail_msg "push: bare push outside a repo should be allowed (expected rc=0)"
# #141: outside-repo detection must not depend on the user's locale. This fake
# git emits its "not a repository" diagnostic in English only under LC_ALL=C; the
# hook must force LC_ALL=C so the bare push is still allowed even when the ambient
# locale is non-English (here de_DE). Without the fix the German message would not
# match and the push would fail closed (block).
locale_norepo=$(mktemp -d)
cat >"$locale_norepo/git" <<'EOS'
#!/bin/sh
if [ "$LC_ALL" = "C" ]; then
  echo "fatal: not a git repository (or any of the parent directories)" >&2
else
  echo "fatal: Kein Git-Repository (oder eines der ubergeordneten Verzeichnisse)" >&2
fi
exit 128
EOS
chmod +x "$locale_norepo/git"
[ "$(LC_ALL=de_DE.UTF-8 push_with_path "$locale_norepo:$PATH" 'git push')" = "0" ] ||
  fail_msg "push: outside-repo under a non-English locale should be allowed (expected rc=0)"
rm -rf "$fakebin" "$norepo" "$nogit" "$locale_norepo"

# === H9: block-research-env-clobber.py -- whole-file overwrites of the shared
# central secrets file (~/.config/research/.env), while allowing reads/appends. ===
ENVG="hooks/block-research-env-clobber.py"
# Write-tool clobber: synthesize a Write tool-call for $1, echo the exit code.
env_write_rc() {
  jq -nc --arg f "$1" '{tool_name:"Write", tool_input:{file_path:$f}}' |
    "$ENVG" >/dev/null 2>&1
  echo $?
}
# Clobbering forms must block.
expect_block "$ENVG" 'cp demo-research/.env ~/.config/research/.env' "envg cp repo->central"
expect_block "$ENVG" 'cp .env ~/.config/research/.env && chmod 600 ~/.config/research/.env' "envg cp resync"
expect_block "$ENVG" 'mv /tmp/x ~/.config/research/.env' "envg mv->central"
# shellcheck disable=SC2016  # $HOME/$t/$f are the literal command under test, not for this shell to expand
expect_block "$ENVG" 'f="$HOME/.config/research/.env"; t="$(mktemp)"; echo hi > "$t"; mv "$t" "$f"' "envg var-indirected mv"
expect_block "$ENVG" 'sed -E "s/x/y/" a > ~/.config/research/.env' "envg truncating redirect"
expect_block "$ENVG" 'cat x >| ~/.config/research/.env' "envg force redirect >|"
expect_block "$ENVG" 'cat x | tee ~/.config/research/.env' "envg tee truncate"
expect_block "$ENVG" 'install -m 600 src ~/.config/research/.env' "envg install->central"
expect_block "$ENVG" 'rsync -a foo/.env ~/.config/research/.env' "envg rsync->central"
# Wrapper bypass: a payload inside bash -c / sh -c / eval must not slip past.
expect_block "$ENVG" "bash -c 'cp demo-research/.env ~/.config/research/.env'" "envg bash -c wrapper"
expect_block "$ENVG" "sh -c 'cat a > ~/.config/research/.env'" "envg sh -c wrapper"
expect_block "$ENVG" 'eval "cp a ~/.config/research/.env"' "envg eval wrapper"
# Unbalanced quotes re-scan via the de-quoted fallback instead of failing open.
expect_block "$ENVG" 'cp a ~/.config/research/.env "' "envg unbalanced quote"
# A directory destination clobbers the file just the same.
expect_block "$ENVG" 'cp demo-research/.env ~/.config/research/' "envg cp .env into dir"
expect_block "$ENVG" 'mv -f /tmp/.env ~/.config/research/' "envg mv .env into dir"
expect_block "$ENVG" 'rsync -a .env ~/.config/research/' "envg rsync .env into dir"
expect_block "$ENVG" 'cp -t ~/.config/research/ .env' "envg cp -t dir"
# Path spellings that normalize to the central file.
expect_block "$ENVG" 'cat x > ~/.config/research/./.env' "envg dot-segment path"
expect_block "$ENVG" 'cp a ~/.config/research//.env' "envg double-slash path"
# Other whole-file writers.
expect_block "$ENVG" 'truncate -s 0 ~/.config/research/.env' "envg truncate"
expect_block "$ENVG" 'curl -o ~/.config/research/.env https://example.com/x' "envg curl -o"
expect_block "$ENVG" 'wget -O ~/.config/research/.env https://example.com/x' "envg wget -O"
# Reads, appends, and source-copies must be allowed.
expect_allow "$ENVG" 'grep -E "^TOKEN_" ~/.config/research/.env' "envg grep read"
expect_allow "$ENVG" 'source ~/.config/research/.env' "envg source"
expect_allow "$ENVG" 'printf "K=V\n" >> ~/.config/research/.env' "envg append >>"
expect_allow "$ENVG" 'tee -a ~/.config/research/.env < x' "envg tee -a append"
expect_allow "$ENVG" 'tee -ai ~/.config/research/.env < x' "envg tee -ai bundled append"
expect_allow "$ENVG" 'cp ~/.config/research/.env ~/backup.env' "envg central as source"
expect_allow "$ENVG" 'cp demo-research/.env.example ~/.config/research/.env.example' "envg .env.example not shared"
expect_allow "$ENVG" 'cp notes.txt ~/.config/research/' "envg non-.env into dir"
expect_allow "$ENVG" 'echo "cp x ~/.config/research/.env"' "envg quoted literal"
# Write tool: the central file blocks (spelling variants too); .env.example and
# repo-local .env do not.
[ "$(env_write_rc '/Users/x/.config/research/.env')" = "2" ] || fail_msg "envg: Write central was allowed (expected block)"
[ "$(env_write_rc '/Users/x/.config/research/./.env')" = "2" ] || fail_msg "envg: Write dot-segment central was allowed (expected block)"
[ "$(env_write_rc '/Users/x/.config/research/.env ')" = "2" ] || fail_msg "envg: Write trailing-space central was allowed (expected block)"
[ "$(env_write_rc '/Users/x/.config/research/.env.example')" = "0" ] || fail_msg "envg: Write .env.example was blocked (expected allow)"
[ "$(env_write_rc '/Users/x/Desktop/Projects/demo-research/.env')" = "0" ] || fail_msg "envg: Write repo-local .env was blocked (expected allow)"

if [ "$fail" -eq 0 ]; then
  echo "test-guard-hooks: PASS"
else
  echo "test-guard-hooks: $fail FAILURE(S)"
  exit 1
fi
