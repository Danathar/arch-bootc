#!/usr/bin/env bash
set -euo pipefail

# Report the *thread-aware* review state of a pull request, plus its checks at
# the current head SHA.
#
# AGENTS.md and docs/review-rubric.md both require this and neither `gh pr view
# --comments` nor `gh api .../pulls/N/comments` provides it: both return a flat
# list of comments, from which you cannot tell whether the thread a comment
# belongs to is still unresolved, or has been marked outdated by a later push.
# Acting on a flat list means re-fixing settled feedback and missing live
# feedback, so this asks GitHub's GraphQL API for the thread objects instead.
#
# It also reads the checks at the head SHA the same query returned, because
# "checks passed" is only meaningful next to the commit it was said about --
# a rollup read from an earlier push is a statement about a commit nobody is
# looking at any more.
#
# Read-only. It issues one GraphQL query and writes nothing.
#
# Exit status is the point when this is used as a gate:
#   0  no unresolved threads and no failing checks
#   1  something is outstanding (unresolved threads, or failing checks)
#   2  usage or API error
#
# "Failing" is any check state other than passed (SUCCESS, NEUTRAL, SKIPPED)
# or still running, so a state this script does not know fails the gate. A
# workflow that could not start counts as a check too, read from its check
# suite because it never produced a check run.
#
# Note the exit code says nothing about whether a *review* happened, and a
# resolved thread is not evidence that the underlying issue was fixed -- only
# that someone marked it resolved.

usage() {
  cat <<'USAGE'
Usage: pr-review-state.sh [--json] [--repo OWNER/REPO] [PR_NUMBER]

Report unresolved review threads and check results for a pull request.

  --json            Emit the raw JSON instead of the human-readable report.
  --repo OWNER/REPO Target repository. Defaults to gh's current repository.
  PR_NUMBER         Defaults to the pull request for the current branch.

Exit status: 0 nothing outstanding, 1 something outstanding, 2 usage/API error.
USAGE
}

emit_json=0
repo=""
pr_number=""

while (($# > 0)); do
  case "$1" in
    --json)
      emit_json=1
      shift
      ;;
    --repo)
      if (($# < 2)); then
        echo "error: --repo needs a value" >&2
        exit 2
      fi
      repo="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*)
      printf 'error: unknown option %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [[ -n "${pr_number}" ]]; then
        echo "error: more than one pull request number given" >&2
        exit 2
      fi
      pr_number="$1"
      shift
      ;;
  esac
done

if ! command -v gh >/dev/null 2>&1; then
  echo "error: gh is not on PATH; see https://cli.github.com" >&2
  exit 2
fi

repo_args=()
[[ -n "${repo}" ]] && repo_args=(--repo "${repo}")

if [[ -z "${pr_number}" ]]; then
  # No number given: fall back to the pull request for the current branch.
  if ! pr_number="$(gh pr view "${repo_args[@]}" --json number --jq '.number' 2>/dev/null)"; then
    echo "error: no pull request number given and none found for the current branch" >&2
    exit 2
  fi
fi

if [[ ! "${pr_number}" =~ ^[0-9]+$ ]]; then
  printf 'error: pull request number must be numeric, got %s\n' "${pr_number}" >&2
  exit 2
fi

# One query for everything, so the threads and the checks are read at the same
# head SHA rather than from two calls that could straddle a push.
read -r -d '' query <<'GRAPHQL' || true
query($owner: String!, $repo: String!, $number: Int!, $cursor: String) {
  repository(owner: $owner, name: $repo) {
    pullRequest(number: $number) {
      number
      title
      isDraft
      headRefOid
      reviewThreads(first: 100, after: $cursor) {
        pageInfo { hasNextPage endCursor }
        nodes {
          isResolved
          isOutdated
          path
          line
          # An outdated thread reports a null `line`, because the line it was
          # anchored to no longer exists at head. originalLine is where it was
          # written, which is the only location worth printing for it.
          originalLine
          comments(first: 1) {
            nodes {
              author { login }
              body
              url
            }
          }
        }
      }
      commits(last: 1) {
        nodes {
          commit {
            statusCheckRollup {
              state
              contexts(first: 100) {
                nodes {
                  __typename
                  ... on CheckRun { name conclusion status detailsUrl }
                  ... on StatusContext { context state targetUrl }
                }
              }
            }
            # A workflow that fails before it creates a job (invalid YAML, a
            # bad `uses:`) leaves a completed check suite with no check runs,
            # so nothing reaches the rollup's contexts above. Its conclusion,
            # STARTUP_FAILURE, exists only on the suite.
            checkSuites(first: 100) {
              nodes {
                status
                conclusion
                workflowRun { url workflow { name } }
                checkRuns(first: 1) { totalCount }
              }
            }
          }
        }
      }
    }
  }
}
GRAPHQL

if [[ -n "${repo}" ]]; then
  owner="${repo%%/*}"
  name="${repo#*/}"
else
  if ! owner_and_name="$(gh repo view --json owner,name --jq '.owner.login + "/" + .name' 2>/dev/null)"; then
    echo "error: could not determine the repository; pass --repo OWNER/REPO" >&2
    exit 2
  fi
  owner="${owner_and_name%%/*}"
  name="${owner_and_name#*/}"
fi

fetch_page() {
  gh api graphql \
    -F owner="${owner}" -F repo="${name}" -F number="${pr_number}" \
    -F cursor="${1:-}" -f query="${query}" 2>&1
}

if ! response="$(fetch_page)"; then
  printf 'error: GraphQL query failed: %s\n' "${response}" >&2
  exit 2
fi

# Walk the remaining pages of review threads. A pull request with more than
# 100 threads is unusual, but reporting "nothing outstanding" because the one
# unresolved thread landed on page two would defeat the entire point of this
# script -- an exit code of 0 has to mean it looked at all of them.
#
# Only the threads are paginated. The pull request metadata and the check
# rollup come from the first page, which is what makes them a consistent
# snapshot rather than two reads that could straddle a push.
threads="$(printf '%s' "${response}" | jq -c '.data.repository.pullRequest.reviewThreads.nodes')"
cursor="$(printf '%s' "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty')"
has_next="$(printf '%s' "${response}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false')"

# Bounded, and the bound is not decoration. The loop advances only on the
# cursor the server hands back; a server that repeats a cursor, or an
# intermediary that replays a cached page, would otherwise spin forever
# against a script whose whole job is to be run unattended in CI. Ten pages
# is a thousand review threads.
pages=0
while [[ "${has_next}" == "true" && -n "${cursor}" ]]; do
  pages=$((pages + 1))
  if ((pages > 10)); then
    echo "error: review threads did not finish paginating after 10 pages" >&2
    exit 2
  fi
  previous_cursor="${cursor}"
  if ! page="$(fetch_page "${cursor}")"; then
    printf 'error: GraphQL query failed while paginating review threads: %s\n' "${page}" >&2
    exit 2
  fi
  threads="$(jq -c -n --argjson a "${threads}" \
    --argjson b "$(printf '%s' "${page}" | jq -c '.data.repository.pullRequest.reviewThreads.nodes')" \
    '$a + $b')"
  cursor="$(printf '%s' "${page}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.endCursor // empty')"
  has_next="$(printf '%s' "${page}" | jq -r '.data.repository.pullRequest.reviewThreads.pageInfo.hasNextPage // false')"
  if [[ "${cursor}" == "${previous_cursor}" ]]; then
    echo "error: review thread pagination did not advance past cursor ${cursor}" >&2
    exit 2
  fi
done

# Flatten into the shape the report and --json both consume, so there is one
# definition of "unresolved" rather than two that can disagree.
if ! summary="$(printf '%s' "${response}" | jq --argjson threads "${threads}" '
  .data.repository.pullRequest as $pr
  | ($pr.commits.nodes[0].commit.statusCheckRollup) as $rollup
  | {
      number: $pr.number,
      title: $pr.title,
      isDraft: $pr.isDraft,
      headRefOid: $pr.headRefOid,
      rollupState: ($rollup.state // "NONE"),
      threads: [
        $threads[]
        | {
            resolved: .isResolved,
            outdated: .isOutdated,
            path: .path,
            line: (.line // .originalLine),
            author: (.comments.nodes[0].author.login // "unknown"),
            url: (.comments.nodes[0].url // ""),
            excerpt: ((.comments.nodes[0].body // "") | gsub("\\s+"; " ") | .[0:160])
          }
      ],
      checks: ([
        ($rollup.contexts.nodes // [])[]
        | if .__typename == "CheckRun"
          then {name: .name, state: (.conclusion // .status), url: .detailsUrl}
          else {name: .context, state: .state, url: .targetUrl}
          end
      ]
      # Only Actions suites, and only finished ones with no runs: a suite with
      # runs already reported each of them above, and other apps leave empty
      # suites queued on every push without ever meaning to run.
      + [
        ($pr.commits.nodes[0].commit.checkSuites.nodes // []) as $suites
        # A run cancelled while it waited in its concurrency group never had a
        # job. When the same workflow did run at this head, that run is the
        # answer and the cancelled one says nothing.
        | ([$suites[] | select(.workflowRun != null and .checkRuns.totalCount > 0) | .workflowRun.workflow.name] | unique) as $ran
        | $suites[]
        | select(.workflowRun != null and .status == "COMPLETED" and .checkRuns.totalCount == 0)
        | select((.conclusion == "CANCELLED" and (.workflowRun.workflow.name | IN($ran[]))) | not)
        | {name: (.workflowRun.workflow.name // "workflow"), state: (.conclusion // "UNKNOWN"), url: .workflowRun.url}
      ])
    }
  | .unresolved = [.threads[] | select(.resolved | not)]
  # Fail closed: name the states that mean "passed" and "still running", and
  # count every other state as failing. Listing the failing states instead let
  # STARTUP_FAILURE (a workflow that could not start) and STALE (a run GitHub
  # gave up on) through as passes (#500), and would do the same for any state
  # GitHub adds later. REQUESTED is the CheckRun status that comes before
  # QUEUED; EXPECTED is a required commit status nobody has posted yet.
  | ["SUCCESS", "NEUTRAL", "SKIPPED"] as $passed
  | ["REQUESTED", "QUEUED", "IN_PROGRESS", "WAITING", "PENDING", "EXPECTED"] as $running
  | .pending = [.checks[] | select(.state | IN($running[]))]
  | .failing = [.checks[] | select(.state | IN($passed[], $running[]) | not)]
' 2>&1)"; then
  printf 'error: could not parse the GraphQL response: %s\n' "${summary}" >&2
  exit 2
fi

# The check rollup is capped at 100 contexts and is not paginated: unlike a
# review thread, a check that does not fit cannot be "unresolved feedback
# someone is waiting on", and the count here is a property of the workflows in
# this repository rather than of what reviewers did. Say so if it is ever hit
# rather than quietly reporting a truncated list.
if [[ "$(printf '%s' "${summary}" | jq '.checks | length')" == "100" ]]; then
  echo "warning: 100 check contexts returned; the list may be truncated" >&2
fi

if ((emit_json)); then
  printf '%s\n' "${summary}"
else
  printf '%s' "${summary}" | jq -r '
    "PR #\(.number): \(.title)" ,
    "head:   \(.headRefOid)" ,
    "" ,
    "Review threads: \(.threads | length) total, \(.unresolved | length) unresolved" ,
    ( if (.unresolved | length) == 0 then "  (none outstanding)"
      else (.unresolved[] |
        "  - \(.path // "(no file)"):\(.line // "?")  by \(.author)\(if .outdated then "  [outdated]" else "" end)\n" +
        "      \(.excerpt)\n" +
        "      \(.url)")
      end ) ,
    "" ,
    "Checks at \(.headRefOid[0:12]): \(.rollupState)" ,
    ( if (.checks | length) == 0 then "  (no checks ran -- that is a skip, not a pass)"
      else (.checks[] | "  \(.state | .[0:14] | . + (" " * (14 - length)))  \(.name)")
      end ) ,
    "" ,
    "Outstanding: \(.unresolved | length) unresolved thread(s), \(.failing | length) failing check(s), \(.pending | length) still running"
  '
fi

unresolved_count="$(printf '%s' "${summary}" | jq '.unresolved | length')"
failing_count="$(printf '%s' "${summary}" | jq '.failing | length')"

if ((unresolved_count > 0 || failing_count > 0)); then
  exit 1
fi
exit 0
