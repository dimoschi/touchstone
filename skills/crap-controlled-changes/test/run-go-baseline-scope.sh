#!/usr/bin/env bash
# The Go gate runs the changed packages' tests, not the whole module, and runs
# them once per gate run.

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
FIXTURE_DIR="$SKILL_DIR/test/fixture-go-unmeasurable"
SCRIPT="$SKILL_DIR/crap-check.sh"

command -v go >/dev/null || { echo "SKIP: go not on PATH"; exit 0; }

# Fixture commits must not inherit the user's signing config; gpg has no TTY here.
fixture_commit() {
  GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=t@t \
    git -c commit.gpgsign=false -c gpg.format=openpgp commit -q -m "$1"
}

# Refuse over uncommitted work rather than reset it; see run-go-unmeasurable.sh.
if [ -n "$(git -C "$SKILL_DIR" ls-files -- test/fixture-go-unmeasurable 2>/dev/null)" ]; then
  dirty="$(git -C "$SKILL_DIR" status --porcelain --untracked-files=normal --ignored=matching -- test/fixture-go-unmeasurable)"
  if [ -n "$dirty" ]; then
    {
      echo "run-go-baseline-scope.sh: test/fixture-go-unmeasurable has uncommitted changes."
      echo "$dirty" | sed 's/^/  /'
      echo "This script resets that content on every run, so it must match HEAD first."
      echo "Nothing was changed. Discard the changes yourself if that is what you want:"
      echo "  git -C \"$SKILL_DIR\" checkout HEAD -- test/fixture-go-unmeasurable"
      echo "  git -C \"$SKILL_DIR\" clean -fd test/fixture-go-unmeasurable"
    } >&2
    exit 1
  fi
fi

if [ "$(git -C "$FIXTURE_DIR" rev-parse --git-dir 2>/dev/null)" != .git ] || ! git -C "$FIXTURE_DIR" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
  (cd "$FIXTURE_DIR" && git init -q && git add . && fixture_commit "baseline")
fi

cd "$FIXTURE_DIR"
git reset --hard -q HEAD
git clean -qfd
BASELINE_HEAD="$(git rev-parse HEAD)"

COUNTER="$(mktemp)"
trap 'rm -f "$COUNTER"; git -C "$FIXTURE_DIR" reset --hard -q "$BASELINE_HEAD"' EXIT
# Counts how many times the coverage suite ran: one line per invocation.
COUNTING="echo run >> $COUNTER; go test ./internal/..."
runs() { wc -l < "$COUNTER" | tr -d ' '; }

failures=0
check() {
  if [ "$2" = pass ]; then echo "  ok: $1"; else echo "  FAIL: $1"; failures=$((failures + 1)); fi
}

stage_function_change() {
  python3 - <<'PY'
import pathlib
p = pathlib.Path("internal/calc.go")
s = p.read_text()
new = s.replace(
    'if x > 100 {\n\t\treturn "big"\n\t}\n\treturn "ok"',
    'if x > 100 {\n\t\treturn "big"\n\t}\n\tif x == 42 {\n\t\treturn "answer"\n\t}\n\treturn "ok"',
)
assert new != s, "fixture pattern did not match"
p.write_text(new)
PY
  git add internal/calc.go
}

run_gate() {
  set +e
  OUT="$(env "$@" bash "$SCRIPT" 2>&1)"
  STATUS=$?
  set -e
}

echo "case 1: the default run skips a failing package the change does not touch"
stage_function_change
run_gate -u CRAP_GO_TEST_COMMAND
printf '%s\n' "$OUT" | sed 's/^/    | /'
[ "$STATUS" -eq 0 ] && check "clean exit" pass || check "clean exit (exit $STATUS, want 0)" fail
printf '%s' "$OUT" | grep -qF "calc.Branchy" && check "measured Branchy" pass || check "measured Branchy" fail
git reset --hard -q HEAD

echo "case 2: every run tests the change once"
stage_function_change
run_gate CRAP_GO_TEST_COMMAND="$COUNTING"
first="$OUT"
[ "$(runs)" -eq 1 ] && check "first run tests once" pass || check "first run: $(runs) test runs, want 1" fail
run_gate CRAP_GO_TEST_COMMAND="$COUNTING"
[ "$(runs)" -eq 2 ] && check "second run tests once" pass || check "second run: $(runs) test runs in total, want 2" fail
[ "$OUT" = "$first" ] && check "same verdict both times" pass || check "verdict changed between identical runs" fail
git reset --hard -q HEAD

echo "case 3: an override narrows through {packages}"
stage_function_change
run_gate CRAP_GO_TEST_COMMAND="go test {packages}"
printf '%s\n' "$OUT" | sed 's/^/    | /'
[ "$STATUS" -eq 0 ] && check "clean exit, failing package skipped" pass || check "clean exit (exit $STATUS, want 0)" fail
printf '%s' "$OUT" | grep -qF "calc.Branchy" && check "measured Branchy" pass || check "measured Branchy" fail

echo ""
if [ "$failures" -eq 0 ]; then echo "OK (3 cases)"; else echo "FAILED: $failures assertion(s)"; exit 1; fi
