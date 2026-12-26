#!/bin/sh
# Post the suite report as ONE pull request review per run, then supersede the review the previous
# run posted. The review event is always COMMENT: it never approves and never requests changes, so
# it cannot satisfy or block a branch protection rule.
#
# Environment:
#   GH_TOKEN            The workflow's GITHUB_TOKEN (permissions: pull-requests: write).
#   GITHUB_REPOSITORY   owner/repo.
#   PR_NUMBER           Pull request number.
#   SUMMARY_FILE        Markdown that starts with the circuittwin-ci-report marker.
#   COMMIT_SHA          Head commit the review is attached to (optional).
#   PR_HEAD_REPO        owner/repo of the pull request's head. A different repository is a fork:
#                       its workflows get no secrets and a read-only token, so nothing is posted.
#   GITHUB_API_URL, GITHUB_GRAPHQL_URL, GITHUB_SERVER_URL, GITHUB_RUN_ID   Set by GitHub Actions.
#   CT_DRY_RUN          Non-empty: send nothing. Print each request that would be sent (stderr) and
#                       use CT_DRY_RUN_REVIEWS (a file holding the JSON the list-reviews call
#                       would return, default []) as the existing reviews.
#
# The previous review is superseded by editing its body (a submitted COMMENT review cannot be
# dismissed); when the edit is refused it is minimized as outdated instead. A failure here never
# changes the test verdict: it is reported as a warning.
set -eu
# A native jq.exe ends its lines with CR LF unless it gets -b (Windows runners).
case "$(uname -s)" in
  MINGW* | MSYS* | CYGWIN*) if command -v jq >/dev/null 2>&1; then jq() { command jq -b "$@"; }; fi ;;
esac

marker='<!-- circuittwin-ci-report -->'
superseded='<!-- circuittwin-ci-report-superseded -->'
dry="${CT_DRY_RUN:-}"
api="${GITHUB_API_URL:-https://api.github.com}"
graphql="${GITHUB_GRAPHQL_URL:-https://api.github.com/graphql}"
tab=$(printf '\t')

warn() {
  printf '::warning::CircuitTwin: %s\n' "$*"
  exit 0
}
notice() {
  printf '::notice::CircuitTwin: %s\n' "$*"
  exit 0
}

[ -n "${PR_NUMBER:-}" ] || notice "this event is not a pull request; no review was posted"
if [ -n "${PR_HEAD_REPO:-}" ] && [ "$PR_HEAD_REPO" != "${GITHUB_REPOSITORY:-}" ]; then
  notice "this pull request comes from a fork ($PR_HEAD_REPO); its workflow has no secrets and a read-only token, so no review was posted"
fi
[ -n "${GITHUB_REPOSITORY:-}" ] || warn "GITHUB_REPOSITORY is not set; no review was posted"
[ -s "${SUMMARY_FILE:-}" ] || warn "there is no summary to post"
[ -n "$dry" ] || [ -n "${GH_TOKEN:-}" ] || warn "there is no GitHub token; no review was posted"
command -v jq >/dev/null 2>&1 || warn "jq is not installed; no review was posted"
[ -n "$dry" ] || command -v curl >/dev/null 2>&1 || warn "curl is not installed; no review was posted"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# call METHOD URL [JSON_FILE]: the response body on stdout. The token reaches curl through its
# config on stdin, never on a command line.
call() {
  method="$1"
  url="$2"
  body="${3:-}"
  if [ -n "$dry" ]; then
    printf '>> %s %s\n' "$method" "$url" >&2
    if [ -n "$body" ]; then sed 's/^/>>   /' "$body" >&2; printf '\n' >&2; fi
    case "$method $url" in
      "GET "*/reviews\?*)
        if [ -n "${CT_DRY_RUN_REVIEWS:-}" ]; then cat "$CT_DRY_RUN_REVIEWS"; else printf '[]'; fi
        ;;
      "POST "*/reviews) printf '{"id":0}' ;;
      *) printf '{}' ;;
    esac
    return 0
  fi
  if [ -n "$body" ]; then
    printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" | curl --fail --silent --show-error \
      --proto '=https,http' --max-time 60 -K - -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' -H 'Content-Type: application/json' \
      --request "$method" --data-binary "@$body" "$url"
  else
    printf 'header = "Authorization: Bearer %s"\n' "$GH_TOKEN" | curl --fail --silent --show-error \
      --proto '=https,http' --max-time 60 -K - -H 'Accept: application/vnd.github+json' \
      -H 'X-GitHub-Api-Version: 2022-11-28' --request "$method" "$url"
  fi
}

reviews_url="$api/repos/$GITHUB_REPOSITORY/pulls/$PR_NUMBER/reviews"

# The review body: the report (it starts with the marker), then where it came from.
{
  if ! head -n 1 "$SUMMARY_FILE" | grep -qF "$marker"; then printf '%s\n' "$marker"; fi
  cat "$SUMMARY_FILE"
  printf '\n---\n'
  printf 'CircuitTwin report'
  if [ -n "${COMMIT_SHA:-}" ]; then printf ' for `%.7s`' "$COMMIT_SHA"; fi
  if [ -n "${GITHUB_SERVER_URL:-}" ] && [ -n "${GITHUB_RUN_ID:-}" ]; then
    printf ' ([workflow run](%s/%s/actions/runs/%s))' "$GITHUB_SERVER_URL" "$GITHUB_REPOSITORY" "$GITHUB_RUN_ID"
  fi
  printf '. This review only comments; it never approves or blocks the pull request.\n'
} >"$tmp/body.md"

# Event is COMMENT, always. A review body holds at most 65536 characters.
jq -n --rawfile body "$tmp/body.md" --arg sha "${COMMIT_SHA:-}" '
  {event: "COMMENT",
   body: (if ($body | length) > 60000
          then $body[:60000] + "\n\n(The report was cut here; the full summary is in the workflow run.)"
          else $body end)}
  + (if $sha != "" then {commit_id: $sha} else {} end)' >"$tmp/review.json"

# The reviews an earlier run posted: bot-authored, body holds the marker, not yet superseded.
page=1
: >"$tmp/reviews.jsonl"
while [ "$page" -le 10 ]; do
  chunk=$(call GET "$reviews_url?per_page=100&page=$page") \
    || warn "could not list the pull request reviews (does the job have pull-requests: write?)"
  printf '%s\n' "$chunk" >>"$tmp/reviews.jsonl"
  [ "$(printf '%s' "$chunk" | jq 'length')" -ge 100 ] || break
  page=$((page + 1))
done
old=$(jq -s -r --arg m "$marker" '
  add // [] | .[] | select(.user.type == "Bot" and ((.body // "") | contains($m)))
  | "\(.id)\t\(.node_id // "")"' "$tmp/reviews.jsonl")

resp=$(call POST "$reviews_url" "$tmp/review.json") \
  || warn "could not post the review (does the job have pull-requests: write? Pull requests from forks cannot)"
new=$(printf '%s' "$resp" | jq -r '.id // empty')
printf 'circuittwin: posted the review%s\n' "${new:+ $new}"

if [ -n "$old" ]; then
  printf '%s\n\nSuperseded by a newer CircuitTwin report on this pull request.\n' "$superseded" \
    | jq -R -s '{body: .}' >"$tmp/superseded.json"
  printf '%s\n' "$old" | while IFS="$tab" read -r id node; do
    [ "$id" != "$new" ] || continue
    if call PUT "$reviews_url/$id" "$tmp/superseded.json" >/dev/null; then
      printf 'circuittwin: superseded review %s\n' "$id"
    elif [ -n "$node" ]; then
      jq -n --arg id "$node" '{query: "mutation($id: ID!) { minimizeComment(input: {subjectId: $id, classifier: OUTDATED}) { minimizedComment { isMinimized } } }", variables: {id: $id}}' >"$tmp/minimize.json"
      # GraphQL answers 200 with an errors array when the mutation is refused.
      if gql=$(call POST "$graphql" "$tmp/minimize.json") && ! printf '%s' "$gql" | jq -e '.errors' >/dev/null 2>&1; then
        printf 'circuittwin: minimized the earlier review %s as outdated\n' "$id"
      else
        printf '::warning::CircuitTwin: could not supersede the earlier review %s\n' "$id"
      fi
    else
      printf '::warning::CircuitTwin: could not supersede the earlier review %s\n' "$id"
    fi
  done
fi
