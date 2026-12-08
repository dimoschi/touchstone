#!/usr/bin/env bash
# The Go gate runs the changed packages' tests once per run. HEAD is read for its
# functions' complexity alone, so a change is never tested twice, and the tag of
# a function HEAD already had follows its complexity.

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

# gate [env assignments...]: one gate run; sets OUT, STATUS and RUNS.
gate() {
  : > "$CALLS"
  STATUS=0
  OUT="$(env -u CRAP_GO_TEST_COMMAND "$@" bash "$SCRIPT" 2>&1)" || STATUS=$?
  RUNS="$(wc -l < "$CALLS" | tr -d ' ')"
}

expect_exit() { # expect_exit <status>
  local r=0
  [ "$STATUS" -eq "$1" ] || r=1
  check "exit $STATUS, want $1" "$r"
  [ "$r" -eq 0 ] || printf '%s\n' "$OUT" | head -40 | sed 's/^/    | /'
}

expect_row() { # expect_row <function id> <tag>
  local r=0
  printf '%s\n' "$OUT" | grep -qE "^$1 .*\($2\)\$" || r=1
  check "$1 reads $2" "$r"
}

git init -qb main
printf 'module example.com/one\n\ngo 1.26\n' > go.mod
mkdir alpha
# Sign is half tested, so its CRAP at HEAD is above its complexity.
printf 'package alpha\n\nfunc Sign(x int) string {\n\tif x < 0 {\n\t\treturn "neg"\n\t}\n\treturn "pos"\n}\n' > alpha/alpha.go
printf 'package alpha\n\nimport "testing"\n\nfunc TestSign(t *testing.T) {\n\tif Sign(5) != "pos" {\n\t\tt.Fatal("pos")\n\t}\n}\n' > alpha/alpha_test.go
git add . && commit base

echo "case 1: a change is tested once, and a function at HEAD's complexity is unchanged"
printf '\nfunc One() int {\n\treturn 1\n}\n' >> alpha/alpha.go
printf '\nfunc TestOne(t *testing.T) {\n\tif One() != 1 {\n\t\tt.Fatal("one")\n\t}\n}\n' >> alpha/alpha_test.go
git add alpha
gate
expect_exit 0
r=0; [ "$RUNS" -eq 1 ] || r=1
check "one go test run ($RUNS)" "$r"
expect_row alpha.Sign unchanged
expect_row alpha.One new
git reset -q --hard HEAD

echo "case 2: a function more complex than at HEAD is worsened"
python3 - <<'PY'
import pathlib
p = pathlib.Path("alpha/alpha.go")
p.write_text(p.read_text().replace('\treturn "pos"', '\tif x == 0 {\n\t\treturn "zero"\n\t}\n\treturn "pos"'))
PY
printf '\nfunc TestZero(t *testing.T) {\n\tif Sign(0) != "zero" || Sign(-1) != "neg" {\n\t\tt.Fatal("zero")\n\t}\n}\n' >> alpha/alpha_test.go
git add alpha
gate
expect_exit 0
expect_row alpha.Sign worsened
git reset -q --hard HEAD

echo "case 3: go test is given a timeout longer than its 10 minute default"
printf '\nfunc Two() int {\n\treturn 2\n}\n' >> alpha/alpha.go
printf '\nfunc TestTwo(t *testing.T) {\n\tif Two() != 2 {\n\t\tt.Fatal("two")\n\t}\n}\n' >> alpha/alpha_test.go
git add alpha
gate
expect_exit 0
r=0; grep -q -- '-timeout=30m' "$CALLS" || r=1
check "default run passes -timeout=30m: $(cat "$CALLS")" "$r"

echo "case 4: a test command that sets its own timeout keeps it"
gate CRAP_GO_TEST_COMMAND='go test -timeout=20m {packages}'
expect_exit 0
r=0; { grep -q -- '-timeout=20m' "$CALLS" && ! grep -q -- '-timeout=30m' "$CALLS"; } || r=1
check "only the command's own -timeout: $(cat "$CALLS")" "$r"
echo "case 4b: a timeout set in GOFLAGS keeps it"
gate GOFLAGS=-timeout=20m
expect_exit 0
r=0; grep -q -- '-timeout=30m' "$CALLS" && r=1
check "no -timeout=30m over GOFLAGS: $(cat "$CALLS")" "$r"
git reset -q --hard HEAD

echo "case 5: a test cut off by the timeout is reported as one, naming the test"
printf '\nfunc Three() int {\n\treturn 3\n}\n' >> alpha/alpha.go
cat > alpha/slow_test.go <<'GO'
package alpha

import (
	"testing"
	"time"
)

func TestSlow(t *testing.T) {
	time.Sleep(5 * time.Second)
	if Three() != 3 {
		t.Fatal("three")
	}
}
GO
git add alpha
gate CRAP_GO_TEST_COMMAND='go test -timeout=1s {packages}'
expect_exit 4
r=0; printf '%s\n' "$OUT" | grep -q 'timed out after 1s' || r=1
check "says the run timed out" "$r"
r=0; printf '%s\n' "$OUT" | grep -q 'TestSlow' || r=1
check "names the test that was running" "$r"
r=0; printf '%s\n' "$OUT" | grep -q 'stopped a package at its -timeout' || r=1
check "reports a timeout, not a failed test" "$r"
r=0; printf '%s\n' "$OUT" | grep -q 'NOT a flake' && r=1
check "does not call a timeout a non-flake" "$r"
r=0; printf '%s\n' "$OUT" | grep -q 'no assertion failed' && r=1
check "does not rule out a failure before the timeout" "$r"
git reset -q --hard HEAD

echo "case 6: HEAD's copy of a file the build excludes is not compared"
# Both files define alpha.Run; only run_a.go is built. HEAD's excluded copy,
# read last, is the more complex one, so comparing against it would hide the rise in run_a.go.
printf '//go:build !never\n\npackage alpha\n\nfunc Run(x int) int {\n\treturn x\n}\n' > alpha/run_a.go
printf '//go:build never\n\npackage alpha\n\nfunc Run(x int) int {\n\tif x > 1 {\n\t\treturn 1\n\t}\n\tif x > 2 {\n\t\treturn 2\n\t}\n\tif x > 3 {\n\t\treturn 3\n\t}\n\treturn x\n}\n' > alpha/run_b.go
git add alpha && commit tagged
python3 - <<'PY'
import pathlib
p = pathlib.Path("alpha/run_a.go")
p.write_text(p.read_text().replace('\treturn x\n}', '\tif x < 0 {\n\t\treturn 0\n\t}\n\treturn x\n}'))
p = pathlib.Path("alpha/run_b.go")
p.write_text(p.read_text() + '\nfunc Unused() {}\n')
PY
git add alpha
gate
expect_exit 1
expect_row alpha.Run worsened
git reset -q --hard HEAD

echo "case 7: a function moved unchanged to another file is unchanged, not new"
printf 'package alpha\n\nconst Limit = 3\n\nfunc Mv(x int) int {\n\tif x > Limit {\n\t\treturn 1\n\t}\n\treturn 0\n}\n' > alpha/split_a.go
git add alpha && commit split
printf 'package alpha\n\nconst Limit = 3\n' > alpha/split_a.go
printf 'package alpha\n\nfunc Mv(x int) int {\n\tif x > Limit {\n\t\treturn 1\n\t}\n\treturn 0\n}\n' > alpha/split_b.go
git add alpha
gate
expect_exit 0
expect_row alpha.Mv unchanged
git reset -q --hard HEAD

echo ""
if [ "$failures" -eq 0 ]; then echo "GO ONE TEST RUN OK"; else echo "FAILED: $failures assertion(s)"; exit 1; fi
