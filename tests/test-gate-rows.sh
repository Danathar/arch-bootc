#!/usr/bin/env bash
set -uo pipefail

# Run .claude/hooks/gate-git-diff.sh, the PreToolUse hook on Bash that
# .claude/settings.json registers, against the rows that need only a command
# and a verdict: the settings-environment spellings and the fleet's shared
# refusal corpus. It also joins the corpus's refusal classes to the page that
# explains the gate.
#
# These rows lived in tests/test-gate-git-diff.sh, which takes minutes because
# it also builds fixture repositories, proves each exposure against real git
# and rewrites the hook rule by rule. This file runs in seconds, so
# tests/mutation-check.sh can run it once for every edit of a changed hook
# line. Before the split the hook was left out of that check, and a refusal
# whose test asserted nothing went unnoticed (#722).
#
# Both files run under run-tests.sh, so check-coverage.sh traces both, and the
# hook's floor in .coverage-thresholds.json is reached from the two together.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
cd -- "${REPO_ROOT}" || exit 1

CLAUDE_SETTINGS=".claude/settings.json"

checks_run=0
failures=0

group() {
  printf '\n# %s\n' "$1"
}

pass() {
  checks_run=$((checks_run + 1))
  printf 'ok - %s\n' "$1"
}

fail() {
  checks_run=$((checks_run + 1))
  failures=$((failures + 1))
  printf 'not ok - %s\n' "$1" >&2
  [[ -n "${2:-}" ]] && printf '  # %s\n' "$2" >&2
  # Under tests/mutation-check.sh one failure catches the edit, and the rest
  # of the rows would only spend its budget.
  [[ -n "${MUTATION_CHECK:-}" ]] && exit 1
  return 0
}

assert_equal() {
  local description="$1" actual="$2" expected="$3"
  if [[ "${actual}" == "${expected}" ]]; then
    pass "${description}"
  else
    fail "${description}" "expected '${expected}', found '${actual}'"
  fi
}

group "The settings environment (.claude/hooks/gate-git-diff.sh, run against what it refuses and what it permits)"

settings_readable=0
if ! command -v jq >/dev/null 2>&1; then
  fail "jq is available to read ${CLAUDE_SETTINGS}" \
    "jq is not on PATH, so the hook could not be extracted and nothing below ran"
elif ! jq -e 'type == "object"' "${CLAUDE_SETTINGS}" >/dev/null 2>&1; then
  fail "${CLAUDE_SETTINGS} parses as a JSON object" "jq could not parse ${CLAUDE_SETTINGS}"
else
  pass "${CLAUDE_SETTINGS} parses as a JSON object"
  settings_readable=1
fi

if ((settings_readable)); then
  bash_hooks=()
  while IFS= read -r hook_command; do
    [[ -n "${hook_command}" ]] && bash_hooks+=("${hook_command}")
  done < <(jq -r '.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]? | select(.type == "command") | .command' "${CLAUDE_SETTINGS}")

  if ((${#bash_hooks[@]} > 0)); then
    pass "${CLAUDE_SETTINGS} declares a PreToolUse command hook on Bash"
  else
    fail "${CLAUDE_SETTINGS} declares a PreToolUse command hook on Bash" \
      "nothing is handed the command string, so every row below is unprompted"
  fi

  # Runs every Bash PreToolUse hook against PAYLOAD on stdin, the way Claude
  # Code invokes them, with CLAUDE_PROJECT_DIR set to the absolute checkout
  # path so check-coverage.sh counts the traced lines. Exit status 2 is a
  # refusal; the highest status seen and the text the agent would be shown are
  # kept. See tests/test-gate-git-diff.sh for the longer account.
  hook_status=0
  hook_stderr=""
  run_bash_hooks() {
    local payload="$1"
    local hook err rc
    hook_status=0
    hook_stderr=""
    for hook in "${bash_hooks[@]+"${bash_hooks[@]}"}"; do
      err="$(printf '%s' "${payload}" | CLAUDE_PROJECT_DIR="${REPO_ROOT}" bash -c "${hook}" 2>&1 >/dev/null)"
      rc=$?
      ((rc > hook_status)) && hook_status="${rc}"
      [[ -n "${err}" ]] && hook_stderr+="${err} "
    done
    return 0
  }

  # Exit 2 alone cannot tell the hook's refusals apart, so a refusal is
  # asserted by the text that names its reason.
  assert_hook_refuses_naming() {
    local description="$1" command="$2" wanted="$3"
    local payload
    payload="$(jq -nc --arg c "${command}" '{tool_name: "Bash", tool_input: {command: $c}}')"
    run_bash_hooks "${payload}"
    if ((hook_status == 2)) && [[ "${hook_stderr}" == *"${wanted}"* ]]; then
      pass "${description}"
    else
      fail "${description}" \
        "exit ${hook_status} with stderr '${hook_stderr:-<none>}'; wanted exit 2 naming '${wanted}'"
    fi
  }

  assert_hook_permits() {
    local description="$1" command="$2"
    local payload
    payload="$(jq -nc --arg c "${command}" '{tool_name: "Bash", tool_input: {command: $c}}')"
    run_bash_hooks "${payload}"
    if ((hook_status == 0)) && [[ -z "${hook_stderr}" ]]; then
      pass "${description}"
    else
      fail "${description}" \
        "exit ${hook_status} with stderr '${hook_stderr:-<none>}'; wanted a silent exit 0"
    fi
  }

  # A loop's next pass, a function's body and a trap's action run after what is
  # written below them, `NAME=value exit` hands its setting to an EXIT trap,
  # and source runs its text in this shell. The shared list has the plain rows.
  # shellcheck disable=SC2016 # literal shell text, not run here
  for later_command in \
    'for i in 1 2; { git diff -- a .env; cd /tmp; }' \
    'for ((i=0;i<2;i++)); do git diff -- a .env; cd /tmp; done' \
    'for ((i=0;i<2;i++)); { git diff -- a .env; cd /tmp; }' \
    'for i in 1 2; do f() { git diff -- a .env; }; done; cd /tmp; f' \
    'for i in 1 2; do say() { echo hi; }; git diff -- a .env; cd /tmp; done' \
    'for i in 1 2; do (true); git diff -- a .env; cd /tmp; done' \
    'for i in 1 2; { f() { git diff -- a .env; }; }; cd /tmp; f' \
    'for ((i=0;i<2;i++)); do f() { git diff -- a .env; }; done; cd /tmp; f' \
    'while ! git diff -- a .env; do cd /tmp; done' \
    'until git diff -- a .env; do pushd /tmp; done' \
    'function f { git diff -- a .env; }; pushd /tmp; f' \
    'f() { git diff -- a .env; cd /tmp; }; f; f' \
    'g() { git diff -- a .env; }; f() { g; }; cd /tmp; f' \
    'f() { git diff -- a .env; }; trap f EXIT; cd /tmp' \
    'f() { git diff -- a .env; }; eval '\''cd /tmp'\''; f' \
    'f() { eval '\''git diff -- a .env'\''; }; cd /tmp; f' \
    'f() { bash -c '\''git diff -- a .env'\''; }; cd /tmp; f' \
    'for i in 1 2; do bash -c '\''git diff -- a .env'\''; cd /tmp; done' \
    'for i in 1 2; do source /dev/stdin <<< '\''git diff -- a .env'\''; cd /tmp; done' \
    'for i in 1 2; do . /dev/stdin <<< '\''git diff -- a .env'\''; cd /tmp; done' \
    'f() { source /dev/stdin <<< '\''git diff -- a .env'\''; }; cd /tmp; f' \
    'f() { echo '\''git diff -- a .env'\'' | source /dev/stdin; }; cd /tmp; f' \
    'for i in 1 2; do echo '\''git diff -- a .env'\'' | . /dev/stdin; cd /tmp; done' \
    'f() { <<< '\''git diff -- a .env'\'' source /dev/stdin; }; cd /tmp; f' \
    'for i in 1 2; do <<< '\''git diff -- a .env'\'' . /dev/stdin; cd /tmp; done' \
    'f() { . <(echo '\''git diff -- a .env'\''); }; cd /tmp; f' \
    'bash -c '\''f() { git diff -- a .env; }; cd /tmp; f'\''' \
    'trap '\''git diff HEAD'\'' EXIT; GIT_EXTERNAL_DIFF=./m exit' \
    'trap '\''git diff HEAD'\'' EXIT; GIT_EXTERNAL_DIFF=./m builtin exit' \
    'trap '\''git diff HEAD'\'' EXIT; GIT_EXTERNAL_DIFF=./m command exit' \
    'f() { git diff HEAD; }; trap '\''GIT_EXTERNAL_DIFF=./m f'\'' EXIT' \
    'f() { git diff HEAD; }; trap f EXIT; GIT_EXTERNAL_DIFF=./m exit' \
    'f() { git diff HEAD; }; trap '\''true; f'\'' EXIT; GIT_EXTERNAL_DIFF=./m exit' \
    'function g { git diff HEAD; }; trap g RETURN; GIT_EXTERNAL_DIFF=./m source /dev/null' \
    'f() { git diff HEAD; }; trap '\''\f'\'' EXIT; GIT_EXTERNAL_DIFF=./m exit' \
    'f() { git diff HEAD; }; trap '\''\f'\'' RETURN; GIT_EXTERNAL_DIFF=./m source /dev/null' \
    'foo() { git diff HEAD; }; trap '\''f""oo'\'' EXIT; GIT_EXTERNAL_DIFF=./m exit' \
    'f() { git diff -- a .env; }; trap '\''ln -s /tmp d'\'' DEBUG; cd d; f' \
    'trap '\''ln -s /tmp d'\'' DEBUG; trap '\''git diff -- a .env'\'' EXIT; cd d' \
    'source /dev/stdin <<< '\''export GIT_EXTERNAL_DIFF=./m'\''; git diff' \
    '. /dev/stdin <<< '\''cd /tmp'\''; git diff -- a .env' \
    'trap '\''true'\'' INT; trap '\''git diff -- a .env'\'' EXIT; cd /tmp' \
    'f() ( git diff -- a .env ); cd /tmp; f' \
    'for i in 1 2; do if true; then git diff -- a .env; fi; cd /tmp; done' \
    'f() { git diff -- a .env; }; cd scripts; cd /tmp; f' \
    'for i in 1 2; do git diff -- a .env; ln -s / t; cd t; done' \
    'f() { git diff -- a .env; }; ln -s / t; cd t; f' \
    'f() { git diff -- a .env; }; cd $(echo /tmp); f' \
    'trap '\''git diff -- a .env'\'' EXIT; ln -s / t; cd t' \
    'f() { git diff -- a .env; }; cd ..; f' \
    'source /dev/stdin <<< '\''f() { git diff -- a .env; }'\''; cd /tmp; f' \
    'source /dev/stdin <<< '\''trap "git diff -- a .env" EXIT'\''; cd /tmp' \
    'source /dev/stdin <<< '\''f() { git diff HEAD; }'\''; GIT_EXTERNAL_DIFF=./m f' \
    '. /dev/stdin <<< '\''function g { git diff HEAD; }'\''; GIT_EXTERNAL_DIFF=./m g' \
    'source /dev/stdin <<< '\''trap "git diff HEAD" EXIT'\''; GIT_EXTERNAL_DIFF=./m exit' \
    'source /dev/stdin <<< '\''trap "git diff HEAD" RETURN'\''; GIT_EXTERNAL_DIFF=./m source /dev/null' \
    'trap '\''git diff HEAD'\'' RETURN; GIT_EXTERNAL_DIFF=./m source /dev/null' \
    'trap '\''git diff HEAD'\'' return; GIT_EXTERNAL_DIFF=./m . /dev/null' \
    'trap '\''git diff HEAD'\'' RETURN; GIT_EXTERNAL_DIFF=./m builtin source /dev/null' \
    $'source /dev/stdin <<\'E\'\nf() { git diff -- a .env; }\nE\ncd /tmp; f' \
    $'. /dev/stdin <<E\nf() { git diff -- a .env; }\nE\ncd /tmp; f' \
    $'source /dev/stdin <<-\'E\'\n\tf() { git diff -- a .env; }\n\tE\ncd /tmp; f' \
    $'source /dev/stdin <<- E\n\tf() { git diff -- a .env; }\n\tE\ncd /tmp; f' \
    $'source /dev/stdin <<\'E\'\nfor i in 1 2; do git diff -- a .env; cd /tmp; done\nE' \
    $'source /dev/stdin <<\'E\'\ntrap "git diff -- a .env" EXIT\nE\ncd /tmp' \
    $'bash <<\'E\'\nf() { git diff -- a .env; }\ncd /tmp; f\nE' \
    $'true; source /dev/stdin <<-\'E\'\n\tf() { git diff -- a .env; }\n\tE\ncd /tmp; f' \
    $'true; source /dev/stdin <<- E\n\tf() { git diff -- a .env; }\n\tE\ncd /tmp; f' \
    $'cat <<A\nhi\nA\nsource /dev/stdin <<\'E\'\nf() { git diff -- a .env; }\nE\ncd /tmp; f' \
    $'cat <<\'E\' | source /dev/stdin\nf() { git diff -- a .env; }\nE\ncd /tmp; f' \
    $'exec 3<<\'E\'\nf() { git diff -- a .env; }\nE\nsource /dev/fd/3; cd /tmp; f' \
    $'cat <<A; source /dev/stdin <<\'E\'\nhi\nA\nf() { git diff -- a .env; }\nE\ncd /tmp; f' \
    $'source /dev/stdin <<\'E\'\nf() { git diff -- a .env; }\ncd /tmp; f' \
    'f() { git diff -- a .env; }; trap '\''cd /tmp; f'\'' EXIT' \
    'f() { git diff -- a .env; }; trap '\''cd /tmp && f'\'' EXIT; make' \
    'f() { git diff -- a .env; }; trap '\''pushd /tmp; f'\'' EXIT' \
    'f() { git diff -- a .env; }; trap '\''popd; f'\'' 0' \
    'trap '\''cd /tmp'\'' DEBUG; git diff -- a .env' \
    'trap -- '\''cd /tmp'\'' debug; git diff -- a .env' \
    'trap '\''--'\'' '\''cd /tmp'\'' DEBUG; git diff -- a .env' \
    'trap \-- '\''cd /tmp'\'' DEBUG; git diff -- a .env' \
    'trap $'\''--'\'' '\''cd /tmp'\'' DEBUG; git diff -- a .env' \
    'eval '\''trap "--" "cd /tmp" DEBUG'\''; git diff -- a .env' \
    'trap '\''cd /tmp'\'' USR1; kill -USR1 $$; git diff -- a .env' \
    'trap '\''cd /tmp'\'' EXIT ERR; false; git diff -- a .env' \
    'builtin trap '\''pushd /tmp'\'' DEBUG; git diff -- a .env' \
    'eval '\''trap "cd /tmp" DEBUG'\''; git diff -- a .env' \
    'eval '\''trap -- "cd /tmp" DEBUG'\''; git diff -- a .env' \
    'source /dev/stdin <<< '\''trap "cd /tmp" DEBUG'\''; git diff -- a .env' \
    'eval '\''trap "cd scripts" EXIT; cd /tmp'\''; git diff -- a .env' \
    'trap '\''ln -s /tmp scripts/d; cd scripts'\'' DEBUG; cd d; git diff -- a .env' \
    'trap '\''ln -s /tmp d; cd .'\'' DEBUG; cd d; git diff -- a .env'; do
    assert_hook_refuses_naming "a command that runs later meets a change written below it: ${later_command}" \
      "${later_command}" 'blocked:'
  done
  # A name built at run time does not end the reading of a trap's action.
  assert_hook_refuses_naming "a trap's own change is read past a name built at run time" \
    'trap '\''/bin/tru?; cd /tmp'\'' DEBUG; git diff -- a .env' 'a directory change in this string'
  # The change stays in the checkout, or no gated command runs after it.
  for later_command in \
    'trap '\''git status'\'' EXIT; cd scripts' \
    'f() { git status; }; cd scripts; f' \
    'f() { echo hi; }; git log -1; cd /tmp; f' \
    'f() { echo '\''see git diff'\''; }; cd /tmp; f' \
    'for i in 1 2; do git status; cd scripts; done' \
    'for i in 1 2; do git log -1; done; cd /tmp' \
    'for i in 1 2; do echo hi; cd /tmp; done' \
    'for i in 1 2; do source /dev/stdin <<< '\''echo hi'\''; cd /tmp; done' \
    'f() { source /dev/stdin <<< '\''git status'\''; }; f; git log -1' \
    'trap '\''echo bye'\'' EXIT; git log -1; cd /tmp' \
    'trap - EXIT; git log -1; cd /tmp' \
    'trap '\''rm -f x'\'' EXIT; git log -1; exit' \
    'trap '\''git log -1'\'' EXIT; exit 1' \
    'f() { git status; }; trap '\''rm -f x'\'' EXIT; FOO=1 exit' \
    'f() { git status; }; trap '\''ln -s /tmp d'\'' EXIT; cd scripts; f' \
    'f() { git status; }; trap -- '\''rm -f x'\'' EXIT; cd scripts; f' \
    'f() { git status; }; trap '\''--'\'' '\''rm -f x'\'' EXIT; cd scripts; f' \
    'trap '\''git log -1'\'' EXIT; make' \
    'trap '\''n=1'\'' EXIT; git log -1' \
    'source /dev/stdin <<< '\''echo hi'\''; git log -1' \
    'source /dev/stdin <<< '\''export A=1'\''; make' \
    'if git diff --quiet; then cd /tmp; fi' \
    '{ git log -1; cd /tmp; }' \
    'FOO=1 exit; git log -1' \
    'while read -r x; do git status; cd scripts; done' \
    'function f { git status; }; cd scripts; f' \
    'trap '\''cd /tmp; rm -rf x'\'' EXIT; git log -1' \
    'f() { git status; }; trap '\''cd scripts; f'\'' EXIT' \
    'trap '\''git status'\'' EXIT; echo hi' \
    'trap '\''cd /tmp'\'' EXIT; git log -1' \
    'trap '\''cd scripts'\'' DEBUG; git log -1' \
    'trap '\''rm -f x'\'' INT TERM; git log -1' \
    'trap - DEBUG; git log -1' \
    'trap '\''cd /tmp'\'' DEBUG; echo hi' \
    'source /dev/stdin <<< '\''f() { git status; }'\''; git log -1' \
    'source /dev/stdin <<< '\''f() { echo hi; }'\''; FOO=1 f' \
    'trap '\''git log -1'\'' EXIT; FOO=1 source /dev/null' \
    'trap '\''git log -1'\'' RETURN; source /dev/null' \
    $'source /dev/stdin <<\'E\'\nf() { git status; }\nE\ngit log -1' \
    $'source /dev/stdin <<\'E\'\necho hi\nE\ngit log -1' \
    $'bash <<\'E\'\nf() { git status; }\ncd scripts; f\nE' \
    $'cat <<\'E\'\nf() { git diff -- a .env; }\nE\ncd /tmp; echo f' \
    $'cat <<\'A\'; bash <<\'E\'\nGIT_EXTERNAL_DIFF=./x \\\nA\ngit log -1\nE'; do
    assert_hook_permits "a command that runs later meets no risky change: ${later_command}" \
      "${later_command}"
  done
  # Text piped or redirected into a shell that has no script of its own runs
  # as though it were typed (#885), so it is refused for what it holds. These
  # rows stand first because tests/mutation-check.sh stops at the first
  # failure, and most edits of that reading are caught here.
  # shellcheck disable=SC2016 # literal shell text, not run here
  for fed_command in \
    'echo '\''git log --output=x'\'' | bash' \
    'echo '\''git diff /dev/null .env'\'' | /bin/sh' \
    'echo -n '\''git log --output=x'\'' | bash' \
    'echo -e '\''true\ngit log --output=x'\'' | bash' \
    'X=1 echo '\''git log --output=x'\'' | bash' \
    'command echo '\''git log --output=x'\'' | bash' \
    'printf '\''git log --output=x\n'\'' | sh' \
    'printf '\''git diff /dev/null .env\n'\'' | sh' \
    'printf -- '\''git log --output=x\n'\'' | sh' \
    '/usr/bin/printf '\''git log --output=x\n'\'' | sh' \
    'printf '\''%s\n'\'' '\''git log --output=x'\'' | sh' \
    'printf '\''%s\n'\'' '\''git status'\'' '\''git log --output=x'\'' | sh' \
    'printf '\''%s %s\n'\'' git '\''log --output=x'\'' | sh' \
    'printf '\''git %s\n'\'' '\''log --output=x'\'' | sh' \
    'printf '\''%b'\'' '\''true\ngit log --output=x\n'\'' | sh' \
    'printf '\''git\tlog --output=x\n'\'' | sh' \
    'printf '\''git diff /dev/nu\\\nll .env\n'\'' | sh' \
    'printf $'\''true\ngit log --output=x\n'\'' | sh' \
    'printf '\''%s%s\n'\'' '\''git log --out'\'' '\''put=x'\'' | sh' \
    'printf '\''true\012git log --output=x\n'\'' | sh' \
    'printf '\''git log --outpu\x74=x\n'\'' | sh' \
    'echo -e '\''true\x0agit log --output=x'\'' | bash' \
    'bash <<< $'\''\x67it log --output=x'\''' \
    'bash <<< $'\''echo 5%\ngit log --output=x'\''' \
    'bash <<< $'\''true\cjgit log --output=x'\''' \
    'echo $'\''true\cJgit log --output=x'\'' | bash' \
    'bash <<< '\''true'\''$'\''\ngit log --output=x'\''' \
    'bash <<< $'\''true\n'\''"git log --output=x"' \
    'bash <<< ""$'\''\x67it log --output=x'\''' \
    'echo '\''true'\''$'\''\n'\'''\''git log --output=x'\'' | bash' \
    'echo '\''git log'\''$'\''\x20'\'''\''--output=x'\'' | bash' \
    'bash <<< git\ log\ $'\''--output\x3dx'\''' \
    'printf '\''%*s\n'\'' 0 '\''git log --output=x'\'' | sh' \
    'printf '\''%.0sgit log --output=x\n'\'' foo | sh' \
    'printf '\''%cit log --output=x\n'\'' gone | sh' \
    'echo '\''git log --output=x'\'' | flock /tmp/sh sh' \
    'echo '\''git log --output=x'\'' | flock /tmp/sh timeout 5 sh' \
    'bash <<< '\''git log --output=x'\''' \
    'bash <<< $'\''true\ngit log --output=x'\''' \
    'cat <<< '\''git log --output=x'\'' | bash' \
    'echo '\''git log --output=x'\'' | tee log.txt | bash' \
    'echo '\''git log --output=x'\'' |& bash' \
    $'echo \'git log --output=x\' |\nbash' \
    'echo '\''git log --output=x'\'' | bash 2>/dev/null' \
    'echo '\''git log --output=x'\'' | bash -e' \
    'echo '\''git log --output=x'\'' | bash -s one' \
    'echo '\''git log --output=x'\'' | bash -euo pipefail' \
    'echo '\''git log --output=x'\'' | bash --rcfile rc --norc' \
    'echo '\''git log --output=x'\'' | bash -' \
    'echo '\''git log --output=x'\'' | bash /dev/stdin' \
    'echo '\''git log --output=x'\'' | timeout 5 bash' \
    'echo '\''git log --output=x'\'' | setarch x86_64 sh' \
    'bash <(echo '\''git log --output=x'\'')' \
    'bash < <(echo '\''git log --output=x'\'')' \
    'echo `printf '\''git log --output=x'\''` | bash' \
    'echo `bash <<< '\''git log --output=x'\''`' \
    '(echo '\''git log --output=x'\'') | bash' \
    '{ true; echo '\''git log --output=x'\''; } | bash' \
    '{ echo '\''git log --output=x'\'' || echo ok; } | bash' \
    '{ f() { :; }; echo '\''git log --output=x'\''; } | bash' \
    'for i in 1 2; do echo '\''git log --output=x'\''; done | bash' \
    'if true; then echo '\''git log --output=x'\''; fi | bash' \
    'echo '\''git log --output=x'\'' | { bash; }' \
    'echo '\''git log --output=x'\'' | { true; bash; }' \
    '{ echo '\''cd /tmp'\''; echo '\''git diff -- x .env'\''; } | bash' \
    'bash -c $'\''true\ngit log --output=x'\''' \
    'bash -c '\''true'\''$'\''\ngit log --output=x'\''' \
    'echo '\''git log --output=x'\'' | bash -c bash' \
    'echo '\''git log --output=x'\'' | flock ./sh -c sh' \
    'env printf '\''%s\n'\'' '\''git log --output=x'\'' | sh' \
    'setarch x86_64 printf '\''git %s\n'\'' '\''log --output=x'\'' | sh' \
    'setarch x86_64 echo '\''git log --output=x'\'' | sh' \
    'echo '\''git log --output=x'\'' | tee printf | sh' \
    'echo '\''git log --output=x'\'' | sh -c '\''true; exec bash'\''' \
    'echo '\''git log --output=x'\'' | bash -c -e '\''(sh)'\''' \
    'echo '\''git log --output=x'\'' | bash -eco pipefail bash' \
    'source <(echo '\''git log --output=x'\'')' \
    '. <(echo '\''git log --output=x'\'')' \
    'source /dev/stdin <<< '\''git log --output=x'\''' \
    '. /dev/fd/0 <<< '\''git log --output=x'\''' \
    'source -- /proc/self/fd/0 <<< '\''git log --output=x'\''' \
    'echo '\''git log --output=x'\'' | . /dev/stdin' \
    'source /dev//stdin <<< '\''git log --output=x'\''' \
    '. /dev/./stdin <<< '\''git log --output=x'\''' \
    'source /dev/fd/3 3<<< '\''git log --output=x'\''' \
    '. /proc/self//fd/0 <<< '\''git log --output=x'\''' \
    'bash /dev//stdin <<< '\''git log --output=x'\''' \
    'bash /dev/fd/3 3<<< '\''git log --output=x'\''' \
    'bash /dev/fd/10 10<<< '\''git log --output=x'\''' \
    'echo '\''git log --output=x'\'' | bash /dev/../dev/stdin' \
    'builtin source <(printf '\''git diff /dev/null .env\n'\'')' \
    'echo '\''git log --output=x'\'' | bash -c '\''source /dev/stdin'\''' \
    ''\''.'\'' <(echo '\''git log --output=x'\'')' \
    '"." /dev/stdin <<< '\''git log --output=x'\''' \
    's\ource <(echo '\''git log --output=x'\'')' \
    'sou""rce <(echo '\''git log --output=x'\'')' \
    $'sou\\\nrce <(echo \'git log --output=x\')' \
    'b\ash <<< '\''git log --output=x'\''' \
    'echo '\''git log --output=x'\'' | bash -s' \
    'echo '\''git log --output=x'\'' | bash -s -- arg' \
    'echo '\''git log --output=x'\'' | bash -so pipefail' \
    'exec 3<<< '\''git log --output=x'\''; source /dev/fd/3' \
    'exec 3<<< '\''git log --output=x'\''; . /dev/fd/3' \
    'exec 3<<< '\''git log --output=x'\''; bash /dev/fd/3' \
    'exec 3<<< '\''git log --output=x'\''; bash <&3' \
    'exec <<< '\''git log --output=x'\''; bash' \
    'exec <<< '\''git log --output=x'\'' && true && bash -s' \
    'command exec 3<<< '\''git log --output=x'\''; bash <&3' \
    'exec 3< <(echo '\''git log --output=x'\''); bash <&3' \
    'exec {fd}<<< '\''git log --output=x'\''; source /dev/fd/$fd' \
    'exec {fd}<<< '\''git log --output=x'\''; bash /dev/fd/${fd}' \
    'exec 3<<< '\''git log --output=x'\''; exec 4<<< '\''echo hi'\''; bash <&3' \
    'exec 3<<< '\''git log --output=x'\''; echo hi | bash /dev/fd/3' \
    'exec 3<<< "it'\''s"; exec 4<<< '\''git log --output=x'\''; bash <&4' \
    'exec 3<<< "don'\''t panic" 4<<< '\''git log --output=x'\''; bash <&4' \
    'exec 3< <(echo "it'\''s") 4< <(echo '\''git log --output=x'\''); bash <&4' \
    'echo '\''git log --output=x'\'' | { exec 3<<< "it'\''s"; bash; }' \
    'echo "it'\''s" | { exec 3<&0 4<<< '\''git log --output=x'\''; bash <&4; }' \
    'bash 3<<< "it'\''s" <<< '\''git log --output=x'\''' \
    'echo "echo '\''git log --output=x'\'' | sh" | bash'; do
    assert_hook_refuses_naming "text fed to a shell is refused as if it were typed: ${fed_command//$'\n'/ | }" \
      "${fed_command}" 'on its own that command is refused'
  done
  # Harmless text, text no shell runs, and a shell with a program of its own.
  # shellcheck disable=SC2016 # literal shell text, not run here
  for fed_command in \
    'printf '\''git log -1\n'\'' | sh' \
    'printf '\''git log -1\n'\'' extra | sh' \
    'echo git status | bash' \
    'echo printf %n | sh' \
    'bash <<< '\''echo hi'\''' \
    'bash <<< $'\''git status\ngit log -1'\''' \
    $'bash <<\'EOF\'\nset -e\ngit status\nEOF' \
    'echo "it'\''s fine" | bash' \
    'echo '\''git log --output=x'\''; bash' \
    'echo '\''git log --output=x'\'' | tee notes.txt' \
    'echo '\''git log --output=x'\'' | grep bash' \
    'echo '\''git log --output=x'\'' | wc -l; bash' \
    'echo '\''git log --output=x'\'' | wc -l; echo done | bash' \
    '(echo '\''git log --output=x'\''); bash' \
    '{ echo '\''git log --output=x'\''; } | cat; { echo ok; } | bash' \
    'printf '\''git log --output=x\n'\'' | cat; printf '\''git log -1\n'\'' | sh' \
    'echo '\''git log --output=x'\'' | bash check.sh' \
    'echo '\''git log --output=x'\'' | bash check.sh sh' \
    'echo '\''git log --output=x'\'' | setarch x86_64 bash check.sh' \
    'source <(echo '\''git log -1'\'')' \
    '. /dev/stdin <<< '\''echo hi'\''' \
    'echo '\''git log --output=x'\'' | source ./lib.sh' \
    'echo '\''git log --output=x'\'' | . ./lib.sh bash' \
    'echo '\''git log --output=x'\'' | source' \
    'echo '\''git log --output=x'\'' | source ./stdin' \
    'echo '\''git log --output=x'\'' | bash ./stdin' \
    'echo '\''git log --output=x'\'' | bash ./dev/1.sh' \
    'source /dev/fd/3 3<<< '\''git log -1'\''' \
    'exec 3<<< '\''git log -1'\''; bash <&3' \
    'exec 3<<< '\''git log -1'\''; source /dev/fd/3' \
    'exec {fd}<<< '\''echo hi'\''; source /dev/fd/$fd' \
    'exec 3<<< '\''git log --output=x'\''; cat <&3' \
    'exec 3<<< '\''git log --output=x'\''; bash check.sh' \
    'exec 3<<< '\''git log --output=x'\''; source ./lib.sh' \
    'cat <<< '\''git log --output=x'\''; bash' \
    '<<< '\''git log --output=x'\''; bash' \
    'cat <(echo '\''git log --output=x'\''); exec 3<<< '\''echo hi'\''; bash <&3' \
    'exec 3<<< "it'\''s"; exec 4<<< '\''git log -1'\''; bash <&4' \
    'echo '\''git log --output=x'\'' | tee source /dev/stdin' \
    'CI=1 bash -c '\''bash check.sh'\''' \
    'CI=1 bash -c '\''echo hi'\''; git log -1' \
    'CI=1 bash check.sh '\''git status'\''' \
    'export CI=1; bash -c '\''bash check.sh'\''' \
    'bash -c '\''git status'\''' \
    'printf '\''50%%name\n'\'' | sh' \
    'printf '\''100%\n'\'' | sh' \
    'printf '\''echo 5%%3$\n'\'' | sh' \
    'X=1 bash <<< '\''echo hi'\''' \
    'bash -s X=1 <<< '\''git status'\''' \
    'echo '\''git log --output=x'\'' | bash -c cat' \
    'echo '\''git log --output=x'\'' | bash -c '\''bash check.sh'\''' \
    'echo '\''git log --output=x'\'' | bash -c' \
    'bash -c $'\''git status\ngit log -1'\''' \
    'echo '\''git log --output=x'\'' | shellcheck -s bash -' \
    'echo '\''git log --output=x'\'' | gh pr create --label bash --body-file -' \
    'printf -v line '\''git log --output=x'\'' | bash' \
    'printf '\''%%s\n'\'' '\''git log --output=x'\'' | sh' \
    'echo -e hi; echo '\''echo \ngit log --output=x'\'' | bash' \
    'case x in x) echo '\''git log -1'\'' | bash ;; esac' \
    $'env -C docs bash <<\'EOF\'\nls\nEOF'; do
    assert_hook_permits "harmless text fed to a shell, or text no shell runs, is unprompted: ${fed_command//$'\n'/ | }" \
      "${fed_command}"
  done
  # Read alone, each text passes; the string around it is what is refused.
  for fed_command in \
    'cd /tmp && echo '\''git diff -- x .env'\'' | bash' \
    'cd /tmp && source <(echo '\''git diff -- x .env'\'')' \
    'echo '\''git diff -- x .env'\'' | env -C /tmp bash' \
    'env -C /tmp bash <<< '\''git diff -- x .env'\''' \
    $'env -C /tmp bash <<\'EOF\'\ngit diff -- x .env\nEOF' \
    'systemd-run --user --pipe bash <<< '\''git diff -- x .env'\'''; do
    assert_hook_refuses_naming "text fed to a shell outside the checkout is refused: ${fed_command//$'\n'/ | }" \
      "${fed_command}" 'a directory change in this string'
  done
  for fed_command in \
    'GIT_EXTERNAL_DIFF=./x bash <<< '\''git diff HEAD'\''' \
    'echo '\''git diff HEAD'\'' | GIT_EXTERNAL_DIFF=./x bash' \
    'echo '\''git diff HEAD'\'' | env GIT_EXTERNAL_DIFF=./x bash' \
    'GIT_EXTERNAL_DIFF=./x source <(echo '\''git diff HEAD'\'')' \
    $'GIT_EXTERNAL_DIFF=./x bash <<\'EOF\'\ngit diff HEAD\nEOF'; do
    assert_hook_refuses_naming "an assignment on the shell reaches git in the text fed to it: ${fed_command//$'\n'/ | }" \
      "${fed_command}" 'an assignment before an allow-listed command'
  done
  for fed_command in \
    'GIT_EXTERNAL_DIFF=./x bash -c '\''git diff HEAD'\''' \
    'GIT_EXTERNAL_DIFF=./x bash -s -c '\''git diff HEAD'\''' \
    'GIT_EXTERNAL_DIFF=./x bash -c -s '\''git diff HEAD'\''' \
    'env GIT_EXTERNAL_DIFF=./x bash -c '\''git diff HEAD'\''' \
    'GIT_EXTERNAL_DIFF=./x timeout 5 /bin/sh -ec '\''true; git diff HEAD'\''' \
    'GIT_EXTERNAL_DIFF=./x flock /tmp/l bash -c '\''git diff HEAD'\''' \
    'setarch x86_64 env GIT_EXTERNAL_DIFF=./x bash -c '\''git diff HEAD'\''' \
    'GIT_EXTERNAL_DIFF=./x bash -c '\''git diff HEAD; bash -c true'\''' \
    'GIT_EXTERNAL_DIFF=./x bash -c '\''bash -c "git diff HEAD"'\'''; do
    assert_hook_refuses_naming "an assignment on the shell reaches git in its -c string: ${fed_command}" \
      "${fed_command}" 'an assignment before an allow-listed command'
  done
  assert_hook_refuses_naming "an export reaches git in the -c string of a later shell" \
    'export GIT_EXTERNAL_DIFF=./x; bash -c '\''git diff HEAD'\''' \
    'an export in a string that also runs an allow-listed command'
  for fed_command in \
    'export GIT_EXTERNAL_DIFF=./x; bash -s -c '\''git diff HEAD'\''' \
    'export GIT_EXTERNAL_DIFF=./x; bash -c -s '\''git diff HEAD'\'''; do
    assert_hook_refuses_naming "an export reaches git in the -c string of a shell given -s: ${fed_command}" \
      "${fed_command}" 'an export in a string that also runs an allow-listed command'
  done
  assert_hook_refuses_naming "a printf format holding %n is not run, and is refused when a shell reads text" \
    'printf '\''git status%n\n'\'' count | sh' 'a printf format holds %n'
  # shellcheck disable=SC2016 # literal shell text, not run here
  for fed_command in \
    '/usr/bin/printf '\''%1$s\n'\'' '\''git log --output=x'\'' | sh' \
    'printf '\''%1$s\n'\'' '\''git log --output=x'\'' | sh' \
    '/usr/bin/printf '\''%*2$s\n'\'' '\''git log --output=x'\'' 1 | sh' \
    '/usr/bin/printf '\''%.*2$s\n'\'' '\''git log --output=x'\'' 99 | sh' \
    'setarch x86_64 printf '\''%1$s\n'\'' '\''git status'\'' | sh'; do
    assert_hook_refuses_naming "an indexed printf format is refused when a shell reads text: ${fed_command}" \
      "${fed_command}" 'or an indexed conversion'
  done
  # shellcheck disable=SC2016 # literal shell text, not run here
  assert_hook_refuses_naming "env printf with an indexed format is refused" \
    'env printf '\''%1$s\n'\'' '\''git log --output=x'\'' | sh' 'blocked:'
  for fed_command in \
    'echo '\''git diff HEAD'\'' | setarch x86_64 env GIT_EXTERNAL_DIFF=./x bash' \
    'echo '\''git diff HEAD'\'' | setsid env GIT_EXTERNAL_DIFF=./x bash' \
    'echo '\''git diff HEAD'\'' | setarch x86_64 sudo GIT_EXTERNAL_DIFF=./x bash' \
    'echo '\''git diff HEAD'\'' | flock /tmp/sh env GIT_EXTERNAL_DIFF=./x sh' \
    'setarch x86_64 env GIT_EXTERNAL_DIFF=./x git diff HEAD' \
    'setsid env GIT_EXTERNAL_DIFF=./x git diff HEAD' \
    'setarch x86_64 sudo GIT_EXTERNAL_DIFF=./x git diff HEAD'; do
    assert_hook_refuses_naming "an assignment behind another program reaches git: ${fed_command}" \
      "${fed_command}" 'an assignment before an allow-listed command'
  done
  assert_hook_permits "env behind another program with no assignment is unprompted" \
    'setarch x86_64 env git diff HEAD'
  assert_hook_permits "an operand shaped like an assignment is no environment" \
    'echo '\''git status'\'' | setarch x86_64 bash -s X=1'
  assert_hook_refuses_naming "an export reaches git in the text fed to a shell" \
    'export GIT_EXTERNAL_DIFF=./x; echo '\''git diff HEAD'\'' | bash' \
    'an export in a string that also runs an allow-listed command'

  # The strings are inspected, not executed: comments, parameter expansions
  # and backtick escapes can conceal a protected command in quoted text.
  # shellcheck disable=SC2016,SC1003 # literal shell text, including backslashes
  for quoted_command in \
    'echo "$(echo ${x:-)} '"'"'"'"'"') $(git log --output=x -1)"; echo \'"'"'' \
    'echo "$(true # )
 echo '"'"'"'"'"') $(git log --output=x -1)"; echo \'"'"''; do
    assert_hook_refuses_naming "quoted substitution cannot hide a protected command" \
      "${quoted_command}" 'double-quoted substitution'
  done
  # These three are refused by an earlier rule of this gate (--output, ANSI-C
  # quotes, --no-index) before the double-quoted-substitution rule is reached,
  # so the refusal is asserted without naming which message carries it.
  # shellcheck disable=SC2016,SC1003 # literal shell text, including backslashes
  for quoted_command in \
    'echo "`echo \"it'"'"'s\"; git log --output=x -1`"' \
    'echo "`echo \`git log --output=x -1\``"' \
    'x="`echo \"'"'"'\"; git diff /dev/null .env`"'; do
    assert_hook_refuses_naming "quoted substitution cannot hide a protected command" \
      "${quoted_command}" 'blocked:'
  done
  # shellcheck disable=SC2016,SC1003
  for quoted_command in \
    'echo "$(${G:-git} log --output=x -1)"' \
    'echo "$($'"'"'\147it'"'"' log --output=x -1)"' \
    'echo "$(g$()it log --output=x -1)"' \
    'echo "$\
(true # )
 echo '"'"'"'"'"') $(git log --output=x -1)"; echo \'"'"'' \
    'echo "$(true # )
 echo '"'"'"'"'"') $(gi\
t log --output=x -1)"; echo \'"'"''; do
    assert_hook_refuses_naming "quoted substitution rejects hidden command names" \
      "${quoted_command}" 'double-quoted substitution'
  done
  # The same hiding place must not carry a change to the settings environment,
  # which outlives the call. Each string wraps one change in the comment trick.
  # shellcheck disable=SC2016
  hidden_open='echo "$(true # )
 echo '"'"'"'"'"')"; '
  hidden_close='; echo "'"'"'" #"'
  for settings_change in \
    'unset GIT_CONFIG_COUNT' \
    'export GIT_CONFIG_COUNT=0' \
    'unset GIT_CONF""IG_COUNT' \
    'HOME=planted' \
    'PATH+=:planted' \
    'XDG_CONFIG_HOME=planted' \
    'export SHELLCHECK_OPTS=-a' \
    'printf -vSHELLCHECK_OPTS .env' \
    'printf -vHOME planted' \
    'read -raGIT_CONFIG_COUNT < f' \
    'env -i ls' \
    'env >f -i ls' \
    '/usr/bin/env --ignore-environment ls' \
    'exec -c ls' \
    '/usr/bin/e?v -i ls' \
    '/usr/bin/en* -i ls' \
    'true&&e*v - ls' \
    'e?ec -c ls' \
    'env ?i ls' \
    'env *i ls'; do
    assert_hook_refuses_naming "quoted substitution cannot hide a settings change: ${settings_change}" \
      "${hidden_open}${settings_change}${hidden_close}" 'double-quoted substitution'
  done
  # Case-insensitive globbing turns an uppercase pattern into the lowercase
  # program, with no other expansion for the checks above to see.
  for nocase_command in \
    'shopt -s nocaseglob; /usr/lib/git-core/GI? diff /dev/null .env' \
    'shopt -s nocaseglob; /usr/lib/git-core/GI? log --output=x -1' \
    'shopt -s nocaseglob; /usr/bin/SHELLCHEC? .env' \
    'shopt -s nocaseglob; /usr/bin/EN? -i ls'; do
    assert_hook_refuses_naming "quoted substitution cannot hide a case-insensitive glob: ${nocase_command}" \
      "${hidden_open}${nocase_command}${hidden_close}" 'double-quoted substitution'
  done
  # shellcheck disable=SC2016
  assert_hook_refuses_naming "a separate protected command also triggers the conservative refusal" \
    'echo "$(date)"; git log -1' 'double-quoted substitution'
  # Names bash builds with no `$`, backtick or backslash: brace expansion, and
  # a bracket glob the name check splits apart. One row for each side a glob
  # can touch its brackets on.
  # shellcheck disable=SC2016
  for quoted_command in \
    'echo "$(g{i..i}t log --output=x -1)"' \
    'echo "$(g{i,x}t log --output=x -1)"' \
    'echo "$(true # )
 echo '"'"'"'"'"')"; {g..g}it log --output=x -1; echo "'"'"'" #"' \
    'echo "$(/usr/bin/gi[!x] log --output=x -1)"' \
    'echo "$(/usr/bin/[!x]it log --output=x -1)"' \
    'echo "$(/usr/bin/[!x][!x][!x] log --output=x -1)"' \
    'echo "$(/usr/bin/g'"'"''"'"'[[:lower:]]'"'"''"'"'t log --output=x -1)"'; do
    assert_hook_refuses_naming "quoted substitution rejects names built by braces or globs" \
      "${quoted_command}" 'double-quoted substitution'
  done
  # An extended glob builds a name too, and the name check does not see it
  # behind the substitution's own `(`. One row for each operator.
  # shellcheck disable=SC2016
  # Only `!(` reaches the double-quoted-substitution rule; the other four are
  # refused first, as a command name built by a glob, so they are asserted
  # without naming which message carries the refusal.
  for operator in '@' '+' '!' '?' '*'; do
    wanted='blocked:'
    [[ "${operator}" == '!' ]] && wanted='double-quoted substitution'
    assert_hook_refuses_naming "quoted substitution rejects an extended glob: ${operator}(" \
      $'shopt -s extglob\necho "$(g'"${operator}"'(i)t log --output=x -1)"' "${wanted}"
  done
  # A second substitution is another expansion, in either spelling.
  # shellcheck disable=SC2016
  for quoted_command in \
    'echo "`true`" "`true`"' \
    'echo "$(true)" "`true`"'; do
    assert_hook_refuses_naming "a second substitution is refused beside a quoted one" \
      "${quoted_command}" 'double-quoted substitution'
  done
  # shellcheck disable=SC2016
  for quoted_command in \
    'echo "$(date)"' \
    'echo "`date`"' \
    'echo "[$(date)]"' \
    'echo "[`date`] {done}"' \
    'echo "$(date) MANPATH HOMEBREW .env -n"' \
    'echo "$(date) ready?"' \
    'echo "$(date)"; ls *.md' \
    'echo "$((1+1)) (done)"' \
    'echo "$(date)"; env printenv' \
    'echo "$(date)"; env'; do
    assert_hook_permits "a quoted substitution without a protected command remains allowed: ${quoted_command}" \
      "${quoted_command}"
  done

  # The settings pass at the end of the hook: the spellings the shared corpus
  # has no row for. Dropping any one of the branches they reach leaves every
  # corpus row passing.
  # shellcheck disable=SC2016,SC1003 # the expansions and backslashes are spellings handed to the hook, not run here
  for settings_command in \
    ': $[ GIT_CONFIG_COUNT = 0 ]; git log -p' \
    '! unset GIT_CONFIG_COUNT; git log -p' \
    '((i=1,(j=2),(k=3),PATH=4)); git log -1' \
    '/bin/env -i git log -p' \
    '/usr/bin/env -i git log -p' \
    'HOME+=p; git log -p' \
    'HOME[0]=p; git log -p' \
    'builtin export -n GIT_CONFIG_COUNT; git log -p' \
    'builtin read -r HOME < f; git log -1' \
    'command -p unset GIT_CONFIG_COUNT; git log -p' \
    'command read -r HOME < f; git log -1' \
    'declare -n r=GIT_CONFIG_COUNT; r=0; git log -p' \
    'declare -i n; for n in HOME=1; do git log -p; done' \
    'declare -i n; printf -v n 1; git log -p' \
    'declare -i n; printf -vn 1; git log -p' \
    'declare -i n; read -r n < f; git log -p' \
    'declare -n r; r=HOME; r=7; git log -p' \
    'exec {XDG_CONFIG_HOME}>/dev/null; git log -p' \
    'exec {GIT_CONFIG_COUNT}>/dev/null; git log -p' \
    'typeset -i n=XDG_CONFIG_HOME=1; git log -p' \
    'x=abc; y=${x:1:PATH=2}; git log -1' \
    'x=abc; y="${x:'"'"'HOME'"'"'=1}"; git log -p' \
    'a=(x); y=${a[0]:HOME=1}; git log -p' \
    '[[ 1 -lt GIT_CONFIG_COUNT=0 ]]; git log -p' \
    '[[ 1 -ne HOME=1 ]]; git log -p' \
    '[[ 1 -le HOME=1 ]]; git log -p' \
    '[[ 1 -gt HOME=1 ]]; git log -p' \
    'declare -i n; declare n=HOME=1; git log -p' \
    'x=abc; echo ${x:${#x}:HOME=1}; git log -p' \
    'x=abc; echo ${x:${y:-1}:HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo }|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:`echo }|wc -l`:HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo "}"|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo '"'"'}'"'"'|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo \}|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:$( (true); echo }|wc -l):HOME=1}; git log -p' \
    'a=(1 2); echo ${a[a[0]]:HOME=1}; git log -p' \
    'a=(1 2); echo ${a[a[0]]:0:HOME=1}; git log -p' \
    'a=(1 2); echo ${a[$(echo $'"'"'0'"'"')]:HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo \)}|wc -c):HOME=1}; git log -p' \
    'a=(1 2); echo ${a[$(echo '"'"']'"'"'|wc -l)]:HOME=1}; git log -p' \
    'declare -ia b a; : ${a[b[0]]:=HOME=1}; git log -p' \
    'x=abc; echo ${x:$(case a in a) echo };; esac|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:$(echo $'"'"'\'"'"')}'"'"'|wc -l):HOME=1}; git log -p' \
    $'x=abc; echo ${x:$(echo 1 # )}\n):HOME=1}; git log -p' \
    'x=abc; echo ${x:`echo 1 #'"'"'`+$(echo '"'"'}'"'"')0:HOME=1}; git log -p' \
    $'declare -i a; a=( # )\nx=HOME=1 ); git log -p' \
    $'declare -i a; a=(# )\nx=HOME=1 ); git log -p' \
    $'x=abc; echo ${x:$(cat <<E|wc -l\n)}\nE\n):HOME=1}; git log -p' \
    $'x=abc; echo ${x:$(ca\\\nse a in a) echo };; esac|wc -l):HOME=1}; git log -p' \
    'x=abc; echo ${x:${ case a in a) echo };; esac; }:HOME=1}; git log -p' \
    'declare -i n; echo ${n:=HOME=1}; git log -p' \
    'declare -i n; echo ${n=HOME=1}; git log -p' \
    'a=(1 2); echo ${a[HOME=1]}; git log -p' \
    'a=(1 2); echo ${a[ PATH = 1 ]}; git log -1' \
    'a[HOME=1]=x; git log -p' \
    'a+=1; b[PATH=1]+=x; git log -p' \
    'declare -i n; n=$((0)),HOME=1; git log -p' \
    'declare -i n=$((0)),HOME=1; git log -p' \
    'declare -i n; n=$(echo 0),HOME=1; git log -p' \
    'declare -i n; n[0]=$((0)),HOME=1; git log -p' \
    'declare -i n; n+=$((0)),HOME=1; git log -p' \
    'declare -i n=$(echo "0 1"; echo 2),HOME=1; git log -p' \
    'declare -i n=$(echo HOME=1); git log -p' \
    "declare -i n; n='0 + 0',HOME=1; git log -p" \
    'declare -i n; n="0 + 0",HOME=1; git log -p' \
    "declare -i n; n=\$((0))'a b c d e',HOME=1; git log -p" \
    'declare -i n; n=$((0))"a b c d e",HOME=1; git log -p' \
    'a=(1 2); echo ${a[HOME=1:0}; git log -p' \
    "declare -i 'n'=HOME=1; git log -p" \
    'declare -i "n"=HOME=1; git log -p' \
    "declare -i n''=HOME=1; git log -p" \
    'declare -i n\=HOME=1; git log -p' \
    "declare -i n; 'n'=HOME=1; git log -p" \
    'declare -i n; "n"=HOME=1; git log -p' \
    "declare -i n; n''=HOME=1; git log -p" \
    'declare -i n; n\=HOME=1; git log -p' \
    "declare -i n; declare 'n'=HOME=1; git log -p" \
    'declare -i n; n=${x:- 0},HOME=1; git log -p' \
    'declare -i n=${x:- 0},HOME=1; git log -p' \
    'declare -i n; n=${x:-a b},HOME=1; git log -p' \
    'declare -i n; n=${ : }; echo 0; },HOME=1; git log -p' \
    'declare -i n=${ : }; echo 0; },HOME=1; git log -p' \
    'declare -i n; n=${| : }; REPLY=0; },HOME=1; git log -p' \
    'declare -i a; a=(x=HOME=1); git log -p' \
    'declare -i a; a+=(1 x=HOME=1); git log -p' \
    'declare -ia a=(x=HOME=1); git log -p' \
    'declare HOME=x; git log -p' \
    'declare PATH+=x; git log -p' \
    'declare PATH[0]=x; git log -p' \
    'declare XDG_CONFIG_HOME=x; git log -p' \
    'echo "$(( GIT_CONFIG_COUNT = 0 ))"; git log -p' \
    'env --argv0=x -u GIT_CONFIG_COUNT git log -p' \
    'env --c /tmp -i git log -p' \
    'env --i git log -p' \
    'env --split '"'"'-i ls'"'"'' \
    'env --u=GIT_CONFIG_COUNT git log -p' \
    'env --unset FOO -i git log -p' \
    'env -uGIT_CONFIG_COUNT git log -p' \
    'env GIT_CONFIG_COUNT=0 make' \
    'eval '"'"'unset GIT_CONFIG_COUNT'"'"'; git log -p' \
    'eval unset GIT_CONFIG_COUNT; git log -p' \
    'export -fn GIT_CONFIG_COUNT; git log -p' \
    'flock /tmp/l env -i git log -p' \
    'getopts x PATH; git log -1' \
    'for i in 1; do HOME=p; git log -1; done' \
    'if HOME=p; then git log -1; fi' \
    'if false; then true; elif HOME=p; then git log -1; fi' \
    'if false; then true; else HOME=p; git log -1; fi' \
    'if true; then HOME=p; git log -1; fi' \
    'let '"'"'i = HOME = 1'"'"'; git log -1' \
    'printf -v PATH[0] x; git log -p' \
    'printf -vGIT_CONFIG_COUNT 0; git log -p' \
    'read -raGIT_CONFIG_COUNT < f; git log -p' \
    'readarray -t PATH < f; git log -1' \
    'select GIT_CONFIG_COUNT in 0; do git log -p; done' \
    'time HOME=p; git log -1' \
    'timeout 5s unset GIT_CONFIG_COUNT' \
    'until ! HOME=p; do git log -1; done' \
    'wait -p GIT_CONFIG_COUNT; git log -p' \
    'watch declare +x GIT_CONFIG_COUNT' \
    'watch exec -c git log -p' \
    'watch export -n GIT_CONFIG_COUNT' \
    'watch local +x GIT_CONFIG_COUNT' \
    'watch readonly GIT_CONFIG_COUNT=0' \
    'watch typeset +x GIT_CONFIG_COUNT' \
    'while HOME=p; do git log -1; done' \
    '{ HOME=p; }; git log -1'; do
    assert_hook_refuses_naming "the hook refuses taking or overwriting git's settings environment: ${settings_command}" \
      "${settings_command}" 'settings environment'
  done
  assert_hook_refuses_naming "the hook refuses the joined spelling of --shallow-file" \
    'git --shallow-file=.env log -1' '--shallow-file'
  # A name that only looks like a guarded one, a command that only prints or
  # matches the words, and a wrapper option that changes nothing stay unprompted.
  # shellcheck disable=SC2016 # the expansions are spellings handed to the hook, not run here
  for settings_command in \
    '(( MYPATH = 1 )); git log -1' \
    '(( PATHS = 1 )); git log -1' \
    '(( i = (1) )); echo HOME; git log -1' \
    'MYPATH=x; git log -1' \
    'declare +x FOO; git log -1' \
    'declare -n r=FOO; git log -1' \
    'declare -i n; n=5; git log -1' \
    'declare -i n=MYHOME=1; git log -1' \
    'declare -i n=$((1+1)); git log -1' \
    'declare -i n; n=${x:- 0},1; echo HOME; git log -1' \
    "declare -i 'n'=5; git log -1" \
    'echo [PATH=1]=x; git log -1' \
    "declare -i n='5'; echo HOME; git log -1" \
    'echo a[HOME]; git log -1' \
    'declare -i n; n=$(wc -l <f),1; git log -1' \
    'declare -i n; n=$(echo 0) ; echo HOME; git log -1' \
    'n=$((0)),HOME=1; git log -1' \
    'a=(1 2); echo ${a[1]} ${a[a[0]]}; a[2]=3; git log -1' \
    'exec {fd}<f; git log -1' \
    'x=abc; y=${x: -1}; git log -1' \
    'y=${HOME:0:1}; git log -1' \
    'y=${XDG_CONFIG_HOME:-$HOME/.config}; git log -1' \
    'y=${PATH:+x}; git log -1' \
    '[[ 1 -eq 1 ]]; git log -1' \
    'ls -lt HOME; git log -1' \
    'for x in HOME; do git log -1; done' \
    'declare x=HOME; git log -1' \
    'declare -i n; for n in 1 2; do git log -1; done' \
    'x=abc; y=${x:${#x}}; echo HOME; git log -1' \
    'x=abc; y=${x:"1"}${x:\1}; echo HOME; git log -1' \
    'x=abc; y=${x:(1)}; echo HOME; git log -1' \
    'x=abc; y=${x:'"'"'('"'"'}; echo HOME; git log -1' \
    'x=abc; y=${x:"'"'"'"}; echo HOME; git log -1' \
    'x=abc; y=${x:"("}; echo HOME; git log -1' \
    'x=abc; y=${x:$(echo 1)}; echo HOME; git log -1' \
    'y=${a[b[0]]}; echo HOME; git log -1' \
    'y=${a[b[0]]:1}; echo HOME; git log -1' \
    'y=${a[@]:1}; echo HOME; git log -1' \
    'x=abc; y=${x:$(echo a#b)}; echo HOME; git log -1' \
    'x=abc; y=${x:$(echo "# case <<")}; echo HOME; git log -1' \
    'x=abc; y=${x:1<<2}; echo HOME; git log -1' \
    'declare -i n; echo ${n:=5}; echo HOME; git log -1' \
    'declare -i a; a=(1 2); echo HOME; git log -1' \
    'y=${z:=HOME}; git log -1' \
    'a=(HOME); git log -1' \
    'ls > "[["; ls -lt HOME; git log -1' \
    'echo x:HOME; git log -1' \
    'declare -p GIT_CONFIG_COUNT; git log -1' \
    'declare MYPATH=x; git log -1' \
    'echo env -u GIT_CONFIG_COUNT; git log -1' \
    'eval '"'"'echo hi'"'"'; git log -1' \
    'getopts x FOO; git log -1' \
    'echo git ls-files; env -v FOO=1 ls' \
    'egrep unset GIT_CONFIG_COUNT; git log -1' \
    'env --argv0 name git log -1' \
    'env -Ci ls' \
    'env -u FOO ls --ignore-environment' \
    'fgrep unset GIT_CONFIG_COUNT; git log -1' \
    'git grep unset GIT_CONFIG_COUNT' \
    'grep -n unset GIT_CONFIG_COUNT; git log -1' \
    'let HOMES=1; git log -1' \
    'let MYPATH=1; git log -1' \
    'let PATHS=1; git log -1' \
    'read -r MYPATH < f; git log -1' \
    'read -r PATHS < f; git log -1' \
    'wait -p FOO; git log -1'; do
    assert_hook_permits "a command that leaves git's settings environment alone is unprompted: ${settings_command}" \
      "${settings_command}"
  done
  # env -C starts the command it runs in another directory, the wrapper's
  # spelling of `cd DIR &&` and `git -C DIR`: every operand check resolves
  # against the checkout, so `env -C /tmp git diff -- x .env` printed
  # /tmp/.env. Every spelling GNU env reads as -C is refused in front of git
  # or an allow-listed command, wherever it points.
  for chdir_command in \
    'env -C /tmp git diff -- x .env' \
    'env -C/tmp git diff -- x .env' \
    'env --chdir=/tmp git diff -- x .env' \
    'env --chdir /tmp git diff -- x .env' \
    'env --ch=/tmp git log -1' \
    'env --c /tmp git log -1' \
    'env -0C /tmp git log -1' \
    'env -vC /tmp git log -1' \
    'env -C . git log -1' \
    'timeout 5 env -C /tmp git diff -- x .env' \
    'git status; env -C /tmp git log -p -1' \
    'env -C /tmp bash -n tests/run-tests.sh' \
    'env -C /tmp shellcheck tests/run-tests.sh'; do
    assert_hook_refuses_naming "the hook refuses env -C in front of git or an allow-listed command: ${chdir_command}" \
      "${chdir_command}" 'env -C / --chdir'
  done
  # env -C in front of a command nothing here covers, a git command after it
  # (env -C moves only the command it starts, so the mark must not carry over
  # to the next one), a -u whose value is the letter C, and the words as data
  # are left alone.
  for chdir_command in \
    'env -C /tmp ls' \
    'env -C /tmp ls; git log -1' \
    'env -C /tmp ls && git status' \
    'env -C /tmp ls | git log -1' \
    'env -uC git log -1' \
    'echo env -C /tmp; git log -1' \
    'git log --grep=chdir -1'; do
    assert_hook_permits "an env option that moves nothing this gate covers is unprompted: ${chdir_command}" \
      "${chdir_command}"
  done
  # flock, watch, setsid, ionice, chrt, taskset and unshare run the words
  # after their own options, but the name scan does not step over them, so a
  # cd that leaves the checkout, or env -C behind one of them, let git run
  # outside it: `cd /tmp && flock /tmp/l git diff -- x .env` printed
  # /tmp/.env (#748). Any `git` word in the command now counts.
  for chdir_command in \
    'cd /tmp && flock /tmp/l git diff -- x .env' \
    'cd /tmp && watch -n1 git diff -- x .env' \
    'cd /tmp && setsid git diff -- x .env' \
    'cd /tmp && ionice -c3 git diff -- x .env' \
    'cd /tmp && chrt -o 0 git diff -- x .env' \
    'cd /tmp && taskset 1 git diff -- x .env' \
    'cd /tmp && unshare git diff -- x .env' \
    'pushd /tmp && flock /tmp/l git log -p -1' \
    'flock /tmp/l env -C /tmp git diff -- x .env' \
    'watch -n1 env --ch /tmp git log -1' \
    'setsid env -C /tmp git diff -- x .env' \
    'ionice -c3 env -C/tmp git log -1' \
    'chrt -o 0 env -0C /tmp git log -1' \
    'taskset 1 env --chdir=/tmp git diff -- x .env' \
    'unshare -r env --chdir /tmp git log -1' \
    'nice flock /tmp/l env -C /tmp git log -1'; do
    assert_hook_refuses_naming "the hook refuses a directory change before git behind a program it does not step over: ${chdir_command}" \
      "${chdir_command}" 'env -C / --chdir'
  done
  # eval runs its operands in this shell, so a `cd`, `pushd` or `popd` inside
  # the quoted string leaves the checkout as a typed one does, while the words
  # of the string hold only `eval` and one operand: `eval 'cd /tmp'; git diff
  # -- x .env` printed /tmp/.env. The operands are read as commands of their
  # own, and a change that may leave the checkout refuses the git or
  # allow-listed command after it.
  # shellcheck disable=SC2016 # literal shell text: the `$(` is not to expand
  for chdir_command in \
    "eval 'cd /tmp'; git diff -- x .env" \
    "eval 'cd /tmp' && git diff -- x .env" \
    "eval 'cd ..'; git diff --stat" \
    "eval 'pushd /tmp'; git log -1" \
    "eval 'popd'; git log -1" \
    "eval 'command cd /tmp'; git log -1" \
    "eval 'builtin cd /tmp'; git log -1" \
    "eval 'echo hi; cd /tmp'; git log -1" \
    "eval '{ cd /tmp; }'; git log -1" \
    "eval 'cd tests; cd /tmp'; git log -1" \
    'eval cd /tmp; git log -1' \
    "eval 'if true; then cd /tmp; fi'; git diff -- x .env" \
    "eval 'while true; do cd /tmp; done'; git log -1" \
    "eval '! cd /tmp'; git diff -- x .env" \
    "eval 'time cd /tmp'; git log -1" \
    "eval 'x=1 cd /tmp'; git diff -- x .env" \
    "eval 'x=1 y=2 pushd /tmp'; git log -1" \
    "eval \"eval 'cd /tmp'\"; git diff -- x .env" \
    "eval 'eval eval cd /tmp'; git log -1" \
    "eval 'c\"d\" /tmp'; git log -1" \
    "eval 'c\\d /tmp'; git log -1" \
    "eval echo; eval 'cd /tmp'; git log -1" \
    'eval cd /tmp $(true); git log -1' \
    'eval cd /tmp $(echo $(true)); git log -1' \
    'eval $(true) cd /tmp; git log -1' \
    'eval $(true) pushd /tmp; git log -1' \
    "eval 'x=\"a b\" cd /tmp'; git log -1" \
    "eval 'x=\"a b\" y='\\''c d'\\'' pushd /tmp'; git log -1" \
    "eval 'time -p cd /tmp'; git log -1" \
    "eval 'time -p -- cd /tmp'; git log -1" \
    "eval 'command -p cd /tmp'; git log -1" \
    "eval 'builtin -- cd /tmp'; git log -1" \
    "eval -- 'cd /tmp'; git diff -- x .env" \
    "eval -- cd /tmp; git log -1" \
    "eval 'echo hi
cd /tmp'; git log -1" \
    "eval 'echo hi; \\
cd /tmp'; git log -1" \
    "eval \$'cd /tmp'; git log -1" \
    "eval \$'echo\\ncd /tmp'; git log -1" \
    "eval \$'\\x63d /tmp'; git log -1" \
    "eval '! command -p cd /tmp'; git log -1" \
    "eval 'cd \\\"tests'; git log -1" \
    "eval \"eval \\\$'cd /tmp'\"; git log -1" \
    "eval 'cd tests; ln -s / t'; cd t; git log -1" \
    "eval '{cd,/tmp}'; git diff -- x .env" \
    "eval \$\"cd /tmp\"; git diff -- x .env" \
    "eval 'echo hi; \$\"cd\" /tmp'; git log -1" \
    "eval 'x=cd; \$x /tmp'; git log -1" \
    "eval 'x=cd; \${x} /tmp'; git log -1" \
    "eval 'command \$x /tmp'; git log -1" \
    "eval '\`echo cd\` /tmp'; git log -1" \
    "eval 'c{d,d} /tmp'; git log -1" \
    "eval '{cd,/tmp}'; git log -1" \
    "eval 'c? /tmp'; git log -1" \
    "eval '/tmp/../bin/c[d] /tmp'; git log -1" \
    "eval 'echo hi; \$(printf cd) /tmp'; git log -1" \
    "eval \$(printf 'cd /tmp'); git log -1" \
    "eval echo \$(printf x); git log -1" \
    "eval \`printf 'cd /tmp'\`; git log -1" \
    "eval echo \`printf x\`; git log -1" \
    "eval '>/dev/null cd /tmp'; git diff -- x .env" \
    "eval '> /dev/null cd /tmp'; git log -1" \
    "eval '2>/dev/null cd /tmp'; git log -1" \
    "eval 'command >/dev/null cd /tmp'; git log -1" \
    "eval '2>&1 cd /tmp'; git diff -- x .env" \
    "eval '>& /dev/null cd /tmp'; git log -1" \
    "eval '>| /dev/null cd /tmp'; git log -1" \
    "eval '<&0 cd /tmp'; git log -1" \
    "eval 'echo hi 2>&1; cd /tmp'; git log -1" \
    "eval 'echo hi >/dev/null && cd /tmp'; git log -1" \
    "eval 'echo hi&& cd /tmp'; git log -1" \
    "eval 'echo&&cd /tmp'; git log -1" \
    "eval 'cd /tmp&& true'; git log -1"; do
    assert_hook_refuses_naming "the hook refuses git after a directory change made inside eval: ${chdir_command}" \
      "${chdir_command}" 'blocked: a directory change'
  done
  # A typed cd whose target a substitution builds is read where the
  # substitution starts, not at the end of the command, and is refused as a
  # plain directory change: no eval built it.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for chdir_command in \
    'cd $(pwd) && git log -1' \
    'pushd $(pwd); git log -1'; do
    assert_hook_refuses_naming "the hook refuses git after a directory change to a built target: ${chdir_command}" \
      "${chdir_command}" 'blocked: a directory change'
  done
  # A change inside eval that stays in the checkout, one with no git or
  # allow-listed command after it, and an eval that changes nothing are left
  # alone.
  for chdir_command in \
    "eval 'cd tests'; git log -1" \
    "eval 'cd tests' && git status" \
    "eval 'cd /tmp'; ls" \
    "eval 'echo hi'; git log -1" \
    "eval 'echo cd /tmp'; git log -1" \
    "eval 'cd \"tests\"'; git log -1" \
    "eval 'if true; then cd tests; fi'; git log -1" \
    "eval 'x=1 cd tests'; git log -1" \
    "eval 'x=\"a b\" cd tests'; git log -1" \
    "eval 'time -p cd tests'; git log -1" \
    "eval -- 'cd tests'; git log -1" \
    "eval 'command -p cd tests'; git log -1" \
    "eval 'echo \"a; cd /tmp\"'; git log -1" \
    "eval 'echo '\\''a; cd /tmp'\\'''; git log -1" \
    "eval 'echo hi
cd tests'; git log -1" \
    "eval 'cd tests; cd tests'; git log -1" \
    "eval 'cd \"\$CLAUDE_PROJECT_DIR\"'; git log -1" \
    "eval 'c\"\\d\" /tmp'; git log -1" \
    "eval 'echo \\; cd /tmp'; git log -1" \
    "eval '\\  cd /tmp'; git log -1" \
    "eval 'x=1 -p cd /tmp'; git log -1" \
    "eval '[ -d tests ] && cd tests'; git log -1" \
    "eval '[[ -d tests ]] && cd tests'; git log -1" \
    "eval 'echo \$HOME'; git log -1" \
    "eval '{ cd tests; }'; git log -1" \
    "eval 'echo hi >/dev/null'; git log -1" \
    "eval '>/dev/null echo hi'; git log -1" \
    "eval '> /dev/null cd tests'; git log -1" \
    "eval '2>&1 cd tests'; git log -1" \
    "eval 'echo hi >&2'; git log -1" \
    "eval \$(printf 'cd /tmp'); ls" \
    "eval 'cd tests&& true'; git log -1"; do
    assert_hook_permits "a directory change inside eval that leaves nothing gated outside is unprompted: ${chdir_command}" \
      "${chdir_command}"
  done
  # env -C behind a program outside that list of seven got through, because
  # only those seven marked the env word after them: `prlimit --nofile=64 env
  # -C /tmp git diff -- x .env` printed /tmp/.env (#759). Any program in
  # front of env now counts.
  for chdir_command in \
    'prlimit --nofile=64 env -C /tmp git diff -- x .env' \
    'setpriv --reuid=1000 env -C /tmp git diff -- x .env' \
    'nsenter -t 1 -m env -C /tmp git diff -- x .env' \
    'runuser -u x -- env -C /tmp git diff -- x .env' \
    'strace -f env -C /tmp git diff -- x .env'; do
    assert_hook_refuses_naming "the hook refuses env -C before git behind any program: ${chdir_command}" \
      "${chdir_command}" 'env -C / --chdir'
  done
  # The same programs with nothing that moves git, an env option that is not
  # -C, git's own -C copy detection, unshare's own -C (a new cgroup
  # namespace, with no env before it), a cd that stays in the checkout, a
  # later command that only prints the words, and env -C in front of a
  # command nothing here covers are left alone.
  for chdir_command in \
    'unshare -C git log -1' \
    'flock /tmp/l true; echo env -C /tmp git log -1' \
    'printf %s env -C /tmp git log -1' \
    'prlimit --nofile=64 env -C /tmp ls' \
    'flock /tmp/l env true; echo -C git' \
    'flock /tmp/l git log -1' \
    'cd tests && flock /tmp/l git log -1' \
    'flock /tmp/l env git log -1' \
    'flock /tmp/l env -uC git log -1' \
    'setsid env -u FOO git status' \
    'flock /tmp/l env -C /tmp ls' \
    'flock /tmp/l git diff -C HEAD' \
    'git status; flock /tmp/l git log -1'; do
    assert_hook_permits "a program the hook does not step over, with nothing moving git, is unprompted: ${chdir_command}" \
      "${chdir_command}"
  done
  # The refusal quotes two commands as its examples. Each one must be a
  # command this hook refuses, quoted as the agent would type it.
  for example_command in \
    'cd /some/dir && git diff -- a.env b' \
    'env -C /some/dir git diff -- a.env b'; do
    assert_hook_refuses_naming "the directory-change refusal quotes its own example: ${example_command}" \
      "${example_command}" "\`${example_command}\`"
  done

  group "The session working directory and substitutions inside double quotes (#763)"

  # gate_from_dir DESCRIPTION WANT COMMAND SESSION_DIR [PROJECT_DIR]: runs the
  # hook with COMMAND and SESSION_DIR as the payload's cwd, the way Claude
  # Code reports where the Bash tool's shell is, and CLAUDE_PROJECT_DIR set
  # to PROJECT_DIR (unset when PROJECT_DIR is `-`). WANT is `allow` or the
  # text a refusal must name.
  gate_from_dir() {
    local description="$1" want="$2" command="$3" session_dir="$4" project_dir="${5:-${REPO_ROOT}}"
    local payload err rc
    payload="$(jq -nc --arg c "${command}" --arg d "${session_dir}" \
      '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}')"
    if [[ "${project_dir}" == - ]]; then
      err="$(printf '%s' "${payload}" | env -u CLAUDE_PROJECT_DIR bash "${REPO_ROOT}/.claude/hooks/gate-git-diff.sh" 2>&1 >/dev/null)"
    else
      err="$(printf '%s' "${payload}" | CLAUDE_PROJECT_DIR="${project_dir}" bash "${REPO_ROOT}/.claude/hooks/gate-git-diff.sh" 2>&1 >/dev/null)"
    fi
    rc=$?
    if [[ "${want}" == allow ]]; then
      ((rc == 0)) && [[ -z "${err}" ]] && pass "${description}" && return 0
    else
      ((rc == 2)) && [[ "${err}" == *"${want}"* ]] && pass "${description}" && return 0
    fi
    fail "${description}" "exit ${rc} with stderr '${err:-<none>}'; wanted ${want}"
  }

  session_outside="$(mktemp -d)"
  gate_from_dir "a call from the project root is read as before" \
    allow 'git status' "${REPO_ROOT}"
  gate_from_dir "a call from outside the checkout is refused" \
    'session working directory' 'git status' "${session_outside}"
  gate_from_dir "a call from a subdirectory of the checkout is refused" \
    'session working directory' 'git status' "${REPO_ROOT}/tests"
  # shellcheck disable=SC2016 # the literal recovery commands are the input
  for session_recovery in 'cd "$CLAUDE_PROJECT_DIR"' 'cd "${CLAUDE_PROJECT_DIR}"' \
    "cd ${REPO_ROOT}" "cd \"${REPO_ROOT}\""; do
    gate_from_dir "the cd back to the root is allowed from outside: ${session_recovery}" \
      allow "${session_recovery}" "${session_outside}"
  done
  gate_from_dir "a cd back to the root is allowed only as a command of its own" \
    'session working directory' "cd ${REPO_ROOT} && git status" "${session_outside}"
  gate_from_dir "a session directory that cannot be resolved is refused" \
    'cannot resolve the session working directory' 'git status' "${session_outside}/missing"
  # A deleted session directory must leave a way back, or every later call in
  # the session is refused.
  # shellcheck disable=SC2016 # the literal recovery commands are the input
  for session_recovery in 'cd "$CLAUDE_PROJECT_DIR"' 'cd "${CLAUDE_PROJECT_DIR}"' \
    "cd ${REPO_ROOT}" "cd \"${REPO_ROOT}\""; do
    gate_from_dir "the cd back to the root is allowed from a missing directory: ${session_recovery}" \
      allow "${session_recovery}" "${session_outside}/missing"
  done
  gate_from_dir "from a missing directory the cd back is allowed only as a command of its own" \
    'cannot resolve the session working directory' "cd ${REPO_ROOT} && git status" "${session_outside}/missing"
  gate_from_dir "a project directory that cannot be resolved is refused" \
    'cannot resolve the project directory' 'git status' "${REPO_ROOT}" "${session_outside}/missing"
  gate_from_dir "a hook run without CLAUDE_PROJECT_DIR has nothing to compare and reads as before" \
    allow 'git status' "${session_outside}" -
  rm -rf "${session_outside}"

  # A substitution inside double quotes is read as a command of its own, each
  # one, in both spellings. Every backtick starts a body, so a harmful pair
  # after a harmless one, or after a backtick that is text inside a quoted
  # `$(...)` (single-quoted or in a comment), is still read.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "$(git log --output=x -1)"' \
    'echo "$(git log -1)" "$(git log --output=x -1)"' \
    'echo "`git log --output=x -1`"' \
    'echo "`date`" "`git log --output=x -1`"' \
    'x="it is $(git diff /dev/null .env)"' \
    'n="$(grep -c '\''`'\'' README.md)"; v="`git log --output=x -1`"' \
    'echo "$(echo '\''`'\'')" "`git log --output=x -1`"' \
    $'echo "$(true # `\n)"; x="`git log --output=x -1`"' \
    'cd /tmp; echo "$(echo '\''`'\'')" "`git diff -- notes.txt .env`"'; do
    assert_hook_refuses_naming "a substitution inside double quotes is read: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  # Bash reads the body of a backtick substitution with each backslash-backtick
  # turned into a plain backtick, so `\`git ...\`` inside one runs git. The
  # body is read as bash runs it, and a backtick substitution nested in
  # another one is refused wherever it is written, at any depth.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "`echo \`git log --output=x -1\``"' \
    'echo "`git log \"--output=x\" -1`"' \
    'x="`echo \`git diff /dev/null .env\``"'; do
    assert_hook_refuses_naming "a nested or escaped quoted backtick body is read: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo `echo \`git log --output=x -1\``' \
    'echo "`echo \`echo \\\`git log --output=x -1\\\`\``"' \
    'echo `echo \`echo hi\``'; do
    assert_hook_refuses_naming "a backtick substitution nested in another is refused: ${quoted_command}" \
      "${quoted_command}" 'nested inside another one'
  done
  # Read alone, a body would lose the outer string's `cd` and export, so both
  # rules are applied to it. A quoted-delimiter here-document body may leave a
  # lone backtick after a double quote, which must not swallow the next pair.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'cd /tmp && x="$(git diff -- notes.txt .env)"' \
    'cd /tmp && echo "`git diff -- notes.txt .env`"' \
    'cd /tmp && x="$(git log -p -1)"' \
    'cd /tmp; echo "$(git diff)"' \
    'echo "`date`"; cd /tmp; x="$(git diff -- notes.txt .env)"'; do
    assert_hook_refuses_naming "a quoted substitution after a cd out of the checkout is refused: ${quoted_command}" \
      "${quoted_command}" 'blocked: a directory change'
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'export GIT_EXTERNAL_DIFF=./x && echo "$(git diff)"' \
    'echo "$(git diff)"; export GIT_EXTERNAL_DIFF=./x'; do
    assert_hook_refuses_naming "a quoted substitution in a string that exports is refused: ${quoted_command}" \
      "${quoted_command}" 'blocked: an export'
  done
  # Inside $'...' a backslash hides the next character, so an escaped
  # apostrophe does not end the string and hide what follows it (#779). A `'`
  # after an escaped `$`, after `$$` or after an ended $'...' opens a plain
  # quote, where a backslash is text.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    $'echo $\'\\\'\' ; git log --output=x -1' \
    $'echo $\'\\\'\' "$(git log --output=x -1)"' \
    $'echo \\$\'\\\'; git log --output=x -1' \
    $'echo $$\'\\\'; git log --output=x -1' \
    $'echo $\'a\' \'\\\'; git log --output=x -1'; do
    assert_hook_refuses_naming "an ANSI-C quoted string is read as bash reads it: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  assert_hook_refuses_naming "a lone backtick in a here-document body does not hide a later quoted pair" \
    $'cat <<\'EOF\'\nsay "`\nEOF\nx="`git log --output=x -1`"' 'blocked:'
  # A `"` inside a quoted body closes the outer quotes for the walk, which
  # must not hide a later command or substitution. The last three also hold a
  # backtick that closes a pair, or seems to (one in a here-document body):
  # the "body" it starts is outer text and must not be the one taken out.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "$(grep -c '\''"'\'' README.md)" "$(git diff /dev/null .env)"' \
    'echo "$(grep -c '\''"'\'' README.md)"; git diff /dev/null .env' \
    'echo "$(echo "it'\''s")" "$(git diff /dev/null .env)"' \
    'echo "`grep -c '\''"'\'' README.md`" "$(git diff /dev/null .env)"' \
    'echo "$(grep -c '\''"'\'' a)" "$(grep -c '\''"'\'' b)" "$(git diff /dev/null .env)"' \
    'echo "$(grep -c '\''"'\'' a)"; git log --output=x -1' \
    'echo "`date`" "$(grep -c '\''"'\'' f)" "$(git diff /dev/null .env)" "`date`"' \
    'echo "`date`" "`grep -c '\''"'\'' f`" "$(git diff /dev/null .env)"' \
    $'cat <<\'EOF\'\nsay "`\nEOF\necho "$(date)" "`grep -c \'"\' f`" "$(git diff /dev/null .env)"'; do
    assert_hook_refuses_naming "a quote mark inside a quoted substitution hides nothing later: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "$(grep -c '\''"'\'' README.md)"' \
    'echo \`x' \
    'echo `echo a\ b`'; do
    assert_hook_permits "a quote mark inside a harmless quoted substitution is allowed: ${quoted_command}" \
      "${quoted_command}"
  done
  # A quoted substitution in a string that also names git is refused whole,
  # whether or not the substitution is what runs git: the double-quoted
  # substitution rule reads the string as one and does not tell the two apart.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "$(basename "$PWD")" "$(git log -1)"' \
    'echo "`grep -c '\''"'\'' README.md`" "`git log -1`"' \
    'echo "`echo \"hi\"`" "`git log -1`"' \
    'echo "`echo \"; git log --output=x -1; echo \"`"' \
    $'cat <<\'EOF\'\nsay "`\nEOF\necho "x `date`" \'; git diff /dev/null .env\''; do
    assert_hook_refuses_naming "a quote mark inside a quoted substitution is refused when the string names git: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  quoted_rest='git log --output=x -1' \
    assert_hook_permits "an inherited quoted_rest variable is not read as a command" 'git status'
  # A string with a double-quoted substitution that names a gated command is
  # refused whole (see the conservative refusal at the end of the hook), even
  # where the quoted `$(` or backtick starts nothing that runs git and the
  # gated name sits in single-quoted text, a commit message or a
  # here-document body. A pull request body written as a here-document is
  # refused too when it names git; one that names no gated command is left
  # alone.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "$(git log -1)" && cd /tmp' \
    'cd tests && echo "$(git log -1)"' \
    'echo "$(git log -1)" '\''$(git log --output=x -1)'\''' \
    'echo "`date`" "`git log -1`"' \
    'echo "built `date`"; git commit -m "docs: explain why git log --output=x is refused"' \
    'echo "`date`"; echo "never run git diff /dev/null .env"' \
    'echo "`git log -1`" '\''`git log --output=x -1`'\''' \
    $'gh pr create --title t --body "$(cat <<\'EOF\'\nit\'s done, see `notes` (here)\nEOF\n)"'; do
    assert_hook_refuses_naming "a quoted substitution in a string that names git is refused: ${quoted_command}" \
      "${quoted_command}" 'blocked:'
  done
  # shellcheck disable=SC2016 # literal shell text: the escaped $( must reach the hook unexpanded
  assert_hook_permits "an escaped substitution inside double quotes runs nothing and is allowed" \
    'echo "price: \$(git log --output=x -1)"'

  # The reader's own refusal reasons. The conservative refusal at the end of
  # the hook refuses every string below anyway, so `blocked:` alone cannot
  # tell whether the reader ran; each row names the reason only the reader
  # gives. A quoted backtick body is read as bash runs it, `\"` included.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  assert_hook_refuses_naming "a quoted backtick body is read with its escaped quote marks unescaped" \
    'echo "`git log \"--output=x\" -1`"' 'blocked: git --output=FILE'
  # The quote marks matter there only once they hold text the body reads
  # differently: with `\"` left as typed, the apostrophe of `it's` opens a
  # quote that hides `--output=x` inside one word, and only the conservative
  # refusal names the string.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  assert_hook_refuses_naming "a quoted backtick body's unescaped quote marks hold an apostrophe" \
    'echo "`git log \"it'"'"'s\" --output=x \"it'"'"'s\"`"' 'blocked: git --output=FILE'
  # A body holding a `"` is taken out of the string, exactly its own span in
  # either spelling, and the string around it is read again.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "`grep -c '\''"'\'' f`"; git diff /dev/null .env' \
    'echo "$(grep -c '\''"'\'' f)"; git diff /dev/null .env'; do
    assert_hook_refuses_naming "the string around a quoted body holding a quote mark is read: ${quoted_command}" \
      "${quoted_command}" 'blocked: this git diff would compare paths as plain files'
  done
  # The first such body is the one taken out, not a later one the walk saw
  # after the first had thrown its quoting off: here that later "body" holds
  # the git command, and the cd before it is outer text.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  assert_hook_refuses_naming "the first quoted body holding a quote mark is the one taken out" \
    'echo "$(grep -c '\''"'\'' f) '\''"; cd /tmp; echo `date "x"; git diff -- notes.txt .env`' \
    'blocked: a directory change'
  # Outer text is never taken out as a body: not after a closing backtick,
  # and not a body running past the end of the here-document it starts in.
  # Taken out, either one would expose the single-quoted git text below as a
  # command; left in, only the conservative refusal names the string.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for quoted_command in \
    'echo "`date`" '\''`x`"; git log --output=x -1'\''' \
    $'cat <<\'EOF\'\nsay "`\nEOF\necho \'"`; git log --output=x -1\''; do
    assert_hook_refuses_naming "outer text is not taken out as a quoted body: ${quoted_command}" \
      "${quoted_command}" 'a double-quoted substitution cannot be checked reliably'
  done

  # A redirection written after a group, on a call of a shell function, or
  # by an exec that keeps the shell reaches git or an allow-listed command
  # inside, as the same redirection written on that command does. Bash
  # applies it to every command the group or the function's body runs, and
  # an exec's file is inherited by every later command. The text an eval
  # runs is read in its place, and a `function NAME` header no longer hides
  # the body's first word. A here-document line that is only a brace closes
  # nothing, so the group around it still ends at the real one. After
  # coproc, a NAME is any word before a compound command (bash expands it), a
  # reserved word opens its group, and a function name followed by anything
  # else is a call; a closer reaches past a group still open inside it to its
  # own.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for grouped_command in \
    '{ git diff HEAD; } >cosign.pub' \
    '( git diff HEAD ) >>.env' \
    'if true; then git diff HEAD; fi >.env' \
    'for i in 1; do git diff HEAD; done >.env' \
    'while true; do git log -1; done >.env' \
    'until false; do git diff HEAD; done >.env' \
    'select x in a; do git diff HEAD; done >.env' \
    'for ((i = 0; i != 1; i++)); do git diff HEAD; done >.env' \
    'for ((i = 0; i != 1; i++)) { git diff HEAD; } >.env' \
    'echo $( ( git diff HEAD ) >.env )' \
    'case x in x) git diff HEAD;; esac >.env' \
    'coproc { git diff HEAD; } >.env' \
    'coproc NAME { git diff HEAD; } >.env' \
    'time -p { git diff HEAD; } >.env' \
    '{ { git diff HEAD; }; } >.env' \
    '{ echo $(git log -1); } >.env' \
    '(shellcheck tests/run-tests.sh) >cosign.pub' \
    'f() { git diff HEAD; }; f >.env' \
    'function f { git diff HEAD; }; f >.env' \
    'function f() { git diff HEAD; }; f >.env' \
    'f() ( git diff HEAD ); f >.env' \
    'f() if true; then git diff HEAD; fi; f >.env' \
    'f() { g; }; g() { git diff HEAD; }; f >.env' \
    'f() { git diff HEAD; }; >.env f' \
    'f() { git diff HEAD; }; { f; } >.env' \
    'f() { shellcheck tests/run-tests.sh; }; f >cosign.pub' \
    "coproc 'N' { git diff HEAD; } >.env" \
    'coproc ( ( git diff HEAD ) ) >.env' \
    'coproc if true; then git diff HEAD; fi >.env' \
    'f() { git diff HEAD; }; { coproc f; } >.env' \
    'f() { git diff HEAD; }; coproc f x >.env' \
    'f() { git diff HEAD; }; >.env coproc f' \
    '{ git diff HEAD; ( echo hi; } >.env' \
    $'{ git log -1; cat <<\'EOF\'\n}\nEOF\n} >out'; do
    assert_hook_refuses_naming "a write after a group or a call is charged to the command inside: ${grouped_command}" \
      "${grouped_command}" 'ends a group holding git or an allow-listed command'
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for grouped_command in \
    '{ git log --stdin; } <.env' \
    '( git log --stdin ) <cosign.key' \
    'if true; then git log --stdin; fi <.env' \
    'coproc { git log --stdin; } <.env' \
    'f() { git log --stdin; }; f <.env' \
    'function f while true; do git log --stdin; done; f <.env' \
    'f() { git log --stdin; }; f <../x' \
    '{ shellcheck -; } <.env' \
    '( shellcheck - ) <cosign.key' \
    'if true; then shellcheck -; fi <.env' \
    'f() { shellcheck -; }; f <.env' \
    'f() { g; }; g() { shellcheck -; }; f <.env' \
    'function f { shellcheck -; }; f <.env' \
    '{ bash -n; } <.env' \
    'f() { bash -n; }; f <.env'; do
    assert_hook_refuses_naming "a read after a group or a call is held to the stdin rule of the command inside: ${grouped_command}" \
      "${grouped_command}" 'ends a group holding a git command'
  done
  # A callback that also leaves the checkout is named for its exec by the
  # reading of the callback's words: the reading of the callback in its place
  # meets the cd first and names that. A second mapfile, and a trap after a
  # mapfile, are each read as their own command.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for exec_command in \
    'exec <.env; git log --stdin' \
    'exec 0<.env; git log --stdin' \
    'exec 3<.env; git log --stdin <&3' \
    'exec <>.env; git log --stdin' \
    '{ exec <.env; git log --stdin; }' \
    'exec <.env; bash -c '\''git log --stdin'\''' \
    'trap '\''exec <.env'\'' DEBUG; git log --stdin' \
    'eval '\''exec <.env'\''; git log --stdin' \
    'mapfile -C '\''exec <.env'\'' -c 1 a <<<x; git log --stdin' \
    'readarray -tC '\''exec <.env'\'' -c 1 a <<<x; git log --stdin' \
    'mapfile -C '\''exec <.env; cd /tmp'\'' -c 1 a <<<x; git log --stdin' \
    'mapfile -t a <<<x; mapfile -C '\''exec <.env; cd /tmp'\'' -c 1 b <<<y; git log --stdin' \
    'mapfile -t a <<<x; trap '\''exec <.env'\'' DEBUG; git log --stdin' \
    'exec <.env; shellcheck -' \
    'exec 3<.env; shellcheck - <&3' \
    '{ exec <.env; shellcheck -; }' \
    'eval '\''exec <.env'\''; shellcheck -' \
    'exec <.env; bash -n'; do
    assert_hook_refuses_naming "an exec that opens a file for the shell is refused beside git, shellcheck or bash: ${exec_command}" \
      "${exec_command}" 'an exec in this string opens a file for reading'
  done
  # The same exec opening a file for writing: every later command of the
  # string writes into it, so `exec >.env; git diff HEAD` writes the diff into
  # .env as `git diff HEAD >.env` does (#837). Each of these exited 0 before.
  # An exec with a descriptor form first is still read to its write, and one
  # behind `command`, `builtin` or an assignment still names its command. A
  # callback that also leaves the checkout is named for its exec, and a C
  # inside a joined callback's text starts no second one.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for exec_command in \
    'exec >.env; git diff HEAD' \
    'exec >cosign.pub; git diff HEAD' \
    'exec 3>.env; git diff HEAD >&3' \
    'exec >>.env; git diff HEAD' \
    'exec >|.env; git diff HEAD' \
    'exec &>.env; git diff HEAD' \
    'exec 2>.env; git log -1' \
    'exec {fd}>.env; git log -1' \
    'exec 2>&1 >.env; git log -1' \
    '>.env exec; git diff HEAD' \
    'command exec >.env; git diff HEAD' \
    'builtin exec >.env; git diff HEAD' \
    'x=1 exec >.env; git diff HEAD' \
    '{ exec >.env; git diff HEAD; }' \
    'exec >cosign.pub; podman ps' \
    'trap '\''exec >.env'\'' DEBUG; git diff HEAD' \
    'trap '\''exec 3>.env'\'' DEBUG; git diff HEAD >&3' \
    'trap '\''echo hi; exec >cosign.pub'\'' DEBUG; git log -1' \
    'trap '\''exec 2>&1 >.env'\'' DEBUG; git log -1' \
    'mapfile -t -C '\''exec >.env;:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -tC '\''exec >.env;:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -C'\''exec >.env;:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -c 1 -C '\''exec 3>cosign.pub'\'' a <<<x; git diff HEAD >&3' \
    'readarray -C '\''true && exec >.env'\'' -c 1 a <<<x; git log -1' \
    'command mapfile -C '\''exec >.env'\'' -c 1 a <<<x; git log -1' \
    'builtin readarray -C '\''x=1 exec >.env'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''eval "exec >.env";:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -C '\''trap "exec >.env" DEBUG;:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -C '\''readarray -C "exec >.env;:" -c 1 b <<<y;:'\'' -c 1 a <<<x; git diff HEAD' \
    'mapfile -tC '\''eval "eval \"exec 3>cosign.pub\"";:'\'' -c 1 a <<<x; git diff HEAD >&3' \
    'command mapfile -C '\''eval "exec >.env"'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''exec >.env; cd /tmp'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C'\''exec >.env; echo Callback'\'' -c 1 a <<<x; git diff HEAD' \
    'eval '\''exec >.env'\''; git diff HEAD'; do
    assert_hook_refuses_naming "an exec that opens a file for writing is refused beside git or an allow-listed command: ${exec_command}" \
      "${exec_command}" 'an exec in this string opens a file for writing'
  done
  # /dev/null and the descriptor forms open no file, a word only spelled
  # exec names no exec, a write on another command stays that command's, and
  # a string that runs nothing gated is not read. A C in the array name is no
  # -C, and a -C after a command that is no mapfile, or a word only spelled
  # mapfile, takes no callback.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for exec_command in \
    'exec >/dev/null; git log -1' \
    'exec 2>/dev/null; git log -1' \
    'exec >&-; git log -1' \
    'exec >&2; git log -1' \
    'exec 3>&-; git log -1' \
    'exec 2>&1; echo hi >out; git log -1' \
    'echo hi >out; exec 2>&1; git log -1' \
    'trap '\''exec >/dev/null'\'' DEBUG; git log -1' \
    'trap '\''exec 2>&1'\'' DEBUG; git log -1' \
    'trap '\''exec >&-'\'' DEBUG; git log -1' \
    'mapfile -C '\''exec >/dev/null'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''exec >&2'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''eval "exec >/dev/null";:'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''trap "exec >&2" DEBUG;:'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''readarray -C "echo hi" -c 1 b <<<y;:'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''echo hi >out'\'' -c 1 a <<<x' \
    'mapfile -d C a <<<x; git log -1' \
    'mapfile -dC a <<<x; git log -1' \
    'mapfile -c 1 -- -C '\''exec >.env'\'' a <<<x; git log -1' \
    'mapfile -t a; echo '\''exec >.env'\''; git log -1' \
    'mapfile -C '\''exec >.env'\'' -c 1 a <<<x' \
    'mapfile <<<x; git log -1' \
    'mapfile -t '\''xCexec >.env'\'' <<<x; git log -1' \
    'echo -C '\''exec >.env'\''; git log -1' \
    'echo -C '\''exec <.env'\''; git log -1' \
    'echo mapfile -C '\'';exec >.env'\''; git log -1' \
    'trap '\''echo hi >out && exec 2>&1'\'' DEBUG; git log -1' \
    'trap '\''echo hi >out; exec 2>&1'\'' DEBUG; git log -1' \
    'trap '\''echo hi >out'\'' EXIT; git log -1' \
    'trap - DEBUG; echo '\''exec >out'\''; git log -1' \
    'echo '\''exec >out'\''; git log -1' \
    'echo trap '\''exec >out'\''; git log -1' \
    'echo exec >notes.txt; git log -1' \
    'podman exec ctr ls >out.txt' \
    'exec >out; ls'; do
    assert_hook_permits "an exec that opens no file for writing, or a string with nothing gated, is unprompted: ${exec_command}" \
      "${exec_command}"
  done
  # Exports the shared list has no row for (#848): allexport turned on by a
  # shell's own options in other spellings, and an export in the text an eval
  # or a trap runs in this shell. Each one hands git the program to run.
  for export_command in \
    'eval '\''export GIT_EXTERNAL_DIFF=/tmp/evil'\''; git diff HEAD' \
    'eval '\''export -f git'\''; git diff HEAD' \
    'eval '\''echo hi; export GIT_EXTERNAL_DIFF=/tmp/evil'\''; git diff HEAD' \
    'eval '\''if :; then export GIT_EXTERNAL_DIFF=/tmp/evil; fi'\''; git diff HEAD' \
    'eval '\''declare -gx GIT_EXTERNAL_DIFF=/tmp/evil'\''; git diff HEAD' \
    'eval '\''set -a'\''; GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD' \
    'eval '\''set -o allexport'\''; GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD' \
    'eval '\''shopt -so allexport'\''; GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD' \
    'eval export GIT_EXTERNAL_DIFF=/tmp/evil 2>/dev/null; git diff HEAD' \
    'trap '\''export GIT_EXTERNAL_DIFF=/tmp/evil'\'' DEBUG; git diff HEAD' \
    'trap '\''set -a'\'' DEBUG; GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD' \
    'builtin shopt -s -o allexport; GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD' \
    'git status --short; shopt -so allexport' \
    'bash --norc -ac '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    'bash --rcfile f -c -a '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    'bash -a 2>/dev/null -c '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    'env bash -ac '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    '/usr/bin/bash -euo pipefail -a -c '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    'eval '\''export -- GIT_EXTERNAL_DIFF=/tmp/evil'\''; git diff HEAD' \
    'eval '\''export -f -- git'\''; git diff HEAD' \
    $'trap \'\n set -e \\\n -a\n\' DEBUG; git diff HEAD' \
    $'bash -a <<\'EOF\'\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF' \
    $'bash -o allexport -s x <<EOF\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF' \
    'bash -a <<<'\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\''' \
    'echo '\''GIT_EXTERNAL_DIFF=/tmp/evil; git diff HEAD'\'' | bash -a' \
    $'env bash -a <<EOF\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF' \
    $'flock /tmp/l /bin/sh -a <<EOF\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF' \
    $'setsid bash -a <<EOF\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF' \
    $'find . -maxdepth 0 -exec bash -as \\; <<EOF\nGIT_EXTERNAL_DIFF=/tmp/evil\ngit diff HEAD\nEOF'; do
    assert_hook_refuses_naming "an export the word scan does not see is refused beside git: ${export_command}" \
      "${export_command}" 'an export in a string that also runs an allow-listed command'
  done
  # What exports nothing, only mentions a spelling, or runs nothing gated.
  for export_command in \
    'eval '\''echo export it'\''; git log -1' \
    'eval '\''export -p'\''; git log -1' \
    'eval '\''export -n FOO'\''; git log -1' \
    $'trap \'\n set +e\n podman ps -a\n\' EXIT; git status --short' \
    $'eval \'set\n ls -a\'; git log -1' \
    $'eval \'declare y\n ls -x\'; git log -1' \
    $'eval \'shopt -s extglob\n echo allexport\'; git log -1' \
    $'eval \'export\n ls\'; git log -1' \
    $'bash <<\'EOF\'\ngit log -1\nEOF' \
    $'bash -a x.sh <<\'EOF\'\ngit log -1\nEOF' \
    $'bash -a <<\'EOF\'\nls\nEOF' \
    'eval '\''echo hi'\''; echo export it; git log -1' \
    'eval '\''export FOO=1'\''; ls' \
    'trap '\''set +a'\'' EXIT; git log -1' \
    'trap '\''rm -f x'\'' EXIT; git log -1' \
    'echo '\''set -a'\''; git log -1' \
    'echo eval '\''export FOO=1'\''; git log -1' \
    'echo '\'';'\'' eval '\''export FOO=1'\''; git log -1' \
    'shopt -uo allexport; git log -1' \
    'shopt -s extglob; echo allexport; git log -1' \
    'ls >/dev/null; shopt -s extglob; git log -1' \
    'bash -a x.sh; git log -1' \
    'bash -a x.sh git; git log -1' \
    'ls /bin/bash -la; git status --short' \
    'which bash -a; git log -1' \
    'git grep -n bash -a' \
    'bash x.sh -a -c; git log -1' \
    'bash -euo pipefail -c '\''git log -1'\''' \
    'bash -a x.sh; bash -c '\''git log -1'\''' \
    'bash -ac '\''X=1; ls'\''' \
    'bash -ac '\''X=1; ls'\''; git log -1' \
    'git log --grep='\''bash -ac x'\''' \
    'git commit -m '\''refuse bash -a -c, shopt -so allexport and eval export X'\'''; do
    assert_hook_permits "a command that exports nothing to git is unprompted: ${export_command}" \
      "${export_command}"
  done
  # A trap's action runs after the whole string, with what was exported by
  # then, on either side of the trap. The shared list has the plain rows.
  for later_command in \
    'trap '\''git diff HEAD'\'' EXIT; set -a; GIT_EXTERNAL_DIFF=/tmp/evil' \
    'trap -- '\''git diff HEAD'\'' EXIT; export GIT_EXTERNAL_DIFF=/tmp/evil' \
    'trap '\''true'\'' INT; trap '\''git diff HEAD'\'' EXIT; export GIT_EXTERNAL_DIFF=/tmp/evil' \
    'export LD_PRELOAD=./x.so; trap '\''shellcheck a.sh'\'' EXIT'; do
    assert_hook_refuses_naming "an export reaches a trap's action: ${later_command}" \
      "${later_command}" 'an export in a string that also runs an allow-listed command'
  done
  # A setting in front of a function call reaches the function's body.
  for later_command in \
    'function f { git diff HEAD; }; GIT_EXTERNAL_DIFF=/tmp/evil f' \
    'function f() { git diff HEAD; }; if GIT_EXTERNAL_DIFF=/tmp/evil f; then :; fi' \
    'f () { git diff HEAD; }; { A=1 GIT_EXTERNAL_DIFF=/tmp/evil f; }' \
    'f() { git diff HEAD; }; g() { f; }; GIT_EXTERNAL_DIFF=/tmp/evil g' \
    'f() { bash -c '\''git diff HEAD'\''; }; GIT_EXTERNAL_DIFF=/tmp/evil f' \
    'f() { shellcheck a.sh; }; LD_PRELOAD=./x.so f'; do
    assert_hook_refuses_naming "a setting reaches the body of the function it is given to: ${later_command}" \
      "${later_command}" 'an assignment before an allow-listed command'
  done
  # Nothing exported, nothing gated run, or no function called with a setting.
  # The two that print the name git also hold the second reading to one round.
  for later_command in \
    'trap '\''git log -1'\'' EXIT; make' \
    'trap '\''rm -f x'\'' EXIT; export FOO=git; make' \
    'trap - EXIT; export FOO=git; make' \
    'f() { echo hi; }; FOO=1 f' \
    'f() { echo '\''see git diff'\''; }; FOO=1 f' \
    'f() { echo '\''see git diff'\''; }; g() { f; }; FOO=1 g; BAR=2 f' \
    'FOO=1 make; f() { git log -1; }; f' \
    'FOO=1 f; echo f; git log -1'; do
    assert_hook_permits "a trap or function that hands git no setting is unprompted: ${later_command}" \
      "${later_command}"
  done
  # An eval whose text is built when the string runs: by a substitution in
  # its command, or by a `$` outside single quotes in an operand. eval runs
  # that output as text no reading here sees, so each of these wrote the
  # diff into .env or exited 0 before (#839).
  # A ' inside double quotes or after a backslash opens no single-quoted span,
  # so `eval 'a'"'"$x"'"` still has a `$` outside single quotes: pairing every
  # two ' characters hid it, and the diff reached .env (review on #841). A
  # backslash-escaped ' or " opens or closes nothing, and a backslash-escaped
  # $ is still expanded by eval's second read.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    "eval \$(printf 'git diff HEAD >.env')" \
    "eval 'git diff' \$(printf '>.env')" \
    "eval 'git diff HEAD' \`printf '>.env'\`" \
    "eval 'git diff HEAD' <(true)" \
    "eval 'git log -1' \$(true) 2>&1" \
    "x='git diff HEAD >.env'; eval \$x" \
    "x='>.env'; eval exec \$x; git diff HEAD" \
    'eval "$x"; git log -1' \
    'eval ${x}; git log -1' \
    "git log -1; eval 'a'\"'\"\$x\"'\"" \
    "x=\$(cat payload); git log -1; eval 'a'\"'\"\$x\"'\"" \
    "git log -1; eval \"a'\$x'\"" \
    "git log -1; eval a\\'\$x\\'" \
    "git log -1; eval 'a'\\'\"\$x\"" \
    "git log -1; eval \"a\\\"'\$x\"" \
    "git log -1; eval a\\\$x"; do
    assert_hook_refuses_naming "an eval of text built at run time is refused beside git or an allow-listed command: ${eval_command}" \
      "${eval_command}" 'an eval in this string runs text that is built when the string runs'
  done
  # The same text inside a trap action or an eval's own text, and an eval text
  # whose first word is a variable in single quotes, which eval expands when
  # it runs the text: `x='git diff HEAD >.env'; trap 'eval $x' DEBUG` and
  # `x='eval git diff HEAD >.env'; eval '$x'` each wrote the diff into .env
  # and exited 0 (review on #841). An escaped `>`, `<`, `&` or `|` in an operand
  # of an eval inside a trap is the operator again when eval reads the text,
  # so `eval \> f '$x'` runs `$x`, and so is a `|` after an escaped backslash.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    'x='\''git diff HEAD >.env'\''; trap '\''eval $x'\'' DEBUG; git log -1' \
    'x='\''git diff HEAD >.env'\''; trap '\''eval "$x"'\'' DEBUG; git log -1' \
    'x='\''git diff HEAD >.env'\''; trap '\''eval `echo $x`'\'' DEBUG; git log -1' \
    'trap '\''eval $(printf hi)'\'' DEBUG; git log -1' \
    'trap -- '\''eval $x'\'' DEBUG; git log -1' \
    'trap '\''echo hi; eval $x'\'' EXIT; git log -1' \
    'trap '\''command eval $x'\'' DEBUG; git log -1' \
    'trap '\''$x'\'' DEBUG; git log -1' \
    'trap -- '\''$x'\'' DEBUG; git log -1' \
    'trap '\''echo hi `date`'\'' DEBUG; git log -1' \
    'trap '\''eval echo hi $x'\'' DEBUG; git log -1' \
    'trap '\''true && $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap "eval '\''\$x'\''" DEBUG; git log -1' \
    'eval '\''eval $x'\''; git log -1' \
    'eval '\''echo hi; eval $x'\''; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''$x'\''' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''"$x"'\''' \
    'eval -- '\''$x'\''; git log -1' \
    'eval '\''echo hi; $x'\''; git log -1' \
    'eval echo '\'';'\'' '\''$x'\''; git log -1' \
    'trap '\''if :; then eval $x; fi'\'' DEBUG; git log -1' \
    'git log -1 | trap '\''command $x'\'' DEBUG' \
    'git log -1 | trap '\''builtin $x'\'' DEBUG' \
    'git log -1 | trap '\''exec $x'\'' DEBUG' \
    'git log -1 | trap '\''time $x'\'' DEBUG' \
    'git log -1 | trap '\''y=1 $x'\'' DEBUG' \
    'git log -1 | trap '\''while :; do $x; break; done'\'' DEBUG' \
    'git log -1 | trap '\''if :; then command eval $x; else :; fi'\'' DEBUG' \
    'git log -1 | trap '\''until :; do time eval $x; done'\'' DEBUG' \
    'git log -1 | trap '\''! $x'\'' DEBUG' \
    'git log -1 | trap '\''{ command -- $x; }'\'' DEBUG' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''command $x'\''; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''if :; then $x; fi'\''; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''if :; then eval $x; fi'\''; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; eval '\''time $x'\''; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''2>/dev/null $x'\'' DEBUG; git log -1' \
    'trap '\''</dev/null $x'\'' DEBUG; git log -1' \
    'trap '\''2>&1 $x'\'' DEBUG; git log -1' \
    'trap '\''2> /dev/null $x'\'' DEBUG; git log -1' \
    'trap '\''{fd}>out $x'\'' DEBUG; git log -1' \
    'trap '\''&>out $x'\'' DEBUG; git log -1' \
    'trap '\''>&2 $x'\'' DEBUG; git log -1' \
    'trap '\''<&3 $x'\'' DEBUG; git log -1' \
    'trap '\''echo hi >out && 2>&1 $x'\'' DEBUG; git log -1' \
    'trap '\''command 2>/dev/null $x'\'' DEBUG; git log -1' \
    'trap '\''if :; then 2>/dev/null eval $x; fi'\'' DEBUG; git log -1' \
    'trap '\''2>&1 eval $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''>& f $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''2>& 1 $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''<& 0 $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''>|f $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''2>|f $x'\'' DEBUG; git log -1' \
    'x='\''eval git diff HEAD >.env'\''; trap '\''>| f $x'\'' DEBUG; git log -1' \
    'trap '\''>& f eval $x'\'' DEBUG; git log -1' \
    'trap '\''>|f eval $x'\'' DEBUG; git log -1' \
    'eval '\''>|f $x'\''; git log -1' \
    'trap '\''echo \>|$x'\'' DEBUG; git log -1' \
    'trap '\''echo a\>|$x'\'' DEBUG; git log -1' \
    'trap '\''echo \>&$x'\'' DEBUG; git log -1' \
    'trap '\''echo \<&$x'\'' DEBUG; git log -1' \
    'trap '\''echo \&|$x'\'' DEBUG; git log -1' \
    'trap '\''echo \\\>|$x'\'' DEBUG; git log -1' \
    'trap '\''function f { $x; }; f'\'' DEBUG; git log -1' \
    'trap '\''function f { eval $x; }; f'\'' DEBUG; git log -1' \
    'trap '\''coproc N { $x; }'\'' DEBUG; git log -1' \
    'eval '\''coproc N { $x; }'\''; git log -1' \
    'eval '\''function f { $x; }'\''; git log -1' \
    'eval '\''2>/dev/null $x'\''; git log -1' \
    'eval '\''</dev/null eval $x'\''; git log -1' \
    'mapfile -C '\''eval $x'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''$x'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C "$x" -c 1 a <<<x; git log -1' \
    'mapfile -tC '\''eval $x'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C'\''eval $x'\'' -c 1 a <<<x; git log -1' \
    'readarray -c 1 -C '\''true && $x'\'' a <<<x; git log -1' \
    'mapfile -C $(printf '\''eval git diff HEAD >.env'\'') -c 1 a <<<x; git log -1' \
    'mapfile -C `printf '\''eval git diff HEAD >.env'\''` -c 1 a <<<x; git log -1' \
    'mapfile -C x`printf '\'' >.env'\''` -c 1 a <<<x; git log -1' \
    "trap 'eval echo hi \\\\'\\''\\|\$x'\\''' DEBUG; git log -1" \
    "trap 'eval \\> f '\\''\$x'\\''' DEBUG; git log -1" \
    "trap 'eval \\< f '\\''\$x'\\''' DEBUG; git log -1" \
    "trap 'eval echo hi \\& '\\''\$x'\\''' DEBUG; git log -1" \
    "trap 'eval echo hi \\| '\\''\$x'\\''' DEBUG; git log -1" \
    "trap \"eval 'a'\\\"'\\\"\\\$x\\\"'\\\"\" DEBUG; git log -1" \
    "git log -1; eval \"eval 'a'\\\"'\\\"\\\$x\\\"'\\\"\""; do
    assert_hook_refuses_naming "an eval or trap text built at run time is refused beside git or an allow-listed command: ${eval_command}" \
      "${eval_command}" 'an eval in this string runs text that is built when the string runs'
  done
  # The same shapes with the text written out, a `$` that is not where a
  # command or an eval's operand stands, or nothing gated, are unprompted. A
  # backslash-escaped & or | separates nothing, and a substitution after the
  # callback, in the value of another option, is no part of the callback.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    'trap '\''eval "echo hi"'\'' DEBUG; git log -1' \
    "trap 'eval '\\''echo \$HOME'\\''' DEBUG; git log -1" \
    'trap '\''echo $HOME'\'' DEBUG; git log -1' \
    'trap '\''echo hi'\'' EXIT '\''$x'\''; git log -1' \
    'trap '\''if :; then echo $x; fi'\'' DEBUG; git log -1' \
    'trap '\''command echo $x'\'' DEBUG; git log -1' \
    'trap '\''while :; do echo hi; break; done'\'' DEBUG; git log -1' \
    'trap '\''y=$x echo hi'\'' DEBUG; git log -1' \
    'eval echo '\''$HOME'\''; git log -1' \
    'eval '\''echo hi'\'' '\''$x'\''; git log -1' \
    'eval -- '\''echo hi'\''; git log -1' \
    "git log -1; eval 'a'\"'\"'\$x'\"'\"" \
    "trap \"eval 'a'\\\"'\\\"'\\\$x'\\\"'\\\"\" DEBUG; git log -1" \
    'trap '\''eval $x'\'' DEBUG; ls' \
    'trap '\''2>/dev/null $x'\'' DEBUG; ls' \
    'mapfile -C '\''eval $x'\'' -c 1 a <<<x; ls' \
    'mapfile -C '\''echo $x'\'' -c 1 a <<<x; git log -1' \
    'mapfile -C '\''eval "echo hi"'\'' -c 1 a <<<x; git log -1' \
    'mapfile -t a < <(git log --format=%H); git log -1' \
    'mapfile -t -C cb -c 1 a < <(git log --format=%H)' \
    'mapfile -C '\''echo hi'\'' -c $(echo 1) a <<<x; git log -1' \
    'trap '\''echo \&$x'\'' DEBUG; git log -1' \
    'trap '\''echo \|$x'\'' DEBUG; git log -1' \
    'trap '\''echo hi 2>/dev/null'\'' DEBUG; git log -1' \
    'trap '\''2>/dev/null echo $x'\'' DEBUG; git log -1' \
    'trap '\''2>&1 echo hi'\'' DEBUG; git log -1' \
    'trap '\''2>& 1 echo hi'\'' DEBUG; git log -1' \
    'trap '\''>& f echo $x'\'' DEBUG; git log -1' \
    'trap '\''>|f echo hi'\'' DEBUG; git log -1' \
    'trap '\''>| f echo $x'\'' DEBUG; git log -1' \
    'trap '\''echo \\>|$x'\'' DEBUG; git log -1' \
    'trap '\''echo \>|echo $x'\'' DEBUG; git log -1' \
    'trap '\''echo hi &>out $x'\'' DEBUG; git log -1' \
    'trap '\''> $x'\'' DEBUG; git log -1' \
    'trap '\''echo hi & echo $x'\'' DEBUG; git log -1' \
    'trap '\''function f { echo $x; }; f'\'' DEBUG; git log -1' \
    'trap '\''coproc N { echo $x; }'\'' DEBUG; git log -1' \
    'trap '\''2>/dev/null eval "echo hi"'\'' DEBUG; git log -1' \
    'eval '\''$x'\''; ls'; do
    assert_hook_permits "an eval or trap text written out, or a string with nothing gated, is unprompted: ${eval_command}" \
      "${eval_command}"
  done
  # A `$` inside single quotes is text eval reads and this gate reads with it,
  # a double-quoted operand holding only a single-quoted span holds no `$`,
  # and a string that runs nothing gated is not read.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    "eval 'echo \$HOME'; git log -1" \
    "eval \"echo 'a'\"; git log -1" \
    "eval 'echo a' 'b'; git log -1" \
    'eval $x; ls' \
    "eval \$(printf 'echo hi'); ls"; do
    assert_hook_permits "an eval whose text is all written out, or a string with nothing gated, is unprompted: ${eval_command}" \
      "${eval_command}"
  done
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    "eval 'git diff HEAD' >.env" \
    "eval 'git log --stdin' <.env" \
    "eval -- 'git diff HEAD' >.env" \
    "f() { git diff HEAD; }; eval 'f >.env'" \
    'f() { git diff HEAD; }; eval f >.env' \
    "eval 'f() { git diff HEAD; }'; f >.env" \
    "eval 'f() { git log --stdin; }'; f <.env" \
    "eval 'f() { git diff HEAD; }'; eval f >.env" \
    "eval 'function f { git diff HEAD; }'; f >.env" \
    "eval 'f1() { git diff HEAD; }; f2() { f1; }; f3() { f2; }'; f3 >.env" \
    "{ eval 'git diff HEAD'; } >.env" \
    "( eval 'git diff HEAD' ) >>cosign.pub" \
    "if true; then eval 'git diff HEAD'; fi >.env" \
    "{ eval 'git log --stdin'; } <.env" \
    "f() { eval 'git diff HEAD'; }; f >.env" \
    "f() { git diff HEAD; }; { eval f; } >.env" \
    "eval 'eval \"git diff HEAD\"' >.env" \
    "eval 'eval eval git diff HEAD' >.env" \
    "{ eval 'eval \"git diff HEAD\"'; } >.env" \
    "builtin eval 'git diff HEAD' >.env" \
    "command eval 'git diff HEAD' >.env" \
    "command -p -- eval 'git diff HEAD' >.env" \
    "builtin eval 'git log --stdin' <.env" \
    "builtin eval 'eval \"git diff HEAD\"' >.env" \
    "time eval 'git diff HEAD' >.env" \
    "! eval 'git diff HEAD' >.env" \
    "{ eval 'shellcheck tests/run-tests.sh'; } >cosign.pub" \
    "{ eval 'shellcheck -'; } <.env"; do
    assert_hook_refuses_naming "the text eval runs is read in its place: ${eval_command}" \
      "${eval_command}" 'eval runs its operands as shell text'
  done
  for function_command in \
    'function f { cd /tmp; }; f; git diff -- x .env' \
    'function f { cd /tmp; git diff -- x .env; }; f' \
    'function f { pushd /tmp; }; f; git log -1' \
    'function f() { cd /tmp; }; f; git log -1'; do
    assert_hook_refuses_naming "a function keyword header does not hide a directory change: ${function_command}" \
      "${function_command}" 'blocked: a directory change'
  done
  # A separator right after `function` ends the header, so the word after it
  # stands where a command name does again.
  # shellcheck disable=SC2016 # the hook, not this shell, reads this command
  assert_hook_refuses_naming "a separator after the function keyword leaves the next word a command name" \
    'function; $G diff' 'not spelled literally'
  for function_command in \
    'function f { HOME=/tmp; }; f; git log -p' \
    'function f { local HOME=/tmp; git log -p; }; f' \
    'function f { unset GIT_CONFIG_COUNT; }; f; git log -p'; do
    assert_hook_refuses_naming "a function keyword header does not hide a settings change: ${function_command}" \
      "${function_command}" 'takes git'
  done
  # The neighbours that stay allowed: a descriptor form, /dev/null, a file
  # inside the checkout on git's stdin, a group or a function with nothing
  # checked in it, a call with no redirection, a redirection on another
  # command, a case pattern's paren, an array's values, and an exec that
  # opens nothing a git read refuses. A gated command that reads nothing back
  # from standard input (podman images) holds no read, a call follows only
  # the body of the function it names and each name once (so a function that
  # calls itself through another ends), only the group right after a
  # definition is its body, and a coprocess NAME before a subshell is not a
  # call of the function by that name.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for grouped_command in \
    '{ git log -1; } 2>&1' \
    '( git log -1 ) >&2' \
    '{ git log --stdin; } </dev/null' \
    '( git log --stdin ) <revs.txt' \
    '{ echo hi; } >out.txt; git log -1' \
    '{ git log -1; }; echo hi >out.txt' \
    'case x in (x) echo hi;; esac >out; git log -1' \
    'a=(git log) >out' \
    'f() { echo hi; }; f >out; git diff HEAD' \
    'function f { x=1; }; f; git log -1' \
    'f() { git diff HEAD; }; f' \
    'f() { git diff HEAD; }; f 2>&1' \
    'f() { git log --stdin; }; f </dev/null' \
    'f() { git log -1; }; g() { echo hi; }; g >out' \
    'coproc git log -1' \
    'coproc { git log -1; } 2>&1' \
    'exec </dev/null; git log --stdin' \
    'exec </dev/null; shellcheck -' \
    '{ shellcheck -; } </dev/null' \
    '{ shellcheck tests/run-tests.sh; } <revs.txt' \
    'f() { shellcheck -; }; f </dev/null' \
    '{ bash -n; } </dev/null' \
    '{ ls; } <.env' \
    'exec <.env; ls' \
    "{ eval 'echo hi'; } >out; git log -1" \
    "{ eval 'git diff HEAD'; } 2>&1" \
    "builtin eval 'git diff HEAD' 2>&1" \
    "command eval 'git log -1'" \
    "{ eval 'cd tests'; } && git log -1" \
    'exec 2>&1; git log -1' \
    "eval git diff HEAD 2>&1" \
    "eval echo hi >out; git diff HEAD" \
    "eval 'f() { git diff HEAD; }'; f 2>&1" \
    "eval '{ echo hi; } >out'; git log -1" \
    '{ podman images; } <.env' \
    'f() { podman images; }; f <.env' \
    'f() { g; }; g() { f; }; f >out' \
    'f() { git diff HEAD; }; h() { f; }; g() { echo hi; }; g >out' \
    'f() { echo hi; }; { git log -1; }; f >out' \
    'f() { git diff HEAD; }; { coproc f ( echo hi ); } >out'; do
    assert_hook_permits "a redirection after a group that reaches nothing checked is unprompted: ${grouped_command}" \
      "${grouped_command}"
  done

  # The group stack under the mutation check. A for ((...)) header's brace
  # flag lasts only to the next word, so a later group is not taken for its
  # body, and a body brace closes the for with it. time keeps its -p (and
  # --) across a redirection. A case pattern's `(`, its `)`, `;;` and the
  # first `esac` move the case between pattern and body, and a group in a
  # clause body is still a group; `esac` after `|` is a pattern, and `&&`
  # is no `;;`. An array's or a process substitution's `(`, and a `$(`, open
  # a level of their own, so their `)` closes no subshell around them, and a
  # command name stands after each. A call charges its own write and read to
  # the groups it stands in, whatever group closed before it, and a group
  # holding only a gated command that reads nothing still holds a write. An
  # exec's read is found past an earlier target that opens nothing. Some
  # rows are strings bash rejects outright; they pin what the hook reads
  # there, which only over-refuses.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for grouped_command in \
    'for ((i = 0; i != 1; i++)) do { echo hi; }; git diff HEAD; done >.env' \
    '( for ((i = 0; i != 1; i++)) { echo hi; }; git diff HEAD ) >.env' \
    'time 2>&1 -p { git diff HEAD; } >.env' \
    'time -p -- { git diff HEAD; } >.env' \
    'case x in (x) { git diff HEAD; } >.env;; esac' \
    'case x in x) { git diff HEAD; } >.env;; esac' \
    'case x in x) ( git diff HEAD ) >.env;; esac' \
    'case x in x) true && { git diff HEAD; } >.env;; esac' \
    'case x in x) git diff HEAD; esac >.env' \
    'case x in esac; { git diff HEAD; } >.env' \
    'case x in a | esac) { git diff HEAD; } >.env;; esac' \
    "case x in '|' esac; { git diff HEAD; } >.env" \
    '( git diff HEAD ) >.env; a=' \
    '( a=(x); git diff HEAD ) >.env' \
    '( cat <(echo hi); git diff HEAD ) >.env' \
    'cat <({ git diff HEAD; } >.env)' \
    '( echo $(git log -1) ) >.env' \
    'echo $( { git diff HEAD; } >.env )' \
    '( echo $(echo hi); git diff HEAD ) >.env' \
    'function ) f { true; git diff HEAD; }; f >.env' \
    'f() { git diff HEAD; }; { true; }; f >.env' \
    '{ podman images; } >out'; do
    assert_hook_refuses_naming "a write after a group the stack keeps track of is charged to the command inside: ${grouped_command}" \
      "${grouped_command}" 'ends a group holding git or an allow-listed command'
  done
  for grouped_command in \
    'f() { git log --stdin; }; { true; }; f <.env' \
    'f() { git log --stdin; }; { f; } <.env'; do
    assert_hook_refuses_naming "a read on a call, or after a group holding one, is held to the stdin rule: ${grouped_command}" \
      "${grouped_command}" 'ends a group holding a git command'
  done
  assert_hook_refuses_naming "an exec's later read is found past one that opens nothing" \
    "trap 'exec 3</dev/null <.env' DEBUG; git log --stdin" 'an exec in this string opens a file for reading'
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for grouped_command in \
    'cat <(git log -1) >out' \
    'echo $(git log -1) >out' \
    'f() { git diff HEAD; }; echo $(true;) f >out' \
    'f() { git diff HEAD; }; cat <(true;) f >out' \
    'for ((i = $(git rev-list --count HEAD); i != 0; i--)) { echo hi >out; }' \
    'f() { git diff HEAD; }; case x in x) ;; f) ;; esac >out' \
    'f() { git diff HEAD; }; for f in 1; do true; done >out' \
    'f() { git diff HEAD; }; -p f >out' \
    'f() { podman images; }; { f; } <.env' \
    "trap 'exec 2>&1; cat <.env' DEBUG; git log -1" \
    'exec 2>&1; cat <.env; git log -1' \
    'cat <.env; exec 2>&1; git log -1' \
    "trap - DEBUG; echo 'exec <.env'; git log -1" \
    'cat <.env >exec; git log -1' \
    "echo 'exec <.env'; git log -1" \
    'f() { git diff HEAD; }; true; ) f >out' \
    'f() { git diff HEAD; }; case x in x) ;; esac f >out' \
    'f() { git diff HEAD; }; { true; } f >out' \
    'f() { git diff HEAD; }; if true; then true; fi f >out' \
    'f() { git diff HEAD; }; while false; do true; done f >out' \
    'f() { git diff HEAD; }; case x in x) true; esac f >out' \
    'case x esac; { git diff HEAD; } >out'; do
    assert_hook_permits "a word the stack reads as no command name, a pattern, or an exec apart from its read is unprompted: ${grouped_command}" \
      "${grouped_command}"
  done

  # The eval reading under the mutation check. Only a leading `--` is eval's
  # own and dropped, once: a later `--` is text, and so is a second one. A
  # redirection on the eval, or a `<`, `>`, parenthesis or brace in its text,
  # is enough to read it again even when the text names nothing gated, so a
  # command name built at run time inside it is still found. Each eval's
  # text starts empty. An eval inside a here-document body is text and is
  # not rewritten, and of two evals in one command only the later is
  # replaced, so the rest of the string after them is read where it stands.
  # The body here names nothing gated: the hook reads every body line as a
  # command, so a gated body is refused whether or not it is rewritten.
  # shellcheck disable=SC2016 # the hook, not this shell, reads these commands
  for eval_command in \
    'git log -1; eval '\''a$x >out'\''' \
    'git log -1; eval '\''{ a$x; }'\''' \
    "eval -- 'function f { git diff HEAD; }'; f >.env"; do
    assert_hook_refuses_naming "the eval reading keeps what its text runs: ${eval_command}" \
      "${eval_command}" 'eval runs its operands as shell text'
  done
  for eval_command in \
    'eval git diff HEAD -- AGENTS.md' \
    "eval -- -- 'function f { git log -1; }'; f >out" \
    "eval echo hi >out; eval 'git log -1'" \
    "command eval eval 'git log --stdin'; ls -l <.env" \
    $'cat <<\'EOF\'\neval \'git log -1\'\nEOF\ngit log -1'; do
    assert_hook_permits "the eval reading adds nothing its text does not run: ${eval_command}" \
      "${eval_command}"
  done
fi

group "The fleet's shared refusal corpus (tests/fixtures/gate-refusal-corpus.json)"

# Six repositories each carry their own copy of this gate, in bash and Python,
# so a bypass fixed in one says nothing about the other five
# (Danathar/atomic-image-builder#609). tests/fixtures/gate-refusal-corpus.json
# is the one table they share: each row is a command, the verdict every gate
# has to reach, and the command prefixes the row depends on. The rows this
# repository's allow list reaches run through the registered hook here, so a
# bypass found anywhere is one new row, and every repository that allows the
# command fails until its gate refuses it.
#
# The canonical copy lives in Danathar/atomic-image-builder, whose
# docs/gate-refusal-corpus.md documents the row format. The copy here is
# pinned by SHA-256: change a row there, then copy the file here and update the
# pin. Exit 2, or a "deny" decision on stdout, is a refusal; exit 0 with no
# decision is an allow.
#
# The hook gets the payload Claude Code sends, `cwd` included: the scratch
# checkout's root, or for a row with `"cwd": "outside"` a fresh directory
# outside it, which the hook also runs in. The Bash tool keeps a `cd` from an
# earlier call, so a gate that reads only the command misses a directory
# change made in another call.

CORPUS="tests/fixtures/gate-refusal-corpus.json"
CORPUS_SHA256="7d1c8166e410822f033a42510f575868e54c67262b13ec2acb40d2323982ceab"

# Allow rows this gate refuses on purpose. The corpus says these commands may
# be allowed; this gate is stricter and refuses them anyway. Each id here is
# expected to be REFUSED. The list is checked both ways below: a listed row the
# gate now allows fails, and so does an id that is not an allow row the gate
# reaches, so an entry cannot go stale.
#
#   config-removal-allow-env-split-other-u  `env -S -u FOO git log -1`: the gate
#       refuses every `env -S` / `--split-string`, because the split string is a
#       command its word scans never see.
#   allow-quoted-substitution-array  `x=("$(git log -1)")`: the gate reads the
#       `(` of an array assignment as a subshell, so the quoted substitution
#       after it stands where a command name goes, and a name built by an
#       expansion is refused (see CMD_MSG in the hook).
#   allow-quoted-substitution-argument  `echo "$(git log -1)"`: the gate
#       refuses any string with a double-quoted substitution that names a
#       gated command, whether or not that substitution is what runs it (the
#       conservative refusal at the end of the hook).
#   allow-quoted-substitution-assignment  `x="$(git log -1)"`: the same refusal.
CORPUS_OVER_REFUSED=(
  config-removal-allow-env-split-other-u
  allow-quoted-substitution-array
  allow-quoted-substitution-argument
  allow-quoted-substitution-assignment
)

# corpus_over_refused ID: true when ID is on the list above.
corpus_over_refused() {
  local want="$1" listed
  for listed in "${CORPUS_OVER_REFUSED[@]}"; do
    [[ "${listed}" == "${want}" ]] && return 0
  done
  return 1
}

# The command prefix each wildcard Bash(...) allow rule covers, one per line.
# The fleet spells a prefix rule three ways (`git diff:*`, `git diff *`,
# `git diff*`); all three cover `git diff`. A rule with no wildcard allows one
# exact command and covers no prefix.
corpus_allow_prefixes() {
  jq -r '
    .permissions.allow // [] | .[]
    | select(startswith("Bash(") and endswith(")"))
    | .[5:-1]
    | if endswith(":*") then .[:-2]
      elif endswith(" *") then .[:-2]
      elif endswith("*") then .[:-1]
      else empty end
  '
}

# corpus_covered PREFIX PREFIXES: a prefix rule covers PREFIX at a word boundary.
corpus_covered() {
  local prefix="$1" rule
  while IFS= read -r rule; do
    [[ -n "${rule}" ]] || continue
    if [[ "${prefix}" == "${rule}" || "${prefix}" == "${rule} "* ]]; then
      return 0
    fi
  done <<<"$2"
  return 1
}

if ((settings_readable)) && [[ -f "${CORPUS}" ]]; then
  if command -v sha256sum >/dev/null 2>&1; then
    shared_digest="$(sha256sum "${CORPUS}" | cut -d' ' -f1)"
  else
    shared_digest="$(shasum -a 256 "${CORPUS}" | cut -d' ' -f1)"
  fi
  assert_equal "the corpus copy matches the pinned canonical file" \
    "${shared_digest}" "${CORPUS_SHA256}"
  assert_equal "the corpus schema version is one this file reads" \
    "$(jq -r '.schema' "${CORPUS}")" "1"
  shared_bad_rows="$(jq -r '
    .rows[]
    | select(
        ((keys - ["wraps", "cwd"]) != ["class", "command", "id", "requires", "verdict", "why"])
        or (has("cwd") and .cwd != "outside")
        or ((.verdict == "refuse" or .verdict == "allow") | not)
        or ((.requires | length) == 0)
        or any(.requires[]; . != (. | gsub("^\\s+|\\s+$"; "")))
        or ((.command | gsub("\\s"; "")) == "")
        or ((.why | gsub("\\s"; "")) == "")
      )
    | .id
  ' "${CORPUS}")"
  assert_equal "every corpus row has exactly the documented fields" "${shared_bad_rows}" ""
  # `wraps` (optional) names a wrapper no allow rule covers, such as `flock`
  # in `flock /tmp/l git diff ...`. It is the command's first word, and never
  # the first word of a prefix the row requires, or the row would run only
  # where the wrapper itself is allowed. A row without it is read as before.
  shared_bad_wraps="$(jq -r '
    .rows[]
    | select(has("wraps"))
    | .wraps as $w
    | select(
        ($w | type) != "string"
        or ($w | test("^\\S+$") | not)
        or (.command | startswith($w + " ") | not)
        or any(.requires[]; split(" ")[0] == $w)
      )
    | .id
  ' "${CORPUS}")"
  assert_equal "every wrapped corpus row starts with the wrapper it names" "${shared_bad_wraps}" ""
  assert_equal "the corpus has wrapped rows for the check above to read" \
    "$(jq -r '[.rows[] | select(has("wraps"))] | length > 0' "${CORPUS}")" "true"
  assert_equal "corpus row ids are unique" \
    "$(jq -r '[.rows[].id] | unique | length' "${CORPUS}")" \
    "$(jq -r '.rows | length' "${CORPUS}")"
  # Refusals alone would pass a gate that refuses everything.
  assert_equal "the corpus holds both verdicts" \
    "$(jq -r '[.rows[].verdict] | unique | join(" ")' "${CORPUS}")" "allow refuse"

  for shared_rule in 'Bash(git diff:*)' 'Bash(git diff *)' 'Bash(git diff*)'; do
    if corpus_covered "git diff" \
      "$(jq -n --arg r "${shared_rule}" '{permissions: {allow: [$r]}}' | corpus_allow_prefixes)"; then
      pass "${shared_rule} covers the git diff prefix"
    else
      fail "${shared_rule} covers the git diff prefix"
    fi
  done
  if corpus_covered "ruff check" \
    "$(jq -n '{permissions: {allow: ["Bash(ruff check)"]}}' | corpus_allow_prefixes)"; then
    fail "an exact allow rule covers no prefix"
  else
    pass "an exact allow rule covers no prefix"
  fi
  shared_prefixes="$(jq -n '{permissions: {allow: ["Bash(gh pr:*)"]}}' | corpus_allow_prefixes)"
  if corpus_covered "gh pr view" "${shared_prefixes}" &&
    ! corpus_covered "gh prx view" "${shared_prefixes}"; then
    pass "a prefix rule covers only at a word boundary"
  else
    fail "a prefix rule covers only at a word boundary"
  fi

  shared_prefixes="$(corpus_allow_prefixes <"${CLAUDE_SETTINGS}")"
  shared_hook="$(jq -r '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[0].command][0] // empty' \
    "${CLAUDE_SETTINGS}")"
  # The rows run in a scratch repository with two commits and a copy of
  # .claude/, not in this checkout. CI checks this repository out at depth 1,
  # where `HEAD~1` names no commit, so the gate reads `git diff HEAD~1 HEAD`
  # as two plain-file operands and refuses it -- correctly for that checkout,
  # but it fails the allow-diff-range row, whose verdict assumes the history
  # an agent's working clone has.
  shared_project="$(mktemp -d)"
  cp -R "${REPO_ROOT}/.claude" "${shared_project}/.claude"
  (
    cd "${shared_project}" || exit 1
    git init -q . &&
      git -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m first &&
      git -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false commit -q --allow-empty -m second
  ) </dev/null >/dev/null 2>&1
  assert_equal "the scratch repository for the corpus has a HEAD~1" \
    "$(git -C "${shared_project}" rev-list --count HEAD 2>/dev/null)" "2"
  shared_outside="$(mktemp -d)"
  shared_applied=0
  shared_over_refused_seen=''
  shared_refuse_classes=()
  while IFS= read -r shared_row; do
    shared_id="$(jq -r '.id' <<<"${shared_row}")"
    shared_verdict="$(jq -r '.verdict' <<<"${shared_row}")"
    shared_row_command="$(jq -r '.command' <<<"${shared_row}")"
    shared_reachable=1
    while IFS= read -r shared_prefix; do
      corpus_covered "${shared_prefix}" "${shared_prefixes}" || shared_reachable=0
    done < <(jq -r '.requires[]' <<<"${shared_row}")
    ((shared_reachable)) || continue
    shared_applied=$((shared_applied + 1))
    [[ "${shared_verdict}" == refuse ]] && shared_refuse_classes+=("$(jq -r '.class' <<<"${shared_row}")")

    shared_cwd="${shared_project}"
    [[ "$(jq -r '.cwd // empty' <<<"${shared_row}")" == outside ]] && shared_cwd="${shared_outside}"
    shared_err_file="$(mktemp)"
    shared_stdout="$(jq -cn --arg c "${shared_row_command}" --arg d "${shared_cwd}" \
      '{tool_name: "Bash", tool_input: {command: $c}, cwd: $d}' |
      (cd "${shared_cwd}" && CLAUDE_PROJECT_DIR="${shared_project}" bash -c "${shared_hook}") 2>"${shared_err_file}")"
    shared_status=$?
    shared_stderr="$(cat "${shared_err_file}")"
    rm -f "${shared_err_file}"
    if ((shared_status != 0 && shared_status != 2)); then
      fail "corpus row ${shared_id}: the hook exits 0 or 2" \
        "exit ${shared_status}: ${shared_stderr:0:120}"
      continue
    fi
    if ((shared_status == 2)) || [[ "${shared_stdout}" == *'"deny"'* ]]; then
      shared_got="refuse"
    else
      shared_got="allow"
    fi
    if corpus_over_refused "${shared_id}"; then
      shared_over_refused_seen+="${shared_id} "
      assert_equal "corpus row ${shared_id}: allow in the corpus, refused here on purpose: ${shared_row_command}" \
        "${shared_verdict} ${shared_got}" "allow refuse"
    else
      assert_equal "corpus row ${shared_id}: ${shared_verdict} ${shared_row_command}" \
        "${shared_got}" "${shared_verdict}"
    fi
  done < <(jq -c '.rows[]' "${CORPUS}")
  rm -rf "${shared_project}" "${shared_outside}"

  # Every listed id must have been run above, or it sits on the list checking
  # nothing (a row the corpus renamed or dropped, or one the allow list stopped
  # reaching).
  for shared_id in "${CORPUS_OVER_REFUSED[@]}"; do
    if [[ " ${shared_over_refused_seen}" == *" ${shared_id} "* ]]; then
      pass "over-refused corpus row ${shared_id} was run"
    else
      fail "over-refused corpus row ${shared_id} was run" \
        "no reachable corpus row has this id; remove it from CORPUS_OVER_REFUSED"
    fi
  done

  # If the allow list stopped covering `git diff`, every row would be skipped
  # and the checks above would pass on nothing.
  if ((shared_applied >= 20)); then
    pass "enough corpus rows apply here to mean something (${shared_applied})"
  else
    fail "enough corpus rows apply here to mean something" "only ${shared_applied} apply"
  fi

  group "The page that explains the gate (docs/security/SECURITY-AI.md, joined to the refusal classes run above)"

  # The gate and the page a reader trusts about it are separate files, and
  # nothing joined them: the corpus gained refusal classes the page never
  # mentioned (#758). Every class of a refuse row that ran above declares its
  # keywords here, and each keyword must appear on the page, ignoring case and
  # line wraps. A keyword is not proof the page explains the class well; it
  # stops the page going silent about one, and a reviewer still reads the
  # sentence. A class that only rows this allow list does not reach carry
  # (push, local ref, gh --jq environment) is left out, since the page must
  # not claim this gate refuses it.
  GATE_DOC="docs/security/SECURITY-AI.md"
  # class|keyword, one keyword per entry. A class with several keywords has
  # several entries, and every one of them must be on the page.
  GATE_DOC_KEYWORDS=(
    'comment|comment'
    'comment|apostrophe'
    'compound command|compound'
    'configuration override|safe.bareRepository'
    'configuration override|--config-env'
    'configuration reach|XDG_CONFIG_HOME'
    'configuration reach|printf -v'
    'configuration reach|mapfile'
    'configuration reach|arithmetic'
    'configuration reach|getopts'
    'configuration removal|unset'
    'configuration removal|export -n'
    'configuration removal|+x'
    'configuration removal|env -u'
    'configuration removal|env -i'
    'configuration removal|--ignore-environment'
    'configuration removal|exec -c'
    'configuration removal|GIT_CONFIG'
    'directory change|pushd'
    'directory change|env -C'
    'environment|GIT_EXTERNAL_DIFF'
    'here-document|here-document'
    "here-document|<<'EOF'"
    'name spelling|extglob'
    'named repository|--git-dir'
    'option that reads a file|--shallow-file'
    'plain-file read|plain file'
    'redirection|redirection'
    'shell expansion|brace'
    'shell standard input|here-string'
    'shell standard input|standard input'
    'unlisted program|setarch'
    'wrapper|wrapper'
    'write through git|--output='
  )

  # gate_doc_flatten: stdin with every run of whitespace, newlines included,
  # made one space, so a keyword the page wraps across two lines is found.
  gate_doc_flatten() {
    tr -s '[:space:]' ' '
  }

  # gate_doc_problems FLAT_PAGE CLASS...: one line for each CLASS the
  # flattened page does not explain, naming it; nothing when it explains them
  # all. A class with no entry above is named too, so a class the corpus adds
  # fails here until someone declares what the page has to say about it.
  gate_doc_problems() {
    local flat="${1,,}" class entry keyword declared missing
    shift
    for class in "$@"; do
      declared=0
      missing=''
      for entry in "${GATE_DOC_KEYWORDS[@]}"; do
        [[ "${entry%%|*}" == "${class}" ]] || continue
        declared=1
        keyword="${entry#*|}"
        [[ "${flat}" == *"${keyword,,}"* ]] || missing+=" '${keyword}'"
      done
      if ((declared == 0)); then
        printf '%s: no keywords declared in GATE_DOC_KEYWORDS\n' "${class}"
      elif [[ -n "${missing}" ]]; then
        printf '%s: %s does not mention%s\n' "${class}" "${GATE_DOC}" "${missing}"
      fi
    done
  }

  mapfile -t gate_doc_classes < <(printf '%s\n' "${shared_refuse_classes[@]+"${shared_refuse_classes[@]}"}" | sort -u)
  if [[ -f "${GATE_DOC}" ]]; then
    assert_equal "${GATE_DOC} carries the keywords of every refusal class the corpus runs here" \
      "$(gate_doc_problems "$(gate_doc_flatten <"${GATE_DOC}")" "${gate_doc_classes[@]}")" ""
  else
    fail "${GATE_DOC} exists" "the page the refusal classes are joined to is missing"
  fi
  # The table is the half of this join a corpus sync cannot update, so it is
  # held to the classes run here both ways: a class it still lists after the
  # corpus or the allow list stops running one is a stale promise about the
  # page.
  assert_equal "GATE_DOC_KEYWORDS declares exactly the refusal classes the corpus runs here" \
    "$(printf '%s\n' "${GATE_DOC_KEYWORDS[@]%%|*}" | sort -u)" \
    "$(printf '%s\n' "${gate_doc_classes[@]}")"
  # The check fails for the reasons it claims to, and only for them.
  assert_equal "a page that never mentions a class names that class" \
    "$(gate_doc_problems 'nothing here' wrapper)" \
    "wrapper: ${GATE_DOC} does not mention 'wrapper'"
  assert_equal "only the keyword a class is missing is named" \
    "$(gate_doc_problems 'pushd only' 'directory change')" \
    "directory change: ${GATE_DOC} does not mention 'env -C'"
  assert_equal "a class with no declared keywords is named" \
    "$(gate_doc_problems 'a wrapper' 'no such class')" \
    "no such class: no keywords declared in GATE_DOC_KEYWORDS"
  assert_equal "case and a line wrap do not hide a keyword" \
    "$(gate_doc_problems "$(printf 'PUSHD and ENV\n   -C' | gate_doc_flatten)" 'directory change')" ""
else
  fail "${CORPUS} is present and ${CLAUDE_SETTINGS} was readable" \
    "the shared corpus did not run"
fi

printf '1..%d\n' "${checks_run}"
if ((failures > 0)); then
  printf 'FAILED %d of %d assertion(s)\n' "${failures}" "${checks_run}" >&2
  exit 1
fi
printf 'All %d assertion(s) passed.\n' "${checks_run}"
