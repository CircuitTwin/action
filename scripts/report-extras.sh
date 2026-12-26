#!/bin/sh
# Add the optional sections to the run summary: unmodelled accesses (top 10), coverage percentage and
# the timing band. Every section appears only when its data exists, so a run without these inputs
# produces the summary it always did.
#
# Environment:
#   CT_RESULTS_DIR         Results directory written by run-suites.sh (default circuittwin-results).
#   CT_UNMODELLED_POLICY   Empty (default): list accesses, no gate. allow: list them, no gate.
#                          behavioural: same as allow (the server already applied its policy to each
#                          verdict). strict: the job also fails when any access is listed.
#   CT_COVERAGE_FORMAT     Empty (default): no coverage. lcov or cobertura: run
#                          `ct compliance coverage` on each matrix result directory. The matrix
#                          file must have `coverage: true`.
#   CT_SERVER, CT_TOKEN    The sign-in `ct compliance coverage` checks (or an installed licence).
#   CT_SUMMARY_FILE        File the sections are appended to (a job summary). Optional.
#   CT_OUTPUT_FILE         File `name=value` outputs are appended to (GITHUB_OUTPUT). Optional.
#
# Outputs: coverage-percent, unmodelled-accesses, unmodelled-gate (0 or 1).
# Exit code: 0, or 1 when the strict gate trips. Under strict, a missing jq, a jq failure on a report
# or a truncated access list also trips it (fail closed). Otherwise a missing jq or a failed coverage
# export is a warning, never a failure. The verdict of the run itself is not changed here.
set -eu
set -f
# A native jq.exe ends its lines with CR LF unless it gets -b (Windows runners).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) if command -v jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;;
esac

results="${CT_RESULTS_DIR:-circuittwin-results}"
policy="${CT_UNMODELLED_POLICY:-}"
cov="${CT_COVERAGE_FORMAT:-}"
summary="$results/summary.md"
extras="$results/extras.md"
# The run stopped before it wrote any results (for example without a token); its own step says why.
[ -d "$results" ] || exit 0
: >"$extras"
gate=0
accesses=0
percent=''

warn() { printf 'circuittwin: warning: %s\n' "$*" >&2; }

case "$policy" in
  '' | allow | behavioural | strict) ;;
  *) printf 'circuittwin: unmodelled-policy must be allow, behavioural or strict\n' >&2; exit 2 ;;
esac
case "$cov" in
  '' | lcov | cobertura) ;;
  *) printf 'circuittwin: coverage-format must be lcov or cobertura\n' >&2; exit 2 ;;
esac

# Report files, one per line. IFS is a newline only (and globbing is off), so a results directory with
# spaces in its path reaches jq intact. Only regular files are read.
nl='
'
IFS="$nl"
# shellcheck disable=SC2046
reports=$(find "$results" -type f -name report.json 2>/dev/null | sort || true)
strict=0
if [ "$policy" = strict ]; then strict=1; fi

# A strict gate whose input could not be read must fail, never pass.
fail_closed() {
  printf 'circuittwin: unmodelled-policy strict: %s; failing the gate\n' "$1" >&2
  printf '#### Unmodelled accesses\n\nThe strict gate could not read the reports (%s), so it fails.\n\n' "$1" >>"$extras"
  gate=1
}

# Unmodelled accesses, from verdictNote.accesses of every case in every report.json.
if [ -n "$reports" ]; then
  if command -v jq >/dev/null 2>&1; then
    jqfail=0
    # shellcheck disable=SC2086
    rows=$(jq -s -r '
      def cell: tostring | explode | map(if . < 32 or . == 127 then 32 else . end) | implode
        | .[:200] | gsub("\\|";"\\|") | gsub("`";"'"'"'")
        | gsub("&";"\u0026amp;") | gsub("<";"\u0026lt;") | gsub(">";"\u0026gt;");
      [ .[] | .. | objects | select(has("accesses") and (.accesses | type == "array"))
        | .accesses[] | select(type == "object" and has("code")) ] as $all
      | ([ .[] | .. | objects | select(.truncated == true and has("reason")) ] | length) as $cut
      | ($all
      | group_by([.code, .peripheral, .register])
      | map({code: .[0].code, peripheral: .[0].peripheral, register: .[0].register,
             access: (map(.access) | map(select(. != null)) | unique | join("/")),
             count: (map(.count // 1) | add)})
      | sort_by(-.count)) as $g
      | "TOTAL \($g | length)", "CUT \($cut)",
        ($g[:10][] | "ROW \(.count)\t\(.code | cell)\t\(.peripheral // "-" | cell)\t\(.register // "-" | cell)\t\(.access | cell)")
    ' $reports 2>/dev/null) || jqfail=1
    if [ "$jqfail" = 1 ]; then
      warn "jq could not read the reports"
      if [ "$strict" = 1 ]; then fail_closed "jq failed on a report"; fi
    else
      total=$(printf '%s\n' "$rows" | sed -n 's/^TOTAL //p' | head -n 1)
      cut=$(printf '%s\n' "$rows" | sed -n 's/^CUT //p' | head -n 1)
      accesses=${total:-0}
      cut=${cut:-0}
      if [ "$accesses" -gt 0 ]; then
        {
          printf '#### Unmodelled accesses\n\n'
          printf '%s distinct register or address entries the twin does not model (accounting is provisional). Top 10 by count:\n\n' "$accesses"
          printf '| Count | Code | Peripheral | Register | Access |\n|---|---|---|---|---|\n'
          printf '%s\n' "$rows" | sed -n 's/^ROW //p' | while IFS="$(printf '\t')" read -r c code per reg acc; do
            printf '| %s | `%s` | %s | %s | %s |\n' "$c" "$code" "$per" "$reg" "$acc"
          done
          printf '\n'
        } >>"$extras"
        if [ "$strict" = 1 ]; then gate=1; fi
      fi
      if [ "$cut" -gt 0 ]; then
        printf '%s verdict note(s) hit the access log bound, so the access list may be incomplete.\n\n' "$cut" >>"$extras"
        if [ "$strict" = 1 ]; then gate=1; fi
      fi
    fi
  else
    warn "jq is not installed; the unmodelled-access and timing sections were skipped"
    if [ "$strict" = 1 ]; then fail_closed "jq is not installed"; fi
  fi
fi

# Timing band: one line per distinct band, never one band for the whole run.
if [ -n "$reports" ] && command -v jq >/dev/null 2>&1; then
  bands=''
  for r in $reports; do
    lines=$(jq -r '
      [ .. | objects | select(has("band") and (.band | type == "object")) | .band ] | unique | .[]
      | if .status == "measured"
        then "measured on \(.samples) held-out samples: \(.pctWithin5)% within 5%, \(.pctWithin10)% within 10%"
        else "none (unmeasured): the timing figures carry no published error band" end
    ' "$r" 2>/dev/null || true)
    [ -n "$lines" ] || continue
    name=$(printf '%s' "${r#"$results"/}" | tr -c 'A-Za-z0-9._/ -' '?')
    bands="$bands$(printf '%s\n' "$lines" | sed "s|\$|\t$name|")$nl"
  done
  distinct=$(printf '%s' "$bands" | cut -f1 | sort -u | sed '/^$/d')
  if [ -n "$distinct" ]; then
    count=$(printf '%s\n' "$distinct" | wc -l | tr -d ' ')
    {
      printf '#### Timing band\n\n'
      if [ "$count" = 1 ]; then
        printf '%s.\n\n' "$distinct"
      else
        printf '%s\n' "$distinct" | while IFS= read -r d; do
          from=$(printf '%s' "$bands" | awk -F'\t' -v d="$d" '$1 == d {printf "%s%s", (n++ ? ", " : ""), $2}')
          printf -- '- %s (%s)\n' "$d" "$from"
        done
        printf '\n'
      fi
    } >>"$extras"
  fi
fi

# Coverage: export from each matrix result and report the line percentage.
if [ -n "$cov" ]; then
  ct_cov_bin=''
  if [ -n "${CT_BIN:-}" ] && [ -x "$CT_BIN" ]; then
    ct_cov_bin="$CT_BIN"
  elif command -v ct >/dev/null 2>&1; then
    ct_cov_bin=$(command -v ct)
  elif command -v ct.exe >/dev/null 2>&1; then
    ct_cov_bin=$(command -v ct.exe)
  fi
  if [ -z "$ct_cov_bin" ]; then
    warn "ct is not installed; coverage was skipped"
  else
    ext=info
    if [ "$cov" = cobertura ]; then ext=xml; fi
    exported=0
    lines_found=0
    lines_hit=0
    for dir in $(find "$results" -mindepth 1 -maxdepth 1 -type d | sort); do
      [ -f "$dir/evidence.json" ] || continue
      file="$dir/coverage.$ext"
      set -- --matrix-out "$dir"
      if [ ! -f "$dir/executed-code.json" ] && [ -s "$dir/matrix-id.txt" ]; then set -- --cloud "$(cat "$dir/matrix-id.txt")"; fi
      if ! "$ct_cov_bin" compliance coverage "$@" --format "$cov" --out "$file" >"$dir/coverage.log" 2>&1; then
        warn "coverage export failed for $dir (see coverage.log)"
        continue
      fi
      exported=1
      # One image writes the file; several write coverage-<label>.<ext> into a folder of that name. The
      # folder gets a name of its own, because GitLab fails a job whose coverage pattern matches a folder.
      if [ -d "$file" ]; then
        rm -rf "$dir/coverage"
        mv "$file" "$dir/coverage"
      fi
    done
    for f in $(find "$results" -type f -name "coverage*.$ext" | sort); do
      if [ "$cov" = lcov ]; then
        counts=$(awk -F: '/^LF:/ {f += $2} /^LH:/ {h += $2} END {printf "%d %d", f, h}' "$f")
      else
        counts=$(sed -n 's/.*<coverage[^>]* lines-covered="\([0-9]*\)" lines-valid="\([0-9]*\)".*/\2 \1/p' "$f" | head -n 1)
      fi
      [ -n "$counts" ] || continue
      lines_found=$((lines_found + ${counts% *}))
      lines_hit=$((lines_hit + ${counts#* }))
    done
    if [ "$lines_found" -gt 0 ]; then
      percent=$(awk -v h="$lines_hit" -v f="$lines_found" 'BEGIN {printf "%.1f", 100 * h / f}')
      printf '#### Coverage\n\nObject-code line coverage: **%s%%** (%s of %s lines; provisional).\n\n' "$percent" "$lines_hit" "$lines_found" >>"$extras"
    elif [ "$exported" = 1 ]; then
      printf '#### Coverage\n\nNo line coverage: the firmware has no line tables. Build it with `-g`.\n\n' >>"$extras"
    fi
  fi
fi

if [ -s "$extras" ]; then
  cat "$extras" >>"$summary"
  if [ -n "${CT_SUMMARY_FILE:-}" ]; then cat "$extras" >>"$CT_SUMMARY_FILE"; fi
fi
if [ -n "${CT_OUTPUT_FILE:-}" ]; then
  {
    printf 'coverage-percent=%s\n' "$percent"
    printf 'unmodelled-accesses=%s\n' "$accesses"
    printf 'unmodelled-gate=%s\n' "$gate"
  } >>"$CT_OUTPUT_FILE"
fi
if [ "$gate" = 1 ]; then
  printf 'circuittwin: unmodelled-policy strict: %s unmodelled entries listed or the access list was cut\n' "$accesses" >&2
  exit 1
fi
exit 0
