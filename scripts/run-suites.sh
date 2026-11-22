#!/bin/sh
# Run CircuitTwin test suites with `ct cloud suite run` and test matrices with
# `ct test matrix run --cloud`, and collect the results.
#
# Environment:
#   CT_SUITES           Suite files, one per line (relative to the working directory).
#   CT_MATRICES         Test-matrix files (ct.test-matrix/1, ADR-0181), one per line. Each writes
#                       junit.xml, report.json, report.sarif, evidence.json and summary.md.
#   CT_SERVER           Server origin, for example https://app.circuittwin.ai.
#   CT_TOKEN            CircuitTwin access token (ctk_...), never printed.
#   CT_TIMEOUT_SECONDS  Wait bound per suite (default 1800); queued cases are cancelled on timeout.
#   CT_REF              Optional. Git ref recorded on each submitted suite (ct defaults to GITHUB_REF_NAME,
#                       else CI_COMMIT_REF_NAME).
#   CT_BASELINE         Optional. A suite id or latest-on-ref:REF; each suite is compared with it and
#                       `regressions` is added to its result. When no completed suite exists on that ref
#                       yet, the suite runs once more without a baseline and the summary says so.
#   CT_RESULTS_DIR      Output directory (default circuittwin-results).
#   CT_SUMMARY_FILE     File the Markdown summary is appended to (a job summary). Optional.
#   CT_OUTPUT_FILE      File `name=value` outputs are appended to (GITHUB_OUTPUT). Optional.
#
# Writes <results>/<n>-<suite name>/{junit.xml,report.json,summary.md,result.json} per suite,
# <results>/<n>-<matrix name>/{junit.xml,report.json,report.sarif,evidence.json,summary.md} per
# matrix, and <results>/summary.md for all. Exit code: 0 every case passed; 1 a case failed, errored or was
# inconclusive; 2 invalid suite, input or credentials; 3 the service could not run it. With
# several suites the highest code wins and every suite still runs.
set -eu
set -f

fail() {
  printf 'circuittwin: %s\n' "$*" >&2
  exit 2
}

[ -n "${CT_SERVER:-}" ] || fail "server is required"
[ -n "${CT_TOKEN:-}" ] || fail "token is required (store a CircuitTwin access token as a secret)"
command -v ct >/dev/null 2>&1 || fail "ct is not installed; run the install step first"
results="${CT_RESULTS_DIR:-circuittwin-results}"
timeout="${CT_TIMEOUT_SECONDS:-1800}"
case "$timeout" in
  '' | *[!0-9]*) fail "timeout must be a whole number of seconds" ;;
esac

suites=$(printf '%s\n' "${CT_SUITES:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true)
matrices=$(printf '%s\n' "${CT_MATRICES:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true)
[ -n "$suites" ] || [ -n "$matrices" ] || fail "no suite or matrix file given"

# ct reads the server and token from the environment; neither appears on a command line.
export CT_SERVER CT_TOKEN
mkdir -p "$results"
marker='<!-- circuittwin-ci-report -->'
printf '%s\n' "$marker" >"$results/summary.md"
overall=0
n=0
url=''
regressions=0
IFS='
'
# One `ct cloud suite run`; $1 is the baseline ('' for none). The token and server come from the environment.
run_suite() {
  set -- "$1" cloud suite run "$suite" --wait --timeout "$timeout" --json \
    --junit "$out/junit.xml" --report "$out/report.json" --markdown "$out/summary.md"
  baseline="$1"
  shift
  if [ -n "${CT_REF:-}" ]; then set -- "$@" --ref "$CT_REF"; fi
  if [ -n "$baseline" ]; then set -- "$@" --baseline "$baseline"; fi
  ct "$@" >"$out/result.json"
}
for suite in $suites; do
  n=$((n + 1))
  name=$(basename "$suite" | sed -e 's/\.[^.]*$//' -e 's/[^A-Za-z0-9._-]/_/g')
  out="$results/$n-$name"
  mkdir -p "$out"
  printf 'circuittwin: running %s\n' "$suite"
  code=0
  run_suite "${CT_BASELINE:-}" || code=$?
  note=''
  if [ "$code" = 2 ] && [ -n "${CT_BASELINE:-}" ] && grep -q 'no completed suite on ref' "$out/result.json" 2>/dev/null; then
    printf 'circuittwin: no earlier completed suite on %s; running %s without a baseline\n' "${CT_BASELINE#latest-on-ref:}" "$suite"
    code=0
    run_suite '' || code=$?
    note="No earlier completed suite on \`${CT_BASELINE#latest-on-ref:}\` to compare with, so regressions were not checked in this run."
  fi
  printf '%s\n' "$suite" >"$out/source.txt"
  cat "$out/result.json"
  case "$code" in
    0 | 1) ;;
    *)
      # The suite did not run to a report: say so in the summary.
      {
        printf '### CircuitTwin test suite: %s\n\nThe suite did not run (exit code %s).\n\n```json\n' "$suite" "$code"
        cat "$out/result.json"
        printf '\n```\n'
      } >"$out/summary.md"
      ;;
  esac
  sed -e '/circuittwin-ci-report/d' "$out/summary.md" >>"$results/summary.md"
  printf '\n' >>"$results/summary.md"
  if [ -n "$note" ]; then
    printf '%s\n\n' "$note" | tee -a "$out/summary.md" >>"$results/summary.md"
  fi
  found=$(sed -n 's/.*"url":"\([^"]*\)".*/\1/p' "$out/result.json" | head -n 1)
  if [ -n "$found" ]; then url="$found"; fi
  if command -v jq >/dev/null 2>&1; then
    count=$(jq -r '(.regressions // []) | length' "$out/result.json" 2>/dev/null || echo 0)
    case "$count" in '' | *[!0-9]*) count=0 ;; esac
    regressions=$((regressions + count))
  fi
  if [ "$code" -gt "$overall" ]; then overall="$code"; fi
done
for matrix in $matrices; do
  n=$((n + 1))
  name=$(basename "$matrix" | sed -e 's/\.[^.]*$//' -e 's/[^A-Za-z0-9._-]/_/g')
  out="$results/$n-$name"
  mkdir -p "$out"
  printf 'circuittwin: running test matrix %s\n' "$matrix"
  code=0
  ct test matrix run "$matrix" --cloud --timeout "$timeout" --out "$out" \
    >"$out/result.txt" || code=$?
  cat "$out/result.txt"
  if [ ! -f "$out/summary.md" ]; then
    {
      printf '### CircuitTwin test matrix: %s\n\nThe matrix did not run (exit code %s).\n\n```\n' "$matrix" "$code"
      cat "$out/result.txt"
      printf '\n```\n'
    } >"$out/summary.md"
  fi
  sed -e '/circuittwin-ci-report/d' "$out/summary.md" >>"$results/summary.md"
  printf '\n' >>"$results/summary.md"
  if [ "$code" -gt "$overall" ]; then overall="$code"; fi
done

case "$overall" in
  0) verdict=passed ;;
  1) verdict=failed ;;
  *) verdict=error ;;
esac
if [ -n "${CT_SUMMARY_FILE:-}" ]; then
  sed -e '/circuittwin-ci-report/d' "$results/summary.md" >>"$CT_SUMMARY_FILE"
fi
if [ -n "${CT_OUTPUT_FILE:-}" ]; then
  {
    printf 'exit-code=%s\n' "$overall"
    printf 'result=%s\n' "$verdict"
    printf 'results-dir=%s\n' "$results"
    printf 'suite-url=%s\n' "$url"
    printf 'regressions=%s\n' "$regressions"
  } >>"$CT_OUTPUT_FILE"
fi
printf 'circuittwin: %s (exit code %s)\n' "$verdict" "$overall"
exit "$overall"
