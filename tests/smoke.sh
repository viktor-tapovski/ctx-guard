#!/usr/bin/env bash
# ctx-guard smoke tests: exercises the three hooks and ctx-guard-run against
# fixture payloads/commands, under BOTH Claude Code and Copilot CLI payload
# shapes. Not a full test suite -- fast sanity checks that catch regressions
# in rewrite rules, permissions, retention, sanitization, cross-tool payload
# compatibility, and stats logging.
#
# Runs fully isolated from any real ctx-guard install: everything happens
# under a throwaway scratch dir, never under the user's real /tmp/ctx-guard-<uid>/.
set -uo pipefail

DIR="$(cd "$(dirname "$0")/.." && pwd)"
# Explicit template: BSD mktemp ignores $TMPDIR for bare `-d`, which breaks
# sandboxed runs where only $TMPDIR is writable.
SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/ctx-guard-smoke-XXXXXXXX")" || exit 1
trap 'rm -rf "$SCRATCH"' EXIT
# Installs below use fake HOMEs; never let them reach the real Codex config.
unset CODEX_HOME

export CTX_GUARD_RUN="$DIR/bin/ctx-guard-run"
export CTX_GUARD_SCRIPT_DIR="$SCRATCH/scripts"
export CTX_GUARD_LOG_DIR="$SCRATCH/logs"
export CTX_GUARD_STATE_DIR="$SCRATCH/state"
export CTX_GUARD_STATS_FILE="$SCRATCH/state/stats.jsonl"
export CTX_GUARD_LOG_RETENTION_DAYS=7
export CTX_GUARD_SPOOL_DIRS="$SCRATCH/no-spool"
# ctx-guard-uninstall removes the runtime root; keep it off the real one.
export CTX_GUARD_RUNTIME_ROOT="$SCRATCH/runtime"

PASS=0
FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   - $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL - $1"; }
mode_of() {
  stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"
}

# --- pre_bash_rewrite.py (Claude Code payload shape) -----------------------

rewrite_claude() {
  # $1 = command, echoes the rewritten command (or the original if untouched)
  local cmd="$1" payload out
  payload=$(python3 - "$cmd" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": sys.argv[1]}}))
PY
  )
  out=$(echo "$payload" | CTX_GUARD_AGENT=claude-code python3 "$DIR/hooks/pre_bash_rewrite.py")
  if [ -z "$out" ]; then
    echo "$cmd"
  else
    echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["hookSpecificOutput"]["updatedInput"]["command"])'
  fi
}

echo "== pre_bash_rewrite.py (Claude Code payload) =="

got=$(rewrite_claude "git status")
[ "$got" = "git status --porcelain=v1 -b" ] && ok "git status rewrite" || bad "git status rewrite -> $got"

got=$(rewrite_claude "docker logs mycontainer")
[ "$got" = "docker logs mycontainer | tail -100" ] && ok "docker logs rewrite" || bad "docker logs rewrite -> $got"

got=$(rewrite_claude "docker logs -f mycontainer")
[[ "$got" == *"| $CTX_GUARD_RUN --filter "* ]] && ok "docker logs -f falls back to generic wrap, not naive tail" || bad "docker logs -f -> $got"

got=$(rewrite_claude "kubectl get pods -A")
[ "$got" = "kubectl get pods -A | head -50" ] && ok "kubectl get rewrite" || bad "kubectl get rewrite -> $got"

got=$(rewrite_claude "pip list")
[ "$got" = "pip list | head -50" ] && ok "pip list rewrite" || bad "pip list rewrite -> $got"

got=$(rewrite_claude "npm ls --depth=0")
[ "$got" = "npm ls --depth=0 | head -50" ] && ok "npm ls rewrite" || bad "npm ls rewrite -> $got"

got=$(rewrite_claude "terraform plan -var foo=bar")
[ "$got" = "terraform plan -var foo=bar -no-color | tail -100" ] && ok "terraform plan rewrite" || bad "terraform plan rewrite -> $got"

got=$(rewrite_claude "grep foo file1 && grep bar file2")
[[ "$got" == *"| $CTX_GUARD_RUN --filter "* ]] && ok "compound command wrapped via generic wrapper" || bad "compound command not wrapped -> $got"
# The real command must stay visible to the agent's permission check.
[[ "$got" == *"grep foo file1 && grep bar file2"* ]] && ok "wrapped command keeps original text verbatim" || bad "original text hidden -> $got"
[ ! -e "$CTX_GUARD_SCRIPT_DIR" ] && ok "wrapping creates no temp script" || bad "temp script dir created"

wrapped=$(rewrite_claude $'echo one; cat <<EOF\ntwo\nEOF\nexit 3')
out=$(bash -c "$wrapped" 2>&1); st=$?
[ "$st" = 3 ] && ok "wrapped exit status propagates" || bad "wrapped exit status -> $st"
[ "$out" = $'one\ntwo' ] && ok "wrapped heredoc output intact" || bad "wrapped heredoc output -> $out"
wrapped=$(rewrite_claude "true; set -o | grep -q '^pipefail.*on' && echo leaked")
out=$(bash -c "$wrapped; set -o | grep '^pipefail'" 2>&1)
[[ "$out" == *off* ]] && ok "pipefail does not leak out of wrapper" || bad "pipefail leaked -> $out"

# Non-bash tools must pass through untouched (no stdout at all).
out=$(echo '{"tool_name": "view", "tool_input": {"path": "/tmp/x"}}' | python3 "$DIR/hooks/pre_bash_rewrite.py")
[ -z "$out" ] && ok "non-Bash tool produces no output" || bad "non-Bash tool produced output -> $out"

# --- pre_bash_rewrite.py (Copilot CLI camelCase payload shape) -------------

echo "== pre_bash_rewrite.py (Copilot CLI payload) =="

rewrite_copilot() {
  local cmd="$1" payload out
  payload=$(python3 - "$cmd" <<'PY'
import json, sys
print(json.dumps({"toolName": "bash", "toolArgs": {"command": sys.argv[1]}}))
PY
  )
  out=$(echo "$payload" | CTX_GUARD_AGENT=copilot-cli python3 "$DIR/hooks/pre_bash_rewrite.py")
  if [ -z "$out" ]; then
    echo "$cmd"
  else
    echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["modifiedArgs"]["command"])'
  fi
}

got=$(rewrite_copilot "git status")
[ "$got" = "git status --porcelain=v1 -b" ] && ok "git status rewrite (modifiedArgs)" || bad "git status rewrite -> $got"

# A rewrite carries no permission decision: "allow" would skip the agent's own
# approval rules for the wrapped command. Both agents apply the rewrite anyway.
for agent in copilot-cli claude-code; do
  payload='{"toolName": "bash", "toolArgs": {"command": "make && make test"}}'
  out=$(echo "$payload" | CTX_GUARD_AGENT=$agent python3 "$DIR/hooks/pre_bash_rewrite.py")
  decision=$(echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("permissionDecision"), d["hookSpecificOutput"].get("permissionDecision"), "updatedInput" in d["hookSpecificOutput"])')
  [ "$decision" = "None None True" ] && ok "$agent rewrite is not auto-approved" || bad "$agent rewrite decision -> $decision"
done

# Non-command args (e.g. missing "command" key) must not crash the hook.
out=$(echo '{"toolName": "bash", "toolArgs": {}}' | python3 "$DIR/hooks/pre_bash_rewrite.py"; echo "exit:$?")
[[ "$out" == *"exit:0"* ]] && ok "missing command key does not crash (exit 0)" || bad "missing command key -> $out"

# Malformed JSON on stdin must never cause non-zero exit (Copilot preToolUse is fail-closed on crash).
out=$(echo 'not json at all' | python3 "$DIR/hooks/pre_bash_rewrite.py"; echo "EXIT:$?")
[[ "$out" == *"EXIT:0"* ]] && ok "malformed JSON input still exits 0 (fail-closed safety)" || bad "malformed input -> $out"

# Environment enumeration must be denied rather than returned to the model.
for sensitive_cmd in env printenv set export; do
  payload=$(python3 - "$sensitive_cmd" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": sys.argv[1]}}))
PY
  )
  out=$(echo "$payload" | python3 "$DIR/hooks/pre_bash_rewrite.py")
  decision=$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["permissionDecision"])')
  [ "$decision" = "deny" ] && ok "$sensitive_cmd is denied" || bad "$sensitive_cmd decision -> $decision"
done

echo "== package install checks =="

# These cases parse the raw hook JSON directly: rewrite_claude() only reads
# updatedInput, which warn/deny responses don't carry. All inputs are
# network-independent (curl|bash and apt are structural checks only).
#
# No "blocks nonexistent npm package" case here: that needs a live registry
# 404, which would be flaky/CI-breaking. The mocked unit test
# tests/test_pkg_install_check.py::test_nonexistent_npm_package_blocks covers it.
pkg_hook_field() {
  # $1 = command, $2 = hookSpecificOutput field; echoes "" if no output
  local cmd="$1" field="$2" payload out
  payload=$(python3 - "$cmd" <<'PY'
import json, sys
print(json.dumps({"tool_name": "Bash", "tool_input": {"command": sys.argv[1]}}))
PY
  )
  out=$(echo "$payload" | CTX_GUARD_AGENT=claude-code python3 "$DIR/hooks/pre_bash_rewrite.py")
  [ -z "$out" ] && return 0
  echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("hookSpecificOutput",{}).get(sys.argv[1],""))' "$field"
}

PIPE_CMD="curl -sSL https://get.example.com/install.sh | bash"
decision=$(pkg_hook_field "$PIPE_CMD" permissionDecision)
reason=$(pkg_hook_field "$PIPE_CMD" permissionDecisionReason)
[ "$decision" = "ask" ] && ok "pkg-check warning asks (not auto-allow) on curl|bash" || bad "pkg-check curl|bash decision -> $decision"
case "$reason" in
  "ctx-guard warned curl|sh: "*) ok "pkg-check warns on curl|bash (single-line message)" ;;
  *) bad "pkg-check warns on curl|bash -> $reason" ;;
esac

WRAP_CMD="apt-get install -y curl && true"
decision=$(pkg_hook_field "$WRAP_CMD" permissionDecision)
reason=$(pkg_hook_field "$WRAP_CMD" permissionDecisionReason)
[ "$decision" = "ask" ] && ok "pkg-check warning asks on rewrite+warn (compound wrap)" || bad "pkg-check rewrite+warn decision -> $decision"
case "$reason" in
  *"ctx-guard warned apt-get install curl: "*) ok "pkg-check reason present on rewrite+warn" ;;
  *) bad "pkg-check rewrite+warn reason -> $reason" ;;
esac

reason=$(CTX_GUARD_PKG_CHECK=0 pkg_hook_field "$PIPE_CMD" permissionDecisionReason)
case "$reason" in
  *"ctx-guard warned"*) bad "pkg-check disabled via CTX_GUARD_PKG_CHECK=0 -> $reason" ;;
  *) ok "pkg-check disabled via CTX_GUARD_PKG_CHECK=0" ;;
esac

# Every checked install leaves one pkg_guard stats event (pkg_hook_field runs
# each command twice, so 2 commands -> 4 events): ecosystem, decision,
# reason code and package name -- never the command line itself.
pkg_stats=$(python3 - "$CTX_GUARD_STATS_FILE" <<'PY'
import json, sys
raw = open(sys.argv[1]).read()
evs = [json.loads(l) for l in raw.splitlines() if l.strip()]
pg = [e for e in evs if e.get("kind") == "pkg_guard"]
leaked = "get.example.com" in raw or "install.sh" in raw
print(len(pg), sorted({e.get("reason_code") for e in pg}), "leak" if leaked else "clean")
PY
)
[ "$pkg_stats" = "4 ['bypass_flag', 'pipe_to_shell'] clean" ] \
  && ok "pkg_guard stats events recorded without the command line" \
  || bad "pkg_guard stats events -> $pkg_stats"
pg_json=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE" --json \
  | python3 -c 'import json,sys; pg=json.load(sys.stdin)["pkg_guard"]; print(pg["checked"], pg["warned"], pg["blocked"])')
[ "$pg_json" = "4 4 0" ] && ok "ctx-guard-stats --json reports pkg_guard" || bad "pkg_guard json -> $pg_json"

# Generated wrapper commands must remain safe when the runtime path contains
# spaces or shell metacharacters.
QUOTED_RUN="$SCRATCH/ctx guard;run"
cp "$DIR/bin/ctx-guard-run" "$QUOTED_RUN"
chmod +x "$QUOTED_RUN"
quoted=$(CTX_GUARD_RUN="$QUOTED_RUN" rewrite_claude "npm test")
case "$quoted" in
  *"| '$QUOTED_RUN' --filter "*)
    ok "wrapper path is shell-quoted"
    ;;
  *)
    bad "wrapper path is not shell-quoted -> $quoted"
    ;;
esac

# --- ctx-guard-run ----------------------------------------------------------

echo "== ctx-guard-run =="

SMALL="$SCRATCH/small.sh"
echo 'echo hello' > "$SMALL"
out=$(CTX_GUARD_AGENT=claude-code "$CTX_GUARD_RUN" "$SMALL")
[ "$out" = "hello" ] && ok "small output passed through untouched" || bad "small output -> $out"

wrapped=$(rewrite_claude "printf 'a\n'; printf 'b\n'")
: > "$CTX_GUARD_STATS_FILE"
(unset CTX_GUARD_AGENT; eval "$wrapped" >/dev/null)
logged_agent=$(python3 -c '
import json, sys
events = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print([e["agent"] for e in events if e["kind"] == "ctx_guard_run"][-1])
' "$CTX_GUARD_STATS_FILE")
[ "$logged_agent" = "claude-code" ] && ok "wrapped command logs the hook's agent, not unknown" || bad "wrapped command logged agent '$logged_agent'"

SAVINGS_REPO="$SCRATCH/savings-repo"
git init -q "$SAVINGS_REPO"
for i in $(seq 1 40); do
  git -C "$SAVINGS_REPO" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "commit number $i with a reasonably long message body"
done
: > "$CTX_GUARD_STATS_FILE"
(cd "$SAVINGS_REPO" && rewrite_claude "git log" >/dev/null)
rewrite_saved=$(python3 -c '
import json, sys
events = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
print([e.get("saved_bytes", 0) for e in events if e["kind"] == "rewrite"][-1])
' "$CTX_GUARD_STATS_FILE")
[ "$rewrite_saved" -gt 0 ] 2>/dev/null && ok "read-only rewrite records measured saved_bytes ($rewrite_saved)" || bad "rewrite saved_bytes -> '$rewrite_saved'"

SECRET="$SCRATCH/secret.sh"
{
  echo '#!/usr/bin/env bash'
  echo 'echo "Authorization: Bearer super-secret-bearer-token"'
  echo 'echo "API_KEY=super-secret-api-key"'
} > "$SECRET"
secret_out=$(CTX_GUARD_AGENT=claude-code "$CTX_GUARD_RUN" "$SECRET")
if [[ "$secret_out" == *"super-secret-bearer-token"* || "$secret_out" == *"super-secret-api-key"* ]]; then
  bad "common credential patterns leaked to tool output"
else
  ok "common credential patterns redacted from tool output"
fi

BIG="$SCRATCH/big.sh"
{
  echo '#!/usr/bin/env bash'
  for i in $(seq 1 300); do echo "echo line$i"; done
  echo 'echo FAIL: assertion boom'
} > "$BIG"
out=$(CTX_GUARD_AGENT=claude-code "$CTX_GUARD_RUN" "$BIG")
echo "$out" | grep -q "output compressed" && ok "large output compressed" || bad "large output not compressed"
echo "$out" | grep -q "FAIL: assertion boom" && ok "error line surfaced in compressed output" || bad "error line not surfaced"

logfile=$(find "$CTX_GUARD_LOG_DIR" -name 'run-*' | head -1)
if [ -n "$logfile" ]; then
  ok "log archived"
  perm=$(mode_of "$logfile")
  [ "$perm" = "600" ] && ok "log file mode 600" || bad "log file mode $perm (want 600)"
else
  bad "no log archived"
fi

perm=$(mode_of "$CTX_GUARD_LOG_DIR")
[ "$perm" = "700" ] && ok "LOG_DIR mode 700" || bad "LOG_DIR mode $perm (want 700)"

# retention: a stale log should be pruned on the next run
touch -t 202001010000 "$CTX_GUARD_LOG_DIR/run-stale"
SMALL2="$SCRATCH/small2.sh"; echo 'echo hi' > "$SMALL2"
"$CTX_GUARD_RUN" "$SMALL2" >/dev/null
if [ -f "$CTX_GUARD_LOG_DIR/run-stale" ]; then
  bad "stale log not pruned by retention"
else
  ok "stale log pruned by retention"
fi

# sandboxed agents (e.g. Claude Code) cannot write /tmp/ctx-guard-<uid>: the
# wrapper must degrade to $TMPDIR instead of failing the wrapped command.
RO="$SCRATCH/readonly"
mkdir -p "$RO"
chmod 500 "$RO"
FB_TMP="$SCRATCH/fallback-tmp"
mkdir -p "$FB_TMP"
SMALL3="$SCRATCH/small3.sh"; echo 'echo fallback-ok' > "$SMALL3"
out=$(CTX_GUARD_LOG_DIR="$RO/logs" CTX_GUARD_STATE_DIR="$RO/state" \
      TMPDIR="$FB_TMP" "$CTX_GUARD_RUN" "$SMALL3" 2>/dev/null)
[ "$out" = "fallback-ok" ] && ok "unwritable log dir falls back instead of failing" \
  || bad "unwritable log dir -> $out"
if find "$FB_TMP/ctx-guard-$(id -u)/logs" -name 'run-*' 2>/dev/null | grep -q .; then
  ok "fallback log archived under \$TMPDIR"
else
  bad "no fallback log under \$TMPDIR"
fi

# last resort: nowhere writable at all -- still run the command, just uncapped.
SMALL4="$SCRATCH/small4.sh"; echo 'echo passthrough-ok' > "$SMALL4"
out=$(CTX_GUARD_LOG_DIR="$RO/logs" CTX_GUARD_STATE_DIR="$RO/state" \
      TMPDIR="$RO/tmp" "$CTX_GUARD_RUN" "$SMALL4" 2>/dev/null)
[ "$out" = "passthrough-ok" ] && ok "no writable dir anywhere: command still runs" \
  || bad "no writable dir anywhere -> $out"
chmod 700 "$RO"

# --- default stats location (persistent XDG state dir) ---------------------
# HOME/XDG_STATE_HOME/TMPDIR always point into $SCRATCH: never the real ~/.local/state.
SL="$SCRATCH/sl"; mkdir -p "$SL/tmp"
SLS="$SL/run.sh"; echo 'echo sl-ok' > "$SLS"
sl_run() { # sl_run <extra env assignments...>; clears all stats overrides
  echo 'echo sl-ok' > "$SLS"
  env -u CTX_GUARD_STATE_DIR -u CTX_GUARD_STATS_FILE -u XDG_STATE_HOME \
      CTX_GUARD_LOG_DIR="$SL/logs" TMPDIR="$SL/tmp" HOME="$SL/home" "$@" \
      "$CTX_GUARD_RUN" "$SLS" 2>/dev/null
}
sl_py() { # sl_py <extra env...> -- print STATS_FILE and write one event via hooks lib
  env -u CTX_GUARD_STATE_DIR -u CTX_GUARD_STATS_FILE -u XDG_STATE_HOME \
      TMPDIR="$SL/tmp" HOME="$SL/home" "$@" python3 -c '
import sys; sys.path.insert(0, sys.argv[1] + "/hooks/lib")
import ctx_guard_common as c
c.record_stats_event("t"); print(c.stats_write_path())' "$DIR"
}

mkdir -p "$SL/home"
out=$(sl_run); [ "$out" = "sl-ok" ] && ok "default stats: command output intact" || bad "default stats -> $out"
[ -f "$SL/home/.local/state/ctx-guard/stats.jsonl" ] && ok "default stats under \$HOME/.local/state/ctx-guard" \
  || bad "default stats not under \$HOME/.local/state/ctx-guard"
[ "$(mode_of "$SL/home/.local/state/ctx-guard")" = "700" ] && ok "persistent stats dir mode 700" || bad "persistent stats dir mode"
[ "$(mode_of "$SL/home/.local/state/ctx-guard/stats.jsonl")" = "600" ] && ok "persistent stats file mode 600" || bad "persistent stats file mode"

sl_run XDG_STATE_HOME="$SL/xdg" >/dev/null
[ -f "$SL/xdg/ctx-guard/stats.jsonl" ] && ok "XDG_STATE_HOME honored" || bad "XDG_STATE_HOME ignored"

sl_run XDG_STATE_HOME="$SL/xdg" CTX_GUARD_STATE_DIR="$SL/sd" >/dev/null
[ -f "$SL/sd/stats.jsonl" ] && ok "CTX_GUARD_STATE_DIR beats XDG default" || bad "STATE_DIR precedence"
sl_run XDG_STATE_HOME="$SL/xdg" CTX_GUARD_STATE_DIR="$SL/sd2" CTX_GUARD_STATS_FILE="$SL/explicit/s.jsonl" >/dev/null
[ -f "$SL/explicit/s.jsonl" ] && [ ! -e "$SL/sd2/stats.jsonl" ] && ok "CTX_GUARD_STATS_FILE beats STATE_DIR" || bad "STATS_FILE precedence"

# hooks lib: same rules
p=$(sl_py)
[ "$p" = "$SL/home/.local/state/ctx-guard/stats.jsonl" ] && ok "hooks lib default matches run" || bad "hooks lib default -> $p"
p=$(sl_py XDG_STATE_HOME="$SL/xdg2")
[ "$p" = "$SL/xdg2/ctx-guard/stats.jsonl" ] && [ -f "$p" ] && ok "hooks lib honors XDG_STATE_HOME" || bad "hooks lib XDG -> $p"
p=$(sl_py CTX_GUARD_STATE_DIR="$SL/sd3")
[ "$p" = "$SL/sd3/stats.jsonl" ] && ok "hooks lib STATE_DIR override" || bad "hooks lib STATE_DIR -> $p"
p=$(sl_py CTX_GUARD_STATE_DIR="$SL/sd3" CTX_GUARD_STATS_FILE="$SL/e2/s.jsonl")
[ "$p" = "$SL/e2/s.jsonl" ] && [ -f "$p" ] && ok "hooks lib STATS_FILE override" || bad "hooks lib STATS_FILE -> $p"

# ctx-guard-stats reads the same default
out=$(env -u CTX_GUARD_STATE_DIR -u CTX_GUARD_STATS_FILE -u XDG_STATE_HOME HOME="$SL/home" \
      python3 "$DIR/bin/ctx-guard-stats" --json)
echo "$out" | grep -q '"events": [1-9]' && ok "ctx-guard-stats reads default location" || bad "stats default read"

# fallback: unwritable persistent dir -> legacy runtime root (/tmp/ctx-guard-<uid>;
# CTX_GUARD_RUNTIME_ROOT redirects it so tests never touch the real one).
RO2="$SCRATCH/ro2"; mkdir -p "$RO2"; chmod 500 "$RO2"
out=$(sl_run HOME="$RO2/home" CTX_GUARD_RUNTIME_ROOT="$SL/rt1"); [ "$out" = "sl-ok" ] && ok "unwritable persistent stats dir: command still runs" || bad "persistent fallback -> $out"
[ -f "$SL/rt1/state/stats.jsonl" ] && ok "run falls back to legacy runtime state dir" || bad "run legacy fallback missing"
p=$(sl_py HOME="$RO2/home" CTX_GUARD_RUNTIME_ROOT="$SL/rt2")
[ "$p" = "$SL/rt2/state/stats.jsonl" ] && [ -f "$p" ] && ok "hooks lib falls back to legacy runtime state dir" || bad "hooks lib fallback -> $p"
chmod 700 "$RO2"

# --- stats.jsonl (written by ctx-guard-run above) --------------------------

echo "== stats logging =="

[ -f "$CTX_GUARD_STATS_FILE" ] && ok "stats.jsonl created" || bad "stats.jsonl missing"
if [ -f "$CTX_GUARD_STATS_FILE" ]; then
  n_events=$(wc -l < "$CTX_GUARD_STATS_FILE" | tr -d ' ')
  [ "$n_events" -ge 2 ] && ok "stats.jsonl has events from both ctx-guard-run calls ($n_events)" \
                        || bad "expected >=2 stats events, got $n_events"

  compressed_line=$(grep -m1 '"compressed":true' "$CTX_GUARD_STATS_FILE" || true)
  [ -n "$compressed_line" ] && ok "a 'compressed:true' event was recorded" || bad "no compressed event found"

  orig=$(echo "$compressed_line" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["original_bytes"])' 2>/dev/null || echo "")
  ret=$(echo "$compressed_line" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["returned_bytes"])' 2>/dev/null || echo "")
  if [ -n "$orig" ] && [ -n "$ret" ] && [ "$orig" -gt "$ret" ]; then
    ok "measured original_bytes ($orig) > returned_bytes ($ret)"
  else
    bad "expected original_bytes > returned_bytes, got orig=$orig ret=$ret"
  fi
fi

# --- ctx-guard-stats CLI -----------------------------------------------------

echo "== ctx-guard-stats =="

out=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE" --json)
echo "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["measured"]["commands_wrapped"] >= 2' \
  && ok "ctx-guard-stats --json reports measured commands_wrapped" \
  || bad "ctx-guard-stats --json output invalid -> $out"

saved=$(echo "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["measured"]["saved_bytes"])')
[ "$saved" -gt 0 ] && ok "ctx-guard-stats reports saved_bytes > 0 ($saved)" || bad "saved_bytes not > 0 -> $saved"

text_out=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE" --verbose)
echo "$text_out" | grep -q "MEASURED" && ok "--verbose stats output present" || bad "--verbose output missing MEASURED section"
echo "$text_out" | grep -q "OBSERVED" && ok "--verbose output has OBSERVED section" || bad "--verbose output missing OBSERVED section"

# Default view is the one-line gauge, not the full report.
gauge_out=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE")
gauge_lines=$(printf '%s\n' "$gauge_out" | wc -l | tr -d ' ')
[ "$gauge_lines" = "1" ] && ok "default stats output is a single line" || bad "default output was $gauge_lines lines -> $gauge_out"
echo "$gauge_out" | grep -q "saved" && ok "gauge reports saved bytes" || bad "gauge missing savings -> $gauge_out"
echo "$gauge_out" | grep -q "MEASURED" && bad "default output should not print the full report" || ok "default output omits the full report"

# Bars are decoration only: captured output is not a TTY, so it must stay plain.
echo "$gauge_out" | grep -q "█" && bad "bars leaked into non-TTY output" || ok "no bars in piped stats output"
printf '%s' "$gauge_out" | grep -q "$(printf '\033')" && bad "ANSI escapes leaked into piped output" || ok "no ANSI escapes in piped output"

bar_out=$(CTX_GUARD_BARS=always python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE")
echo "$bar_out" | grep -q "█" && ok "CTX_GUARD_BARS=always renders the gauge bar" || bad "CTX_GUARD_BARS=always produced no bars -> $bar_out"
bar_lines=$(printf '%s\n' "$bar_out" | wc -l | tr -d ' ')
[ "$bar_lines" = "1" ] && ok "gauge with bars is still a single line" || bad "gauge with bars was $bar_lines lines -> $bar_out"

verbose_bars=$(CTX_GUARD_BARS=always python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE" --verbose)
echo "$verbose_bars" | grep -q "█" && ok "--verbose renders bars too" || bad "--verbose produced no bars"
echo "$verbose_bars" | grep -q "MEASURED" && ok "--verbose with bars keeps MEASURED section" || bad "--verbose with bars missing MEASURED section"

never_out=$(CTX_GUARD_BARS=never python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE")
echo "$never_out" | grep -q "█" && bad "CTX_GUARD_BARS=never still drew bars" || ok "CTX_GUARD_BARS=never suppresses bars"

# An ASCII-only stdout must degrade to '#'/'-', never raise UnicodeEncodeError.
ascii_out=$(CTX_GUARD_BARS=always LC_ALL=C PYTHONIOENCODING=ascii python3 "$DIR/bin/ctx-guard-stats" --stats-file "$CTX_GUARD_STATS_FILE" 2>&1)
echo "$ascii_out" | grep -q "UnicodeEncodeError" && bad "ASCII stdout crashed -> $ascii_out" || ok "ASCII stdout does not crash"
echo "$ascii_out" | grep -q "#" && ok "ASCII stdout falls back to '#' bars" || bad "no ASCII bar fallback -> $ascii_out"

# release-please bumps version.txt and hooks/lib/version.py independently; if
# one updater ever stops matching, this is where it shows up.
file_version=$(tr -d '[:space:]' < "$DIR/version.txt")
reported=$(python3 "$DIR/bin/ctx-guard-stats" --version)
[ "$reported" = "ctx-guard $file_version" ] \
  && ok "ctx-guard-stats --version matches version.txt ($file_version)" \
  || bad "version mismatch: version.txt=$file_version, --version=$reported"

uninstall_version=$(python3 "$DIR/bin/ctx-guard-uninstall" --version)
[ "$uninstall_version" = "ctx-guard $file_version" ] \
  && ok "ctx-guard-uninstall --version matches version.txt" \
  || bad "uninstall version mismatch -> $uninstall_version"

echo "$file_version" | grep -qE '^[0-9]+\.[0-9]+\.[0-9]+$' \
  && ok "version.txt holds a bare semver" \
  || bad "version.txt is not semver -> $file_version"

python3 -c "
import json, sys
m = json.load(open('$DIR/.release-please-manifest.json'))
sys.exit(0 if m.get('.') == '$file_version' else 1)
" && ok "release-please manifest agrees with version.txt" \
  || bad "manifest and version.txt disagree"

# Observed-only log: nothing was wrapped, so there is no ratio -- but the
# gauge should still report the volume it does know about.
obs_file="$SCRATCH/observed-only.jsonl"
printf '%s\n' \
  '{"ts":1,"agent":"claude-code","kind":"tool_output","tool_name":"Bash","result_bytes":2048}' \
  '{"ts":2,"agent":"claude-code","kind":"rewrite","rule":"git-status"}' > "$obs_file"
obs_out=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$obs_file")
echo "$obs_out" | grep -q "no measured savings yet" \
  && ok "gauge reports no measured savings without wrapped commands" \
  || bad "gauge missing empty-state text -> $obs_out"
echo "$obs_out" | grep -q "2.0KB tool output" \
  && ok "gauge reports observed tool output volume" \
  || bad "gauge missing observed volume -> $obs_out"
echo "$obs_out" | grep -q "1 rewrite  " \
  && ok "gauge singularizes a lone rewrite" \
  || bad "gauge rewrite count wrong -> $obs_out"
echo "$obs_out" | grep -qE "[0-9]%" \
  && bad "gauge invented a percentage with no measured data -> $obs_out" \
  || ok "gauge shows no percentage without measured data"

# Per-agent savings: rewrite saved_bytes count toward the headline and each
# agent gets its own saved bytes/tokens.
agent_file="$SCRATCH/per-agent.jsonl"
printf '%s\n' \
  '{"ts":1,"agent":"claude-code","kind":"ctx_guard_run","original_bytes":10000,"returned_bytes":2000,"compressed":true}' \
  '{"ts":2,"agent":"claude-code","kind":"rewrite","rule":"git-log","saved_bytes":4000}' \
  '{"ts":3,"agent":"copilot-cli","kind":"rewrite","rule":"git-diff","saved_bytes":8000}' > "$agent_file"
agent_json=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$agent_file" --json)
echo "$agent_json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["measured"]["saved_bytes"] == 20000, d["measured"]
a = d["by_agent"]
assert a["claude-code"] == {"saved_bytes": 12000, "saved_tokens_est": 3000}, a
assert a["copilot-cli"] == {"saved_bytes": 8000, "saved_tokens_est": 2000}, a
' && ok "stats --json attributes rewrite+run savings per agent" \
  || bad "by_agent savings wrong -> $agent_json"
agent_gauge=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$agent_file")
echo "$agent_gauge" | grep -q "claude-code" && echo "$agent_gauge" | grep -q "copilot-cli" \
  && ok "gauge lists each agent's savings" \
  || bad "gauge missing per-agent savings -> $agent_gauge"

# --breakdown: fixture spans 2 days, 2 ISO weeks (01-26 -> 02-01, 02-02 -> 02-08)
# and 2 months. ts values are 12:00 UTC on 2026-01-30 and 2026-02-02.
bd_file="$SCRATCH/breakdown.jsonl"
printf '%s\n' \
  '{"ts":1769774400,"agent":"claude-code","kind":"ctx_guard_run","original_bytes":40000,"returned_bytes":4000,"compressed":true}' \
  '{"ts":1769774401,"agent":"claude-code","kind":"ctx_guard_run","original_bytes":8000,"returned_bytes":8000,"compressed":false}' \
  '{"ts":1770033600,"agent":"claude-code","kind":"ctx_guard_run","original_bytes":8000,"returned_bytes":2000,"compressed":true}' \
  '{"ts":1770033601,"agent":"claude-code","kind":"rewrite","rule":"git-log","saved_bytes":4000}' \
  '{"ts":1770033602,"agent":"claude-code","kind":"tool_output","tool_name":"Bash","result_bytes":999}' > "$bd_file"
bd() { python3 "$DIR/bin/ctx-guard-stats" --stats-file "$bd_file" "$@"; }
bd_all=$(bd --breakdown)
for hdr in "Daily Breakdown" "Weekly Breakdown" "Monthly Breakdown"; do
  echo "$bd_all" | grep -q "$hdr" && ok "--breakdown prints $hdr" || bad "--breakdown missing $hdr -> $bd_all"
done
echo "$bd_all" | grep -q "01-26 → 02-01" && echo "$bd_all" | grep -q "02-02 → 02-08" \
  && ok "--breakdown weekly rows show Mon→Sun ranges" || bad "weekly ranges wrong -> $bd_all"
echo "$bd_all" | grep -qE "^(2026-01-30|2026-02-02) " \
  && ok "--breakdown daily rows present" || bad "daily rows missing -> $bd_all"
[ "$(echo "$bd_all" | grep -c '^TOTAL')" = "3" ] \
  && ok "--breakdown all prints a TOTAL row per section" || bad "expected 3 TOTAL rows -> $bd_all"
bd_daily=$(bd --breakdown daily)
[ "$(echo "$bd_daily" | grep -cE '^2026-')" = "2" ] && ! echo "$bd_daily" | grep -q "Weekly" \
  && ok "--breakdown daily shows 2 day rows only" || bad "daily breakdown wrong -> $bd_daily"
echo "$bd_daily" | grep '^TOTAL' | grep -qE "3 +14\.0K +3\.5K +11\.5K +[0-9.]+%" \
  && ok "--breakdown TOTAL cmds/input/output/saved in tokens" || bad "TOTAL row wrong -> $bd_daily"
echo "$bd_daily" | grep -q $'\033' && bad "colour leaked into piped breakdown" || ok "no colour in piped breakdown"
CTX_GUARD_BARS=always bd --breakdown daily | grep -q $'\033' \
  && ok "Save% coloured when CTX_GUARD_BARS=always" || bad "no colour with CTX_GUARD_BARS=always"
bd_json=$(bd --breakdown --json)
echo "$bd_json" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert len(d["daily"]) == 2 and len(d["weekly"]) == 2 and len(d["monthly"]) == 2, d
assert d["totals"]["commands"] == 3, d["totals"]
assert d["totals"]["original_bytes"] == 56000 and d["totals"]["returned_bytes"] == 14000, d["totals"]
assert d["totals"]["saved_bytes"] == 46000, d["totals"]
assert sum(g["saved_bytes"] for g in d["daily"]) == 46000, d["daily"]
' && ok "--breakdown --json valid with groups and totals" || bad "breakdown json wrong -> $bd_json"
bd_m_file="$SCRATCH/breakdown-measured.jsonl"
printf '%s\n' \
  '{"ts":1769774400,"agent":"claude-code","kind":"ctx_guard_run","original_bytes":4000,"returned_bytes":1000}' \
  '{"ts":1769774401,"agent":"claude-code","kind":"rewrite","rule":"git-status","original_bytes":800,"returned_bytes":400,"saved_bytes":400}' > "$bd_m_file"
python3 "$DIR/bin/ctx-guard-stats" --stats-file "$bd_m_file" --breakdown daily --json | python3 -c '
import json, sys
t = json.load(sys.stdin)["totals"]
assert (t["commands"], t["original_bytes"], t["returned_bytes"], t["saved_bytes"]) == (2, 4800, 1400, 3400), t
assert t["saved_pct"] == 70.8, t
' && ok "--breakdown counts measured rewrites in input/output, not only saved" \
  || bad "measured rewrite breakdown wrong"
bd_since=$(bd --breakdown --since 1d)
echo "$bd_since" | grep -q "2026-01-30" \
  && bad "--since did not filter breakdown -> $bd_since" || ok "--since filters breakdown data"

# --- context_monitor.py: Claude Code context-window thresholds ------------

echo "== context_monitor.py (Claude Code transcript-based window) =="

TRANSCRIPT="$SCRATCH/transcript.jsonl"
python3 -c "print('x' * (int(0.55 * 200000 * 4)))" > "$TRANSCRIPT"

monitor_claude() {
  # $1 = session id
  python3 - "$TRANSCRIPT" "$1" <<'PY' | CTX_GUARD_AGENT=claude-code python3 "$DIR/hooks/context_monitor.py"
import json, sys
print(json.dumps({"transcript_path": sys.argv[1], "session_id": sys.argv[2], "tool_name": "bash", "tool_response": {"stdout": "ok"}}))
PY
}

out=$(monitor_claude "sess-1")
echo "$out" | grep -q "Context is ~50% full" && ok "50% threshold fires" || bad "50% threshold did not fire -> $out"

out=$(monitor_claude "sess-1")
[ -z "$out" ] && ok "threshold fires once per session" || bad "threshold re-fired -> $out"

out=$(monitor_claude "../../etc/passwd")
[ -f "$CTX_GUARD_STATE_DIR/unknown.fired" ] && ok "malicious session_id sanitized to 'unknown'" || bad "session_id not sanitized"
[ ! -e "$CTX_GUARD_STATE_DIR/../../etc/passwd.fired" ] && ok "no path traversal outside STATE_DIR" || bad "path traversal occurred"

perm=$(mode_of "$CTX_GUARD_STATE_DIR")
[ "$perm" = "700" ] && ok "STATE_DIR mode 700" || bad "STATE_DIR mode $perm (want 700)"

# --- context_monitor.py: Copilot CLI payload (no transcript, has toolResult) --

echo "== context_monitor.py (Copilot CLI payload) =="

payload=$(python3 -c 'import json; print(json.dumps({"sessionId": "copi-1", "toolName": "bash", "toolResult": {"textResultForLlm": "x" * 400}}))')
out=$(echo "$payload" | CTX_GUARD_AGENT=copilot-cli python3 "$DIR/hooks/context_monitor.py"; echo "EXIT:$?")
[[ "$out" == *"EXIT:0"* ]] && ok "Copilot payload without transcript_path exits 0" || bad "Copilot payload crashed -> $out"

tool_output_line=$(grep '"kind":"tool_output"' "$CTX_GUARD_STATS_FILE" | grep '"agent":"copilot-cli"' | tail -1 || true)
[ -n "$tool_output_line" ] && ok "tool_output stats event recorded for Copilot payload" || bad "no tool_output stats event found"
bytes_recorded=$(echo "$tool_output_line" | python3 -c 'import json,sys; print(json.loads(sys.stdin.read())["result_bytes"])' 2>/dev/null || echo "")
[ "$bytes_recorded" = "400" ] && ok "tool_output result_bytes measured correctly (400)" || bad "result_bytes -> $bytes_recorded (want 400)"

# --- Antigravity CLI: install, run the hook as agy would, uninstall ----------

echo "== Antigravity CLI install/uninstall =="

AGY_HOME="$SCRATCH/agy-home"
mkdir -p "$AGY_HOME/.gemini/antigravity-cli" "$AGY_HOME/.gemini/config"
printf '{ "other-hook": {"Stop": [{"command": "./x.sh"}]} }' > "$AGY_HOME/.gemini/config/hooks.json"
cp "$AGY_HOME/.gemini/config/hooks.json" "$SCRATCH/agy-hooks.orig"
HOME="$AGY_HOME" bash "$DIR/install.sh" --agents antigravity-cli >/dev/null

agy_cmd=$(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(c["ctx-guard"]["PreToolUse"][0]["hooks"][0]["command"])' \
  "$AGY_HOME/.gemini/config/hooks.json" 2>/dev/null || echo "")
[ -n "$agy_cmd" ] && ok "install adds the ctx-guard hook for Antigravity CLI" || bad "no ctx-guard hook in Antigravity hooks.json"

payload=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); p["toolCall"]["args"]["CommandLine"]="git status"; print(json.dumps(p))' \
  "$DIR/tests/fixtures/antigravity/pre_tool_use_run_command.json")
out=$(echo "$payload" | HOME="$AGY_HOME" sh -c "$agy_cmd")
[[ "$out" == *'"CommandLine": "git status --porcelain=v1 -b"'* ]] && ok "installed agy hook rewrites run_command" || bad "agy rewrite -> $out"
out=$(echo '{"toolCall": {"name": "run_command", "args": {"CommandLine": "echo hi"}}}' | HOME="$AGY_HOME" sh -c "$agy_cmd")
[ "$out" = '{"decision": "allow"}' ] && ok "installed agy hook prints an explicit allow on pass-through" || bad "agy pass-through -> $out"

HOME="$AGY_HOME" python3 "$AGY_HOME/.ctx-guard/bin/ctx-guard-uninstall" >/dev/null
cmp -s "$SCRATCH/agy-hooks.orig" "$AGY_HOME/.gemini/config/hooks.json" \
  && ok "uninstall restores Antigravity hooks.json byte-identical" || bad "Antigravity hooks.json changed after uninstall"

# --- Codex CLI: install, run the hook as Codex would, uninstall --------------

echo "== Codex CLI install/uninstall =="

CODEX_TEST_HOME="$SCRATCH/codex-home"
mkdir -p "$CODEX_TEST_HOME/.codex"
printf '{"hooks": {"PreToolUse": [{"matcher": "^Bash$", "hooks": [{"type": "command", "command": "./mine.sh"}]}]}}' \
  > "$CODEX_TEST_HOME/.codex/hooks.json"
cp "$CODEX_TEST_HOME/.codex/hooks.json" "$SCRATCH/codex-hooks.orig"
HOME="$CODEX_TEST_HOME" bash "$DIR/install.sh" --agents codex-cli >/dev/null

codex_cmd=$(python3 -c 'import json,sys; g=json.load(open(sys.argv[1]))["hooks"]["PreToolUse"]; print(g[-1]["hooks"][0]["command"])' \
  "$CODEX_TEST_HOME/.codex/hooks.json" 2>/dev/null || echo "")
[[ "$codex_cmd" == CTX_GUARD_AGENT=codex-cli* ]] && ok "install adds the ctx-guard hook for Codex CLI" || bad "no ctx-guard hook in Codex hooks.json -> $codex_cmd"

payload=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); p["tool_input"]["command"]="git status"; print(json.dumps(p))' \
  "$DIR/tests/fixtures/codex/pre_tool_use_bash.json")
out=$(echo "$payload" | HOME="$CODEX_TEST_HOME" sh -c "$codex_cmd")
[[ "$out" == *'"updatedInput": {"command": "git status --porcelain=v1 -b"}'* ]] && ok "installed Codex hook rewrites Bash" || bad "Codex rewrite -> $out"

HOME="$CODEX_TEST_HOME" python3 "$CODEX_TEST_HOME/.ctx-guard/bin/ctx-guard-uninstall" >/dev/null
cmp -s "$SCRATCH/codex-hooks.orig" "$CODEX_TEST_HOME/.codex/hooks.json" \
  && ok "uninstall restores Codex hooks.json byte-identical" || bad "Codex hooks.json changed after uninstall"

# --- Agent selection: --agents, detection, per-agent uninstall ---------------

echo "== agent selection =="

# Only /usr/bin and /bin on PATH, so agents installed on this machine
# (claude, codex, ...) can't leak into detection.
MIN_PATH="/usr/bin:/bin"
json_eq() { python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])) != json.load(open(sys.argv[2])))' "$1" "$2"; }

SEL_HOME="$SCRATCH/sel-home"
mkdir -p "$SEL_HOME/.claude" "$SEL_HOME/.codex"
printf '{"theme": "dark"}' > "$SEL_HOME/.claude/settings.json"
cp "$SEL_HOME/.claude/settings.json" "$SCRATCH/sel-claude.orig"
HOME="$SEL_HOME" bash "$DIR/install.sh" --agents codex-cli >/dev/null
cmp -s "$SCRATCH/sel-claude.orig" "$SEL_HOME/.claude/settings.json" && [ ! -e "$SEL_HOME/.claude/agents" ] && [ ! -e "$SEL_HOME/.claude/CLAUDE.md" ] \
  && ok "--agents codex-cli leaves Claude Code untouched" || bad "--agents codex-cli touched ~/.claude"
[ ! -e "$SEL_HOME/.copilot" ] && ok "--agents codex-cli creates no ~/.copilot" || bad "~/.copilot created for an unselected agent"
[ -f "$SEL_HOME/.codex/hooks.json" ] && ok "--agents codex-cli sets up Codex" || bad "Codex not set up"

# Re-install with Claude added, then with Claude left out again: removed.
HOME="$SEL_HOME" bash "$DIR/install.sh" --agents claude-code,codex-cli >/dev/null
grep -q pre_bash_rewrite.py "$SEL_HOME/.claude/settings.json" && ok "re-install adds Claude Code" || bad "Claude Code not added"
HOME="$SEL_HOME" bash "$DIR/install.sh" --agents codex-cli >/dev/null
json_eq "$SCRATCH/sel-claude.orig" "$SEL_HOME/.claude/settings.json" && [ ! -e "$SEL_HOME/.claude/agents/researcher.md" ] \
  && ok "re-install without Claude Code removes it" || bad "deselected Claude Code still set up"
installed=$(python3 -c 'import json,sys; print(",".join(json.load(open(sys.argv[1]))["installed_agents"]))' "$SEL_HOME/.ctx-guard/install-manifest.json")
[ "$installed" = "codex-cli" ] && ok "manifest lists only the selected agents" || bad "installed_agents -> $installed"

# Per-agent uninstall keeps the rest; a full uninstall then clears everything.
HOME="$SEL_HOME" bash "$DIR/install.sh" --agents claude-code,codex-cli >/dev/null
HOME="$SEL_HOME" python3 "$SEL_HOME/.ctx-guard/bin/ctx-guard-uninstall" --agents claude-code >/dev/null
json_eq "$SCRATCH/sel-claude.orig" "$SEL_HOME/.claude/settings.json" && ok "uninstall --agents claude-code restores Claude Code" || bad "Claude Code settings not restored"
grep -q CTX_GUARD_AGENT=codex-cli "$SEL_HOME/.codex/hooks.json" && [ -d "$SEL_HOME/.ctx-guard" ] \
  && ok "uninstall --agents claude-code keeps Codex and ~/.ctx-guard" || bad "partial uninstall removed too much"
HOME="$SEL_HOME" python3 "$SEL_HOME/.ctx-guard/bin/ctx-guard-uninstall" >/dev/null
[ ! -e "$SEL_HOME/.codex/hooks.json" ] && [ ! -e "$SEL_HOME/.ctx-guard" ] && ok "full uninstall removes the rest" || bad "full uninstall left files"

out=$(HOME="$SEL_HOME" bash "$DIR/install.sh" --agents nope 2>&1; echo "EXIT:$?")
[[ "$out" == *"unknown agent nope"* && "$out" == *"EXIT:2"* ]] && ok "unknown --agents value rejected" || bad "--agents nope -> $out"

# No --agents and no terminal: the detected agents only.
DET_HOME="$SCRATCH/det-home"
mkdir -p "$DET_HOME/.copilot"
HOME="$DET_HOME" PATH="$MIN_PATH" bash "$DIR/install.sh" < /dev/null >/dev/null
[ -f "$DET_HOME/.copilot/hooks/ctx-guard.json" ] && [ ! -e "$DET_HOME/.claude" ] \
  && ok "without --agents, only detected agents are set up" || bad "detection install wrong"
EMPTY_HOME="$SCRATCH/empty-home"
mkdir -p "$EMPTY_HOME"
out=$(HOME="$EMPTY_HOME" PATH="$MIN_PATH" bash "$DIR/install.sh" < /dev/null 2>&1; echo "EXIT:$?")
[[ "$out" == *"No supported agent found"* && "$out" == *"EXIT:1"* && ! -e "$EMPTY_HOME/.ctx-guard" ]] \
  && ok "nothing detected and no --agents: stops before writing" || bad "empty detection -> $out"

# --- curl installer (get.sh) and the ctx-guard command ------------------------

echo "== get.sh and ctx-guard =="

sha256_file() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }

# A release-shaped tarball of the working tree: one top-level directory.
STAGE="$SCRATCH/stage/ctx-guard-9.9.9"
mkdir -p "$STAGE"
cp -R "$DIR/install.sh" "$DIR/bin" "$DIR/hooks" "$DIR/agents" "$STAGE/"
find "$STAGE" -name __pycache__ -prune -exec rm -rf {} +
tar -czf "$SCRATCH/ctx-guard-9.9.9.tar.gz" -C "$SCRATCH/stage" ctx-guard-9.9.9
GOOD_SHA=$(sha256_file "$SCRATCH/ctx-guard-9.9.9.tar.gz")

GET_HOME="$SCRATCH/get-home"
mkdir -p "$GET_HOME/.codex"
out=$(HOME="$GET_HOME" CTX_GUARD_VERSION=9.9.9 CTX_GUARD_SHA256="$GOOD_SHA" \
  CTX_GUARD_TARBALL_URL="file://$SCRATCH/ctx-guard-9.9.9.tar.gz" \
  bash "$DIR/get.sh" --agents codex-cli < /dev/null 2>&1; echo "EXIT:$?")
[[ "$out" == *"Checksum verified."* && "$out" == *"EXIT:0"* ]] && grep -q CTX_GUARD_AGENT=codex-cli "$GET_HOME/.codex/hooks.json" \
  && ok "get.sh verifies the tarball and installs with the given --agents" || bad "get.sh install -> $out"

TAMPER_HOME="$SCRATCH/tamper-home"
mkdir -p "$TAMPER_HOME/.codex"
out=$(HOME="$TAMPER_HOME" CTX_GUARD_VERSION=9.9.9 CTX_GUARD_SHA256="$(printf '0%.0s' {1..64})" \
  CTX_GUARD_TARBALL_URL="file://$SCRATCH/ctx-guard-9.9.9.tar.gz" \
  bash "$DIR/get.sh" --agents codex-cli < /dev/null 2>&1; echo "EXIT:$?")
[[ "$out" == *"checksum mismatch"* && "$out" == *"EXIT:1"* && ! -e "$TAMPER_HOME/.ctx-guard" && ! -e "$TAMPER_HOME/.codex/hooks.json" ]] \
  && ok "get.sh aborts on a checksum mismatch with nothing written" || bad "tampered get.sh -> $out"

out=$(HOME="$TAMPER_HOME" bash "$DIR/get.sh" < /dev/null 2>&1; echo "EXIT:$?")
[[ "$out" == *"unreleased get.sh"* && "$out" == *"EXIT:1"* ]] && ok "unstamped get.sh refuses to run" || bad "unstamped get.sh -> $out"

# A rendered release: get.sh carries the version and checksum itself.
bash "$DIR/packaging/render.sh" 9.9.9 "$GOOD_SHA" "$SCRATCH/dist" >/dev/null
if grep -q '@VERSION@\|@SHA256@' "$SCRATCH/dist/get.sh" "$SCRATCH/dist/ctx-guard.rb"; then
  bad "render.sh left placeholders"
else
  ok "render.sh fills get.sh and the formula"
fi
if command -v ruby >/dev/null 2>&1; then
  ruby -c "$SCRATCH/dist/ctx-guard.rb" >/dev/null && ok "rendered formula is valid Ruby" || bad "rendered formula has a Ruby syntax error"
fi
RENDER_HOME="$SCRATCH/render-home"
mkdir -p "$RENDER_HOME/.codex"
out=$(HOME="$RENDER_HOME" CTX_GUARD_TARBALL_URL="file://$SCRATCH/ctx-guard-9.9.9.tar.gz" \
  bash "$SCRATCH/dist/get.sh" --agents codex-cli < /dev/null 2>&1; echo "EXIT:$?")
[[ "$out" == *"Downloading ctx-guard 9.9.9"* && "$out" == *"EXIT:0"* ]] && ok "rendered get.sh installs with its stamped checksum" || bad "rendered get.sh -> $out"
out=$(bash "$DIR/packaging/render.sh" 9.9 "$GOOD_SHA" "$SCRATCH/dist2" 2>&1; echo "EXIT:$?")
[[ "$out" == *"bad version"* && "$out" == *"EXIT:2"* ]] && ok "render.sh rejects a malformed version" || bad "render.sh bad version -> $out"

# ctx-guard through a symlink, as Homebrew links it.
ln -s "$DIR/bin/ctx-guard" "$SCRATCH/ctx-guard-link"
CLI_HOME="$SCRATCH/cli-home"
mkdir -p "$CLI_HOME/.codex"
[[ "$("$SCRATCH/ctx-guard-link" --version)" == "ctx-guard "* ]] && ok "ctx-guard --version through a symlink" || bad "ctx-guard --version failed"
out=$(HOME="$CLI_HOME" "$SCRATCH/ctx-guard-link" stats 2>&1; echo "EXIT:$?")
[[ "$out" == *"not installed yet"* && "$out" == *"EXIT:1"* ]] && ok "ctx-guard stats before install says to install" || bad "stats before install -> $out"
# ctx-guard try works before install, offline, and leaves nothing behind.
TRY_TMP="$SCRATCH/try-tmp"
mkdir -p "$TRY_TMP"
out=$(HOME="$CLI_HOME" TMPDIR="$TRY_TMP" https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \
  "$SCRATCH/ctx-guard-link" try 2>&1; echo "EXIT:$?")
[[ "$out" == *"warned pip install reqeusts"*"did you mean requests?"* ]] && ok "ctx-guard try flags the typosquat offline" || bad "try pkg -> $out"
[[ "$out" == *"using token [REDACTED"* && "$out" != *"ghp_A1b2"* ]] && ok "ctx-guard try shows the masked token" || bad "try redaction -> $out"
[[ "$out" == *"EXIT:0"* ]] && ok "ctx-guard try exits 0" || bad "try exit -> $out"
[ -z "$(ls -A "$TRY_TMP")" ] && [ ! -e "$CLI_HOME/.local/state" ] \
  && ok "ctx-guard try leaves no files or stats behind" || bad "try left: $(ls -A "$TRY_TMP" "$CLI_HOME/.local" 2>&1)"
HOME="$CLI_HOME" "$SCRATCH/ctx-guard-link" install --agents codex-cli >/dev/null
[ -L "$CLI_HOME/.local/bin/ctx-guard-try" ] && [ -L "$CLI_HOME/.local/bin/ctx-guard-statusline" ] && HOME="$CLI_HOME" https_proxy=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 "$CLI_HOME/.local/bin/ctx-guard-try" < /dev/null >/dev/null 2>&1 \
  && ok "install links ctx-guard-statusline and a working ctx-guard-try" || bad "ctx-guard-try not linked or failing"
HOME="$CLI_HOME" "$SCRATCH/ctx-guard-link" uninstall >/dev/null
[ ! -e "$CLI_HOME/.ctx-guard" ] && [ ! -e "$CLI_HOME/.codex/hooks.json" ] && [ ! -L "$CLI_HOME/.local/bin/ctx-guard-try" ] && [ ! -L "$CLI_HOME/.local/bin/ctx-guard-statusline" ] \
  && ok "ctx-guard install then uninstall round-trips" || bad "ctx-guard install/uninstall left files"

# A non-interactive re-run keeps an agent installed earlier but not detected now.
KEEP_HOME="$SCRATCH/keep-home"
mkdir -p "$KEEP_HOME/.codex"  # codex-cli is detected, antigravity-cli is not
HOME="$KEEP_HOME" bash "$DIR/install.sh" --agents antigravity-cli >/dev/null
HOME="$KEEP_HOME" bash "$DIR/install.sh" --yes >/dev/null 2>&1
grep -q '"ctx-guard"' "$KEEP_HOME/.gemini/config/hooks.json" 2>/dev/null \
  && ok "--yes re-run keeps an undetected agent installed earlier" || bad "--yes re-run removed antigravity-cli"

# Installed tools use the Python install chose, not a python3 found on PATH.
PY_HOME="$SCRATCH/py-home"
mkdir -p "$PY_HOME/.codex" "$SCRATCH/badpy"
printf '#!/bin/sh\nexit 1\n' > "$SCRATCH/badpy/python3" && chmod +x "$SCRATCH/badpy/python3"
HOME="$PY_HOME" CTX_GUARD_PYTHON="$(command -v python3)" bash "$DIR/install.sh" --agents codex-cli >/dev/null
printf 'for i in $(seq 1 400); do echo "line $i"; done\n' > "$SCRATCH/py-run.sh"
out=$(HOME="$PY_HOME" PATH="$SCRATCH/badpy:$PATH" CTX_GUARD_STATS_FILE="$SCRATCH/py-stats.jsonl" \
  "$PY_HOME/.ctx-guard/bin/ctx-guard-run" "$SCRATCH/py-run.sh" codex-cli 2>&1)
[[ "$out" == *"output compressed"* && "$out" != *"withheld"* ]] && grep -q ctx_guard_run "$SCRATCH/py-stats.jsonl" 2>/dev/null \
  && ok "ctx-guard-run works when python3 on PATH is broken" || bad "ctx-guard-run with broken python3 -> $out"
out=$(HOME="$PY_HOME" PATH="$SCRATCH/badpy:$PATH" "$PY_HOME/.local/bin/ctx-guard-stats" --stats-file "$SCRATCH/py-stats.jsonl" 2>&1)
[[ "$out" == "ctx-guard "* ]] && ok "linked ctx-guard-stats works when python3 on PATH is broken" || bad "linked stats -> $out"

# --- install/uninstall ownership safety -------------------------------------

echo "== install/uninstall ownership safety =="

FAKE_HOME="$SCRATCH/fake-home"
mkdir -p "$FAKE_HOME/.claude/agents"
echo "user-maintained researcher agent" > "$FAKE_HOME/.claude/agents/researcher.md"
HOME="$FAKE_HOME" bash "$DIR/install.sh" --agents claude-code,copilot-cli >/dev/null

if python3 - "$FAKE_HOME/.claude/settings.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    entries = json.load(f)["hooks"]["PreToolUse"]
sys.exit(0 if any(e["matcher"] == "Read|Grep|mcp__custom-tools__read|mcp__custom-tools__grep" and "pre_tool_bound.py" in h["command"]
                  for e in entries for h in e["hooks"]) else 1)
PY
then
  ok "install registers pre_tool_bound.py for Read|Grep"
else
  bad "install did not register pre_tool_bound.py"
fi

if python3 - "$FAKE_HOME/.copilot/hooks/ctx-guard.json" <<'PY'
import json, sys
with open(sys.argv[1]) as f:
    entries = json.load(f)["hooks"]["PreToolUse"]
sys.exit(0 if any(e["matcher"] == "Read|Grep" and "pre_tool_bound.py" in e["bash"]
                  and e["env"]["CTX_GUARD_AGENT"] == "copilot-cli" for e in entries) else 1)
PY
then
  ok "install registers pre_tool_bound.py for Copilot CLI Read|Grep"
else
  bad "install did not register pre_tool_bound.py for Copilot CLI"
fi

python3 - "$FAKE_HOME/.claude/settings.json" <<'PY'
import json, sys
path = sys.argv[1]
with open(path) as f:
    settings = json.load(f)
settings["hooks"].setdefault("PreToolUse", []).append({
    "matcher": "Bash",
    "hooks": [{"type": "command", "command": "python3 /opt/ctx-guard-policy.py"}],
})
with open(path, "w") as f:
    json.dump(settings, f)
PY

HOME="$FAKE_HOME" "$DIR/bin/ctx-guard-uninstall" >/dev/null

if grep -q "ctx-guard-policy.py" "$FAKE_HOME/.claude/settings.json"; then
  ok "uninstall preserves unrelated ctx-guard-named hook"
else
  bad "uninstall removed unrelated ctx-guard-named hook"
fi

if grep -q "pre_tool_bound.py" "$FAKE_HOME/.claude/settings.json"; then
  bad "uninstall left pre_tool_bound.py registered"
else
  ok "uninstall removes pre_tool_bound.py"
fi

if [ "$(cat "$FAKE_HOME/.claude/agents/researcher.md")" = "user-maintained researcher agent" ]; then
  ok "uninstall restores pre-existing agent file"
else
  bad "uninstall did not restore pre-existing agent file"
fi

# --- ctx-guard-stats --gains -------------------------------------------------

echo "== ctx-guard-stats --gains =="

STATS="$DIR/bin/ctx-guard-stats"
gains_file="$SCRATCH/gains.jsonl"
now=$(python3 -c 'import time; print(time.time())')
python3 - "$gains_file" "$now" <<'PY'
import json, sys
path, now = sys.argv[1], float(sys.argv[2])
rows = [("git", 40000, 4000, 300), ("git", 20000, 20000, 100),
        ("pnpm", 800000, 4000, 12000), ("pytest", 90000, 30000, 5000), (None, 10000, 5000, 0)]
with open(path, "w") as f:
    for cmd, orig, ret, ms in rows:
        ev = {"ts": now, "kind": "ctx_guard_run", "original_bytes": orig, "returned_bytes": ret}
        if cmd:
            ev.update(command=cmd, duration_ms=ms)
        f.write(json.dumps(ev) + "\n")
    f.write(json.dumps({"ts": now, "kind": "rewrite", "rule": "git-status"}) + "\n")
    f.write(json.dumps({"ts": now, "kind": "blocked", "rule": "environment-enumeration"}) + "\n")
PY

gains_out=$(python3 "$STATS" --stats-file "$gains_file" --gains)
echo "$gains_out" | grep -q "ctx-guard Token Savings" && echo "$gains_out" | grep -q "By Command" \
  && ok "--gains prints title and By Command table" || bad "--gains output missing sections -> $gains_out"
order=$(echo "$gains_out" | grep -E '^ +[0-9]+ ' | awk '{printf "%s ", $2}')
[ "$order" = "pnpm pytest git (unknown) " ] && ok "--gains sorts by tokens saved, old events under (unknown)" \
  || bad "--gains row order -> $order"
echo "$gains_out" | grep -q "rewrites: 1 .* blocked: 1 (not counted above)" \
  && ok "--gains footer counts rewrites and blocked" || bad "--gains footer missing -> $gains_out"
echo "$gains_out" | grep -q $'\033' && bad "color leaked into piped --gains" || ok "no color in piped --gains"

gains_json=$(python3 "$STATS" --stats-file "$gains_file" --gains --json)
python3 - "$gains_json" <<'PY' && ok "--gains --json shape and values" || bad "--gains --json wrong -> $gains_json"
import json, sys
g = json.loads(sys.argv[1])["gains"]
assert g["total_commands"] == 5 and g["rewrites"] == 1 and g["blocked"] == 1
assert g["tokens_saved"] == g["input_tokens"] - g["output_tokens"]
assert g["exec_ms_total"] == 17400 and g["exec_ms_avg"] == 3480
top = g["by_command"][0]
assert top["command"] == "pnpm" and top["count"] == 1 and top["avg_ms"] == 12000
assert set(top) == {"command", "count", "saved_tokens", "avg_saved_pct", "avg_ms"}
git = next(r for r in g["by_command"] if r["command"] == "git")
assert git["count"] == 2 and git["avg_saved_pct"] == 45.0
PY

top_json=$(python3 "$STATS" --stats-file "$gains_file" --gains --json -n 2)
[ "$(echo "$top_json" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["gains"]["by_command"]))')" = "2" ] \
  && ok "--gains -n limits json rows" || bad "-n 2 did not limit rows"
rows_n=$(python3 "$STATS" --stats-file "$gains_file" --gains -n 1 | grep -cE '^ +[0-9]+ ')
[ "$rows_n" = "1" ] && ok "--gains -n 1 limits table rows" || bad "-n 1 gave $rows_n rows"

since_json=$(python3 "$STATS" --stats-file "$gains_file" --gains --json --since 1h)
[ "$(echo "$since_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["gains"]["total_commands"])')" = "5" ] \
  && ok "--gains composes with --since" || bad "--gains --since broke -> $since_json"

empty_out=$(python3 "$STATS" --stats-file "$obs_file" --gains); empty_rc=$?
echo "$empty_out" | grep -q "No measured commands yet" && [ "$empty_rc" = "0" ] \
  && ok "--gains empty state exits 0" || bad "--gains empty state wrong (rc=$empty_rc) -> $empty_out"

python3 "$STATS" --stats-file "$gains_file" --gains --verbose >/dev/null 2>&1 \
  && bad "--gains --verbose should be rejected" || ok "--gains conflicts with --verbose"
python3 "$STATS" --stats-file "$gains_file" --gains --breakdown >/dev/null 2>&1 \
  && bad "--gains --breakdown should be rejected" || ok "--gains conflicts with --breakdown"

# Command extraction: program name only, arguments and paths never logged.
cmd_stats="$SCRATCH/cmd-stats.jsonl"
run_cmd() {
  local script="$SCRATCH/cmd-script.sh"
  printf '#!/usr/bin/env bash\n%s\n' "$1" > "$script"
  CTX_GUARD_STATS_FILE="$cmd_stats" "$CTX_GUARD_RUN" "$script" >/dev/null 2>&1
}
last_command() { tail -n 1 "$cmd_stats" | python3 -c 'import json,sys; print(json.load(sys.stdin)["command"])'; }

run_cmd 'cd /tmp && git --version | head -1'
[ "$(last_command)" = "git" ] && ok "command extraction skips cd <dir> &&" || bad "cd && -> $(last_command)"
run_cmd 'FOO=1 sudo -n true --secret-arg=hunter2'
[ "$(last_command)" = "true" ] && ok "command extraction skips VAR=value and sudo" || bad "FOO=1 sudo -> $(last_command)"
run_cmd 'A=1; B=2; true'
[ "$(last_command)" = "true" ] && ok "command extraction skips VAR=value;" || bad "A=1; -> $(last_command)"
run_cmd '/usr/bin/env echo hi'
[ "$(last_command)" = "echo" ] && ok "command extraction takes the basename" || bad "basename -> $(last_command)"
run_cmd '(echo "unterminated'
[ "$(last_command)" = "(unknown)" ] && ok "unparseable command logs (unknown)" || bad "unparseable -> $(last_command)"
grep -qE 'hunter2|--version|/usr/bin|/tmp' "$cmd_stats" && bad "arguments or paths leaked into stats" \
  || ok "no arguments or paths in stats events"
python3 - "$cmd_stats" <<'PY' && ok "events carry integer duration_ms" || bad "duration_ms missing or not an int"
import json, sys
evs = [json.loads(l) for l in open(sys.argv[1])]
assert evs and all(isinstance(e["duration_ms"], int) and e["duration_ms"] >= 0 for e in evs)
PY

# --- sandbox spool drain ------------------------------------------------------

echo "== sandbox spool drain =="

spool_root="$SCRATCH/spool-root"
spool="$spool_root/ctx-guard-$(id -u)/state/stats.jsonl"
drain_dest="$SCRATCH/drain/stats.jsonl"
mkdir -p "$(dirname "$spool")" "$(dirname "$drain_dest")"
echo '{"ts":1,"kind":"ctx_guard_run","original_bytes":900,"returned_bytes":100}' > "$spool"
post_payload='{"tool_name":"Bash","tool_input":{"command":"true"},"tool_response":{"stdout":"x"}}'
echo "$post_payload" | CTX_GUARD_SPOOL_DIRS="$spool_root" CTX_GUARD_STATS_FILE="$drain_dest" \
  python3 "$DIR/hooks/context_monitor.py" >/dev/null
grep -q '"original_bytes":900' "$drain_dest" && [ ! -e "$spool" ] \
  && ok "PostToolUse drains the sandbox spool into the stats file" || bad "spool not drained"

echo '{"ts":2,"kind":"ctx_guard_run","original_bytes":800,"returned_bytes":100}' > "$spool"
# A directory as the stats file makes the append fail after the spool is claimed.
ro_dir="$SCRATCH/ro"
mkdir -p "$ro_dir/stats.jsonl"
echo "$post_payload" | CTX_GUARD_SPOOL_DIRS="$spool_root" CTX_GUARD_STATS_FILE="$ro_dir/stats.jsonl" \
  python3 "$DIR/hooks/context_monitor.py" >/dev/null
grep -q '"original_bytes":800' "$spool" && [ -z "$(ls "$(dirname "$spool")" | grep drain)" ] \
  && ok "unwritable stats file leaves the spool intact" || bad "spool lost with unwritable dest"

reader_out=$(CTX_GUARD_SPOOL_DIRS="$spool_root" CTX_GUARD_STATS_FILE="$ro_dir/stats.jsonl" \
  python3 "$STATS" --gains --json)
echo "$reader_out" | grep -q '"total_commands": 1' \
  && ok "ctx-guard-stats reads an undrainable spool" || bad "spool not read -> $reader_out"

reader_out=$(CTX_GUARD_SPOOL_DIRS="$spool_root" CTX_GUARD_STATS_FILE="$drain_dest" \
  python3 "$STATS" --gains --json)
echo "$reader_out" | grep -q '"total_commands": 2' && [ ! -e "$spool" ] \
  && ok "ctx-guard-stats drains then shows the spool in the same run" || bad "drained spool missing -> $reader_out"

# --- ESTIMATED rewrite savings -----------------------------------------------

echo "== estimated rewrite savings =="

est_stats="$SCRATCH/est/stats.jsonl"
mkdir -p "$(dirname "$est_stats")"
pre='{"tool_use_id":"toolu_est1","tool_name":"Bash","tool_input":{"command":"grep -rn foo ."}}'
post='{"tool_use_id":"toolu_est1","tool_name":"Bash","tool_input":{"command":"grep -rn foo ."},"tool_response":{"stdout":"'"$(printf 'a%.0s' $(seq 1 400))"'"}}'
echo "$pre" | CTX_GUARD_STATS_FILE="$est_stats" python3 "$DIR/hooks/pre_bash_rewrite.py" >/dev/null
[ -f "$CTX_GUARD_STATE_DIR/pending/toolu_est1" ] && ok "unmeasured rewrite leaves a pending marker" \
  || bad "no pending marker for grep rewrite"
echo "$post" | CTX_GUARD_STATS_FILE="$est_stats" python3 "$DIR/hooks/context_monitor.py" >/dev/null
echo "$post" | CTX_GUARD_STATS_FILE="$est_stats" python3 "$DIR/hooks/context_monitor.py" >/dev/null
est_n=$(grep -c '"kind":"rewrite_estimate"' "$est_stats")
grep -q '"rule":"grep-unbounded".*"returned_bytes":400,"est_saved_bytes":400' "$est_stats" && [ "$est_n" = 1 ] \
  && ok "PostToolUse records one estimate from the rule ratio" || bad "estimate wrong (n=$est_n) -> $(cat "$est_stats")"

est_out=$(python3 "$STATS" --stats-file "$est_stats" --gains)
echo "$est_out" | grep -q "est. saved by rewrites: ~100 tokens" \
  && ok "--gains shows the ESTIMATED line separately" || bad "--gains estimate line -> $est_out"
python3 "$STATS" --stats-file "$est_stats" --json | grep -q '"saved_tokens_est": 100' \
  && ok "--json carries the estimate" || bad "--json estimate missing"

mixed="$SCRATCH/mixed.jsonl"
echo '{"ts":1,"kind":"rewrite","rule":"git-status","original_bytes":4000,"returned_bytes":1000,"saved_bytes":3000}' > "$mixed"
python3 "$STATS" --stats-file "$mixed" --gains | grep -qE '^ +1  git +1 +750' \
  && ok "--gains lists measured rewrites by program" || bad "measured rewrite row missing"

# --- measured git rewrites: never execute repo-controlled config ---------------

echo "== measured git rewrites =="

git_repo="$SCRATCH/git-repo"
mkdir -p "$git_repo" && (cd "$git_repo" && git init -q && echo hi > a.txt && git add a.txt \
  && git -c user.email=t@t -c user.name=t commit -qm init && echo more >> a.txt)
git_stats="$SCRATCH/git-stats/stats.jsonl"
mkdir -p "$(dirname "$git_stats")"
git_pre='{"tool_use_id":"toolu_git1","tool_name":"Bash","tool_input":{"command":"git diff"}}'
(cd "$git_repo" && echo "$git_pre" | CTX_GUARD_STATS_FILE="$git_stats" python3 "$DIR/hooks/pre_bash_rewrite.py" >/dev/null)
grep -q '"rule":"git-diff","tool_name":"Bash","original_bytes":' "$git_stats" \
  && ok "git rewrite measured in a repo with inert config" || bad "git rewrite not measured -> $(cat "$git_stats")"

(cd "$git_repo" && echo '*.txt filter=evil' > .gitattributes \
  && git config filter.evil.clean "sh -c 'touch $SCRATCH/PWNED; cat'")
: > "$git_stats"
(cd "$git_repo" && echo "$git_pre" | CTX_GUARD_STATS_FILE="$git_stats" python3 "$DIR/hooks/pre_bash_rewrite.py" >/dev/null)
[ ! -e "$SCRATCH/PWNED" ] && ! grep -q original_bytes "$git_stats" \
  && ok "repo-local filter config skips measurement (no code run)" || bad "measurement ran repo filter config"

# --- ctx-guard-statusline ----------------------------------------------------

echo "== ctx-guard-statusline =="

sl_file="$SCRATCH/sl/stats.jsonl"
sl_rollup="$SCRATCH/sl/stats.rollup.json"
mkdir -p "$SCRATCH/sl"
sl() { CTX_GUARD_STATS_FILE="$sl_file" "$DIR/bin/ctx-guard-statusline" "$@" </dev/null; }
sl_event() { # sl_event <agent> <kind> <ts offset s> <bytes>
  python3 - "$sl_file" "$@" <<'PY'
import json, sys, time
path, agent, kind, offset, n = sys.argv[1:6]
ev = {"ts": time.time() + float(offset), "kind": kind, "agent": agent}
if kind == "ctx_guard_run":
    ev.update(original_bytes=int(n) + 400, returned_bytes=400)
elif kind == "tool_output":
    ev.update(tool_name=n, result_bytes=100)
else:
    ev.update(est_saved_bytes=int(n))
with open(path, "a") as f:
    f.write(json.dumps(ev) + "\n")
PY
}

[ -z "$(sl claude-code)" ] && ok "missing stats prints nothing" || bad "missing stats printed -> $(sl claude-code)"

sl_event claude-code ctx_guard_run 0 8000
sl_event claude-code rewrite_estimate 0 4000
sl_event copilot-cli ctx_guard_run 0 400000
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 2.0k (~1.0k) · total 2.0k (~1.0k)" ] \
  && ok "segment shows measured and ~estimated for this agent only" || bad "segment -> $out"
[ "$(mode_of "$sl_rollup")" = "600" ] && ok "rollup file is mode 600" || bad "rollup mode -> $(mode_of "$sl_rollup")"

sl_event claude-code ctx_guard_run 0 4000
sl_event claude-code ctx_guard_run -172800 40000
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 3.0k (~1.0k) · total 13.0k (~1.0k)" ] \
  && ok "rollup adds appended events; old ts counts in total only" || bad "incremental -> $out"
offset=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["offset"])' "$sl_rollup")
[ "$offset" = "$(wc -c < "$sl_file" | tr -d ' ')" ] && ok "rollup offset at end of stats file" || bad "offset -> $offset"

python3 - "$sl_rollup" <<'PY'
import json, sys
r = json.load(open(sys.argv[1])); r["day"] = "2000-01-01"; json.dump(r, open(sys.argv[1], "w"))
PY
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 0 · total 13.0k (~1.0k)" ] && ok "midnight rollover resets today" || bad "rollover -> $out"
sl_event claude-code tool_output 0 Bash
sl_event claude-code tool_output 0 Read
sl_event claude-code tool_output 0 Edit
sl_event copilot-cli tool_output 0 bash
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 0 · 2 checked · total 13.0k (~1.0k)" ] \
  && ok "nothing saved today shows the calls checked" || bad "checked -> $out"
sl_event claude-code ctx_guard_run 0 4000
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 1.0k · total 14.0k (~1.0k)" ] && ok "a saving replaces the checked count" || bad "checked then saved -> $out"

head -1 "$sl_file" > "$sl_file.tmp" && cat "$sl_file.tmp" > "$sl_file"
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 2.0k · total 2.0k" ] && ok "truncated stats file rebuilds rollup" || bad "truncate -> $out"
echo '{"ts": null, "kind": "ctx_guard_run", "agent": "claude-code", "original_bytes": "x"}' >> "$sl_file"
sl_event claude-code ctx_guard_run 0 4000
out=$(sl claude-code)
[ "$out" = "ctx-guard ⬇ today 3.0k · total 3.0k" ] && ok "malformed event skipped, later ones counted" || bad "malformed -> $out"
saved=$(python3 "$DIR/bin/ctx-guard-stats" --stats-file "$sl_file" --json 2>/dev/null \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["measured"]["saved_bytes"])' 2>/dev/null)
[ "$saved" = "12000" ] && ok "ctx-guard-stats skips a malformed event" || bad "stats on malformed log -> $saved"
[ -z "$(sl unknown-agent)" ] && ok "agent without savings prints nothing" || bad "other agent -> $(sl unknown-agent)"

SL_HOME="$SCRATCH/sl-home"
mkdir -p "$SL_HOME/.claude"
echo '{"statusLine": {"type": "command", "command": "echo base", "padding": 1}}' > "$SL_HOME/.claude/settings.json"
HOME="$SL_HOME" bash "$DIR/install.sh" --agents claude-code,copilot-cli --statusline >/dev/null
HOME="$SL_HOME" bash "$DIR/install.sh" --agents claude-code,copilot-cli --statusline >/dev/null
out=$(echo '{}' | CTX_GUARD_STATS_FILE="$sl_file" python3 -c 'import json,subprocess,sys
cmd = json.load(open(sys.argv[1]))["statusLine"]["command"]
print(subprocess.run(["/bin/sh", "-c", cmd], capture_output=True, text=True).stdout, end="")' "$SL_HOME/.claude/settings.json")
[ "$out" = "base │ ctx-guard ⬇ today 3.0k · total 3.0k" ] \
  && ok "reinstalled Claude status line chains the original" || bad "chained Claude status line -> $out"
grep -q '"command": ".*ctx-guard-statusline'"'"'\{0,1\} copilot-cli"' "$SL_HOME/.copilot/settings.json" \
  && ok "Copilot status line set" || bad "Copilot settings -> $(cat "$SL_HOME/.copilot/settings.json")"
out=$(PYTHONIOENCODING=ascii CTX_GUARD_STATS_FILE="$sl_file" "$SL_HOME/.ctx-guard/bin/ctx-guard-statusline" claude-code </dev/null)
[ "$out" = "base │ ctx-guard ⬇ today 3.0k · total 3.0k" ] && ok "non-UTF-8 stdout still prints both parts" || bad "ascii stdout -> $out"
sl_cfg="$SL_HOME/.config/ctx-guard/statusline.json"
sl_inst() { HOME="$SL_HOME" XDG_CONFIG_HOME="$SL_HOME/.config" CTX_GUARD_STATS_FILE="$sl_file" "$@"; }
sl_inst bash "$DIR/install.sh" --statusline-preset minimal >/dev/null \
  && grep -q '"preset": "minimal"' "$sl_cfg" && ok "--statusline-preset writes the config" \
  || bad "--statusline-preset -> $(cat "$sl_cfg" 2>&1)"
grep -q '"created": true' "$SL_HOME/.ctx-guard/install-manifest.json" \
  && ok "manifest records that install created the config" || bad "config not in manifest"
out=$(sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-statusline" claude-code </dev/null)
[ "$out" = "base │ ⬇ 3.0k" ] && ok "preset shapes the chained status line" || bad "preset line -> $out"
sl_inst bash "$DIR/install.sh" --statusline-preset nope >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && grep -q minimal "$sl_cfg" && ok "unknown preset rejected, config kept" || bad "unknown preset rc=$rc"
sl_inst bash "$DIR/install.sh" --statusline-format '{nope}' >/dev/null 2>&1 \
  && bad "unknown template field accepted" || ok "unknown template field rejected"
out=$(sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-statusline" claude-code --segment </dev/null)
[ "$out" = "⬇ 3.0k" ] && ok "--segment prints only our segment" || bad "--segment -> $out"
out=$(CTX_GUARD_STATUSLINE_CHAINING=1 sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-statusline" claude-code --segment </dev/null)
[ -z "$out" ] && ok "--segment under the chaining marker prints nothing" || bad "marker -> $out"
out=$(sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-statusline" --preview claude-code </dev/null)
case "$out" in *"  security   ⬇ 3.0k · 🛡 0"*"yours: ⬇ 3.0k"*) ok "--preview renders every preset" ;;
  *) bad "--preview -> $out" ;; esac
# A clean log: $sl_file holds a deliberately malformed event.
sl_hint_file="$SCRATCH/sl/hint.jsonl"
echo '{"ts": 1, "kind": "rewrite", "agent": "claude-code", "saved_bytes": 40}' > "$sl_hint_file"
out=$(sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-stats" --stats-file "$sl_hint_file" 2>&1)
case "$out" in *"Status line:"*) bad "hint with ctx-guard's status line in place" ;;
  *) ok "no status line hint while ctx-guard's line is set" ;; esac
python3 - "$SL_HOME/.claude/settings.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1])); doc["statusLine"]["command"] = "echo other-tool"
json.dump(doc, open(sys.argv[1], "w"))
PY
out=$(sl_inst "$SL_HOME/.ctx-guard/bin/ctx-guard-stats" --stats-file "$sl_hint_file" 2>&1)
case "$out" in *"Status line: ctx-guard no longer shows in the claude-code status line"*)
  ok "ctx-guard-stats hints when another tool replaced the status line" ;;
  *) bad "no replaced-status-line hint -> $out" ;; esac
sl_inst bash "$DIR/install.sh" --agents claude-code,copilot-cli --statusline >/dev/null
HOME="$SL_HOME" XDG_CONFIG_HOME="$SL_HOME/.config" "$DIR/bin/ctx-guard-uninstall" >/dev/null
[ ! -e "$sl_cfg" ] && ok "uninstall removes the config install created" || bad "config left after uninstall"
python3 - "$SL_HOME" <<'PY' && ok "uninstall restores both status lines" || bad "status lines not restored"
import json, sys
home = sys.argv[1]
claude = json.load(open(f"{home}/.claude/settings.json"))
copilot = json.load(open(f"{home}/.copilot/settings.json"))
# The other tool's line, re-chained by the last --statusline, is put back.
assert claude["statusLine"] == {"type": "command", "command": "echo other-tool", "padding": 1}, claude
assert "statusLine" not in copilot, copilot
PY

echo
echo "== summary: $PASS passed, $FAIL failed =="
[ "$FAIL" -eq 0 ]
