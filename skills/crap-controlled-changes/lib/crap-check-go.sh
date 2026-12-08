#!/usr/bin/env bash
# crap-check.sh: per-function CRAP report for staged Go changes.
# Complexity and function spans come from unclebob/crapper (lib/crapper_spans.py,
# run through uv), coverage from `go test -coverprofile`; lib/parse_gocover.py
# joins them. Prints one row per function in changed files with status and tag.
#
# Exit codes: 0 measured (possibly zero functions), 2 setup problem (no go, no
# uv, crapper failed), 4 could not measure (no usable coverage for a changed file).
#
# The suite runs once, on the working tree. HEAD is only parsed: crapper reads
# HEAD's copy of each changed file, and a function's tag follows from that alone
# (lib/classify_rows.py). Running HEAD's tests as well doubled the cost of every
# commit to learn one thing, whether an unchanged function lost coverage.
#
# CRAP_GO_TEST_COMMAND overrides the command used to produce coverage. By
# default it is `go test` on the changed files' packages only: without
# -coverpkg a package's coverage comes from its own tests alone, so the rest of
# the module cannot move a score. An override runs as given, with {packages}
# replaced by those packages, e.g.
#   CRAP_GO_TEST_COMMAND='go test ./internal/...'
#   CRAP_GO_TEST_COMMAND='some-runner go test {packages}'
#
# go test stops a package's tests after 10 minutes by default, which a suite
# that needs live services passes on a quiet machine and fails beside other test
# runs. The gate asks for GO_TEST_TIMEOUT instead, unless the command or GOFLAGS
# names its own -timeout.
#
# CRAP_CRAPPER_RUN replaces the launcher crapper runs through (see
# lib/uv-pinned.sh); it exists for the suites here, which run without a network.

set -euo pipefail

EXIT_UNMEASURABLE=4
DIAG_LINES=30
GO_TEST_TIMEOUT=30m

SKILL_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "$SKILL_LIB/read-lines.sh"

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "crap-check: not inside a git repo" >&2
  exit 2
}
cd "$REPO_ROOT"

if [ -n "${CRAP_FILES:-}" ]; then
  read_lines CHANGED <<< "$CRAP_FILES"
else
  read_lines CHANGED < <(git diff --name-only --cached -- '*.go' ':(exclude)*_test.go' ':(exclude)*mock_*.go' ':(exclude)*_mock.go' ':(exclude)*.sql.go' ':(exclude)*.pb.go')
fi
if [ "${#CHANGED[@]}" -eq 0 ] || [ -z "${CHANGED[0]}" ]; then
  exit 0
fi

# Rows are built only for files the current tree holds, and HEAD's spans are
# read only as a lookup for those rows, so a deleted file is never measured.
SURVIVING=()
for f in "${CHANGED[@]}"; do
  [ -f "$f" ] && SURVIVING+=("$f")
done

command -v go >/dev/null || { echo "crap-check: go not on PATH" >&2; exit 2; }

. "$SKILL_LIB/tool-versions.sh"
. "$SKILL_LIB/uv-pinned.sh"
CRAPPER_RUN="${CRAP_CRAPPER_RUN:-}"
pinned_ready "crap-check[go]" crapper CRAP_CRAPPER_RUN "$CRAPPER_RUN" || exit 2
GO_TEST_COMMAND="${CRAP_GO_TEST_COMMAND:-}"

# The coverage profile is generated here, checked for content, and only then
# read: a run that collects nothing must be reported, not scored as 0%. It also
# has to honour CRAP_GO_TEST_COMMAND, which repos needing live services depend on.
gen_coverage() {
  local dir="$1" prof="$2" status=0 cmd="$GO_TEST_COMMAND" pkgs
  shift 2
  [ -n "$cmd" ] || cmd='go test {packages}'
  case "$cmd $(cd "$dir" && go env GOFLAGS)" in *-timeout*) ;; *) cmd="$cmd -timeout=$GO_TEST_TIMEOUT" ;; esac
  pkgs="$(printf '%q ' "$@")"
  cmd="${cmd//\{packages\}/${pkgs% }}"
  ( cd "$dir" && eval "$cmd" -coverprofile="$prof" -covermode=set ) \
    >"$RAW_OUT" 2>"$RAW_ERR" || status=$?
  # A failed run still writes a profile for whichever packages did pass, so size
  # alone is not evidence of a measurement: partial coverage would silently score
  # functions against a suite that never ran. The exit status is the real signal.
  if [ "$status" -ne 0 ] || [ ! -s "$prof" ]; then
    report_unmeasurable "$dir" "$status" "$RAW_ERR" "$RAW_OUT" "${CHANGED[@]}"
    return 1
  fi
  require_blocks "$prof" "$dir"
}

# Checked on the whole module's profile: one package without statements is not
# a failure.
require_blocks() {
  local prof="$1" dir="$2" body
  body="$(grep -cv '^mode:' "$prof" 2>/dev/null)" || body=0
  [ "$body" -gt 0 ] && return 0
  report_unmeasurable "$dir" 0 "$RAW_ERR" "$RAW_OUT" "${CHANGED[@]}"
  return 1
}

# timed_out prints go test's timeout panic and the tests it cut off, or nothing.
# The goroutine dump after it is what the last lines of output show.
timed_out() {
  awk '/^panic: test timed out after/ { p = 1 } p && /^$/ { exit } p' "$1"
}

# A missing report means nothing was scored, which must never read as a pass.
# The coverage run's own output carries the reason, so both of its streams are
# reported.
report_unmeasurable() {
  local mod="$1" status="$2" err_file="$3" out_file="$4" timeout
  shift 4
  timeout="$(timed_out "$out_file")"
  {
    echo "crap-check: FAILED TO MEASURE - no usable coverage report."
    echo "  module:              $mod"
    echo "  selected files:      $*"
    echo "  tool exit status:    $status"
    if [ -s "$err_file" ]; then
      echo "  stderr:"
      sed 's/^/    /' "$err_file"
    fi
    if [ -s "$out_file" ]; then
      echo "  stdout (last $DIAG_LINES lines):"
      tail -n "$DIAG_LINES" "$out_file" | sed 's/^/    /'
    fi
    echo ""
    echo "  This is NOT a pass. Zero rows means zero functions were scored, so"
    echo "  the CRAP gate did not run on this change."
    echo ""
    if [ -n "$timeout" ]; then
      echo "  go test stopped a package at its -timeout:"
      printf '%s\n' "$timeout" | sed 's/^/    /'
      echo "  A package that takes this long has usually been slowed by other test"
      echo "  runs on the machine. Re-run once they finish, or give the command a"
      echo "  longer one: CRAP_GO_TEST_COMMAND='go test -timeout=60m {packages}'"
    else
      echo "  This is NOT a flake, and re-running will not clear it. Exit 4 is"
      echo "  emitted only when the coverage run exited non-zero or wrote an empty"
      echo "  profile. The stdout above names the test that failed: fix that, then"
      echo "  re-run. Do not read the output through a filter that can drop the"
      echo "  '--- FAIL:' line."
    fi
    echo ""
    echo "  Coverage comes from \`go test\` on the changed packages by default. If"
    echo "  those cannot pass here (integration suites needing live Postgres,"
    echo "  RabbitMQ, etc.) it emits no report. Re-run with a package set that can pass:"
    echo ""
    echo "    CRAP_GO_TEST_COMMAND='go test ./internal/...' \\"
    echo "      $(dirname "$SKILL_LIB")/crap-check.sh"
    echo ""
  } >&2
}

# A changed file with functions that the coverage profile has no block for was
# never measured, and has no row: its coverage is unknown, not 0%.
report_unprofiled() {
  local files=("$@")
  {
    echo "crap-check: FAILED TO MEASURE - the coverage profile has no data for changed file(s):"
    printf '    %s\n' "${files[@]}"
    echo ""
    echo "  This is NOT a pass. No row was built for these files: there is no"
    echo "  coverage percentage to report for them, not a genuine 0%."
    echo ""
    echo "  Their package was not part of the coverage run. If CRAP_GO_TEST_COMMAND"
    echo "  is set, make it cover these packages ({packages} stands for them):"
    echo ""
    echo "    CRAP_GO_TEST_COMMAND='go test ./internal/... {packages}' \\"
    echo "      $(dirname "$SKILL_LIB")/crap-check.sh"
    echo ""
  } >&2
}

# pkg_pattern prints pkgdir as a package pattern relative to module mod, the
# directory go test and go list are invoked from.
pkg_pattern() {
  local mod="$1" pkgdir="$2" pattern
  if [ "$mod" = "." ]; then pattern="./$pkgdir"; else pattern="./${pkgdir#"$mod"/}"; fi
  [ "$pkgdir" = "$mod" ] && pattern="."
  printf '%s\n' "${pattern%/.}"
}

# score_module appends, for the changed files of one module, a row
#   <pkg>.<func> <pkg> <complexity> <coverage> <crap>
# per function to $out. Returns $EXIT_UNMEASURABLE when `go list` fails and 2
# when crapper does. Changed files the coverage profile has no block for are
# appended to $UNPROFILED, and those whose HEAD copy rows are compared with to
# $COMPARED.
score_module() {
  local out="$1" mod="$2" prof="$3" patterns_file="$4"
  shift 4
  local patterns=() built spans unprofiled changed compared modpath status=0
  read_lines patterns < "$patterns_file"
  built="$(mktemp)"
  spans="$(mktemp)"
  unprofiled="$(mktemp)"
  changed="$(mktemp)"
  compared="$(mktemp)"
  printf '%s\n' "$@" > "$changed"

  # Which of the changed files the default build includes. A file a build
  # constraint leaves out (another GOOS, an ignore tag) has no block in the
  # profile, and reading that as "unmeasured" would refuse a change nothing can
  # measure. Only the profile can overrule this: CRAP_GO_TEST_COMMAND may build
  # with tags `go list` does not see.
  (cd "$REPO_ROOT/$mod" && go list -e \
     -f '{{range .GoFiles}}{{$.Dir}}/{{.}}{{"\n"}}{{end}}{{range .CgoFiles}}{{$.Dir}}/{{.}}{{"\n"}}{{end}}' \
     "${patterns[@]}") >"$built" 2>"$RAW_ERR" || status=$?
  if [ "$status" -eq 0 ]; then
    crapper_spans "crap-check[go]" "$REPO_ROOT" "$spans" "$@" || status=2
  else
    report_unmeasurable "$mod" "$status" "$RAW_ERR" "$RAW_OUT" "$@"
    status="$EXIT_UNMEASURABLE"
  fi

  if [ "$status" -eq 0 ]; then
    modpath="$(python3 "$SKILL_LIB/go_modules.py" modpath "$mod")"
    python3 "$SKILL_LIB/parse_gocover.py" "$spans" "$prof" "$modpath" "$mod" \
      --root "$REPO_ROOT" --built "$built" --unmeasured-out "$unprofiled" \
      --changed "$changed" --compared-out "$compared" >> "$out" || status=$?
    cat "$unprofiled" >> "$UNPROFILED"
    cat "$compared" >> "$COMPARED"
  fi
  rm -f "$built" "$spans" "$unprofiled" "$changed" "$compared"
  return "$status"
}

# Measure the changed files and emit one row per function (see score_module).
# Returns $EXIT_UNMEASURABLE if any module yielded no coverage.
measure() {
  local out="$1"
  : > "$out"
  : > "$UNPROFILED"
  : > "$COMPARED"
  if [ "${#SURVIVING[@]}" -eq 0 ]; then
    return 0
  fi

  # Multi-module repos: the tools must run from inside a module, not the repo
  # root (a rootless-go.mod monorepo measures nothing and false-passes).
  # Group changed files by nearest enclosing go.mod; "." keeps the historic
  # single-module behavior. lib/go_modules.py does the resolution, shared with
  # deadcode-check.sh and mutation-check-go.sh so all three gates agree on which
  # module owns a file. Rows are "<moddir>\t<pkgdir>\t<repo-relative-file>".
  local grouped
  grouped="$(mktemp)"
  printf '%s\n' "${SURVIVING[@]}" \
    | python3 "$SKILL_LIB/go_modules.py" group | cut -f1-3 > "$grouped"

  # One coverage run per module: profiles are module-wide, so re-running the
  # suite per package would be waste.
  local mod status prof pkgdir patterns patterns_file modfiles
  while IFS= read -r mod; do
    patterns=()
    while IFS= read -r pkgdir; do
      patterns+=("$(pkg_pattern "$mod" "$pkgdir")")
    done < <(awk -F'\t' -v m="$mod" '$1 == m { print $2 }' "$grouped" | sort -u)
    prof="$(mktemp)"
    if ! gen_coverage "$REPO_ROOT/$mod" "$prof" "${patterns[@]}"; then
      rm -f "$prof"
      return "$EXIT_UNMEASURABLE"
    fi

    patterns_file="$(mktemp)"
    printf '%s\n' "${patterns[@]}" > "$patterns_file"
    read_lines modfiles < <(awk -F'\t' -v m="$mod" '$1 == m { print $3 }' "$grouped")
    status=0
    score_module "$out" "$mod" "$prof" "$patterns_file" "${modfiles[@]}" || status=$?
    rm -f "$prof" "$patterns_file"
    if [ "$status" -ne 0 ]; then
      rm -f "$grouped"
      return "$status"
    fi
  done < <(cut -f1 "$grouped" | sort -u)
  rm -f "$grouped"
}


BASE_SPANS="$(mktemp)"
CUR="$(mktemp)"
RAW_OUT="$(mktemp)"
RAW_ERR="$(mktemp)"
UNPROFILED="$(mktemp)"
COMPARED="$(mktemp)"

cleanup() { rm -f "$BASE_SPANS" "$CUR" "$RAW_OUT" "$RAW_ERR" "$UNPROFILED" "$COMPARED"; }
trap cleanup EXIT

measure "$CUR" || exit $?
if [ -s "$UNPROFILED" ]; then
  read_lines UNPROFILED_LIST < "$UNPROFILED"
  report_unprofiled "${UNPROFILED_LIST[@]}"
  exit "$EXIT_UNMEASURABLE"
fi

# HEAD's copies of only the changed files the build includes: ids carry no
# file, so a copy the build leaves out (run_windows.go beside run_linux.go)
# would otherwise stand in for the function that was measured. A built file
# left with no function stays in, since a function moved out of it is not new.
COMPARED_LIST=()
read_lines COMPARED_LIST < "$COMPARED"
head_crapper_spans "crap-check[go]" "$BASE_SPANS" ${COMPARED_LIST[@]+"${COMPARED_LIST[@]}"} || exit 2

# Join by "<pkg>.<func>" and classify. The bands, the coverage requirement and
# the `package main` rule are lib/thresholds.py, shared with the other two
# modules and overridable per repo in .crap-gated.
ROWS="$(python3 "$SKILL_LIB/classify_rows.py" \
          --base-spans "$BASE_SPANS" --current "$CUR" --layout go --repo-root "$REPO_ROOT")" || {
  echo "crap-check: FAILED TO MEASURE - the measured rows could not be classified." >&2
  echo "  No row was built, which is not the same as having nothing to score." >&2
  exit 4
}

if [ -n "$ROWS" ]; then
  printf '%s\n' "$ROWS"
  echo "crap-check: measured $(printf '%s\n' "$ROWS" | wc -l | tr -d ' ') Go function(s) in ${#CHANGED[@]} changed file(s)."
else
  echo "crap-check: no Go functions to measure in ${#CHANGED[@]} changed Go file(s)."
  echo "crap-check: the scan ran and had nothing to score (declaration-only or comment-only change). Clean pass, not a measurement failure."
fi

GOCOGNIT_OVER="$(python3 "$SKILL_LIB/thresholds.py" --repo-root "$REPO_ROOT" --show cognitive)"
if [ "${#SURVIVING[@]}" -gt 0 ]; then
  COGNIT_STATUS=0
  COGNIT_OUT="$(go run github.com/uudashr/gocognit/cmd/gocognit@latest -over "$GOCOGNIT_OVER" "${SURVIVING[@]}" 2>"$RAW_ERR")" || COGNIT_STATUS=$?
  if [ "$COGNIT_STATUS" -ne 0 ]; then
    echo "crap-check: cognitive complexity unavailable (gocognit exit $COGNIT_STATUS); advisory only, CRAP table above still stands." >&2
    tail -n 5 "$RAW_ERR" | sed 's/^/  /' >&2
  elif [ -n "$COGNIT_OUT" ]; then
    echo ""
    echo "Cognitive complexity (advisory, >${GOCOGNIT_OVER}):"
    printf '%s\n' "$COGNIT_OUT"
  fi
fi
