#!/usr/bin/env bash
# The HEAD baseline measures only changed files that still exist in the current
# tree. A project whose changed files were all deleted has no current row, so
# running its suite at HEAD is pure cost.

set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$SKILL_DIR/crap-check.sh"
FIXTURE_SRC="$SKILL_DIR/test/fixture-python-multiproject"

command -v uv  >/dev/null || { echo "SKIP: uv not on PATH";  exit 0; }
command -v git >/dev/null || { echo "SKIP: git not on PATH"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
REPO="$WORK/repo"
CALLS="$WORK/pytest.log"
mkdir -p "$REPO"
cp -R "$FIXTURE_SRC/projA" "$REPO/projA"
cp -R "$FIXTURE_SRC/projB" "$REPO/projB"
cd "$REPO" || exit 1

git init -q
git add . && GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t \
  git -c commit.gpgsign=false commit -q -m baseline

# Records the directory of each pytest run, then launches it like the real runner.
cat > "$WORK/launch" <<EOF
#!/usr/bin/env bash
case " \$* " in *" pytest "*) pwd -P >> "$CALLS" ;; esac
exec uv run --no-project --with 'coverage>=7.13.1' --with pytest -- "\$@"
EOF
chmod +x "$WORK/launch"
export CRAP_PY_RUN="$WORK/launch"
export PYTHONDONTWRITEBYTECODE=1 CRAP_PY_PYTEST_ARGS="-p no:cacheprovider"
export CRAP_PY_PROJECT_DIR="projA projB"

failures=0
check() { # check <description> <condition-exit-status>
  if [ "$2" -eq 0 ]; then echo "  ok: $1"; else echo "  FAIL: $1"; failures=$((failures + 1)); fi
}

gate() {
  : > "$CALLS"
  STATUS=0
  OUT="$(bash "$SCRIPT" 2>&1)" || STATUS=$?
  RUNS="$(wc -l < "$CALLS" | tr -d ' ')"
  check "clean exit (exit $STATUS)" "$STATUS"
  [ "$STATUS" -eq 0 ] || printf '%s\n' "$OUT" | head -25 | sed 's/^/    | /'
}

expect_runs() { # expect_runs <n> <description>
  local r=0
  [ "$RUNS" -eq "$1" ] || r=1
  check "$2 ($RUNS pytest runs, want $1)" "$r"
}

echo "case 1: a project whose changed file was deleted is not tested at HEAD"
cp "$FIXTURE_SRC/current/projA/calc.py" projA/src/calc.py
git add projA/src/calc.py && git rm -q projB/src/calc.py
gate
expect_runs 2 "baseline and change of projA measured"
r=0; grep -q '/projB$' "$CALLS" && r=1
check "no pytest run in projB" "$r"
r=0; printf '%s\n' "$OUT" | grep -qF 'projA/src/calc.py::add' || r=1
check "projA's rows are reported" "$r"
git reset -q --hard HEAD

echo "case 2: a change that only deletes Python files runs no tests"
git rm -q projB/src/calc.py
gate
expect_runs 0 "nothing measured"
git reset -q --hard HEAD

echo ""
if [ "$failures" -eq 0 ]; then echo "PYTHON BASELINE DELETED OK"; else echo "FAILED: $failures assertion(s)"; exit 1; fi
