#!/usr/bin/env bash
# Exercise .local/bin/tmux-pane-restore against an isolated tmux server
# (`tmux -L <socket>`) and throwaway state dirs. Never touches your live tmux
# sessions, ~/.claude or tmux-resurrect's real save files.
# Run: tests/test-tmux-pane-restore.sh
set -uo pipefail

DOTFILES_REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$DOTFILES_REPO/.local/bin/tmux-pane-restore"
pass=0 fail=0
ok()  { pass=$((pass + 1)); printf '  ok    %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else bad "$1"; fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/pane-restore-test.XXXXXX")
SOCK="pane-restore-test-$$"
TM="tmux -L $SOCK -f /dev/null"
cleanup() { $TM kill-server 2>/dev/null; rm -rf "$T"; }
trap cleanup EXIT

# A process whose name is `claude`: sleep, through a symlink. (macOS kills a
# copied system binary on its code-signature check.)
mkdir -p "$T/bin" "$T/sessions" "$T/state" "$T/xdg"
ln -s /bin/sleep "$T/bin/claude"

export TMUX_PANE_RESTORE_TMUX="$TM"
export TMUX_PANE_RESTORE_DIR="$T/state"
export TMUX_PANE_RESTORE_SESSIONS_DIR="$T/sessions"
export XDG_STATE_HOME="$T/xdg"
# Importing the tool below must not leave __pycache__ in .local/bin.
export PYTHONDONTWRITEBYTECODE=1

pane_pid_child() { # target -> pid of the pane's first child process
  local ppid; ppid=$($TM display -p -t "$1" '#{pane_pid}')
  pgrep -P "$ppid" | head -1
}

echo "save: records each Claude pane with its session id"
$TM new-session -d -s work -x 200 -y 50 /bin/sh
$TM split-window -t work:0 /bin/sh
$TM split-window -t work:0 /bin/sh
$TM send-keys -t work:0.0 "$T/bin/claude 600" Enter
$TM send-keys -t work:0.1 "sleep 600" Enter
sleep 1
cpid=$(pane_pid_child work:0.0)
printf '{"pid":%s,"sessionId":"11111111-2222-4333-8444-555555555555","cwd":"/tmp/wt","name":"rec-1-test"}' \
  "$cpid" > "$T/sessions/$cpid.json"
"$TOOL" save
check "snapshot names the pane and session" \
  "grep -q \$'^work:0.0\t/tmp/wt\t11111111-2222-4333-8444-555555555555\trec-1-test\t' '$T/state/claude_sessions_last'"
check "snapshot holds only the Claude pane" "[ \$(wc -l < '$T/state/claude_sessions_last') -eq 1 ]"
check "snapshot is private (0600)" "[ \$(stat -f %Lp '$T/state/claude_sessions_last') = 600 ]"
check "a timestamped copy is kept" "ls '$T/state'/claude_sessions_2*.tsv >/dev/null 2>&1"

echo "save: a Claude with no session record is not recorded"
rm "$T/sessions/$cpid.json"
"$TOOL" save
check "snapshot is empty" "[ ! -s '$T/state/claude_sessions_last' ]"
printf '{"pid":%s,"sessionId":"11111111-2222-4333-8444-555555555555","cwd":"/tmp/wt","name":"rec-1-test"}' \
  "$cpid" > "$T/sessions/$cpid.json"
"$TOOL" save
$TM kill-server

echo "restore: after a reboot"
# tmux-resurrect's save, as it writes it (tab-separated pane lines).
tab=$'\t'
{
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}0${tab}t${tab}:/tmp/wt${tab}1${tab}claude${tab}:claude --setting-sources user,project,local You own the plan, a long prompt"
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}1${tab}t${tab}:/tmp${tab}0${tab}pnpm${tab}:pnpm dev --filter @apophis/notification-service"
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}2${tab}t${tab}:/tmp${tab}0${tab}psql${tab}:psql postgres://admin:hunter2@localhost/db"
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}3${tab}t${tab}:/tmp${tab}0${tab}vim${tab}:vim notes.md"
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}4${tab}t${tab}:/tmp${tab}0${tab}zsh${tab}:"
  echo "pane${tab}work${tab}0${tab}1${tab}:*${tab}5${tab}t${tab}:/tmp${tab}0${tab}claude${tab}:claude"
} > "$T/state/tmux_resurrect_test.txt"
ln -sf tmux_resurrect_test.txt "$T/state/last"

# Panes as resurrect leaves them: shells, except vim, which it relaunched.
$TM new-session -d -s work -x 200 -y 60 /bin/sh
for _ in 1 2 3 4 5; do $TM split-window -t work:0 /bin/sh; $TM select-layout -t work:0 tiled >/dev/null; done
$TM send-keys -t work:0.3 "sleep 600" Enter
sleep 1

plan_out=$("$TOOL" plan)
check "plan resumes the Claude pane by session id" \
  "grep -q -- '→ claude --resume 11111111-2222-4333-8444-555555555555$' <<<\"\$plan_out\""
check "plan never replays the original prompt" "! grep -q 'You own the plan' <<<\"\$plan_out\""
check "plan types a dev server without running it" \
  "grep -q -- '→ pnpm dev --filter @apophis/notification-service' <<<\"\$plan_out\""
check "plan never types a credential" "! grep -q 'hunter2' <<<\"\$plan_out\""
check "plan leaves what resurrect restored alone" \
  "grep -qE '^work:0.3 +skip +resurrect restored sleep' <<<\"\$plan_out\""
check "plan offers the picker for a Claude pane with no record" \
  "grep -q -- '→ claude --resume$' <<<\"\$plan_out\""
check "plan says nothing about an idle shell" "! grep -q '^work:0.4' <<<\"\$plan_out\""

TMUX_PANE_RESTORE_CLAUDE="echo RESUMED" "$TOOL" restore
sleep 1
screen() { $TM capture-pane -p -t "$1"; }
check "the Claude pane ran the resume" "screen work:0.0 | grep -q 'RESUMED --resume 11111111-2222-4333-8444-555555555555'"
check "the dev server is typed, not run" \
  "screen work:0.1 | grep -q 'pnpm dev --filter' && ! screen work:0.1 | grep -q 'not found'"
check "the credential pane gets only a note" \
  "screen work:0.2 | grep -q 'not restored: its command may hold a credential' && ! screen work:0.2 | grep -q hunter2"
check "nothing is typed into the restored vim pane" "! screen work:0.3 | grep -q 'vim notes'"
check "every action is logged" "[ \$(grep -c 'restore:' '$T/xdg/tmux-pane-restore/log') -ge 5 ]"

echo "plan --after-reboot: previews the restore while the panes still run"
$TM send-keys -t work:0.0 "sleep 600" Enter
sleep 1
check "plain plan skips a running pane" \
  "'$TOOL' plan | grep -qE '^work:0.0 +skip +already running sleep'"
check "--after-reboot shows the resume it will do" \
  "'$TOOL' plan --after-reboot | grep -q -- '→ claude --resume 11111111-2222-4333-8444-555555555555$'"
$TM send-keys -t work:0.0 C-c

echo "restore: options turn each half off"
$TM set -g @pane-restore-claude off
$TM set -g @pane-restore-pretype off
off_out=$("$TOOL" plan)
check "claude resume off" "grep -qE '^work:0.0 +skip +claude resume is off' <<<\"\$off_out\""
check "pretype off" "grep -qE '^work:0.1 +skip +pretype is off' <<<\"\$off_out\""
$TM set -gu @pane-restore-claude; $TM set -gu @pane-restore-pretype

echo "flags: only safe startup flags carry over"
flags=$(python3 - "$TOOL" <<'EOF'
import importlib.machinery, importlib.util, sys
loader = importlib.machinery.SourceFileLoader("tpr", sys.argv[1])
spec = importlib.util.spec_from_loader("tpr", loader)
m = importlib.util.module_from_spec(spec); sys.modules["tpr"] = m; loader.exec_module(m)
print(m.carried_flags("claude --setting-sources user,project,local --model opus "
                      "--permission-mode=plan --add-dir /tmp/x You own --verbose"))
EOF
)
check "keeps --model, --permission-mode, --add-dir, --verbose; drops the rest" \
  "[ \"\$flags\" = \"['--model', 'opus', '--permission-mode', 'plan', '--add-dir', '/tmp/x', '--verbose']\" ]"

echo "hooks never break tmux-resurrect"
rm -f "$T/state/last"
check "restore with no save exits 0" "'$TOOL' restore"
check "save with no tmux server exits 0" "TMUX_PANE_RESTORE_TMUX='tmux -L no-such-socket-$$' '$TOOL' save"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
