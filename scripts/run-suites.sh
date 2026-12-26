#!/bin/sh
# Run CircuitTwin test suites and test matrices (cloud or local/offline) and collect results.
#
# Environment:
#   CT_SUITES                  Suite files, one per line (relative to the working directory).
#   CT_MATRICES                Test-matrix files (ct.test-matrix/1, ADR-0181), one per line.
#   CT_RUN_MODE                "auto" (default), "cloud", or "local".
#                              In "auto": uses cloud when CT_TOKEN is non-empty, else local when an
#                              offline licence is available or configured.
#   CT_SERVER                  Server origin for cloud runs (default https://app.circuittwin.ai).
#   CT_TOKEN                   CircuitTwin access token (ctk_...), never printed.
#   CT_OFFLINE_LICENCE         Optional path to a signed offline licence file (`licence.json`) OR the
#                              raw JSON content of one; installed via `ct licence install`.
#   CT_LICENCE_FILE            Optional alias for CT_OFFLINE_LICENCE when a file path is provided.
#   CT_CATALOG_BUNDLE          Optional offline `.ctbundle` archive installed via `ct catalog install`.
#   CT_CATALOG_BUNDLE_SHA256   Optional. The digest `ct catalog bundle` printed for CT_CATALOG_BUNDLE.
#   CT_TIMEOUT_SECONDS         Wait bound per cloud suite/matrix (default 1800).
#   CT_REF                     Optional. Git ref recorded on each submitted cloud suite.
#   CT_BASELINE                Optional. Cloud suite id / latest-on-ref:REF, or local report.json path.
#   CT_RESULTS_DIR             Output directory (default circuittwin-results).
#   CT_VCD_DIR                 Optional directory whose `*.vcd` waveform captures are copied into
#                              <results-dir>/vcd/ alongside any VCD files generated under <results-dir>.
#   CT_SUMMARY_FILE            File the Markdown summary is appended to (a job summary). Optional.
#   CT_OUTPUT_FILE             File `name=value` outputs are appended to (GITHUB_OUTPUT). Optional.
#
# Outputs written to CT_OUTPUT_FILE: exit-code, result, results-dir, suite-url, sarif-file, vcd-count, regressions.
# Exit code: 0 every case passed; 1 a case failed, errored or was inconclusive; 2 invalid input or
# credentials; 3 the service or runtime failed. With several suites/matrices the highest code wins.
set -eu
set -f
# A native jq.exe ends its lines with CR LF unless it gets -b (Windows runners).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) if command -v jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;;
esac

fail() {
  printf 'circuittwin: %s\n' "$*" >&2
  if [ -n "${CT_SUMMARY_FILE:-}" ]; then printf '### CircuitTwin tests did not run\n\n%s\n' "$*" >>"$CT_SUMMARY_FILE"; fi
  exit 2
}

if [ -n "${CT_BIN:-}" ] && [ -x "$CT_BIN" ]; then
  CT_CMD="$CT_BIN"
elif command -v ct >/dev/null 2>&1; then
  CT_CMD=$(command -v ct)
elif command -v ct.exe >/dev/null 2>&1; then
  CT_CMD=$(command -v ct.exe)
else
  fail "ct is not installed; run the install step first"
fi

results="${CT_RESULTS_DIR:-circuittwin-results}"
timeout="${CT_TIMEOUT_SECONDS:-1800}"
run_mode="${CT_RUN_MODE:-auto}"
case "$timeout" in
  '' | *[!0-9]*) fail "timeout must be a whole number of seconds" ;;
esac
case "$run_mode" in
  auto | cloud | local) ;;
  *) fail "run-mode must be auto, cloud or local (got '$run_mode')" ;;
esac

suites=$(printf '%s\n' "${CT_SUITES:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true)
matrices=$(printf '%s\n' "${CT_MATRICES:-}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true)
[ -n "$suites" ] || [ -n "$matrices" ] || fail "no suite or matrix file given"

# Optional offline licence installation (never prints or leaves raw licence secrets on disk outside CT_CONFIG_DIR).
licence_input="${CT_OFFLINE_LICENCE:-${CT_LICENCE_FILE:-}}"
tmp_lic=''
cleanup_tmp() {
  if [ -n "$tmp_lic" ] && [ -f "$tmp_lic" ]; then
    rm -f "$tmp_lic"
  fi
}
trap cleanup_tmp EXIT

if [ -n "$licence_input" ]; then
  if [ -f "$licence_input" ]; then
    "$CT_CMD" licence install "$licence_input" >/dev/null || fail "could not install offline licence from $licence_input"
  else
    tmp_lic=$(mktemp "${TMPDIR:-/tmp}/ct-licence.XXXXXX.json" 2>/dev/null || printf '%s/ct-licence.%s.json' "${TMPDIR:-/tmp}" "$$")
    umask 077
    printf '%s\n' "$licence_input" >"$tmp_lic"
    chmod 0600 "$tmp_lic" 2>/dev/null || true
    "$CT_CMD" licence install "$tmp_lic" >/dev/null || fail "offline-licence value is not a valid signed CircuitTwin licence"
    rm -f "$tmp_lic"
    tmp_lic=''
  fi
  printf 'circuittwin: installed offline licence\n'
fi

if [ -n "${CT_CATALOG_BUNDLE:-}" ]; then
  [ -f "$CT_CATALOG_BUNDLE" ] || fail "catalog-bundle does not exist ($CT_CATALOG_BUNDLE)"
  if [ -n "${CT_CATALOG_BUNDLE_SHA256:-}" ]; then
    "$CT_CMD" catalog install "$CT_CATALOG_BUNDLE" --sha256 "$CT_CATALOG_BUNDLE_SHA256" >/dev/null \
      || fail "catalog-bundle failed SHA-256 or bundle integrity check"
  else
    "$CT_CMD" catalog install "$CT_CATALOG_BUNDLE" >/dev/null \
      || fail "catalog-bundle failed integrity check"
  fi
  printf 'circuittwin: installed offline catalog bundle %s\n' "$CT_CATALOG_BUNDLE"
fi

if [ "$run_mode" = "auto" ]; then
  if [ -n "${CT_TOKEN:-}" ]; then
    run_mode=cloud
  elif [ -n "$licence_input" ] || "$CT_CMD" licence status >/dev/null 2>&1; then
    run_mode=local
  else
    fail "token or offline-licence is required (store CIRCUITTWIN_TOKEN as a secret, pass offline-licence, or set run-mode: local)"
  fi
fi

if [ "$run_mode" = "cloud" ]; then
  [ -n "${CT_SERVER:-}" ] || fail "server is required in cloud mode"
  [ -n "${CT_TOKEN:-}" ] || fail "token is required in cloud mode (or use offline-licence / run-mode: local)"
  export CT_SERVER CT_TOKEN
else
  # Local mode: clear CT_TOKEN only if empty; keep CT_SERVER optional if cached twins resolve.
  if [ -n "${CT_SERVER:-}" ]; then export CT_SERVER; fi
fi

mkdir -p "$results"
marker='<!-- circuittwin-ci-report -->'
printf '%s\n' "$marker" >"$results/summary.md"
overall=0
n=0
url=''
regressions=0
IFS='
'

write_local_suite_markdown() {
  suite_path="$1"
  report_json="$2"
  md_out="$3"
  if command -v jq >/dev/null 2>&1 && [ -f "$report_json" ]; then
    jq -r --arg marker "$marker" --arg path "$suite_path" '
      $marker,
      "",
      "### CircuitTwin local suite: \($path)",
      "",
      "**\(.summary.passed // 0) / \(.summary.total // 0) passed** (\(.summary.failed // 0) failed, \(.summary.errored // 0) errored, \(.summary.inconclusive // 0) inconclusive, \(.summary.skipped // 0) skipped)",
      "",
      (if ([.results[]? | select(.verdict != "pass" and .verdict != "skipped")] | length) > 0 then
        "#### Cases that did not pass\n\n| Case | Verdict | Reason |\n|---|---|---|\n" +
        ([.results[]? | select(.verdict != "pass" and .verdict != "skipped")
          | "| `\(.caseId)` | \(.verdict) | \((.error // .verdictNote.reason // ([.assertions[]? | select(.passed == false) | .message] | first) // "-") | tostring | gsub("[\r\n|]+"; " ")) |"]
         | join("\n"))
      else "" end)
    ' "$report_json" >"$md_out" 2>/dev/null || {
      printf '%s\n\n### CircuitTwin local suite: %s\n\nReport written to `report.json`.\n' "$marker" "$suite_path" >"$md_out"
    }
  else
    printf '%s\n\n### CircuitTwin local suite: %s\n\nReport written to `report.json`.\n' "$marker" "$suite_path" >"$md_out"
  fi
}

# 0 unless the workspace's recent suites show no completed suite on the baseline ref, so the
# first run on a branch is submitted once, without a baseline, instead of run and then repeated.
baseline_may_exist() {
  ref="${1#latest-on-ref:}"
  [ "$ref" != "$1" ] || return 0
  command -v jq >/dev/null 2>&1 || return 0
  listing=$("$CT_CMD" cloud suite list --json 2>/dev/null) || return 0
  printf '%s' "$listing" | jq -e --arg r "$ref" '((.suites // []) | length) >= 50 or any(.suites[]?; .ref == $r and .status == "completed")' >/dev/null 2>&1 || [ $? -ne 1 ]
}

# One cloud `ct cloud suite run`; $1 is the baseline ('' for none).
run_cloud_suite() {
  set -- "$1" cloud suite run "$suite" --wait --timeout "$timeout" --json \
    --junit "$out/junit.xml" --report "$out/report.json" --markdown "$out/summary.md"
  baseline="$1"
  shift
  if [ -n "${CT_REF:-}" ]; then set -- "$@" --ref "$CT_REF"; fi
  if [ -n "$baseline" ]; then set -- "$@" --baseline "$baseline"; fi
  "$CT_CMD" "$@" >"$out/result.json"
}

# For each regressed case, a link that opens the baseline's run and this one side by side in the app.
# Only the server knows the baseline's runs; without jq or an answer the report has no links.
add_compare_links() {
  base=$(jq -r 'select(.regressed == true) | .baseline.suite // empty' "$out/result.json" 2>/dev/null) || return 0
  [ -n "$base" ] || return 0
  "$CT_CMD" cloud suite wait "$base" --report "$out/baseline.json" >/dev/null 2>&1 || true
  jq -r --slurpfile base "$out/baseline.json" --slurpfile head "$out/report.json" '
    def by_case: [.[0].results[]? | select(.serverRunId) | {key: .caseId, value: .}] | from_entries;
    ($base | by_case) as $old | ($head | by_case) as $new
    | [.regressions[]?.caseId | select($old[.] and $new[.])
       | "- `\(.)`: [this run next to the baseline run](\($new[.].runUrl | sub("/[^/]*$"; ""))/compare?base=\($old[.].serverRunId)&head=\($new[.].serverRunId))"]
    | if length > 0 then "\n#### Compare the regressed cases\n\n" + join("\n") else empty end
  ' "$out/result.json" >>"$out/summary.md" 2>/dev/null || true
  rm -f "$out/baseline.json"
}

run_local_suite() {
  set -- test run "$suite" --junit "$out/junit.xml" --report "$out/report.json" --json
  if [ -n "${CT_BASELINE:-}" ] && [ -f "$CT_BASELINE" ]; then
    set -- "$@" --baseline "$CT_BASELINE" --fail-on-regression
  fi
  "$CT_CMD" "$@" >"$out/result.json"
}

for suite in $suites; do
  n=$((n + 1))
  name=$(basename "$suite" | sed -e 's/\.[^.]*$//' -e 's/[^A-Za-z0-9._-]/_/g')
  out="$results/$n-$name"
  mkdir -p "$out"
  printf 'circuittwin: running %s (%s)\n' "$suite" "$run_mode"
  code=0
  note=''
  if [ "$run_mode" = "cloud" ]; then
    use_baseline="${CT_BASELINE:-}"
    if [ -n "$use_baseline" ] && ! baseline_may_exist "$use_baseline"; then
      printf 'circuittwin: no earlier completed suite on %s; running %s without a baseline\n' "${use_baseline#latest-on-ref:}" "$suite"
      note="No earlier completed suite on \`${use_baseline#latest-on-ref:}\` to compare with, so regressions were not checked in this run."
      use_baseline=''
    fi
    run_cloud_suite "$use_baseline" || code=$?
    if [ "$code" = 2 ] && [ -n "$use_baseline" ] && grep -q 'no completed suite on ref' "$out/result.json" 2>/dev/null; then
      printf 'circuittwin: no earlier completed suite on %s; running %s without a baseline\n' "${CT_BASELINE#latest-on-ref:}" "$suite"
      code=0
      run_cloud_suite '' || code=$?
      note="No earlier completed suite on \`${CT_BASELINE#latest-on-ref:}\` to compare with, so regressions were not checked in this run."
    fi
    add_compare_links
  else
    run_local_suite || code=$?
    if [ "$code" = 0 ] || [ "$code" = 1 ]; then
      write_local_suite_markdown "$suite" "$out/report.json" "$out/summary.md"
    fi
  fi
  printf '%s\n' "$suite" >"$out/source.txt"
  cat "$out/result.json"
  case "$code" in
    0 | 1) ;;
    *)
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
  found=$(sed -n 's/.*"url":"\([^"]*\)".*/\1/p' "$out/result.json" | head -n 1 || true)
  if [ -n "$found" ]; then url="$found"; fi
  if command -v jq >/dev/null 2>&1; then
    count=$(jq -r '(.regressions // .baseline.regressions // []) | length' "$out/result.json" 2>/dev/null || echo 0)
    case "$count" in '' | *[!0-9]*) count=0 ;; esac
    regressions=$((regressions + count))
  fi
  if [ "$code" -gt "$overall" ]; then overall="$code"; fi
done

# Run ct with the given arguments: its output goes to $out/result.txt; its messages go to the log and
# to $out/messages.txt, because a matrix that cannot start explains itself only there.
run_matrix() {
  {
    {
      status=0
      "$CT_CMD" "$@" 2>&1 >&3 3>&- || status=$?
      printf '%s' "$status" >"$out/.status"
    } | tee "$out/messages.txt" >&2
  } 3>"$out/result.txt"
  status=$(cat "$out/.status")
  rm -f "$out/.status"
  return "$status"
}

for matrix in $matrices; do
  n=$((n + 1))
  name=$(basename "$matrix" | sed -e 's/\.[^.]*$//' -e 's/[^A-Za-z0-9._-]/_/g')
  out="$results/$n-$name"
  mkdir -p "$out"
  printf 'circuittwin: running test matrix %s (%s)\n' "$matrix" "$run_mode"
  code=0
  if [ "$run_mode" = "cloud" ]; then
    run_matrix test matrix run "$matrix" --cloud --timeout "$timeout" --out "$out" || code=$?
    # The server keeps the coverage of its matrices; report-extras.sh asks for it by this id.
    sed -n 's/^matrix \([0-9A-Za-z-]*\): submitted.*/\1/p' "$out/messages.txt" | head -n 1 >"$out/matrix-id.txt"
  else
    set -- test matrix run "$matrix" --out "$out"
    if [ -n "${CT_BASELINE:-}" ] && [ -f "$CT_BASELINE" ]; then
      set -- "$@" --baseline "$CT_BASELINE" --fail-on-regression
    fi
    run_matrix "$@" || code=$?
  fi
  cat "$out/result.txt"
  if [ ! -f "$out/summary.md" ]; then
    {
      printf '### CircuitTwin test matrix: %s\n\nThe matrix did not run (exit code %s).\n\n```\n' "$matrix" "$code"
      cat "$out/result.txt"
      tail -n 20 "$out/messages.txt"
      printf '\n```\n'
    } >"$out/summary.md"
  fi
  rm -f "$out/messages.txt"
  count=$(sed -n 's/^against .*: \([0-9][0-9]*\) regressions, .*/\1/p' "$out/result.txt" | head -n 1)
  regressions=$((regressions + ${count:-0}))
  sed -e '/circuittwin-ci-report/d' "$out/summary.md" >>"$results/summary.md"
  printf '\n' >>"$results/summary.md"
  if [ "$code" -gt "$overall" ]; then overall="$code"; fi
done

# Gather VCD waveform traces from CT_VCD_DIR (or results subdirs) into $results/vcd/ preserving subpaths so identically named files never overwrite each other.
vcd_count=0
vcd_dest="$results/vcd"
copy_vcd() {
  src="$1"
  rel="$2"
  rel="${rel#/}"
  target="$vcd_dest/$rel"
  if [ -e "$target" ]; then
    target="${target%.vcd}-$((vcd_count + 1)).vcd"
  fi
  mkdir -p "$(dirname "$target")"
  cp -- "$src" "$target"
  vcd_count=$((vcd_count + 1))
}
if [ -n "${CT_VCD_DIR:-}" ] && [ -d "$CT_VCD_DIR" ]; then
  vcd_base="${CT_VCD_DIR%/}"
  vcd_found=$(find "$vcd_base" -type f -name '*.vcd' 2>/dev/null | sort || true)
  if [ -n "$vcd_found" ]; then
    mkdir -p "$vcd_dest"
    for vf in $vcd_found; do
      copy_vcd "$vf" "${vf#"$vcd_base"/}"
    done
  fi
fi
res_base="${results%/}"
for vf in $(find "$res_base" -path "$vcd_dest" -prune -o -type f -name '*.vcd' -print 2>/dev/null | sort || true); do
  mkdir -p "$vcd_dest"
  copy_vcd "$vf" "${vf#"$res_base"/}"
done

sarif_file=$(find "$results" -type f -name '*.sarif' 2>/dev/null | sort | head -n 1 || true)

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
    printf 'sarif-file=%s\n' "$sarif_file"
    printf 'vcd-count=%s\n' "$vcd_count"
    printf 'regressions=%s\n' "$regressions"
  } >>"$CT_OUTPUT_FILE"
fi
printf 'circuittwin: %s (exit code %s)\n' "$verdict" "$overall"
exit "$overall"
