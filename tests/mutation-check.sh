#!/usr/bin/env bash
set -uo pipefail

# Mutation check for the lines a change touches in the shipped scripts.
#
# The coverage gate (tests/check-coverage.sh) proves a line *ran* under the
# suite. It cannot tell whether any test would notice that line being wrong:
# a branch can run in every test and still have no assertion that depends on
# it. This script asks that second question, for changed lines only.
#
# For each line that differs from the base revision in a file
# .coverage-thresholds.json gates (or UNTRACED_TARGETS lists), it writes one small edit at a time into a
# copy of the checkout -- a comparison flipped, `&&` swapped for `||`, an exit
# status changed, the line replaced by `:` -- and runs the test files that name
# that script. A test file failing (or timing out) means the edit was caught.
# An edit no test catches is a survivor, and the run fails unless that exact
# edit is listed in tests/mutation-survivors.txt with the reason it changes
# nothing a test could observe.
#
# Edits that `bash -n` rejects are dropped before anything runs: they say
# nothing about the tests.
#
# Which test files run for which script is the TESTS_FOR table below, not a
# search: tests/test-gate-git-diff.sh quotes most script paths in its corpus and
# takes minutes, and running it for every edit would spend the budget on a file
# that tests the hook, not the script. A changed script with no row stops the
# run, so a new script cannot be skipped silently.
#
# Before any edit, the script's own test files run once on the unedited copy.
# If they fail there, every edit would look caught, so the run stops instead.
#
# .claude/hooks/gate-git-diff.sh runs tests/test-gate-rows.sh, the rows that
# need only a command and a verdict, not tests/test-gate-git-diff.sh: one run
# of that file takes minutes, so a hook change would spend the whole budget
# below on it. It used to be left out on the grounds that its tests
# mutation-test each rule, but rules added without a mutation row went
# unchecked (#722).
#
# Each test file runs with MUTATION_CHECK=1 in its environment. A test file
# may stop at its first failure then, since one is enough to catch the edit.
#
# UNTRACED_TARGETS adds files the coverage floors cannot gate. A sourced
# fragment has no floor because its tests load a copy of it from a temporary
# directory, so the trace never names the file in the checkout. Its tests
# still read that copy from this script's copy of the checkout, so an edit
# here reaches them and the question above can still be asked.
#
# Usage: tests/mutation-check.sh [BASE_REF]   (default: origin/main)
#   MUTATION_TIMEOUT  seconds one test file may run before the edit counts as
#                     caught (default 300)
#   MUTATION_BUDGET   seconds for the whole run; edits left when it runs out
#                     are reported and the run fails (default 2400)
#
# Exit status: 0 every edit was caught or is listed, 1 an unlisted survivor,
# 2 the check could not run or ran out of budget.

# Files no edit is made to. None today; an entry needs a line in docs/ci-cd.md
# saying it is left out, which tests/check-invariants.sh holds to this list.
EXCLUDED_TARGETS=()
UNTRACED_TARGETS=("system_files/etc/profile.d/homebrew.sh")

# Script -> the test files (space separated, relative to the root) that run it.
declare -A TESTS_FOR=(
  [".claude/hooks/gate-git-diff.sh"]="tests/test-gate-rows.sh"
  ["scripts/boot-test.sh"]="tests/test-boot-test.sh"
  ["scripts/pr-review-state.sh"]="tests/test-pr-review-state.sh"
  ["scripts/prune-package-versions.sh"]="tests/test-prune-package-versions.sh"
  ["scripts/quickstart.sh"]="tests/e2e/test-quickstart-dry-run.sh tests/test-quickstart-baremetal.sh"
  ["scripts/upgrade-test.sh"]="tests/test-upgrade-test.sh"
  ["system_files/usr/bin/ostree-pkg-diff"]="tests/test-ostree-pkg-diff.sh tests/test-ostree-pkg-diff-db.sh"
  ["system_files/etc/profile.d/homebrew.sh"]="tests/test-homebrew-profile.sh tests/test-homebrew-shell-integration.sh"
  ["system_files/usr/libexec/arch-bootc-prune-esp"]="tests/test-prune-esp.sh"
)

# from<TAB>to: the first occurrence of `from` on the line becomes `to`. Each
# pair is one edit; a line with several operators gets one edit per pair.
OPERATORS=(
  $' == \t != '
  $' != \t == '
  $' -eq \t -ne '
  $' -ne \t -eq '
  $' -lt \t -ge '
  $' -ge \t -lt '
  $' -gt \t -le '
  $' -le \t -gt '
  $' && \t || '
  $' || \t && '
  $'[[ -z \t[[ -n '
  $'[[ -n \t[[ -z '
  $'[[ ! \t[[ '
  $'if ! \tif '
  $'exit 0\texit 1'
  $'exit 1\texit 0'
  $'return 0\treturn 1'
  $'return 1\treturn 0'
)

die() {
  printf 'mutation-check: %s\n' "$*" >&2
  exit 2
}

BASE_REF="${1:-origin/main}"
TIMEOUT="${MUTATION_TIMEOUT:-300}"
BUDGET="${MUTATION_BUDGET:-2400}"
[[ "${TIMEOUT}" =~ ^[1-9][0-9]*$ ]] || die "MUTATION_TIMEOUT must be a positive integer, got '${TIMEOUT}'"
[[ "${BUDGET}" =~ ^[1-9][0-9]*$ ]] || die "MUTATION_BUDGET must be a positive integer, got '${BUDGET}'"

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || die "not inside a git checkout"
cd -- "${REPO_ROOT}" || die "cannot enter ${REPO_ROOT}"
THRESHOLDS="${REPO_ROOT}/.coverage-thresholds.json"
LEDGER="${REPO_ROOT}/tests/mutation-survivors.txt"
[[ -f "${THRESHOLDS}" ]] || die "${THRESHOLDS} is missing"
git rev-parse --verify --quiet "${BASE_REF}^{commit}" >/dev/null || die "base revision '${BASE_REF}' does not exist"
mapfile -t targets < <(jq -r 'keys[]' "${THRESHOLDS}") || die "cannot read ${THRESHOLDS}"
(( ${#targets[@]} > 0 )) || die "${THRESHOLDS} names no files"
targets+=("${UNTRACED_TARGETS[@]}")

# Ledger entries: file<TAB>from<TAB>original line, trimmed. Keyed by text rather
# than line number so an unrelated edit above a listed line does not unlist it.
declare -A accepted=()
if [[ -f "${LEDGER}" ]]; then
  while IFS= read -r entry; do
    [[ -z "${entry}" || "${entry}" == \#* ]] && continue
    [[ "${entry}" == *$'\t'*$'\t'* ]] || die "ledger line is not file<TAB>operator<TAB>line: ${entry}"
    accepted["${entry}"]=1
  done <"${LEDGER}"
fi

WORK_DIR="$(mktemp -d)" || die "mktemp failed"
trap 'rm -rf -- "${WORK_DIR}"' EXIT
COPY="${WORK_DIR}/copy"
cp -a -- "${REPO_ROOT}" "${COPY}" || die "cannot copy the checkout"

trim() {
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

# changed_lines <file>: line numbers in the working tree that differ from the base.
changed_lines() {
  git diff --no-color --unified=0 "${BASE_REF}" -- "$1" |
    sed -nE 's/^@@ -[0-9,]+ \+([0-9]+)(,([0-9]+))? @@.*/\1 \3/p' |
    while read -r start count; do
      count="${count:-1}"
      for ((n = start; n < start + count; n++)); do
        printf '%s\n' "${n}"
      done
    done
}

# Lines whose removal only breaks the syntax, or that do nothing to remove.
STRUCTURE_ONLY_RE='^(fi|then|else|do|done|esac|;;|[{}()]|EOF)$'
OPENS_BLOCK_RE='^(if|elif|while|until|for|case|select)[[:space:]]'
CONTINUES_RE='([[:space:]]in|[\\{(|]|&&)$'
not_deletable() {
  local text="$1"
  [[ -z "${text}" || "${text}" == \#* ]] && return 0
  [[ "${text}" =~ ${STRUCTURE_ONLY_RE} ]] && return 0
  [[ "${text}" =~ ${OPENS_BLOCK_RE} ]] && return 0
  [[ "${text}" =~ ${CONTINUES_RE} ]] && return 0
  return 1
}

# run_tests <target>: 0 when every test file naming the target passes.
run_tests() {
  local test_file
  for test_file in "${target_tests[@]}"; do
    (cd -- "${COPY}" && MUTATION_CHECK=1 timeout "${TIMEOUT}" "${BASH}" "${test_file}") >/dev/null 2>&1 || return 1
  done
  return 0
}

started=${SECONDS}
caught=0
listed=0
survived=0
skipped_budget=0
invalid=0
survivor_report=""

for target in "${targets[@]}"; do
  for excluded in "${EXCLUDED_TARGETS[@]+"${EXCLUDED_TARGETS[@]}"}"; do
    [[ "${target}" == "${excluded}" ]] && continue 2
  done
  [[ -f "${target}" ]] || die "${target} is a target and does not exist"
  mapfile -t lines < <(changed_lines "${target}")
  (( ${#lines[@]} > 0 )) || continue

  [[ -n "${TESTS_FOR[${target}]+set}" ]] || die "${target} changed, but TESTS_FOR in $0 has no row for it"
  read -r -a target_tests <<<"${TESTS_FOR[${target}]}"
  for test_file in "${target_tests[@]}"; do
    [[ -f "${test_file}" ]] || die "TESTS_FOR names ${test_file} for ${target}, and it does not exist"
  done
  run_tests || die "the tests for ${target} fail before any edit (${target_tests[*]}); fix them or the host first"

  mapfile -t original <"${target}"
  for line_number in "${lines[@]}"; do
    text="${original[line_number - 1]-}"
    trimmed="$(trim "${text}")"
    [[ -z "${trimmed}" || "${trimmed}" == \#* ]] && continue

    edits=()
    for operator in "${OPERATORS[@]}"; do
      from="${operator%%$'\t'*}"
      to="${operator#*$'\t'}"
      [[ "${text}" == *"${from}"* ]] && edits+=("$(trim "${from}")"$'\t'"${text/"${from}"/"${to}"}")
    done
    if ! not_deletable "${trimmed}"; then
      edits+=($'delete\t'"${text%%[![:space:]]*}:")
    fi

    for edit in "${edits[@]}"; do
      operator_name="${edit%%$'\t'*}"
      mutated="${edit#*$'\t'}"
      key="${target}"$'\t'"${operator_name}"$'\t'"${trimmed}"
      if (( SECONDS - started >= BUDGET )); then
        skipped_budget=$((skipped_budget + 1))
        continue
      fi
      mutant=("${original[@]}")
      mutant[line_number - 1]="${mutated}"
      printf '%s\n' "${mutant[@]}" >"${COPY}/${target}"
      if ! "${BASH}" -n "${COPY}/${target}" 2>/dev/null; then
        invalid=$((invalid + 1))
      elif ! run_tests; then
        caught=$((caught + 1))
      elif [[ -n "${accepted[${key}]+set}" ]]; then
        listed=$((listed + 1))
      else
        survived=$((survived + 1))
        survivor_report+="SURVIVED ${target}:${line_number} [${operator_name}] $(trim "${mutated}")"$'\n'
        survivor_report+="  ledger line if it is equivalent: ${key//$'\t'/<TAB>}"$'\n'
      fi
      cp -p -- "${target}" "${COPY}/${target}" || die "cannot restore ${target} in the copy"
    done
  done
done

printf 'mutation-check: %d caught, %d listed as equivalent, %d survived, %d not valid bash, %d not run (budget %ss)\n' \
  "${caught}" "${listed}" "${survived}" "${invalid}" "${skipped_budget}" "${BUDGET}"
if (( survived > 0 )); then
  printf '%s' "${survivor_report}"
  echo "Add a test that fails on each survivor, or list it in tests/mutation-survivors.txt with the reason no test can tell." >&2
  exit 1
fi
if (( skipped_budget > 0 )); then
  echo "mutation-check: ran out of budget with ${skipped_budget} edits unchecked; raise MUTATION_BUDGET or split the change." >&2
  exit 2
fi
exit 0
