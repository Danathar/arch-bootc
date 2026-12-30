#!/usr/bin/env bash
# shellcheck disable=SC2016  # fixture script text and sed edits are written unexpanded on purpose
set -uo pipefail

# Exercise tests/mutation-check.sh against a throwaway git repository.
#
# The fixture has the layout the check reads -- .coverage-thresholds.json, a
# script named in its TESTS_FOR table, and that script's test file -- but the
# script is a few lines long and its test runs in milliseconds, so each case
# here is a real run of the check, edits and all. What is worth testing is the
# verdict: an edit a test notices passes, one nothing notices fails until the
# ledger lists it, and anything that would make every edit look caught (a red
# baseline, a missing row, a bad base) stops the run instead of passing it.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CHECK="${SCRIPT_DIR}/mutation-check.sh"

failures=0
tests_run=0

WORK_DIR="$(mktemp -d)"
cleanup() {
  [[ -n "${WORK_DIR:-}" && -d "${WORK_DIR}" ]] && rm -rf -- "${WORK_DIR}"
}
trap cleanup EXIT

pass() { printf 'ok - %s\n' "$*"; }
fail() {
  printf 'not ok - %s\n' "$*" >&2
  failures=$((failures + 1))
}
check() {
  local description="$1" result="$2"
  shift 2
  tests_run=$((tests_run + 1))
  if [[ "${result}" == "0" ]]; then
    pass "${description}"
  else
    fail "${description}${*:+: $*}"
  fi
}
assert_status() {
  local description="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    check "${description}" 0
  else
    check "${description}" 1 "expected exit ${expected}, got ${actual}"
  fi
}
assert_contains() {
  local description="$1" haystack="$2" needle="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    check "${description}" 0
  else
    check "${description}" 1 "output did not contain '${needle}'"
  fi
}

# new_fixture <dir>: a committed repository whose boot-test.sh test catches
# every edit of the base script. Cases then change the script on top of it.
new_fixture() {
  local dir="$1"
  mkdir -p "${dir}/scripts" "${dir}/tests" "${dir}/.claude/hooks" "${dir}/system_files/etc/profile.d"
  cp -- "${CHECK}" "${dir}/tests/mutation-check.sh"
  printf '{"scripts/boot-test.sh": 1, ".claude/hooks/gate-git-diff.sh": 1}\n' >"${dir}/.coverage-thresholds.json"
  printf '#!/usr/bin/env bash\necho hook\n' >"${dir}/.claude/hooks/gate-git-diff.sh"
  # In UNTRACED_TARGETS, so it is a target with no line in the floors above.
  printf 'greeting=hello\n' >"${dir}/system_files/etc/profile.d/homebrew.sh"
  cat >"${dir}/scripts/boot-test.sh" <<'SCRIPT'
#!/usr/bin/env bash
answer=no
if [[ "${1:-}" == yes ]]; then
  answer=yes
fi
echo "${answer}"
SCRIPT
  cat >"${dir}/tests/test-boot-test.sh" <<'TEST'
#!/usr/bin/env bash
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$(bash "${root}/scripts/boot-test.sh" yes)" == yes ]] || exit 1
[[ "$(bash "${root}/scripts/boot-test.sh" no)" == no ]] || exit 1
TEST
  git -C "${dir}" init -q -b main
  commit_fixture "${dir}"
}

commit_fixture() {
  git -C "$1" -c user.name=fixture -c user.email=fixture@example.invalid add -A
  git -C "$1" -c user.name=fixture -c user.email=fixture@example.invalid commit -q -m base
}

# run_check <dir> [VAR=value...]: run the fixture's copy against main, output on stdout.
run_check() {
  local dir="$1"
  shift
  (cd -- "${dir}" && env "$@" "${BASH}" tests/mutation-check.sh main 2>&1)
}

# --- An unchanged script gives nothing to edit -------------------------------
new_fixture "${WORK_DIR}/same"
output="$(run_check "${WORK_DIR}/same")"
assert_status "nothing changed: exit 0" 0 "$?"
assert_contains "nothing changed: no edits counted" "${output}" "0 caught, 0 listed as equivalent, 0 survived"

# --- A changed line the test notices ------------------------------------------
new_fixture "${WORK_DIR}/caught"
sed -i 's/== yes ]]/== yes ]] || [[ "${1:-}" == y ]]/' "${WORK_DIR}/caught/scripts/boot-test.sh"
cat >>"${WORK_DIR}/caught/tests/test-boot-test.sh" <<'TEST'
[[ "$(bash "${root}/scripts/boot-test.sh" y)" == yes ]] || exit 1
TEST
output="$(run_check "${WORK_DIR}/caught")"
assert_status "every edit of the changed line caught: exit 0" 0 "$?"
assert_contains "the first == flipped and the || swapped are both caught" "${output}" "2 caught, 0 listed as equivalent, 0 survived"

# --- Lines that give no edit to run -----------------------------------------
new_fixture "${WORK_DIR}/comment"
printf '# answer == yes only when asked, exit 0 either way\n' >>"${WORK_DIR}/comment/scripts/boot-test.sh"
output="$(run_check "${WORK_DIR}/comment")"
assert_status "a changed comment: exit 0" 0 "$?"
assert_contains "a comment is not edited, though it holds operators" "${output}" "0 caught, 0 listed as equivalent, 0 survived, 0 not valid bash"

new_fixture "${WORK_DIR}/invalid"
cat >"${WORK_DIR}/invalid/scripts/boot-test.sh" <<'SCRIPT'
#!/usr/bin/env bash
{
  echo "${1:-no}"
} | cat
SCRIPT
commit_fixture "${WORK_DIR}/invalid"
sed -i 's/^} | cat$/} | cat -/' "${WORK_DIR}/invalid/scripts/boot-test.sh"
output="$(run_check "${WORK_DIR}/invalid")"
assert_status "an edit bash cannot parse is not a verdict: exit 0" 0 "$?"
assert_contains "deleting a group's closing line is counted as not valid bash, not as caught" "${output}" "0 caught, 0 listed as equivalent, 0 survived, 1 not valid bash"

# --- Each edit is undone before the next script's tests run ------------------
new_fixture "${WORK_DIR}/two"
printf '{"scripts/boot-test.sh": 1, "scripts/pr-review-state.sh": 1}\n' >"${WORK_DIR}/two/.coverage-thresholds.json"
printf '#!/usr/bin/env bash\necho state\n' >"${WORK_DIR}/two/scripts/pr-review-state.sh"
cat >"${WORK_DIR}/two/tests/test-pr-review-state.sh" <<'TEST'
#!/usr/bin/env bash
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
[[ "$(bash "${root}/scripts/pr-review-state.sh")" == state ]] || exit 1
[[ "$(bash "${root}/scripts/boot-test.sh" yes)" == yes ]] || exit 1
TEST
commit_fixture "${WORK_DIR}/two"
sed -i 's/^  answer=yes$/  answer="yes"/' "${WORK_DIR}/two/scripts/boot-test.sh"
sed -i 's/^echo state$/echo "state"/' "${WORK_DIR}/two/scripts/pr-review-state.sh"
output="$(run_check "${WORK_DIR}/two")"
assert_status "the second script's tests run against the first script as it was" 0 "$?"
assert_contains "one edit per changed line, both caught" "${output}" "2 caught, 0 listed as equivalent, 0 survived"

# --- A changed line nothing checks --------------------------------------------
new_fixture "${WORK_DIR}/survives"
sed -i 's/^echo "${answer}"$/echo "${answer}"\necho "checked ${answer}" >\&2/' "${WORK_DIR}/survives/scripts/boot-test.sh"
output="$(run_check "${WORK_DIR}/survives")"
assert_status "an edit no test notices fails the run" 1 "$?"
assert_contains "the survivor is named with its line and the edit" "${output}" "SURVIVED scripts/boot-test.sh:7 [delete] :"
assert_contains "the ledger line to add is printed" "${output}" 'scripts/boot-test.sh<TAB>delete<TAB>echo "checked ${answer}" >&2'

printf '# stderr is for people\nscripts/boot-test.sh\tdelete\techo "checked ${answer}" >&2\n' \
  >"${WORK_DIR}/survives/tests/mutation-survivors.txt"
output="$(run_check "${WORK_DIR}/survives")"
assert_status "the same survivor listed in the ledger passes" 0 "$?"
assert_contains "a listed survivor is counted as listed" "${output}" "0 caught, 1 listed as equivalent, 0 survived"

printf 'scripts/boot-test.sh delete echo\n' >"${WORK_DIR}/survives/tests/mutation-survivors.txt"
output="$(run_check "${WORK_DIR}/survives")"
assert_status "a ledger line without its two tabs stops the run" 2 "$?"
assert_contains "the malformed ledger line is quoted" "${output}" "ledger line is not file<TAB>operator<TAB>line"

# --- An edit that hangs the test counts as caught -----------------------------
new_fixture "${WORK_DIR}/hangs"
cat >"${WORK_DIR}/hangs/scripts/boot-test.sh" <<'SCRIPT'
#!/usr/bin/env bash
i=0
while [[ "${i}" -lt 3 ]]; do
  i=$((i + 1))
done
echo "${1:-no}"
SCRIPT
commit_fixture "${WORK_DIR}/hangs"
sed -i 's/i=$((i + 1))/i=$(( i + 1 ))/' "${WORK_DIR}/hangs/scripts/boot-test.sh"
hang_started=${SECONDS}
output="$(run_check "${WORK_DIR}/hangs" MUTATION_TIMEOUT=2)"
assert_status "a loop that never ends under an edit is caught by the time limit" 0 "$?"
assert_contains "deleting the loop's step is counted as caught" "${output}" "1 caught, 0 listed as equivalent, 0 survived"
check "the time limit is MUTATION_TIMEOUT's, not the default" \
  "$(( SECONDS - hang_started < 60 ? 0 : 1 ))" "took $(( SECONDS - hang_started ))s"

# --- Runs that cannot give a verdict ------------------------------------------
new_fixture "${WORK_DIR}/red"
printf 'exit 1\n' >>"${WORK_DIR}/red/tests/test-boot-test.sh"
printf 'echo extra\n' >>"${WORK_DIR}/red/scripts/boot-test.sh"
output="$(run_check "${WORK_DIR}/red")"
assert_status "a test that fails before any edit stops the run" 2 "$?"
assert_contains "the failing baseline is named" "${output}" "the tests for scripts/boot-test.sh fail before any edit"

new_fixture "${WORK_DIR}/norow"
printf '{"scripts/new-tool.sh": 1}\n' >"${WORK_DIR}/norow/.coverage-thresholds.json"
printf '#!/usr/bin/env bash\necho new\n' >"${WORK_DIR}/norow/scripts/new-tool.sh"
# In CI the new file is committed; here, telling git about it is enough.
git -C "${WORK_DIR}/norow" add --intent-to-add scripts/new-tool.sh
output="$(run_check "${WORK_DIR}/norow")"
assert_status "a changed script with no TESTS_FOR row stops the run" 2 "$?"
assert_contains "the missing row is named" "${output}" "scripts/new-tool.sh changed, but TESTS_FOR"

new_fixture "${WORK_DIR}/nobase"
output="$(cd -- "${WORK_DIR}/nobase" && "${BASH}" tests/mutation-check.sh no-such-ref 2>&1)"
assert_status "a base revision that does not exist stops the run" 2 "$?"
assert_contains "the missing base is named" "${output}" "base revision 'no-such-ref' does not exist"

new_fixture "${WORK_DIR}/budget"
printf 'sleep 2\n' >>"${WORK_DIR}/budget/tests/test-boot-test.sh"
sed -i 's/^echo "${answer}"$/echo "${answer}"\necho done >\&2/' "${WORK_DIR}/budget/scripts/boot-test.sh"
sed -i 's/== yes ]]/== yes ]] || [[ "${1:-}" == y ]]/' "${WORK_DIR}/budget/scripts/boot-test.sh"
output="$(run_check "${WORK_DIR}/budget" MUTATION_BUDGET=1)"
assert_status "edits left unchecked when the budget runs out fail the run" 2 "$?"
assert_contains "the unchecked edits are counted" "${output}" "ran out of budget"

# --- A file the floors cannot gate is still edited ---------------------------
# homebrew.sh is sourced, so it has no shebang and no coverage floor. Its tests
# load it from the copy of the checkout, so edits reach them all the same.
new_fixture "${WORK_DIR}/untraced"
cat >"${WORK_DIR}/untraced/tests/test-homebrew-profile.sh" <<'TEST'
#!/usr/bin/env bash
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
greeting=""
# shellcheck source=/dev/null
. "${root}/system_files/etc/profile.d/homebrew.sh"
[[ "${greeting}" == hello ]] || exit 1
TEST
printf '#!/usr/bin/env bash\nexit 0\n' >"${WORK_DIR}/untraced/tests/test-homebrew-shell-integration.sh"
commit_fixture "${WORK_DIR}/untraced"
printf 'greeting=hello\n[ -n "${greeting}" ] || greeting=bye\n' \
  >"${WORK_DIR}/untraced/system_files/etc/profile.d/homebrew.sh"
output="$(run_check "${WORK_DIR}/untraced")"
assert_status "a changed file listed only in UNTRACED_TARGETS: an edit nothing notices fails the run" 1 "$?"
assert_contains "the untraced file's line is edited and its tests run" "${output}" \
  "SURVIVED system_files/etc/profile.d/homebrew.sh:2 [delete] :"

# --- The hook is edited and its fast rows run ---------------------------------
# The fixture's row file passes only when MUTATION_CHECK reaches it, so a run
# that dropped the variable would stop at the unedited baseline (exit 2)
# instead of reporting the survivor.
new_fixture "${WORK_DIR}/hook"
printf '#!/usr/bin/env bash\n[[ -n "${MUTATION_CHECK:-}" ]] || exit 1\n' \
  >"${WORK_DIR}/hook/tests/test-gate-rows.sh"
commit_fixture "${WORK_DIR}/hook"
printf 'exit 0\n' >>"${WORK_DIR}/hook/.claude/hooks/gate-git-diff.sh"
output="$(run_check "${WORK_DIR}/hook")"
assert_status "a hook change nothing notices fails the run" 1 "$?"
assert_contains "the hook's changed line is edited and its rows run" "${output}" \
  "SURVIVED .claude/hooks/gate-git-diff.sh:3 [delete] :"

# --- The coverage gate counts the lines the trace names ------------------------
# tests/check-coverage.sh is the other half of what this file's check builds on,
# and nothing else runs it on input with a known answer. The fixture's
# run-tests.sh writes the trace itself: two lines of the script count, one of
# them twice and one from a subshell. A line of the same file in another folder
# whose path is as long, and an entry with no line number, do not. The folder
# name holds characters that mean something in a pattern.
COVERAGE_FIXTURE="${WORK_DIR}/cov+er[a]ge"
mkdir -p "${COVERAGE_FIXTURE}/tests" "${COVERAGE_FIXTURE}/scripts" \
  "${COVERAGE_FIXTURE}/system_files/usr/bin" "${COVERAGE_FIXTURE}/system_files/usr/libexec"
cp -- "${SCRIPT_DIR}/check-coverage.sh" "${COVERAGE_FIXTURE}/tests/check-coverage.sh"
printf '#!/usr/bin/env bash\necho one\necho two\necho three\n' >"${COVERAGE_FIXTURE}/scripts/sample.sh"
cat >"${COVERAGE_FIXTURE}/tests/run-tests.sh" <<'RUNNER'
#!/usr/bin/env bash
root="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
{
  printf '+%s/scripts/sample.sh:2:echo one\n' "${root}" "${root}"
  printf '+++%s/scripts/sample.sh:3:echo a:b:c\n' "${root}"
  printf '+%sX/scripts/sample.sh:4:echo three\n' "${root%?}"
  printf '+%s/scripts/sample.sh:none:echo three\n' "${root}"
} >>"${ARCH_BOOTC_COVERAGE_TRACE}"
RUNNER
printf '{\n  "scripts/sample.sh": 2\n}\n' >"${COVERAGE_FIXTURE}/.coverage-thresholds.json"
output="$(bash "${COVERAGE_FIXTURE}/tests/check-coverage.sh" 2>&1)"
assert_status "a script at its coverage floor passes the gate" 0 "$?"
assert_contains "only the script's own unique traced lines are counted" "${output}" "  2/  3 lines (66%)"
printf '{\n  "scripts/sample.sh": 3\n}\n' >"${COVERAGE_FIXTURE}/.coverage-thresholds.json"
output="$(bash "${COVERAGE_FIXTURE}/tests/check-coverage.sh" 2>&1)"
assert_status "a script one line below its coverage floor fails the gate" 1 "$?"
assert_contains "the failure names the count and the floor" "${output}" "minimum 3 traced lines"

# A counting pass that fails stops the gate, even after it has printed enough
# lines to meet the floor.
mkdir -p "${COVERAGE_FIXTURE}/stubs"
cat >"${COVERAGE_FIXTURE}/stubs/awk" <<'STUB'
#!/bin/sh
echo scripts/sample.sh:2
echo scripts/sample.sh:3
exit 2
STUB
chmod +x "${COVERAGE_FIXTURE}/stubs/awk"
printf '{\n  "scripts/sample.sh": 2\n}\n' >"${COVERAGE_FIXTURE}/.coverage-thresholds.json"
output="$(PATH="${COVERAGE_FIXTURE}/stubs:${PATH}" bash "${COVERAGE_FIXTURE}/tests/check-coverage.sh" 2>&1)"
assert_status "a counting pass that fails stops the gate" 2 "$?"

# A suite that leaves no trace covers nothing.
printf '#!/usr/bin/env bash\n: >"${ARCH_BOOTC_COVERAGE_TRACE}"\n' >"${COVERAGE_FIXTURE}/tests/run-tests.sh"
output="$(bash "${COVERAGE_FIXTURE}/tests/check-coverage.sh" 2>&1)"
assert_status "an empty trace fails the gate" 1 "$?"
assert_contains "an empty trace counts no lines" "${output}" "  0/  3 lines ( 0%)"

printf '1..%d\n' "${tests_run}"
if ((failures > 0)); then
  printf 'FAILED %d of %d assertion(s)\n' "${failures}" "${tests_run}" >&2
  exit 1
fi
printf 'All %d assertion(s) passed.\n' "${tests_run}"
