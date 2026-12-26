#!/bin/sh
# Print one GitHub workflow annotation per case that did not pass, so the failure appears on the
# pull request's Files changed tab and in the run's annotation list. A case is annotated on the line of
# its `id:` in the suite file (line 1 when that line is not found). A case that passed in the
# baseline and no longer does is marked as a regression in the annotation title.
#
# Environment:
#   CT_RESULTS_DIR   Results directory written by run-suites.sh (default circuittwin-results).
#
# Reads <results>/*/report.json, source.txt (the suite file) and result.json (the `regressions`).
# GitHub shows at most 10 error annotations per step; the first 10 are printed and the rest are
# counted in a notice. Never fails the step.
set -eu
set -f
# A native jq.exe ends its lines with CR LF unless it gets -b (Windows runners).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) if command -v jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;;
esac

results="${CT_RESULTS_DIR:-circuittwin-results}"
command -v jq >/dev/null 2>&1 || {
  printf 'circuittwin: jq is not installed; no annotations were written\n' >&2
  exit 0
}
# The run stopped before it wrote any results (for example without a token); its own step says why.
[ -d "$results" ] || exit 0

# Workflow-command escaping: a property also escapes : and , ; the message does not.
msg() { printf '%s' "$1" | sed -e 's/%/%25/g' -e 's/\r/%0D/g'; }
prop() { msg "$1" | sed -e 's/:/%3A/g' -e 's/,/%2C/g'; }

# Line of `id: CASE` (YAML or JSON) in a suite file; 1 when absent.
case_line() {
  awk -v id="$2" '
    match($0, /"?id"?[ \t]*:[ \t]*/) {
      v = substr($0, RSTART + RLENGTH)
      sub(/[ \t,]+$/, "", v)
      gsub(/^["\047]|["\047]$/, "", v)
      if (v == id) { print NR; found = 1; exit }
    }
    END { if (!found) print 1 }' "$1"
}

# One tab-separated row per case that did not pass: source, case, verdict, baseline verdict, reason.
# Empty fields are written as - because read would merge adjacent tabs.
list="$results/.annotate.tsv"
: >"$list"
for dir in $(find "$results" -mindepth 1 -maxdepth 1 -type d | sort); do
  [ -f "$dir/report.json" ] || continue
  source=''
  if [ -f "$dir/source.txt" ]; then source=$(head -n 1 "$dir/source.txt"); fi
  [ -n "$source" ] || source='-'
  regressions='[]'
  if [ -f "$dir/result.json" ]; then
    regressions=$(jq -c '.regressions // []' "$dir/result.json" 2>/dev/null || printf '[]')
  fi
  jq -r --arg src "$source" --argjson reg "$regressions" '
    ($reg | map({key: .caseId, value: .before}) | from_entries) as $before
    | .results[]? | select(.verdict != "pass" and .verdict != "skipped")
    | [$src, .caseId, .verdict, ($before[.caseId] // "-"),
       ((.error // (if .verdict == "inconclusive" then .verdictNote.reason else null end)
         // ([.assertions[]? | select(.passed == false) | .message] | first)
         // "the case did not pass") | tostring | gsub("[\r\n\t]+"; " ") | .[:500])]
    | join("\t")' "$dir/report.json" >>"$list" 2>/dev/null || true
done

printed=0
extra=0
tab=$(printf '\t')
while IFS="$tab" read -r source case_id verdict before reason; do
  if [ "$printed" -ge 10 ]; then
    extra=$((extra + 1))
    continue
  fi
  printed=$((printed + 1))
  where=''
  if [ "$source" != '-' ] && [ -f "$source" ]; then
    where="file=$(prop "$source"),line=$(case_line "$source" "$case_id"),"
  fi
  title="CircuitTwin: $case_id $verdict"
  if [ "$before" != '-' ]; then title="CircuitTwin regression: $case_id ($before -> $verdict)"; fi
  printf '::error %stitle=%s::%s\n' "$where" "$(prop "$title")" "$(msg "$reason")"
done <"$list"
rm -f "$list"
if [ "$extra" -gt 0 ]; then
  printf '::notice::CircuitTwin: %s more cases did not pass; see the job summary and the report.json files\n' "$extra"
fi
exit 0
