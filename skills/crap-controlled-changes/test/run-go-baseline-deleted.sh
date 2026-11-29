#!/usr/bin/env bash
# The HEAD baseline measures only changed files that still exist in the current
# tree. A deleted file has no current row, so its baseline row is never read,
# and testing its package at HEAD is pure cost.

set -uo pipefail

SKILL_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$SKILL_DIR/crap-check.sh"

command -v go  >/dev/null || { echo "SKIP: go not on PATH"; exit 0; }
command -v git >/dev/null || { echo "SKIP: git not on PATH"; exit 0; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
REPO="$WORK/repo"
CALLS="$WORK/go-test.log"
mkdir -p "$REPO" "$WORK/bin"
cd "$REPO" || exit 1

# Logs each `go test` with its arguments, then runs the real go.
REAL_GO="$(command -v go)"
cat > "$WORK/bin/go" <<EOF
#!/usr/bin/env bash
[ "\${1:-}" = test ] && printf '%s\n' "\$*" >> "$CALLS"
exec "$REAL_GO" "\$@"
EOF
chmod +x "$WORK/bin/go"
export PATH="$WORK/bin:$PATH"

commit() {
  GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t \
    git -c commit.gpgsign=false commit -q -m "$1"
}

failures=0
check() { # check <description> <condition-exit-status>
  if [ "$2" -eq 0 ]; then echo "  ok: $1"; else echo "  FAIL: $1"; failures=$((failures + 1)); fi
}

# The cache is off so that every phase that measures runs its tests.
gate() {
  : > "$CALLS"
  STATUS=0
  OUT="$(env -u CRAP_GO_TEST_COMMAND CRAP_BASELINE_CACHE=0 bash "$SCRIPT" 2>&1)" || STATUS=$?
  RUNS="$(wc -l < "$CALLS" | tr -d ' ')"
  check "clean exit (exit $STATUS)" "$STATUS"
  [ "$STATUS" -eq 0 ] || printf '%s\n' "$OUT" | head -25 | sed 's/^/    | /'
}

expect_runs() { # expect_runs <n> <description>
  local r=0
  [ "$RUNS" -eq "$1" ] || r=1
  check "$2 ($RUNS go test runs, want $1)" "$r"
}

# write_pkg <dir> <func> <n>: a half-tested <func>, whose "unchanged" tag needs
# a baseline row, and n small tested functions.
write_pkg() {
  local dir="$1" fn="$2" n="$3" i
  mkdir -p "$dir"
  {
    printf 'package %s\n\nfunc %s(x int) string {\n\tif x < 0 {\n\t\treturn "neg"\n\t}\n\treturn "pos"\n}\n' "$dir" "$fn"
    for i in $(seq 1 "$n"); do printf '\nfunc %s%d() int {\n\treturn %d\n}\n' "$fn" "$i" "$i"; done
  } > "$dir/$dir.go"
  {
    printf 'package %s\n\nimport "testing"\n\nfunc Test%s(t *testing.T) {\n' "$dir" "$fn"
    printf '\tif %s(5) != "pos" {\n\t\tt.Fatal("pos")\n\t}\n' "$fn"
    for i in $(seq 1 "$n"); do printf '\tif %s%d() != %d {\n\t\tt.Fatal("%d")\n\t}\n' "$fn" "$i" "$i" "$i"; done
    printf '}\n'
  } > "$dir/${dir}_test.go"
}

git init -qb main
printf 'module example.com/del\n\ngo 1.26\n' > go.mod
write_pkg alpha Sign 0
write_pkg beta Step 0
git add . && commit base

echo "case 1: a deleted package is not tested at HEAD"
write_pkg alpha Sign 1 && git rm -rq beta && git add alpha
gate
expect_runs 2 "baseline and change of alpha measured"
r=0; grep -q beta "$CALLS" && r=1
check "no go test run names beta" "$r"
r=0; printf '%s\n' "$OUT" | grep -qE '^alpha\.Sign .*\(unchanged\)' || r=1
check "alpha.Sign still reads unchanged against its baseline" "$r"
git reset -q --hard HEAD

echo "case 2: a change that only deletes Go files runs no tests"
git rm -rq beta
gate
expect_runs 0 "nothing measured"
git reset -q --hard HEAD

echo "case 3: a file removed from the index but kept in the checkout is measured"
git rm -q --cached beta/beta.go
gate
expect_runs 2 "baseline and change of beta measured"
r=0; printf '%s\n' "$OUT" | grep -qE '^beta\.Step ' || r=1
check "beta.Step has a row" "$r"
git reset -q --hard HEAD

echo ""
if [ "$failures" -eq 0 ]; then echo "GO BASELINE DELETED OK"; else echo "FAILED: $failures assertion(s)"; exit 1; fi
