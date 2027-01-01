#!/usr/bin/env bash
set -uo pipefail

# Assert the repository invariants that AGENTS.md, CONTRIBUTING.md,
# docs/review-rubric.md and docs/security/SECURITY-AI.md describe in prose.
#
# Those documents say which properties are load-bearing and must not be weakened
# to make something pass. Nothing checked that they still hold: the build proves
# the image *builds*, and an image that has quietly lost `pam_wheel.so use_uid`
# or a signature requirement builds perfectly well. This script is the drift
# detector for exactly that class of change.
#
# It is static. It reads the checked-out tree and nothing else -- no root, no
# container runtime, no network -- so it runs anywhere the shell tests do.
#
# What it cannot see, stated plainly rather than left to be assumed:
#
#   - It reads the Containerfile as text. A step that has the right shape but
#     the wrong effect passes here. Only a VM boot test settles that; see
#     CLAUDE.md.
#   - It checks that the desktop stages add the PAM rule that refuses root at the
#     login screen. It cannot check that the login screen obeys the rule.
#   - A failure means an invariant is no longer visible where it was. It does
#     not by itself mean the change is wrong -- a deliberate change to the
#     security model updates this file in the same commit, and says so.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
cd -- "${REPO_ROOT}" || exit 1

# Several checks compare sorted lists with lists written here in byte order. In
# a locale such as en_US.UTF-8, sort and globs order names differently.
export LC_ALL=C.UTF-8

CONTAINERFILE="Containerfile"
POLICY="system_files/etc/containers/policy.json"
REGISTRIES_D="system_files/etc/containers/registries.d/arch-bootc.yaml"
BUILD_WORKFLOW=".github/workflows/build.yml"
JUSTFILE="Justfile"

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
  return 0
}

# A call to a function or program that does not exist returns 127 without going
# through pass or fail, and this script runs without -e, so the check it was
# meant to make would simply not happen: the run would still end "all N
# passed", with a smaller N. A mistyped helper name, or a helper that went away
# with the group that defined it, would go unnoticed.
#
# Bash calls this hook instead of printing its usual message. It runs in a
# subshell, so it cannot add to `failures` itself; it writes the name to a file,
# and the last check of the run reads that file back.
UNDEFINED_COMMANDS="$(mktemp)" || exit 1
trap 'rm -f -- "${UNDEFINED_COMMANDS}"' EXIT
command_not_found_handle() {
  printf '%s\n' "$1" >>"${UNDEFINED_COMMANDS}"
  printf '%s: command not found\n' "$1" >&2
  return 127
}

# The invariant holds when PATTERN is present in FILE as an *active* line.
#
# Comment lines are stripped first, and that is the whole point rather than a
# detail. Every security control asserted below is described in a nearby
# rationale comment using the same words as the instruction that implements it:
# `PermitRootLogin prohibit-password` appears both in the sshd drop-in and in
# the comment above it, and `pam_wheel.so use_uid` appears in the sed that
# uncomments it and in one comment explaining why. A plain grep is therefore
# satisfied by the *explanation* of a control that has been deleted -- which is
# exactly backwards, since the comment is what survives a careless edit.
assert_present() {
  local description="$1" file="$2" pattern="$3" note="${4:-}"
  if [[ ! -f "${file}" ]]; then
    fail "${description}" "${file} does not exist"
    return
  fi
  # Deliberately not `grep -Ev ... | grep -Eq ...`. Under `set -o pipefail`
  # that pipeline is a race: `grep -q` exits the moment it matches, the
  # upstream grep takes SIGPIPE, and the pipeline reports 141 instead of 0 --
  # so the assertion fails at random on a tree that is perfectly fine. It was
  # observed failing roughly one run in eight before this was rewritten to use
  # a here-string, which involves no pipeline at all.
  local active
  active="$(grep -Ev '^[[:space:]]*#' "${file}")"
  if grep -Eq -- "${pattern}" <<<"${active}"; then
    pass "${description}"
  else
    fail "${description}" "${note:-no active (non-comment) line in ${file} matches: ${pattern}}"
  fi
}

# The invariant holds when PATTERN is absent from FILE.
assert_absent() {
  local description="$1" file="$2" pattern="$3" note="${4:-}"
  if [[ ! -f "${file}" ]]; then
    fail "${description}" "${file} does not exist"
    return
  fi
  local hits
  hits="$(grep -En -- "${pattern}" "${file}" | grep -v '^[0-9]*:[[:space:]]*#')"
  if [[ -z "${hits}" ]]; then
    pass "${description}"
  else
    fail "${description}" "${note:-${file} matches ${pattern}}: ${hits//$'\n'/ | }"
  fi
}

# The invariant holds when PATTERN is absent from every file in FILES.
# Used where a property can be introduced from more than one place -- notably
# anything copied into the image through system_files/, which lands in the
# base stage before the desktop flavors run their own package installs.
assert_absent_in() {
  local description="$1" pattern="$2"
  shift 2
  local hits=""
  local file
  for file in "$@"; do
    [[ -f "${file}" ]] || continue
    while IFS= read -r hit; do
      hits+="${file}:${hit} "
    done < <(grep -En -- "${pattern}" "${file}" | grep -v '^[0-9]*:[[:space:]]*#')
  done
  if [[ -z "${hits}" ]]; then
    pass "${description}"
  else
    fail "${description}" "${hits}"
  fi
}

assert_equal() {
  local description="$1" actual="$2" expected="$3"
  if [[ "${actual}" == "${expected}" ]]; then
    pass "${description}"
  else
    fail "${description}" "expected '${expected}', found '${actual}'"
  fi
}

# ---------------------------------------------------------------------------
# Helpers more than one group uses.
#
# They are defined here, before the first group, rather than in the group that
# needed them first. A group can then be deleted, moved, or put behind an
# `if [[ -f <doc> ]]` without taking them away from the groups after it. A
# call to a function that no longer exists does fail the run (see
# command_not_found_handle above), but only at the end, after every later group
# has lost the checks that called it.

# The instructions of one stage, one per line: whole-line comments and blank
# lines dropped, `\`-continued lines folded into their instruction, runs of
# whitespace collapsed, so two copies compare equal whatever their indentation.
stage_instructions() {
  local stage="$1"
  awk -v stage="${stage}" '
    /^FROM / { inside = ($NF == stage) ; next }
    !inside || /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    {
      line = $0
      gsub(/[[:space:]]+/, " ", line)
      sub(/^ /, "", line)
      if (line ~ / ?\\$/) { sub(/ ?\\$/, " ", line); held = held line; next }
      print held line
      held = ""
    }
  ' "${CONTAINERFILE}"
}

# The desktop flavors, read from the Containerfile: every stage built on
# base-core except base. The per-desktop checks below loop over this list, so a
# desktop added to the build is checked without its name being added to each
# loop. An empty list would make them pass without checking anything, so it is
# a failure here.
DESKTOP_FLAVORS="$(sed -n 's/^FROM base-core AS \([a-z0-9-]*\).*/\1/p' "${CONTAINERFILE}" |
  grep -vxF base | sort -u | tr '\n' ' ')"
DESKTOP_FLAVORS="${DESKTOP_FLAVORS% }"
if [[ -z "${DESKTOP_FLAVORS}" ]]; then
  fail "the desktop flavors can be read from ${CONTAINERFILE}" \
    "no 'FROM base-core AS <flavor>' stage besides base, so the per-desktop checks would check nothing"
fi

# Every relative link in a document, and every anchor on one, resolves to a
# file and a heading in this tree.
#
# The empty case is a failure, not a pass: a document whose hand-offs were all
# deleted has nothing left to resolve, and "every link resolves" would be
# vacuously true of it.
assert_doc_links_resolve() {
  local doc="$1" empty_note="$2"
  local doc_dir="${doc%/*}"
  local link target anchor target_file slugs
  local doc_link_failures="" doc_links_checked=0
  while IFS= read -r link; do
    [[ -n "${link}" ]] || continue
    target="${link%%#*}"
    anchor="${link#*#}"
    [[ "${link}" == *#* ]] || anchor=""
    if [[ -n "${target}" ]]; then
      target_file="${doc_dir}/${target}"
    else
      target_file="${doc}"
    fi
    doc_links_checked=$((doc_links_checked + 1))
    if [[ ! -f "${target_file}" ]]; then
      doc_link_failures+="${link} (no such file) "
      continue
    fi
    [[ -n "${anchor}" ]] || continue
    # GitHub's slug: lowercase, drop anything that is not a letter, digit, space
    # or hyphen, then spaces to hyphens. Explicit <a id="..."> anchors count too.
    slugs="$(grep -E '^#{1,6} ' "${target_file}" | sed -E 's/^#{1,6} //' |
      tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 -]//g; s/ /-/g')"
    slugs+=$'\n'"$(grep -o 'id="[^"]*"' "${target_file}" | sed 's/^id="//; s/"$//')"
    grep -qx -- "${anchor}" <<<"${slugs}" || doc_link_failures+="${link} (no such anchor) "
  done < <(grep -oE '\]\([^):]*\)' "${doc}" | sed 's/^](//; s/)$//' | sort -u)

  if ((doc_links_checked == 0)); then
    fail "${doc} still links to the documents it hands off to" "${empty_note}"
  elif [[ -z "${doc_link_failures}" ]]; then
    pass "every relative link and anchor in ${doc} resolves"
  else
    fail "every relative link and anchor in ${doc} resolves" "${doc_link_failures}"
  fi
}

# Fenced blocks by info string, matching the runbook groups' extractor. Only
# ```bash blocks are commands. The second argument names the document to read;
# without one it is the metrics reference ($METRICS_DOC, set by that group).
metrics_fenced() {
  local want="$1" doc="${2:-${METRICS_DOC}}"
  awk -v want="${want}" '
    /^```/ { if (in_block) { in_block = 0 } else { in_block = (substr($0, 4) == want) } ; next }
    in_block' "${doc}"
}

# Every gh invocation in a document (the metrics reference by default), as a (requested fields, jq program)
# pair. Continuation lines are joined first; the jq programs themselves span
# several physical lines inside their quotes, so the whole block set is read as
# one string rather than line by line. A new invocation starts at each `gh`
# token, which is what separates the `gh api` inside the review-friction loop
# from the `gh pr list` that feeds it.
metrics_jq_records() {
  metrics_fenced bash "${1:-${METRICS_DOC}}" | awk -v RS=$'\a' '
    {
      text = $0
      sep = sprintf("%c", 2)
      fieldsep = sprintf("%c", 3)
      recsep = sprintf("%c", 4)
      quote = sprintf("%c", 39)
      gsub(/\\\n[ \t]*/, " ", text)
      gsub(/(^|[ \t(\n])gh /, sep "&", text)
      n = split(text, segment, sep)
      for (i = 1; i <= n; i++) {
        seg = segment[i]
        jqre = "--jq " quote
        if (!match(seg, jqre)) continue
        rest = substr(seg, RSTART + RLENGTH)
        end = index(rest, quote)
        if (end == 0) continue
        program = substr(rest, 1, end - 1)
        fields = ""
        if (match(seg, /--json [A-Za-z0-9,]+/))
          fields = substr(seg, RSTART + 7, RLENGTH - 7)
        printf "%s%s%s%s", fields, fieldsep, program, recsep
      }
    }
  '
}

# Every gh invocation in a document, whole: continuation lines joined, split at
# each `gh` token the same way as above, one record per invocation.
metrics_gh_commands() {
  metrics_fenced bash "$1" | awk -v RS=$'\a' '
    {
      text = $0
      sep = sprintf("%c", 2)
      recsep = sprintf("%c", 4)
      gsub(/\\\n[ \t]*/, " ", text)
      gsub(/(^|[ \t(\n])gh /, sep "&", text)
      n = split(text, segment, sep)
      for (i = 2; i <= n; i++) {
        seg = segment[i]
        sub(/^[ \t(\n]/, "", seg)
        printf "%s%s", seg, recsep
      }
    }
  '
}

# Field names a jq program reads. Only the head of a dotted chain counts:
# `.author.login` reads the `author` object gh was asked for, and `login` is a
# key inside it rather than a second thing to request.
metrics_program_fields() {
  awk -v RS=$'\a' '
    {
      text = $0
      while (match(text, /\.[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)*/)) {
        chain = substr(text, RSTART + 1, RLENGTH - 1)
        split(chain, part, ".")
        print part[1]
        text = substr(text, RSTART + RLENGTH)
      }
    }
  ' | sort -u
}

# Spelled-out counts, for the sentences that say how many files something covers.
# The document counts in words and the tree counts in lines, which is exactly the
# pair that drifts silently: adding a manifest entry is a one-line diff and
# rewording a paragraph around it is not.
NUMBER_WORDS=(zero one two three four five six seven eight nine ten eleven
  twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen twenty)

number_word() {
  local n="$1"
  if ((n >= 0 && n < ${#NUMBER_WORDS[@]})); then
    printf '%s' "${NUMBER_WORDS[n]}"
  fi
}

# One job's block out of a workflow: from `  <job>:` to the next two-space key.
cicd_job() {
  awk -v job="$2" '
    $0 == "  " job ":" { in_job = 1; next }
    in_job && /^  [A-Za-z0-9_-]+:/ { exit }
    in_job { print }
  ' "$1"
}

# The keys directly under a workflow's top-level `on:`.
cicd_triggers() {
  awk '
    /^on:/ { in_on = 1; next }
    in_on && /^[^[:space:]#]/ { exit }
    in_on && /^  [A-Za-z_]+:/ { sub(/^  /, ""); sub(/:.*/, ""); print }
  ' "$1" | sort | tr '\n' ' ' | sed 's/ $//'
}

# ---------------------------------------------------------------------------
group "Root-login model (AGENTS.md: 'Do not weaken the image's security model')"
# The image ships a known default root password. That is safe only because every
# remote, graphical and local-escalation path to root is closed at the same
# time. All four closures live in this tree.

assert_present "sshd refuses root password authentication" \
  "${CONTAINERFILE}" 'PermitRootLogin[[:space:]]+prohibit-password' \
  "the sshd drop-in no longer pins PermitRootLogin prohibit-password"

assert_present "the sshd drop-in is written under /etc/ssh/sshd_config.d/" \
  "${CONTAINERFILE}" '/etc/ssh/sshd_config\.d/'

assert_present "pam_wheel.so use_uid is enabled in /etc/pam.d/su" \
  "${CONTAINERFILE}" 'pam_wheel\\?\.so use_uid' \
  "Arch ships this line commented out; without the sed that uncomments it, any local account can su to root"

# Naming one PAM service is not enough, and the missing half is invisible to the
# assertion above because both files' lines read identically. util-linux's su
# authenticates a login shell against /etc/pam.d/su-l -- su(1) lists it as "PAM
# configuration file if --login is specified" -- and Arch ships that file with
# the same line commented out. Editing /etc/pam.d/su alone restricts `su root`
# and leaves `su - root` open to any local account, which is the form this
# repository's own prose reaches for when it describes the risk.
assert_present "the pam_wheel edit covers /etc/pam.d/su-l, which is what \`su -\` authenticates against" \
  "${CONTAINERFILE}" 'for pamfile in /etc/pam\.d/su /etc/pam\.d/su-l' \
  "a login shell uses /etc/pam.d/su-l; editing only /etc/pam.d/su leaves \`su - root\` unrestricted"

# `sed` exits 0 having changed nothing, and renovate.json automerges
# docker.io/archlinux/archlinux digest bumps, so an upstream change to either
# file's wording would turn the edit above into a no-op behind a green build.
# The check that the line ended up active is what makes that a red build.
assert_present "the pam_wheel edit is verified, not assumed" \
  "${CONTAINERFILE}" 'pam_wheel\.so use_uid is not active in' \
  "nothing fails the build when the sed matches nothing, which is how a base-image change removes this control silently"

# No display manager refuses root by itself: Arch's PAM files for all of them
# include system-login, which accepts any account with a valid password. Each
# desktop stage adds the rule for its own login screen, so each is checked in
# its own stage; a whole-file search would let one stage answer for the other.
# GDM has several PAM files, so the gnome stage's step has its own checks below.
greeter_flavors="gnome"
for greeter in "kde /usr/lib/pam.d/plasmalogin" "xfce /etc/pam.d/lightdm"; do
  greeter_flavors+=" ${greeter%% *}"
  greeter_stage="${greeter%% *}"
  greeter_pam="${greeter#* }"
  greeter_steps="$(stage_instructions "${greeter_stage}")"
  if grep -Fq -- "sed -i '1i auth required pam_succeed_if.so uid ne 0 quiet_success' ${greeter_pam} &&" <<<"${greeter_steps}"; then
    pass "the ${greeter_stage} login screen refuses root in ${greeter_pam}"
  else
    fail "the ${greeter_stage} login screen refuses root in ${greeter_pam}" \
      "the ${greeter_stage} stage does not add pam_succeed_if.so uid ne 0 to ${greeter_pam}, so root can log in graphically"
  fi
  if grep -Fq -- "root is not refused in ${greeter_pam} after the edit" <<<"${greeter_steps}"; then
    pass "the ${greeter_stage} login screen edit is verified, not assumed"
  else
    fail "the ${greeter_stage} login screen edit is verified, not assumed" \
      "nothing fails the ${greeter_stage} build when the edit to ${greeter_pam} does not take effect"
  fi
done

assert_equal "every desktop flavor's login screen is checked for refusing root" \
  "${greeter_flavors}" "${DESKTOP_FLAVORS}"

# GDM reads a different PAM file for each way to log in. The gnome stage's step
# is run here on a scratch copy of the files Arch's gdm 51.2 ships, cut down to
# the lines that decide the result, so what is checked is the edited files and
# not the wording of the step.
GDM_LOGIN_SERVICES="gdm-autologin gdm-fingerprint gdm-password gdm-smartcard"
gdm_step="$(stage_instructions gnome | grep -F '/usr/lib/pam.d/')"
assert_equal "the gnome stage has exactly one step that edits GDM's PAM files" \
  "$(grep -c . <<<"${gdm_step}")" "1"
gdm_work="$(mktemp -d)" || exit 1
gdm_cmd="${gdm_step#RUN }"
gdm_cmd="${gdm_cmd//\/usr\/lib\/pam.d/${gdm_work}/pam.d}"

# gdm_pam_files -- put the shipped files back.
gdm_pam_files() {
  local service
  rm -rf -- "${gdm_work}/pam.d"
  mkdir -p "${gdm_work}/pam.d"
  for service in ${GDM_LOGIN_SERVICES}; do
    printf '%s\n' '#%PAM-1.0' '' 'auth include system-local-login' \
      'account include system-local-login' >"${gdm_work}/pam.d/${service}"
  done
  printf '%s\n' '#%PAM-1.0' '' \
    'auth required pam_succeed_if.so audit quiet_success user ingroup gdm:gnome-initial-setup' \
    'account required pam_succeed_if.so audit quiet_success user ingroup gdm:gnome-initial-setup' \
    >"${gdm_work}/pam.d/gdm-launch-environment"
}

# gdm_first_rule <service> <auth|account> -- the first active rule of that kind.
gdm_first_rule() {
  awk -v kind="$2" '$1 == kind { print; exit }' "${gdm_work}/pam.d/$1"
}

gdm_pam_files
cp -- "${gdm_work}/pam.d/gdm-launch-environment" "${gdm_work}/launch-environment.shipped"
if [[ -n "${gdm_step}" ]] && bash -c "${gdm_cmd}" >/dev/null 2>&1; then
  pass "the GDM root refusal step succeeds on the files Arch ships"
else
  fail "the GDM root refusal step succeeds on the files Arch ships"
fi
for gdm_service in ${GDM_LOGIN_SERVICES}; do
  for gdm_kind in auth account; do
    assert_equal "${gdm_service} refuses root before any other ${gdm_kind} rule" \
      "$(gdm_first_rule "${gdm_service}" "${gdm_kind}")" \
      "${gdm_kind} required pam_succeed_if.so uid ne 0 quiet_success"
  done
  assert_equal "${gdm_service} keeps the rules Arch ships" \
    "$(grep -c 'include system-local-login' "${gdm_work}/pam.d/${gdm_service}")" "2"
done
if cmp -s "${gdm_work}/pam.d/gdm-launch-environment" "${gdm_work}/launch-environment.shipped"; then
  pass "gdm-launch-environment, which starts the login screen itself, is left as Arch ships it"
else
  fail "gdm-launch-environment, which starts the login screen itself, is left as Arch ships it"
fi

# A gdm release that adds a way to log in, or drops one, stops the build.
gdm_pam_files
printf 'auth include system-local-login\n' >"${gdm_work}/pam.d/gdm-passkey"
if bash -c "${gdm_cmd}" >/dev/null 2>&1; then
  fail "a GDM login file nothing protects fails the build"
else
  pass "a GDM login file nothing protects fails the build"
fi
gdm_pam_files
rm -f -- "${gdm_work}/pam.d/gdm-password"
if bash -c "${gdm_cmd}" >/dev/null 2>&1; then
  fail "a GDM login file that is no longer shipped fails the build"
else
  pass "a GDM login file that is no longer shipped fails the build"
fi
# An edit that changes nothing stops the build too: sed exits 0 either way.
gdm_pam_files
mkdir -p "${gdm_work}/bin"
printf '#!/bin/sh\nexit 0\n' >"${gdm_work}/bin/sed"
chmod +x "${gdm_work}/bin/sed"
if PATH="${gdm_work}/bin:${PATH}" bash -c "${gdm_cmd}" >/dev/null 2>&1; then
  fail "the GDM root refusal is verified after the edit, not assumed"
else
  pass "the GDM root refusal is verified after the edit, not assumed"
fi
rm -rf -- "${gdm_work}"

assert_present "the root password is expired on first use" \
  "${CONTAINERFILE}" 'passwd --expire root'

# The default password must never be extended to a non-root account: Arch's
# sshd ships PasswordAuthentication yes, so a default *user* password would be
# remotely exploitable on every published image.
#
# `chpasswd` is how the Containerfile sets the root password today, but it is
# not the only spelling: `useradd -p` and `usermod -p` take a crypt hash
# directly and would set one without the word appearing anywhere. Both are
# matched too, so the assertion covers the property rather than one command.
#
# The root exclusion is anchored on a non-word character (or start of line)
# because a bare `root:` also matches an account named `svcroot`, `nonroot` or
# anything else ending in those four letters -- exactly the account this is
# supposed to refuse.
default_password_set="$(grep -En 'chpasswd|(useradd|usermod)[^|;&]*[[:space:]]-p[[:space:]]' "${CONTAINERFILE}" |
  grep -v '^[0-9]*:[[:space:]]*#' | grep -vE "(^|[^[:alnum:]_])root:")"
if [[ -z "${default_password_set}" ]]; then
  pass "no default password is set for a non-root account"
else
  fail "no default password is set for a non-root account" \
    "a password is set for something other than root: ${default_password_set//$'\n'/ | }"
fi

# Every assertion above reads the Containerfile, and the Containerfile is not
# the only way these files reach the image. `COPY system_files/ /` lands in
# base-core *before* the sshd drop-in and the pam_wheel sed below it, so a file
# committed under system_files/ can contradict each control without a single
# suspicious line appearing in the Containerfile -- the same blind spot the
# package-source group further down already reasons about, applied to the four
# closures the root password rests on:
#
#   - an sshd drop-in sorting ahead of 10-no-root-password.conf wins, because
#     sshd uses the first obtained value for a keyword and Arch's stock
#     sshd_config leaves PermitRootLogin commented;
#   - an /etc/pam.d/su with no pam_wheel line at all leaves the sed with
#     nothing to uncomment, and sed exits 0 having changed nothing;
#   - an /etc/shadow (or passwd/group) carries a credential directly, which the
#     check above cannot see because it reads the Containerfile.
#
# None of these exists today. Introducing one is a change to the root-login
# model whatever it contains, so it should be a decision rather than a diff
# nobody looked at -- the same standard the pacman configuration check holds.
shipped_login_config="$(find system_files \
  \( -path '*/etc/ssh*' \
  -o -path '*/etc/pam.d*' \
  -o -path '*/etc/security*' \
  -o -path '*/etc/sudoers*' \
  -o -name 'shadow' -o -name 'gshadow' -o -name 'passwd' -o -name 'group' \) \
  2>/dev/null)"
if [[ -z "${shipped_login_config}" ]]; then
  pass "no sshd, PAM, sudoers or account-database file is shipped through system_files/"
else
  fail "no sshd, PAM, sudoers or account-database file is shipped through system_files/" \
    "found: ${shipped_login_config//$'\n'/ | }"
fi

# ---------------------------------------------------------------------------
group "A build step that reports a problem on stderr also stops the build"

# Each check the Containerfile makes on the image it is building prints to
# stderr and then runs `exit 1`. Without the `exit 1` the message scrolls past
# and the image is published anyway, and nothing else notices: the assertions
# that look for a check's error text are still satisfied. So every write to
# stderr must be followed, in the same block, by a plain `exit 1;` before the
# `fi` or `}` that closes it. A branch also ends at `elif` and `else`, a loop
# body at `done`, and a write outside any block ends with its instruction, so
# it fails too. An `exit 1` behind `||` or `&&`, or inside a nested block, does
# not count: it may not run.
#
# This reads shell as text, not as a shell does: it knows quotes, comments,
# line continuations and the words above. It does not read here-documents.

# Containerfile text on stdin -> the number of each line that writes to stderr
# and does not reach `exit 1`, one per line; "unclosed quote at line N" when it
# lost track of the quoting, so that it cannot pass by skipping the rest.
stderr_without_exit() {
  awk '
    function report(d,   n, i, at) {
      n = split(pending[d], at, " ")
      for (i = 1; i <= n; i++) print at[i]
      pending[d] = ""
    }
    function close_block() { if (depth > 0) report(depth--) }
    function open_block() { pending[++depth] = ""; command = 1; plain = 1 }
    function end_word(   w, was_plain) {
      if (word == "") return
      w = word
      word = ""
      if (w ~ /(>&2|\/dev\/stderr)$/) pending[depth] = pending[depth] " " NR
      if (exiting) { exiting = (exiting == 1 && w == "1") ? 2 : 0; return }
      if (!command) return
      was_plain = plain
      plain = 0
      if (w == "then" || w == "do" || w == "{") open_block()
      else if (w == "else") { close_block(); open_block() }
      else if (w == "elif") close_block()
      else if (w == "fi" || w == "done" || w == "}") { close_block(); command = 0 }
      else if (w == "RUN" || w ~ /^--/) plain = was_plain
      else if (w != "if" && w != "!") {
        command = 0
        if (w == "exit" && was_plain) exiting = 1
      }
    }
    function operator(op) {
      end_word()
      if (op == ";" && exiting == 2) pending[depth] = ""
      exiting = 0
      command = 1
      plain = (op == ";")
    }
    function end_instruction() {
      end_word()
      while (depth > 0) report(depth--)
      report(0)
      if (quote != "") print "unclosed quote at line " NR
      quote = ""
      command = 1
      plain = 0
      exiting = 0
    }
    BEGIN { command = 1; depth = 0 }
    /^[[:space:]]*#/ { next }
    {
      line = $0
      continued = sub(/\\[[:space:]]*$/, "", line)
      for (i = 1; i <= length(line); i++) {
        c = substr(line, i, 1)
        following = substr(line, i + 1, 1)
        if (quote != "") {
          if (c == "\\" && quote == "\"") i++
          else if (c == quote) quote = ""
        }
        else if (c == "\"" || c == "\047") { quote = c; word = word "_" }
        else if (c == "\\") { word = word "_" following; i++ }
        else if (c == "#" && word == "") break
        else if (c == " " || c == "\t") end_word()
        else if (c == ">") {
          word = word c
          if (following == ">" || following == "&") { word = word following; i++ }
        }
        else if ((c == "&" || c == "|") && following == c) { operator(c c); i++ }
        else if (index(";&|()", c)) operator(c)
        else word = word c
      }
      if (quote == "") end_word()
      if (!continued) end_instruction()
    }
    END { end_instruction() }
  ' | sort -n -u
}

# description, expected output, then the Containerfile text.
stderr_fixture_check() {
  assert_equal "stderr reader: $1" "$(stderr_without_exit <<<"$3")" "$2"
}
stderr_fixture_check "a write followed by exit 1 before fi passes" "" \
  $'RUN if x; then \\\n    echo bad >&2; \\\n    exit 1; \\\n  fi'
stderr_fixture_check "exit 1 replaced by true fails before fi" "2" \
  $'RUN if x; then \\\n    echo bad >&2; \\\n    true; \\\n  fi'
stderr_fixture_check "exit 1 replaced by true fails before }" "2" \
  $'RUN x || \\\n  { echo bad >&2; true; }\nRUN exit 1'
stderr_fixture_check "several writes, a command allowed to fail, then exit 1 pass" "" \
  $'RUN x || { echo a >&2; grep b c >&2 || true; echo d >/dev/stderr; exit 1; }'
stderr_fixture_check "a write to /dev/stderr counts" "1" \
  'RUN x || { echo bad >/dev/stderr; }'
stderr_fixture_check "exit 1 in quotes or in a comment does not count" "1" \
  $'RUN x || { echo "; exit 1; }" >&2; }\n# exit 1;'
stderr_fixture_check "exit 1 in a nested if does not count" "1" \
  'RUN x || { echo bad >&2; if y; then exit 1; fi; }'
stderr_fixture_check "exit 1 only in the else branch does not count" "1" \
  'RUN if x; then echo bad >&2; else exit 1; fi'
stderr_fixture_check "exit 1 behind || does not count" "1" \
  'RUN x || { echo bad >&2; y || exit 1; }'
stderr_fixture_check "a write outside any block fails" "1" \
  'RUN x || echo bad >&2'
# shellcheck disable=SC2016 # ${y} is text in the fixture, not to be expanded
stderr_fixture_check "\${name} and find's {} do not open or close a block" "" \
  'RUN x || { echo ${y} >&2; find z -exec rm {} +; exit 1; }'
stderr_fixture_check "a quote left open is reported" "unclosed quote at line 1" \
  "RUN echo 'open"

assert_equal "every ${CONTAINERFILE} block that writes to stderr reaches exit 1" \
  "$(stderr_without_exit <"${CONTAINERFILE}")" ""

# The reader has to see each of the real file's writes for the line above to
# mean anything: with every `exit 1` gone, it must report all of them.
stderr_writes="$(grep -nE '>&2|/dev/stderr' "${CONTAINERFILE}" |
  grep -v '^[0-9]*:[[:space:]]*#' | cut -d: -f1)"
if [[ -n "${stderr_writes}" ]]; then
  assert_equal "with every exit 1 removed, each ${CONTAINERFILE} write to stderr is reported" \
    "$(sed 's/exit 1;/true;/g' "${CONTAINERFILE}" | stderr_without_exit)" "${stderr_writes}"
else
  fail "the stderr rule reads ${CONTAINERFILE}" "no write to stderr was found, so it checked nothing"
fi

# ---------------------------------------------------------------------------
group "Homebrew shell integration (the fourth path to root, alongside the three above)"
# /etc/profile.d and /etc/fish/conf.d run in every login shell on the machine,
# root's included. The Homebrew prefix those fragments put on PATH is extracted
# for UID 1000, and Homebrew requires its prefix to be writable by the user
# running it, so the ownership guard in both fragments is the only thing
# stopping whoever owns that prefix from executing code in every other
# account's shell -- the same console-only argument the root password rests on,
# reached from a local session instead of a keyboard.
#
# It is asserted here because it has already been weakened once by accident.
# The first version tested the prefix with `[ -O ]`, which dereferences, so a
# symlink planted by the prefix owner answered for whatever root-owned target
# it pointed at. Nothing failed; the guard simply stopped guarding.

BREW_SETUP_DROPIN="system_files/usr/lib/systemd/system/brew-setup.service.d/10-private-tmp.conf"
BREW_SH="system_files/etc/profile.d/homebrew.sh"
BREW_FISH="system_files/etc/fish/conf.d/homebrew.fish"

for fragment in "${BREW_SH}" "${BREW_FISH}"; do
  assert_present "${fragment} reads each path entry's own owner" \
    "${fragment}" 'stat -c %u -- ' \
    "ownership is no longer read with a non-dereferencing stat"

  # `-O` and `-x` answer for a symlink's target, and `stat -L` asks the same
  # question the same way. Which target that is, is the prefix owner's choice.
  assert_absent "${fragment} makes no dereferencing ownership test" \
    "${fragment}" '(\[|test)[[:space:]]+-O[[:space:]]|stat[[:space:]]+[^|;&]*-L' \
    "a dereferencing test decides trust from a path the untrusted owner picked"

  # Removing a guard call and leaving the invocation behind is a one-line edit
  # that restores the original hole, and changes neither fragment's shape
  # enough for anything else in CI to notice. Neither fragment can carry a
  # coverage floor to catch it: .coverage-thresholds.json covers the shebanged
  # entry points under scripts/ and system_files/usr, and the cases that do
  # exercise these two source a copy of the fragment inside a mount namespace,
  # so the traced lines are not attributed to the checked-out path.
  fragment_active="$(grep -Ev '^[[:space:]]*#' "${fragment}")"
  guarded="$(grep -Ec -- '__arch_bootc_brew_trusted[[:space:]]+/' <<<"${fragment_active}")"
  invoked="$(grep -Ec -- 'brew shellenv' <<<"${fragment_active}")"
  assert_equal "${fragment} runs brew only behind the ownership guard" \
    "${guarded}" "${invoked}"
done

# Both fragments are executed by a test rather than only read by one. A test
# file that stops naming the fragment it covers, or stops existing, fails here.
assert_present "the POSIX fragment is executed by a test" \
  "tests/test-homebrew-profile.sh" 'system_files/etc/profile\.d/homebrew\.sh'

assert_present "the fish fragment is executed by a test" \
  "tests/test-homebrew-shell-integration.sh" 'system_files/etc/fish/conf\.d/homebrew\.fish'

# Everything below this point is about a payload this repository does not write
# and cannot read at any revision: ublue-os/brew's /system_files, which arrives
# whole through a `COPY --from`. The checks come in that order -- first what the
# payload contains, then the two files out of it this repository acts on.
#
# The inventory is the outer one. The two checks after it read one named file
# each out of eleven, and the COPY lands further down the Containerfile than the
# root-login controls, so a payload that added /etc/sudoers.d/brew, an
# /etc/pam.d/ file or a second unit would satisfy both of them and ship anyway.
# brew-payload.manifest is the list somebody read; the build compares the
# payload against it and fails on any difference, before the COPY runs.
BREW_MANIFEST="brew-payload.manifest"

# Reading the payload without copying it needs it to be a named stage. Renovate
# tracks the digest on a `FROM` with the same `dockerfile` manager that tracked
# it on the `COPY --from=` (docs/renovate.md, "What is tracked"), so the pin is
# not weakened by moving -- but an unpinned or unnamed one would be.
assert_present "the brew payload arrives as a digest-pinned named stage" \
  "${CONTAINERFILE}" '^FROM ghcr\.io/ublue-os/brew:[^@[:space:]]+@sha256:[0-9a-f]{64} AS brew$' \
  "the payload is no longer a digest-pinned stage, so nothing can mount it to read it"

assert_present "the COPY takes the payload from that same stage" \
  "${CONTAINERFILE}" '^COPY --from=brew[[:space:]]+/system_files[[:space:]]+/$' \
  "the COPY names an image again, so what is inspected and what is copied can differ"

assert_present "the payload's whole file list is checked against a manifest" \
  "${CONTAINERFILE}" 'no longer matches brew-payload\.manifest' \
  "nothing compares the payload's file list, so a new file arrives unreviewed"

assert_present "the check reads the payload from the stage, not from a second copy" \
  "${CONTAINERFILE}" '--mount=type=bind,from=brew,source=/system_files' \
  "the inventory check no longer bind-mounts the stage it is supposed to inspect"

assert_present "the check reads the manifest out of the build context" \
  "${CONTAINERFILE}" "--mount=type=bind,source=${BREW_MANIFEST}," \
  "the manifest is not mounted, so the comparison has nothing to compare against"

# A walk restricted to regular files and symlinks is the shape of this check that
# looks right and is not: `COPY --from=brew` puts a FIFO, a socket or a device
# node in / as readily as a file, and one the walk never lists is one the
# comparison cannot fail on. Asserted both ways -- that the inverted form is
# there, and that the enumerated form has not come back -- because the second is
# what a well-meaning edit would reintroduce.
assert_present "the inventory counts every non-directory entry" \
  "${CONTAINERFILE}" "find \\. ! -type d -printf" \
  "the walk no longer covers FIFOs, sockets and device nodes in the payload"

assert_absent "the inventory does not enumerate the file types it accepts" \
  "${CONTAINERFILE}" 'find \. \\\( -type f' \
  "the walk is back to regular files and symlinks, so a special file would pass unseen"

# Checking after the COPY would still fail the build, but only after the
# unreviewed files were already in the image's root and the preset had run.
brew_copy_line="$(grep -n '^COPY --from=brew[[:space:]]' "${CONTAINERFILE}" | head -1 | cut -d: -f1)"
brew_inventory_line="$(grep -n 'no longer matches brew-payload.manifest' "${CONTAINERFILE}" |
  head -1 | cut -d: -f1)"
if [[ -n "${brew_copy_line}" && -n "${brew_inventory_line}" ]] &&
  ((brew_inventory_line < brew_copy_line)); then
  pass "the inventory check runs before the COPY that lands the payload"
else
  fail "the inventory check runs before the COPY that lands the payload" \
    "inventory check at line ${brew_inventory_line:-none}, COPY at line ${brew_copy_line:-none}"
fi

# The manifest's contents are not restated here -- a copy of a list checked
# against the list is not an assertion. What is checked is that it is still
# shaped like the thing the build compares against, and that it is joined to the
# two narrower checks below: those name files out of this same payload, and a
# manifest that stopped listing one of them would leave them green while the
# file they read had quietly gone.
if [[ ! -f "${BREW_MANIFEST}" ]]; then
  fail "the brew payload manifest exists" "${BREW_MANIFEST} is not in the tree"
else
  manifest_paths="$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "${BREW_MANIFEST}" | grep -v '^$')"
  if [[ -z "${manifest_paths}" ]]; then
    fail "the brew payload manifest lists files" \
      "${BREW_MANIFEST} has no entries, so the build would reject every payload"
  else
    pass "the brew payload manifest lists files"
  fi

  # The build compares against `find -printf '%P\n'`, which is relative. A
  # leading slash fails the build rather than passing it, but it fails it in a
  # container build an hour into CI instead of here.
  absolute_entries="$(grep '^/' <<<"${manifest_paths}" || true)"
  if [[ -z "${absolute_entries}" ]]; then
    pass "every manifest entry is relative to the payload root"
  else
    fail "every manifest entry is relative to the payload root" \
      "absolute: ${absolute_entries//$'\n'/ | }"
  fi
fi

# The image also receives shell integration this repository did not write.
# ublue-os/brew's /system_files carries /etc/profile.d/brew.sh,
# /etc/profile.d/brew-bash-completion.sh and
# /usr/share/fish/vendor_conf.d/ublue-brew.fish -- none guarded, all reading the
# prefix brew-setup.service chowns to 1000:1000 -- and it arrives through
# `COPY --from`. That is why the assertions above cannot reach it: they name
# files in this tree, and those three are not in this tree at any revision.
#
# The guarded fragments do not displace them either. The filenames differ, so
# all of them are sourced, and /etc/profile.d is read in collation order, which
# puts brew-bash-completion.sh and brew.sh ahead of homebrew.sh.
#
# What *is* in this tree is the Containerfile step that removes them and then
# fails the build on a fourth, so that is what is asserted here.
VENDORED_BREW_FRAGMENTS=(
  /etc/profile.d/brew.sh
  /etc/profile.d/brew-bash-completion.sh
  /usr/share/fish/vendor_conf.d/ublue-brew.fish
)

# Join line continuations first: the removal is one multi-line RUN, and a
# line-at-a-time grep would report the step present when only its first path
# survived an edit.
containerfile_joined="$(sed -e :a -e '/\\$/N; s/\\\n//; ta' "${CONTAINERFILE}")"
brew_removal="$(grep -E '^[[:space:]]*RUN[[:space:]]+rm -f' <<<"${containerfile_joined}" |
  grep -F -- '/etc/profile.d/brew.sh')"

if [[ -z "${brew_removal}" ]]; then
  fail "the Containerfile removes ublue-os/brew's own shell integration" \
    "no RUN step removes /etc/profile.d/brew.sh"
else
  not_removed=""
  for vendored in "${VENDORED_BREW_FRAGMENTS[@]}"; do
    grep -qF -- "${vendored}" <<<"${brew_removal}" || not_removed+="${vendored} "
  done
  if [[ -z "${not_removed}" ]]; then
    pass "the Containerfile removes ublue-os/brew's own shell integration"
  else
    fail "the Containerfile removes ublue-os/brew's own shell integration" \
      "still shipped: ${not_removed}"
  fi
fi

# Each of them is in the manifest too, because they do arrive; what proves they
# left again is the removal below. A manifest that stopped listing one would mean
# the payload had stopped shipping it -- at which point the removal is removing
# nothing, and the sweep beside it is the only thing left watching.
if [[ -n "${manifest_paths:-}" ]]; then
  unlisted=""
  for vendored in "${VENDORED_BREW_FRAGMENTS[@]}"; do
    grep -qxF -- "${vendored#/}" <<<"${manifest_paths}" || unlisted+="${vendored} "
  done
  if [[ -z "${unlisted}" ]]; then
    pass "the manifest lists the fragments the removal below deletes"
  else
    fail "the manifest lists the fragments the removal below deletes" \
      "not in ${BREW_MANIFEST}: ${unlisted}"
  fi
fi

# Removing them before the COPY that creates them is a no-op that leaves every
# assertion above green, so the order is asserted rather than assumed.
brew_removal_line="$(grep -n 'rm -f /etc/profile.d/brew.sh' "${CONTAINERFILE}" | head -1 | cut -d: -f1)"
if [[ -n "${brew_copy_line}" && -n "${brew_removal_line}" ]] &&
  ((brew_removal_line > brew_copy_line)); then
  pass "the removal runs after the COPY that brings the fragments in"
else
  fail "the removal runs after the COPY that brings the fragments in" \
    "COPY at line ${brew_copy_line:-none}, removal at line ${brew_removal_line:-none}"
fi

# The list above is this digest's inventory. The sweep is what covers the next
# one: it fails the build on anything under the three shell-integration
# directories that names brew and is not one of the two guarded fragments.
assert_present "an unguarded fragment from a later brew digest fails the build" \
  "${CONTAINERFILE}" 'unguarded Homebrew shell integration in the image' \
  "the sweep that catches a fragment the removal list does not name is gone"

assert_present "the sweep exempts only this repository's two guarded fragments" \
  "${CONTAINERFILE}" 'grep -vxF -e /etc/profile\.d/homebrew\.sh -e /etc/fish/conf\.d/homebrew\.fish' \
  "the sweep's allowlist no longer names exactly the two guarded fragments"

# The same payload's brew-setup.service creates that prefix, and it stages a
# 154MB tarball through the fixed path /tmp/homebrew as root. `mkdir -p` exits 0
# on an existing symlink, so an account that claims the name first has root
# extract through it and has its own files copied into the prefix the unit then
# chowns to UID 1000 -- which the ownership guard above cannot refuse, because
# after the chown they are owned by the user whose shell it is. The drop-in is
# the containment; these three assertions are what notices if it, or the
# build-time check backstopping it, goes away.
assert_present "brew-setup.service stages the payload in a private /tmp" \
  "${BREW_SETUP_DROPIN}" '^PrivateTmp=yes$' \
  "the drop-in no longer contains the staging path the payload uses"

# Same join as the fragments above: the drop-in below and the build-time check
# beside it are written against a unit that comes from the payload, so the
# manifest listing it is what says that unit is still expected to arrive.
if [[ -n "${manifest_paths:-}" ]]; then
  if grep -qxF -- 'usr/lib/systemd/system/brew-setup.service' <<<"${manifest_paths}"; then
    pass "the manifest lists the unit the drop-in contains"
  else
    fail "the manifest lists the unit the drop-in contains" \
      "usr/lib/systemd/system/brew-setup.service is not in ${BREW_MANIFEST}"
  fi
fi

assert_present "a missing or weakened drop-in fails the build" \
  "${CONTAINERFILE}" 'is missing or does not set PrivateTmp=yes' \
  "nothing checks that the drop-in reached the image"

# PrivateTmp= contains /tmp and /var/tmp and nothing else, and the unit is not in
# this tree at any revision -- only the build sees the digest that landed.
assert_present "a payload that stages elsewhere fails the build" \
  "${CONTAINERFILE}" 'no longer stages under /tmp or /var/tmp' \
  "a payload bump could move staging out of PrivateTmp's reach unnoticed"

# Checking before the COPY reads the previous digest's unit, or no unit at all,
# and leaves every assertion above green.
brew_staging_line="$(grep -n 'no longer stages under /tmp or /var/tmp' "${CONTAINERFILE}" |
  head -1 | cut -d: -f1)"
if [[ -n "${brew_copy_line}" && -n "${brew_staging_line}" ]] &&
  ((brew_staging_line > brew_copy_line)); then
  pass "the staging check runs after the COPY that brings the unit in"
else
  fail "the staging check runs after the COPY that brings the unit in" \
    "COPY at line ${brew_copy_line:-none}, staging check at line ${brew_staging_line:-none}"
fi

# ---------------------------------------------------------------------------
group "Signature chain (docs/ci-cd.md, docs/security/SECURITY-AI.md)"

assert_present "the published repositories require a sigstore signature" \
  "${POLICY}" '"type": "sigstoreSigned"'

assert_present "the signature is bound to the repository that published it" \
  "${POLICY}" '"signedIdentity": \{"type": "matchRepository"\}'

# cosign.pub at the repository root is the single source of truth; the
# Containerfile COPYs it to the path policy.json names. If those two paths ever
# disagree, verification fails closed on the installed system rather than here,
# so compare them directly.
policy_key_path="$(sed -nE 's/.*"keyPath": "([^"]+)".*/\1/p' "${POLICY}" | head -1)"
copied_key_path="$(sed -nE 's/^COPY[[:space:]]+cosign\.pub[[:space:]]+([^[:space:]]+).*/\1/p' "${CONTAINERFILE}" | head -1)"
assert_equal "policy.json keyPath matches where the Containerfile copies cosign.pub" \
  "${copied_key_path}" "${policy_key_path}"

assert_present "cosign.pub is a public key" "cosign.pub" 'BEGIN PUBLIC KEY'

# The key must not be duplicated under system_files/: two copies rot apart on
# rotation, and the Containerfile comment says so explicitly.
duplicated_keys="$(find system_files -name 'cosign.pub' -o -name '*.pub' -type f 2>/dev/null)"
if [[ -z "${duplicated_keys}" ]]; then
  pass "cosign.pub is not duplicated under system_files/"
else
  fail "cosign.pub is not duplicated under system_files/" \
    "found: ${duplicated_keys//$'\n'/ | }"
fi

# The private half stays out of Git. The first rule in .gitignore is what keeps
# a cosign.key generated at the repository root (docs/ci-cd.md) out of
# `git status` and `git add -A`; drop or narrow it and the key is one routine
# commit from being published. --no-index asks the ignore rules alone, so this
# holds whether or not a key exists in the checkout.
if git check-ignore -q --no-index -- cosign.key; then
  pass "cosign.key is ignored by Git"
else
  fail "cosign.key is ignored by Git" "no .gitignore rule matches cosign.key"
fi

# A renamed copy of the private key (a backup, a pre-rotation key kept for
# reference) is exactly as secret as the key itself, and the exact-name rule
# above does not match it. The pattern must keep covering those names without
# swallowing the public key, which is committed on purpose.
if git check-ignore -q --no-index -- cosign.key.old-backup; then
  pass "a renamed copy of cosign.key is ignored by Git"
else
  fail "a renamed copy of cosign.key is ignored by Git" \
    "no .gitignore rule matches cosign.key.old-backup"
fi

if git check-ignore -q --no-index -- cosign.pub; then
  fail "cosign.pub is not ignored by Git" "a .gitignore rule matches the public key"
else
  pass "cosign.pub is not ignored by Git"
fi

# The signature rule is scoped to this repository's own published images, one
# key per flavor, and not to the whole ghcr.io/danathar account: a namespace
# key matches every repository under it, so the owner's other projects --
# signed with their own keys, or keyless -- would be refused on an arch-bootc
# host (#514). build.yml publishes ${IMAGE_REGISTRY}/${IMAGE_NAME}-${flavor},
# both taken from the GitHub context at run time, so the owner and repository
# name are spelled out here; a fork changes them alongside the policy files
# (docs/ci-cd.md). The flavor list is read from the build matrix, so adding a
# flavor fails here until both policy files cover it.
signed_registry="ghcr.io/danathar"
signed_repo="arch-bootc"
signed_flavors="$(sed -n 's/^[[:space:]]*flavor:[[:space:]]*\[\(.*\)\].*/\1/p' "${BUILD_WORKFLOW}" |
  tr -d ' ' | tr ',' '\n' | sed '/^$/d' | sort -u)"
signed_expected_keys="$(awk -v prefix="${signed_registry}/${signed_repo}-" '{ print prefix $0 }' <<<"${signed_flavors}" |
  LC_ALL=C sort -u | tr '\n' ' ')"
signed_expected_keys="${signed_expected_keys% }"
if [[ -z "${signed_flavors}" ]]; then
  fail "the published flavors can be read from ${BUILD_WORKFLOW}" "the flavor matrix extraction is empty"
elif ! command -v jq >/dev/null 2>&1 || ! jq -e . "${POLICY}" >/dev/null 2>&1; then
  fail "policy.json requires a signature for exactly the repositories build.yml publishes" \
    "jq is not on PATH or ${POLICY} is not valid JSON"
else
  assert_equal "policy.json requires a signature for exactly the repositories build.yml publishes" \
    "$(jq -r '.transports.docker | keys[]' "${POLICY}" | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')" \
    "${signed_expected_keys}"
  # The repositories that require a signature and the repositories configured
  # to locate signatures have to be the same ones.
  assert_equal "registries.d configures sigstore attachments for exactly the repositories policy.json protects" \
    "$(sed -nE 's/^[[:space:]]+(ghcr\.io\/[^:[:space:]]+):[[:space:]]*$/\1/p' "${REGISTRIES_D}" | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')" \
    "${signed_expected_keys}"

  # The checks above read the keys, and the sigstoreSigned/matchRepository/
  # keyPath checks at the top of this group are satisfied by any ONE entry.
  # With several entries, one flavor's rule could become insecureAcceptAnything,
  # point at another key, or lose its identity binding while every check stays
  # green, and that flavor would install unsigned images. So every entry has to
  # be exactly the one rule, naming the key the Containerfile installs.
  signed_rule="$(jq -cn --arg key "${copied_key_path}" \
    '[{type: "sigstoreSigned", keyPath: $key, signedIdentity: {type: "matchRepository"}}]')"
  assert_equal "every policy.json repository entry is exactly the sigstoreSigned rule for ${copied_key_path:-the copied key}" \
    "$(jq -r --argjson rule "${signed_rule}" \
      '.transports.docker | to_entries[] | select(.value != $rule) | "\(.key): \(.value | tojson)"' "${POLICY}" |
      tr '\n' ' ' | sed 's/ $//')" ""

  # docs/ci-cd.md: "Every other repository is left at insecureAcceptAnything",
  # which is what keeps `bootc switch` / `podman pull` of any other image
  # working. A reject default (or a reject on the local daemon) would refuse
  # every third-party image on an installed host.
  assert_equal "policy.json leaves every other image at insecureAcceptAnything, as docs/ci-cd.md says" \
    "$(jq -c '[.default, .transports["docker-daemon"][""]]' "${POLICY}")" \
    '[[{"type":"insecureAcceptAnything"}],[{"type":"insecureAcceptAnything"}]]'

  # The fork steps have to name every file this script compares with the policy.
  # docs/customizations.md is one, and a fork that leaves it alone fails this
  # script, so its images are never built. A clone made with the guide has two
  # remotes, and there `gh secret set` stops unless it is told the repository.
  # shellcheck disable=SC2016 # literal backticks
  assert_present "docs/ci-cd.md's fork steps include docs/customizations.md" \
    "docs/ci-cd.md" '^[0-9]+\. In `docs/customizations\.md`, ' \
    "a fork that follows the numbered steps fails the signature-gated check on docs/customizations.md"
  assert_present "docs/ci-cd.md's signing-secret command names the repository" \
    "docs/ci-cd.md" '^gh secret set SIGNING_SECRET --env production-signing -R <your-user>/<your-repo> < cosign\.key$' \
    "without -R, gh refuses to choose between the origin and upstream remotes"

  # containers/image reads the repositories only from under `docker:`. Both key
  # checks around this one match by indentation, so they hold without that line,
  # and then no signature is ever looked up and every update is refused.
  assert_equal "registries.d lists the repositories under docker:, the key they are read from" \
    "$(grep -E '^[^#[:space:]]' "${REGISTRIES_D}" | tr '\n' ' ' | sed 's/ $//')" "docker:"

  # Without use-sigstore-attachments: true, containers/image never fetches the
  # signature, so a sigstoreSigned rule refuses every pull of that flavor. The
  # key list above holds with the value flipped to false, dropped, or replaced
  # by another setting, so read every setting under every repository.
  assert_equal "registries.d enables sigstore attachments, and sets nothing else, for every protected repository" \
    "$(awk '
      /^  [^ ]/ { repo = $1; sub(/:$/, "", repo); next }
      /^    [^ ]/ { line = $0; sub(/^ +/, "", line); print repo " " line }
    ' "${REGISTRIES_D}" | LC_ALL=C sort | tr '\n' '|')" \
    "$(awk '{ print $0 " use-sigstore-attachments: true" }' <<<"${signed_expected_keys// /$'\n'}" |
      LC_ALL=C sort | tr '\n' '|')"
fi

# ---------------------------------------------------------------------------
group "Vendored Flathub remote (docs/customizations.md, docs/renovate.md)"
# The second piece of third-party key material this repository ships, and the
# only one nothing read until now. `system_files/etc/flatpak/remotes.d/
# flathub.flatpakrepo` carries Flathub's signing key inline, and the
# `COPY system_files/ /` in base-core is the only thing that installs it: there
# is no `flatpak remote-add` anywhere in the tree, and docs/renovate.md records
# that the file is deliberately vendored rather than curled during the build,
# with no Renovate datasource watching it. So whatever this file says is what
# every desktop install trusts, and it changes only by hand.
#
# Every failure mode below is silent. flatpak reads the files under
# remotes.d/ while configuring remotes; one that it cannot parse -- wrong group
# header, a name that is not `*.flatpakrepo` -- simply does not become a remote,
# and the image builds, boots and passes every other check in this suite with
# no Flathub configured at all. A key that has been replaced is quieter still:
# the file keeps its shape, `grep GPGKey=` keeps matching, and the only thing
# that changed is which signatures the machine will accept.
#
# The fingerprint is therefore checked by computing it, not by grepping for a
# blob. That is plain OpenPGP: the decoded key starts with an old-format public
# key packet (tag 6, two-byte length), and a v4 fingerprint is the SHA-1 of
# 0x99, that length, and the packet body -- so coreutils is enough and no gpg
# binary has to be present for this to run everywhere the rest of the suite
# does.

FLATHUB_REMOTES_D="system_files/etc/flatpak/remotes.d"
FLATHUB_REPO="${FLATHUB_REMOTES_D}/flathub.flatpakrepo"
# Flathub's published signing-key fingerprint, and the repository URL the key
# signs for. Both are upstream constants: a diff that moves either of them is
# repointing every desktop install's application source and must be read as
# that rather than as a file edit.
FLATHUB_KEY_FINGERPRINT="6E5C05D979C76DAF93C081354184DD4D907A7CAE"
FLATHUB_URL="https://dl.flathub.org/repo/"

# A file in this directory whose name does not end in .flatpakrepo is not a
# remote definition; it is a file flatpak walks past. Catching that here is the
# difference between "the remote is missing" being a failed check and being a
# support question from someone whose `flatpak install` cannot find anything.
flathub_stray="$(find "${FLATHUB_REMOTES_D}" -type f ! -name '*.flatpakrepo' 2>/dev/null)"
if [[ -z "${flathub_stray}" ]]; then
  pass "every file under ${FLATHUB_REMOTES_D} is a .flatpakrepo definition"
else
  fail "every file under ${FLATHUB_REMOTES_D} is a .flatpakrepo definition" \
    "found: ${flathub_stray//$'\n'/ | }"
fi

# The remote's name comes from the filename, not from anything inside the file,
# and docs/customizations.md promises the remote is pre-configured -- which is
# only useful to a reader who can then type `flatpak install flathub ...`.
# Renaming the file renames the remote and leaves the documentation describing
# something that is not there.
flathub_definitions="$(find "${FLATHUB_REMOTES_D}" -type f -name '*.flatpakrepo' -printf '%f\n' 2>/dev/null | sort | tr '\n' ' ')"
assert_equal "the vendored definition is named for the 'flathub' remote" \
  "${flathub_definitions% }" "flathub.flatpakrepo"

if [[ ! -f "${FLATHUB_REPO}" ]]; then
  fail "${FLATHUB_REPO} exists" "the vendored Flathub remote is gone"
else
  pass "${FLATHUB_REPO} exists"

  # GKeyFile syntax: the keys are only read under this exact group header.
  flathub_first_line="$(grep -m1 -v '^[[:space:]]*$' "${FLATHUB_REPO}")"
  assert_equal "the definition opens with the [Flatpak Repo] group header" \
    "${flathub_first_line}" "[Flatpak Repo]"

  flathub_url_count="$(grep -c '^Url=' "${FLATHUB_REPO}")"
  flathub_key_count="$(grep -c '^GPGKey=' "${FLATHUB_REPO}")"
  assert_equal "the definition sets Url exactly once" "${flathub_url_count}" "1"
  assert_equal "the definition sets GPGKey exactly once" "${flathub_key_count}" "1"

  flathub_url="$(sed -n 's/^Url=//p' "${FLATHUB_REPO}" | head -1)"
  assert_equal "the remote points at Flathub's repository" \
    "${flathub_url}" "${FLATHUB_URL}"

  flathub_key_b64="$(sed -n 's/^GPGKey=//p' "${FLATHUB_REPO}" | head -1)"
  if [[ ! "${flathub_key_b64}" =~ ^[A-Za-z0-9+/]+={0,2}$ ]]; then
    fail "GPGKey is a single line of base64" \
      "the value is empty, wrapped across lines, or contains non-base64 characters"
  else
    pass "GPGKey is a single line of base64"

    flathub_work="$(mktemp -d)"
    # Decoded with a redirect rather than a pipeline on purpose: under
    # `set -o pipefail` a reader that stops early (od -N3, head -c) sends
    # base64 a SIGPIPE and the pipeline reports 141 on a tree that is fine --
    # the same race the assert_present comment at the top of this file
    # describes.
    flathub_key_bin="${flathub_work}/flathub-key.gpg"
    if ! base64 -d <<<"${flathub_key_b64}" >"${flathub_key_bin}" 2>/dev/null; then
      fail "GPGKey decodes as base64" "base64 -d rejected the value"
    else
      pass "GPGKey decodes as base64"

      # 0x99 = old-format packet header, tag 6 (public key), two-byte length.
      flathub_header="$(od -An -tu1 -N3 "${flathub_key_bin}")"
      read -r flathub_tag flathub_len_hi flathub_len_lo <<<"${flathub_header}"
      if [[ "${flathub_tag:-}" != "153" || -z "${flathub_len_lo:-}" ]]; then
        fail "the decoded key begins with an OpenPGP public-key packet" \
          "first bytes were '${flathub_header// /,}', expected a 153 (0x99) tag"
      else
        pass "the decoded key begins with an OpenPGP public-key packet"

        flathub_packet_bytes=$((3 + flathub_len_hi * 256 + flathub_len_lo))
        flathub_decoded_bytes="$(wc -c <"${flathub_key_bin}")"
        if (( flathub_decoded_bytes < flathub_packet_bytes )); then
          fail "the public-key packet is complete" \
            "header claims ${flathub_packet_bytes} bytes, only ${flathub_decoded_bytes} decoded"
        else
          pass "the public-key packet is complete"

          flathub_fingerprint="$(head -c "${flathub_packet_bytes}" "${flathub_key_bin}" \
            | sha1sum | cut -d' ' -f1 | tr 'a-f' 'A-F')"
          assert_equal "the vendored key is Flathub's published signing key" \
            "${flathub_fingerprint}" "${FLATHUB_KEY_FINGERPRINT}"
        fi
      fi
    fi
    rm -rf -- "${flathub_work}"
  fi
fi

# Vendoring is the point: docs/renovate.md and docs/customizations.md both say
# this file is not fetched over the network during the build. A reintroduced
# fetch would restore exactly the build-time dependency on an unauthenticated
# download that vendoring removed, and would do it while both documents went on
# claiming otherwise.
assert_absent "the Flathub definition is not fetched during the build" \
  "${CONTAINERFILE}" 'dl\.flathub\.org|flathub\.flatpakrepo' \
  "an active Containerfile line fetches or writes the repo definition that system_files/ already vendors"

assert_absent "no build step adds the remote imperatively" \
  "${CONTAINERFILE}" 'flatpak[[:space:]]+remote-add'

# Nothing else installs it. If this COPY moves or narrows, the file is in the
# repository and on no image, and every check above still passes.
assert_present "system_files/ is copied into the image" \
  "${CONTAINERFILE}" '^COPY[[:space:]]+system_files/[[:space:]]+/$'

# The Containerfile comment beside the remote calls `base` "the flatpak-less
# CLI image" and says the definition is inert there. That is a claim about the
# package lists, which live in different files and move independently, so join
# the two: the desktop flavors install flatpak, base does not.
flathub_flavors_with_flatpak=""
for list in packages-*.txt; do
  [[ -f "${list}" ]] || continue
  if grep -Eq '^[[:space:]]*flatpak[[:space:]]*$' "${list}"; then
    flathub_flavors_with_flatpak+="${list} "
  fi
done
assert_equal "the flavors that install flatpak are the desktop ones, and base is not among them" \
  "${flathub_flavors_with_flatpak% }" \
  "$(tr ' ' '\n' <<<"${DESKTOP_FLAVORS}" | sed 's/.*/packages-&.txt/' | tr '\n' ' ' | sed 's/ $//')"

# ---------------------------------------------------------------------------
group "bootc provenance (AGENTS.md: 'bootc provenance')"

bootc_version="$(sed -nE 's/^ARG BOOTC_VERSION=(.+)$/\1/p' "${CONTAINERFILE}" | head -1)"
bootc_commit="$(sed -nE 's/^ARG BOOTC_COMMIT=(.+)$/\1/p' "${CONTAINERFILE}" | head -1)"

if [[ "${bootc_version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  pass "BOOTC_VERSION is a pinned release tag (${bootc_version})"
else
  fail "BOOTC_VERSION is a pinned release tag" "found '${bootc_version}'"
fi

if [[ "${bootc_commit}" =~ ^[0-9a-f]{40}$ ]]; then
  pass "BOOTC_COMMIT is a full 40-character commit SHA"
else
  fail "BOOTC_COMMIT is a full 40-character commit SHA" "found '${bootc_commit}'"
fi

assert_present "bootc is built from the canonical upstream repository" \
  "${CONTAINERFILE}" 'git clone .*https://github\.com/bootc-dev/bootc\.git'

# The tag-to-commit check is a supply-chain control, not a formality: a git tag
# is mutable and bootc runs as root on every machine booting this image. It has
# to refuse the build, not warn.
# Here-string rather than a pipe into `grep -q`, for the SIGPIPE reason
# explained in assert_present above.
mismatch_branch="$(grep -A3 -E 'if \[ "\$\{bootc_head\}" != "\$\{BOOTC_COMMIT\}" \]' "${CONTAINERFILE}")"
if grep -q 'exit 1' <<<"${mismatch_branch}"; then
  pass "a re-pointed bootc tag fails the build rather than warning"
else
  fail "a re-pointed bootc tag fails the build rather than warning" \
    "the BOOTC_COMMIT mismatch branch does not exit non-zero"
fi

# What the bootc build leaves in the image, and so what every daily update
# downloads (issue #909): no debug data, no test program, and binaries whose
# mtime moves only with the pin. The build is one RUN, so its text is compared
# in order: the touch has to follow the install that would reset the mtimes.
bootc_build="$(stage_instructions base-core | grep -F 'make -C /tmp/bootc ')"
assert_equal "base-core has exactly one bootc build step" "$(grep -c . <<<"${bootc_build}")" "1"
assert_equal "bootc is built without debug data, and only what a system uses is installed" \
  "$(grep -oE '[^&]*make -C /tmp/bootc [^&]*' <<<"${bootc_build}" | sed -E 's/^ +| +$//g')" \
  "CARGO_PROFILE_RELEASE_DEBUG=false make -C /tmp/bootc bin install install-ostree-hooks"
# shellcheck disable=SC2016 # literal: the build's shell expands it
bootc_touch='touch -d "@$(git -C /tmp/bootc show -s --format=%ct "${BOOTC_COMMIT}")" /usr/bin/bootc /usr/bin/system-reinstall-bootc /usr/lib/bootc/initramfs-setup &&'
if [[ "${bootc_build}" == *"make -C /tmp/bootc "*" && ${bootc_touch}"* ]]; then
  pass "the installed bootc binaries get the time of the pinned commit"
else
  fail "the installed bootc binaries get the time of the pinned commit" \
    "no '${bootc_touch}' follows the install, so identical binaries are downloaded again every day"
fi

# ---------------------------------------------------------------------------
group "Package freshness and sources (AGENTS.md: 'Package freshness and the build cache')"

assert_present "PACMAN_CACHE_BUST is declared" \
  "${CONTAINERFILE}" '^ARG PACMAN_CACHE_BUST='

# The cache bust has to precede the first full system upgrade. If package
# installation ever moves above it, a cached layer silently ships a stale,
# unpatched package set -- the remote layer cache cannot know Arch's live
# repositories changed underneath it.
# The literal string searched for is a Containerfile ARG reference, so it must
# stay unexpanded here.
# shellcheck disable=SC2016
cache_bust_line="$(grep -n 'cache-bust ${PACMAN_CACHE_BUST}' "${CONTAINERFILE}" | head -1 | cut -d: -f1)"
first_syu_line="$(grep -n 'pacman -Syu' "${CONTAINERFILE}" | grep -v ':[[:space:]]*#' | head -1 | cut -d: -f1)"
if [[ -n "${cache_bust_line}" && -n "${first_syu_line}" ]] && ((cache_bust_line < first_syu_line)); then
  pass "the cache bust precedes the first pacman -Syu (line ${cache_bust_line} before ${first_syu_line})"
else
  fail "the cache bust precedes the first pacman -Syu" \
    "cache bust at line '${cache_bust_line:-none}', first pacman -Syu at line '${first_syu_line:-none}'"
fi

# Both of these have to look beyond the Containerfile. `COPY system_files/ /`
# lands in the base stage *before* the desktop stages run their own
# `pacman -Syu`, so a pacman.conf or pacman.d fragment copied in through that
# tree can redirect those installs without a single suspicious line appearing
# in the Containerfile itself.
shopt -s globstar nullglob
copied_files=("${CONTAINERFILE}" system_files/**)
shopt -u globstar nullglob

assert_absent_in "no third-party pacman signing key is imported" \
  'pacman-key' "${copied_files[@]}"

assert_absent_in "no third-party pacman repository is configured" \
  '^[^#]*Server[[:space:]]*=[[:space:]]*(https?|rsync)://' "${copied_files[@]}"

# A pacman configuration file arriving through system_files/ is a change to
# where packages come from, which is T3 whatever its contents. None exists
# today; introducing one should be a decision, not a diff nobody looked at.
pacman_config="$(find system_files -path '*pacman*' 2>/dev/null)"
if [[ -z "${pacman_config}" ]]; then
  pass "no pacman configuration is shipped through system_files/"
else
  fail "no pacman configuration is shipped through system_files/" \
    "found: ${pacman_config//$'\n'/ | }"
fi

# The kernel loads regulatory.db, which only wireless-regdb ships, to learn each
# country's Wi-Fi rules. Without it every machine stays on the restricted world
# defaults. The Wi-Fi stack is in the base package list, so this is too.
if grep -qx 'wireless-regdb' packages-base.txt; then
  pass "wireless-regdb, which holds the Wi-Fi rules per country, is in packages-base.txt"
else
  fail "wireless-regdb, which holds the Wi-Fi rules per country, is in packages-base.txt" \
    "no wireless-regdb line in packages-base.txt, so the kernel logs 'failed to load regulatory.db'"
fi

# ---------------------------------------------------------------------------
group "Service enablement layout (AGENTS.md: 'Service enablement policy')"

assert_absent "systemctl preset-all is not used" \
  "${CONTAINERFILE}" 'systemctl preset-all'

# Not calling preset-all does not stop presets: systemd applies them itself on
# the first boot of every installed machine, because the image ships no
# /etc/machine-id. Arch's 90-systemd.preset enables systemd-networkd, so the
# image needs a preset that sorts before it and says no. The first matching line
# wins across all preset files.
PRESET_FILE="system_files/usr/lib/systemd/system-preset/10-arch-bootc.preset"
for preset_unit in systemd-networkd.service systemd-networkd-wait-online.service; do
  # systemd takes the first line whose pattern matches the unit, so an earlier
  # `enable` line, a glob included, would win over the `disable` line.
  preset_first=""
  while read -r preset_verb preset_pattern _; do
    # shellcheck disable=SC2053 # the pattern is a glob, as systemd reads it
    if [[ "${preset_verb}" != [\#\;]* && "${preset_unit}" == ${preset_pattern} ]]; then
      preset_first="${preset_verb} ${preset_pattern}"
      break
    fi
  done <"${PRESET_FILE}"
  if [[ "${preset_first}" == "disable ${preset_unit}" ]]; then
    pass "the first-boot presets leave ${preset_unit} off"
  else
    fail "the first-boot presets leave ${preset_unit} off" \
      "the first line of ${PRESET_FILE} that matches it is '${preset_first:-none}', not 'disable ${preset_unit}', so it is enabled next to NetworkManager"
  fi
done

# The gnome group brings three packages that can share the screen or files over
# the network. The gnome stage's step has to say `disable` for them to both the
# system and the user presets, and stop the build when one is enabled anyway. It
# is run here on a scratch tree, with the real package layout: the units are
# there, and nothing links to them.
sharing_step="$(stage_instructions gnome | grep -F '10-arch-bootc-gnome.preset')"
assert_equal "the gnome stage has exactly one step that keeps network sharing off" \
  "$(grep -c . <<<"${sharing_step}")" "1"
sharing_work="$(mktemp -d)" || exit 1
sharing_cmd="${sharing_step#RUN }"
sharing_cmd="${sharing_cmd//\/usr\/lib\/systemd/${sharing_work}/usr/lib/systemd}"
sharing_cmd="${sharing_cmd//\/etc\//${sharing_work}/etc/}"
sharing_units="${sharing_work}/usr/lib/systemd"
mkdir -p "${sharing_units}/system/graphical.target.wants" "${sharing_units}/user/gnome-session.target.wants" \
  "${sharing_work}/etc/systemd/user/default.target.wants" "${sharing_work}/etc/xdg/autostart"
: >"${sharing_units}/system/gnome-remote-desktop.service"
: >"${sharing_units}/user/gnome-remote-desktop.service"
: >"${sharing_units}/user/gnome-user-share-webdav.service"
: >"${sharing_units}/user/rygel.service"
if [[ -n "${sharing_step}" ]] && bash -c "${sharing_cmd}" >/dev/null 2>&1; then
  pass "the network sharing step succeeds while the packages only ship their units"
else
  fail "the network sharing step succeeds while the packages only ship their units"
fi
for sharing_scope in system user; do
  assert_equal "the ${sharing_scope} presets turn off remote desktop, file sharing and media sharing" \
    "$(cat "${sharing_units}/${sharing_scope}-preset/10-arch-bootc-gnome.preset" 2>/dev/null)" \
    $'disable gnome-remote-desktop*\ndisable gnome-user-share*\ndisable rygel*'
done
for sharing_link in \
  usr/lib/systemd/system/graphical.target.wants/gnome-remote-desktop.service \
  usr/lib/systemd/user/gnome-session.target.wants/gnome-user-share-webdav.service \
  etc/systemd/user/default.target.wants/rygel.service \
  etc/xdg/autostart/rygel.desktop; do
  : >"${sharing_work}/${sharing_link}"
  if bash -c "${sharing_cmd}" >/dev/null 2>&1; then
    fail "the build stops when ${sharing_link} turns sharing on"
  else
    pass "the build stops when ${sharing_link} turns sharing on"
  fi
  rm -f -- "${sharing_work}/${sharing_link}"
done
rm -rf -- "${sharing_work}"

# brltty's install script writes a random key during the build, which would then
# be the same on every machine and readable in the published image.
if stage_instructions gnome | grep -Fx 'RUN rm -f /etc/brlapi.key' >/dev/null; then
  pass "the gnome stage ships no braille service key made during the build"
else
  fail "the gnome stage ships no braille service key made during the build" \
    "the gnome stage no longer removes /etc/brlapi.key"
fi

# Enablement symlinks belong in /usr/lib/systemd/system/<target>.wants/, not in
# /etc, which is machine-local state subject to a three-way merge on upgrade.
# `systemctl mask` legitimately writes to /etc and is exempt -- it is the
# documented exception, and the only thing that reliably survives a package
# upgrade.
#
# There is more than one route to the forbidden state, so match the state
# rather than one spelling of it: any reference to a .wants directory under
# /etc catches `ln -s` however it is split across lines, `install -d`, a
# redirect, or anything else that writes there.
assert_absent "nothing writes to a .wants directory under /etc/systemd/system" \
  "${CONTAINERFILE}" '/etc/systemd/system/[^[:space:]]*\.wants'

# `systemctl enable` writes its symlink under /etc by design, which is the
# state the layout policy exists to avoid. `mask` and `disable` are not
# affected.
assert_absent "systemctl enable is not used (enablement goes under /usr/lib)" \
  "${CONTAINERFILE}" '^[^#]*systemctl[[:space:]]+enable'

# The same state can be committed directly rather than created at build time.
etc_wants="$(find system_files/etc/systemd -path '*.wants*' 2>/dev/null)"
if [[ -z "${etc_wants}" ]]; then
  pass "no enablement symlink is committed under system_files/etc/systemd"
else
  fail "no enablement symlink is committed under system_files/etc/systemd" \
    "found: ${etc_wants//$'\n'/ | }"
fi

# A symlink placed by hand does what the unit's WantedBy= asks and nothing else.
# NetworkManager.service also has `Also=NetworkManager-dispatcher.service`, which
# `systemctl enable` would follow. NetworkManager starts the dispatcher over
# D-Bus by its alias name, so without the alias no dispatcher.d script ever runs.
if stage_instructions base-core | grep -F 'multi-user.target.wants/NetworkManager.service' |
  grep -F 'ln -sf /usr/lib/systemd/system/NetworkManager-dispatcher.service /usr/lib/systemd/system/dbus-org.freedesktop.nm-dispatcher.service ' >/dev/null; then
  pass "enabling NetworkManager also enables its dispatcher"
else
  fail "enabling NetworkManager also enables its dispatcher" \
    "base-core creates no dbus-org.freedesktop.nm-dispatcher.service, so scripts in /etc/NetworkManager/dispatcher.d never run"
fi

# `systemd-analyze verify` is the only thing that parses the unit files this
# repo ships, and it runs from two places that disagree about how they pick
# what to verify. The Containerfile derives the list (`find ... -maxdepth 1
# -type f`), so it cannot go stale. The Justfile's `lint` recipe names the two
# units literally, so a third unit file is verified by the image build and by
# nothing a developer runs locally -- and `just lint` is what CONTRIBUTING.md
# tells them to run before pushing.
UNIT_SRC_DIR="system_files/usr/lib/systemd/system"
shipped_units="$(find "${UNIT_SRC_DIR}" -maxdepth 1 -type f -exec basename {} \; \
  | sort | tr '\n' ' ')"
lint_units="$(grep -o 'systemd-analyze verify [^\\]*' "${JUSTFILE}" \
  | sed 's/^systemd-analyze verify //' \
  | tr ' ' '\n' | sed -n 's|^/usr/lib/systemd/system/||p' | sort | tr '\n' ' ')"
assert_equal "\`just lint\` verifies exactly the unit files this repo ships" \
  "${lint_units}" "${shipped_units}"

# The other half of that pair: if the image build ever grows a literal list too,
# both copies go stale together and nothing is left to notice.
assert_present "the image build derives its systemd-analyze list from the shipped units" \
  "${CONTAINERFILE}" 'find /tmp/shipped-units -maxdepth 1 -type f' \
  "the build no longer computes the unit list, so a new unit file can be skipped silently"

# avahi-daemon is the mDNS responder on the desktop flavors. systemd-resolved is
# one too by default, and two on one machine take each other's name for another
# host's: the boot test's journal shows avahi renaming the machine to
# archlinux-2.local. Each stage that enables avahi turns resolved's off.
for mdns_stage in ${DESKTOP_FLAVORS}; do
  if stage_instructions "${mdns_stage}" | grep -F 'multi-user.target.wants/avahi-daemon.service' |
    grep -F "printf '[Resolve]\nMulticastDNS=no\n' > /usr/lib/systemd/resolved.conf.d/10-arch-bootc-mdns.conf" >/dev/null; then
    pass "the ${mdns_stage} stage runs one mDNS responder, avahi"
  else
    fail "the ${mdns_stage} stage runs one mDNS responder, avahi" \
      "the step that enables avahi-daemon does not set MulticastDNS=no for systemd-resolved"
  fi
done

# `-maxdepth 1 -type f` means neither list reaches a drop-in, and a drop-in
# directory named for a unit that does not exist is not an error anywhere: not
# at build time, not at boot. It simply never applies. The directory name is the
# entire binding, so require that something else in the tree spells the unit it
# claims to extend -- the prune drop-in is bound by `Before=` in
# arch-bootc-prune-esp.service, the brew drop-in by the verification step in the
# Containerfile.
while IFS= read -r dropin_dir; do
  [[ -n "${dropin_dir}" ]] || continue
  dropin_unit="$(basename "${dropin_dir}")"
  dropin_unit="${dropin_unit%.d}"
  namers="$(grep -rlF -- "${dropin_unit}" "${CONTAINERFILE}" "${UNIT_SRC_DIR}" \
    | grep -v "^${dropin_dir}/" | tr '\n' ' ')"
  if [[ -n "${namers}" ]]; then
    pass "the ${dropin_unit} drop-in extends a unit this tree names elsewhere"
  else
    fail "the ${dropin_unit} drop-in extends a unit this tree names elsewhere" \
      "nothing outside ${dropin_dir} mentions ${dropin_unit}, so the drop-in may apply to nothing"
  fi
done < <(find "${UNIT_SRC_DIR}" -mindepth 1 -maxdepth 1 -type d -name '*.d' | sort)

# What each drop-in sets, section header included: systemd ignores a setting
# with no section above it and carries on, and `systemd-analyze verify` is not
# given these files. Without Wants= the cleanup does not run before an update.
assert_equal "the brew-setup.service drop-in sets PrivateTmp=yes where systemd reads it" \
  "$(grep -Ev '^[[:space:]]*(#|$)' "${BREW_SETUP_DROPIN}" | tr '\n' ' ')" \
  "[Service] PrivateTmp=yes "
assert_equal "an update starts the EFI cleanup and waits for it" \
  "$(grep -Ev '^[[:space:]]*(#|$)' "${UNIT_SRC_DIR}/bootc-fetch-apply-updates.service.d/10-prune-esp.conf" | tr '\n' ' ')" \
  "[Unit] Wants=arch-bootc-prune-esp.service After=arch-bootc-prune-esp.service "

# base-core appends a block to /etc/bash.bashrc that sources /etc/profile.d in
# shells that are not login shells. Arch's own scripts there call append_path,
# which exists only while /etc/profile runs, so the block has to supply it or
# every new terminal prints "append_path: command not found". The block is run
# here, against a stand-in profile.d, instead of being read as text.
bashrc_work="$(mktemp -d)" || exit 1
mkdir -p "${bashrc_work}/profile.d"
# shellcheck disable=SC2016  # written literally: the block's shell expands it
printf '%s\n' 'append_path /probe/bin' 'PROBE_RUNS="${PROBE_RUNS-}x"' \
  >"${bashrc_work}/profile.d/probe.sh"
bashrc_cmd="$(stage_instructions base-core | grep -oE "echo -e '[^']*' >> /etc/bash\.bashrc")"
bashrc_cmd="${bashrc_cmd//\/etc\/bash.bashrc/${bashrc_work}/rc}"
bashrc_cmd="${bashrc_cmd//\/etc\/profile.d/${bashrc_work}/profile.d}"
bash -c "${bashrc_cmd}"
# shellcheck disable=SC2016  # expanded by the shell under test
bashrc_report='. "$1"; echo "PATH=${PATH} runs=${PROBE_RUNS-} left=$(type -t append_path)"'
assert_equal "a terminal's shell sources profile.d scripts that call append_path, with no error" \
  "$(PATH=/usr/bin:/bin bash --norc -c "${bashrc_report}" _ "${bashrc_work}/rc" 2>&1)" \
  "PATH=/usr/bin:/bin:/probe/bin runs=x left="
assert_equal "a login shell, where /etc/profile already sourced them, does not source them again" \
  "$(PATH=/usr/bin:/bin bash --noprofile --login -c "${bashrc_report}" _ "${bashrc_work}/rc" 2>&1)" \
  "PATH=/usr/bin:/bin runs= left="
rm -rf -- "${bashrc_work}"

# AGENTS.md ("Service enablement policy"): each flavor re-runs a
# dangling-symlink check, `systemd-analyze verify`, and `bootc container lint`.
# A build target only runs its own stage chain, so those checks are hand copies
# of one RUN -- base-core's, and one in every `FROM base-core AS <flavor>`
# stage. The assertion above is satisfied by any one copy, so a copy edited on
# its own, or dropped from one flavor, passed. These read each stage separately.

# Every lint call is this one line. --fatal-warnings is what lets the lint fail
# the build: without it each warning is a line in a log nobody reads, and
# nonempty-run-tmp and var-tmpfiles both shipped that way. --skip runtime-deps
# is the single exception, for the chcon Arch does not ship (issue #425).
LINT_RUN='RUN bootc container lint --fatal-warnings --skip runtime-deps'
lint_lines="$(grep -E '^[[:space:]]*[^#[:space:]].*bootc container lint' "${CONTAINERFILE}")"
assert_equal "the Containerfile runs bootc container lint once in base-core and once in each flavor" \
  "$(grep -c . <<<"${lint_lines}")" "$(($(wc -w <<<"${DESKTOP_FLAVORS}") + 2))"
assert_equal "every bootc container lint call carries --fatal-warnings and skips only runtime-deps" \
  "$(grep -vxF "${LINT_RUN}" <<<"${lint_lines}")" ""

flavor_verify="$(stage_instructions base-core | grep -F 'systemd-analyze verify')"
assert_equal "base-core has exactly one unit-verify RUN to compare the flavors against" \
  "$(grep -c . <<<"${flavor_verify}")" "1"

while IFS= read -r flavor; do
  [[ -n "${flavor}" ]] || continue
  mapfile -t flavor_steps < <(stage_instructions "${flavor}")
  last_link=-1
  verify_at=-1
  for i in "${!flavor_steps[@]}"; do
    step="${flavor_steps[i]}"
    [[ "${step}" == *"ln -s"* ]] && last_link="${i}"
    [[ "${step}" == "${flavor_verify}" ]] && verify_at="${i}"
  done

  if ((verify_at >= 0)); then
    pass "the ${flavor} stage re-runs base-core's unit-verify RUN, unchanged"
  else
    fail "the ${flavor} stage re-runs base-core's unit-verify RUN, unchanged" \
      "no instruction in the ${flavor} stage is identical to base-core's systemd-analyze verify RUN"
  fi
  if ((verify_at < 0)); then
    : # reported just above; there is no step to place
  elif ((verify_at > last_link)); then
    pass "the ${flavor} stage verifies units after its last enablement symlink"
  else
    fail "the ${flavor} stage verifies units after its last enablement symlink" \
      "instruction $((last_link + 1)) creates a symlink the check at instruction $((verify_at + 1)) never sees"
  fi
  assert_equal "the ${flavor} stage ends with bootc container lint" \
    "${flavor_steps[-1]:-}" "${LINT_RUN}"
done < <(grep -oE '^FROM base-core AS [a-z][a-z0-9-]*' "${CONTAINERFILE}" | awk '{print $NF}')

# A flavor stage's `pacman -Syu` upgrades the kernel whenever Arch shipped one
# after base-core's daily rebuild, and the dracut pacman hook then builds the
# new kernel's initramfs in /boot, not in /usr/lib/modules/<kver>/, where
# bootc boots from. The kde and xfce builds of 2026-10-01 did exactly that
# (linux 7.2.7 -> 7.2.8); with --fatal-warnings the lint stopped them on
# nonempty-boot. Each flavor that installs packages carries one hand copy of
# the step that puts this right, after its last install.
kernel_step="$(stage_instructions kde | grep -F 'initramfs.img')"
assert_equal "the kde stage has exactly one kernel and initramfs step to compare the others against" \
  "$(grep -c . <<<"${kernel_step}")" "1"
while IFS= read -r flavor; do
  [[ -n "${flavor}" ]] || continue
  mapfile -t flavor_steps < <(stage_instructions "${flavor}")
  last_install=-1
  kernel_at=-1
  for i in "${!flavor_steps[@]}"; do
    [[ "${flavor_steps[i]}" =~ pacman\ -S[a-z]*\ .*--noconfirm\ [^-] ]] && last_install="${i}"
    [[ "${flavor_steps[i]}" == "${kernel_step}" ]] && kernel_at="${i}"
  done
  ((last_install >= 0)) || continue
  if ((kernel_at > last_install)); then
    pass "the ${flavor} stage rebuilds the kernel's initramfs and empties /boot after its last package install"
  else
    fail "the ${flavor} stage rebuilds the kernel's initramfs and empties /boot after its last package install" \
      "no copy of kde's kernel step follows instruction $((last_install + 1)), which can upgrade the kernel"
  fi
done < <(grep -oE '^FROM base-core AS [a-z][a-z0-9-]*' "${CONTAINERFILE}" | awk '{print $NF}')

# What the step does, run against a scratch tree: every /usr/lib/modules and
# /boot in it is redirected, and a dracut shim records its arguments in the
# file it is asked to write.
kernel_work="$(mktemp -d)"
kernel_work="$(cd -- "${kernel_work}" && pwd -P)"
kernel_cmd="${kernel_step#RUN }"
assert_equal "the kernel step names /usr/lib/modules exactly five times, all of which the scratch run redirects" \
  "$(grep -o '/usr/lib/modules' <<<"${kernel_cmd}" | grep -c .)" "5"
assert_equal "the kernel step names /boot exactly once, which the scratch run redirects" \
  "$(grep -o '/boot' <<<"${kernel_cmd}" | grep -c .)" "1"
kernel_cmd="${kernel_cmd//\/usr\/lib\/modules/${kernel_work}/modules}"
kernel_cmd="${kernel_cmd//\/boot/${kernel_work}/boot}"
mkdir -p "${kernel_work}/bin"
cat >"${kernel_work}/bin/dracut" <<'SHIM'
#!/bin/sh
printf '%s\n' "$*" >"$2"
SHIM
chmod +x "${kernel_work}/bin/dracut"
K="${kernel_work}/modules"
B="${kernel_work}/boot"

# An upgrade: the old kernel's directory holds only base-core's initramfs, the
# new one has no initramfs, and the hook's copies sit in /boot.
mkdir -p "${K}/7.2.7-arch1-1" "${K}/7.2.8-arch1-1/kernel" "${B}"
: >"${K}/7.2.7-arch1-1/initramfs.img"
: >"${K}/7.2.8-arch1-1/vmlinuz"
: >"${B}/vmlinuz-linux"
: >"${B}/initramfs-linux.img"
# /boot is not always only files: a package can leave a directory there, and
# the lint's nonempty-boot counts that too.
mkdir -p "${B}/grub"
: >"${B}/grub/grub.cfg"
if PATH="${kernel_work}/bin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1; then
  pass "after a kernel upgrade the kernel step succeeds"
else
  fail "after a kernel upgrade the kernel step succeeds"
fi
assert_equal "after a kernel upgrade the old kernel's leftover directory is gone" \
  "$(find "${K}" -mindepth 1 -maxdepth 1 -printf '%f\n')" "7.2.8-arch1-1"
assert_equal "after a kernel upgrade the new kernel's initramfs is built where bootc reads it, for that kernel" \
  "$(cat "${K}/7.2.8-arch1-1/initramfs.img" 2>/dev/null)" \
  "--force ${K}/7.2.8-arch1-1/initramfs.img 7.2.8-arch1-1"
assert_equal "after a kernel upgrade /boot is empty and still there" \
  "$(find "${B}" -mindepth 1 | grep -c .)/$([[ -d "${B}" ]] && echo dir)" "0/dir"

# No upgrade: base-core's initramfs is kept, not rebuilt.
rm -rf "${K}" "${B}"
mkdir -p "${K}/7.2.7-arch1-1" "${B}"
: >"${K}/7.2.7-arch1-1/vmlinuz"
printf 'from base-core\n' >"${K}/7.2.7-arch1-1/initramfs.img"
PATH="${kernel_work}/bin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1
assert_equal "without a kernel upgrade base-core's initramfs is left as it is" \
  "$(cat "${K}/7.2.7-arch1-1/initramfs.img")" "from base-core"

# Two kernels, or a directory that is more than a leftover initramfs, is not
# guessed at: the build stops.
mkdir -p "${K}/7.2.8-arch1-1"
: >"${K}/7.2.8-arch1-1/vmlinuz"
if PATH="${kernel_work}/bin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1; then
  fail "two kernels fail the kernel step"
else
  pass "two kernels fail the kernel step"
fi
rm -rf "${K}/7.2.8-arch1-1"
mkdir -p "${K}/extramodules"
: >"${K}/extramodules/initramfs.img"
: >"${K}/extramodules/zfs.ko"
mkdir -p "${K}/dotted"
: >"${K}/dotted/initramfs.img"
: >"${K}/dotted/.keep"
PATH="${kernel_work}/bin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1
assert_equal "a modules directory holding more than an initramfs is not removed" \
  "$(find "${K}/extramodules" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' ')" "initramfs.img zfs.ko "
assert_equal "a modules directory whose only other entry is a dotfile is not removed" \
  "$(find "${K}/dotted" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' ')" ".keep initramfs.img "

# No kernel at all stops the build as two do. Past the count check, dracut
# would be asked for an initramfs of an empty version and /boot would still be
# emptied, so the image would build with nothing to boot.
rm -rf "${K}" "${B}"
mkdir -p "${K}/7.2.7-arch1-1" "${B}"
: >"${K}/7.2.7-arch1-1/initramfs.img"
: >"${B}/vmlinuz-linux"
if PATH="${kernel_work}/bin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1; then
  fail "no kernel fails the kernel step"
else
  pass "no kernel fails the kernel step"
fi
assert_equal "with no kernel dracut is not run and /boot is left alone" \
  "$(find "${K}" -mindepth 1 | grep -c .)/$(find "${B}" -mindepth 1 -printf '%f\n')" "0/vmlinuz-linux"

# A dracut that fails stops the build. The step is one && chain, so a failure
# that a `;` or `|| true` let through would leave the new kernel without the
# initramfs bootc boots from, in an image that still built.
rm -rf "${K}" "${B}"
mkdir -p "${K}/7.2.8-arch1-1" "${B}" "${kernel_work}/failbin"
: >"${K}/7.2.8-arch1-1/vmlinuz"
: >"${B}/initramfs-linux.img"
printf '#!/bin/sh\nexit 1\n' >"${kernel_work}/failbin/dracut"
chmod +x "${kernel_work}/failbin/dracut"
if PATH="${kernel_work}/failbin:${PATH}" bash -c "${kernel_cmd}" >/dev/null 2>&1; then
  fail "a failing dracut fails the kernel step"
else
  pass "a failing dracut fails the kernel step"
fi
assert_equal "a failing dracut leaves /boot as it was" \
  "$(find "${B}" -mindepth 1 -printf '%f\n')" "initramfs-linux.img"
rm -rf "${kernel_work}"

# /run and /tmp are tmpfs on a booted system, and every stage refills them
# during the build (pacman's systemd-tmpfiles hook, the unit-verify RUN), so
# `bootc container lint` warned nonempty-run-tmp on every flavor. The
# reset is a hand copy in front of every lint call. A copy edited on its own,
# dropped from one stage, or moved away from the lint so that a later RUN
# writes to /run again after it would bring the warning back.
run_tmp_reset="$(stage_instructions base-core | grep -F 'find /run /tmp')"
assert_equal "base-core has exactly one /run and /tmp reset to compare the other stages against" \
  "$(grep -c . <<<"${run_tmp_reset}")" "1"
lint_calls=0
while IFS= read -r stage; do
  [[ -n "${stage}" ]] || continue
  mapfile -t stage_steps < <(stage_instructions "${stage}")
  for i in "${!stage_steps[@]}"; do
    [[ "${stage_steps[i]}" == "${LINT_RUN}" ]] || continue
    lint_calls=$((lint_calls + 1))
    assert_equal "the ${stage} stage empties /run and /tmp, unchanged, straight before bootc container lint" \
      "${stage_steps[i - 1]:-}" "${run_tmp_reset}"
  done
done < <(grep -oE '^FROM .* AS [a-z][a-z0-9-]*$' "${CONTAINERFILE}" | awk '{print $NF}')
assert_equal "every bootc container lint call was checked for the /run and /tmp reset" \
  "${lint_calls}" "$(grep -cxF "${LINT_RUN}" "${CONTAINERFILE}")"

# bootc copies /var out of the image only at install, and every `pacman -S`
# after base-core's `rm -rf /var` fills it again (package-owned directories,
# the fontconfig/ldconfig/AppStream caches pacman's hooks write), so the kde
# and xfce lint warned var-tmpfiles. The reset turns each directory no
# tmpfiles.d line names into one, then empties /var. It is a hand copy in
# front of every /run and /tmp reset, the same way that reset is a hand copy
# in front of every lint call; a copy dropped from a stage, edited on its own,
# or moved so that the /run and /tmp reset no longer follows it straight away
# would bring the warning back, or ship an unconverted directory.
var_reset="$(stage_instructions base-core | grep -F 'arch-bootc-var.conf')"
assert_equal "base-core has exactly one /var reset to compare the other stages against" \
  "$(grep -c . <<<"${var_reset}")" "1"
assert_present "the /var reset writes a tmpfiles.d line for each directory it is about to delete" \
  "${CONTAINERFILE}" "stat -c 'd \"%n\" %a %U %G -'"
assert_present "the /var reset writes a tmpfiles.d line for each symlink it is about to delete" \
  "${CONTAINERFILE}" "printf 'L \"%s\" - - - - %s"
var_resets=0
while IFS= read -r stage; do
  [[ -n "${stage}" ]] || continue
  mapfile -t stage_steps < <(stage_instructions "${stage}")
  for i in "${!stage_steps[@]}"; do
    [[ "${stage_steps[i]}" == "${LINT_RUN}" ]] || continue
    var_resets=$((var_resets + 1))
    assert_equal "the ${stage} stage empties /var, unchanged, straight before its /run and /tmp reset" \
      "${stage_steps[i - 2]:-}" "${var_reset}"
  done
done < <(grep -oE '^FROM .* AS [a-z][a-z0-9-]*$' "${CONTAINERFILE}" | awk '{print $NF}')
assert_equal "every bootc container lint call was checked for the /var reset" \
  "${var_resets}" "$(grep -cxF "${LINT_RUN}" "${CONTAINERFILE}")"

# The checks above pin the /var reset's TEXT: one copy, the same everywhere.
# What the text does was never run, so a change to the find exclusions, the
# covered-path lookup, the owner check or the final delete kept every copy
# identical and passed. Run base-core's copy against a scratch /var instead.
# Every "/var" in the RUN becomes the scratch tree's var/ and the tmpfiles.d
# file it appends to becomes a scratch file; a PATH shim stands in for
# systemd-tmpfiles --cat-config, and another for stat, so that one directory
# can report an owner with no name without needing root to create it. The
# copy is run by bash because /bin/sh is bash in the Arch image.
var_work="$(mktemp -d)"
var_work="$(cd -- "${var_work}" && pwd -P)"
var_cmd="${var_reset#RUN }"
assert_equal "the /var reset names /var exactly eight times, all of which the scratch run redirects" \
  "$(grep -o '/var' <<<"${var_cmd}" | grep -c .)" "8"
var_cmd="${var_cmd//\/var/${var_work}/var}"
var_cmd="${var_cmd//\/usr\/lib\/tmpfiles.d\/arch-bootc-var.conf/${var_work}/arch-bootc-var.conf}"
var_real_stat="$(command -v stat)"
mkdir -p "${var_work}/bin"
printf '#!/bin/sh\ncat "%s/tmpfiles.conf"\n' "${var_work}" >"${var_work}/bin/systemd-tmpfiles"
{
  printf "#!/bin/sh\nreal_stat='%s'\n" "${var_real_stat}"
  cat <<'SHIM'
for last; do :; done
case "${last}" in
  */orphan) printf 'd "%s" 755 UNKNOWN UNKNOWN -\n' "${last}" ;;
  *) exec "${real_stat}" "$@" ;;
esac
SHIM
} >"${var_work}/bin/stat"
chmod +x "${var_work}/bin/systemd-tmpfiles" "${var_work}/bin/stat"
var_user="$(id -un)"
var_group="$(id -gn)"
V="${var_work}/var"

# Covered: a path named with a trailing slash, one whose line is commented out
# (so it is NOT covered), /var/tmp, systemd's `L /var/run`, which only
# matches as written because resolving it gives /run, and a directory named
# through the /var/mail symlink, which only matches resolved. Uncovered: a
# package directory with a file in it, a nested spool, the filesystem
# package's /var/mail symlink (an `L` line with its target), and the /var/tmp
# directory's own contents, which are skipped. Home directories are skipped
# whole.
# Both symlinks point at directories that exist, as they do in the image:
# /var/mail is a symlink and not a directory even though `[ -d ]` says it is
# one, and the scan must not follow /var/run into what /run holds.
cat >"${var_work}/tmpfiles.conf" <<CONF
# /usr/lib/tmpfiles.d/var.conf
d ${V}/lib 0755 - - -
d ${V}/cache/fc/ 0755 - - -
q ${V}/tmp 1777 root root 30d
L ${V}/run - - - - ../run
d ${V}/mail/archive 0755 - - -
#d ${V}/spool 0755 - - -
CONF
mkdir -p "${V}/lib/pkgdir" "${V}/cache/fc" "${V}/spool/q/sub" "${V}/tmp/scratch" \
  "${V}/home/someone/cache" "${V}/roothome/.config" "${var_work}/run/systemd" \
  "${V}/spool/mail/archive"
chmod 0755 "${V}/cache" "${V}/spool" "${V}/spool/q"
chmod 1777 "${V}/spool/mail"
chmod 0750 "${V}/lib/pkgdir"
chmod 1770 "${V}/spool/q/sub"
: >"${V}/lib/pkgdir/state.db"
ln -s ../run "${V}/run"
ln -s spool/mail "${V}/mail"
printf 'd /kept 0755 root root -\n' >"${var_work}/arch-bootc-var.conf"

var_expected="$(printf 'd "%s" %s %s %s -\n' \
  "${V}/cache" 755 "${var_user}" "${var_group}" \
  "${V}/lib/pkgdir" 750 "${var_user}" "${var_group}"
printf 'L "%s" - - - - spool/mail\n' "${V}/mail"
printf 'd "%s" %s %s %s -\n' \
  "${V}/spool" 755 "${var_user}" "${var_group}" \
  "${V}/spool/mail" 1777 "${var_user}" "${var_group}" \
  "${V}/spool/q" 755 "${var_user}" "${var_group}" \
  "${V}/spool/q/sub" 1770 "${var_user}" "${var_group}")"
var_out="$(cd -- "${var_work}" && PATH="${var_work}/bin:${PATH}" bash -c "${var_cmd}" 2>&1)"
var_status=$?
assert_equal "the /var reset succeeds when every directory has a named owner" "${var_status}" "0"
assert_equal "the /var reset writes a d line, with mode and owner, for exactly the uncovered directories, and an L line for each uncovered symlink, sorted" \
  "$(sed '1d' "${var_work}/arch-bootc-var.conf")" "${var_expected}"
assert_equal "the /var reset appends to the tmpfiles.d file instead of replacing it" \
  "$(head -1 "${var_work}/arch-bootc-var.conf")" "d /kept 0755 root root -"
assert_equal "the /var reset prints the lines it adds to the build log" \
  "${var_out}" "${var_expected}"
assert_equal "the /var reset leaves /var itself in place and empty" \
  "$([[ -d "${V}" ]] && find "${V}" -mindepth 1 | grep -c .)" "0"

# An owner or group with no name cannot be written as a tmpfiles.d line that
# means the same thing on the booted system. The build must stop, before it
# writes anything or deletes anything.
rm -rf -- "${V}"
mkdir -p "${V}/lib/orphan" "${V}/lib/pkgdir"
printf 'd /kept 0755 root root -\n' >"${var_work}/arch-bootc-var.conf"
var_err="$(cd -- "${var_work}" && PATH="${var_work}/bin:${PATH}" bash -c "${var_cmd}" 2>&1 >/dev/null)"
var_status=$?
assert_equal "the /var reset fails the build on a directory whose owner has no name" \
  "$((var_status != 0))" "1"
assert_equal "the /var reset names that directory in its error" \
  "${var_err}" "$(printf '%s\n%s' "error: ${V} directory with an owner or group that has no name:" \
    "d \"${V}/lib/orphan\" 755 UNKNOWN UNKNOWN -")"
assert_equal "the /var reset writes no tmpfiles.d line when it fails" \
  "$(cat "${var_work}/arch-bootc-var.conf")" "d /kept 0755 root root -"
assert_equal "the /var reset deletes nothing when it fails" \
  "$(cd -- "${V}" && find . -mindepth 1 | sort | tr '\n' ' ')" "./lib ./lib/orphan ./lib/pkgdir "

# With nothing uncovered, a stage that installed no packages (base) must not
# create the tmpfiles.d file.
rm -rf -- "${V}" "${var_work}/arch-bootc-var.conf"
mkdir -p "${V}/lib"
var_out="$(cd -- "${var_work}" && PATH="${var_work}/bin:${PATH}" bash -c "${var_cmd}" 2>&1)"
var_status=$?
assert_equal "the /var reset succeeds with nothing to convert" "${var_status}" "0"
assert_equal "the /var reset prints nothing with nothing to convert" "${var_out}" ""
assert_equal "the /var reset creates no tmpfiles.d file with nothing to convert" \
  "$([[ -e "${var_work}/arch-bootc-var.conf" ]] && echo present || echo absent)" "absent"
rm -rf -- "${var_work}"

# ---------------------------------------------------------------------------
group "Workflow hygiene (docs/quality.md: zizmor findings that are easy to reintroduce)"

shopt -s nullglob
workflows=(.github/workflows/*.yml .github/workflows/*.yaml)
shopt -u nullglob

if ((${#workflows[@]} == 0)); then
  fail "workflow files were found to check" "no files matched .github/workflows/*.y*ml"
fi

unpinned=""
for workflow in "${workflows[@]}"; do
  while IFS= read -r line; do
    unpinned+="${workflow}: ${line}"$'\n'
  done < <(grep -E '^[[:space:]]*-?[[:space:]]*uses:' "${workflow}" |
    grep -vE 'uses:[[:space:]]*[^@]+@[0-9a-f]{40}([[:space:]]|$)')
done
if [[ -z "${unpinned}" ]]; then
  pass "every action is pinned to a full commit SHA"
else
  fail "every action is pinned to a full commit SHA" "${unpinned//$'\n'/ | }"
fi

# zizmor already catches these two, but they are the specific findings this
# repository has fixed once and could reintroduce, and this check runs on
# changes zizmor's path filter does not select.
checkout_steps="$(grep -c 'uses: actions/checkout@' "${workflows[@]}" 2>/dev/null | awk -F: '{total += $NF} END {print total + 0}')"
persist_false="$(grep -c 'persist-credentials: false' "${workflows[@]}" 2>/dev/null | awk -F: '{total += $NF} END {print total + 0}')"
assert_equal "every actions/checkout sets persist-credentials: false" \
  "${persist_false}" "${checkout_steps}"

for workflow in "${workflows[@]}"; do
  assert_absent "${workflow} does not use a privileged trigger" \
    "${workflow}" '^[[:space:]]*(pull_request_target|workflow_run):'
done

# Without an explicit cap a hung job runs until GitHub's 360-minute default
# kills it, holding the workflow's concurrency group for most of a day.
missing_timeouts=""
for workflow in "${workflows[@]}"; do
  job_count="$(awk '/^jobs:/ {in_jobs = 1; next} in_jobs && /^  [A-Za-z_][A-Za-z0-9_-]*:/ {count++} END {print count + 0}' "${workflow}")"
  timeout_count="$(grep -c '^[[:space:]]*timeout-minutes:' "${workflow}")"
  if ((timeout_count < job_count)); then
    missing_timeouts+="${workflow} has ${job_count} job(s) but ${timeout_count} timeout-minutes "
  fi
done
if [[ -z "${missing_timeouts}" ]]; then
  pass "every workflow job sets timeout-minutes"
else
  fail "every workflow job sets timeout-minutes" "${missing_timeouts}"
fi

# ---------------------------------------------------------------------------
group "Workflow token permissions (.github/policies/workflow-permissions.json: what each job's GITHUB_TOKEN may do)"

# docs/security/SECURITY-AI.md: "Workflow permissions are declared explicitly
# and minimally per job." The only record of what each job was meant to hold
# was the job itself, so widening a token was a one-line edit inside a file a
# reviewer may be reading for the step that changed. The policy file is a
# second copy, kept on purpose: every job's block has to match it exactly, in
# both directions, so a new scope needs two edits in the same pull request.
# The policy file is T3 in docs/risk-tiers.md.

WORKFLOW_POLICY=".github/policies/workflow-permissions.json"

# Every permissions block in a workflow, one line per scope:
#   J <tab> job                        -- each job under the top-level jobs: key
#   P <tab> owner <tab> scope <tab> level
# owner is `-` for the top-level block, otherwise the job id. An inline value
# (`read-all`, `{}`) is printed with scope `*`, and a block with no entries as
# `* <empty>`, so neither can pass as "nothing declared".
#
# A quoted key is unquoted first: YAML and Actions read `"permissions":` as
# `permissions:`, and missing that spelling would let a job gain a block this
# parser never sees. The job step is read off the file rather than assumed, so
# a workflow indented by four spaces is read as well as one indented by two.
# Only a key at exactly the job-key indent counts: a step input named
# `permissions` sits deeper and is not a token block.
#
# A job key, or the jobs: key itself, may carry a value. An anchor
# (`release: &release_job`) only names the block under it, so that block is
# read as usual. Anything else -- a flow mapping (`release: {permissions:
# ...}`) or an alias (`release: *other`) -- holds the job on the same line,
# where this parser does not look, so it is printed as `* <unreadable: ...>`
# and fails against any policy rather than reading as a job with no block.
wp_declared() {
  sed -E "s/^([[:space:]]*)[\"']([A-Za-z0-9_-]+)[\"']:/\1\2:/" "$@" | awk '
    function flush() {
      if (owner != "" && !entries) printf "P\t%s\t*\t<empty>\n", owner
      owner = ""
    }
    /^[[:space:]]*(#|$)/ { next }
    {
      match($0, /^ */)
      ind = RLENGTH
      key = ""
      value = ""
      if (match($0, /^ *[A-Za-z0-9_-]+:/)) {
        key = substr($0, ind + 1, RLENGTH - ind - 1)
        value = substr($0, RLENGTH + 1)
        sub(/^[[:space:]]+/, "", value)
        sub(/[[:space:]]*#.*$/, "", value)
        sub(/[[:space:]]+$/, "", value)
      }
    }
    owner != "" && ind > block_ind {
      if (key != "") { printf "P\t%s\t%s\t%s\n", owner, key, value; entries++ }
      next
    }
    owner != "" { flush() }
    ind == 0 {
      in_jobs = (key == "jobs")
      if (in_jobs && value != "" && value !~ /^&[A-Za-z0-9_-]+$/) printf "P\t-\t*\t<unreadable jobs: %s>\n", value
      if (key == "permissions") {
        if (value != "") printf "P\t-\t*\t%s\n", value
        else { owner = "-"; block_ind = 0; entries = 0 }
      }
      next
    }
    !in_jobs || key == "" { next }
    !step { step = ind }
    ind == step {
      job = key
      printf "J\t%s\n", job
      if (value != "" && value !~ /^&[A-Za-z0-9_-]+$/) printf "P\t%s\t*\t<unreadable: %s>\n", job, value
      next
    }
    ind == 2 * step && key == "permissions" {
      if (value != "") printf "P\t%s\t*\t%s\n", job, value
      else { owner = job; block_ind = ind; entries = 0 }
    }
    END { flush() }
  '
}

# The same shape, read out of the policy for one workflow.
wp_allowed() {
  jq -r --arg wf "$1" '
    def rows($owner):
      if . == null then empty
      elif type == "string" then "P\t\($owner)\t*\t\(.)"
      else to_entries[] | "P\t\($owner)\t\(.key)\t\(.value)" end;
    .workflows[$wf] | ((.workflow | rows("-")), (.jobs | to_entries[] | .key as $job | .value | rows($job)))
  ' "${WORKFLOW_POLICY}"
}

# The parser is checked against the shapes it has to read before anything is
# compared with it. A parser that stopped seeing blocks would read every
# workflow as "nothing declared" and a policy that says the same would agree.
wp_fixture_check() {
  local description="$1" text="$2" expected="$3"
  assert_equal "the permissions parser reads ${description}" \
    "$(wp_declared <<<"${text}" | grep '^P' | LC_ALL=C sort)" "$(LC_ALL=C sort <<<"${expected}")"
}
wp_fixture_check "a top-level block with a trailing comment" \
  $'permissions:\n  contents: read\n  issues: write  # why\n\njobs:\n  a:\n    runs-on: x\n' \
  $'P\t-\tcontents\tread\nP\t-\tissues\twrite'
wp_fixture_check "an inline top-level value and a job block" \
  $'permissions: read-all\njobs:\n  a:\n    permissions:\n      contents: write\n    steps: []\n' \
  $'P\t-\t*\tread-all\nP\ta\tcontents\twrite'
wp_fixture_check "an empty job block, and a job without one" \
  $'on: push\njobs:\n  a:\n    permissions: {}\n  b:\n    runs-on: x\n' \
  $'P\ta\t*\t{}'
wp_fixture_check "a step input named permissions as no block at all" \
  $'jobs:\n  a:\n    steps:\n      - with:\n          permissions: write\n' \
  ""
wp_fixture_check "a quoted key as the same key" \
  $'jobs:\n  a:\n    "permissions":\n      \'contents\': write\n' \
  $'P\ta\tcontents\twrite'
wp_fixture_check "comments and blank lines inside a block, and a four-space workflow" \
  $'jobs:\n    a:\n        permissions:\n            # why\n            contents: read\n\n            packages: write\n        steps: []\n' \
  $'P\ta\tcontents\tread\nP\ta\tpackages\twrite'
wp_fixture_check "a key with nothing under it as an empty block" \
  $'jobs:\n  a:\n    permissions:\n    steps: []\n' \
  $'P\ta\t*\t<empty>'
wp_fixture_check "the block under an anchored job key" \
  $'jobs:\n  release: &release_job\n    permissions:\n      contents: write\n    runs-on: x\n' \
  $'P\trelease\tcontents\twrite'
wp_fixture_check "a job written as a flow mapping as unreadable, not as no block" \
  $'jobs:\n  release: {runs-on: x, permissions: {contents: write}}\n' \
  $'P\trelease\t*\t<unreadable: {runs-on: x, permissions: {contents: write}}>'
wp_fixture_check "a job that is an alias as unreadable, not as no block" \
  $'jobs:\n  a: &j\n    permissions:\n      contents: read\n  b: *j\n' \
  $'P\ta\tcontents\tread\nP\tb\t*\t<unreadable: *j>'
wp_fixture_check "a jobs: key written as a flow mapping as unreadable" \
  $'jobs: {a: {permissions: write-all}}\n' \
  $'P\t-\t*\t<unreadable jobs: {a: {permissions: write-all}}>'

if ! jq -e '.workflows | type == "object"' "${WORKFLOW_POLICY}" >/dev/null 2>&1; then
  fail "the workflow permissions policy is readable" "${WORKFLOW_POLICY} is missing, is not JSON, or has no .workflows object"
else
  pass "the workflow permissions policy is readable"

  wp_present="$(for workflow in "${workflows[@]}"; do printf '%s\n' "${workflow##*/}"; done | LC_ALL=C sort)"
  assert_equal "every workflow is in the policy, and every workflow the policy names exists" \
    "$(jq -r '.workflows | keys[]' "${WORKFLOW_POLICY}" | LC_ALL=C sort)" "${wp_present}"

  for workflow in "${workflows[@]}"; do
    wp_name="${workflow##*/}"
    jq -e --arg wf "${wp_name}" '.workflows | has($wf)' "${WORKFLOW_POLICY}" >/dev/null || continue
    wp_found="$(wp_declared "${workflow}")"
    assert_equal "${wp_name}: the policy lists exactly the workflow's jobs" \
      "$(jq -r --arg wf "${wp_name}" '.workflows[$wf].jobs | keys[]' "${WORKFLOW_POLICY}" | LC_ALL=C sort)" \
      "$(sed -n 's/^J\t//p' <<<"${wp_found}" | LC_ALL=C sort)"
    assert_equal "${wp_name}: every permissions block is exactly what ${WORKFLOW_POLICY} allows (change both, or neither)" \
      "$(grep '^P' <<<"${wp_found}" | LC_ALL=C sort)" \
      "$(wp_allowed "${wp_name}" | LC_ALL=C sort)"
  done

  # "declared explicitly ... per job": a job the policy maps to nothing would
  # run with the repository's default token, and a top-level block would hand
  # every job the same scopes "for convenience".
  assert_equal "the policy gives every job its own block and no workflow a top-level one" \
    "$(jq -r '.workflows | to_entries[] | .key as $wf | .value |
      (select(.workflow != null) | "\($wf): top-level block"),
      (.jobs | to_entries[] | select(.value == null or .value == {}) | "\($wf)/\(.key): no block")' "${WORKFLOW_POLICY}")" ""

  # Actions ignores a misspelt scope without complaint, so the policy is
  # refused one here instead.
  assert_equal "the policy names only real token scopes and levels" \
    "$(jq -r '
      ["actions", "attestations", "checks", "contents", "deployments", "discussions",
       "id-token", "issues", "models", "packages", "pages", "pull-requests",
       "repository-projects", "security-events", "statuses"] as $scopes
      | .workflows | to_entries[] | .key as $wf | .value
      | ((.workflow | select(. != null)), (.jobs[]))
      | if type == "string" then select(IN("read-all", "write-all", "{}") | not) | "\($wf): \(.)"
        else to_entries[] | select((.key | IN($scopes[]) | not) or (.value | IN("read", "write", "none") | not))
          | "\($wf): \(.key): \(.value)" end' "${WORKFLOW_POLICY}")" ""
fi

# ---------------------------------------------------------------------------
group "Agent audit trail (docs/ci-cd.md: the read-only job that reads back what agent pull requests leave)"

# .github/workflows/agent-audit.yml is a monthly, read-only job, and
# docs/ci-cd.md says so in numbers: the day and time it fires, the window, the
# cap it refuses at, the login it treats as the Hive app, and the token it holds.
# Each of those is read out of the workflow and held to the section, so the page
# cannot keep promising a schedule, a window or a token the file no longer has.
# The step's behaviour and its T3 path list are tests/test-agent-audit.sh's job;
# this group is the page and the shape of the workflow around the step.
AUDIT_WORKFLOW=".github/workflows/agent-audit.yml"
AUDIT_SECTION="$(awk '/^## Agent audit trail$/ { inside = 1; next } inside && /^## / { exit } inside' docs/ci-cd.md | tr '\n' ' ' | tr -s '[:space:]' ' ')"

if [[ ! -f "${AUDIT_WORKFLOW}" ]]; then
  fail "the agent audit workflow exists" "${AUDIT_WORKFLOW} is missing; docs/ci-cd.md and docs/quality.md describe it"
elif [[ -z "${AUDIT_SECTION}" ]]; then
  fail "docs/ci-cd.md has an Agent audit trail section" "no '## Agent audit trail' heading, or nothing under it"
else
  pass "the agent audit workflow and its docs/ci-cd.md section both exist"

  audit_cron="$(sed -nE 's/^[[:space:]]*- cron: "([^"]+)".*/\1/p' "${AUDIT_WORKFLOW}")"
  read -r audit_minute audit_hour audit_dom audit_month audit_dow <<<"${audit_cron}"
  assert_equal "the audit fires monthly: a fixed day of the month and no month or weekday" \
    "${audit_dom}|${audit_month}|${audit_dow}" "1|*|*"
  audit_time="$(printf '%02d:%02d UTC' "${audit_hour:-99}" "${audit_minute:-99}" 2>/dev/null)"
  if [[ "${AUDIT_SECTION}" == *"1st of each month at ${audit_time}"* ]]; then
    pass "docs/ci-cd.md gives the audit's schedule as the cron says: 1st of each month at ${audit_time}"
  else
    fail "docs/ci-cd.md gives the audit's schedule as the cron says" \
      "cron '${audit_cron}' is the 1st at ${audit_time}; the section does not say '1st of each month at ${audit_time}'"
  fi
  assert_present "the audit can also be run on demand with a since date" \
    "${AUDIT_WORKFLOW}" '^[[:space:]]*workflow_dispatch:'
  assert_present "the on-demand run takes a since input" \
    "${AUDIT_WORKFLOW}" '^[[:space:]]+since:$'

  # shellcheck disable=SC2016  # the expected lines are the workflow's own, unexpanded
  if grep -qE '^[[:space:]]+SINCE="\$\(date -u -d "\$month_start -1 month" \+%F\)"$' "${AUDIT_WORKFLOW}" &&
    grep -qE '^[[:space:]]+UNTIL="\$\(date -u -d "\$month_start -1 day" \+%F\)"$' "${AUDIT_WORKFLOW}" &&
    [[ "${AUDIT_SECTION}" == *"covering the previous calendar month"* ]]; then
    pass "docs/ci-cd.md gives the default window as the calendar month the step computes"
  else
    fail "docs/ci-cd.md gives the default window as the calendar month the step computes" \
      "the step must set SINCE and UNTIL to the ends of the previous month, and the section must say 'covering the previous calendar month'"
  fi

  audit_cap="$(sed -nE 's/^[[:space:]]*limit=([0-9]+)$/\1/p' "${AUDIT_WORKFLOW}")"
  if [[ -n "${audit_cap}" && "${AUDIT_SECTION}" == *"A window of ${audit_cap} or more merged pull requests"* ]]; then
    pass "docs/ci-cd.md gives the cap the audit refuses at: ${audit_cap}"
  else
    fail "docs/ci-cd.md gives the cap the audit refuses at" \
      "the step sets limit=${audit_cap:-nothing}; the section does not say 'A window of N or more merged pull requests'"
  fi

  audit_app="$(grep -oE '"app/[A-Za-z0-9-]+"' "${AUDIT_WORKFLOW}" | tr -d '"' | sort -u)"
  if [[ -n "${audit_app}" && "$(wc -l <<<"${audit_app}")" -eq 1 && "${AUDIT_SECTION}" == *"\`${audit_app}\`"* ]]; then
    pass "docs/ci-cd.md names the one app login the audit treats as the Hive app: ${audit_app}"
  else
    fail "docs/ci-cd.md names the one app login the audit treats as the Hive app" \
      "the workflow names '${audit_app//$'\n'/ }'; the section must name exactly that login in backticks"
  fi

  # "Read-only ... runs no action": the token is the two read scopes and nothing
  # else, no step uses an action, and no step runs a gh verb that writes.
  assert_equal "the audit job's token is contents: read and pull-requests: read, and the workflow has no top-level block" \
    "$(jq -c '.workflows["agent-audit.yml"] | [.workflow, .jobs]' "${WORKFLOW_POLICY}")" \
    '[null,{"audit":{"contents":"read","pull-requests":"read"}}]'
  assert_absent "the audit workflow runs no action" "${AUDIT_WORKFLOW}" '^[[:space:]]*-?[[:space:]]*uses:'
  assert_absent "the audit workflow runs no gh verb that writes or dispatches" \
    "${AUDIT_WORKFLOW}" '(gh[[:space:]]+(issue|release|workflow|run|label|secret|variable|repo)\b|gh[[:space:]]+pr[[:space:]]+(merge|comment|edit|close|review|ready|reopen|create)|--method|--input|--field|--raw-field|-[XfF][[:space:]])'
  # shellcheck disable=SC2016  # the expected text is the workflow's own, unexpanded
  assert_equal "the audit's only gh api call reads one commit" \
    "$(grep -hoE 'gh api [^)]*' "${AUDIT_WORKFLOW}" | sed -E 's/ --jq .*//')" \
    'gh api "repos/$REPO/commits/$oid"'
  assert_present "the audit's test is the one docs/ci-cd.md names" \
    "tests/test-agent-audit.sh" 'agent-audit\.yml'
  # shellcheck disable=SC2016  # the backticks are the page's own markup, matched literally
  if [[ "${AUDIT_SECTION}" == *'`tests/test-agent-audit.sh`'* && -f tests/test-agent-audit.sh ]]; then
    pass "docs/ci-cd.md names the audit's test and it exists"
  else
    fail "docs/ci-cd.md names the audit's test and it exists" "the section does not name \`tests/test-agent-audit.sh\`, or the file is gone"
  fi
fi

# ---------------------------------------------------------------------------
group "Lint manifests (docs/quality.md: 'the two lists are maintained by hand')"

# run-tests.sh globs for test files (and checks the glob against
# tests/test-manifest, asserted further down), but neither ShellCheck
# invocation globs -- both list files explicitly. This has
# already reached main once: tests/test-ostree-pkg-diff-db.sh was in the
# Justfile list but not the CI one, and went ungated in CI until review caught
# it. Both lists are checked here so the next one cannot.
shopt -s nullglob
lintable=(
  tests/*.sh
  tests/e2e/*.sh
  scripts/*.sh
  system_files/usr/bin/*
  system_files/usr/libexec/*
  system_files/etc/profile.d/*.sh
  .claude/hooks/*.sh
)
shopt -u nullglob

missing_from_just=""
missing_from_ci=""
for target in "${lintable[@]}"; do
  [[ -f "${target}" ]] || continue
  grep -Fq -- "${target}" "${JUSTFILE}" || missing_from_just+="${target} "
  grep -Fq -- "/mnt/${target}" "${BUILD_WORKFLOW}" || missing_from_ci+="${target} "
done

if [[ -z "${missing_from_just}" ]]; then
  pass "every shell file is listed in the Justfile lint recipe"
else
  fail "every shell file is listed in the Justfile lint recipe" "missing: ${missing_from_just}"
fi

if [[ -z "${missing_from_ci}" ]]; then
  pass "every shell file is listed in the CI ShellCheck step"
else
  fail "every shell file is listed in the CI ShellCheck step" "missing: ${missing_from_ci}"
fi

# `test` is the required check and `lint` is not, so ShellCheck runs in both
# (#766). The check above is satisfied by a file listed anywhere in build.yml,
# so the step in `test` is held to the one in `lint`: every active line, which
# covers the operands, the flags and anything that would swallow a failure.
# The branch protection group holds docs-tests.yml's `test` job to this one,
# but only job lines, so the image its copy runs is compared here too.
shellcheck_step() { # job [step name]
  cicd_job "${BUILD_WORKFLOW}" "$1" | awk -v want="      - name: ${2:-ShellCheck}" '
    /^      - / { grab = ($0 == want) }
    grab && !/^[[:space:]]*(#|$)/
  '
}
lint_shellcheck="$(shellcheck_step lint)"
if grep -q '/mnt/' <<<"${lint_shellcheck}"; then
  pass "the lint job's ShellCheck step was read"
else
  fail "the lint job's ShellCheck step was read" \
    "no ShellCheck step with /mnt/ operands in the lint job; the comparison below would prove nothing"
fi
assert_equal "the required test job runs the same ShellCheck step as the lint job" \
  "$(shellcheck_step test)" "${lint_shellcheck}"
assert_equal "docs-tests.yml pins the ShellCheck image build.yml pins" \
  "$(grep -E '^  SHELLCHECK_IMAGE:' .github/workflows/docs-tests.yml)" \
  "$(grep -E '^  SHELLCHECK_IMAGE:' "${BUILD_WORKFLOW}")"

# `docker run` pulls a missing image once and waits as long as the registry
# makes it (#770), so each of those jobs pulls it first, in a step whose
# retries tests/test-nightly-compliance.sh runs. The step has to come directly
# before the one that uses the image, and the two copies have to stay one.
SHELLCHECK_PULL_STEP="Pull the ShellCheck image"
lint_pull="$(shellcheck_step lint "${SHELLCHECK_PULL_STEP}")"
if grep -q 'docker pull' <<<"${lint_pull}"; then
  pass "the lint job's image pull step was read"
else
  fail "the lint job's image pull step was read" \
    "no '${SHELLCHECK_PULL_STEP}' step running docker pull in the lint job"
fi
assert_equal "the required test job pulls the ShellCheck image the way the lint job does" \
  "$(shellcheck_step test "${SHELLCHECK_PULL_STEP}")" "${lint_pull}"
for pull_job in lint test; do
  assert_equal "the ${pull_job} job pulls the ShellCheck image directly before running it" \
    "$(cicd_job "${BUILD_WORKFLOW}" "${pull_job}" | sed -n 's/^      - name: //p' |
      awk -v pull="${SHELLCHECK_PULL_STEP}" 'previous == pull { print } { previous = $0 }')" \
    ShellCheck
done

# ---------------------------------------------------------------------------
group "Test execution allow-list (.claude/settings.json allows ./tests/run-tests.sh unprompted)"

# The lint lists above are about coverage. This group is about consent.
#
# `Bash(./tests/run-tests.sh)` and `Bash(just test)` are in the `allow` array of
# .claude/settings.json, so both run without a prompt, and run-tests.sh reaches
# its test files by glob. Writing one file into tests/ was therefore enough to
# execute anything the same file's `deny` and `ask` arrays exist to gate --
# `podman system prune`, `buildah rm --all`, the `virsh ... destroy`/`undefine`/
# `pool-delete`/`vol-wipe` set, `git reset --hard`, `git clean`,
# `git push --force`, `sudo`, `gh pr merge` -- with no confirmation, through a
# command that file marks safe. Those entries are how AGENTS.md's "treat every
# container, image, VM, pool, block device and untracked file as user data" is
# actually enforced; prose does not stop a subprocess.
#
# tests/test-manifest is what the glob is now checked against, and these
# assertions are the static half of that check: the runner still refuses at
# runtime, but a mismatch fails CI here too, without waiting for a test file to
# be executed first.
TEST_MANIFEST="tests/test-manifest"
RUN_TESTS="tests/run-tests.sh"

if [[ -f "${TEST_MANIFEST}" ]]; then
  pass "${TEST_MANIFEST} exists"
else
  fail "${TEST_MANIFEST} exists" "the runner has nothing to check its glob against"
fi

assert_present "run-tests.sh refuses a test file that is not in the manifest" \
  "${RUN_TESTS}" 'do not match \$\{MANIFEST\}' \
  "an unlisted file in tests/ must stop the run, not be executed by it"

assert_present "run-tests.sh refuses to run at all when the manifest is missing" \
  "${RUN_TESTS}" 'is missing, so there is nothing to check the' \
  "deleting the list must not be the way to opt out of it"

shopt -s nullglob
discovered_tests=(tests/test-*.sh tests/e2e/test-*.sh)
shopt -u nullglob

manifest_entries=()
if [[ -f "${TEST_MANIFEST}" ]]; then
  while IFS= read -r manifest_line; do
    manifest_line="${manifest_line%%#*}"
    manifest_line="${manifest_line#"${manifest_line%%[![:space:]]*}"}"
    manifest_line="${manifest_line%"${manifest_line##*[![:space:]]}"}"
    [[ -n "${manifest_line}" ]] || continue
    manifest_entries+=("${manifest_line}")
  done <"${TEST_MANIFEST}"
fi

unlisted_tests=""
for discovered_test in "${discovered_tests[@]+"${discovered_tests[@]}"}"; do
  listed_test="${discovered_test#tests/}"
  found_test=""
  for manifest_entry in "${manifest_entries[@]+"${manifest_entries[@]}"}"; do
    [[ "${manifest_entry}" == "${listed_test}" ]] && found_test="yes" && break
  done
  [[ -n "${found_test}" ]] || unlisted_tests+="${listed_test} "
done

if [[ -z "${unlisted_tests}" ]]; then
  pass "every test file in tests/ is listed in ${TEST_MANIFEST}"
else
  fail "every test file in tests/ is listed in ${TEST_MANIFEST}" \
    "unlisted: ${unlisted_tests}"
fi

stale_entries=""
for manifest_entry in "${manifest_entries[@]+"${manifest_entries[@]}"}"; do
  [[ -f "tests/${manifest_entry}" ]] || stale_entries+="${manifest_entry} "
done

if [[ -z "${stale_entries}" ]]; then
  pass "every ${TEST_MANIFEST} entry names a test file that exists"
else
  fail "every ${TEST_MANIFEST} entry names a test file that exists" \
    "no such file: ${stale_entries}"
fi

# ---------------------------------------------------------------------------
group "Read boundary on allowed Bash (.claude/settings.json: the entries the PreToolUse gate is built on)"

# The group above is about what an allowed command may *execute*. This one is
# about what an allowed command may *read*.
#
# .claude/settings.json denies the Read tool this repository's secret-shaped
# paths -- `Read(./cosign.key)`, `Read(./.env)`, `Read(./**/*.pem)`,
# `Read(./**/id_ed25519)` -- and allows, with no prompt, `Bash(git diff*)`,
# `Bash(git log*)` and `Bash(git show*)`. Those rules are on different tools:
# `git diff <a> <b>` in its two-path mode prints any file this uid can open as
# `+` lines, and `--output=FILE` on any of the three writes over any file this
# uid can reach, and the deny rules on Read are never consulted for either. No
# permission pattern closes that, because patterns match a command prefix and
# flags may appear in any order. The PreToolUse hook the same file registers,
# .claude/hooks/gate-git-diff.sh, is handed the whole command and refuses those
# forms.
#
# The hook is *run*, not grepped, in tests/test-gate-git-diff.sh: against the
# spellings it refuses, the ordinary diffs it must leave unprompted, with jq
# off PATH, and with each of its rules disabled in turn. That is a behavioral
# suite -- it runs git against mktemp fixtures and takes minutes -- so it lives
# with the other tests/test-*.sh files that run-tests.sh executes and
# check-coverage.sh traces, and not in this static script. What stays here is
# the half that reads the tree: the settings.json entries the hook's rationale
# depends on, and that the hook the settings entry names exists and can run.
CLAUDE_SETTINGS=".claude/settings.json"

settings_readable=0
if ! command -v jq >/dev/null 2>&1; then
  fail "jq is available to read ${CLAUDE_SETTINGS}" \
    "jq is not on PATH, so none of the permission invariants below could run"
elif ! jq -e 'type == "object"' "${CLAUDE_SETTINGS}" >/dev/null 2>&1; then
  fail "${CLAUDE_SETTINGS} parses as a JSON object" "jq could not parse ${CLAUDE_SETTINGS}"
else
  pass "${CLAUDE_SETTINGS} parses as a JSON object"
  settings_readable=1
fi

if ((settings_readable)); then
  # The hook's rationale is that these three entries stay exactly as they are.
  # If Bash(git diff*) leaves the allow list the hook is redundant; if either
  # Read deny rule goes, there is nothing left for the hook to be a route
  # around.
  assert_equal "Bash(git diff*) is still allowed without a prompt" \
    "$(jq -r '[.permissions.allow[]? | select(. == "Bash(git diff*)")] | length' "${CLAUDE_SETTINGS}")" "1"

  assert_equal "Read(./cosign.key) is still denied" \
    "$(jq -r '[.permissions.deny[]? | select(. == "Read(./cosign.key)")] | length' "${CLAUDE_SETTINGS}")" "1"

  assert_equal "Read(./.env) is still denied" \
    "$(jq -r '[.permissions.deny[]? | select(. == "Read(./.env)")] | length' "${CLAUDE_SETTINGS}")" "1"

  # And these two, which are what make the --output write unprompted. They are
  # separate entries from Bash(git diff*) and the write primitive reaches the
  # same place through either of them, so each is asserted on its own rather
  # than inferred from the diff rule.
  assert_equal "Bash(git log*) is still allowed without a prompt" \
    "$(jq -r '[.permissions.allow[]? | select(. == "Bash(git log*)")] | length' "${CLAUDE_SETTINGS}")" "1"

  assert_equal "Bash(git show*) is still allowed without a prompt" \
    "$(jq -r '[.permissions.allow[]? | select(. == "Bash(git show*)")] | length' "${CLAUDE_SETTINGS}")" "1"

  # A prefix deny for the flag would read as coverage while gating exactly one
  # argument ordering. The hook is the control; a rule that looks like a second
  # one is a liability.
  no_index_deny="$(jq -r '[.permissions.deny[]? | select(test("--no-index"))] | join(" ")' "${CLAUDE_SETTINGS}")"
  if [[ -z "${no_index_deny}" ]]; then
    pass "no deny pattern claims to gate --no-index by prefix"
  else
    fail "no deny pattern claims to gate --no-index by prefix" \
      "a prefix rule matches one flag ordering and reads as coverage: ${no_index_deny}"
  fi

  # The same argument for the write half: `Bash(git diff --output*)` would
  # match one spelling of one subcommand and miss `git log -p --output=`,
  # `git --no-pager diff --output=` and every other ordering.
  output_deny="$(jq -r '[.permissions.deny[]? | select(test("--output"))] | join(" ")' "${CLAUDE_SETTINGS}")"
  if [[ -z "${output_deny}" ]]; then
    pass "no deny pattern claims to gate --output by prefix"
  else
    fail "no deny pattern claims to gate --output by prefix" \
      "a prefix rule matches one flag ordering and reads as coverage: ${output_deny}"
  fi

  # The hook is a file in the repository, so the settings entry can point at a
  # path that does not exist, or at one nothing can execute. The suite in
  # tests/test-gate-git-diff.sh would notice -- it runs the hook through
  # `bash -c` and every refusal would come back 126 or 127 instead of 2 --
  # but as a page of identical failures. This row names the cause directly.
  bash_hook_count="$(jq -r '[.hooks.PreToolUse[]? | select(.matcher == "Bash") | .hooks[]? | select(.type == "command")] | length' "${CLAUDE_SETTINGS}")"
  if ((bash_hook_count > 0)); then
    pass "${CLAUDE_SETTINGS} declares a PreToolUse command hook on Bash"
  else
    fail "${CLAUDE_SETTINGS} declares a PreToolUse command hook on Bash" \
      "nothing is handed the command string, so every flag ordering is unprompted"
  fi

  if [[ -x .claude/hooks/gate-git-diff.sh ]]; then
    pass ".claude/hooks/gate-git-diff.sh exists and is executable"
  else
    fail ".claude/hooks/gate-git-diff.sh exists and is executable" \
      "the settings entry names a hook that cannot run, so Bash calls go uninspected"
  fi
fi

# ---------------------------------------------------------------------------
group "Renovate pin tracking (docs/renovate.md: 'nothing will fail; updates just stop arriving')"

# Every version pin in this tree that is not a container reference or an action
# SHA is moved by a hand-written regex in renovate.json. That file is the only
# place those rules exist, and its failure mode is silence: a matchString that
# no longer matches its pin does not error, it just stops producing PRs, and a
# packageRule whose matchPackageNames no longer names a real dependency stops
# applying without saying so. docs/renovate.md states this outright for the
# bootc manager -- "nothing will fail; updates just stop arriving" -- and the
# same is true of every other manager and rule in the file.
#
# So the checks below run renovate.json's own regexes against the tree, rather
# than restating the pins here. A restated pin is a second hand-maintained copy
# with the same drift problem; a regex executed against the file it claims to
# match is the join itself.
#
# What this cannot see: Renovate's matchStrings are RE2/JS regexes and these
# run under PCRE (`grep -P`). The two agree on everything used here -- named
# groups, `\s`, `\d`, bounded repeats -- but a future matchString using a
# construct where they differ would be checked under the wrong engine.
RENOVATE="renovate.json"
ZIZMOR_WORKFLOW=".github/workflows/zizmor.yaml"

renovate_readable=0
if ! command -v jq >/dev/null 2>&1; then
  fail "jq is available to read ${RENOVATE}" \
    "jq is not on PATH, so none of the Renovate invariants below could run"
elif ! jq -e 'type == "object"' "${RENOVATE}" >/dev/null 2>&1; then
  fail "${RENOVATE} parses as a JSON object" "jq could not parse ${RENOVATE}"
else
  pass "${RENOVATE} parses as a JSON object"
  renovate_readable=1
fi

if ((renovate_readable)); then
  repo_files=()
  while IFS= read -r repo_file; do
    repo_files+=("${repo_file#./}")
  done < <(find . -path ./.git -prune -o -type f -print | sort)

  # This repo is a fork, and Renovate skips forks unless told not to. Without
  # this single line nothing below runs at all -- no manager matches anything,
  # because no run happens.
  assert_equal "renovate is enabled on this fork" \
    "$(jq -r '.forkProcessing // "unset"' "${RENOVATE}")" "enabled"

  # docs/renovate.md, "Why merging is Renovate's job": GitHub's native
  # auto-merge gates only on *required* checks, and the ruleset on `main`
  # requires only `Shell tests and coverage`, which finishes long before the
  # build -- flipping this to true would let a Renovate PR merge about twenty
  # minutes before its build finishes. Renovate's own documentation warns
  # about exactly this configuration.
  #
  # Read with has() rather than `.platformAutomerge // "unset"`: jq's `//`
  # treats `false` as empty, so the alternative form reports the correct
  # setting as missing and the missing setting as correct.
  assert_equal "merging waits for the build instead of GitHub's auto-merge" \
    "$(jq -r 'if has("platformAutomerge") then (.platformAutomerge | tostring) else "unset" end' "${RENOVATE}")" "false"

  # docs/renovate.md, "What merges automatically": every action update
  # automerges once the PR build is green, and sigstore/cosign-installer is
  # not run by that build at all -- it first runs on main, in the job that
  # pushes and signs the image. The three-day wait is what gives a
  # compromised action release time to be found and pulled before Renovate
  # takes it. Read from the rule itself, not the top level: a top-level wait
  # would also hold digest-only container updates, which often carry no
  # release date and could stall.
  assert_equal "a new GitHub Actions release waits three days before Renovate takes it" \
    "$(jq -r '[.packageRules[]? | select(.matchManagers == ["github-actions"]) | .minimumReleaseAge] | first // "unset"' "${RENOVATE}")" "3 days"
  assert_equal "a new bcvk release waits three days, as it runs in the signing job" \
    "$(jq -r '[.packageRules[]? | select(.matchPackageNames == ["bootc-dev/bcvk"]) | .minimumReleaseAge // empty] | first // "unset"' "${RENOVATE}")" "3 days"
  assert_equal "the release-age wait is not set at the top level" \
    "$(jq -r 'if has("minimumReleaseAge") then "set" else "unset" end' "${RENOVATE}")" "unset"

  # The hive merges only pull requests that carry `hive-review`, and its merge
  # path does not read Renovate's rules. So the label must ride on exactly the
  # updates Renovate would automerge itself: a label on every PR would let the
  # hive merge a major bootc-dev/bootc bump that Renovate is set never to
  # automerge. `labels` in a later matching rule replaces the earlier value,
  # so each rule that turns automerge off resets it to an empty list.
  assert_equal "the general automerge rule labels its PRs hive-review" \
    "$(jq -r '[.packageRules[]? | select(.automerge == true and (has("matchPackageNames") | not)) | .labels | tostring] | first // "unset"' "${RENOVATE}")" '["hive-review"]'
  assert_equal "every rule that turns automerge off also clears the labels" \
    "$(jq -r '[.packageRules[]? | select(.automerge == false) | ((.labels // "unset") | tostring)] | unique | join(",")' "${RENOVATE}")" "[]"
  assert_equal "a major bootc-dev/bootc update ends up with no hive-review label" \
    "$(jq -r '[.packageRules[]? | select(.automerge == false and .matchPackageNames == ["bootc-dev/bootc"] and .matchUpdateTypes == ["major"]) | .labels | tostring] | first // "unset"' "${RENOVATE}")" "[]"

  manager_count="$(jq -r '.customManagers | length' "${RENOVATE}")"
  if ((manager_count == 0)); then
    fail "${RENOVATE} still declares custom regex managers" \
      "customManagers is empty, so every hand-written pin is untracked"
  else
    pass "${RENOVATE} still declares custom regex managers"
  fi

  # Collected while walking the managers, checked against the packageRules
  # afterwards: docs/renovate.md records that a `docker` datasource whose
  # matchStrings capture no digest must have digest updates disabled, because
  # Renovate's default digest pinning then finds nowhere to write the digest
  # and errors the branch. That happened twice for real (chunkah in #18, and
  # the shellcheck image in #68), so the rule is derived from the managers
  # here rather than listing today's two names.
  needs_digest_exclusion=()

  for ((manager_index = 0; manager_index < manager_count; manager_index++)); do
    dep="$(jq -r ".customManagers[${manager_index}].depNameTemplate // \"\"" "${RENOVATE}")"
    datasource="$(jq -r ".customManagers[${manager_index}].datasourceTemplate // \"\"" "${RENOVATE}")"
    if [[ -z "${dep}" ]]; then
      fail "custom manager ${manager_index} names a dependency" \
        "depNameTemplate is missing, so its updates cannot be matched by any packageRule"
      continue
    fi

    file_patterns=()
    while IFS= read -r file_pattern; do
      file_patterns+=("${file_pattern}")
    done < <(jq -r ".customManagers[${manager_index}].managerFilePatterns[]" "${RENOVATE}")

    match_strings=()
    while IFS= read -r match_string; do
      match_strings+=("${match_string}")
    done < <(jq -r ".customManagers[${manager_index}].matchStrings[]" "${RENOVATE}")

    targets=()
    while IFS= read -r target; do
      targets+=("${target}")
    done < <(
      for file_pattern in "${file_patterns[@]}"; do
        file_regex="${file_pattern#/}"
        file_regex="${file_regex%/}"
        printf '%s\n' "${repo_files[@]}" | grep -P -- "${file_regex}" || true
      done | sort -u
    )

    if ((${#targets[@]} == 0)); then
      fail "the ${dep} manager selects a file that exists" \
        "no file in the tree matches ${file_patterns[*]}"
      continue
    fi
    pass "the ${dep} manager selects a file that exists"

    strict_matches=0
    bounded_matches=0
    loose_matches=0
    literal_ok=1
    for match_string in "${match_strings[@]}"; do
      # The literal head of the matchString -- everything before its first
      # regex metacharacter. It is what a human writing the pin types, and
      # counting it separately is what distinguishes "the pin moved" (both
      # counts drop) from "the pin is still there but the regex no longer
      # matches it" (only the strict count drops), which is the silent case.
      literal="$(printf '%s' "${match_string}" | sed -E 's/[\\([?*+{|^$.].*$//')"
      if [[ -z "${literal}" ]]; then
        literal_ok=0
        fail "the ${dep} matchString begins with a literal" \
          "it starts with a regex metacharacter, so no independent count of its pin is possible"
        continue
      fi
      for target in "${targets[@]}"; do
        # -z makes grep treat the file as one NUL-terminated record, which is
        # what lets a matchString spanning two lines (bootc's tag + commit
        # pair) match at all; -o then emits one NUL-terminated match each, so
        # counting NULs counts matches.
        strict_matches=$((strict_matches + $(grep -Pzo -- "${match_string}" "${target}" 2>/dev/null | tr -dc '\0' | wc -c)))
        # The same matches, refused when a digit or `.digit` follows. A regex
        # that stops short of the version (`\d+\.\d+` against `1.30.1`) still
        # matches, so the strict count cannot see it, but Renovate then
        # rewrites only the part it captured: `1.30.1` becomes `1.31.0.1`.
        bounded_matches=$((bounded_matches + $(grep -Pzo -- "(?:${match_string})(?![.]?[0-9])" "${target}" 2>/dev/null | tr -dc '\0' | wc -c)))
        # Comments are stripped on this side only. Prose *about* a pin is not a
        # pin -- nightly-compliance.yml explains the cosign manager using the
        # words `cosign-release: vX.Y.Z` -- while the strict side deliberately
        # reads the raw file, because that is what Renovate reads.
        loose_matches=$((loose_matches + $(grep -Ev '^[[:space:]]*#' "${target}" | grep -Fc -- "${literal}" || true)))
      done
    done

    if ((strict_matches > 0)); then
      pass "the ${dep} regex still matches the pin it tracks"
    else
      fail "the ${dep} regex still matches the pin it tracks" \
        "no match in ${targets[*]}; Renovate would stop bumping ${dep} without reporting anything"
    fi

    if ((literal_ok)); then
      assert_equal "every ${dep} pin in the tree is one the regex matches" \
        "${strict_matches}" "${loose_matches}"
    fi

    assert_equal "every ${dep} match ends where its version ends" \
      "${bounded_matches}" "${strict_matches}"

    if [[ "${datasource}" == "docker" ]]; then
      captures_digest=0
      for match_string in "${match_strings[@]}"; do
        [[ "${match_string}" == *'<currentDigest>'* ]] && captures_digest=1
      done
      ((captures_digest)) || needs_digest_exclusion+=("${dep}")
    fi
  done

  # A release download is a pin no built-in manager reads, so each one a
  # workflow makes needs a custom manager or it is never offered an update.
  # `latest/download` counts too: it names no version at all.
  untracked_downloads=""
  while IFS= read -r downloaded_dep; do
    [[ -z "${downloaded_dep}" ]] && continue
    jq -e --arg dep "${downloaded_dep}" \
      'any(.customManagers[]; .depNameTemplate == $dep)' "${RENOVATE}" >/dev/null ||
      untracked_downloads+="${downloaded_dep} "
  done < <(grep -hv '^[[:space:]]*#' .github/workflows/*.y*ml |
    grep -oE 'github\.com/[A-Za-z0-9._-]+/[A-Za-z0-9._-]+/releases/(latest/)?download/' |
    cut -d/ -f2,3 | sort -u)
  assert_equal "every release a workflow downloads has a custom manager" \
    "${untracked_downloads% }" ""

  # Every check above is per-manager, so deleting a manager outright passes all
  # of them: the pin stays in the tree, nothing claims to track it, and updates
  # stop. docs/renovate.md's "What is tracked" table is the only other place
  # the set of custom managers is written down, so the two are joined by count
  # here -- a manager added or removed without the table moving with it fails.
  documented_managers="$(grep -c '^|.*custom regex manager' docs/renovate.md || true)"
  assert_equal "docs/renovate.md lists every custom regex manager" \
    "${documented_managers}" "${manager_count}"

  # Two managers for one dependency are how one version written in two files
  # (zizmor's workflow pin and docs/ci-cd.md's commands) moves in one Renovate
  # PR. That holds only while both look the version up the same way: a second
  # manager on another datasource or versioning scheme is offered a different
  # version, or none, and the copies drift apart again.
  split_lookup_deps="$(jq -r '
    [ .customManagers | group_by(.depNameTemplate)[]
      | select(length > 1)
      | select(([.[].datasourceTemplate] | unique | length) > 1
               or ([.[].versioningTemplate] | unique | length) > 1)
      | .[0].depNameTemplate ] | join(" ")' "${RENOVATE}")"
  assert_equal "managers sharing a dependency share its datasource and versioning" \
    "${split_lookup_deps}" ""

  manager_deps=()
  while IFS= read -r manager_dep; do
    manager_deps+=("${manager_dep}")
  done < <(jq -r '[.customManagers[].depNameTemplate] | unique[]' "${RENOVATE}")

  # Exact string membership, deliberately not `grep -Fw`. A dependency name
  # here is full of characters grep treats as word separators, so `-w` reports
  # `bootc-dev/bootc` as present in `bootc-dev/bootc-src` -- which is precisely
  # the rename this check exists to catch.
  contains_exactly() {
    local needle="$1" candidate
    shift
    for candidate in "$@"; do
      [[ "${candidate}" == "${needle}" ]] && return 0
    done
    return 1
  }

  # A packageRule that names a dependency no custom manager produces is a rule
  # that matches nothing. Renovate does not warn about it, and the two rules
  # here that carry a safety decision -- never digest-pin shellcheck,
  # never automerge a major bootc -- would both fail open that way.
  unmatched_rule_deps=""
  while IFS= read -r ruled_dep; do
    [[ -z "${ruled_dep}" ]] && continue
    contains_exactly "${ruled_dep}" "${manager_deps[@]}" \
      || unmatched_rule_deps+="${ruled_dep} "
  done < <(jq -r '[.packageRules[] | (.matchPackageNames // [])[]] | unique[]' "${RENOVATE}")
  assert_equal "every packageRule names a dependency some manager produces" \
    "${unmatched_rule_deps}" ""

  digest_disabled=()
  while IFS= read -r disabled_dep; do
    digest_disabled+=("${disabled_dep}")
  done < <(jq -r '
    [ .packageRules[]
      | select(.enabled == false)
      | select((.matchUpdateTypes // []) | index("digest"))
      | (.matchPackageNames // [])[] ] | unique[]' "${RENOVATE}")
  missing_exclusion=""
  for dep in "${needs_digest_exclusion[@]}"; do
    contains_exactly "${dep}" "${digest_disabled[@]}" \
      || missing_exclusion+="${dep} "
  done
  assert_equal "every digest-less docker manager has digest updates disabled" \
    "${missing_exclusion}" ""

  # Disabling `digest` alone is not enough: `pin` and `pinDigest` reach the
  # same code path, and it was a pinDigest update that errored the branch the
  # first time.
  assert_equal "the exclusion covers pin and pinDigest as well as digest" \
    "$(jq -r '["digest","pin","pinDigest"] - ([.packageRules[] | select(.enabled == false) | (.matchUpdateTypes // [])[]] | unique) | join(" ")' "${RENOVATE}")" \
    ""

  # Renovate applies packageRules in order and the last match wins, so the
  # blanket automerge rule and the bootc-major exception are only correct in
  # this order. Swap them and a major bootc bump automerges on a build that
  # does not test an install or an upgrade -- the one update docs/renovate.md
  # says must never merge on its own.
  blanket_index="$(jq -r 'first(.packageRules | to_entries[] | select(.value.automerge == true and ((.value | has("matchPackageNames")) | not)) | .key) // -1' "${RENOVATE}")"
  if [[ "${blanket_index}" == "-1" ]]; then
    fail "a blanket rule automerges every tracked update" \
      "no packageRule sets automerge without narrowing to specific packages"
  else
    pass "a blanket rule automerges every tracked update"
  fi

  last_bootc_rule="$(jq -r '
    [ .packageRules | to_entries[]
      | select(.value | has("automerge"))
      | select(((.value.matchPackageNames // []) | length == 0)
               or ((.value.matchPackageNames // []) | index("bootc-dev/bootc")))
      | select(((.value.matchUpdateTypes // []) | length == 0)
               or ((.value.matchUpdateTypes // []) | index("major")))
      | .key ] | last // -1' "${RENOVATE}")"
  bootc_major_index="$(jq -r '
    first(.packageRules | to_entries[]
      | select(.value.automerge == false)
      | select((.value.matchPackageNames // []) | index("bootc-dev/bootc"))
      | select((.value.matchUpdateTypes // []) | index("major"))
      | .key) // -1' "${RENOVATE}")"
  if [[ "${bootc_major_index}" == "-1" ]]; then
    fail "a major bootc bump never automerges" \
      "no packageRule sets automerge:false for a major bootc-dev/bootc update"
  else
    pass "a major bootc bump never automerges"
  fi
  assert_equal "the bootc exception is the last automerge rule that applies to it" \
    "${last_bootc_rule}" "${bootc_major_index}"

  # A release candidate must never be an allowed version. semver-coerced reads
  # `3.12-rc3` as a stable `3.12`, so without an allowedVersions rule Renovate
  # offers it, writes it into the Containerfile, and the manager's own match
  # string (which captures only X.Y[.Z]) no longer matches: "update failure" on
  # every run. allowedVersions is a JS regex in /.../ form; grep -P is the
  # nearest local equivalent for these simple patterns.
  assert_version_filter() {
    local dep="$1" final_tag="$2" rc_tag="$3" pattern
    pattern="$(jq -r --arg dep "${dep}" '
      [ .packageRules[]
        | select((.matchPackageNames // []) == [$dep])
        | .allowedVersions // empty ] | last // ""' "${RENOVATE}")"
    pattern="${pattern#/}"
    pattern="${pattern%/}"
    if [[ -z "${pattern}" ]]; then
      fail "${dep} allows only final releases" \
        "no packageRule sets allowedVersions for ${dep}; a tag like ${rc_tag} would be offered"
      return 0
    fi
    if grep -Pq -- "${pattern}" <<<"${rc_tag}"; then
      fail "${dep} allows only final releases" \
        "allowedVersions '${pattern}' accepts the pre-release tag ${rc_tag}"
    elif ! grep -Pq -- "${pattern}" <<<"${final_tag}"; then
      fail "${dep} allows only final releases" \
        "allowedVersions '${pattern}' rejects the final tag ${final_tag}"
    else
      pass "${dep} allows only final releases"
    fi
  }
  # Every semver-coerced manager needs the filter, not a list of names: a new
  # manager (or a renamed dependency) without an allowedVersions rule fails here
  # instead of being offered a pre-release. The sample tags follow the tag style
  # the manager's own match string captures (a leading `v` or none).
  semver_coerced_deps=0
  while IFS=$'\t' read -r filter_dep filter_prefix; do
    [[ -z "${filter_dep}" ]] && continue
    semver_coerced_deps=$((semver_coerced_deps + 1))
    assert_version_filter "${filter_dep}" "${filter_prefix}1.2.3" "${filter_prefix}1.3.0-rc1"
  done < <(jq -r '
    [ .customManagers[]
      | select(.versioningTemplate == "semver-coerced")
      | { dep: .depNameTemplate,
          prefix: (if ([.matchStrings[] | contains("<currentValue>v")] | any)
                   then "v" else "" end) } ]
    | unique[] | [.dep, .prefix] | @tsv' "${RENOVATE}")
  if ((semver_coerced_deps == 0)); then
    fail "every semver-coerced manager allows only final releases" \
      "no semver-coerced custom manager found, so no allowedVersions rule was checked"
  fi
fi

# The reproduce-locally commands in docs/ci-cd.md are labelled as matching CI.
# They are a hand-written copy of a pinned version, so Renovate bumps the
# workflow and leaves the documented command behind, and the next person to
# reproduce a finding runs a different analyzer than the one that reported it.
zizmor_pin="$(sed -n 's/^[[:space:]]*ZIZMOR_VERSION:[[:space:]]*"\{0,1\}\([0-9][0-9.]*\)"\{0,1\}[[:space:]]*$/\1/p' "${ZIZMOR_WORKFLOW}")"
if [[ -z "${zizmor_pin}" ]]; then
  fail "${ZIZMOR_WORKFLOW} pins a zizmor version" "no ZIZMOR_VERSION line found"
else
  pass "${ZIZMOR_WORKFLOW} pins a zizmor version"
  documented_zizmor="$(grep -ho 'zizmor@[0-9][0-9.]*' docs/*.md | sed 's/^zizmor@//' | sort -u | tr '\n' ' ')"
  documented_zizmor="${documented_zizmor% }"
  if [[ -z "${documented_zizmor}" ]]; then
    fail "the documented zizmor command names a version" \
      "no 'zizmor@X.Y.Z' invocation found under docs/"
  else
    assert_equal "the documented zizmor command runs the version CI pins" \
      "${documented_zizmor}" "${zizmor_pin}"
  fi

  # The check above makes the documented copy a second pin, so Renovate has to
  # move it in the same PR as the workflow. Otherwise every zizmor bump fails
  # this file on its own branch and waits for a hand edit, while renovate.json
  # automerges everything else. Each docs file holding a copy must be selected
  # by a zizmor manager; the per-manager checks further down prove the regex
  # matches every copy in it.
  if ((renovate_readable)); then
    zizmor_doc_patterns="$(jq -r '.customManagers[] | select(.depNameTemplate == "zizmor") | .managerFilePatterns[] | ltrimstr("/") | rtrimstr("/")' "${RENOVATE}")"
    untracked_zizmor_docs=""
    while IFS= read -r zizmor_doc; do
      [[ -z "${zizmor_doc}" ]] && continue
      tracked=0
      while IFS= read -r zizmor_doc_pattern; do
        [[ -n "${zizmor_doc_pattern}" ]] \
          && grep -qP -- "${zizmor_doc_pattern}" <<<"${zizmor_doc}" && tracked=1
      done <<<"${zizmor_doc_patterns}"
      ((tracked)) || untracked_zizmor_docs+="${zizmor_doc} "
    done < <(grep -l 'zizmor@[0-9]' docs/*.md)
    assert_equal "Renovate moves every documented zizmor version with the workflow pin" \
      "${untracked_zizmor_docs}" ""
  fi
fi

# ---------------------------------------------------------------------------
group "Renovate's inventory (docs/renovate.md's 'What is tracked' table is a hand copy of the uses: set, the runner label and the FROM lines)"

# The table in docs/renovate.md is the only inventory of what Renovate moves,
# and until now one of its four kinds of row was joined to anything: the custom
# regex managers are counted against renovate.json a few checks up. The rows
# produced by Renovate's *built-in* managers -- an action SHA, a runner label, a
# digest-pinned `FROM` -- are a hand copy of files this repo edits far more
# often than it edits the table, and they fail the quiet way the whole document
# is about. A pin missing from the table reads as untracked, so nobody looks for
# the PR that never arrives; a row for a pin nothing carries reads as watched.
#
# Both had already happened by the time anything looked. The table named four
# actions while the workflows pinned six -- `actions/labeler` in labeler.yml and
# `astral-sh/setup-uv` in zizmor.yaml were tracked by the `github-actions`
# manager and written down nowhere -- and the runner row said `ubuntu-24.04`
# while every job in every workflow had moved to `ubuntu-26.04`.
#
# What is deliberately not asserted: the Where column is not required to name
# every file carrying a pin. `actions/checkout` is pinned in all five workflows
# and its row names one, which is a reasonable thing for a table to do. The file
# it does name must carry the pin, and the opening paragraph must still name the
# whole set of places Renovate looks -- that is the claim that goes wrong when a
# pin lands in a file the sentence never anticipated, which is how the two
# missing actions got in.
RENOVATE_DOC="docs/renovate.md"

shopt -s nullglob
renovate_workflow_files=(.github/workflows/*.yml .github/workflows/*.yaml)
shopt -u nullglob

renovate_table="$(awk '
  /^\| Dependency \| Pinned as \| Where \| How Renovate finds it \|/ { in_table = 1; next }
  in_table && /^\|[ :-]*-/ { next }
  in_table && /^\|/ { print; next }
  in_table { exit }
' "${RENOVATE_DOC}")"

if ((${#renovate_workflow_files[@]} == 0)); then
  fail "the workflows the table is a copy of exist" ".github/workflows/ holds no workflow file"
elif [[ -z "${renovate_table}" ]]; then
  fail "${RENOVATE_DOC} still carries a 'What is tracked' table" \
    "no table under the header '| Dependency | Pinned as | Where | How Renovate finds it |'"
else
  pass "${RENOVATE_DOC} still carries a 'What is tracked' table ($(grep -c '^|' <<<"${renovate_table}") rows)"

  # Cell N of a pipe-table row, trimmed. The row opens with `|`, so awk's field
  # N+1 is the Nth cell.
  renovate_cell() {
    awk -F'|' -v n="$2" '{ cell = $(n + 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", cell); print cell }' <<<"$1"
  }

  # The Nth backticked token in a cell, without its backticks. Every literal in
  # this table is written in backticks and everything around them is prose, so
  # this is what separates a claim about the tree from a description of it.
  renovate_ticked() {
    # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
    grep -oE '`[^`]+`' <<<"$1" | sed -n "$2p" | tr -d '`'
  }

  # `[A-Za-z0-9]` on the first character deliberately: a local action is used as
  # `./.github/actions/...`, which Renovate's github-actions manager does not
  # track and which must not be demanded of the table.
  renovate_used_actions="$(grep -hoE '^[[:space:]]*uses:[[:space:]]*[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9._/-]+@' "${renovate_workflow_files[@]}" |
    sed -E 's/.*uses:[[:space:]]*//; s/@$//' | sort -u)"

  renovate_runner_labels="$(grep -hoE '^[[:space:]]*runs-on:[[:space:]]*\S+' "${renovate_workflow_files[@]}" |
    sed -E 's/.*runs-on:[[:space:]]*//' | sort -u | tr '\n' ' ')"
  renovate_runner_labels="${renovate_runner_labels% }"

  renovate_documented_actions=""
  renovate_documented_runner=""

  while IFS= read -r renovate_row; do
    [[ -n "${renovate_row}" ]] || continue
    renovate_dep_cell="$(renovate_cell "${renovate_row}" 1)"
    renovate_pin_cell="$(renovate_cell "${renovate_row}" 2)"
    renovate_where_cell="$(renovate_cell "${renovate_row}" 3)"
    renovate_how_cell="$(renovate_cell "${renovate_row}" 4)"

    renovate_dep="$(renovate_ticked "${renovate_dep_cell}" 1)"
    [[ -n "${renovate_dep}" ]] || renovate_dep="${renovate_dep_cell}"

    # The Where column names a file by basename -- `build.yml`, `zizmor.yaml` --
    # or by its path from the repo root. A row pointing at a file that is gone
    # cannot be checked by hand either.
    renovate_where_file="$(renovate_ticked "${renovate_where_cell}" 1)"
    renovate_where_path=""
    if [[ -n "${renovate_where_file}" && -f "${renovate_where_file}" ]]; then
      renovate_where_path="${renovate_where_file}"
    elif [[ -n "${renovate_where_file}" && -f ".github/workflows/${renovate_where_file}" ]]; then
      renovate_where_path=".github/workflows/${renovate_where_file}"
    fi
    if [[ -z "${renovate_where_path}" ]]; then
      fail "the file the table says carries the ${renovate_dep} pin exists" \
        "its Where column names ${renovate_where_file:-no file in backticks}"
      continue
    fi
    pass "the file the table says carries the ${renovate_dep} pin exists: ${renovate_where_path}"

    if [[ "${renovate_how_cell}" == *"github-actions"* && "${renovate_dep}" == */* ]]; then
      renovate_documented_actions+="${renovate_dep}"$'\n'
      if grep -qF -- "uses: ${renovate_dep}@" "${renovate_where_path}"; then
        pass "${renovate_where_path##*/} still pins the action its row credits it with: ${renovate_dep}"
      else
        fail "${renovate_where_path##*/} still pins the action its row credits it with: ${renovate_dep}" \
          "no 'uses: ${renovate_dep}@' line in that file"
      fi
      continue
    fi

    if [[ "${renovate_how_cell}" == *"github-actions"* ]]; then
      # The one built-in-manager row that is not an action: the runner label,
      # which Renovate bumps like any other pin. Checked against every workflow
      # below rather than against the file this row happens to name, because a
      # runner left behind on one workflow is the whole failure.
      renovate_documented_runner="$(renovate_ticked "${renovate_pin_cell}" 1)"
      continue
    fi

    # Every remaining row -- the custom regex managers and the two digest-pinned
    # `FROM` lines -- states the literal its pin is written as. It is reduced to
    # the part that does not move when the version does: `cosign-release: vX.Y.Z`
    # is searched for as `cosign-release`, `quay.io/coreos/chunkah:vX.Y.Z` as the
    # image path. `…` is the document's own mark for the part that moves and is
    # read as `.*`, which is what makes `:latest@sha256:…` and `FROM … AS brew`
    # checkable rather than skippable. A row whose pin cell states no literal at
    # all -- bootc, pinned as prose by "git tag **and** commit SHA" -- falls back
    # to the literals in its Where column, which is where it names them.
    renovate_pin_token="$(renovate_ticked "${renovate_pin_cell}" 1)"
    if [[ "${renovate_pin_token}" == *"…"* || "${renovate_pin_token}" == *"@"* ]]; then
      renovate_keys="${renovate_pin_token}"
    else
      renovate_keys="${renovate_pin_token%%:*}"
    fi
    # The two `dockerfile` manager rows describe references the build resolves
    # by digest, and the digest is the half that makes the pin a pin -- a tag is
    # mutable and `:latest` is the most mutable of them. A row reduced to its
    # tag still matches the line it describes, so the shape is asserted here
    # rather than left to the search below.
    if [[ "${renovate_how_cell}" == *"dockerfile"* ]]; then
      if [[ "${renovate_pin_token}" == *"@sha256:"* ]]; then
        pass "the ${renovate_dep} row still states the digest the build pins by"
      else
        fail "the ${renovate_dep} row still states the digest the build pins by" \
          "its pin cell reads '${renovate_pin_token}', which describes a mutable tag"
      fi
    fi

    # Whatever else the Where column states in backticks after the filename is
    # a claim about that file too -- the `ARG` names bootc is pinned by, the
    # `FROM … AS brew` stage the payload is read from. The brew row states both
    # a digest shape and a stage name, and only the stage name distinguishes it
    # from the base image row above it.
    renovate_keys+=$'\n'"$(renovate_ticked "${renovate_where_cell}" 2)"
    renovate_keys+=$'\n'"$(renovate_ticked "${renovate_where_cell}" 3)"

    while IFS= read -r renovate_key; do
      [[ -n "${renovate_key}" ]] || continue
      # A plain substring search reports `quay.io/coreos/chunka` as present in
      # `quay.io/coreos/chunkah`, so a row that loses a character from an image
      # path passes -- which is precisely the hand-copy error this exists for.
      # The key is therefore anchored on both ends against the characters a
      # name is made of, except where it begins or ends mid-token (`:latest@…`
      # continues a `FROM` line; a trailing `…` is already open-ended).
      #
      # A key that already carries a `:` or `@` is a whole image reference, and
      # there the tag and digest are part of the token: `…/brew:latest` must
      # not be satisfied by `…/brew:latest@sha256:<digest>`, or a row that drops
      # the digest half of a pin reads as checked. Those two characters join the
      # boundary class for such a key and stay out of it otherwise, since a bare
      # name like `cosign-release` is followed by the `:` of its own YAML key.
      renovate_boundary='[^A-Za-z0-9_./-]'
      [[ "${renovate_key}" == *[:@]* ]] && renovate_boundary='[^A-Za-z0-9_./@:-]'
      renovate_pattern="$(sed -E 's/[][\\.^$*+?(){}|]/\\&/g' <<<"${renovate_key}")"
      renovate_pattern="${renovate_pattern//…/.*}"
      [[ "${renovate_key}" =~ ^[A-Za-z0-9] ]] &&
        renovate_pattern="(^|${renovate_boundary})${renovate_pattern}"
      [[ "${renovate_key}" =~ [A-Za-z0-9]$ ]] &&
        renovate_pattern="${renovate_pattern}(${renovate_boundary}|$)"
      renovate_found=0
      grep -qE -- "${renovate_pattern}" "${renovate_where_path}" && renovate_found=1
      if ((renovate_found)); then
        pass "${renovate_where_path##*/} still carries the ${renovate_dep} pin as the table writes it: ${renovate_key}"
      else
        fail "${renovate_where_path##*/} still carries the ${renovate_dep} pin as the table writes it: ${renovate_key}" \
          "the row says the pin is there and nothing in that file matches it"
      fi
    done <<<"${renovate_keys}"
  done <<<"${renovate_table}"

  renovate_documented_actions="$(grep -v '^$' <<<"${renovate_documented_actions}" | sort -u)"

  # Both directions, and the omission is the one that hurts: an action added to
  # a workflow is tracked by Renovate whether the table knows about it or not,
  # so the table quietly becomes a list of *some* of what is tracked -- which is
  # indistinguishable, to a reader, from a list of all of it.
  renovate_untabled=""
  while IFS= read -r renovate_action; do
    [[ -n "${renovate_action}" ]] || continue
    grep -qxF -- "${renovate_action}" <<<"${renovate_documented_actions}" ||
      renovate_untabled+="${renovate_action} "
  done <<<"${renovate_used_actions}"
  assert_equal "every action a workflow pins has a row in the table" "${renovate_untabled% }" ""

  renovate_unused=""
  while IFS= read -r renovate_action; do
    [[ -n "${renovate_action}" ]] || continue
    grep -qxF -- "${renovate_action}" <<<"${renovate_used_actions}" ||
      renovate_unused+="${renovate_action} "
  done <<<"${renovate_documented_actions}"
  assert_equal "every action the table lists is still pinned by a workflow" "${renovate_unused% }" ""

  # One label for every job in every workflow, so the set collapses to one
  # token and the row either is that token or is stale. If the repo ever runs
  # two runner images on purpose, this fails until the table says so -- which is
  # the right outcome for a row a reader treats as "the runner".
  assert_equal "the runner image the table names is the one every job asks for" \
    "${renovate_documented_runner}" "${renovate_runner_labels}"

  # The opening sentence names the places Renovate looks. It is the claim a
  # reader uses to decide whether a new pin is watched, and it said
  # `Containerfile` and one workflow while four other workflows carried pins.
  renovate_opening="$(awk '/^## / { exit } { print }' "${RENOVATE_DOC}" | tr '\n' ' ' | tr -s ' ')"

  if grep -qF -- 'Containerfile' <<<"${renovate_opening}"; then
    pass "the opening still names the Containerfile among the places Renovate looks"
  else
    fail "the opening still names the Containerfile among the places Renovate looks" \
      "it carries the bootc tag and commit and both digest-pinned FROM lines"
  fi

  renovate_pin_carrying=()
  for renovate_workflow in "${renovate_workflow_files[@]}"; do
    grep -qE '^[[:space:]]*uses:[[:space:]]*[A-Za-z0-9]' "${renovate_workflow}" &&
      renovate_pin_carrying+=("${renovate_workflow}")
  done

  # Naming the directory covers every file in it, including the next one added.
  # Naming files individually is accepted too, and then the list must be
  # complete -- a workflow pinning an action that the sentence does not reach is
  # exactly the state this check was written in.
  if grep -qE -- '\.github/workflows/([^A-Za-z0-9_.-]|$)' <<<"${renovate_opening}"; then
    pass "the opening names the whole workflow directory Renovate looks in (${#renovate_pin_carrying[@]} of those files carry a pin)"
  else
    renovate_unnamed=""
    for renovate_workflow in "${renovate_pin_carrying[@]+"${renovate_pin_carrying[@]}"}"; do
      grep -qF -- "${renovate_workflow##*/}" <<<"${renovate_opening}" ||
        renovate_unnamed+="${renovate_workflow##*/} "
    done
    assert_equal "the opening names every workflow file that carries a tracked pin" \
      "${renovate_unnamed% }" ""
  fi
fi

# ---------------------------------------------------------------------------
group "Installation runbook (docs/installation.md is a hand copy of the Justfile, the Containerfile targets and scripts/quickstart.sh)"

# docs/installation.md is the document a new user follows, and every literal in
# it -- recipe names, `BUILD_*` variables, the default disk size, the flavor
# suffixes, the published image names, the exact `bootc install to-disk` flag
# set, and the list of things the quickstart refuses to do -- is a hand copy of
# something else in this tree. Nothing read it: it is not shell, so
# tests/check-coverage.sh cannot see it, and no test file mentioned it. A
# renamed recipe, a different default, or a guardrail deleted from
# scripts/quickstart.sh left the documented procedure describing a repository
# that no longer exists, with every check still green.
#
# What follows joins the doc to the things it claims, in both directions where
# a one-way check would pass on an empty extraction.

INSTALL_DOC="docs/installation.md"
QUICKSTART="scripts/quickstart.sh"

# Commands the doc actually tells a reader to run: fenced blocks plus inline
# code spans. Prose is excluded deliberately -- "this project uses `just` as a
# command runner" is not an instruction to run a recipe named `as`.
install_doc_commands="$( {
  awk '/^```/ { in_block = !in_block; next } in_block' "${INSTALL_DOC}"
  # The backticks are markdown, not command substitution.
  # shellcheck disable=SC2016
  grep -o '`[^`]*`' "${INSTALL_DOC}" | tr -d '`'
} )"

# Recipe names the Justfile defines. `:=` assignments are variables, not
# recipes, and recipe bodies are indented, so an unindented name followed by a
# `:` is the whole grammar that matters here.
justfile_recipes="$(grep -v ':=' "${JUSTFILE}" |
  sed -n 's/^\([a-z][a-zA-Z0-9_-]*\)\([[:space:]][^:]*\)\{0,1\}:.*$/\1/p' | sort -u)"
documented_recipes="$(grep -Eo '(^|[^[:alnum:]_.-])just [a-z][a-zA-Z0-9-]*' <<<"${install_doc_commands}" |
  sed 's/.*just //' | sort -u)"

# The load-bearing subset has to still be named, or deleting the lines that
# name a recipe would satisfy the "every documented recipe exists" check by
# documenting nothing at all.
missing_from_doc=""
assert_absent "docs/installation.md offers no template copy, because this repository is not a template" \
  "docs/installation.md" '--template Danathar/arch-bootc'

for recipe in build-base build-containerfile build-xfce build-gnome generate-bootable-image quickstart; do
  grep -qx -- "${recipe}" <<<"${documented_recipes}" || missing_from_doc+="${recipe} "
done
if [[ -z "${missing_from_doc}" ]]; then
  pass "the installation runbook still names the build, image and quickstart recipes"
else
  fail "the installation runbook still names the build, image and quickstart recipes" \
    "${INSTALL_DOC} no longer runs: ${missing_from_doc}"
fi

undefined_recipes=""
while IFS= read -r recipe; do
  [[ -n "${recipe}" ]] || continue
  grep -qx -- "${recipe}" <<<"${justfile_recipes}" || undefined_recipes+="${recipe} "
done <<<"${documented_recipes}"
if [[ -z "${undefined_recipes}" ]]; then
  pass "every \`just\` recipe docs/installation.md tells a reader to run is defined in the Justfile"
else
  fail "every \`just\` recipe docs/installation.md tells a reader to run is defined in the Justfile" \
    "documented but not a recipe: ${undefined_recipes}"
fi

# generate-bootable-image keeps an existing bootable.img but installs into it
# with --wipe, so the page must warn about the loss and not promise safety.
# shellcheck disable=SC2016 # literal backticks
assert_present "docs/installation.md warns that an existing bootable.img is erased" \
  "${INSTALL_DOC}" 'installs into it with `--wipe`, which erases everything in it' \
  "generate-bootable-image wipes an existing bootable.img and the page does not say so"

# `BUILD_*` knobs. The Justfile reads them through env(); a renamed variable
# leaves the documented override silently doing nothing, because `just` accepts
# an unknown environment variable without complaint.
documented_build_env="$(grep -Eo 'BUILD_[A-Z_]+' "${INSTALL_DOC}" | sort -u)"
unread_build_env=""
while IFS= read -r var; do
  [[ -n "${var}" ]] || continue
  grep -q "env(\"${var}\"" "${JUSTFILE}" || unread_build_env+="${var} "
done <<<"${documented_build_env}"
if [[ -z "${unread_build_env}" ]]; then
  pass "every BUILD_* override docs/installation.md documents is read by the Justfile"
else
  fail "every BUILD_* override docs/installation.md documents is read by the Justfile" \
    "documented but never read: ${unread_build_env}"
fi

for var in BUILD_DISK_SIZE BUILD_FLAVOR; do
  if grep -qx -- "${var}" <<<"${documented_build_env}"; then
    pass "docs/installation.md still documents ${var}"
  else
    fail "docs/installation.md still documents ${var}" \
      "the override exists in the Justfile but the runbook no longer mentions it"
  fi
done

# Disk size. The doc's `truncate` line, the qcow2 filename it uses from there
# on, and the Justfile default are three copies of one number.
just_disk_size="$(sed -n 's/^disk_size[[:space:]]*:=[[:space:]]*env("BUILD_DISK_SIZE",[[:space:]]*"\([^"]*\)").*/\1/p' "${JUSTFILE}")"
doc_truncate_size="$(grep -Eo 'truncate -s [0-9]+[A-Za-z]?' "${INSTALL_DOC}" | awk '{ print $3 }' | sort -u | tr '\n' ' ')"
doc_truncate_size="${doc_truncate_size% }"
if [[ -z "${just_disk_size}" ]]; then
  fail "the Justfile still defaults the generated disk size" "no disk_size := env(\"BUILD_DISK_SIZE\", ...) line"
else
  assert_equal "docs/installation.md creates the raw disk at the Justfile's default size" \
    "${doc_truncate_size}" "${just_disk_size}"
  doc_qcow_size="$(grep -Eo 'arch-bootc-[0-9]+[a-z]?\.qcow2' "${INSTALL_DOC}" | sed 's/^arch-bootc-//; s/\.qcow2$//' | sort -u | tr '\n' ' ')"
  doc_qcow_size="${doc_qcow_size% }"
  assert_equal "the qcow2 filename docs/installation.md carries forward names that same size" \
    "${doc_qcow_size}" "${just_disk_size,,}"
  # The quickstart prompts for the same default, so a reader who takes the
  # guided path lands on the disk the manual path describes.
  quickstart_disk_default="$(sed -n 's/^[[:space:]]*ask DISK_SIZE .*"\([0-9]*[A-Za-z]\)"[[:space:]]*$/\1/p' "${QUICKSTART}")"
  assert_equal "scripts/quickstart.sh offers the same default disk size" \
    "${quickstart_disk_default}" "${just_disk_size}"
fi

# Flavors. The doc names the published images; the Containerfile defines the
# targets and .github/workflows/build.yml builds the matrix. All three lists
# are maintained by hand.
containerfile_flavors="$(sed -n 's/^FROM base-core AS \([a-z0-9-]*\).*/\1/p' "${CONTAINERFILE}" | sort -u | tr '\n' ' ')"
containerfile_flavors="${containerfile_flavors% }"
workflow_flavors="$(sed -n 's/^[[:space:]]*flavor:[[:space:]]*\[\(.*\)\].*/\1/p' "${BUILD_WORKFLOW}" |
  tr -d ' ' | tr ',' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')"
workflow_flavors="${workflow_flavors% }"
doc_flavors="$(grep -Eo 'arch-bootc-[a-z]+' "${INSTALL_DOC}" | sed 's/^arch-bootc-//' | sort -u | tr '\n' ' ')"
doc_flavors="${doc_flavors% }"
if [[ -z "${containerfile_flavors}" || -z "${workflow_flavors}" || -z "${doc_flavors}" ]]; then
  fail "the flavor list can be read from the Containerfile, the build workflow and the runbook" \
    "Containerfile: '${containerfile_flavors}', workflow: '${workflow_flavors}', doc: '${doc_flavors}'"
else
  assert_equal "the build workflow builds exactly the Containerfile's flavor targets" \
    "${workflow_flavors}" "${containerfile_flavors}"
  assert_equal "docs/installation.md names exactly the published flavors" \
    "${doc_flavors}" "${workflow_flavors}"
fi

# Local tag vs published name. This asymmetry is the one thing in the doc most
# likely to be "tidied" into consistency: a locally built kde image is
# *unsuffixed* (`arch-bootc:latest`), while every published image -- kde
# included -- carries its flavor suffix.
assert_present "the Justfile leaves the kde flavor's local tag unsuffixed" \
  "${JUSTFILE}" 'image_ref[[:space:]]*:=[[:space:]]*if flavor == "kde"' \
  "docs/installation.md tells the reader a local kde build is arch-bootc:latest"
just_image_name="$(sed -n 's/^image_name[[:space:]]*:=[[:space:]]*env("BUILD_IMAGE_NAME",[[:space:]]*"\([^"]*\)").*/\1/p' "${JUSTFILE}")"
just_image_tag="$(sed -n 's/^image_tag[[:space:]]*:=[[:space:]]*env("BUILD_IMAGE_TAG",[[:space:]]*"\([^"]*\)").*/\1/p' "${JUSTFILE}")"
if [[ -z "${just_image_name}" || -z "${just_image_tag}" ]]; then
  fail "the Justfile defaults the local image name and tag" \
    "name: '${just_image_name}', tag: '${just_image_tag}'"
elif grep -qF -- "${just_image_name}:${just_image_tag}" "${INSTALL_DOC}"; then
  pass "docs/installation.md names the local kde tag the Justfile actually builds"
else
  fail "docs/installation.md names the local kde tag the Justfile actually builds" \
    "the runbook never mentions ${just_image_name}:${just_image_tag}"
fi

# build.yml publishes ${IMAGE_NAME}-${flavor} for every flavor, so an
# unsuffixed ghcr.io reference in the runbook points at a package that is never
# pushed -- a 404 for the reader, on the very first command of Path A.
assert_absent "docs/installation.md never points at an unsuffixed published image" \
  "${INSTALL_DOC}" 'ghcr\.io/[^ /]+/arch-bootc:' \
  "the workflow publishes arch-bootc-<flavor>; an unsuffixed ghcr.io tag does not exist"
assert_present "the build workflow still suffixes the published image with the flavor" \
  "${BUILD_WORKFLOW}" 'IMAGE_NAME=\$\{IMAGE_NAME,,\}-\$\{\{ matrix\.flavor \}\}'

# The `bootc install to-disk` flag set. The doc prints it twice (to a file via
# loopback, and straight at a device), the Justfile runs the first form and
# scripts/quickstart.sh runs both. Flags here are not cosmetic: dropping
# --wipe, --composefs-backend or --bootloader changes what gets installed.
#
# Continuation lines are joined first, then everything from `bootc install
# to-disk` onwards is read, so the surrounding `podman run` flags are not
# mistaken for installer flags.
bootc_install_flags() {
  local want="$1" invocation flags
  sed -e 's/^[[:space:]]*#.*$//' -e ':a' -e '/\\$/N' -e 's/\\\n[[:space:]]*/ /' -e 'ta' |
    grep -o 'bootc install to-disk.*' |
    while IFS= read -r invocation; do
      flags="$(grep -Eo -- '--[a-z-]+' <<<"${invocation}" | sort -u | tr '\n' ' ')"
      flags="${flags% }"
      [[ -n "${flags}" ]] || continue
      case "${flags}" in
        *--via-loopback*) [[ "${want}" == "loopback" ]] && printf '%s\n' "${flags}" ;;
        *) [[ "${want}" == "device" ]] && printf '%s\n' "${flags}" ;;
      esac
    done | sort -u | tr '\n' '/'
}

doc_loopback_flags="$(printf '%s\n' "${install_doc_commands}" | bootc_install_flags loopback)"
doc_device_flags="$(printf '%s\n' "${install_doc_commands}" | bootc_install_flags device)"
just_loopback_flags="$(bootc_install_flags loopback <"${JUSTFILE}")"
quickstart_loopback_flags="$(bootc_install_flags loopback <"${QUICKSTART}")"
quickstart_device_flags="$(bootc_install_flags device <"${QUICKSTART}")"

if [[ -z "${doc_loopback_flags}" || -z "${doc_device_flags}" ]]; then
  fail "docs/installation.md still prints both bootc install forms" \
    "loopback: '${doc_loopback_flags}', device: '${doc_device_flags}'"
else
  # The recipe installs a local tag as it stands. Only the documented command
  # and the quickstart run a digest, so only they name the tag to update from.
  assert_equal "the documented loopback install runs the flags \`just generate-bootable-image\` runs" \
    "${doc_loopback_flags/ --target-imgref/}" "${just_loopback_flags}"
  for pinned_install in "documented loopback:${doc_loopback_flags}" "documented bare-metal:${doc_device_flags}"; do
    if [[ "${pinned_install#*:}" == *--target-imgref* ]]; then
      pass "the ${pinned_install%%:*} install names the tag the system updates from"
    else
      fail "the ${pinned_install%%:*} install names the tag the system updates from" \
        "${INSTALL_DOC} installs a digest without --target-imgref, so 'bootc upgrade' would never find an update"
    fi
  done
  assert_equal "the documented loopback install runs the flags the quickstart runs" \
    "${doc_loopback_flags}" "${quickstart_loopback_flags}"
  assert_equal "the upgrade test installs with the documented loopback flags" \
    "$(bootc_install_flags loopback <scripts/upgrade-test.sh)" "${doc_loopback_flags}"
  assert_equal "the documented bare-metal install runs the flags the quickstart runs" \
    "${doc_device_flags}" "${quickstart_device_flags}"
fi

# --via-loopback is a guardrail, not a detail: the doc promises image *files*
# are only ever installed through it, and the difference between the two forms
# above is exactly that promise.
if [[ "${doc_device_flags}" == *"--via-loopback"* ]]; then
  fail "the documented bare-metal install writes at the device, not through a loop device" \
    "--via-loopback appeared in the device form"
else
  pass "the documented bare-metal install writes at the device, not through a loop device"
fi

# The filesystem the installer is told to create is spelled out in the doc and
# defaulted in the Justfile.
just_filesystem="$(sed -n 's/^filesystem[[:space:]]*:=[[:space:]]*env("BUILD_FILESYSTEM",[[:space:]]*"\([^"]*\)").*/\1/p' "${JUSTFILE}")"
doc_filesystem="$(grep -Eo '\-\-filesystem [a-z0-9]+' "${INSTALL_DOC}" | awk '{ print $2 }' | sort -u | tr '\n' ' ')"
doc_filesystem="${doc_filesystem% }"
quickstart_filesystem="$(grep -Eo '\-\-filesystem [a-z0-9]+' "${QUICKSTART}" | awk '{ print $2 }' | sort -u | tr '\n' ' ')"
quickstart_filesystem="${quickstart_filesystem% }"
if [[ -z "${just_filesystem}" ]]; then
  fail "the Justfile defaults the installed filesystem" "no filesystem := env(\"BUILD_FILESYSTEM\", ...) line"
else
  assert_equal "docs/installation.md installs the filesystem the Justfile defaults to" \
    "${doc_filesystem}" "${just_filesystem}"
  assert_equal "scripts/quickstart.sh installs that same filesystem" \
    "${quickstart_filesystem}" "${just_filesystem}"
fi

# ---------------------------------------------------------------------------
group "Quickstart guardrails (docs/installation.md: 'enforced in code rather than left to you to remember')"

# Each assertion below is one sentence of the doc's "What it refuses to do"
# list. The doc is the only place that states these as promises, so a guardrail
# deleted from scripts/quickstart.sh leaves the promise standing alone.

assert_present "the quickstart refuses a disk image on tmpfs or ramfs" \
  "${QUICKSTART}" 'tmpfs\|ramfs\)' \
  "docs/installation.md: 'Refuses to put a multi-GB disk image on tmpfs'"
tmpfs_guard_calls="$(grep -c 'assert_not_tmpfs' "${QUICKSTART}")"
if ((tmpfs_guard_calls >= 2)); then
  pass "the tmpfs guard is called, not merely defined"
else
  fail "the tmpfs guard is called, not merely defined" \
    "assert_not_tmpfs appears ${tmpfs_guard_calls} time(s); a definition with no call enforces nothing"
fi

assert_present "the quickstart checks a VM name against both libvirt connections" \
  "${QUICKSTART}" 'for conn in "qemu:///session" "qemu:///system"'
assert_present "an unreadable libvirt inventory fails closed" \
  "${QUICKSTART}" 'could not inventory VMs on' \
  "docs/installation.md: 'An unreadable inventory fails closed; it never destroys, undefines or recreates an existing VM'"
assert_absent "the quickstart never mutates qemu:///system" \
  "${QUICKSTART}" 'qemu:///system.*(destroy|undefine|define |create|pool-|vol-|--connect)' \
  "docs/installation.md: 'It performs a read-only name-collision check against qemu:///system, but never modifies that shared connection'"

assert_present "the quickstart snapshots session storage pools before creating a VM" \
  "${QUICKSTART}" 'list_session_pools'
assert_absent "the quickstart never removes a storage pool itself" \
  "${QUICKSTART}" 'run[[:space:]]+(sudo[[:space:]]+)?virsh[^|;&]*pool-(destroy|undefine|delete)' \
  "docs/installation.md: 'it never removes a pool automatically' -- the cleanup commands are printed for the reader to run"

assert_present "a bare-metal target is refused when it backs the running system" \
  "${QUICKSTART}" 'backs this running system'
assert_present "a bare-metal target is refused when anything on it is mounted" \
  "${QUICKSTART}" 'has mounted partitions or active swap'
assert_present "the reader retypes the resolved device path" \
  "${QUICKSTART}" 'Retype the resolved device path'
assert_present "the reader then types ERASE in capitals" \
  "${QUICKSTART}" '"ERASE"'

# The signature families the doc names by initialism, joined to the blkid
# strings the script actually greps for. A family dropped from that -E list is
# a disk the script stops refusing, and the doc still promises it does.
doc_signature_families="$(grep -Eo '(ZFS|LVM|RAID|LUKS)( / (ZFS|LVM|RAID|LUKS))+' "${INSTALL_DOC}" |
  head -1 | tr '/' '\n' | tr -d ' ' | sed '/^$/d' | sort -u)"
quickstart_signature_tokens="$(grep -Eo "grep -Ew '[^']+'" "${QUICKSTART}" | head -1 | tr "'" '\n' |
  grep -F '_' | tr '|' '\n' | sed '/^$/d')"
if [[ -z "${doc_signature_families}" || -z "${quickstart_signature_tokens}" ]]; then
  fail "the refused storage signatures can be read from both the runbook and the quickstart" \
    "doc: '${doc_signature_families//$'\n'/ }', quickstart: '${quickstart_signature_tokens//$'\n'/ }'"
else
  unrefused_families=""
  while IFS= read -r family; do
    [[ -n "${family}" ]] || continue
    grep -qi -- "${family}" <<<"${quickstart_signature_tokens}" || unrefused_families+="${family} "
  done <<<"${doc_signature_families}"
  if [[ -z "${unrefused_families}" ]]; then
    pass "every storage-signature family docs/installation.md promises is refused is one the quickstart greps for"
  else
    fail "every storage-signature family docs/installation.md promises is refused is one the quickstart greps for" \
      "promised but not matched by scripts/quickstart.sh: ${unrefused_families}"
  fi
fi

# "It captures the device identity and repeats every safety check after pulling
# the image, immediately before --wipe." Pull, then re-check, then install: the
# order is the claim, because a check that runs only before a minutes-long pull
# is a check against a stale view of the disk.
baremetal_body_start="$(grep -n '^flow_baremetal()' "${QUICKSTART}" | head -1 | cut -d: -f1)"
if [[ -z "${baremetal_body_start}" ]]; then
  fail "scripts/quickstart.sh still has a bare-metal flow" "no flow_baremetal() definition"
else
  baremetal_body="$(tail -n "+${baremetal_body_start}" "${QUICKSTART}" | sed -n '1,/^}$/p')"
  prepare_line="$(grep -n '^[[:space:]]*prepare_image$' <<<"${baremetal_body}" | head -1 | cut -d: -f1)"
  identity_line="$(grep -n 'assert_target_identity "' <<<"${baremetal_body}" | head -1 | cut -d: -f1)"
  revalidate_line="$(grep -n 'validate_baremetal_target "' <<<"${baremetal_body}" | tail -1 | cut -d: -f1)"
  install_line="$(grep -n 'bootc install to-disk' <<<"${baremetal_body}" | head -1 | cut -d: -f1)"
  if [[ -z "${prepare_line}" || -z "${identity_line}" || -z "${revalidate_line}" || -z "${install_line}" ]]; then
    fail "the bare-metal flow pulls, re-checks, then installs" \
      "prepare_image: '${prepare_line}', identity: '${identity_line}', revalidate: '${revalidate_line}', install: '${install_line}'"
  elif ((prepare_line < identity_line && identity_line < install_line && revalidate_line > prepare_line && revalidate_line < install_line)); then
    pass "the bare-metal flow re-checks the target identity and the target itself after pulling the image, before installing"
  else
    fail "the bare-metal flow re-checks the target identity and the target itself after pulling the image, before installing" \
      "order was prepare_image:${prepare_line} identity:${identity_line} revalidate:${revalidate_line} install:${install_line}"
  fi
fi

# "For VM installs, one of xorriso, genisoimage, or mkisofs is also required."
# Both directions: a tool the script would accept but the doc does not list
# sends a reader installing something they do not need, and a tool the doc
# lists that the script no longer accepts fails after they installed it.
# The backticks are markdown, not command substitution: the doc has to name
# each tool as code, so prose mentioning one in passing is not counted.
# shellcheck disable=SC2016
doc_iso_tools="$(grep -Eo '`(xorriso|genisoimage|mkisofs)`' "${INSTALL_DOC}" | tr -d '`' | sort -u | tr '\n' ' ')"
doc_iso_tools="${doc_iso_tools% }"
quickstart_iso_tools="$(sed -n 's/^[[:space:]]*for candidate in \(.*\); do$/\1/p' "${QUICKSTART}" |
  head -1 | tr ' ' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')"
quickstart_iso_tools="${quickstart_iso_tools% }"
if [[ -z "${quickstart_iso_tools}" ]]; then
  fail "scripts/quickstart.sh still searches for a seed-ISO tool" "no 'for candidate in ...' loop found"
else
  assert_equal "docs/installation.md lists exactly the seed-ISO tools the quickstart accepts" \
    "${doc_iso_tools}" "${quickstart_iso_tools}"
fi

# "The quickstart checks all required tools before changing storage." Every
# need_cmd and the ISO-tool search have to come before the first mutation in
# the VM flow, or the reader loses a partly written disk image to a missing
# tool.
vm_body_start="$(grep -n '^flow_vm()' "${QUICKSTART}" | head -1 | cut -d: -f1)"
if [[ -z "${vm_body_start}" ]]; then
  fail "scripts/quickstart.sh still has a VM flow" "no flow_vm() definition"
else
  vm_body="$(tail -n "+${vm_body_start}" "${QUICKSTART}" | sed -n '1,/^}$/p')"
  last_tool_check="$(grep -n 'need_cmd \|find_iso_tool' <<<"${vm_body}" | tail -1 | cut -d: -f1)"
  first_mutation="$(grep -n '^[[:space:]]*run \|^[[:space:]]*confirm ' <<<"${vm_body}" | head -1 | cut -d: -f1)"
  if [[ -z "${last_tool_check}" || -z "${first_mutation}" ]]; then
    fail "the VM flow checks its tools before touching storage" \
      "last tool check: '${last_tool_check}', first mutation: '${first_mutation}'"
  else
    assert_equal "the VM flow checks every required tool before the first mutating step" \
      "$((last_tool_check < first_mutation))" "1"
  fi
fi

# --dry-run is documented as performing the same read-only validation while
# creating nothing. `run` is the single chokepoint that makes that true.
assert_present "scripts/quickstart.sh accepts --dry-run" \
  "${QUICKSTART}" '\-\-dry-run\) DRY_RUN=1'
assert_present "--dry-run prints a mutating command instead of running it" \
  "${QUICKSTART}" 'DRY_RUN.*-eq 1' \
  "docs/installation.md: '--dry-run ... does not create, modify, or delete resources'"

# ---------------------------------------------------------------------------
group "Cross-document links (docs/installation.md hands the reader to three other documents)"

# Every relative link in the runbook, and every anchor on one. A heading
# renamed in vm-workflow.md or first-boot.md silently turns the hand-off into a
# link that lands at the top of the page -- or, for a renamed file, at a 404.
assert_doc_links_resolve "${INSTALL_DOC}" \
  "no relative links found; the hand-off to vm-workflow.md and first-boot.md is gone"

# ---------------------------------------------------------------------------
group "Day-2 runbook (docs/updating.md is a hand copy of the bootc pin, the published images, packages-base.txt and ostree-pkg-diff)"

# docs/updating.md is what an operator reads after the machine is already
# installed: the image to `bootc switch` to, the bootc version that fixes a
# composefs GC failure, which package ships `crun`, whether this repository
# ships an /etc/containers/storage.conf, and what `ostree-pkg-diff` does to the
# deployments it compares. Nothing read it. It is not shell, so
# tests/check-coverage.sh cannot see it, and no test file mentioned it.
#
# Two of its claims are live: `BOOTC_VERSION` is bumped by Renovate on a
# schedule, and the flavor matrix decides which image names exist at all. The
# rest are one-way copies that a change elsewhere silences rather than breaks.
# Every assertion below joins the doc to the thing it is a copy of.

UPDATING_DOC="docs/updating.md"
PKG_DIFF="system_files/usr/bin/ostree-pkg-diff"

# Fenced blocks by info string. The doc uses ```bash for commands the reader
# runs and ```text for output and file content it reads, and the two carry
# different obligations -- the `driver`/`runroot`/`graphroot` triple appears in
# both, once as "these values mean the file is redundant" and once as "write
# this file yourself", so a single undifferentiated extraction would conflate
# the check with the fix.
updating_fenced() {
  local want="$1"
  awk -v want="${want}" '
    /^```/ { if (in_block) { in_block = 0 } else { in_block = (substr($0, 4) == want) } ; next }
    in_block' "${UPDATING_DOC}"
}

# Section headings, fenced blocks excluded: a `# comment` inside a ```bash
# block is a shell comment, not a Markdown heading.
updating_headings="$(awk '/^```/ { in_block = !in_block; next } !in_block && /^#{1,6} /' "${UPDATING_DOC}")"

if [[ ! -f "${UPDATING_DOC}" ]]; then
  fail "the day-2 runbook exists" "${UPDATING_DOC} is missing; README.md's documentation table links to it"
else
  # README.md's table is the only index of what this document covers. Assert the
  # three subjects it advertises are still sections here, or every extraction
  # below starts passing by finding nothing to check.
  missing_sections=""
  while IFS= read -r want; do
    grep -qi -- "${want}" <<<"${updating_headings}" || missing_sections+="${want}; "
  done <<'SECTIONS'
Updating Installed Systems
composefs garbage collection
rootless podman
Comparing packages between deployments
SECTIONS
  if [[ -z "${missing_sections}" ]]; then
    pass "docs/updating.md still has the sections README.md's table advertises"
  else
    fail "docs/updating.md still has the sections README.md's table advertises" \
      "no heading matches: ${missing_sections}"
  fi
fi

# --- The image the reader is told to switch to ------------------------------
#
# Same trap as the installation runbook, one command later: build.yml publishes
# ${IMAGE_NAME}-${flavor}, so a `bootc switch` at an unsuffixed or unknown-flavor
# reference sends an already-installed machine at a package that was never
# pushed.
doc_switch_refs="$(grep -Eo 'bootc switch ghcr\.io/[^ `]+' "${UPDATING_DOC}" | sed 's/^bootc switch //' | sort -u)"
if [[ -z "${doc_switch_refs}" ]]; then
  fail "docs/updating.md still tells the reader how to switch an installed system" \
    "no 'bootc switch ghcr.io/...' command found"
elif [[ -z "${workflow_flavors}" ]]; then
  fail "the published flavors can be read from ${BUILD_WORKFLOW}" "the flavor matrix extraction is empty"
else
  unpublished_refs=""
  while IFS= read -r ref; do
    [[ -n "${ref}" ]] || continue
    image="${ref##*/}"
    flavor="${image%%:*}"
    flavor="${flavor#arch-bootc-}"
    tag="${image##*:}"
    grep -qw -- "${flavor}" <<<"${workflow_flavors}" || unpublished_refs+="${ref} (flavor '${flavor}' is not in the build matrix) "
    [[ "${tag}" == "${image}" ]] && unpublished_refs+="${ref} (no tag) "
  done <<<"${doc_switch_refs}"
  if [[ -z "${unpublished_refs}" ]]; then
    pass "every image docs/updating.md switches an installed system to is a flavor the build publishes"
  else
    fail "every image docs/updating.md switches an installed system to is a flavor the build publishes" \
      "${unpublished_refs}"
  fi
fi

assert_absent "docs/updating.md never switches to an unsuffixed published image" \
  "${UPDATING_DOC}" 'ghcr\.io/[^ /]+/arch-bootc:' \
  "the workflow publishes arch-bootc-<flavor>; an unsuffixed ghcr.io tag does not exist"

# The tag. build.yml repoints DEFAULT_TAG on every publish, and that is the tag
# an operator should be tracking; a doc that names a dated tag instead pins a
# machine to one build forever.
workflow_default_tag="$(sed -n 's/^[[:space:]]*DEFAULT_TAG:[[:space:]]*"\{0,1\}\([A-Za-z0-9._-]*\)"\{0,1\}[[:space:]]*$/\1/p' "${BUILD_WORKFLOW}" | head -1)"
doc_switch_tags="$(while IFS= read -r ref; do [[ -n "${ref}" ]] && printf '%s\n' "${ref##*:}"; done <<<"${doc_switch_refs}" | sort -u | tr '\n' ' ')"
doc_switch_tags="${doc_switch_tags% }"
if [[ -z "${workflow_default_tag}" ]]; then
  fail "the build workflow still defines DEFAULT_TAG" "no DEFAULT_TAG: line in ${BUILD_WORKFLOW}"
else
  assert_equal "docs/updating.md switches to the tag the build workflow repoints on every publish" \
    "${doc_switch_tags}" "${workflow_default_tag}"
fi

# --- The bootc pin the composefs section depends on -------------------------
#
# "Fix -- build `bootc vX.Y.Z` or newer" is the whole point of that section,
# and the sentence after it ("This image builds bootc well past that version")
# is a claim about ARG BOOTC_VERSION. Renovate bumps that ARG on its own
# schedule, so this is the one join here that can be broken by an automerged
# pull request: a pin moved back below the fix version silently turns the
# troubleshooting section into an instruction to do what the image already
# fails to do.
# The backticks are markdown, not command substitution.
# shellcheck disable=SC2016
doc_bootc_fix="$(grep -Eo 'build `bootc v[0-9]+\.[0-9]+\.[0-9]+` or newer' "${UPDATING_DOC}" |
  grep -Eo 'v[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
containerfile_bootc="$(sed -n 's/^ARG BOOTC_VERSION=\(v[0-9][0-9.]*\)[[:space:]]*$/\1/p' "${CONTAINERFILE}" | head -1)"
if [[ -z "${doc_bootc_fix}" || -z "${containerfile_bootc}" ]]; then
  fail "the composefs fix version can be read from the runbook and the Containerfile" \
    "doc: '${doc_bootc_fix}', Containerfile: '${containerfile_bootc}'"
else
  # sort -V puts the older version first; equal is fine, older is not.
  oldest="$(printf '%s\n%s\n' "${doc_bootc_fix#v}" "${containerfile_bootc#v}" | sort -V | head -1)"
  if [[ "${containerfile_bootc#v}" == "${doc_bootc_fix#v}" || "${oldest}" == "${doc_bootc_fix#v}" ]]; then
    pass "the Containerfile's BOOTC_VERSION is at or past the version docs/updating.md names as the composefs GC fix"
  else
    fail "the Containerfile's BOOTC_VERSION is at or past the version docs/updating.md names as the composefs GC fix" \
      "the runbook says ${doc_bootc_fix} or newer; the Containerfile pins ${containerfile_bootc}"
  fi
fi

# The same section's first sentence: "This image installs with the native
# composefs backend." Both halves of that are in this tree -- the installer
# flag, and the prepare-root.conf the image ships -- and the read-only /sysroot
# the recovery steps warn about is the second half of the same file.
#
# Continuation lines are joined first, and an invocation with no flags at all
# is dropped: `info "This runs bootc install to-disk inside the image itself"`
# is prose the quickstart prints, not an installer command.
install_invocation_flags() {
  local invocation flags
  sed -e 's/^[[:space:]]*#.*$//' -e ':a' -e '/\\$/N' -e 's/\\\n[[:space:]]*/ /' -e 'ta' |
    grep -o 'bootc install to-disk.*' |
    while IFS= read -r invocation; do
      flags="$(grep -Eo -- '--[a-z-]+' <<<"${invocation}" | sort -u | tr '\n' ' ')"
      [[ -n "${flags}" ]] || continue
      printf '%s\n' "${flags}"
    done
}
tree_install_flags="$( { install_invocation_flags <"${JUSTFILE}"; install_invocation_flags <"${QUICKSTART}"; } )"
composefs_installs="$(grep -c . <<<"${tree_install_flags}")"
[[ -n "${tree_install_flags}" ]] || composefs_installs=0
composefs_backend="$(grep -c -- '--composefs-backend' <<<"${tree_install_flags}")"
[[ -n "${tree_install_flags}" ]] || composefs_backend=0
if ((composefs_installs == 0)); then
  fail "the tree still installs with the composefs backend docs/updating.md describes" \
    "no 'bootc install to-disk' invocation in ${JUSTFILE} or ${QUICKSTART}"
else
  assert_equal "every bootc install in the tree uses the native composefs backend docs/updating.md assumes" \
    "${composefs_backend}" "${composefs_installs}"
fi
assert_present "the image ships a prepare-root.conf that enables composefs" \
  "${CONTAINERFILE}" '\[composefs\]\\nenabled = yes' \
  "docs/updating.md: 'This image installs with the native composefs backend'"
assert_present "that same prepare-root.conf mounts /sysroot read-only" \
  "${CONTAINERFILE}" '\[sysroot\]\\nreadonly = true' \
  "docs/updating.md: '/sysroot is mounted read-only; bootc remounts it rw during its own operations'"

# --- The rootless-podman section --------------------------------------------
#
# "crun is installed (it is in packages-base.txt)" is the sentence that tells a
# reader the missing-runtime message is a lie. Both directions: crun moved to a
# flavor package list would make the doc name the wrong file, and crun dropped
# entirely would make the whole section wrong.
crun_package_files="$(for f in packages-*.txt; do grep -qx 'crun' "${f}" && printf '%s ' "${f}"; done)"
crun_package_files="${crun_package_files% }"
if [[ -z "${crun_package_files}" ]]; then
  fail "crun is still installed in the base package set" \
    "docs/updating.md tells the reader crun is present; no packages-*.txt lists it"
else
  assert_equal "docs/updating.md names the package list that actually installs crun" \
    "${crun_package_files}" "packages-base.txt"
  if grep -qF -- "${crun_package_files}" "${UPDATING_DOC}"; then
    pass "docs/updating.md still points the reader at ${crun_package_files}"
  else
    fail "docs/updating.md still points the reader at ${crun_package_files}" \
      "the section no longer names the file that proves crun is installed"
  fi
fi

# "Neither this repository nor the pinned Arch base image creates the file --
# ... so a fresh install is unaffected." This repository's half of that is
# assertable, and it is worth asserting: system_files/etc/containers already
# exists, so adding a storage.conf beside policy.json is a one-file change that
# would redirect rootless podman at root's storage on every fresh install --
# the exact failure this section exists to explain, reintroduced by the image.
if [[ -e "system_files/etc/containers/storage.conf" ]]; then
  fail "the image ships no /etc/containers/storage.conf" \
    "docs/updating.md tells the reader a fresh install is unaffected; system_files/etc/containers/storage.conf exists"
else
  pass "the image ships no /etc/containers/storage.conf"
fi
assert_absent_in "nothing in the build writes /etc/containers/storage.conf" \
  '/etc/containers/storage\.conf' "${CONTAINERFILE}" "${JUSTFILE}" "${QUICKSTART}"

# The "safe to remove only if all three values match these exactly" block is a
# deletion gate: the doc's own reasoning is that those values are podman's
# built-in rootful defaults, so removing a file that pins them changes nothing.
# The evidence it offers for what those defaults are is the debug output it
# printed earlier in the same section. If the two drift apart, the doc tells a
# reader to delete a file on the strength of numbers it never showed them.
safe_to_remove="$(updating_fenced text | grep -E '^(driver|runroot|graphroot) = ')"
debug_graphroot="$(grep -Eo 'Using graph root [^ ]+' "${UPDATING_DOC}" | awk '{ print $4 }' | head -1)"
debug_runroot="$(grep -Eo 'Using run root [^ ]+' "${UPDATING_DOC}" | awk '{ print $4 }' | head -1)"
safe_graphroot="$(sed -n 's/^graphroot = "\(.*\)"$/\1/p' <<<"${safe_to_remove}" | head -1)"
safe_runroot="$(sed -n 's/^runroot = "\(.*\)"$/\1/p' <<<"${safe_to_remove}" | head -1)"
if [[ -z "${debug_graphroot}" || -z "${debug_runroot}" || -z "${safe_graphroot}" || -z "${safe_runroot}" ]]; then
  fail "docs/updating.md still shows both the observed storage paths and the safe-to-remove values" \
    "observed: '${debug_graphroot}' '${debug_runroot}', safe-to-remove: '${safe_graphroot}' '${safe_runroot}'"
else
  assert_equal "the graphroot docs/updating.md calls safe to remove is the one its own debug output showed" \
    "${safe_graphroot}" "${debug_graphroot}"
  assert_equal "the runroot docs/updating.md calls safe to remove is the one its own debug output showed" \
    "${safe_runroot}" "${debug_runroot}"
fi

# The per-user override is the branch for readers who must not touch /etc, and
# it is the one command in this document that writes a file. Its correctness is
# entirely in its quoting: the doc says the delimiter is unquoted "so $(id -u)
# and $HOME expand as you run it", and warns in the next paragraph not to
# hardcode 1000. A tidied-up `<<'EOF'` writes a storage.conf containing the
# literal characters `$(id -u)`, and a hardcoded uid writes one pointing into
# another user's runtime directory -- reproducing the permission-denied failure
# this whole section is about.
override_block="$(updating_fenced bash | awk '/^cat > .*containers\/storage\.conf/ { emit = 1 } emit { print } emit && /^EOF$/ { exit }')"
if [[ -z "${override_block}" ]]; then
  fail "docs/updating.md still offers the per-user storage.conf override" \
    "no 'cat > ~/.config/containers/storage.conf' heredoc found"
else
  if grep -qE "^cat > [^|;&]*<<[[:space:]]*EOF$" <<<"${override_block}"; then
    pass "the per-user override's heredoc delimiter is unquoted, so \$(id -u) and \$HOME expand"
  else
    fail "the per-user override's heredoc delimiter is unquoted, so \$(id -u) and \$HOME expand" \
      "a quoted delimiter writes the literal text instead: ${override_block%%$'\n'*}"
  fi
  # `$(id -u)` and `$HOME` as written, not a uid or a path someone filled in.
  # `$(id -u)` and `$HOME` are the literal text the doc must carry, not
  # something for this script to expand.
  # shellcheck disable=SC2016
  if grep -q 'runroot = "/run/user/\$(id -u)/containers"' <<<"${override_block}" &&
    grep -q 'graphroot = "\$HOME/' <<<"${override_block}"; then
    pass "the per-user override derives both paths from the running user, not a hardcoded uid"
  else
    fail "the per-user override derives both paths from the running user, not a hardcoded uid" \
      "docs/updating.md: 'Do not hardcode 1000'; the block reads: ${override_block//$'\n'/ | }"
  fi
fi

# --- ostree-pkg-diff --------------------------------------------------------
#
# The last section is three sentences, and each one is a promise about a script
# in this tree. The command name is the only copy of the installed path outside
# system_files/, and the two behavioral claims -- it self-elevates, and it is
# read-only -- are the reason an operator is willing to run it on a machine
# they care about.
#
# Every command the document tells the reader to run, taken from the ```bash
# blocks: the first word of each unindented line, `sudo` stripped, heredoc
# bodies skipped (the storage.conf the reader writes is content, not commands).
# Anything that is not part of a base Arch install has to be a file this
# repository ships into a PATH directory -- which is what makes a renamed or
# deleted helper a red run instead of a reader typing a command that does not
# exist.
base_system_commands="bootc cat find grep mkdir mv pacman podman reboot systemctl"
doc_run_commands="$(updating_fenced bash |
  awk '
    /<<[[:space:]]*'"'"'*EOF/ { in_heredoc = 1; next }
    in_heredoc { if ($0 == "EOF") { in_heredoc = 0 } ; next }
    /^[[:space:]]/ || /^#/ || /^$/ { next }
    { sub(/^sudo[[:space:]]+/, ""); print $1 }' | sort -u)"
if [[ -z "${doc_run_commands}" ]]; then
  fail "docs/updating.md still tells the reader commands to run" "no command found in any bash block"
else
  unshipped_commands=""
  shipped_commands=""
  while IFS= read -r cmd; do
    [[ -n "${cmd}" ]] || continue
    grep -qw -- "${cmd}" <<<"${base_system_commands}" && continue
    if [[ -x "system_files/usr/bin/${cmd}" ]]; then
      shipped_commands+="${cmd} "
    else
      unshipped_commands+="${cmd} "
    fi
  done <<<"${doc_run_commands}"
  if [[ -z "${unshipped_commands}" ]]; then
    pass "every command docs/updating.md tells the reader to run is a base-system tool or is shipped in system_files/usr/bin"
  else
    fail "every command docs/updating.md tells the reader to run is a base-system tool or is shipped in system_files/usr/bin" \
      "not shipped and not a base-system command: ${unshipped_commands}"
  fi
  # And the other direction, or deleting the section that runs it would leave
  # the check above satisfied by a document that runs nothing of ours.
  if [[ -n "${shipped_commands}" ]]; then
    pass "docs/updating.md still runs a command this repository ships: ${shipped_commands% }"
  else
    fail "docs/updating.md still runs a command this repository ships" \
      "no command in any bash block resolves to system_files/usr/bin; the day-2 tooling section runs nothing"
  fi
fi

assert_present "ostree-pkg-diff self-elevates instead of requiring the reader to type sudo" \
  "${PKG_DIFF}" '\$\{EUID\}" -ne 0' \
  "docs/updating.md: 'The command self-elevates with sudo when needed'"
# The literal text of the exec line, not an expansion of this script's own $0.
# shellcheck disable=SC2016
assert_present "the self-elevation re-executes this script, so the whole run is privileged" \
  "${PKG_DIFF}" 'exec sudo bash "\$0" "\$@"'

# "It mounts both deployments read-only and never modifies anything on disk."
# Both deployments: two mounts, and a count is what makes "both" checkable.
# Read-only: every one of them carries `ro`, which is the option that stops a
# diff of a rollback deployment from being able to damage it.
pkg_diff_mounts="$(grep -En '(^|[^[:alnum:]_-])mount[[:space:]]' "${PKG_DIFF}" | grep -v '^[0-9]*:[[:space:]]*#' |
  grep -v 'umount\|mountpoint')"
pkg_diff_mount_count="$(grep -c . <<<"${pkg_diff_mounts}")"
[[ -n "${pkg_diff_mounts}" ]] || pkg_diff_mount_count=0
if ((pkg_diff_mount_count < 2)); then
  fail "ostree-pkg-diff mounts both deployments" \
    "docs/updating.md says both; found ${pkg_diff_mount_count} mount command(s)"
else
  pass "ostree-pkg-diff mounts both deployments"
  writable_mounts="$(grep -Ev -- '-o [^ ]*(^|,)ro(,|$|[^a-z])|-o [^ ]*,ro |-o ro' <<<"${pkg_diff_mounts}" |
    grep -Ev -- "-o [a-z,]*\bro\b")"
  if [[ -z "${writable_mounts}" ]]; then
    pass "every deployment ostree-pkg-diff mounts is mounted read-only"
  else
    fail "every deployment ostree-pkg-diff mounts is mounted read-only" \
      "docs/updating.md: 'it mounts both deployments read-only': ${writable_mounts//$'\n'/ | }"
  fi
fi
assert_absent "ostree-pkg-diff never mounts or remounts anything writable" \
  "${PKG_DIFF}" '-o[[:space:]][a-z,]*rw' \
  "docs/updating.md: 'The tool is read-only ... never modifies anything on disk'"

# "between the running deployment and the previous deployment" -- the booted
# one and its rollback, not an arbitrary pair.
for accessor in status_booted_os status_booted_boot; do
  assert_present "ostree-pkg-diff reads the booted deployment's ${accessor#status_booted_} from ostree admin status" \
    "${PKG_DIFF}" "${accessor}\(\)"
done
assert_present "ostree-pkg-diff prefers the deployment ostree itself marks as the rollback" \
  "${PKG_DIFF}" '\\\(rollback\\\)' \
  "docs/updating.md: 'between the running deployment and the previous deployment'"

# On a composefs install "previous" is not the newest directory under
# state/deploy -- between `bootc upgrade` and the reboot that is the staged
# update (#448). The program asks `bootc status --format=json` for the
# rollback and reads it with jq. If jq is not in the image that lookup fails
# exactly the way "bootc could not be asked" does, and the program drops back
# to the modification-time guess with a warning: the #448 report again, on
# every machine, with nothing red. ostree-pkg-diff ships to every flavor
# through `COPY system_files/ /`, so the base list is the one that has to
# carry it.
pkg_diff_jq="$(grep -En '(^|[^[:alnum:]_-])jq[[:space:]]' "${PKG_DIFF}" | grep -v '^[0-9]*:[[:space:]]*#')"
if [[ -z "${pkg_diff_jq}" ]]; then
  pass "ostree-pkg-diff calls no jq, so packages-base.txt need not install it"
elif grep -qx 'jq' packages-base.txt; then
  pass "jq, which ostree-pkg-diff reads bootc's rollback with, is in packages-base.txt"
else
  fail "jq, which ostree-pkg-diff reads bootc's rollback with, is in packages-base.txt" \
    "${PKG_DIFF} calls jq (line ${pkg_diff_jq%%:*}) and no jq line is in packages-base.txt; without it every composefs run falls back to the newest directory"
fi

# The ESP prune reads `bootc status` with jq too (bootc_allows_prune), and it
# fails closed: with no jq it logs "bootc status cannot be run here" and exits
# 0 without pruning, on every run, with every unit green. tests/test-prune-esp.sh
# links the host's jq into its PATH, so it cannot notice the image losing it.
# The check above does not cover this on its own: it passes once
# ostree-pkg-diff stops calling jq, whatever the prune still needs.
PRUNE_ESP="system_files/usr/libexec/arch-bootc-prune-esp"
prune_esp_jq="$(grep -En '(^|[^[:alnum:]_-])jq[[:space:]]' "${PRUNE_ESP}" | grep -v '^[0-9]*:[[:space:]]*#')"
if [[ -z "${prune_esp_jq}" ]]; then
  pass "arch-bootc-prune-esp calls no jq, so packages-base.txt need not install it for it"
elif grep -qx 'jq' packages-base.txt; then
  pass "jq, which arch-bootc-prune-esp reads bootc's staged deployment with, is in packages-base.txt"
else
  fail "jq, which arch-bootc-prune-esp reads bootc's staged deployment with, is in packages-base.txt" \
    "${PRUNE_ESP} calls jq (line ${prune_esp_jq%%:*}) and no jq line is in packages-base.txt; without it the prune refuses every run and the ESP is never cleaned"
fi

# docs/updating.md's paragraph under "Comparing packages between deployments"
# makes two promises about that lookup, and each is a line of the program.
pkg_diff_section="$(awk '/^## Comparing packages between deployments/ { on = 1; next } on && /^## / { on = 0 } on' "${UPDATING_DOC}" |
  tr '\n' ' ' | tr -s '[:space:]' ' ')"
# shellcheck disable=SC2016
if [[ "${pkg_diff_section}" == *'"Previous" is the deployment `bootc status` lists as the rollback'* ]]; then
  pass "docs/updating.md says ostree-pkg-diff compares against the rollback bootc status lists"
else
  fail "docs/updating.md says ostree-pkg-diff compares against the rollback bootc status lists" \
    "the 'Comparing packages between deployments' section no longer says which deployment is 'previous'"
fi
# shellcheck disable=SC2016
assert_present "ostree-pkg-diff asks bootc status for JSON and reads the rollback slot from it" \
  "${PKG_DIFF}" 'bootc status --format=json' \
  "docs/updating.md: '\"Previous\" is the deployment \`bootc status\` lists as the rollback'"
assert_present "ostree-pkg-diff reads the composefs verity of bootc's rollback, not of the staged or booted slot" \
  "${PKG_DIFF}" '\.rollback\.composefs\.verity'
if [[ "${pkg_diff_section}" == *'falls back to the newest other deployment on disk and prints a warning'* ]]; then
  pass "docs/updating.md says the fallback to the newest deployment prints a warning"
else
  fail "docs/updating.md says the fallback to the newest deployment prints a warning" \
    "the 'Comparing packages between deployments' section no longer describes the fallback"
fi
# The warning goes to stderr: stdout is the +/-/! report a reader may pipe or
# save, and a guess announced there would read as a package line.
assert_present "ostree-pkg-diff's modification-time fallback warns on stderr that it guessed" \
  "${PKG_DIFF}" '"staged update if one is pending\." >&2' \
  "docs/updating.md: 'falls back to the newest other deployment on disk and prints a warning'"

# ---------------------------------------------------------------------------
group "Cross-document links (docs/updating.md hands the reader to the Renovate reference)"

# The composefs section's fix is "see BOOTC_VERSION in the Containerfile, kept
# current by [Renovate](renovate.md)" -- the version assertion above is only
# reassuring because something keeps that pin moving, and this link is the
# doc's own pointer at what that something is.
assert_doc_links_resolve "${UPDATING_DOC}" \
  "no relative links found; the pointer at the Renovate reference is gone"

# ---------------------------------------------------------------------------
group "Process metrics (docs/metrics.md is a set of runnable gh/jq commands, a hand-recomputed snapshot, and four copies of the build machine)"

# docs/metrics.md is not prose about intentions: it tells a reader to run nine
# `gh ... --jq` commands and says every figure in it was produced that way.
# Nothing read it. tests/check-coverage.sh traces shipped shell only, so a
# Markdown file moves no percentage, and no test named it.
#
# Three separate things can rot here, and each is asserted below:
#
#   - The commands themselves. A jq program that no longer parses, or that
#     reads a field the paired `--json` never requested, fails only in the
#     reader's terminal -- and a filter reading an unrequested field does not
#     even fail there, it silently computes over `null`.
#   - The snapshot table. It is recomputed by hand, so its totals, its
#     percentages and the prose that restates them are four copies of the same
#     numbers with nothing keeping them equal.
#   - The claims about the machine: the workflow it names, the branch it reads,
#     the daily schedule plus PACMAN_CACHE_BUST it credits for genuinely fresh
#     packages, the per-script floors it defers to, and its statement that
#     nothing in this repository writes these numbers on a schedule.

METRICS_DOC="docs/metrics.md"

# Headings with fenced blocks excluded: `# Review comments per merged PR` is a
# shell comment inside a ```bash block, not a Markdown heading.
metrics_headings="$(awk '/^```/ { in_block = !in_block; next } !in_block && /^#{1,6} /' "${METRICS_DOC}")"

if [[ ! -f "${METRICS_DOC}" ]]; then
  fail "the metrics reference exists" "${METRICS_DOC} is missing; README.md's documentation table links to it"
else

# README.md's table advertises "PR acceptance, time to merge, and CI health".
# Assert those are still sections, or every scoped extraction below starts
# passing by extracting nothing.
metrics_missing_sections=""
while IFS= read -r want; do
  grep -qi -- "${want}" <<<"${metrics_headings}" || metrics_missing_sections+="${want}; "
done <<'METRICS_SECTIONS'
^## PR acceptance
^## Time to merge
^## Review friction
^## CI health
^## Snapshot
^## What is deliberately not measured
METRICS_SECTIONS
if [[ -z "${metrics_missing_sections}" ]]; then
  pass "docs/metrics.md still has the sections README.md's table advertises"
else
  fail "docs/metrics.md still has the sections README.md's table advertises" \
    "missing: ${metrics_missing_sections}"
fi

assert_present "README.md's documentation table still links to the metrics reference" \
  "README.md" '\]\(docs/metrics\.md\)'

assert_doc_links_resolve "${METRICS_DOC}" \
  "no relative links found; the hand-off to quality.md is gone"

# -- The commands -----------------------------------------------------------
#
# Read with metrics_jq_records and metrics_program_fields, defined at the top
# of this file.

# A fixture shaped exactly like what `gh ... --json <fields>` returns: three
# records, with the values varied so group_by, select and sort all have
# something to do. An unrecognised field is a failure rather than a null,
# because a null silently satisfies every assertion that follows.
metrics_unknown_fields=""
metrics_fixture() {
  local fields="$1"
  local -a requested
  local i field value object out=""
  local -a states=("MERGED" "CLOSED" "OPEN")
  local -a logins=("app/renovate" "Danathar" "copilot-swe-agent")
  local -a conclusions=("success" "failure" "success")
  IFS=',' read -ra requested <<<"${fields}"
  for i in 0 1 2; do
    object=""
    for field in "${requested[@]}"; do
      case "${field}" in
        state) value="\"${states[i]}\"" ;;
        author) value="{\"login\":\"${logins[i]}\"}" ;;
        createdAt) value="\"2026-09-0$((i + 1))T10:00:00Z\"" ;;
        mergedAt) value="\"2026-09-0$((i + 1))T12:00:00Z\"" ;;
        updatedAt) value="\"2026-09-0$((i + 1))T11:30:00Z\"" ;;
        number | databaseId) value="$((100 + i))" ;;
        conclusion) value="\"${conclusions[i]}\"" ;;
        workflowName) value="\"Build container image\"" ;;
        *)
          metrics_unknown_fields+="${field} "
          value="null"
          ;;
      esac
      object+="\"${field}\":${value},"
    done
    out+="{${object%,}},"
  done
  printf '[%s]' "${out%,}"
}

# jq prints a string result with its quotes and with newlines escaped; the
# programs here are laid out across several lines for readability, so compare
# the values rather than the whitespace the document happens to use.
metrics_norm() {
  tr '\n' ' ' | sed 's/\\n/ /g; s/"//g' | tr -s ' ' | sed 's/^ //; s/ $//'
}

# A `gh api` call has no --json: the endpoint decides the shape. The only one
# these documents call is a pull request's review comments, so a program with
# no requested fields runs against that shape. It must run, print something,
# and read only keys the fixture has -- a key it lacks would read as null and
# pass. Prints what is wrong, or nothing.
metrics_api_comments='[
  {"user":{"login":"chatgpt-codex-connector[bot]"},"in_reply_to_id":null},
  {"user":{"login":"Danathar"},"in_reply_to_id":101}
]'
metrics_api_problems() {
  local program="$1" out field
  if ! out="$(jq "${program}" <<<"${metrics_api_comments}" 2>&1)"; then
    printf '[gh api] %s | ' "${out//$'\n'/ }"
    return
  fi
  [[ -n "${out}" ]] || printf '[gh api] produced no output | '
  while IFS= read -r field; do
    [[ -n "${field}" ]] || continue
    [[ "${field}" == user || "${field}" == in_reply_to_id ]] ||
      printf '[gh api] %s (no review-comment fixture shape) | ' "${field}"
  done < <(printf '%s' "${program}" | metrics_program_fields)
}

metrics_prs='[
  {"state":"MERGED","author":{"login":"app/renovate"}},
  {"state":"MERGED","author":{"login":"app/renovate"}},
  {"state":"CLOSED","author":{"login":"app/renovate"}},
  {"state":"MERGED","author":{"login":"Danathar"}},
  {"state":"OPEN","author":{"login":"Danathar"}},
  {"state":"CLOSED","author":{"login":"copilot-swe-agent"}}
]'
metrics_merged='[
  {"createdAt":"2026-09-01T10:00:00Z","mergedAt":"2026-09-01T20:00:00Z","author":{"login":"app/renovate"}},
  {"createdAt":"2026-09-02T10:00:00Z","mergedAt":"2026-09-02T11:00:00Z","author":{"login":"Danathar"}},
  {"createdAt":"2026-09-03T10:00:00Z","mergedAt":"2026-09-03T12:00:00Z","author":{"login":"Danathar"}}
]'
metrics_runs='[
  {"conclusion":"success","workflowName":"Build container image"},
  {"conclusion":"failure","workflowName":"Build container image"},
  {"conclusion":"success","workflowName":"Nightly compliance"}
]'
metrics_durations='[
  {"databaseId":1,"createdAt":"2026-09-01T10:00:00Z","updatedAt":"2026-09-01T11:30:00Z"}
]'

metrics_programs=0
metrics_value_checks=0
metrics_broken=""
metrics_unrequested=""
while IFS= read -r -d $'\004' metrics_record; do
  metrics_fields="${metrics_record%%$'\003'*}"
  metrics_program="${metrics_record#*$'\003'}"
  [[ -n "${metrics_program}" ]] || continue
  metrics_programs=$((metrics_programs + 1))

  # The program runs, against exactly the fields its own command requested.
  if [[ -n "${metrics_fields}" ]]; then
    # Once in this shell first, so an unknown field is recorded: the call in
    # the pipeline below runs in a subshell, and what it appends is lost.
    metrics_fixture "${metrics_fields}" >/dev/null
    metrics_out="$(metrics_fixture "${metrics_fields}" | jq "${metrics_program}" 2>&1)" ||
      metrics_broken+="[${metrics_fields}] ${metrics_out//$'\n'/ } | "
    [[ -n "${metrics_out}" ]] ||
      metrics_broken+="[${metrics_fields}] produced no output | "

    # Every field the filter reads was asked for. gh returns only the
    # requested keys, so a filter that reads one more computes over null and
    # reports a wrong number instead of an error.
    while IFS= read -r metrics_read_field; do
      [[ -n "${metrics_read_field}" ]] || continue
      grep -qx -- "${metrics_read_field}" <<<"${metrics_fields//,/$'\n'}" ||
        metrics_unrequested+="${metrics_read_field} (not in --json ${metrics_fields}) "
    done < <(printf '%s' "${metrics_program}" | metrics_program_fields)
  else
    metrics_broken+="$(metrics_api_problems "${metrics_program}")"
  fi

  # The headline figures, computed by the document's own filters.
  metrics_sorted_fields="$(tr ',' '\n' <<<"${metrics_fields}" | sort | paste -sd, -)"
  case "${metrics_sorted_fields}" in
    state)
      metrics_value_checks=$((metrics_value_checks + 1))
      assert_equal "docs/metrics.md's PR-state breakdown counts each state" \
        "$(jq "${metrics_program}" <<<"${metrics_prs}" | metrics_norm)" \
        "CLOSED: 2 MERGED: 3 OPEN: 1"
      ;;
    author,state)
      metrics_value_checks=$((metrics_value_checks + 1))
      if [[ "${metrics_program}" == *'startswith("app/")'* ]]; then
        assert_equal "docs/metrics.md's non-bot acceptance filter excludes app/ logins and nothing else" \
          "$(jq -c "${metrics_program}" <<<"${metrics_prs}")" \
          '{"total":3,"merged":1,"closed":1,"open":1}'
      else
        assert_equal "docs/metrics.md's per-author split totals each author's states" \
          "$(jq "${metrics_program}" <<<"${metrics_prs}" | metrics_norm)" \
          "Danathar: total 2, merged 1, closed 0 app/renovate: total 3, merged 2, closed 1 copilot-swe-agent: total 1, merged 0, closed 1"
      fi
      ;;
    createdAt,mergedAt)
      metrics_value_checks=$((metrics_value_checks + 1))
      assert_equal "docs/metrics.md's time-to-merge reports the median and p90 in hours, not the mean" \
        "$(jq -c "${metrics_program}" <<<"${metrics_merged}")" \
        '{"count":3,"median":2,"p90":10}'
      ;;
    author,createdAt,mergedAt)
      metrics_value_checks=$((metrics_value_checks + 1))
      assert_equal "docs/metrics.md's review-latency median drops the bot PRs first" \
        "$(jq -c "${metrics_program}" <<<"${metrics_merged}")" \
        '{"count":2,"median":2}'
      ;;
    conclusion,workflowName)
      metrics_value_checks=$((metrics_value_checks + 1))
      assert_equal "docs/metrics.md's CI health counts successes per workflow" \
        "$(jq "${metrics_program}" <<<"${metrics_runs}" | metrics_norm)" \
        "Build container image: 1/2 green Nightly compliance: 1/1 green"
      ;;
    createdAt,databaseId,updatedAt)
      metrics_value_checks=$((metrics_value_checks + 1))
      assert_equal "docs/metrics.md's run-duration filter reports whole minutes" \
        "$(jq "${metrics_program}" <<<"${metrics_durations}" | metrics_norm)" \
        "90"
      ;;
  esac
done < <(metrics_jq_records)

assert_equal "every gh command in docs/metrics.md still carries a jq program" \
  "${metrics_programs}" "9"
assert_equal "every figure docs/metrics.md quotes is still computed by one of its own filters" \
  "${metrics_value_checks}" "7"

if [[ -z "${metrics_broken}" ]]; then
  pass "every jq program in docs/metrics.md runs against the fields its command requests"
else
  fail "every jq program in docs/metrics.md runs against the fields its command requests" \
    "${metrics_broken}"
fi

if [[ -z "${metrics_unknown_fields}" ]]; then
  pass "every --json field docs/metrics.md requests has a fixture shape here"
else
  fail "every --json field docs/metrics.md requests has a fixture shape here" \
    "unknown field(s): ${metrics_unknown_fields}-- add them to metrics_fixture or the filters run against null"
fi

if [[ -z "${metrics_unrequested}" ]]; then
  pass "no jq program in docs/metrics.md reads a field its --json never requested"
else
  fail "no jq program in docs/metrics.md reads a field its --json never requested" \
    "${metrics_unrequested}"
fi

# -- The claims about the machine -------------------------------------------

# "gh run list --workflow <name>" matches on the workflow's `name:`, not its
# filename, so renaming the workflow turns this command into an empty table
# rather than an error.
metrics_workflow_names="$(grep -oE -- '--workflow "[^"]+"' "${METRICS_DOC}" | sed 's/^--workflow "//; s/"$//' | sort -u)"
if [[ -z "${metrics_workflow_names}" ]]; then
  fail "docs/metrics.md still names a workflow to measure" \
    "no --workflow argument found; the CI duration command is gone"
else
  metrics_missing_workflows=""
  while IFS= read -r want; do
    grep -qxF -- "name: ${want}" .github/workflows/*.y*ml || metrics_missing_workflows+="${want}; "
  done <<<"${metrics_workflow_names}"
  if [[ -z "${metrics_missing_workflows}" ]]; then
    pass "every workflow docs/metrics.md measures by name exists under .github/workflows/"
  else
    fail "every workflow docs/metrics.md measures by name exists under .github/workflows/" \
      "no workflow declares: ${metrics_missing_workflows}"
  fi
fi

# "--branch main" is only the right question while main is what the workflows
# build.
metrics_branches="$(grep -oE -- '--branch [A-Za-z0-9._/-]+' "${METRICS_DOC}" | awk '{print $2}' | sort -u)"
if [[ -z "${metrics_branches}" ]]; then
  fail "docs/metrics.md still reads CI health from a branch" "no --branch argument found"
else
  metrics_missing_branches=""
  while IFS= read -r want; do
    awk -v want="${want}" '
      /^  push:/ { in_push = 1; next }
      in_push && /^  [a-z_]+:/ { in_push = 0 }
      in_push && $0 ~ ("^      - " want "$") { found = 1 }
      END { exit(found ? 0 : 1) }
    ' "${BUILD_WORKFLOW}" || metrics_missing_branches+="${want}; "
  done <<<"${metrics_branches}"
  if [[ -z "${metrics_missing_branches}" ]]; then
    pass "the branch docs/metrics.md measures is one the build workflow runs on push"
  else
    fail "the branch docs/metrics.md measures is one the build workflow runs on push" \
      "${BUILD_WORKFLOW} does not build: ${metrics_missing_branches}"
  fi
fi

# "the daily schedule plus PACMAN_CACHE_BUST mean every build genuinely pulls
# today's packages" -- both halves, or the sentence is wrong in a way that
# makes a rising failure rate look like a bad commit.
metrics_cron="$(grep -oE -- '- cron: "[^"]+"' "${BUILD_WORKFLOW}" | sed 's/^- cron: "//; s/"$//')"
if [[ -z "${metrics_cron}" ]]; then
  fail "the build workflow still runs on a schedule" \
    "docs/metrics.md: 'the daily schedule ... mean every build genuinely pulls today's packages'"
elif [[ "$(awk '{print $3, $4, $5}' <<<"${metrics_cron}")" == "* * *" ]]; then
  pass "the build workflow's schedule fires daily, as docs/metrics.md's CI-health reading assumes"
else
  fail "the build workflow's schedule fires daily, as docs/metrics.md's CI-health reading assumes" \
    "cron '${metrics_cron}' restricts the day of month, month or weekday"
fi

assert_present "the build workflow still passes PACMAN_CACHE_BUST, which docs/metrics.md credits for fresh packages" \
  "${BUILD_WORKFLOW}" 'PACMAN_CACHE_BUST=' \
  "docs/metrics.md reads a rising failure rate as Arch moving, which only holds while the cache is busted per build"

assert_present "the Containerfile still declares the PACMAN_CACHE_BUST argument the build passes" \
  "${CONTAINERFILE}" '^ARG PACMAN_CACHE_BUST'

# "The coverage floors in .coverage-thresholds.json already gate this per
# script" -- the document's stated reason for not measuring test count. Every
# key must still name a script that exists, or the floor gates nothing.
metrics_thresholds=".coverage-thresholds.json"
if [[ ! -f "${metrics_thresholds}" ]]; then
  fail "the per-script coverage floors docs/metrics.md defers to exist" \
    "${metrics_thresholds} is missing"
else
  metrics_missing_scripts=""
  while IFS= read -r script; do
    [[ -n "${script}" ]] || continue
    [[ -f "${script}" ]] || metrics_missing_scripts+="${script}; "
  done < <(jq -r 'keys[]' "${metrics_thresholds}")
  if [[ -z "${metrics_missing_scripts}" ]]; then
    pass "every script docs/metrics.md's coverage floors gate still exists"
  else
    fail "every script docs/metrics.md's coverage floors gate still exists" \
      "${metrics_missing_scripts}"
  fi
  assert_present "the coverage floors are read by the checker CI runs, not just recorded" \
    "tests/check-coverage.sh" 'coverage-thresholds\.json'
fi

# "There is no metrics service and no scheduled job writing numbers anywhere."
# The scheduled jobs in this repository are nightly-compliance.yml and the
# build itself; neither may acquire a step that regenerates this file.
metrics_writers="$(grep -rl -- 'metrics\.md' .github scripts system_files Justfile 2>/dev/null)"
if [[ -z "${metrics_writers}" ]]; then
  pass "nothing in the build machine reads or rewrites docs/metrics.md, as the document states"
else
  fail "nothing in the build machine reads or rewrites docs/metrics.md, as the document states" \
    "docs/metrics.md: 'no scheduled job writing numbers anywhere', but: ${metrics_writers//$'\n'/ | }"
fi

# "Bot PRs automerge on a green build" -- the reason the document tells a
# reader to filter them out before calling the median a review latency.
assert_present "Renovate still automerges, which is why docs/metrics.md reads bot time-to-merge as CI duration" \
  "renovate.json" '"automerge": true'

# -- The snapshot -----------------------------------------------------------
#
# Recomputed by hand, in four places that must agree: the table's counts, the
# acceptance rates derived from them, the by-author line, and the prose below
# the table that restates two of the figures in different units.
metrics_row() {
  grep -E "^\| $1 \|" "${2:-${METRICS_DOC}}" | head -1 | awk -F'|' '{print $3}' | sed 's/^ *//; s/ *$//'
}

metrics_opened="$(metrics_row 'PRs opened, all time')"
metrics_merged_count="$(metrics_row 'Merged')"
metrics_closed_count="$(metrics_row 'Closed unmerged')"
metrics_open_count="$(metrics_row 'Open')"

if [[ "${metrics_opened}" =~ ^[0-9]+$ && "${metrics_merged_count}" =~ ^[0-9]+$ &&
  "${metrics_closed_count}" =~ ^[0-9]+$ && "${metrics_open_count}" =~ ^[0-9]+$ ]]; then
  assert_equal "docs/metrics.md's snapshot accounts for every PR it says was opened" \
    "$((metrics_merged_count + metrics_closed_count + metrics_open_count))" \
    "${metrics_opened}"

  # The all-time commands are capped at --limit 200. A snapshot taken past the
  # cap is silently a count of the most recent 200 PRs, not of all of them.
  metrics_limit="$(grep -oE -- '--state all --limit [0-9]+' "${METRICS_DOC}" | awk '{print $NF}' | sort -n | head -1)"
  if [[ -z "${metrics_limit}" ]]; then
    fail "docs/metrics.md's all-time commands still carry a --limit" "no '--state all --limit N' found"
  elif ((metrics_limit >= metrics_opened)); then
    pass "docs/metrics.md's --limit still covers every PR its snapshot counts"
  else
    fail "docs/metrics.md's --limit still covers every PR its snapshot counts" \
      "--limit ${metrics_limit} truncates a repository with ${metrics_opened} PRs; the snapshot would undercount"
  fi
else
  fail "docs/metrics.md's snapshot table still reports whole PR counts" \
    "opened='${metrics_opened}' merged='${metrics_merged_count}' closed='${metrics_closed_count}' open='${metrics_open_count}'"
fi

# "106 / 110 resolved (96%)" -- numerator, denominator and percentage, each
# derivable from the counts above.
metrics_rate_all="$(metrics_row 'Acceptance rate, all authors')"
if [[ "${metrics_rate_all}" =~ ^([0-9]+)\ /\ ([0-9]+)\ resolved\ \(([0-9]+)%\)$ ]]; then
  assert_equal "docs/metrics.md's all-author acceptance numerator is its own merged count" \
    "${BASH_REMATCH[1]}" "${metrics_merged_count}"
  assert_equal "docs/metrics.md's all-author acceptance denominator counts resolved PRs only" \
    "${BASH_REMATCH[2]}" "$((metrics_merged_count + metrics_closed_count))"
  assert_equal "docs/metrics.md's all-author acceptance percentage matches its own fraction" \
    "${BASH_REMATCH[3]}" \
    "$((BASH_REMATCH[1] * 100 / BASH_REMATCH[2]))"
else
  fail "docs/metrics.md records the all-author acceptance rate as 'N / M resolved (P%)'" \
    "found '${metrics_rate_all}'"
fi

metrics_rate_nonbot="$(metrics_row 'Acceptance rate, excluding bots')"
if [[ "${metrics_rate_nonbot}" =~ ^([0-9]+)\ /\ ([0-9]+)\ resolved\ \(([0-9]+)%\)$ ]]; then
  assert_equal "docs/metrics.md's non-bot acceptance percentage matches its own fraction" \
    "${BASH_REMATCH[3]}" \
    "$((BASH_REMATCH[1] * 100 / BASH_REMATCH[2]))"
  # The prose under the table restates this one in words.
  assert_present "the caveat under the table restates the non-bot acceptance rate the table reports" \
    "${METRICS_DOC}" "a ${BASH_REMATCH[3]}% non-bot acceptance rate" \
    "the table and the paragraph explaining it disagree"
else
  fail "docs/metrics.md records the non-bot acceptance rate as 'N / M resolved (P%)'" \
    "found '${metrics_rate_nonbot}'"
fi

# "By author: Renovate 81 (76 merged, 3 closed), ..." -- the same population,
# split. Its parts must add back up to the table.
metrics_author_totals=0
metrics_author_merged=0
metrics_author_closed=0
metrics_author_entries=0
while read -r total merged closed; do
  metrics_author_entries=$((metrics_author_entries + 1))
  metrics_author_totals=$((metrics_author_totals + total))
  metrics_author_merged=$((metrics_author_merged + merged))
  metrics_author_closed=$((metrics_author_closed + closed))
done < <(grep -oE '[0-9]+ \([0-9]+ merged(, [0-9]+ closed)?\)' "${METRICS_DOC}" |
  sed -E 's/^([0-9]+) \(([0-9]+) merged(, ([0-9]+) closed)?\)$/\1 \2 \4/' |
  awk '{print $1, $2, ($3 == "" ? 0 : $3)}')

if ((metrics_author_entries == 0)); then
  fail "docs/metrics.md still splits its snapshot by author" \
    "no 'N (M merged, C closed)' entries found; the by-author line is gone"
else
  assert_equal "docs/metrics.md's by-author totals add up to the PRs it says were opened" \
    "${metrics_author_totals}" "${metrics_opened}"
  assert_equal "docs/metrics.md's by-author merged counts add up to its merged row" \
    "${metrics_author_merged}" "${metrics_merged_count}"
  assert_equal "docs/metrics.md's by-author closed counts add up to its closed row" \
    "${metrics_author_closed}" "${metrics_closed_count}"
fi

# "Median time to merge, excluding bots | ~0.4 h" against "The non-bot median
# of about 24 minutes" three paragraphs later: same number, two units.
metrics_median_hours="$(metrics_row 'Median time to merge, excluding bots' | tr -d '~h ')"
metrics_median_minutes="$(grep -oE 'median of about [0-9]+ minutes' "${METRICS_DOC}" | awk '{print $4}')"
if [[ "${metrics_median_hours}" =~ ^[0-9.]+$ && "${metrics_median_minutes}" =~ ^[0-9]+$ ]]; then
  assert_equal "docs/metrics.md's non-bot median reads the same in hours and in minutes" \
    "${metrics_median_minutes}" \
    "$(awk -v h="${metrics_median_hours}" 'BEGIN { printf "%d", h * 60 + 0.5 }')"
else
  fail "docs/metrics.md states the non-bot median in both hours and minutes" \
    "table='${metrics_median_hours}' prose='${metrics_median_minutes}'"
fi

# The snapshot is explicitly a dated hand recomputation. A date that does not
# parse is a snapshot nobody can place, and one in the future is a typo.
metrics_asof="$(grep -oE '^\*\*As of [0-9]{4}-[0-9]{2}-[0-9]{2}:\*\*$' "${METRICS_DOC}" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}')"
if [[ -z "${metrics_asof}" ]]; then
  fail "docs/metrics.md dates its snapshot" \
    "no '**As of YYYY-MM-DD:**' line; the table reads as current when it is not"
elif [[ "${metrics_asof}" > "$(date -u +%F)" ]]; then
  fail "docs/metrics.md's snapshot date is not in the future" "as of ${metrics_asof}"
else
  pass "docs/metrics.md dates its snapshot, and the date has passed"
fi

# -- The dated snapshots ----------------------------------------------------
#
# docs/metrics/ holds readings of the numbers above, one file per date, each
# carrying the commands that produced it. They are left as they were read, so
# the figures are not re-derived here. What can rot is everything around them:
#
#   - The commands, held to the same two checks as the ones above: each jq
#     program runs against exactly the fields its command requests, and reads
#     nothing else.
#   - The pinning. A snapshot's commands are meant to reproduce it. A
#     `gh pr list` that does not select the snapshot's own "pull requests up
#     to #N", a `gh run list` without `--created '<DATE'`, or a command that
#     leans on the clone's remotes instead of naming the repository gives a
#     different answer each time it is run -- and in a fork, a different
#     repository's answer.
#   - The table's own arithmetic, held to the same totals as the snapshot
#     table above.
#   - The file name, the title, and docs/metrics.md's link to the newest one.
METRICS_SNAPSHOT_DIR="docs/metrics"
METRICS_REPO="Danathar/arch-bootc"
shopt -s nullglob
metrics_snapshots=("${METRICS_SNAPSHOT_DIR}"/*)
shopt -u nullglob
metrics_latest=""
if ((${#metrics_snapshots[@]} == 0)); then
  fail "docs/metrics/ holds at least one dated snapshot" \
    "${METRICS_SNAPSHOT_DIR} is empty or missing"
fi
for snapshot in "${metrics_snapshots[@]}"; do
  if [[ ! "${snapshot##*/}" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})\.md$ ]]; then
    fail "every file in docs/metrics/ is a dated snapshot named YYYY-MM-DD.md" "${snapshot}"
    continue
  fi
  snapshot_date="${BASH_REMATCH[1]}"
  [[ "${snapshot_date}" > "${metrics_latest}" ]] && metrics_latest="${snapshot_date}"

  assert_equal "${snapshot}'s title carries the date in its file name" \
    "$(head -n 1 "${snapshot}")" "# Metrics snapshot — ${snapshot_date}"
  if [[ "${snapshot_date}" > "$(date -u +%F)" ]]; then
    fail "${snapshot}'s date is not in the future" "dated ${snapshot_date}"
  else
    pass "${snapshot}'s date has passed"
  fi
  assert_doc_links_resolve "${snapshot}" \
    "no relative links found; the hand-off back to docs/metrics.md is gone"

  # The commands run, against the fields they request.
  snapshot_programs=0
  snapshot_broken=""
  snapshot_unrequested=""
  metrics_unknown_fields=""
  while IFS= read -r -d $'\004' metrics_record; do
    metrics_fields="${metrics_record%%$'\003'*}"
    metrics_program="${metrics_record#*$'\003'}"
    [[ -n "${metrics_program}" ]] || continue
    snapshot_programs=$((snapshot_programs + 1))
    if [[ -z "${metrics_fields}" ]]; then
      snapshot_broken+="$(metrics_api_problems "${metrics_program}")"
      continue
    fi
    metrics_fixture "${metrics_fields}" >/dev/null
    metrics_out="$(metrics_fixture "${metrics_fields}" | jq "${metrics_program}" 2>&1)" ||
      snapshot_broken+="[${metrics_fields}] ${metrics_out//$'\n'/ } | "
    [[ -n "${metrics_out}" ]] || snapshot_broken+="[${metrics_fields}] produced no output | "
    while IFS= read -r metrics_read_field; do
      [[ -n "${metrics_read_field}" ]] || continue
      grep -qx -- "${metrics_read_field}" <<<"${metrics_fields//,/$'\n'}" ||
        snapshot_unrequested+="${metrics_read_field} (not in --json ${metrics_fields}) "
    done < <(printf '%s' "${metrics_program}" | metrics_program_fields)
  done < <(metrics_jq_records "${snapshot}")
  if ((snapshot_programs == 0)); then
    fail "${snapshot} still carries the commands that produced it" "no gh ... --jq command found"
  elif [[ -z "${snapshot_broken}${snapshot_unrequested}${metrics_unknown_fields}" ]]; then
    pass "every jq program in ${snapshot} runs against the fields its command requests, and reads no other"
  else
    fail "every jq program in ${snapshot} runs against the fields its command requests, and reads no other" \
      "${snapshot_broken}${snapshot_unrequested}${metrics_unknown_fields:+unknown field(s): ${metrics_unknown_fields}}"
  fi

  # The commands are pinned, and name the repository.
  snapshot_pr_limit="$(grep -oE 'pull requests up to #[0-9]+' "${snapshot}" | head -n 1 | grep -oE '[0-9]+$')"
  snapshot_unpinned=""
  snapshot_commands=0
  while IFS= read -r -d $'\004' snapshot_command; do
    snapshot_commands=$((snapshot_commands + 1))
    snapshot_command="${snapshot_command//$'\n'/ }"
    case "${snapshot_command}" in
      "gh api "*)
        [[ "${snapshot_command}" == *"repos/${METRICS_REPO}/"* ]] ||
          snapshot_unpinned+="does not name repos/${METRICS_REPO}/: ${snapshot_command:0:60} | "
        continue
        ;;
    esac
    [[ "${snapshot_command}" == *"--repo ${METRICS_REPO} "* ]] ||
      snapshot_unpinned+="no --repo ${METRICS_REPO}: ${snapshot_command:0:60} | "
    case "${snapshot_command}" in
      "gh pr list "*)
        [[ -n "${snapshot_pr_limit}" && "${snapshot_command}" == *"select(.number <= ${snapshot_pr_limit})"* ]] ||
          snapshot_unpinned+="not limited to PRs up to #${snapshot_pr_limit:-?}: ${snapshot_command:0:60} | "
        ;;
      "gh run list "*)
        [[ "${snapshot_command}" == *"--created '<${snapshot_date}'"* ]] ||
          snapshot_unpinned+="no --created '<${snapshot_date}': ${snapshot_command:0:60} | "
        ;;
    esac
  done < <(metrics_gh_commands "${snapshot}")
  if ((snapshot_commands == 0)); then
    fail "every command in ${snapshot} is pinned to its range and names ${METRICS_REPO}" "no gh command found"
  elif [[ -z "${snapshot_unpinned}" ]]; then
    pass "every command in ${snapshot} is pinned to its range and names ${METRICS_REPO}"
  else
    fail "every command in ${snapshot} is pinned to its range and names ${METRICS_REPO}" "${snapshot_unpinned}"
  fi

  # The table's arithmetic, when the snapshot has the acceptance table.
  snapshot_opened="$(metrics_row 'PRs opened' "${snapshot}")"
  snapshot_merged="$(metrics_row 'Merged' "${snapshot}")"
  snapshot_closed="$(metrics_row 'Closed unmerged' "${snapshot}")"
  snapshot_open="$(metrics_row 'Open' "${snapshot}")"
  if [[ "${snapshot_opened}${snapshot_merged}${snapshot_closed}${snapshot_open}" == "" ]]; then
    continue
  fi
  if [[ ! "${snapshot_opened}" =~ ^[0-9]+$ || ! "${snapshot_merged}" =~ ^[0-9]+$ ||
    ! "${snapshot_closed}" =~ ^[0-9]+$ || ! "${snapshot_open}" =~ ^[0-9]+$ ]]; then
    fail "${snapshot}'s acceptance table reports whole PR counts" \
      "opened='${snapshot_opened}' merged='${snapshot_merged}' closed='${snapshot_closed}' open='${snapshot_open}'"
    continue
  fi
  assert_equal "${snapshot} accounts for every PR it says was opened" \
    "$((snapshot_merged + snapshot_closed + snapshot_open))" "${snapshot_opened}"
  snapshot_rate="$(metrics_row 'Acceptance rate, all authors' "${snapshot}")"
  if [[ "${snapshot_rate}" =~ ^([0-9]+)\ /\ ([0-9]+)\ resolved\ \(([0-9]+)%\)$ ]]; then
    assert_equal "${snapshot}'s all-author acceptance rate is merged over merged plus closed" \
      "${BASH_REMATCH[1]} / ${BASH_REMATCH[2]} (${BASH_REMATCH[3]}%)" \
      "${snapshot_merged} / $((snapshot_merged + snapshot_closed)) ($((snapshot_merged * 100 / (snapshot_merged + snapshot_closed)))%)"
  else
    fail "${snapshot} records the all-author acceptance rate as 'N / M resolved (P%)'" "found '${snapshot_rate}'"
  fi
  snapshot_by_author="$(grep -oE '[0-9]+ \([0-9]+ merged(, [0-9]+ closed)?\)' "${snapshot}" |
    sed -E 's/^([0-9]+) \(([0-9]+) merged(, ([0-9]+) closed)?\)$/\1 \2 \4/' |
    awk '{t += $1; m += $2; c += $3; n++} END {print n + 0, t + 0, m + 0, c + 0}')"
  if [[ "${snapshot_by_author%% *}" == "0" ]]; then
    fail "${snapshot} splits its PRs by author" "no 'N (M merged, C closed)' entries found"
  else
    assert_equal "${snapshot}'s by-author counts add up to its opened, merged and closed rows" \
      "${snapshot_by_author#* }" "${snapshot_opened} ${snapshot_merged} ${snapshot_closed}"
  fi
done

if [[ -n "${metrics_latest}" ]]; then
  assert_present "docs/metrics.md links to the newest snapshot, ${metrics_latest}" \
    "${METRICS_DOC}" "\]\(metrics/${metrics_latest}\.md\)" \
    "docs/metrics.md's pointer into docs/metrics/ names an older reading, or is gone"
fi

fi

# ---------------------------------------------------------------------------
group "Strategy page (docs/strategy.md measures the criteria README.md's Project status lists, with commands that must still count everything)"

# docs/strategy.md says how far the project is from leaving beta by giving, for
# each unticked box in README.md's Project status section, the command that
# measures it. It holds no running numbers, so it cannot go stale the way a
# snapshot does. It can go wrong in four quieter ways, and nothing read it:
#
#   - A box is added, removed or reordered in the README and the page keeps
#     answering for the old list.
#   - A `gh ... list` is left on gh's default limit of 30, or loses `--repo`, and
#     reports a smaller repository than this one. docs/metrics.md records
#     exactly this happening.
#   - A label the commands filter on is renamed, and they return nothing, which
#     the page tells the reader to read as "none waiting".
#   - A link or anchor stops resolving.
#
# The page also says there is no report job. That is a claim about the tree, so
# it is joined to .github/workflows/ the way docs/metrics.md's identical claim
# is above.

STRATEGY_DOC="docs/strategy.md"
STRATEGY_REPO="Danathar/arch-bootc"

if [[ ! -f "${STRATEGY_DOC}" ]]; then
  fail "the strategy page exists" "${STRATEGY_DOC} is missing; README.md's documentation table links to it"
else
  # -- The criteria ----------------------------------------------------------
  # The first four words of each box, in order, against the bold words that open
  # each entry under "Measuring each criterion". The count is part of the
  # comparison, so an added or deleted box fails here.
  strategy_boxes="$(awk '
    /^## Project status$/ { on = 1; next }
    on && /^## / { exit }
    on && /^- \[[ xX]\] / { sub(/^- \[[ xX]\] /, ""); print $1, $2, $3, $4 }
  ' README.md)"
  strategy_entries="$(awk '
    /^## Measuring each criterion$/ { on = 1; next }
    on && /^## / { exit }
    on && /^\*\*[^*]+\*\*/ { print }
  ' "${STRATEGY_DOC}" | sed -E 's/^\*\*([^*]+)\*\*.*/\1/')"
  if [[ -z "${strategy_boxes}" || -z "${strategy_entries}" ]]; then
    fail "${STRATEGY_DOC} has one entry for each criterion in README.md's Project status" \
      "read ${#strategy_boxes} chars of boxes and ${#strategy_entries} chars of entries; one side is empty, so the comparison would pass by reading nothing"
  else
    assert_equal "${STRATEGY_DOC} has one entry for each criterion in README.md's Project status, in the same order" \
      "${strategy_entries//$'\n'/ | }" "${strategy_boxes//$'\n'/ | }"
  fi

  # -- The commands ----------------------------------------------------------
  strategy_cmds="$(awk '
    /^```/ { if (in_block) { in_block = 0 } else { in_block = (substr($0, 4) == "bash") } ; next }
    in_block' "${STRATEGY_DOC}")"
  strategy_gh=0
  strategy_git=0
  strategy_cmd_failures=""
  while IFS= read -r strategy_cmd; do
    [[ -n "${strategy_cmd}" ]] || continue
    case "${strategy_cmd}" in
      "gh "*)
        strategy_gh=$((strategy_gh + 1))
        if [[ "${strategy_cmd}" != *" --repo ${STRATEGY_REPO} "* ]]; then
          strategy_cmd_failures+="[no --repo ${STRATEGY_REPO}: ${strategy_cmd:0:60}] "
        fi
        if [[ "${strategy_cmd}" == "gh issue list "* || "${strategy_cmd}" == "gh pr list "* || "${strategy_cmd}" == "gh release list "* ]]; then
          strategy_limit="$(sed -nE 's/.* --limit ([0-9]+)( .*|$)/\1/p' <<<"${strategy_cmd}")"
          if [[ -z "${strategy_limit}" ]] || ((strategy_limit < 1000)); then
            strategy_cmd_failures+="[--limit '${strategy_limit}' is below 1000 and truncates: ${strategy_cmd:0:60}] "
          fi
        fi
        if [[ "${strategy_cmd}" == "gh issue list "* || "${strategy_cmd}" == "gh pr list "* ]] &&
          [[ "${strategy_cmd}" != *" --state "* ]]; then
          strategy_cmd_failures+="[no --state: ${strategy_cmd:0:60}] "
        fi
        # The state has to match the question. A closed history range counts
        # everything opened in it, so it reads every state; the merged range is
        # the one exception and reads merged pull requests only; a command with
        # no range asks what is waiting now, so it reads open ones. `--state
        # open` on the weeks window would drop a regression that was fixed,
        # and `--state all` on the merged count would add the unmerged.
        if [[ "${strategy_cmd}" == "gh issue list "* || "${strategy_cmd}" == "gh pr list "* ]]; then
          strategy_state="$(sed -nE 's/.* --state ([a-z]+)( .*|$)/\1/p' <<<"${strategy_cmd}")"
          case "${strategy_cmd}" in
            *'--search "merged:'*) strategy_want_state="merged" ;;
            *'--search "created:'*) strategy_want_state="all" ;;
            *) strategy_want_state="open" ;;
          esac
          if [[ "${strategy_state}" != "${strategy_want_state}" ]]; then
            strategy_cmd_failures+="[--state '${strategy_state}' where the range asks for '${strategy_want_state}': ${strategy_cmd:0:60}] "
          fi
          if [[ "${strategy_cmd}" == *'--search "merged:'* && "${strategy_cmd}" != "gh pr list "* ]]; then
            strategy_cmd_failures+="[a merged: range on something that is not a pull request: ${strategy_cmd:0:60}] "
          fi
        fi
        # A search says the range it covers with a closed <start>..<end> pair, so
        # a reading that stops growing can be reproduced later.
        if [[ "${strategy_cmd}" == *" --search "* && "${strategy_cmd}" != *'--search "created:<start>..<end>"'* &&
          "${strategy_cmd}" != *'--search "merged:<start>..<end>"'* ]]; then
          strategy_cmd_failures+="[search not a closed <start>..<end> range: ${strategy_cmd:0:60}] "
        fi
        # Every label filtered on is one a form applies or docs/ci-cd.md names.
        while IFS= read -r strategy_label; do
          [[ -n "${strategy_label}" ]] || continue
          if ! grep -qE -- "^[[:space:]]*-[[:space:]]+${strategy_label}[[:space:]]*$" .github/ISSUE_TEMPLATE/*.yml &&
            ! grep -qF -- "\`${strategy_label}\`" docs/ci-cd.md; then
            strategy_cmd_failures+="[label '${strategy_label}' is applied by no issue form and named in no part of docs/ci-cd.md] "
          fi
        done < <(grep -oE -- '--label [A-Za-z0-9_-]+' <<<"${strategy_cmd}" | sed 's/^--label //')
        ;;
      "git grep "*)
        strategy_git=$((strategy_git + 1))
        # Every pathspec after `--` has to exist, the path inside a `:!`
        # exclusion included: an exclusion that names nothing excludes nothing,
        # and the file it meant to hide comes back as hits. Quotes are not part
        # of the path.
        strategy_pathspecs="${strategy_cmd#* -- }"
        for strategy_path in ${strategy_pathspecs}; do
          strategy_path="${strategy_path//\'/}"
          strategy_path="${strategy_path#:!}"
          [[ -e "${strategy_path}" ]] || strategy_cmd_failures+="[no such path ${strategy_path}] "
        done
        ;;
      *) strategy_cmd_failures+="[not a gh or git grep command: ${strategy_cmd:0:60}] " ;;
    esac
  done <<<"${strategy_cmds}"
  if ((strategy_gh == 0 || strategy_git == 0)); then
    fail "every command in ${STRATEGY_DOC} names ${STRATEGY_REPO}, a limit that sees everything, and paths that exist" \
      "found ${strategy_gh} gh and ${strategy_git} git grep command(s); the page's commands are gone"
  elif [[ -z "${strategy_cmd_failures}" ]]; then
    pass "every command in ${STRATEGY_DOC} names ${STRATEGY_REPO}, a limit that sees everything, and paths that exist"
  else
    fail "every command in ${STRATEGY_DOC} names ${STRATEGY_REPO}, a limit that sees everything, and paths that exist" \
      "${strategy_cmd_failures}"
  fi

  # The two workflow searches use the patterns README's group above reads the
  # same facts with, written out there as `grep -nE -- '<pattern>' "${status_wf}"`.
  # A page that drifts from them would report no boot job while that group sees
  # one. Matched literally against the script, on text this group does not
  # contain.
  for strategy_pattern in \
    'qemu-system|virt-install|virsh[[:space:]]|systemd-vmspawn|bcvk' \
    'bootc[[:space:]]+(upgrade|switch)'; do
    if grep -qF -- "git grep -nE '${strategy_pattern}' -- .github/workflows" "${STRATEGY_DOC}" &&
      grep -qF -- "grep -nE -- '${strategy_pattern}' \"\${status_wf}\"" "${SCRIPT_DIR}/check-invariants.sh"; then
      pass "${STRATEGY_DOC} searches the workflows for '${strategy_pattern}', as the README project-status group does"
    else
      fail "${STRATEGY_DOC} searches the workflows for '${strategy_pattern}', as the README project-status group does" \
        "the page or the group above no longer carries this exact pattern"
    fi
  done

  # The branch-prefix command is the one with real logic. Run its jq program on
  # a fixture: the prefix is what is before the first slash, a name with none is
  # its own prefix, and the largest group comes first.
  strategy_jq="$(sed -nE "s/^gh pr list .* --json headRefName --jq '(.*)'\$/\\1/p" <<<"${strategy_cmds}")"
  if [[ -z "${strategy_jq}" ]]; then
    fail "${STRATEGY_DOC}'s merged-by-prefix command requests headRefName and groups it with a jq program" \
      "no 'gh pr list ... --json headRefName --jq '...'' line found"
  else
    assert_equal "${STRATEGY_DOC}'s merged-by-prefix jq program groups branch names by prefix, largest first" \
      "$(jq -c "${strategy_jq}" <<<'[{"headRefName":"quality/a"},{"headRefName":"renovate/x"},{"headRefName":"quality/b"},{"headRefName":"flat"}]' 2>&1)" \
      '[{"prefix":"quality","count":2},{"prefix":"flat","count":1},{"prefix":"renovate","count":1}]'
  fi

  # -- Each entry's commands ------------------------------------------------
  # The checks above read the commands as one pool, so a command could be
  # deleted, or moved under another entry, while the pool still held a gh and
  # a git grep line. Pair each command with the entry it follows instead. An
  # entry is the first four bold words that open a paragraph in the two
  # measuring sections, the same key the criteria comparison above uses.
  strategy_pairs="$(awk '
    /^## / { on = ($0 == "## Measuring each criterion" || $0 == "## Is the work going there?"); entry = ""; next }
    /^### / { on = 0; next }
    !on { next }
    /^```/ { if (in_block) { in_block = 0 } else { in_block = (substr($0, 4) == "bash") } ; next }
    in_block && entry != "" { print entry "\t" $0; next }
    /^\*\*[^*]+\*\*/ { entry = $0; sub(/^\*\*/, "", entry); sub(/\*\*.*/, "", entry); split(entry, w, " "); entry = w[1] " " w[2] " " w[3] " " w[4]; sub(/ +$/, "", entry) }
  ' "${STRATEGY_DOC}")"
  strategy_entry_cmds() {
    awk -F '\t' -v e="$1" '$1 == e { print $2 }' <<<"${strategy_pairs}"
  }
  strategy_empty=""
  while IFS= read -r strategy_entry; do
    [[ -n "${strategy_entry}" ]] || continue
    [[ -n "$(strategy_entry_cmds "${strategy_entry}")" ]] || strategy_empty+="[${strategy_entry}] "
  done < <(awk '
    /^## / { on = ($0 == "## Measuring each criterion" || $0 == "## Is the work going there?"); next }
    /^### / { on = 0; next }
    on && /^\*\*[^*]+\*\*/ { sub(/^\*\*/, ""); sub(/\*\*.*/, ""); print $1, $2, $3, $4 }
  ' "${STRATEGY_DOC}")
  if [[ -z "${strategy_pairs}" ]]; then
    fail "every entry in ${STRATEGY_DOC} is followed by the command that measures it" \
      "no command was paired with an entry; the pairing read nothing"
  elif [[ -z "${strategy_empty}" ]]; then
    pass "every entry in ${STRATEGY_DOC} is followed by the command that measures it"
  else
    fail "every entry in ${STRATEGY_DOC} is followed by the command that measures it" \
      "no command under ${strategy_empty}"
  fi

  # The two workflow searches and the tests/ search each sit under their own
  # box. The tests/ search excludes check-invariants.sh, which spells out every
  # VM tool's name in the very checks that read this page and would otherwise
  # be its first hits.
  strategy_vm_tools='virt-install|qemu-system|virsh[[:space:]]|systemd-vmspawn|bcvk'
  assert_equal "${STRATEGY_DOC} measures 'CI boots the built' with the workflow boot search alone" \
    "$(strategy_entry_cmds "CI boots the built")" \
    "git grep -nE 'qemu-system|virt-install|virsh[[:space:]]|systemd-vmspawn|bcvk' -- .github/workflows"
  assert_equal "${STRATEGY_DOC} measures 'CI upgrades a system' with the workflow upgrade search alone" \
    "$(strategy_entry_cmds "CI upgrades a system")" \
    "git grep -nE 'bootc[[:space:]]+(upgrade|switch)' -- .github/workflows"
  assert_equal "${STRATEGY_DOC} measures 'The manual VM check' with the tests/ search, check-invariants.sh excluded" \
    "$(strategy_entry_cmds "The manual VM check")" \
    "git grep -nE '${strategy_vm_tools}' -- tests ':!tests/check-invariants.sh'"

  # "the first command" is the tag rules and "the second command is context
  # only: it lists GitHub Releases".
  strategy_tags=()
  mapfile -t strategy_tags < <(strategy_entry_cmds "Images are published under")
  if ((${#strategy_tags[@]} == 2)) &&
    [[ "${strategy_tags[0]}" == "git grep -nE '^[[:space:]]+type=(raw|sha|ref)' -- .github/workflows/build.yml" ]] &&
    [[ "${strategy_tags[1]}" == "gh release list "* ]]; then
    pass "${STRATEGY_DOC}'s 'Images are published under' entry runs the tag-rule search first and lists releases second"
  else
    fail "${STRATEGY_DOC}'s 'Images are published under' entry runs the tag-rule search first and lists releases second" \
      "found ${#strategy_tags[@]} command(s): ${strategy_tags[*]:0:2}"
  fi

  # "The first command lists the labelled ones and the second lists all of
  # them", read by title. So two commands that differ only by `--label bug`,
  # both asking for the title.
  strategy_weeks=()
  mapfile -t strategy_weeks < <(strategy_entry_cmds "Eight consecutive weeks of")
  if ((${#strategy_weeks[@]} != 2)); then
    fail "${STRATEGY_DOC}'s weeks entry lists the bug-labelled issues, then every issue, in the same range" \
      "found ${#strategy_weeks[@]} command(s) under 'Eight consecutive weeks of', not 2"
  elif [[ "${strategy_weeks[0]}" != "gh issue list "*" --label bug "* ||
    "${strategy_weeks[1]}" == *" --label "* ||
    "${strategy_weeks[0]/ --label bug/}" != "${strategy_weeks[1]}" ]]; then
    fail "${STRATEGY_DOC}'s weeks entry lists the bug-labelled issues, then every issue, in the same range" \
      "first: ${strategy_weeks[0]}; second: ${strategy_weeks[1]}"
  else
    pass "${STRATEGY_DOC}'s weeks entry lists the bug-labelled issues, then every issue, in the same range"
  fi
  if [[ "${strategy_weeks[1]:-}" =~ \ --json\ ([a-zA-Z,]+) ]] && [[ ",${BASH_REMATCH[1]}," == *,title,* ]]; then
    pass "${STRATEGY_DOC}'s weeks commands request the title, which the page says the issues are read by"
  else
    fail "${STRATEGY_DOC}'s weeks commands request the title, which the page says the issues are read by" \
      "${strategy_weeks[1]:-no second command}"
  fi

  # "Issues labelled `needs-human`" and "open pull requests labelled `hold`":
  # one issue command and one pull request command, each on the label its
  # sentence names.
  strategy_waiting="$(strategy_entry_cmds "What is waiting on" | sed -E 's/^(gh [a-z]+ list) .* --label ([A-Za-z0-9_-]+) .*/\1 \2/')"
  assert_equal "${STRATEGY_DOC}'s waiting entry lists issues labelled needs-human and pull requests labelled hold" \
    "${strategy_waiting//$'\n'/ | }" "gh issue list needs-human | gh pr list hold"
  strategy_flat="$(tr '\n' ' ' <"${STRATEGY_DOC}")"
  if [[ "${strategy_flat}" == *"Issues labelled \`needs-human\`"* && "${strategy_flat}" == *"pull requests labelled \`hold\`"* ]]; then
    pass "${STRATEGY_DOC}'s waiting entry still names the needs-human and hold labels its commands filter on"
  else
    fail "${STRATEGY_DOC}'s waiting entry still names the needs-human and hold labels its commands filter on" \
      "the sentences naming the two labels changed; re-read the entry against its commands"
  fi

  # -- The dated reading -----------------------------------------------------
  strategy_reading="$(sed -nE 's/^### Reading on ([0-9]{4}-[0-9]{2}-[0-9]{2})$/\1/p' "${STRATEGY_DOC}")"
  if [[ -z "${strategy_reading}" ]]; then
    fail "${STRATEGY_DOC} dates the one reading it quotes" \
      "no '### Reading on YYYY-MM-DD' heading; the table reads as current when it is not"
  elif [[ "${strategy_reading}" > "$(date -u +%F)" ]]; then
    fail "${STRATEGY_DOC}'s reading date is not in the future" "read on ${strategy_reading}"
  else
    # Both quoted ranges must end before the reading date, so they are over and
    # a rerun cannot gain members.
    strategy_range_bad=""
    for strategy_kind in merged created; do
      strategy_end="$(grep -oE -- "${strategy_kind}:[0-9]{4}-[0-9]{2}-[0-9]{2}\.\.[0-9]{4}-[0-9]{2}-[0-9]{2}" "${STRATEGY_DOC}" | sed -E 's/.*\.\.//' | sort -u)"
      if [[ -z "${strategy_end}" || "$(wc -l <<<"${strategy_end}")" -ne 1 ]]; then
        strategy_range_bad+="[${strategy_kind}: found '${strategy_end//$'\n'/ }'] "
      elif [[ ! "${strategy_end}" < "${strategy_reading}" ]]; then
        strategy_range_bad+="[${strategy_kind} range ends ${strategy_end}, not before ${strategy_reading}] "
      fi
    done
    if [[ -z "${strategy_range_bad}" ]]; then
      pass "${STRATEGY_DOC} dates its reading, and the merged and created ranges it quotes ended before that day"
    else
      fail "${STRATEGY_DOC} dates its reading, and the merged and created ranges it quotes ended before that day" \
        "${strategy_range_bad}"
    fi
  fi

  # The tests search is the same pattern as the workflow boot search above, so
  # a tool the README group looks for is not missed here.
  if grep -qF -- "git grep -nE 'virt-install|qemu-system|virsh[[:space:]]|systemd-vmspawn|bcvk' -- tests" "${STRATEGY_DOC}"; then
    pass "${STRATEGY_DOC}'s search of tests/ for VM tools carries the same virsh-inclusive pattern"
  else
    fail "${STRATEGY_DOC}'s search of tests/ for VM tools carries the same virsh-inclusive pattern" \
      "the page's tests/ search no longer names virsh, or its pattern drifted"
  fi

  # Criterion 3 is measured by build.yml's tag rules, not by GitHub Releases, so
  # the page has to carry the tag-rule command, and the five rules the README
  # group's case statement names have to be what that command finds.
  strategy_tag_cmd="git grep -nE '^[[:space:]]+type=(raw|sha|ref)' -- .github/workflows/build.yml"
  if ! grep -qF -- "${strategy_tag_cmd}" "${STRATEGY_DOC}"; then
    fail "${STRATEGY_DOC} measures the never-pruned tag criterion by build.yml's tag rules" \
      "the page no longer carries: ${strategy_tag_cmd}"
  else
    assert_equal "${STRATEGY_DOC} measures the never-pruned tag criterion by build.yml's tag rules, which number five" \
      "$(grep -cE '^[[:space:]]+type=(raw|sha|ref)' "${BUILD_WORKFLOW}")" "5"
  fi

  # -- Links, and the way in -------------------------------------------------
  assert_doc_links_resolve "${STRATEGY_DOC}" \
    "no relative links found; the hand-off to README.md, CLAUDE.md and metrics.md is gone"
  assert_present "README.md's documentation table lists ${STRATEGY_DOC}" \
    "README.md" '^\|[[:space:]]*\[Strategy\]\(docs/strategy\.md\)[[:space:]]*\|'
  strategy_status_link="$(awk '/^## Project status$/ { on = 1; next } on && /^## / { exit } on' README.md |
    grep -cF -- '](docs/strategy.md)')"
  assert_equal "README.md's Project status section links ${STRATEGY_DOC}" "${strategy_status_link}" "1"

  # -- No report job ---------------------------------------------------------
  strategy_writers="$(grep -lE -- 'strategy-report|docs/strategy\.md' .github/workflows/*.y*ml 2>/dev/null | tr '\n' ' ')"
  if [[ -z "${strategy_writers}" && ! -e .github/workflows/strategy-report.yml ]]; then
    pass "no workflow writes or reads ${STRATEGY_DOC}, as the page's 'Why there is no report job' section states"
  else
    fail "no workflow writes or reads ${STRATEGY_DOC}, as the page's 'Why there is no report job' section states" \
      "${strategy_writers:-.github/workflows/strategy-report.yml exists}"
  fi
  if grep -qx -- '## Why there is no report job' "${STRATEGY_DOC}"; then
    pass "${STRATEGY_DOC} still has its 'Why there is no report job' section"
  else
    fail "${STRATEGY_DOC} still has its 'Why there is no report job' section" "no such heading"
  fi
  assert_present "docs/metrics.md still declines a scheduled job, the reason ${STRATEGY_DOC} gives for having none" \
    "${METRICS_DOC}" 'no scheduled job writing numbers'
fi

# ---------------------------------------------------------------------------
group "Agent task ledger (docs/agent-tasks/ is a README of traceability marks and dated ledgers of runnable gh and git commands)"

# docs/agent-tasks/ answers "which agent task made this change". It is prose
# around commands, and a reading of the history produced by those commands, so
# what can rot is the same set of things the metrics snapshots above can:
#
#   - The commands. A jq program that stops parsing, or reads a field its own
#     `gh --json` never requested, fails in the reader's terminal, or
#     silently computes over null.
#   - The pinning. A ledger's `gh pr list` must stop at the pull request the
#     ledger says it read up to, every `git log` must name the commit it says
#     it read, and every command must name the repository, or a rerun reads a
#     different range, or a different repository.
#   - The arithmetic. Each table partitions the same 105 signed pull requests
#     and each prose sentence restates a cell, so there are several copies of a
#     number with nothing keeping them equal.
#   - The README's claims about the ledger, and the link from docs/metrics.md.
#
# It reads text only. The git commands in the ledger are not run here: CI checks
# out one commit, so the history they read is not there.
#
# The extractors are the ones the metrics group uses (metrics_fenced,
# metrics_jq_records, metrics_gh_commands, metrics_program_fields, defined at
# the top of this file), so a command is parsed the same way in both places.

TASKS_DIR="docs/agent-tasks"
TASKS_README="${TASKS_DIR}/README.md"
TASKS_REPO="Danathar/arch-bootc"

# The pull requests and fields a ledger's programs run against. Every record
# carries every field gh can return for them; tasks_fixture keeps only the ones
# a command asked for, as gh does. Record 500 is past the ledger's pin and must
# be ignored by every program, and records 3, 4, 6 and 7 are unsigned.
tasks_prs='[
  {"number":1,"author":{"login":"Danathar"},"state":"MERGED","headRefName":"quality/x",
   "body":"Closes #5\n\n— hive: agent=quality backend=claude model=m","closingIssuesReferences":[{"number":5}]},
  {"number":2,"author":{"login":"app/danathar-atomic-hive"},"state":"CLOSED","headRefName":"sec/y",
   "body":"Follows up #7\n\n— hive: agent=sec-check backend=claude","closingIssuesReferences":[]},
  {"number":3,"author":{"login":"app/renovate"},"state":"MERGED","headRefName":"renovate/z",
   "body":"bump","closingIssuesReferences":[]},
  {"number":4,"author":{"login":"Danathar"},"state":"MERGED","headRefName":"docs/q",
   "body":"by hand","closingIssuesReferences":[]},
  {"number":5,"author":{"login":"Danathar"},"state":"MERGED","headRefName":"sec-286-x",
   "body":"— hive: backend=claude model=m","closingIssuesReferences":[]},
  {"number":6,"author":{"login":"Danathar"},"state":"MERGED","headRefName":"sec/unsigned",
   "body":"no signature","closingIssuesReferences":[]},
  {"number":7,"author":{"login":"app/danathar-atomic-hive"},"state":"MERGED","headRefName":"ci/w",
   "body":"unsigned app","closingIssuesReferences":[]},
  {"number":500,"author":{"login":"Danathar"},"state":"MERGED","headRefName":"quality/late",
   "body":"— hive: agent=quality backend=claude model=m","closingIssuesReferences":[{"number":9}]}
]'
tasks_known_fields="number author state headRefName body closingIssuesReferences"
tasks_unknown_fields=""
tasks_fixture() {
  local field
  for field in ${1//,/ }; do
    [[ " ${tasks_known_fields} " == *" ${field} "* ]] || tasks_unknown_fields+="${field} "
  done
  jq -c --arg fields "$1" '($fields | split(",")) as $want
    | map(with_entries(select(.key as $k | $want | index($k) != null)))' <<<"${tasks_prs}"
}

# What a ledger program must print for tasks_prs, keyed on a phrase that only
# that program contains. Printed with sorted keys, because gh's jq sorts them.
tasks_expected() {
  case "$1" in
    *'signed: ('*) printf '%s' '[{"author":"Danathar","signed":2,"total":4},{"author":"app/danathar-atomic-hive","signed":1,"total":2},{"author":"app/renovate","signed":0,"total":1}]' ;;
    *'group_by(.state)'*) printf '%s' '[{"count":1,"state":"CLOSED"},{"count":2,"state":"MERGED"}]' ;;
    *'scan("agent='*) printf '%s' '[{"count":1,"role":"agent=quality"},{"count":1,"role":"agent=sec-check"},{"count":1,"role":"none"}]' ;;
    *'test("^[a-z]+/") | not'*) printf '%s' '[5]' ;;
    *'split("/")[0]'*) printf '%s' '[{"count":1,"prefix":"quality"},{"count":1,"prefix":"sec"},{"count":1,"prefix":"sec-286-x"}]' ;;
    *'(quality|sec|arch'*) printf '%s' '[6]' ;;
    *'== "app/danathar-atomic-hive"'*) printf '%s' '[7]' ;;
    *'test("#[0-9]+") | not'*) printf '%s' '[5]' ;;
    *'test("#[0-9]+"))] | length'*) printf '%s' '1' ;;
    *'length > 0'*) printf '%s' '1' ;;
  esac
}

tasks_files=()
tasks_ledgers=()
tasks_newest=""
shopt -s nullglob
for tasks_file in "${TASKS_DIR}"/*; do
  tasks_files+=("${tasks_file}")
  [[ "${tasks_file}" == "${TASKS_README}" ]] || tasks_ledgers+=("${tasks_file}")
done
shopt -u nullglob

if [[ ! -f "${TASKS_README}" ]]; then
  fail "docs/agent-tasks/ has a README that says what the marks are" "${TASKS_README} is missing"
else
  assert_doc_links_resolve "${TASKS_README}" \
    "no relative links found; the pointers to the ledgers and the repository brief are gone"
  if ((${#tasks_ledgers[@]} == 0)); then
    fail "docs/agent-tasks/ holds at least one dated ledger" "${TASKS_DIR} has only its README"
  fi

  # Every mark the README names is one it still describes by its literal text.
  for tasks_mark in '— hive:' 'agent=' 'Signed-off-by:' 'Co-Authored-By' 'Hive-Run:' 'Closes #'; do
    if grep -qF -- "${tasks_mark}" "${TASKS_README}"; then
      pass "docs/agent-tasks/README.md still names the mark '${tasks_mark}'"
    else
      fail "docs/agent-tasks/README.md still names the mark '${tasks_mark}'" \
        "the README no longer says what the reader should look for"
    fi
  done

  # Every command in a document: it names the repository (a gh command), each
  # jq program runs against exactly the fields its command requests, and reads
  # no other. $1 is the document, $2 is "ledger" to also run the programs for
  # their values.
  tasks_check_commands() {
    local doc="$1" kind="$2" fields program record out field fixture
    local programs=0 broken="" unrequested="" valued=0 wrong="" expect command unnamed=""
    tasks_unknown_fields=""
    while IFS= read -r -d $'\004' record; do
      fields="${record%%$'\003'*}"
      program="${record#*$'\003'}"
      [[ -n "${program}" ]] || continue
      programs=$((programs + 1))
      if [[ -z "${fields}" ]]; then
        broken+="no --json fields requested for: ${program:0:50} | "
        continue
      fi
      # Once in this shell first, so an unknown field is recorded: the capture
      # below runs in a subshell, and what it appends is lost.
      tasks_fixture "${fields}" >/dev/null
      # `gh pr view` returns one object, `gh pr list` an array; a program that
      # starts at `.` reads the object.
      fixture="$(tasks_fixture "${fields}")"
      [[ "${program}" == .* ]] && fixture="$(jq -c '.[0]' <<<"${fixture}")"
      out="$(jq "${program}" <<<"${fixture}" 2>&1)" || broken+="[${fields}] ${out//$'\n'/ } | "
      [[ -n "${out}" ]] || broken+="[${fields}] produced no output | "
      while IFS= read -r field; do
        [[ -n "${field}" ]] || continue
        grep -qx -- "${field}" <<<"${fields//,/$'\n'}" ||
          unrequested+="${field} (not in --json ${fields}) "
      done < <(printf '%s' "${program}" | metrics_program_fields)
      if [[ "${kind}" == ledger ]]; then
        expect="$(tasks_expected "${program}")"
        if [[ -n "${expect}" ]]; then
          valued=$((valued + 1))
          [[ "$(jq -cS "${program}" <<<"${fixture}" 2>&1)" == "${expect}" ]] ||
            wrong+="${program:0:70}... | "
        else
          wrong+="no expected value for: ${program:0:70}... | "
        fi
      fi
    done < <(metrics_jq_records "${doc}")
    if ((programs == 0)); then
      fail "${doc} still carries the commands it describes" "no gh ... --jq command found"
    elif [[ -z "${broken}${unrequested}${tasks_unknown_fields}" ]]; then
      pass "every jq program in ${doc} runs against the fields its command requests, and reads no other"
    else
      fail "every jq program in ${doc} runs against the fields its command requests, and reads no other" \
        "${broken}${unrequested}${tasks_unknown_fields:+unknown field(s): ${tasks_unknown_fields}-- add them to tasks_prs}"
    fi
    if [[ "${kind}" == ledger ]]; then
      if [[ -z "${wrong}" ]]; then
        pass "every jq program in ${doc} gives its known answer on a fixture with signed, unsigned and out-of-range pull requests"
      else
        fail "every jq program in ${doc} gives its known answer on a fixture with signed, unsigned and out-of-range pull requests" "${wrong}"
      fi
      assert_equal "every jq program in ${doc} was held to a known answer" "${valued}" "${programs}"
    fi
    while IFS= read -r -d $'\004' command; do
      command="${command//$'\n'/ }"
      [[ "${command}" == *"--repo ${TASKS_REPO} "* ]] || unnamed+="${command:0:60} | "
    done < <(metrics_gh_commands "${doc}")
    if [[ -z "${unnamed}" ]]; then
      pass "every gh command in ${doc} names ${TASKS_REPO}"
    else
      fail "every gh command in ${doc} names ${TASKS_REPO}" "no --repo ${TASKS_REPO}: ${unnamed}"
    fi
  }

  tasks_check_commands "${TASKS_README}" readme

  assert_present "docs/metrics.md links to the agent task ledgers" \
    "${METRICS_DOC}" '\]\(agent-tasks/README\.md\)' \
    "docs/metrics.md says who made a change is not measured there, and points here"
fi

# A cell of a Markdown table: the row whose first column is $2, column $3 (1-based, after the leading bar).
tasks_cell() {
  awk -F'|' -v row="$2" -v col="$3" '
    { label = $2; gsub(/^ +| +$/, "", label); value = $(col + 1); gsub(/^ +| +$/, "", value) }
    label == row { print value; exit }' "$1"
}

# Sum of column $3 over the rows of the first table under the heading starting $2.
tasks_table_sum() {
  awk -F'|' -v heading="$2" -v col="$3" '
    /^#/ { in_section = (index($0, heading) == 1); in_table = 0; next }
    in_section && /^\|/ { rows++; if (rows > 2) { v = $(col + 1); gsub(/ /, "", v); total += v }; next }
    in_section && rows > 0 { exit }
    END { print total + 0 }' "$1"
}

for tasks_ledger in "${tasks_ledgers[@]}"; do
  if [[ ! "${tasks_ledger##*/}" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2})\.md$ ]]; then
    fail "every file in docs/agent-tasks/ besides the README is a dated ledger named YYYY-MM-DD.md" "${tasks_ledger}"
    continue
  fi
  tasks_date="${BASH_REMATCH[1]}"
  [[ "${tasks_date}" > "${tasks_newest}" ]] && tasks_newest="${tasks_date}"

  assert_equal "${tasks_ledger}'s title carries the date in its file name" \
    "$(head -n 1 "${tasks_ledger}")" "# Agent task ledger — ${tasks_date}"
  if [[ "${tasks_date}" > "$(date -u +%F)" ]]; then
    fail "${tasks_ledger}'s date is not in the future" "dated ${tasks_date}"
  else
    pass "${tasks_ledger}'s date has passed"
  fi
  assert_doc_links_resolve "${tasks_ledger}" \
    "no relative links found; the hand-off back to the README is gone"
  assert_present "docs/agent-tasks/README.md lists ${tasks_ledger##*/}" \
    "${TASKS_README}" "\]\(${tasks_date}\.md\)" \
    "a ledger nothing links to is not found by anyone reading the README"

  tasks_check_commands "${tasks_ledger}" ledger

  # The pinning: the range the header states is the range every command reads.
  tasks_header="$(tr '\n' ' ' <"${tasks_ledger}" | tr -s ' ')"
  tasks_pr_limit=""
  tasks_sha=""
  if [[ "${tasks_header}" =~ pull\ requests\ up\ to\ \#([0-9]+)\ and\ \`main\`\ at\ \`([0-9a-f]{7,40})\` ]]; then
    tasks_pr_limit="${BASH_REMATCH[1]}"
    tasks_sha="${BASH_REMATCH[2]}"
    pass "${tasks_ledger} states the pull request and commit it was read at"
  else
    fail "${tasks_ledger} states the pull request and commit it was read at" \
      "no 'pull requests up to #N and \`main\` at \`SHA\`' in the opening paragraph"
  fi
  tasks_unpinned=""
  tasks_gh=0
  tasks_git=0
  while IFS= read -r -d $'\004' tasks_command; do
    tasks_gh=$((tasks_gh + 1))
    tasks_command="${tasks_command//$'\n'/ }"
    case "${tasks_command}" in
      "gh pr list "*)
        [[ -n "${tasks_pr_limit}" && "${tasks_command}" == *"select(.number <= ${tasks_pr_limit})"* ]] ||
          tasks_unpinned+="not limited to PRs up to #${tasks_pr_limit:-?}: ${tasks_command:0:60} | "
        [[ "${tasks_command}" == *"--limit 1000 "* ]] ||
          tasks_unpinned+="no --limit 1000: ${tasks_command:0:60} | "
        ;;
      *) tasks_unpinned+="not a pinned gh pr list: ${tasks_command:0:60} | " ;;
    esac
  done < <(metrics_gh_commands "${tasks_ledger}")
  while IFS= read -r tasks_command; do
    [[ "${tasks_command}" == git\ * ]] || continue
    tasks_git=$((tasks_git + 1))
    [[ -n "${tasks_sha}" && "${tasks_command}" == "git log ${tasks_sha} "* ]] ||
      tasks_unpinned+="not read at ${tasks_sha:-?}: ${tasks_command:0:60} | "
  done < <(metrics_fenced bash "${tasks_ledger}")
  if ((tasks_gh == 0 || tasks_git == 0)); then
    fail "every command in ${tasks_ledger} is pinned to its range" \
      "found ${tasks_gh} gh and ${tasks_git} git commands; the ledger reads both pull requests and commits"
  elif [[ -z "${tasks_unpinned}" ]]; then
    pass "every command in ${tasks_ledger} is pinned to its range"
  else
    fail "every command in ${tasks_ledger} is pinned to its range" "${tasks_unpinned}"
  fi

  # The arithmetic: one population of signed pull requests, partitioned four ways.
  tasks_signed="$(tasks_cell "${tasks_ledger}" 'all' 3)"
  tasks_all="$(tasks_cell "${tasks_ledger}" 'all' 2)"
  tasks_by_author_total="$(awk -F'|' '/^\| `?(app\/)?[A-Za-z-]+`? \| [0-9]+ \| [0-9]+ \|$/ && $2 !~ /all/ { t += $3; s += $4 } END { print t + 0, s + 0 }' "${tasks_ledger}")"
  if [[ "${tasks_signed}" =~ ^[0-9]+$ && "${tasks_all}" =~ ^[0-9]+$ ]]; then
    assert_equal "${tasks_ledger}'s per-author rows add up to its all-authors row" \
      "${tasks_by_author_total}" "${tasks_all} ${tasks_signed}"
    assert_equal "${tasks_ledger}'s signed pull requests are the same population in the role table" \
      "$(tasks_table_sum "${tasks_ledger}" '## Which role signed them' 2)" "${tasks_signed}"
    assert_equal "${tasks_ledger}'s signed pull requests are the same population in the branch-prefix table" \
      "$(tasks_table_sum "${tasks_ledger}" '## Which branch prefix the signed ones used' 2)" "${tasks_signed}"
    assert_equal "${tasks_ledger}'s signed pull requests are the same population in the issue table" \
      "$(tasks_table_sum "${tasks_ledger}" '## Which signed ones trace to an issue' 2)" "${tasks_signed}"
    if [[ "${tasks_header}" =~ Of\ the\ ${tasks_signed}\ signed\ pull\ requests,\ ([0-9]+)\ merged\ and\ ([0-9]+)\ closed ]]; then
      assert_equal "${tasks_ledger}'s merged and closed counts add up to its signed count" \
        "$((BASH_REMATCH[1] + BASH_REMATCH[2]))" "${tasks_signed}"
    else
      fail "${tasks_ledger}'s merged and closed counts add up to its signed count" \
        "no 'Of the ${tasks_signed} signed pull requests, N merged and M closed' sentence"
    fi
    tasks_maintainer="$(tasks_cell "${tasks_ledger}" "\`Danathar\`" 3)"
    if [[ "${tasks_maintainer}" =~ ^[0-9]+$ ]] &&
      [[ "${tasks_header}" == *"${tasks_maintainer} signed pull requests were opened as \`Danathar\`, so the app account alone misses $((tasks_maintainer * 100 / tasks_signed))% of them"* ]]; then
      pass "${tasks_ledger}'s prose restates the maintainer-opened count and its percentage"
    else
      fail "${tasks_ledger}'s prose restates the maintainer-opened count and its percentage" \
        "table says '${tasks_maintainer}' of ${tasks_signed}; the paragraph under the first table disagrees"
    fi
  else
    fail "${tasks_ledger}'s author table has an 'all' row of whole counts" "all='${tasks_all}' signed='${tasks_signed}'"
  fi
done

# The README's own restatement of the newest ledger: the number it uses to say
# author is the wrong key, and the one commit that carries the trailers.
if [[ -f "${TASKS_README}" && -n "${tasks_newest}" ]]; then
  tasks_latest="${TASKS_DIR}/${tasks_newest}.md"
  tasks_flat="$(tr '\n' ' ' <"${TASKS_README}" | tr -s ' ')"
  tasks_limit="$(grep -oE 'pull requests up to #[0-9]+' "${tasks_latest}" | head -n 1 | grep -oE '[0-9]+$')"
  tasks_maint="$(tasks_cell "${tasks_latest}" "\`Danathar\`" 3)"
  tasks_all_signed="$(tasks_cell "${tasks_latest}" 'all' 3)"
  if [[ "${tasks_flat}" == *"${tasks_maint} of the ${tasks_all_signed} signed pull requests up to #${tasks_limit}"* ]]; then
    pass "docs/agent-tasks/README.md quotes the newest ledger's maintainer-opened count of signed pull requests"
  else
    fail "docs/agent-tasks/README.md quotes the newest ledger's maintainer-opened count of signed pull requests" \
      "expected '${tasks_maint} of the ${tasks_all_signed} signed pull requests up to #${tasks_limit}' (from ${tasks_latest})"
  fi
  tasks_trailer_commit="$(grep -oE "The one \`Hive-Run:\` commit is \`[0-9a-f]+\`" "${tasks_latest}" | grep -oE '[0-9a-f]{7,}')"
  if [[ -n "${tasks_trailer_commit}" && "${tasks_flat}" == *"\`${tasks_trailer_commit}\` for issue #388"* ]]; then
    pass "docs/agent-tasks/README.md names the same Hive-Run commit as the newest ledger"
  else
    fail "docs/agent-tasks/README.md names the same Hive-Run commit as the newest ledger" \
      "ledger says '${tasks_trailer_commit}'; README does not say it carries the trailers for issue #388"
  fi
fi

# ---------------------------------------------------------------------------
group "VM runbook (docs/vm-workflow.md is a hand copy of scripts/quickstart.sh's virt-install and of the guest-agent contract)"

# docs/vm-workflow.md is the document a reader follows once a qcow2 exists. It
# is prose around four things the tree owns: the `virt-install` invocation
# scripts/quickstart.sh runs, the teardown pair that script prints, the disk
# filename the Justfile's default size produces, and the guest-agent contract
# the Containerfile deliberately leaves to a udev rule.
#
# Every one of those is a hand copy. `just quickstart` and this document create
# the same VM by two different routes, so a flag changed in the script -- or a
# feature index swapped in the firmware string -- leaves the document telling a
# reader to build a different machine, and nothing here noticed. The document
# also hands out a base64 blob to paste: if that stops decoding to what its own
# sentence claims, the reader sets a password they cannot predict.

VM_DOC="docs/vm-workflow.md"

# Fenced blocks by info string: a `# comment` inside a ```bash block is shell,
# and a value inside a ```json block would not be a command to run.
vm_fenced() {
  local want="$1"
  awk -v want="${want}" '
    /^```/ { if (in_block) { in_block = 0 } else { in_block = (substr($0, 4) == want) } ; next }
    in_block' "${VM_DOC}"
}

# One `--flag value` per line from the first virt-install invocation on stdin.
# Comments are dropped, backslash continuations are joined, a trailing `|| ...`
# is cut off (the script's invocation captures its status that way), and quotes
# are stripped so the script's `--disk "path=..."` compares against the
# document's unquoted spelling.
virt_install_options() {
  sed -e 's/^[[:space:]]*#.*$//' -e ':a' -e '/\\$/N' -e 's/\\\n[[:space:]]*/ /' -e 'ta' |
    grep -oE 'virt-install[[:space:]]+--.*' |
    head -1 |
    sed -e 's/^virt-install[[:space:]]*//' -e 's/[[:space:]]*||.*$//' -e 's/[[:space:]]*--/\n--/g' |
    sed -e 's/[[:space:]]*$//' -e 's/"//g' |
    grep '^--'
}

if [[ ! -f "${VM_DOC}" ]]; then
  fail "the VM runbook exists" "${VM_DOC} is missing; README.md's documentation table links to it"
else

vm_headings="$(awk '/^```/ { in_block = !in_block; next } !in_block && /^#{1,6} /' "${VM_DOC}")"

# README.md's table is the only index of what this document covers, and it
# advertises both halves. Assert they are still sections here, or the
# extractions below start passing by finding nothing to check.
vm_missing_sections=""
while IFS= read -r want; do
  grep -qi -- "${want}" <<<"${vm_headings}" || vm_missing_sections+="${want}; "
done <<'SECTIONS'
Create VM
Running commands in the VM from the host
SECTIONS
if [[ -z "${vm_missing_sections}" ]]; then
  pass "docs/vm-workflow.md still has the sections README.md's table advertises"
else
  fail "docs/vm-workflow.md still has the sections README.md's table advertises" \
    "missing: ${vm_missing_sections}"
fi

assert_present "README.md's documentation table still links to the VM runbook" \
  "README.md" '\]\(docs/vm-workflow\.md\)'

assert_doc_links_resolve "${VM_DOC}" \
  "no relative links found; the hand-off to installation.md and first-boot.md is gone"

# --- The virt-install invocation --------------------------------------------

vm_doc_options="$(vm_fenced bash | virt_install_options)"
vm_quickstart_options="$(virt_install_options <"${QUICKSTART}")"

if [[ -z "${vm_doc_options}" ]]; then
  fail "docs/vm-workflow.md still shows the reader a virt-install command" \
    "no virt-install invocation in any \`\`\`bash block"
elif [[ -z "${vm_quickstart_options}" ]]; then
  fail "${QUICKSTART} still creates the VM with virt-install" \
    "no virt-install invocation found; the document is a copy of nothing"
else
  # Same options, in both directions. The document omitting one the script
  # passes is the interesting failure: `--import` or the firmware string
  # dropped from the document produces a VM that installs from nothing, or one
  # that refuses to boot an unsigned image.
  vm_doc_option_names="$(cut -d' ' -f1 <<<"${vm_doc_options}" | sort -u | tr '\n' ' ')"
  vm_quickstart_option_names="$(cut -d' ' -f1 <<<"${vm_quickstart_options}" | sort -u | tr '\n' ' ')"
  assert_equal "docs/vm-workflow.md passes virt-install exactly the options ${QUICKSTART} passes" \
    "${vm_doc_option_names}" "${vm_quickstart_option_names}"

  # And the same values, for every option whose value is not the manual
  # track's own. --name, --memory and --vcpus are prompted by the script and
  # fixed in the document; --disk is the one place the two genuinely differ,
  # because the script also attaches a cloud-init seed ISO and the document
  # bootstraps through the guest agent instead. Everything else -- the
  # connection, the CPU model, the network, the graphics stack, the firmware
  # string, the osinfo id -- must read identically or the two routes produce
  # different machines.
  vm_shared_doc="$(grep -Ev '^--(name|memory|vcpus|disk)([[:space:]]|$)' <<<"${vm_doc_options}" | sort | tr '\n' '|')"
  vm_shared_quickstart="$(grep -Ev '^--(name|memory|vcpus|disk)([[:space:]]|$)' <<<"${vm_quickstart_options}" | sort | tr '\n' '|')"
  assert_equal "every virt-install option docs/vm-workflow.md shares with ${QUICKSTART} carries the same value" \
    "${vm_shared_doc}" "${vm_shared_quickstart}"

  vm_doc_name="$(grep '^--name ' <<<"${vm_doc_options}" | sed 's/^--name[[:space:]]*//')"
  vm_doc_memory="$(grep '^--memory ' <<<"${vm_doc_options}" | sed 's/^--memory[[:space:]]*//')"
  vm_doc_vcpus="$(grep '^--vcpus ' <<<"${vm_doc_options}" | sed 's/^--vcpus[[:space:]]*//')"
  vm_doc_disk="$(grep '^--disk ' <<<"${vm_doc_options}" | sed 's/^--disk[[:space:]]*//')"

  # The script prompts for memory with a default. The document states a figure
  # instead, and it is the same one -- a reader following either route gets the
  # same guest.
  vm_quickstart_memory="$(sed -n 's/^[[:space:]]*ask VM_MEMORY "[^"]*" "\([^"]*\)".*/\1/p' "${QUICKSTART}" | head -1)"
  assert_equal "the memory docs/vm-workflow.md gives the guest is ${QUICKSTART}'s default" \
    "${vm_doc_memory}" "${vm_quickstart_memory}"

  # The section's opening sentence restates the flags in units a reader reads
  # rather than the ones virt-install takes. Both halves are hand-written.
  if [[ "${vm_doc_memory}" =~ ^[0-9]+$ ]] && ((vm_doc_memory % 1024 == 0)); then
    assert_equal "the RAM docs/vm-workflow.md's opening sentence promises is the --memory it passes" \
      "$(grep -oE '[0-9]+GB RAM' "${VM_DOC}" | head -1)" "$((vm_doc_memory / 1024))GB RAM"
  else
    fail "the RAM docs/vm-workflow.md's opening sentence promises is the --memory it passes" \
      "--memory '${vm_doc_memory}' is not a whole number of GiB"
  fi
  assert_equal "the vCPU count docs/vm-workflow.md's opening sentence promises is the --vcpus it passes" \
    "$(grep -oE '[0-9]+ vCPU' "${VM_DOC}" | head -1)" "${vm_doc_vcpus} vCPU"

  # --- The firmware string ---------------------------------------------------
  #
  # "UEFI, Secure Boot disabled" is one comma-separated `--boot` value, and the
  # feature *indices* carry the meaning: feature0 and feature1 are positional
  # slots, so swapping the two `name=` halves while leaving both `enabled=no`
  # in place still reads as disabled to a skimming eye and turns Secure Boot
  # back on. Resolve each feature by name and read that index's own flag.
  vm_boot="$(grep '^--boot ' <<<"${vm_doc_options}" | sed 's/^--boot[[:space:]]*//')"
  vm_boot_fields="$(tr ',' '\n' <<<"${vm_boot}")"
  assert_equal "docs/vm-workflow.md boots the guest with the firmware its opening sentence names" \
    "$(head -1 <<<"${vm_boot_fields}")" "uefi"
  assert_present "docs/vm-workflow.md still tells the reader Secure Boot is off" \
    "${VM_DOC}" 'Secure Boot disabled'
  for vm_feature in secure-boot enrolled-keys; do
    vm_feature_index="$(sed -n "s/^firmware\.feature\([0-9]\+\)\.name=${vm_feature}\$/\1/p" <<<"${vm_boot_fields}")"
    if [[ -z "${vm_feature_index}" ]]; then
      fail "docs/vm-workflow.md's firmware string still names the ${vm_feature} feature" \
        "--boot ${vm_boot}"
      continue
    fi
    assert_equal "docs/vm-workflow.md disables the firmware feature it labels ${vm_feature}" \
      "$(sed -n "s/^firmware\.feature${vm_feature_index}\.enabled=//p" <<<"${vm_boot_fields}")" "no"
  done

  # --- The disk ---------------------------------------------------------------
  #
  # The filename is a literal the reader types, and it encodes the Justfile's
  # default disk size. `BUILD_DISK_SIZE` changed without this document changing
  # leaves the reader importing a qcow2 that docs/installation.md never wrote.
  vm_doc_qcow="${vm_doc_disk%%,*}"
  vm_doc_qcow="${vm_doc_qcow#path=}"
  vm_disk_size="$(sed -n 's/^disk_size := env("BUILD_DISK_SIZE", "\([^"]*\)").*/\1/p' "${JUSTFILE}")"
  if [[ -z "${vm_disk_size}" ]]; then
    fail "the Justfile still has a default disk size for docs/vm-workflow.md's filename to encode" \
      "no 'disk_size := env(\"BUILD_DISK_SIZE\", ...)' in ${JUSTFILE}"
  else
    assert_equal "the qcow2 docs/vm-workflow.md imports is named for the Justfile's default disk size" \
      "${vm_doc_qcow##*/}" "arch-bootc-$(tr '[:upper:]' '[:lower:]' <<<"${vm_disk_size}").qcow2"
  fi

  # The same file, under the same directory, as the convert step the reader ran
  # one document earlier.
  vm_install_qcow="$(grep -oE 'output/[A-Za-z0-9._-]+\.qcow2' "${INSTALL_DOC}" | sort -u)"
  if [[ -z "${vm_install_qcow}" || "${vm_install_qcow}" == *$'\n'* ]]; then
    fail "docs/installation.md writes exactly one qcow2 for docs/vm-workflow.md to import" \
      "found: ${vm_install_qcow//$'\n'/ | }"
  elif [[ "${vm_doc_qcow}" == */"${vm_install_qcow}" ]]; then
    pass "docs/vm-workflow.md imports the qcow2 docs/installation.md's convert step writes"
  else
    fail "docs/vm-workflow.md imports the qcow2 docs/installation.md's convert step writes" \
      "runbook: ${vm_doc_qcow}; installation.md: ${vm_install_qcow}"
  fi

  # The bus and format matter as much as the path: a qcow2 attached without
  # `bus=virtio` boots, slowly, on an emulated controller the guest image has
  # no reason to be tuned for.
  vm_quickstart_qcow_disk="$(grep -E '^--disk .*format=qcow2' <<<"${vm_quickstart_options}" | head -1)"
  assert_equal "docs/vm-workflow.md attaches the qcow2 the way ${QUICKSTART} attaches it" \
    "${vm_doc_disk#*,}" "${vm_quickstart_qcow_disk#*,}"

  # --- Teardown ---------------------------------------------------------------
  #
  # The document's recreate step and the script's closing "Remove it again"
  # block are the same two commands. `--nvram` is the load-bearing half: undefine
  # without it leaves the per-VM UEFI variable store behind, and the next
  # virt-install inherits the old firmware state it just set up from scratch.
  vm_doc_teardown="$(vm_fenced bash |
    grep -E '^virsh .* (destroy|undefine) ' |
    sed -e 's/[[:space:]]*||[[:space:]]*true$//' -e "s/[[:space:]]${vm_doc_name}\\b//" |
    sort | tr '\n' '|')"
  vm_quickstart_teardown="$(grep -oE 'virsh -c qemu:///session (destroy|undefine) [$][{]VM_NAME[}][^"]*' "${QUICKSTART}" |
    sed -e 's/[[:space:]]*$//' -e 's/[[:space:]][$][{]VM_NAME[}]//' |
    sort | tr '\n' '|')"
  if [[ -z "${vm_doc_teardown}" ]]; then
    fail "docs/vm-workflow.md still tells the reader how to delete and recreate the VM" \
      "no virsh destroy/undefine pair in any \`\`\`bash block"
  else
    assert_equal "docs/vm-workflow.md tears the VM down with the commands ${QUICKSTART} prints" \
      "${vm_doc_teardown}" "${vm_quickstart_teardown}"
  fi

  # --- The guest agent --------------------------------------------------------
  #
  # Same command, same connection, same payload as the script's "Watch it come
  # up" line.
  vm_doc_ping="$(vm_fenced bash | grep -F 'guest-ping' | head -1 |
    sed -e "s/[[:space:]]${vm_doc_name}[[:space:]]/ VMNAME /")"
  vm_quickstart_ping="$(grep -F 'guest-ping' "${QUICKSTART}" | head -1 |
    sed -e 's/.*virsh/virsh/' -e 's/"$//' -e 's/\\//g' -e 's/[[:space:]][$][{]VM_NAME[}][[:space:]]/ VMNAME /')"
  assert_equal "docs/vm-workflow.md pings the agent with the command ${QUICKSTART} prints" \
    "${vm_doc_ping}" "${vm_quickstart_ping}"

  vm_doc_connections="$(vm_fenced bash | grep -E '^[[:space:]]*virsh' | grep -vc 'qemu:///session')"
  assert_equal "every virsh command docs/vm-workflow.md gives the reader targets the session connection it says it uses" \
    "${vm_doc_connections}" "0"
fi

# --- The payloads the reader pastes ------------------------------------------
#
# These are JSON documents typed by hand into a shell string. `jq` is what
# actually parses them on the way to the agent, so parse them here: a missing
# brace or a trailing comma is a command that fails for every reader, and a
# `capture-output` that went missing is a command that runs and returns
# nothing to read.
#
# `<PID>` is the document's own placeholder for a number the previous command
# printed. Substituting it is the only edit made before parsing.
vm_payloads="$(vm_fenced bash | grep -o "'{.*}'" | sed -e "s/^'//" -e "s/'\$//" -e 's/<PID>/0/')"
vm_payload_count="$(grep -c . <<<"${vm_payloads}")"
[[ -n "${vm_payloads}" ]] || vm_payload_count=0
if ((vm_payload_count == 0)); then
  fail "docs/vm-workflow.md still hands the reader guest-agent payloads" "no '{...}' payload in any bash block"
else
  vm_bad_payloads=""
  vm_exec_payloads=0
  while IFS= read -r payload; do
    [[ -n "${payload}" ]] || continue
    if ! jq -e . >/dev/null 2>&1 <<<"${payload}"; then
      vm_bad_payloads+="${payload} (not JSON) "
      continue
    fi
    [[ "$(jq -r '.execute // empty' <<<"${payload}")" == "guest-exec" ]] || continue
    vm_exec_payloads=$((vm_exec_payloads + 1))
    # guest-exec takes no shell and no PATH: `path` is passed to the guest's
    # exec directly, so a bare command name is a command the agent cannot find.
    [[ "$(jq -r '.arguments.path // empty' <<<"${payload}")" == /* ]] ||
      vm_bad_payloads+="${payload} (path is not absolute) "
    # The document tells the reader to "read its output" from the result.
    [[ "$(jq -r '.arguments["capture-output"] // empty' <<<"${payload}")" == "true" ]] ||
      vm_bad_payloads+="${payload} (no capture-output) "
  done <<<"${vm_payloads}"
  if [[ -n "${vm_bad_payloads}" ]]; then
    fail "every guest-agent payload docs/vm-workflow.md hands the reader parses and captures its output" \
      "${vm_bad_payloads}"
  elif ((vm_exec_payloads == 0)); then
    fail "every guest-agent payload docs/vm-workflow.md hands the reader parses and captures its output" \
      "${vm_payload_count} payload(s) found, none of them a guest-exec"
  else
    pass "every guest-agent payload docs/vm-workflow.md hands the reader parses, and each of its ${vm_exec_payloads} guest-exec calls captures output"
  fi

  # The document says the result is read back by pid. Without that second
  # command the reader has a pid and no way to learn whether the command worked,
  # which is exactly what the section's closing sentence tells them to check.
  assert_equal "docs/vm-workflow.md reads each guest-exec result back with guest-exec-status" \
    "$(jq -rs '[.[] | select(.execute == "guest-exec-status") | .arguments.pid] | length' <<<"${vm_payloads}")" "1"
  assert_present "docs/vm-workflow.md still tells the reader to confirm the exit code" \
    "${VM_DOC}" 'exitcode.:0'

  # --- The account the reader creates ---------------------------------------
  #
  # This is the same account docs/first-boot.md creates from a console and
  # scripts/quickstart.sh seeds through cloud-init. uid 1000 and `wheel` are
  # what make it the machine's first admin user; either one changed here and
  # the reader ends up with an account that cannot sudo, or one that collides
  # with the seeded user on a VM built the other way.
  vm_useradd_args="$(jq -rs '[.[] | select(.arguments.path? // "" | endswith("/useradd")) | .arguments.arg | join(" ")] | .[0] // empty' <<<"${vm_payloads}")"
  if [[ -z "${vm_useradd_args}" ]]; then
    fail "docs/vm-workflow.md still bootstraps the first admin user through the agent" \
      "no guest-exec payload runs useradd"
  else
    vm_doc_uid="$(sed -n 's/.*-u \([0-9]\+\).*/\1/p' <<<"${vm_useradd_args}")"
    vm_doc_groups="$(sed -n 's/.*-G \([A-Za-z0-9,_-]\+\).*/\1/p' <<<"${vm_useradd_args}")"
    vm_seed_uid="$(grep -oE 'uid: [0-9]+' "${QUICKSTART}" | head -1 | sed 's/uid: //')"
    assert_equal "the uid docs/vm-workflow.md gives the first admin user is the one ${QUICKSTART} seeds" \
      "${vm_doc_uid}" "${vm_seed_uid}"
    assert_equal "the groups docs/vm-workflow.md gives the first admin user are the ones ${QUICKSTART} seeds" \
      "[${vm_doc_groups}]" "$(grep -oE 'groups: \[[A-Za-z0-9, _-]+\]' "${QUICKSTART}" | head -1 | sed 's/groups: //')"
  fi

  # --- The base64 blob ------------------------------------------------------
  #
  # A reader cannot see what this decodes to; the sentence above it is the only
  # description they get. chpasswd reads `user:password` lines from stdin, so a
  # blob that decoded to something else -- or that lost its trailing newline --
  # sets a password nobody can predict, on an account that already exists.
  vm_chpasswd_b64="$(jq -rs '[.[] | select(.arguments.path? // "" | endswith("/chpasswd")) | .arguments["input-data"]] | .[0] // empty' <<<"${vm_payloads}")"
  if [[ -z "${vm_chpasswd_b64}" ]]; then
    fail "docs/vm-workflow.md still sets the new account's password through the agent" \
      "no guest-exec payload runs chpasswd with input-data"
  elif ! vm_chpasswd_plain="$(base64 -d <<<"${vm_chpasswd_b64}" 2>/dev/null)"; then
    fail "docs/vm-workflow.md's chpasswd input-data is valid base64" "${vm_chpasswd_b64}"
  else
    assert_equal "docs/vm-workflow.md's chpasswd input-data decodes to the line its own sentence describes" \
      "${vm_chpasswd_plain}" "$(sed -n 's/.*input-data is base64 of "\(.*\)\\n".*/\1/p' "${VM_DOC}" | head -1)"
    # Command substitution eats a trailing newline, so count the bytes rather
    # than compare the strings: that newline is what makes chpasswd read the
    # line at all.
    assert_equal "docs/vm-workflow.md's chpasswd input-data ends in the newline chpasswd needs to read the line" \
      "$(base64 -d <<<"${vm_chpasswd_b64}" | wc -c)" "$((${#vm_chpasswd_plain} + 1))"
    # And it is the *same* placeholder the useradd above created, not a second
    # one a reader would have to notice and reconcile.
    if [[ -n "${vm_useradd_args}" ]]; then
      assert_equal "the account docs/vm-workflow.md sets a password for is the one it just created" \
        "${vm_chpasswd_plain%%:*}" "${vm_useradd_args##* }"
    fi
  fi
fi

# --- What makes the agent reachable at all -----------------------------------
#
# "The image installs qemu-guest-agent" is a claim about every flavor, so the
# package must be in the base list rather than a desktop one.
vm_agent_package_files="$(for f in packages-*.txt; do grep -qx 'qemu-guest-agent' "${f}" && printf '%s ' "${f}"; done)"
assert_equal "qemu-guest-agent, which docs/vm-workflow.md says the image installs, is in the base package list only" \
  "${vm_agent_package_files% }" "packages-base.txt"

# The document tells the reader nothing needs enabling: the package's udev rule
# starts the service when the channel appears. The Containerfile's comment says
# the same thing and explains why force-enabling it would restart-loop on bare
# metal -- a symlink added into multi-user.target.wants would make both wrong.
assert_absent "qemu-guest-agent is left to its udev rule, as docs/vm-workflow.md's 'started automatically' promises" \
  "${CONTAINERFILE}" 'multi-user\.target\.wants/qemu-guest-agent' \
  "docs/vm-workflow.md: 'started automatically by its udev rule'; the unit has an empty [Install] section and Restart=always"

# The channel name is the udev rule's trigger, and the document names it. Both
# spellings are hand-written.
assert_equal "the agent channel docs/vm-workflow.md names is the one the Containerfile names" \
  "$(grep -oE 'org\.qemu\.guest_agent\.[0-9]+' "${VM_DOC}" | sort -u | tr '\n' ' ')" \
  "$(grep -oE 'org\.qemu\.guest_agent\.[0-9]+' "${CONTAINERFILE}" | sort -u | tr '\n' ' ')"

# --- The closing sentence ----------------------------------------------------
#
# "`sudo` already works via `wheel`" is true only because the image ships a
# sudoers drop-in granting it. Nothing else in this tree would give a wheel
# member anything: Arch ships that line commented out.
assert_present "the image grants wheel sudo, which is docs/vm-workflow.md's 'sudo already works via wheel'" \
  "${CONTAINERFILE}" '%wheel[[:space:]]+ALL=\(ALL:ALL\)[[:space:]]+ALL' \
  "docs/vm-workflow.md ends by telling the reader sudo works; Arch's own sudoers ships that grant commented out"

assert_present "that sudoers drop-in is validated before the layer is accepted" \
  "${CONTAINERFILE}" 'visudo -cf /etc/sudoers\.d/' \
  "an unparsable drop-in locks every wheel member out of sudo, and the build would not notice"

fi

# ---------------------------------------------------------------------------
group "First-boot runbook (docs/first-boot.md is a hand copy of the root-login controls, scripts/quickstart.sh's cloud-init seed and the brew payload review)"

# docs/first-boot.md is the first document anybody follows on a machine that has
# just booted. It hands out root's password, the `useradd` line that creates the
# admin account, a cloud-init seed to write onto an offline disk, and the account
# of what the image does and does not install around Homebrew.
#
# Nothing opened it. README.md's table points at it, three other documents hand
# off to it, and tests/test-homebrew-shell-integration.sh cites it in a comment --
# but no test read the file, so every value in it is a hand copy of something in
# this tree that nothing compared. The failure that produces is specific: a
# reader is told a password that no longer works, or is told the image closes a
# door it has stopped closing, and follows the document anyway.
#
# The machine side of all of this is asserted above. What is new here is the
# join: each assertion below reads a value out of the document and compares it to
# the Containerfile step, the quickstart script, the guarded fragment or the
# manifest entry that the sentence is a copy of.
#
# "Every display manager refuses root" is asserted in the root-login group near
# the top of this file, against each desktop stage.

FIRSTBOOT_DOC="docs/first-boot.md"

if [[ ! -f "${FIRSTBOOT_DOC}" ]]; then
  fail "the first-boot runbook exists" \
    "${FIRSTBOOT_DOC} is missing; README.md's documentation table links to it"
else

assert_present "README.md's documentation table still links to the first-boot runbook" \
  "README.md" '\]\(docs/first-boot\.md\)'

assert_doc_links_resolve "${FIRSTBOOT_DOC}" \
  "no relative links found; the hand-off to vm-workflow.md, installation.md and brew-payload.manifest is gone"

# --- The password the reader is handed ---------------------------------------
#
# The document prints it twice -- once in the warning box and once in the
# bare-metal section -- and the Containerfile sets it in one place. A password
# changed there and not here sends a reader to a console that rejects them, with
# no other way in on hardware that has no guest agent.
containerfile_root_password="$(sed -n "s/.*echo 'root:\([^']*\)'[[:space:]]*|[[:space:]]*chpasswd.*/\1/p" \
  "${CONTAINERFILE}" | head -1)"
# shellcheck disable=SC2016  # backticks and $ are literal needles in the document
firstboot_passwords="$(grep -oE '(default password \(|`root` / )`[^`]+`' "${FIRSTBOOT_DOC}" |
  grep -oE '`[^`]+`$' | tr -d '`' | sort -u | tr '\n' ' ')"
firstboot_passwords="${firstboot_passwords% }"
if [[ -z "${containerfile_root_password}" ]]; then
  fail "the root password docs/first-boot.md hands out is the one the Containerfile sets" \
    "no 'root:<password>' | chpasswd step found in ${CONTAINERFILE}"
else
  assert_equal "the root password docs/first-boot.md hands out is the one the Containerfile sets" \
    "${firstboot_passwords}" "${containerfile_root_password}"
fi

# "It is also expired, so logging in forces an immediate password change" is the
# sentence that makes printing the password in a public document defensible.
if grep -qi 'expired' "${FIRSTBOOT_DOC}"; then
  assert_present "the password docs/first-boot.md calls expired is expired by the Containerfile" \
    "${CONTAINERFILE}" 'passwd --expire root' \
    "the document still promises a forced change on first login; nothing expires the password"
else
  fail "docs/first-boot.md still says the root password is expired" \
    "the document prints a well-known password and no longer says it only survives one login"
fi

# The other half of "only works from a physical console". SSH is the half this
# tree owns.
assert_present "SSH refuses the root password docs/first-boot.md prints, as its warning box says" \
  "${CONTAINERFILE}" 'PermitRootLogin[[:space:]]+prohibit-password' \
  "docs/first-boot.md tells the reader SSH refuses root regardless of password"

# --- The admin account the reader creates ------------------------------------
#
# `sudo` working for the new user is a promise about a file this repository
# writes, and the document names that file.
firstboot_sudoers="$(grep -oE '/etc/sudoers\.d/[A-Za-z0-9_.-]+' "${FIRSTBOOT_DOC}" |
  sort -u | tr '\n' ' ')"
containerfile_sudoers="$(grep -v '^[[:space:]]*#' "${CONTAINERFILE}" |
  grep -oE '/etc/sudoers\.d/[A-Za-z0-9_.-]+' | sort -u | tr '\n' ' ')"
assert_equal "the sudoers drop-in docs/first-boot.md names is the one the Containerfile writes" \
  "${firstboot_sudoers% }" "${containerfile_sudoers% }"

# "password-prompted `sudo`" is the document's wording, and it is what makes the
# wheel grant an opt-in rather than a way around the console-only root model.
assert_absent "the wheel grant still prompts for a password, as docs/first-boot.md says" \
  "${CONTAINERFILE}" 'NOPASSWD' \
  "docs/first-boot.md promises a password prompt; a NOPASSWD rule would hand every wheel member passwordless root"

# The account the document creates is only useful if it lands in the group the
# drop-in grants, at the UID the Homebrew prefix is chowned to.
assert_present "the account docs/first-boot.md creates joins the group the sudoers drop-in grants" \
  "${FIRSTBOOT_DOC}" 'useradd .*-G wheel' \
  "the useradd line no longer puts the new user in wheel, so sudo does not work as the next sentence claims"

assert_present "that account takes the UID the Homebrew prefix is handed to" \
  "${FIRSTBOOT_DOC}" 'useradd .*-u 1000' \
  "brew-setup.service chowns the prefix to 1000:1000; a user created at another UID gets no brew"

# --- The cloud-init seed ------------------------------------------------------
#
# The document tells a reader with no console to write a seed onto an offline
# disk. That only works because the Containerfile pins cloud-init to the one
# datasource that reads a seed from the filesystem -- and the seed directory the
# document names is that datasource's, spelled in lowercase.
containerfile_datasources="$(grep -oE 'datasource_list:[[:space:]]*\[[^]]*\]' "${CONTAINERFILE}" |
  sed -E 's/.*\[//; s/\]//' | tr -d ' ' | tr ',' '\n' | sed '/^$/d' | sort -u | tr '\n' ' ')"
firstboot_seed_dirs="$(grep -oE 'var/lib/cloud/seed/[a-z0-9]+' "${FIRSTBOOT_DOC}" |
  sed 's|.*/||' | sort -u | tr '\n' ' ')"
if [[ -z "${containerfile_datasources}" ]]; then
  fail "docs/first-boot.md seeds the datasource the Containerfile pins cloud-init to" \
    "no datasource_list: [...] in ${CONTAINERFILE}; the seed the document writes may never be read"
else
  assert_equal "docs/first-boot.md seeds the datasource the Containerfile pins cloud-init to" \
    "${firstboot_seed_dirs% }" \
    "$(tr '[:upper:]' '[:lower:]' <<<"${containerfile_datasources% }")"
fi

# The same cloud-config block is written twice: by hand here, and by
# scripts/quickstart.sh for the guided path. `just quickstart` and this document
# create the same account by two different routes, so a key changed in the script
# leaves the document seeding a user with different privileges -- or, if
# lock_passwd drifts, one that cannot log in at all.
firstboot_user_keys="$(awk '/^```/ { inb = !inb; next } inb' "${FIRSTBOOT_DOC}" |
  grep -E '^[[:space:]]{4}[a-z_]+:' | sed 's/^[[:space:]]*//' | sort -u)"
quickstart_user_keys="$(grep -oE "printf [\"'][[:space:]]*[a-z_]+:[^\"']*" "${QUICKSTART}" |
  sed -E "s/^printf [\"'][[:space:]]*//; s/\\\\n$//; s/[[:space:]]*$//" | sort -u)"
if [[ -z "${firstboot_user_keys}" ]]; then
  fail "the cloud-config user docs/first-boot.md seeds matches the one scripts/quickstart.sh seeds" \
    "no cloud-config user keys found in any fenced block of ${FIRSTBOOT_DOC}"
elif [[ -z "${quickstart_user_keys}" ]]; then
  fail "the cloud-config user docs/first-boot.md seeds matches the one scripts/quickstart.sh seeds" \
    "${QUICKSTART} no longer emits a cloud-config user block; the document is a copy of nothing"
else
  # `passwd:` is compared by key only. The document shows a placeholder and the
  # script substitutes a hash, so their values differ on purpose.
  firstboot_user_mismatch=""
  while IFS= read -r pair; do
    [[ -n "${pair}" ]] || continue
    if [[ "${pair}" == passwd:* ]]; then
      grep -q '^passwd:' <<<"${quickstart_user_keys}" ||
        firstboot_user_mismatch+="passwd: (not seeded by ${QUICKSTART}) "
      continue
    fi
    grep -qxF -- "${pair}" <<<"${quickstart_user_keys}" ||
      firstboot_user_mismatch+="${pair} "
  done <<<"${firstboot_user_keys}"
  if [[ -z "${firstboot_user_mismatch}" ]]; then
    pass "the cloud-config user docs/first-boot.md seeds matches the one scripts/quickstart.sh seeds"
  else
    fail "the cloud-config user docs/first-boot.md seeds matches the one scripts/quickstart.sh seeds" \
      "in the document, not in the script: ${firstboot_user_mismatch}"
  fi
fi

# The hash format is part of that seed: a document that tells the reader to
# generate one form while the script generates another means one of the two
# produces an account cloud-init refuses to authenticate.
assert_equal "docs/first-boot.md generates the password hash scripts/quickstart.sh generates" \
  "$(grep -oE 'openssl passwd -[0-9]' "${FIRSTBOOT_DOC}" | sort -u | tr '\n' ' ')" \
  "$(grep -oE 'openssl passwd -[0-9]' "${QUICKSTART}" | sort -u | tr '\n' ' ')"

# --- The recovery image the reader is told to run -----------------------------
#
# The manual fallback runs this repository's own published image as a rescue
# toolkit. A flavor that is not built, or a tag the publish step does not
# repoint, is a `podman run` that pulls nothing on a machine whose only other
# recovery path the reader has already been told does not apply.
firstboot_image_refs="$(grep -oE 'ghcr\.io/[a-z0-9._/-]+:[a-z0-9._-]+' "${FIRSTBOOT_DOC}" | sort -u)"
workflow_default_tag="$(sed -n 's/^[[:space:]]*DEFAULT_TAG:[[:space:]]*"\{0,1\}\([A-Za-z0-9._-]*\)"\{0,1\}[[:space:]]*$/\1/p' \
  "${BUILD_WORKFLOW}" | head -1)"
if [[ -z "${firstboot_image_refs}" ]]; then
  fail "the image docs/first-boot.md uses as a recovery toolkit is one the build publishes" \
    "no ghcr.io reference in ${FIRSTBOOT_DOC}; the offline-disk fallback names no image"
elif [[ -z "${workflow_flavors}" || -z "${workflow_default_tag}" ]]; then
  fail "the image docs/first-boot.md uses as a recovery toolkit is one the build publishes" \
    "flavors: '${workflow_flavors}', DEFAULT_TAG: '${workflow_default_tag}'"
else
  firstboot_unpublished=""
  while IFS= read -r ref; do
    [[ -n "${ref}" ]] || continue
    image="${ref##*/}"
    flavor="${image%%:*}"
    flavor="${flavor#arch-bootc-}"
    tag="${image##*:}"
    grep -qw -- "${flavor}" <<<"${workflow_flavors}" ||
      firstboot_unpublished+="${ref} (flavor '${flavor}' is not in the build matrix) "
    [[ "${tag}" == "${workflow_default_tag}" ]] ||
      firstboot_unpublished+="${ref} (tag '${tag}' is not the tag every publish repoints) "
  done <<<"${firstboot_image_refs}"
  if [[ -z "${firstboot_unpublished}" ]]; then
    pass "the image docs/first-boot.md uses as a recovery toolkit is one the build publishes"
  else
    fail "the image docs/first-boot.md uses as a recovery toolkit is one the build publishes" \
      "${firstboot_unpublished}"
  fi
fi

# --- Homebrew: the prefix and the two fragments -------------------------------
#
# "The image installs system-wide shell integration" is followed by a two-item
# list, and then by the sentence the whole ownership argument rests on: "Those
# two are the only shell integration the image installs". A third fragment added
# to system_files/ would make that false, and the ownership guard the paragraph
# goes on to describe would say nothing about it.
firstboot_guarded="$(grep -oE '/etc/(profile\.d|fish/conf\.d)/homebrew\.(sh|fish)' "${FIRSTBOOT_DOC}" |
  sort -u | tr '\n' ' ')"
shipped_fragments="$(find system_files/etc/profile.d system_files/etc/fish/conf.d -type f 2>/dev/null |
  sed 's|^system_files||' | sort | tr '\n' ' ')"
assert_equal "the two fragments docs/first-boot.md calls the only shell integration are the only ones shipped" \
  "${firstboot_guarded% }" "${shipped_fragments% }"

# The build's sweep is what keeps that true against the next payload digest, and
# its allowlist is the same two names. The document's sentence is only as strong
# as that list.
firstboot_sweep_allowlist="$(grep -oE '\-vxF( -e [^ ]+)+' "${CONTAINERFILE}" |
  tr ' ' '\n' | grep '^/' | sort -u | tr '\n' ' ')"
assert_equal "the build's unguarded-fragment sweep exempts exactly the two docs/first-boot.md names" \
  "${firstboot_sweep_allowlist% }" "${firstboot_guarded% }"

# The prefix. The document prints it as a path to read and again inside the
# `brew shellenv` line a reader pastes into an already-open shell; the guarded
# fragments eval the same path.
firstboot_prefix="$(grep -oE '/var/home/linuxbrew/\.linuxbrew' "${FIRSTBOOT_DOC}" | head -1)"
if [[ -z "${firstboot_prefix}" ]]; then
  fail "the Homebrew prefix docs/first-boot.md names is the one the guarded fragments use" \
    "${FIRSTBOOT_DOC} no longer names /var/home/linuxbrew/.linuxbrew"
else
  firstboot_prefix_missing=""
  for fragment in "${BREW_SH}" "${BREW_FISH}"; do
    grep -qF -- "${firstboot_prefix}/bin/brew" "${fragment}" || firstboot_prefix_missing+="${fragment} "
  done
  if [[ -z "${firstboot_prefix_missing}" ]]; then
    pass "the Homebrew prefix docs/first-boot.md names is the one the guarded fragments use"
  else
    fail "the Homebrew prefix docs/first-boot.md names is the one the guarded fragments use" \
      "not referenced in: ${firstboot_prefix_missing}"
  fi
fi

# The escape hatch the document offers for an already-open shell is the same eval
# the POSIX fragment runs for a new one.
firstboot_shellenv="$(grep -oE 'eval "\$\(/var/home/linuxbrew/\.linuxbrew/bin/brew shellenv\)"' \
  "${FIRSTBOOT_DOC}" | head -1)"
if [[ -z "${firstboot_shellenv}" ]]; then
  fail "the shellenv line docs/first-boot.md tells the reader to run is the one the fragment runs" \
    "${FIRSTBOOT_DOC} no longer shows the eval for an already-open shell"
elif grep -qF -- "${firstboot_shellenv}" "${BREW_SH}"; then
  pass "the shellenv line docs/first-boot.md tells the reader to run is the one the fragment runs"
else
  fail "the shellenv line docs/first-boot.md tells the reader to run is the one the fragment runs" \
    "${BREW_SH} does not contain: ${firstboot_shellenv}"
fi

# Zsh gets no fragment of its own -- the document's claim is that /etc/zsh/zprofile
# sources /etc/profile, which is a property of Arch's packaging and not of this
# tree. tests/test-homebrew-profile.sh is what exercises that path, so it is the
# only thing standing behind the sentence.
if grep -qF '/etc/zsh/zprofile' "${FIRSTBOOT_DOC}"; then
  if grep -qF '/etc/zsh/zprofile' "tests/test-homebrew-profile.sh"; then
    pass "the zsh path docs/first-boot.md promises is the one tests/test-homebrew-profile.sh exercises"
  else
    fail "the zsh path docs/first-boot.md promises is the one tests/test-homebrew-profile.sh exercises" \
      "the document says zsh login shells are covered via /etc/zsh/zprofile and no test runs that path"
  fi
fi

# --- Homebrew: what the payload brings and what the build removes -------------
#
# The document explains the review record to a reader as a count: the manifest
# covers "the other ten" of "the eleven". Both words are hand-written, and the
# thing they count is a file with one path per line.
firstboot_manifest_entries="$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "${BREW_MANIFEST}" |
  grep -cv '^$')"
firstboot_count_word="$(number_word "${firstboot_manifest_entries}")"
firstboot_remainder_word="$(number_word "$((firstboot_manifest_entries - 1))")"
if [[ -z "${firstboot_count_word}" || -z "${firstboot_remainder_word}" ]]; then
  fail "docs/first-boot.md counts the payload's files the way brew-payload.manifest lists them" \
    "${firstboot_manifest_entries} entries is outside the range this check spells out"
else
  firstboot_count_missing=""
  for word in "${firstboot_count_word}" "${firstboot_remainder_word}"; do
    grep -qE "\b${word}\b" "${FIRSTBOOT_DOC}" || firstboot_count_missing+="${word} "
  done
  if [[ -z "${firstboot_count_missing}" ]]; then
    pass "docs/first-boot.md counts the payload's files the way brew-payload.manifest lists them"
  else
    fail "docs/first-boot.md counts the payload's files the way brew-payload.manifest lists them" \
      "${BREW_MANIFEST} has ${firstboot_manifest_entries} entries; the document never says: ${firstboot_count_missing}"
  fi
fi

# "one path per line" is the document's description of the file it links to, and
# the build's comparison depends on it: an entry with a second field on it
# matches no `find -printf '%P\n'` output and fails every payload.
firstboot_multi_field="$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' "${BREW_MANIFEST}" |
  grep -v '^$' | grep '[[:space:]]' || true)"
if [[ -z "${firstboot_multi_field}" ]]; then
  pass "brew-payload.manifest is the one-path-per-line list docs/first-boot.md describes"
else
  fail "brew-payload.manifest is the one-path-per-line list docs/first-boot.md describes" \
    "entries with more than a path: ${firstboot_multi_field//$'\n'/ | }"
fi

# The three unguarded fragments the document names are the three the Containerfile
# deletes. A fourth arriving in a later digest is the build's problem; a name that
# stops matching is this document's, and it reads as a promise that something was
# removed.
firstboot_unguarded="$(grep -oE '/(etc/profile\.d|usr/share/fish/vendor_conf\.d)/[A-Za-z0-9_.-]+' \
  "${FIRSTBOOT_DOC}" | grep -v '/homebrew\.' | sort -u | tr '\n' ' ')"
assert_equal "the fragments docs/first-boot.md says the Containerfile deletes are the ones it deletes" \
  "${firstboot_unguarded% }" \
  "$(printf '%s\n' "${VENDORED_BREW_FRAGMENTS[@]}" | sort | tr '\n' ' ' | sed 's/ $//')"

firstboot_unguarded_count="$(wc -w <<<"${firstboot_unguarded}" | tr -d ' ')"
firstboot_unguarded_word="$(number_word "${firstboot_unguarded_count}")"
if [[ -n "${firstboot_unguarded_word}" ]] &&
  grep -qE "\b${firstboot_unguarded_word}\b unguarded fragments" "${FIRSTBOOT_DOC}"; then
  pass "docs/first-boot.md counts those fragments the way it lists them"
else
  fail "docs/first-boot.md counts those fragments the way it lists them" \
    "the document names ${firstboot_unguarded_count} of them and does not say '${firstboot_unguarded_word:-?} unguarded fragments'"
fi

# The containment the last section describes, by path. The drop-in is in this
# tree, so a rename that leaves the document pointing at nothing is a plain
# comparison.
firstboot_dropin="$(grep -oE '/usr/lib/systemd/system/brew-setup\.service\.d/[A-Za-z0-9_.-]+' \
  "${FIRSTBOOT_DOC}" | sort -u | tr '\n' ' ')"
assert_equal "the PrivateTmp drop-in docs/first-boot.md names is the one this repository ships" \
  "${firstboot_dropin% }" "/${BREW_SETUP_DROPIN#system_files/}"

# The unit the document tells the reader to check when brew is missing is the one
# the Containerfile presets, and the one the manifest says arrives.
firstboot_units="$(grep -oE '[A-Za-z0-9_.-]+\.(service|timer)' "${FIRSTBOOT_DOC}" | sort -u)"
if [[ -z "${firstboot_units}" ]]; then
  fail "every unit docs/first-boot.md names is one the image enables" \
    "the document no longer names the unit whose status it tells the reader to check"
else
  firstboot_unknown_units=""
  while IFS= read -r unit; do
    [[ -n "${unit}" ]] || continue
    grep -qE "systemctl preset .*${unit//./\\.}" "${CONTAINERFILE}" ||
      firstboot_unknown_units+="${unit} "
  done <<<"${firstboot_units}"
  if [[ -z "${firstboot_unknown_units}" ]]; then
    pass "every unit docs/first-boot.md names is one the image enables"
  else
    fail "every unit docs/first-boot.md names is one the image enables" \
      "not preset by the Containerfile: ${firstboot_unknown_units}"
  fi
fi

# The tarball size the document quotes twice is the one the Containerfile and the
# manifest quote. It is the figure a reader uses to decide whether a first boot
# is hung or still extracting.
assert_equal "the payload size docs/first-boot.md quotes is the one the Containerfile quotes" \
  "$(grep -oE '[0-9]+MB' "${FIRSTBOOT_DOC}" | sort -u | tr '\n' ' ')" \
  "$(grep -oE '[0-9]+MB' "${CONTAINERFILE}" | sort -u | tr '\n' ' ')"

fi

# ---------------------------------------------------------------------------
group "Review rubric (docs/review-rubric.md is the reviewer's hand copy of the invariants asserted above)"

# The header of this file names docs/review-rubric.md as one of the documents
# whose prose these checks exist to enforce. Nothing read it. Every other
# document under docs/ is now joined to the tree, and the rubric was the one
# still unread -- which is the worst place for a stale line to sit. A reviewer
# who works down a checklist and finds a bullet naming a file, a flag or a
# carve-out that no longer exists ticks the box and moves on, and the check that
# bullet stands for simply does not happen. The document is load-bearing in
# exactly the way a test is: it is the only thing standing between a weakened
# invariant and an approval.
#
# Every assertion below runs in the same direction: take the identifier out of
# the rubric and compare it to the thing in the tree it is a hand copy of.
# Reading the needle out of the document rather than restating it here is the
# point -- the tree side of most of these is already asserted in the groups
# above, so what is new is that a reworded or deleted bullet now fails.
#
# What is deliberately not asserted, rather than left to be assumed: section 1
# (Scope) and section 6 (Evidence) are judgements about a pull request and its
# description, not properties of the checked-out tree, so there is nothing here
# to read. "Display managers still refusing root" is asserted in the root-login
# group near the top of this file, against each desktop stage.

RUBRIC="docs/review-rubric.md"

if [[ ! -f "${RUBRIC}" ]]; then
  fail "the review rubric exists" \
    "${RUBRIC} is missing; README.md's documentation table and CONTRIBUTING.md both send a reader to it"
else

# The Containerfile with comment lines removed, for the same reason
# assert_present strips them: every control the rubric names is also described
# in a nearby rationale comment using the same words, so a plain grep is
# satisfied by the *explanation* of a control that has been deleted.
rubric_cf_active="$(grep -Ev '^[[:space:]]*#' "${CONTAINERFILE}")"

shopt -s nullglob
rubric_workflows=(.github/workflows/*.yml .github/workflows/*.yaml)
shopt -u nullglob

# The body of one checklist item, for the bullets that need more than a grep.
# Items start at column 0 and their continuations are indented, so the next
# item -- or the next heading -- ends the one being read.
rubric_bullet() {
  awk -v needle="$1" '
    index($0, needle) && /^- \[ \]/ { grab = 1; print; next }
    grab && (/^- \[ \]/ || /^#/) { exit }
    grab { print }
  ' "${RUBRIC}"
}

# Compare an identifier the rubric hands a reviewer with the same identifier in
# the tree. An identifier that has vanished from *both* sides is a failure, not
# a match: "" == "" is exactly the silent pass this group exists to prevent.
assert_rubric_join() {
  local description="$1" from_doc="$2" from_tree="$3" note="${4:-}"
  if [[ -z "${from_doc}" ]]; then
    fail "${description}" "${RUBRIC} no longer names it${note:+: ${note}}"
  else
    assert_equal "${description}" "${from_doc}" "${from_tree}"
  fi
}

# The rubric names a literal that must appear somewhere in the tree.
assert_rubric_needle() {
  local description="$1" needle="$2" haystack="$3" where="$4"
  if [[ -z "${needle}" ]]; then
    fail "${description}" "${RUBRIC} no longer names it"
  elif grep -Fq -- "${needle}" <<<"${haystack}"; then
    pass "${description}"
  else
    fail "${description}" "${where} has no such line: ${needle}"
  fi
}

# --- The document is still reachable and still a checklist --------------------

assert_present "README.md's documentation table still links to the review rubric" \
  "README.md" '\]\(docs/review-rubric\.md\)'

assert_present "CONTRIBUTING.md still sends a contributor to the review rubric" \
  "CONTRIBUTING.md" 'docs/review-rubric\.md'

assert_doc_links_resolve "${RUBRIC}" \
  "no relative links found; the hand-off to AGENTS.md and ci-cd.md is gone"

# This file's own header claims to assert what the rubric describes in prose.
# If the header stops naming it, the pairing this group rests on is gone and
# nothing says so.
#
# Only the header is read, not the whole file: the assignment above and the
# comments in this group both spell the path, so a whole-file grep would be
# satisfied by this group's own source and could never fail.
if grep -Fq "${RUBRIC}" < <(head -n 30 "tests/check-invariants.sh"); then
  pass "this file still names the rubric among the documents it enforces"
else
  fail "this file still names the rubric among the documents it enforces" \
    "the header comment no longer names ${RUBRIC}"
fi

assert_equal "the rubric's numbered sections are 1 through 7, in order" \
  "$(grep -oE '^## [0-9]+\.' "${RUBRIC}" | grep -oE '[0-9]+' | tr '\n' ' ')" \
  "1 2 3 4 5 6 7 "

# A pre-ticked box is an answer somebody else supplied.
rubric_ticked="$(grep -nE '^[[:space:]]*- \[[^]] ?\]' "${RUBRIC}" | grep -vE '^[0-9]+:[[:space:]]*- \[ \]' | tr '\n' ' ')"
if [[ -z "${rubric_ticked}" ]]; then
  pass "every rubric box is unticked, so a reviewer has to answer it"
else
  fail "every rubric box is unticked, so a reviewer has to answer it" "${rubric_ticked}"
fi

# A numbered section with no checklist item left in it is a heading a reviewer
# reads past.
rubric_empty_sections=""
for rubric_n in 1 2 3 4 5 6 7; do
  rubric_items="$(awk -v n="${rubric_n}" '
    $0 ~ "^## " n "\\." { grab = 1; next }
    grab && /^## / { exit }
    grab && /^- \[ \]/ { count++ }
    END { print count + 0 }
  ' "${RUBRIC}")"
  ((rubric_items > 0)) || rubric_empty_sections+="${rubric_n} "
done
if [[ -z "${rubric_empty_sections}" ]]; then
  pass "every numbered rubric section still carries at least one checklist item"
else
  fail "every numbered rubric section still carries at least one checklist item" \
    "sections with no '- [ ]' item: ${rubric_empty_sections}"
fi

# --- 2. Security invariants ---------------------------------------------------

rubric_sshd="$(grep -oE 'PermitRootLogin [a-z-]+' "${RUBRIC}" | sort -u | tr '\n' ' ')"
assert_rubric_join "the sshd directive the rubric names is the one the Containerfile pins" \
  "${rubric_sshd}" \
  "$(grep -oE 'PermitRootLogin [a-z-]+' <<<"${rubric_cf_active}" | sort -u | tr '\n' ' ')" \
  "the rubric no longer tells a reviewer which PermitRootLogin value to look for"

# Naming one PAM service is the exact mistake the Containerfile's own comment
# warns about: util-linux's su authenticates a *login* shell against
# /etc/pam.d/su-l. A rubric that lost the second path sends a reviewer looking
# for half the control and finding it.
rubric_pam="$(grep -oE '/etc/pam\.d/[a-z-]+' "${RUBRIC}" | sort -u | tr '\n' ' ')"
assert_rubric_join "the PAM services the rubric names are the ones the Containerfile edits" \
  "${rubric_pam}" \
  "$(grep -oE '/etc/pam\.d/[a-z-]+' <<<"${rubric_cf_active}" | sort -u | tr '\n' ' ')" \
  "the rubric no longer names a PAM service file"

assert_rubric_needle "the PAM rule the rubric names is the one the build enables and verifies" \
  "$(grep -oE 'pam_wheel\.so use_uid' "${RUBRIC}" | head -1)" \
  "${rubric_cf_active}" "the Containerfile"

assert_rubric_needle "the password-expiry command the rubric names is the one the Containerfile runs" \
  "$(grep -oE 'passwd --expire' "${RUBRIC}" | head -1)" \
  "${rubric_cf_active}" "the Containerfile"

# "These four are load-bearing *together*" is a count of the closures listed in
# the same bullet, and a count in prose next to a list is the pair that drifts:
# dropping a closure from the list is a one-line diff, and the word four a few
# lines down goes on asserting that nothing was dropped.
#
# The bullet is read as one line before the count is matched out of it: the
# document wraps at 80 columns and "These four" already sits at the end of a
# line with "are load-bearing" on the next, so a line-based match finds nothing
# and reports the sentence missing when it is merely wrapped.
rubric_root_bullet="$(rubric_bullet 'The root-login model is intact' | tr '\n' ' ' | tr -s ' ')"
rubric_root_word="$(grep -oE 'These [a-z]+ are load-bearing' <<<"${rubric_root_bullet}" | awk '{print $2}')"
rubric_root_named=0
for rubric_closure in 'PermitRootLogin' 'pam_wheel' 'display manager' 'passwd --expire'; do
  if grep -Fq -- "${rubric_closure}" <<<"${rubric_root_bullet}"; then
    rubric_root_named=$((rubric_root_named + 1))
  fi
done
assert_rubric_join "the rubric's count of load-bearing root closures matches the number it lists" \
  "${rubric_root_word}" "$(number_word "${rubric_root_named}")" \
  "the bullet no longer says how many closures hold the default root password up"

rubric_policy="$(grep -oE 'system_files/etc/containers/[A-Za-z0-9._-]+' "${RUBRIC}" | sort -u | tr '\n' ' ')"
assert_rubric_join "the signature policy file the rubric names is the one this script asserts against" \
  "${rubric_policy}" "${POLICY} " \
  "the rubric no longer names the policy file a reviewer is told to check"

# "cosign.pub is not duplicated or bypassed": the Containerfile copies the one
# at the repository root into the image, and a second copy committed anywhere
# else is a second key nobody is watching.
rubric_cosign="$(grep -oE 'cosign\.pub' "${RUBRIC}" | head -1)"
if [[ -z "${rubric_cosign}" ]]; then
  fail "cosign.pub exists once, at the repository root (rubric: 'not duplicated or bypassed')" \
    "${RUBRIC} no longer names cosign.pub"
else
  assert_equal "cosign.pub exists once, at the repository root (rubric: 'not duplicated or bypassed')" \
    "$(find . -name 'cosign.pub' -not -path './.git/*' | sort | tr '\n' ' ')" \
    "./cosign.pub "
fi

rubric_bust="$(grep -oE '[A-Z][A-Z_]*CACHE_BUST' "${RUBRIC}" | sort -u | head -1)"
if [[ -z "${rubric_bust}" ]]; then
  fail "the cache-bust ARG the rubric names is declared in the Containerfile" \
    "${RUBRIC} no longer names the cache-bust ARG"
  fail "package installation has not moved above the cache-bust reference" \
    "${RUBRIC} no longer names the cache-bust ARG"
else
  assert_rubric_needle "the cache-bust ARG the rubric names is declared in the Containerfile" \
    "ARG ${rubric_bust}=" "${rubric_cf_active}" "the Containerfile"

  # The second half of that bullet -- "package installation has not moved above
  # it" -- is an ordering, and an ordering is invisible to a grep for the name.
  # The ARG only busts the layer cache for steps that come after the step
  # referencing it; a `pacman -Syu` that moves above that reference keeps
  # serving a cached package set forever, with the ARG still present and still
  # bumped by CI.
  rubric_bust_line="$(grep -nF "\${${rubric_bust}}" "${CONTAINERFILE}" |
    grep -vE '^[0-9]+:[[:space:]]*#' | head -1 | cut -d: -f1)"
  rubric_install_line="$(grep -nE '^[^#]*pacman -S' "${CONTAINERFILE}" | head -1 | cut -d: -f1)"
  if [[ -n "${rubric_bust_line}" && -n "${rubric_install_line}" ]] &&
    ((rubric_bust_line < rubric_install_line)); then
    pass "package installation has not moved above the cache-bust reference"
  else
    fail "package installation has not moved above the cache-bust reference" \
      "${rubric_bust} referenced at line ${rubric_bust_line:-none}, first pacman install at line ${rubric_install_line:-none}"
  fi
fi

# The checkout option the rubric names, counted against the checkouts that must
# carry it. The needle comes from the document so that a rubric quoting an
# option nobody sets -- or quoting `true` -- fails here.
rubric_persist="$(grep -oE 'persist-credentials: [a-z]+' "${RUBRIC}" | sort -u | head -1)"
if [[ -z "${rubric_persist}" ]] || ((${#rubric_workflows[@]} == 0)); then
  fail "every actions/checkout sets the option the rubric names" \
    "rubric option: '${rubric_persist:-none}', workflow files found: ${#rubric_workflows[@]}"
else
  assert_equal "every actions/checkout sets the option the rubric names (${rubric_persist})" \
    "$(grep -cF "${rubric_persist}" "${rubric_workflows[@]}" 2>/dev/null | awk -F: '{total += $NF} END {print total + 0}')" \
    "$(grep -c 'uses: actions/checkout@' "${rubric_workflows[@]}" 2>/dev/null | awk -F: '{total += $NF} END {print total + 0}')"
fi

# The other half of that bullet, and the only claim in section 2 that nothing in
# this tree checked before: a `${{ ... }}` expansion inside a `run:` block is
# substituted into the shell source before the shell ever sees it, so a context
# carrying text from a pull request becomes code. Passing it through `env:`
# makes it a variable the shell reads instead of source it executes.
#
# `matrix.` is carved out explicitly rather than by oversight. A matrix value is
# written in the workflow file itself, a few lines above the step that reads it,
# and cannot carry anything from a pull request; build.yml interpolates
# `matrix.flavor` in two `run:` blocks on that basis. Every other context root
# fails here, and the check below requires the matrix key to be declared in the
# same file, so the carve-out cannot be widened by naming a key that is not one.
rubric_interpolations=""
rubric_matrix_uses=""
for rubric_workflow in "${rubric_workflows[@]}"; do
  while IFS= read -r rubric_hit; do
    [[ -n "${rubric_hit}" ]] || continue
    rubric_context="${rubric_hit#*|}"
    if [[ "${rubric_context}" == matrix.* ]]; then
      rubric_matrix_uses+="${rubric_workflow}|${rubric_context#matrix.} "
    else
      rubric_interpolations+="${rubric_workflow}: ${rubric_context} "
    fi
  done < <(awk '
    /^[[:space:]]*(-[[:space:]]+)?run:[[:space:]]*[|>]/ {
      inrun = 1
      indent = match($0, /[^ ]/)
      next
    }
    inrun && /^[[:space:]]*$/ { next }
    inrun && match($0, /[^ ]/) <= indent { inrun = 0 }
    inrun {
      line = $0
      while (match(line, /\$\{\{[[:space:]]*[A-Za-z0-9_.-]+/)) {
        token = substr(line, RSTART, RLENGTH)
        sub(/^\$\{\{[[:space:]]*/, "", token)
        print FILENAME "|" token
        line = substr(line, RSTART + RLENGTH)
      }
    }
  ' "${rubric_workflow}")
done

if [[ -z "${rubric_interpolations}" ]]; then
  pass "no run: block interpolates a context the rubric says belongs in env:"
else
  fail "no run: block interpolates a context the rubric says belongs in env:" \
    "pass these through env: instead -- ${rubric_interpolations}"
fi

rubric_undeclared_matrix=""
read -r -a rubric_matrix_pairs <<<"${rubric_matrix_uses}"
if ((${#rubric_matrix_pairs[@]} > 0)); then
  for rubric_pair in "${rubric_matrix_pairs[@]}"; do
    rubric_pair_workflow="${rubric_pair%%|*}"
    rubric_pair_key="${rubric_pair#*|}"
    grep -qE "^[[:space:]]+${rubric_pair_key}:" "${rubric_pair_workflow}" ||
      rubric_undeclared_matrix+="${rubric_pair_workflow}: matrix.${rubric_pair_key} "
  done
fi
if [[ -z "${rubric_undeclared_matrix}" ]]; then
  pass "every matrix value interpolated into a run: block is declared in that workflow"
else
  fail "every matrix value interpolated into a run: block is declared in that workflow" \
    "${rubric_undeclared_matrix}"
fi

# --- 3. Image and system correctness ------------------------------------------

# "A change to the shared base stage reaches base, kde, xfce, and gnome": the
# names are the reviewer's list of what else to look at, and they are a hand
# copy of the Containerfile's flavor stages and of the CI build matrix. A
# flavor added to the tree and not to this bullet is a flavor nobody is told to
# think about.
# shellcheck disable=SC2016  # the backticks are literal Markdown in the document
rubric_flavors="$(grep -oE '`[a-z][a-z0-9-]*`' <<<"$(rubric_bullet 'Which flavors does this touch')" |
  tr -d '`' | sort -u | tr '\n' ' ')"
assert_rubric_join "the flavors the rubric says a base-stage change reaches are the Containerfile's flavor stages" \
  "${rubric_flavors}" \
  "$(grep -oE '^FROM base-core AS [a-z][a-z0-9-]*' "${CONTAINERFILE}" | awk '{print $NF}' | sort -u | tr '\n' ' ')" \
  "the bullet no longer names the flavors"

assert_rubric_join "the flavors the rubric names are the ones the CI build matrix builds" \
  "${rubric_flavors}" \
  "$(grep -oE '^[[:space:]]*flavor:[[:space:]]*\[[^]]*\]' "${BUILD_WORKFLOW}" |
    awk -F'[][]' '{print $2}' | tr ',' '\n' | tr -d ' ' | sort -u | tr '\n' ' ')" \
  "the bullet no longer names the flavors"

# The rubric gives the directory enablement symlinks belong in. Read the prefix
# out of it and require every .wants path the Containerfile creates to sit under
# that prefix -- so a rubric rewritten to bless /etc, and a Containerfile that
# moves there, both fail.
rubric_wants_prefix="$(grep -oE '/usr/lib/systemd/system/<target>\.wants/' "${RUBRIC}" | head -1)"
rubric_wants_prefix="${rubric_wants_prefix%%<target>*}"
if [[ -z "${rubric_wants_prefix}" ]]; then
  fail "every .wants directory the Containerfile writes sits under the prefix the rubric names" \
    "${RUBRIC} no longer names the /usr/lib/systemd/system/<target>.wants/ layout"
else
  rubric_stray_wants=""
  while IFS= read -r rubric_wants_path; do
    [[ -n "${rubric_wants_path}" ]] || continue
    [[ "${rubric_wants_path}" == "${rubric_wants_prefix}"* ]] ||
      rubric_stray_wants+="${rubric_wants_path} "
  done < <(grep -oE '(/[A-Za-z0-9._-]+)+\.wants' <<<"${rubric_cf_active}" | sort -u)
  if [[ -z "${rubric_stray_wants}" ]]; then
    pass "every .wants directory the Containerfile writes sits under the prefix the rubric names"
  else
    fail "every .wants directory the Containerfile writes sits under the prefix the rubric names" \
      "outside ${rubric_wants_prefix}: ${rubric_stray_wants}"
  fi
fi

rubric_presetall="$(grep -oE 'systemctl preset-all' "${RUBRIC}" | head -1)"
if [[ -z "${rubric_presetall}" ]]; then
  fail "the command the rubric forbids is absent from the Containerfile" \
    "${RUBRIC} no longer forbids systemctl preset-all"
elif grep -Fq -- "${rubric_presetall}" <<<"${rubric_cf_active}"; then
  fail "the command the rubric forbids is absent from the Containerfile" \
    "an active Containerfile line runs ${rubric_presetall}"
else
  pass "the command the rubric forbids is absent from the Containerfile"
fi

# "except the documented mask that must live there" is singular, and it is the
# only /etc exception a reviewer is told to accept. A second mask is a second
# exception nobody agreed to.
assert_equal "the /etc exception the rubric allows is still exactly one masked unit" \
  "$(grep -cE 'systemctl[[:space:]]+mask' <<<"${rubric_cf_active}")" "1"

if grep -qE '^[[:space:]]*#.*systemctl mask' "${CONTAINERFILE}" &&
  grep -qE '^[[:space:]]*#.*/etc/systemd/system/' "${CONTAINERFILE}"; then
  pass "the mask the rubric calls documented is documented where it is written"
else
  fail "the mask the rubric calls documented is documented where it is written" \
    "no Containerfile comment explains the mask and the /etc/systemd/system/ symlink it creates"
fi

# The paths the rubric forbids a bind-mount from targeting are forbidden because
# the directory-restructuring step replaced each of them with a symlink into
# /var, and a failed bind-mount onto a dangling symlink has been observed
# deleting real files from the *host* source directory. Both halves are checked:
# that each path the rubric names is in fact one of the symlinked ones, and that
# nothing targets it.
# shellcheck disable=SC2016  # the backticks are literal Markdown in the document
rubric_dangling="$(grep -oE '`/[a-z/]+`' <<<"$(rubric_bullet 'mount=type=bind')" | tr -d '`' | sort -u)"
rubric_bind_targets="$(grep -oE 'type=bind[^[:space:]]*' <<<"${rubric_cf_active}" |
  grep -oE 'target=[^ ,]+' | cut -d= -f2 | sort -u)"
if [[ -z "${rubric_dangling}" ]]; then
  fail "every path the rubric calls dangling is one the Containerfile symlinks away" \
    "${RUBRIC} no longer names the paths a bind-mount must not target"
  fail "no bind-mount targets a path the rubric calls dangling" \
    "${RUBRIC} no longer names the paths a bind-mount must not target"
else
  rubric_not_symlinked=""
  rubric_bad_targets=""
  while IFS= read -r rubric_path; do
    [[ -n "${rubric_path}" ]] || continue
    grep -qE "ln -sT? [^ ]+ ${rubric_path}([[:space:]]|$)" <<<"${rubric_cf_active}" ||
      rubric_not_symlinked+="${rubric_path} "
    while IFS= read -r rubric_target; do
      [[ -n "${rubric_target}" ]] || continue
      [[ "${rubric_target}" == "${rubric_path}" || "${rubric_target}" == "${rubric_path}/"* ]] &&
        rubric_bad_targets+="${rubric_target} "
    done <<<"${rubric_bind_targets}"
  done <<<"${rubric_dangling}"

  if [[ -z "${rubric_not_symlinked}" ]]; then
    pass "every path the rubric calls dangling is one the Containerfile symlinks away"
  else
    fail "every path the rubric calls dangling is one the Containerfile symlinks away" \
      "no restructuring symlink found for: ${rubric_not_symlinked}"
  fi

  if [[ -z "${rubric_bad_targets}" ]]; then
    pass "no bind-mount targets a path the rubric calls dangling"
  else
    fail "no bind-mount targets a path the rubric calls dangling" \
      "${rubric_bad_targets}"
  fi
fi

# --- 5. Tests and validation --------------------------------------------------

rubric_thresholds="$(grep -oE '\.coverage-thresholds\.json' "${RUBRIC}" | head -1)"
if [[ -z "${rubric_thresholds}" ]]; then
  fail "the coverage-floor file the rubric names exists" \
    "${RUBRIC} no longer names the file whose floors a reviewer is told to check"
  fail "something under tests/ actually reads the coverage-floor file the rubric names" \
    "${RUBRIC} no longer names the file"
else
  if [[ -f "${rubric_thresholds}" ]]; then
    pass "the coverage-floor file the rubric names exists"
  else
    fail "the coverage-floor file the rubric names exists" "${rubric_thresholds} is missing"
  fi

  # A floor nothing reads is not a floor. The rubric tells a reviewer to check
  # that it was raised rather than lowered, which is only a check if some test
  # enforces it.
  #
  # This file is excluded from the search deliberately: the pattern a few lines
  # up spells the filename, so including it would make the assertion satisfied
  # by its own source no matter what the rest of tests/ does.
  rubric_threshold_readers="$(grep -rlF -- "${rubric_thresholds}" tests/ 2>/dev/null |
    grep -vFx 'tests/check-invariants.sh' | tr '\n' ' ')"
  if [[ -n "${rubric_threshold_readers}" ]]; then
    pass "something under tests/ actually reads the coverage-floor file the rubric names"
  else
    fail "something under tests/ actually reads the coverage-floor file the rubric names" \
      "nothing under tests/ mentions ${rubric_thresholds}, so a lowered floor is enforced by nothing"
  fi
fi

# The rubric names the two hand-maintained ShellCheck invocations by name. Both
# names are copies: the Justfile recipe name, and the CI step name.
# shellcheck disable=SC2016  # the backticks are literal Markdown in the document
rubric_lint_recipe="$(grep -oE '`Justfile` `[a-z-]+` recipe' "${RUBRIC}" | awk '{print $2}' | tr -d '`')"
assert_rubric_needle "the Justfile recipe the rubric names still exists" \
  "${rubric_lint_recipe:+${rubric_lint_recipe}:}" \
  "$(grep -E '^[a-z][a-z-]*:' "${JUSTFILE}")" "the Justfile's recipe list"

assert_present "the CI ShellCheck step the rubric names still exists" \
  "${BUILD_WORKFLOW}" '^[[:space:]]*-[[:space:]]*name:[[:space:]]*ShellCheck'

# The glob the rubric tells a reviewer to watch for has to be the repository's
# actual naming convention, or the bullet points at a class with no members.
rubric_test_glob="$(grep -oE 'tests/test-\*\.sh' "${RUBRIC}" | head -1)"
if [[ -n "${rubric_test_glob}" ]] && compgen -G "${rubric_test_glob}" >/dev/null; then
  pass "the test-file glob the rubric names matches files in this repository"
else
  fail "the test-file glob the rubric names matches files in this repository" \
    "rubric glob: '${rubric_test_glob:-none}'"
fi

# --- 7. Checks and threads ----------------------------------------------------

# The rubric hands a reviewer a command to run. A command that is missing, or
# committed without its executable bit, fails at the moment somebody trusts the
# document.
rubric_named_tools="$(grep -oE '\./scripts/[a-z0-9-]+\.sh' "${RUBRIC}" | sort -u)"
if [[ -z "${rubric_named_tools}" ]]; then
  fail "every script the rubric tells a reviewer to run exists and is executable" \
    "${RUBRIC} no longer names the review-state script"
  fail "the ci-cd.md section the rubric hands off to still documents that script" \
    "${RUBRIC} no longer names the review-state script"
else
  rubric_tool_problems=""
  rubric_tool_undocumented=""
  while IFS= read -r rubric_tool; do
    [[ -n "${rubric_tool}" ]] || continue
    if [[ ! -f "${rubric_tool}" ]]; then
      rubric_tool_problems+="${rubric_tool} (missing) "
    elif [[ ! -x "${rubric_tool}" ]]; then
      rubric_tool_problems+="${rubric_tool} (not executable) "
    fi
    grep -Fq -- "${rubric_tool#./}" "docs/ci-cd.md" ||
      rubric_tool_undocumented+="${rubric_tool} "
  done <<<"${rubric_named_tools}"

  if [[ -z "${rubric_tool_problems}" ]]; then
    pass "every script the rubric tells a reviewer to run exists and is executable"
  else
    fail "every script the rubric tells a reviewer to run exists and is executable" \
      "${rubric_tool_problems}"
  fi

  if [[ -z "${rubric_tool_undocumented}" ]]; then
    pass "the ci-cd.md section the rubric hands off to still documents that script"
  else
    fail "the ci-cd.md section the rubric hands off to still documents that script" \
      "not mentioned in docs/ci-cd.md: ${rubric_tool_undocumented}"
  fi
fi

# --- Merging ------------------------------------------------------------------

# "Renovate automerges most dependency updates once the build is green, with
# deliberate carve-outs (notably major bootc bumps). Do not broaden that scope
# or remove a carve-out." That is the one paragraph in the rubric that describes
# a configuration file rather than a diff, so it is the one that can be
# contradicted by a merged PR without anybody editing the rubric.
rubric_merge_section="$(awk '/^## Merging/ { grab = 1; next } grab' "${RUBRIC}")"
# shellcheck disable=SC2016  # the backticks are literal Markdown in the document
rubric_carve_name="$(grep -oE 'major `[a-z][a-z0-9-]*` bumps' <<<"${rubric_merge_section}" |
  awk '{print $2}' | tr -d '`')"

if ! command -v jq >/dev/null 2>&1; then
  fail "renovate.json still automerges updates, as the rubric's merging section says" \
    "jq is not on PATH, so renovate.json could not be read"
  fail "renovate.json still carries the major carve-out the rubric names" \
    "jq is not on PATH, so renovate.json could not be read"
  fail "the carve-out names the package the rubric names" \
    "jq is not on PATH, so renovate.json could not be read"
elif ! jq -e . "renovate.json" >/dev/null 2>&1; then
  fail "renovate.json still automerges updates, as the rubric's merging section says" \
    "renovate.json is not valid JSON"
  fail "renovate.json still carries the major carve-out the rubric names" \
    "renovate.json is not valid JSON"
  fail "the carve-out names the package the rubric names" \
    "renovate.json is not valid JSON"
else
  rubric_automerging="$(jq -r '[.packageRules[]? | select(.automerge == true)] | length' "renovate.json")"
  if ((rubric_automerging > 0)); then
    pass "renovate.json still automerges updates, as the rubric's merging section says"
  else
    fail "renovate.json still automerges updates, as the rubric's merging section says" \
      "no packageRule sets automerge: true, so the paragraph describes a policy that is gone"
  fi

  # The carve-out, read as the property rather than as a rule at a fixed index:
  # a rule that refuses automerge for the major update type.
  rubric_carved_packages="$(jq -r '
    [.packageRules[]?
     | select(.automerge == false)
     | select((.matchUpdateTypes // []) | index("major"))
     | (.matchPackageNames // [])[]] | join(" ")' "renovate.json")"
  if [[ -n "${rubric_carved_packages}" ]]; then
    pass "renovate.json still carries the major carve-out the rubric names"
  else
    fail "renovate.json still carries the major carve-out the rubric names" \
      "no packageRule refuses automerge for matchUpdateTypes [major]"
  fi

  if [[ -z "${rubric_carve_name}" ]]; then
    fail "the carve-out names the package the rubric names" \
      "${RUBRIC}'s merging section no longer names which major bumps are carved out"
  elif grep -Fq -- "${rubric_carve_name}" <<<"${rubric_carved_packages}"; then
    pass "the carve-out names the package the rubric names"
  else
    fail "the carve-out names the package the rubric names" \
      "the rubric says '${rubric_carve_name}', the carve-out covers: ${rubric_carved_packages:-nothing}"
  fi
fi

fi


# ---------------------------------------------------------------------------
group "Customizations inventory (docs/customizations.md: 'This repo already includes the following opinionated changes')"

# docs/customizations.md is the answer to "what did this image change, and why
# does it behave differently from stock Arch?". Every bullet in it is a hand
# copy of one of the package lists or of a Containerfile step. Nothing read
# it: its only appearance under tests/ was the Vendored Flathub group far
# above, which borrows a single sentence about the remote being vendored.
#
# Two directions drift here, and they fail differently:
#
#   - A package the document names that nothing in the tree installs sends a
#     reader looking for something the image does not have. `xfce4-terminal`
#     was exactly that shape: it is installed, but only as a member of the
#     `xfce4` group, and no file in this tree said where it came from.
#   - A flavor tag that no longer matches the list the package lives in is
#     worse than no tag at all, because a tag reads as verified. The document
#     states its own rule in the opening paragraph -- the flavors share
#     everything except where a flavor is called out -- so an untagged package
#     belongs in packages-base.txt or in every desktop list, and a tagged one
#     belongs in that flavor's list and no other desktop's.
#
# The needles are read out of the document rather than restated here. A bullet
# that renames, re-tags or deletes a package changes what these checks compare,
# which is the property that makes this a join and not a second copy.
#
# What is deliberately not asserted: whether a package is installed as an Arch
# *group* rather than as a package (`xfce4`, `plasma-meta`), and what a group
# or meta-package pulls in. That is a property of the Arch repositories, not of
# this tree, and resolving it needs a network and a pacman database. Where the
# document leans on it, it now says so with a `via \`<package>\`` clause, and
# the clause is what these checks accept in place of an install.

CUSTOM_DOC="docs/customizations.md"
PACKAGES_BASE="packages-base.txt"

if [[ ! -f "${CUSTOM_DOC}" ]]; then
  fail "${CUSTOM_DOC} exists" "the customizations document is gone"
else

# The bullets of the "Current Customizations" section, each folded onto one
# line: the document wraps, and a claim that spans two lines is still one
# claim. The Upstream Compatibility section below it is prose about the
# bootstrapping work rather than an inventory, and is asserted separately at
# the end of this group.
custom_bullets="$(awk '
  /^## Current Customizations In This Repo$/ { inside = 1; next }
  /^## / { inside = 0 }
  !inside { next }
  /^- / { if (bullet != "") print bullet; bullet = $0; next }
  /^[[:space:]]+[^[:space:]]/ { if (bullet != "") { sub(/^[[:space:]]+/, " "); bullet = bullet $0 }; next }
  { if (bullet != "") { print bullet; bullet = "" } }
  END { if (bullet != "") print bullet }
' "${CUSTOM_DOC}")"

custom_bullet_count="$(grep -c '^- ' <<<"${custom_bullets}" || true)"
if ((custom_bullet_count >= 20)); then
  pass "the customizations inventory still reads as a bulleted list (${custom_bullet_count} bullets)"
else
  fail "the customizations inventory still reads as a bulleted list" \
    "found ${custom_bullet_count} bullet(s) under 'Current Customizations In This Repo'; the checks below read their contents, so a rewrite that drops the list silently stops asserting anything"
fi

# Every backticked name in those bullets, paired with the flavor the document
# attributes it to.
#
# A backticked desktop flavor (`kde`, `xfce`, `gnome`) directly after an opening parenthesis is a flavor
# tag, not a package. A tag covers the clause it closes: every name back to
# the previous tag, or to a semicolon, or to the start of the bullet. So in
#
#   `distrobox`, `flatpak`, and `firefox` installed; `konsole` (`kde`) or
#   `xfce4-terminal` (`xfce`, ...)
#
# the `kde` tag reaches back only as far as the semicolon and covers `konsole`
# alone, and in "`kde-applications-meta`/`plasma-meta` (`kde`), or the
# `xfce4`/`xfce4-goodies` groups plus ... (`xfce`)" each tag covers the pair
# of names in its own clause. A name no tag covers is untagged and therefore
# shared, whatever the rest of the bullet says: the document's rule is that
# the flavors share everything except where a flavor is called out, and a tag
# on a different clause is not a call-out for this one. That is what keeps
# `firefox` checked against every desktop list, and keeps `distrobox` from
# borrowing whichever tag happens to sit later in the same bullet. A name
# introduced by "via" is the package or group the document says provides the
# name before it, and is what the install check below accepts in place of an
# install.
#
custom_claims="$(awk -v desktops=" ${DESKTOP_FLAVORS} " '
  {
    n = 0
    rest = $0
    while (match(rest, /`[^`]+`/)) {
      n++
      befores[n] = substr(rest, 1, RSTART - 1)
      spans[n] = substr(rest, RSTART + 1, RLENGTH - 2)
      rest = substr(rest, RSTART + RLENGTH)
      if (n > 1) afters[n - 1] = befores[n]
    }
    afters[n] = rest
    for (i = 1; i <= n; i++) {
      provider_of[i] = ""
      is_marker[i] = (index(desktops, " " spans[i] " ") > 0 && befores[i] ~ /\($/)
      is_provider[i] = (befores[i] ~ /via( the)? $/)
    }
    # Three things a bullet can be doing with a name, and they want opposite
    # assertions: claiming the image has it, claiming the image does not, or
    # naming it in passing to say where something else comes from. The middle
    # one is why `nano` and `base-devel` are in the document at all; the last
    # is the aside about what the upstream `base` package does not ship, which
    # is a claim about Arch rather than about this image.
    for (i = 1; i <= n; i++) {
      role[i] = "claim"
      if (afters[i] ~ /^ is \*\*not\*\* shipped/ || afters[i] ~ /^ removed from the image/) role[i] = "absent"
      else if (befores[i] ~ /not shipped by [^`]*$/) role[i] = "mention"
      else if (i > 1 && role[i - 1] == "mention" && befores[i] ~ /^[\/,[:space:]]*(and |or )?$/) role[i] = "mention"
    }
    # A "via" clause backs the name it follows, not every name in the bullet:
    # walking back from the clause to the nearest name before it is what keeps
    # `konsole` from borrowing the `xfce4` group that stands behind
    # `xfce4-terminal` two words later.
    for (j = 1; j <= n; j++) {
      if (!is_provider[j]) continue
      for (i = j - 1; i >= 1; i--) {
        if (is_marker[i] || is_provider[i]) continue
        if (spans[i] ~ /^[^A-Za-z]/ || spans[i] ~ / /) continue
        provider_of[i] = spans[j]
        break
      }
    }
    for (i = 1; i <= n; i++) {
      if (is_marker[i] || is_provider[i]) continue
      # Walk forward to the tag that closes this clause. afters[k] is the text
      # between name k and name k + 1, so a semicolon in it ends the clause
      # before any tag is reached, and the name stays shared.
      flavor = "untagged"
      for (k = i; k < n; k++) {
        if (afters[k] ~ /;/) break
        if (is_marker[k + 1]) { flavor = spans[k + 1]; break }
      }
      # A literal dash stands in for "no via clause": consecutive tabs are one
      # delimiter to `read`, so an empty field here would shift `role` into
      # `provider` and silently drop every role distinction below.
      printf "%s\t%s\t%s\t%s\n", spans[i], flavor, (provider_of[i] == "" ? "-" : provider_of[i]), role[i]
    }
    delete spans; delete befores; delete afters; delete is_marker; delete is_provider
    delete provider_of; delete role
  }
' <<<"${custom_bullets}")"

# A package name, as opposed to a unit name, a path, a size expression or a
# command line: one word, no glob, and not a systemd unit. Case is folded
# because the document writes NetworkManager the way the project spells it and
# the package list writes it the way pacman does.
package_shaped() {
  local token="$1"
  [[ "${token}" =~ ^[A-Za-z][A-Za-z0-9@._+-]*$ ]] || return 1
  [[ "${token}" =~ \.(service|socket|slice|target|timer|conf|cfg|json|txt|md|sh)$ ]] && return 1
  return 0
}

# Same shape as assert_present, for the same reason: `grep -v ... | grep -q`
# under `set -o pipefail` fails at random when the second grep exits on its
# first match and the first takes SIGPIPE. The uncommented lines are captured
# once and the match runs against the variable, so there is no pipeline.
packages_in() {
  local file="$1" token="$2"
  [[ -f "${file}" ]] || return 1
  local active
  active="$(grep -vE '^[[:space:]]*#|^[[:space:]]*$' "${file}")"
  grep -qxF -- "${token}" <<<"${active}"
}

# The active (non-comment) lines of the Containerfile and Justfile, read once
# for the loop below rather than re-read and re-piped per package.
custom_containerfile_active="$(grep -vE '^[[:space:]]*#' "${CONTAINERFILE}")"
custom_justfile_active="$(grep -vE '^[[:space:]]*#' "${JUSTFILE}")"

custom_uninstalled=""
custom_mistagged=""
custom_shipped_anyway=""
custom_checked=0
while IFS=$'\t' read -r token flavor provider role; do
  [[ -n "${token}" ]] || continue
  package_shaped "${token}" || continue
  [[ "${role}" == "mention" ]] && continue
  token="${token,,}"
  custom_checked=$((custom_checked + 1))

  # `where` is the desktop lists that install it, `missing` the ones that do not.
  in_base=0
  where=""
  missing=""
  packages_in "${PACKAGES_BASE}" "${token}" && in_base=1
  for custom_flavor in ${DESKTOP_FLAVORS}; do
    if packages_in "packages-${custom_flavor}.txt" "${token}"; then
      where+="${custom_flavor},"
    else
      missing+="${custom_flavor},"
    fi
  done

  # A bullet that exists to say a package is *not* in the image inverts both
  # checks: `nano` and `base-devel` are named there precisely because they are
  # absent, so finding them installed is the failure.
  if [[ "${role}" == "absent" ]]; then
    [[ "${in_base}" == 0 && -z "${where}" ]] || custom_shipped_anyway+="${token} "
    continue
  fi

  if [[ "${in_base}" == 0 && -z "${where}" ]]; then
    # Not installed by name. The tree may still account for it: the
    # Containerfile installs or removes it as part of a step (bootc's build
    # dependencies, `nano`), the Justfile names it (the build recipes), or the
    # document itself names the group or meta-package it arrives in.
    accounted=0
    grep -qwF -- "${token}" <<<"${custom_containerfile_active}" && accounted=1
    grep -qwF -- "${token}" <<<"${custom_justfile_active}" && accounted=1
    if [[ -n "${provider}" && "${provider}" != "-" ]]; then
      for list in packages-*.txt; do
        packages_in "${list}" "${provider}" && accounted=1
      done
    fi
    ((accounted == 1)) || custom_uninstalled+="${token}(doc:${flavor}) "
    continue
  fi

  custom_lists="${where}"
  ((in_base == 1)) && custom_lists="base,${where}"
  if [[ "${flavor}" == "untagged" ]]; then
    # Untagged means every flavor gets it: from the base list, or from each
    # desktop list. Name the desktop list it is missing from, since that is
    # the list the reader has to look in.
    [[ "${in_base}" == 1 || -z "${missing}" ]] ||
      custom_mistagged+="${token}(doc:untagged,lists:${custom_lists%,},missing:${missing%,}) "
  elif [[ "${where}" != "${flavor}," ]]; then
    custom_mistagged+="${token}(doc:${flavor},lists:${custom_lists%,}) "
  fi
done <<<"${custom_claims}"

if ((custom_checked >= 40)); then
  pass "the inventory still names packages for these checks to read (${custom_checked})"
else
  fail "the inventory still names packages for these checks to read" \
    "only ${custom_checked} package name(s) were found in ${CUSTOM_DOC}; the two checks below have nothing to compare"
fi

if [[ -z "${custom_uninstalled}" ]]; then
  pass "every package ${CUSTOM_DOC} names is installed by this tree, or the document names what provides it"
else
  fail "every package ${CUSTOM_DOC} names is installed by this tree, or the document names what provides it" \
    "no package list, Containerfile step or Justfile recipe names: ${custom_uninstalled}"
fi

if [[ -z "${custom_shipped_anyway}" ]]; then
  pass "every package ${CUSTOM_DOC} says is not in the image is in no package list"
else
  fail "every package ${CUSTOM_DOC} says is not in the image is in no package list" \
    "a package list installs: ${custom_shipped_anyway}"
fi

if [[ -z "${custom_mistagged}" ]]; then
  pass "every flavor tag in ${CUSTOM_DOC} matches the list the package is in"
else
  fail "every flavor tag in ${CUSTOM_DOC} matches the list the package is in" \
    "the document's opening paragraph says the flavors share everything except where a flavor is called out: ${custom_mistagged}"
fi

# The tags the document uses are the flavors this repo actually builds. A
# desktop flavor added to the Containerfile and never mentioned here
# leaves the inventory describing an image nobody builds any more.
custom_flavor_pattern="(${DESKTOP_FLAVORS// /|})"
custom_doc_flavors="$(grep -oE "\(\`${custom_flavor_pattern}\`" <<<"${custom_bullets}" | tr -d '(`' | sort -u | tr '\n' ' ')"
custom_tree_flavors="${DESKTOP_FLAVORS} "
assert_equal "the flavor tags ${CUSTOM_DOC} uses name exactly the desktop flavors the Containerfile builds" \
  "${custom_doc_flavors}" "${custom_tree_flavors}"

# "sharing everything below except where a flavor is called out", read against
# the enablement symlinks: the desktop stages must switch on the same units.
# A unit enabled in one stage and not another is a difference the document
# does not record, whichever way round it is.
#
# The one difference it does record is the first bullet -- a graphical login
# per flavor -- so each stage's display manager is taken out of the comparison
# and checked on its own terms below. The display manager is identified by the
# alias the stage materializes rather than by name, so renaming one does not
# quietly grow the exception.
#
custom_stage_display_manager() {
  local stage="$1"
  awk -v stage="${stage}" '
    $0 ~ "^FROM base-core AS " stage "$" { inside = 1; next }
    /^FROM / { inside = 0 }
    inside && /\/display-manager\.service/ {
      if (match($0, /system\/[A-Za-z0-9@._-]+ \/usr\/lib\/systemd\/system\/display-manager\.service/)) {
        split(substr($0, RSTART, RLENGTH), parts, " ")
        sub(/.*\//, "", parts[1])
        print parts[1]
      }
    }
  ' "${CONTAINERFILE}" | sort -u | tr '\n' ' '
}

custom_stage_units() {
  local stage="$1"
  local display_manager="$2"
  awk -v stage="${stage}" '
    $0 ~ "^FROM base-core AS " stage "$" { inside = 1; next }
    /^FROM / { inside = 0 }
    inside && /\.wants\// {
      while (match($0, /\.wants\/[A-Za-z0-9@._-]+/)) {
        unit = substr($0, RSTART + 7, RLENGTH - 7)
        print unit
        $0 = substr($0, RSTART + RLENGTH)
      }
    }
  ' "${CONTAINERFILE}" | grep -vxF "${display_manager}" | sort -u | tr '\n' ' '
}

declare -A custom_dm=()
for custom_flavor in ${DESKTOP_FLAVORS}; do
  custom_dm["${custom_flavor}"]="$(custom_stage_display_manager "${custom_flavor}" | sed 's/ $//')"
done

for custom_flavor in ${DESKTOP_FLAVORS}; do
  [[ "${custom_flavor}" != "kde" ]] || continue
  assert_equal "the ${custom_flavor} stage enables the same units as kde apart from the graphical login, as ${CUSTOM_DOC} says they share everything untagged" \
    "$(custom_stage_units "${custom_flavor}" "${custom_dm[${custom_flavor}]}")" \
    "$(custom_stage_units kde "${custom_dm[kde]:-}")"
done

# The first bullet is the exception, and it is an exception in every stage:
# each desktop flavor has exactly one display manager, and they are different
# ones. A stage that lost its display manager, or gained a second, would pass
# the comparison above by symmetry alone.
for custom_flavor in ${DESKTOP_FLAVORS}; do
  custom_flavor_dm="${custom_dm[${custom_flavor}]}"
  if [[ "${custom_flavor_dm}" =~ ^[A-Za-z0-9@._-]+$ ]]; then
    pass "the ${custom_flavor} stage installs exactly one graphical login (${custom_flavor_dm}), as ${CUSTOM_DOC}'s first bullet says"
  else
    fail "the ${custom_flavor} stage installs exactly one graphical login, as ${CUSTOM_DOC}'s first bullet says" \
      "the stage aliases display-manager.service to: ${custom_flavor_dm:-nothing}"
  fi
done
# The carve-out above is only legitimate while the document still records the
# difference. A bullet that loses its per-flavor tags turns a documented
# difference into an undocumented one, and the comparison would go on
# excusing it.
custom_login_bullet="$(grep -i '^- Graphical login' <<<"${custom_bullets}")"
custom_login_tags="$(grep -oE "\(\`${custom_flavor_pattern}\`\)" <<<"${custom_login_bullet}" | tr -d '()`' | sort -u | tr '\n' ' ')"
assert_equal "${CUSTOM_DOC} still calls out a graphical login for each flavor, which is the difference the comparison above excuses" \
  "${custom_login_tags}" "${custom_tree_flavors}"

custom_dm_shared="$(printf '%s\n' "${custom_dm[@]}" | sort | uniq -d | tr '\n' ' ')"
if [[ -z "${custom_dm_shared}" ]]; then
  pass "the flavors log in through different display managers, which is why ${CUSTOM_DOC} tags that bullet per flavor"
else
  fail "the flavors log in through different display managers, which is why ${CUSTOM_DOC} tags that bullet per flavor" \
    "more than one stage aliases display-manager.service to '${custom_dm_shared% }'"
fi

# "Root has a default password (`changeme`)": the word in the document is the
# word the Containerfile sets. The expiry and the sshd drop-in are asserted in
# the Root-login group above; what is new here is that this second hand copy of
# the password still matches.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_password="$(grep -oE 'default password \(`[^`]+`\)' "${CUSTOM_DOC}" |
  sed -e 's/.*(`//' -e 's/`)$//')"
custom_tree_password="$(grep -oE "echo '[a-z]+:[^']+' \| chpasswd" "${CONTAINERFILE}" |
  sed -e "s/.*://" -e "s/' | chpasswd//")"
assert_equal "the default root password ${CUSTOM_DOC} quotes is the one the Containerfile sets" \
  "${custom_doc_password}" "${custom_tree_password}"

# "reachable only from a physical console -- SSH (`PermitRootLogin ...`)": the
# setting the document quotes is the setting the drop-in writes, verbatim.
custom_doc_sshd="$(grep -oE 'PermitRootLogin [a-z-]+' "${CUSTOM_DOC}" | sort -u | tr '\n' ' ')"
custom_tree_sshd="$(grep -oE 'PermitRootLogin [a-z-]+' "${CONTAINERFILE}" | sort -u | tr '\n' ' ')"
assert_equal "the sshd setting ${CUSTOM_DOC} quotes is the one the Containerfile writes" \
  "${custom_doc_sshd}" "${custom_tree_sshd}"

# "`nano` removed from the image": removed by name, and absent from every list
# that would put it back.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_removed="$(grep -oE '`[a-z0-9-]+` removed from the image' "${CUSTOM_DOC}" | tr -d '`' | awk '{print $1}')"
if [[ -z "${custom_doc_removed}" ]]; then
  fail "${CUSTOM_DOC} still records which package is removed from the image" \
    "no '\`<package>\` removed from the image' bullet found, so the two checks below have no needle"
else
  assert_present "the package ${CUSTOM_DOC} says is removed is removed by name" \
    "${CONTAINERFILE}" "pacman -Rns[^&]*\b${custom_doc_removed}\b"
  custom_listed_in=""
  for list in packages-*.txt; do
    packages_in "${list}" "${custom_doc_removed}" && custom_listed_in+="${list} "
  done
  if [[ -n "${custom_listed_in}" ]]; then
    fail "the package ${CUSTOM_DOC} says is removed is in no package list" \
      "${custom_doc_removed} is listed for installation in ${custom_listed_in% }, so the removal and the list disagree"
  else
    pass "the package ${CUSTOM_DOC} says is removed is in no package list"
  fi
fi

# "`base-devel` is **not** shipped in the final image": nothing installs it,
# in any list or in any active Containerfile line. The Containerfile carries a
# commented-out recipe for an AUR build that does install it, which is why the
# active-line form matters here.
assert_absent "no active Containerfile line installs base-devel" \
  "${CONTAINERFILE}" 'pacman -S[^|&]*base-devel'
custom_listed_in=""
for list in packages-*.txt; do
  packages_in "${list}" "base-devel" && custom_listed_in+="${list} "
done
if [[ -n "${custom_listed_in}" ]]; then
  fail "base-devel is in no package list, as ${CUSTOM_DOC} says" \
    "installed by ${custom_listed_in% }, so the final image ships it"
else
  pass "base-devel is in no package list, as ${CUSTOM_DOC} says"
fi

# "only `rust make go-md2man elfutils` are installed for that and removed again
# by name in the same layer": both halves, read as the set the document names.
custom_active_containerfile="$(grep -vE '^[[:space:]]*#' "${CONTAINERFILE}")"
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_builddeps="$(grep -oE '`rust[^`]*`' "${CUSTOM_DOC}" | tr -d '`' | tr ' ' '\n' | sort -u | tr '\n' ' ')"
custom_installed_builddeps="$(grep -oE 'pacman -S --needed --asdeps --noconfirm [a-z0-9 -]+' <<<"${custom_active_containerfile}" |
  sed 's/pacman -S --needed --asdeps --noconfirm //' | tr ' ' '\n' | grep -v '^$' | sort -u | tr '\n' ' ')"
custom_removed_builddeps="$(grep -oE 'pacman -Rns --noconfirm [a-z0-9 -]+' <<<"${custom_active_containerfile}" |
  sed 's/pacman -Rns --noconfirm //' | tr ' ' '\n' | grep -v '^$' | grep -vxF "${custom_doc_removed:-nano}" |
  sort -u | tr '\n' ' ')"
assert_equal "the build dependencies ${CUSTOM_DOC} names are the ones installed for the bootc build" \
  "${custom_installed_builddeps}" "${custom_doc_builddeps}"
assert_equal "the same set is removed again by name" \
  "${custom_removed_builddeps}" "${custom_doc_builddeps}"

# "zram swap enabled by default (zstd-compressed, sized `min(RAM/2, 4GiB)`)":
# the size expression the document quotes is the one the generator drop-in
# sets, compared with whitespace and unit spelling normalized -- 4GiB there,
# 4096 (MiB) in the config, which is the same number in the units each side
# uses.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_zram="$(grep -oE 'sized `min\([^`]+\)`' "${CUSTOM_DOC}" |
  sed -e 's/.*`min(//' -e 's/)`$//' -e 's/[[:space:]]//g' -e 's|RAM/2|ram/2|' -e 's/4GiB/4096/')"
custom_tree_zram="$(grep -oE 'zram-size = min\([^)]*\)' "${CONTAINERFILE}" |
  sed -e 's/.*min(//' -e 's/)$//' -e 's/[[:space:]]//g')"
assert_equal "the zram size ${CUSTOM_DOC} quotes is the one the generator drop-in sets" \
  "${custom_tree_zram}" "${custom_doc_zram}"
assert_present "zram is compressed with the algorithm ${CUSTOM_DOC} names" \
  "${CONTAINERFILE}" "compression-algorithm = $(grep -oE '[a-z0-9]+-compressed' "${CUSTOM_DOC}" | head -n 1 | sed 's/-compressed//')"

# "`systemd-oomd` tuned with drop-ins (`-.slice`, `user@.service`)": a drop-in
# for each unit the document names, under /usr/lib so a package upgrade cannot
# drop it.
while IFS= read -r custom_oomd_unit; do
  [[ -n "${custom_oomd_unit}" ]] || continue
  assert_present "the ${custom_oomd_unit} drop-in ${CUSTOM_DOC} names is written under /usr/lib" \
    "${CONTAINERFILE}" "/usr/lib/systemd/system/${custom_oomd_unit}\.d/"
done < <(grep -oE 'drop-ins \(`[^)]+\)' "${CUSTOM_DOC}" | tr -d '()`' | sed 's/drop-ins //' | tr ',' '\n' | tr -d ' ')

# "`systemd-networkd-wait-online.service` disabled to avoid startup delays".
#
# The Containerfile masks it, and says in the same breath why: the unit has no
# enablement symlink of its own, so `systemctl disable` against it exits 0 and
# changes nothing. The document's word for that is "disabled", which is what a
# reader wants to know; the check is that the tree still does the thing that
# actually works, and that nobody has since replaced the mask with the no-op
# the Containerfile's comment warns about.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_disabled="$(grep -oE '`systemd-networkd-wait-online\.service` disabled' "${CUSTOM_DOC}" |
  tr -d '`' | awk '{print $1}')"
if [[ -z "${custom_doc_disabled}" ]]; then
  fail "${CUSTOM_DOC} still records which unit is disabled for startup time" \
    "no 'systemd-networkd-wait-online.service disabled' bullet found"
else
  assert_present "the unit ${CUSTOM_DOC} says is disabled is masked, which is what stops it" \
    "${CONTAINERFILE}" "systemctl mask ${custom_doc_disabled}"
  assert_absent "it is not merely disabled, which the Containerfile records as a no-op for this unit" \
    "${CONTAINERFILE}" "systemctl disable[^&]*${custom_doc_disabled}"
fi

# "Printing stack installed and enabled, socket-activated via `cups.socket`":
# the unit the document names is what each desktop stage enables, and the
# service it is deliberately not is enabled nowhere.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_cups="$(grep -oE 'socket-activated via `[a-z.]+`' "${CUSTOM_DOC}" | tr -d '`' | awk '{print $3}')"
if [[ -z "${custom_doc_cups}" ]]; then
  fail "${CUSTOM_DOC} still records which unit socket-activates printing" \
    "no 'socket-activated via \`<unit>\`' clause found"
else
  for custom_flavor in ${DESKTOP_FLAVORS}; do
    custom_flavor_dm="${custom_dm[${custom_flavor}]}"
    if grep -qF "${custom_doc_cups}" <<<"$(custom_stage_units "${custom_flavor}" "${custom_flavor_dm}")"; then
      pass "the ${custom_flavor} stage enables the ${custom_doc_cups} the document names"
    else
      fail "the ${custom_flavor} stage enables the ${custom_doc_cups} the document names" \
        "no .wants symlink for ${custom_doc_cups} in the ${custom_flavor} stage"
    fi
  done
  assert_absent "cups.service is never enabled, only the socket the document names" \
    "${CONTAINERFILE}" 'wants/cups\.service'
fi

# The services the document says are "installed and enabled" for every flavor.
# The package name and the unit name differ for two of these (bluez ships
# bluetooth.service, avahi ships avahi-daemon.service), so the pairing is
# spelled out rather than derived -- but each unit is checked in every desktop
# stage, so a service switched on for one desktop only still fails.
for custom_unit in power-profiles-daemon.service bluetooth.service avahi-daemon.service; do
  custom_missing=""
  for custom_flavor in ${DESKTOP_FLAVORS}; do
    custom_flavor_dm="${custom_dm[${custom_flavor}]}"
    grep -qF "${custom_unit}" <<<"$(custom_stage_units "${custom_flavor}" "${custom_flavor_dm}")" ||
      custom_missing+="${custom_flavor} "
  done
  if [[ -z "${custom_missing}" ]]; then
    pass "${custom_unit} is enabled in every desktop stage, as ${CUSTOM_DOC} says"
  else
    fail "${custom_unit} is enabled in every desktop stage, as ${CUSTOM_DOC} says" \
      "no enablement symlink in: ${custom_missing}"
  fi
done

# "Network discovery / mDNS configured and enabled (`avahi`, `nss-mdns`)":
# nss-mdns is a resolver plugin, so installing it does nothing until
# nsswitch.conf names it, ahead of `resolve`, which ends the lookup whenever
# systemd-resolved is running. That edit is the "configured" half of the bullet,
# and each desktop stage makes its own, so each stage's sed expression is run
# here on the hosts line Arch's filesystem package ships.
for custom_flavor in ${DESKTOP_FLAVORS}; do
  custom_hosts_edit="$(stage_instructions "${custom_flavor}" |
    sed -n "s|^RUN sed -i '\([^']*\)' /etc/nsswitch\.conf && .*|\1|p")"
  assert_equal "the ${custom_flavor} stage makes nsswitch.conf look up mDNS names before systemd-resolved" \
    "$(sed "${custom_hosts_edit}" <<<'hosts: mymachines resolve [!UNAVAIL=return] files myhostname dns')" \
    'hosts: mymachines mdns_minimal [NOTFOUND=return] resolve [!UNAVAIL=return] files myhostname dns'
done

# "`NetworkManager` installed and enabled for first-boot DHCP" and "`firewalld`
# installed and enabled": both are base-stage units, so neither appears in the
# per-flavor sets above.
for custom_unit in NetworkManager.service firewalld.service; do
  assert_present "${custom_unit} is enabled, as ${CUSTOM_DOC} says" \
    "${CONTAINERFILE}" "multi-user\.target\.wants/${custom_unit}"
done

# "`cloud-init` installed and enabled, pinned to the NoCloud datasource": the
# datasource the document names is the one the pin sets, and the target is
# actually switched on.
custom_doc_datasource="$(grep -oE 'pinned to the [A-Za-z]+ datasource' "${CUSTOM_DOC}" | awk '{print $4}')"
assert_present "cloud-init is pinned to the datasource ${CUSTOM_DOC} names" \
  "${CONTAINERFILE}" "datasource_list: \[ ${custom_doc_datasource} \]"
assert_present "cloud-init.target is enabled, as ${CUSTOM_DOC} says" \
  "${CONTAINERFILE}" 'multi-user\.target\.wants/cloud-init\.target'

# "`qemu-guest-agent` installed for host-driven VM access (udev-activated only
# when run under QEMU/libvirt)": "udev-activated only" is a claim about what is
# *not* there. Force-enabling it restart-loops on bare metal, which is the
# failure the bullet exists to prevent.
assert_absent "qemu-guest-agent is enabled by no .wants symlink, as ${CUSTOM_DOC} says it is udev-activated" \
  "${CONTAINERFILE}" 'wants/qemu-guest-agent\.service'

# "`sudo` installed, with `wheel` group members granted password-prompted sudo
# via `/etc/sudoers.d/10-wheel`": the path the document names, and the
# "password-prompted" half, which is one NOPASSWD away from being false.
custom_doc_sudoers="$(grep -oE '/etc/sudoers\.d/[0-9a-z-]+' "${CUSTOM_DOC}" | sort -u | head -n 1)"
assert_present "the sudoers drop-in ${CUSTOM_DOC} names is the one the Containerfile writes" \
  "${CONTAINERFILE}" "> ${custom_doc_sudoers}"
assert_present "that drop-in is installed 0440, so visudo and sudo will read it" \
  "${CONTAINERFILE}" "chmod 0440 ${custom_doc_sudoers}"
assert_absent "wheel sudo still prompts for a password, as ${CUSTOM_DOC} says" \
  "${CONTAINERFILE}" 'NOPASSWD'

# "Container images pulled from this repo's own published repositories
# (`ghcr.io/danathar/arch-bootc-base`, ...) require a valid cosign signature":
# the repositories the document names are the ones policy.json protects. The
# signature chain itself is asserted in its own group above; what is checked
# here is that the document names the same set.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_signed="$(grep -E 'require a valid cosign signature' "${CUSTOM_DOC}" |
  grep -oE '`ghcr\.io/[a-z0-9._/-]+`' | tr -d '`' | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
if command -v jq >/dev/null 2>&1 && jq -e . "${POLICY}" >/dev/null 2>&1; then
  assert_equal "the repositories ${CUSTOM_DOC} says are signature-gated are the ones policy.json gates" \
    "${custom_doc_signed}" \
    "$(jq -r '.transports.docker | keys[]' "${POLICY}" | LC_ALL=C sort -u | tr '\n' ' ' | sed 's/ $//')"
else
  fail "the repositories ${CUSTOM_DOC} says are signature-gated are the ones policy.json gates" \
    "jq is not on PATH or ${POLICY} is not valid JSON"
fi

# "Local `just build-containerfile` / `build-base` / `build-xfce` /
# `build-gnome` (aliases for `just build-flavor kde/base/xfce/gnome`) use
# `--security-opt label=disable`": the aliases the document pairs with flavors,
# in the order it pairs them, and the flag it quotes.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_recipes="$(grep -oE 'Local `just [a-z-]+`[^(]*\(aliases for `just build-flavor [a-z/]+`\)' "${CUSTOM_DOC}")"
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_alias_names="$(grep -oE '`(just )?build-[a-z-]+`' <<<"${custom_doc_recipes}" |
  tr -d '`' | sed -e 's/^just //' | grep -vxF 'build-flavor')"
custom_alias_flavors="$(grep -oE 'build-flavor [a-z/]+' <<<"${custom_doc_recipes}" |
  sed 's/build-flavor //' | tr '/' '\n')"
if [[ -z "${custom_alias_names}" || -z "${custom_alias_flavors}" ]]; then
  fail "${CUSTOM_DOC} still pairs each local build alias with the flavor it builds" \
    "the 'aliases for \`just build-flavor ...\`' bullet no longer parses, so the checks below have no needles"
else
  custom_alias_index=0
  mapfile -t custom_alias_flavor_list <<<"${custom_alias_flavors}"
  while IFS= read -r custom_alias; do
    [[ -n "${custom_alias}" ]] || continue
    custom_alias_flavor="${custom_alias_flavor_list[${custom_alias_index}]:-}"
    custom_alias_index=$((custom_alias_index + 1))
    assert_present "\`just ${custom_alias}\` builds the ${custom_alias_flavor} flavor ${CUSTOM_DOC} pairs it with" \
      "${JUSTFILE}" "^${custom_alias} .*\(build-flavor \"${custom_alias_flavor}\""
  done <<<"${custom_alias_names}"
fi
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_build_flag="$(grep -oE '`--security-opt [a-z=]+`' "${CUSTOM_DOC}" | tr -d '`' | head -n 1)"
assert_present "the local build passes the flag ${CUSTOM_DOC} quotes" \
  "${JUSTFILE}" "${custom_doc_build_flag}"

# --- Upstream Bootcrew Compatibility Work ---
#
# The second half of the document lists the bootstrapping steps that make an
# Arch container behave like a bootc image, and ends by saying that removing
# any of them may break `bootc install/switch`. Each step below is read out of
# that section.

custom_upstream="$(awk '
  /^## Upstream Bootcrew Compatibility Work/ { inside = 1; next }
  /^## / { inside = 0 }
  inside { print }
' "${CUSTOM_DOC}")"

# "bootc is built from upstream source (`https://...`) during image build":
# the URL the document quotes is the one the build clones. The tag and commit
# pins are asserted in the bootc provenance group above and are deliberately
# not restated here -- they move on every upstream release, the document does
# not quote them, and a check that reads a version out of this file would fail
# every time Renovate does its job.
custom_doc_bootc_url="$(grep -oE 'https://github\.com/[a-z0-9./-]+\.git' <<<"${custom_upstream}" | sort -u | head -n 1)"
assert_present "bootc is cloned from the repository ${CUSTOM_DOC} names" \
  "${CONTAINERFILE}" "git clone .*${custom_doc_bootc_url//./\\.}"

# "pacman `/var` paths are relocated into `/usr/lib/sysimage`"
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_sysimage="$(grep -oE '`/usr/lib/[a-z]+`' <<<"${custom_upstream}" | tr -d '`' | sort -u | head -n 1)"
assert_present "pacman's paths are relocated into the directory ${CUSTOM_DOC} names" \
  "${CONTAINERFILE}" "= ${custom_doc_sysimage}"

# "`NoExtract` rules are disabled so language/help content can be installed"
assert_present "the NoExtract rules ${CUSTOM_DOC} names are commented out of pacman.conf" \
  "${CONTAINERFILE}" 'NoExtract'

# "`glibc` is explicitly named alongside the other base packages in the main
# install step" -- the whole point is that it is a literal target on the
# pacman line rather than a line in packages-base.txt, so this reads the
# Containerfile's install step and not the list.
assert_present "glibc is an explicit target of the base install, as ${CUSTOM_DOC} says" \
  "${CONTAINERFILE}" 'pacman -Syu --noconfirm glibc'

# "Initramfs and boot integration are prepared with `dracut` config for
# `ostree` + `bootc` modules."
assert_present "the dracut config adds the initramfs modules ${CUSTOM_DOC} names" \
  "${CONTAINERFILE}" 'add_dracutmodules\+=" ostree bootc "'

# "Bootc/ostree filesystem layout and symlink structure is enforced
# (`/sysroot`, `/ostree`, `/var/home`, etc.) with composefs enabled."
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_layout_paths="$(grep -oE 'symlink structure is enforced \([^)]*\)' <<<"${custom_upstream}" |
  grep -oE '`/[a-z/]+`' | tr -d '`')"
while IFS= read -r custom_layout_path; do
  [[ -n "${custom_layout_path}" ]] || continue
  assert_present "the layout path ${CUSTOM_DOC} names (${custom_layout_path}) is created or linked" \
    "${CONTAINERFILE}" "${custom_layout_path}"
done < <(printf '%s\n' "${custom_layout_paths}")
assert_present "composefs is enabled, as ${CUSTOM_DOC} says" \
  "${CONTAINERFILE}" '\[composefs\]'

# "Required metadata label is set for bootc-compatible images:
# `containers.bootc=1`."
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
custom_doc_label="$(grep -oE '`containers\.bootc=[0-9]+`' <<<"${custom_upstream}" | tr -d '`' | head -n 1)"
assert_present "the metadata label ${CUSTOM_DOC} names is set on the image" \
  "${CONTAINERFILE}" "LABEL ${custom_doc_label/=/ }"

fi

# ---------------------------------------------------------------------------
group "Quality signals (docs/quality.md: 'a green check here means something specific and narrower than \"it works\"')"

# docs/quality.md is the inventory of every automated signal this repository
# produces, what each one proves, and -- the part that decays fastest -- where
# the gaps are. README.md's documentation table, CONTRIBUTING.md, docs/ci-cd.md,
# docs/metrics.md and docs/risk-tiers.md all send a reader here, and two groups
# far above quote it in their own titles. Nothing read it.
#
# A stale line in this document is worse than a stale line in a runbook. A
# runbook that names a missing flag fails in the reader's hands. This document
# is consulted to decide whether something needs a test at all, so a claim that
# a path is already covered stops work, and a claim that a path is uncovered
# sends somebody to write a second copy of a test that exists. Both had already
# happened: the "Where the gaps are" section said three workflow `run:` bodies
# were executed by tests and named the `signatures` job's verification step and
# `build.yml`'s `build_push` steps as executed by nothing, months after
# tests/test-nightly-compliance.sh started executing both.
#
# Every assertion below runs in the same direction as the other document joins
# in this file: take the identifier out of the prose and compare it with the
# thing in the tree it is a hand copy of. What is new here is the direction of
# the coverage claims -- the classification of workflow bodies is computed from
# the tree and compared with the document's list, so a body that gains or loses
# a test fails this group until the sentence is rewritten.
#
# What is deliberately not asserted, rather than left to be assumed: the
# traced-line counts the document quotes for two Bash versions (117 and 116
# lines of ostree-pkg-diff) are properties of an interpreter, not of this tree,
# and reproducing them needs both interpreters installed. The percentages, the
# history of which file went ungated in CI, and every sentence about what a
# signal does *not* prove are judgements, not identifiers.

QUALITY_DOC="docs/quality.md"
TUNING_POLICY=".github/auto-qa-tuning.json"
LABELER_CONFIG=".github/labeler.yml"
ZIZMOR_WORKFLOW=".github/workflows/zizmor.yaml"
NIGHTLY_WORKFLOW=".github/workflows/nightly-compliance.yml"

if [[ ! -f "${QUALITY_DOC}" ]]; then
  fail "the quality signals document exists" \
    "${QUALITY_DOC} is missing; README.md's documentation table and CONTRIBUTING.md both send a reader to it"
else

shopt -s nullglob
quality_workflows=(.github/workflows/*.yml .github/workflows/*.yaml)
quality_test_files=(tests/*.sh tests/e2e/*.sh)
shopt -u nullglob

# The job names of one workflow, from the mapping under `jobs:` only. Trigger
# keys (`pull_request:`, `push:`) sit at the same indent under `on:`, so
# matching two-space keys anywhere in the file would accept a job name that is
# really a trigger.
quality_job_names() {
  awk '
    /^jobs:$/ { in_jobs = 1; next }
    /^[A-Za-z_]/ { in_jobs = 0 }
    in_jobs && /^  [A-Za-z_][A-Za-z0-9_-]*:$/ { print substr($0, 3, length($0) - 3) }
  ' "$1"
}

# Every step name in one workflow, and separately the names of the steps that
# carry a `run:` body. The second list is what the coverage claims are about:
# a step that runs an action has no shell of its own for a test to execute.
quality_step_names() {
  awk '/^      - name: / { print substr($0, 15) }' "$1"
}

quality_run_step_names() {
  awk '
    /^      - name: / { step = substr($0, 15); next }
    /^        run:/ { if (step != "") { print step; step = "" } }
  ' "$1"
}

# The items of a block sequence introduced by KEY at four-space indent, for the
# `paths-ignore:`/`paths:` lists under a trigger. Each occurrence is printed as
# its own record so the pull_request and push copies can be compared separately
# -- a paths filter that is right on one trigger and wrong on the other is the
# failure this document's "that touch code" paragraph is about.
quality_yaml_seq() {
  awk -v key="$1" '
    $0 == "    " key ":" { grab = 1; n = 1; next }
    grab && /^      - / {
      item = substr($0, 9)
      gsub(/^"|"$|^'"'"'|'"'"'$/, "", item)
      printf "%s ", item
      next
    }
    grab { grab = 0; printf "\n" }
    END { if (grab) printf "\n" }
  ' "$2"
}

# An identifier read out of the document, compared with the tree. An identifier
# that has vanished from *both* sides is a failure, not a match: "" == "" is
# exactly the silent pass these joins exist to prevent.
assert_quality_needle() {
  local description="$1" needle="$2" haystack="$3" where="$4"
  if [[ -z "${needle}" ]]; then
    fail "${description}" "${QUALITY_DOC} no longer names it"
  elif grep -Fq -- "${needle}" <<<"${haystack}"; then
    pass "${description}"
  else
    fail "${description}" "${where} has no such line: ${needle}"
  fi
}

# The document as one line, for the guardrail section below. Its bullets wrap
# mid-command -- `buildah rm\n  --all` -- so a phrase looked for in the file as
# written is missed for a reason that has nothing to do with what it says.
quality_doc_flat="$(tr '\n' ' ' <"${QUALITY_DOC}" | tr -s ' ')"

# A permission the guardrail section attributes to one of
# .claude/settings.json's three arrays. Both sides are checked, and they are
# spelled separately on purpose: the document describes the command in prose
# ("workflow dispatch", "secret set") while the rule carries the tool wrapper
# and the glob (`Bash(gh workflow run*)`). Requiring the document's own wording
# is what makes a deleted sentence fail here rather than pass quietly.
assert_quality_permission() {
  local description="$1" phrase="$2" token="$3" rules="$4" array="$5"
  if ! grep -Fq -- "${phrase}" <<<"${quality_doc_flat}"; then
    fail "${description}" "${QUALITY_DOC} no longer says '${phrase}'"
  elif grep -Fq -- "${token}" <<<"${rules}"; then
    pass "${description}"
  else
    fail "${description}" "no ${array} rule in ${CLAUDE_SETTINGS} carries: ${token}"
  fi
}

# --- The document is still reachable ----------------------------------------

assert_present "README.md's documentation table still links to the quality signals document" \
  "README.md" '\]\(docs/quality\.md\)'

assert_present "CONTRIBUTING.md still sends a contributor to it" \
  "CONTRIBUTING.md" 'docs/quality\.md'

assert_present "it still hands the process metrics off to docs/metrics.md" \
  "${QUALITY_DOC}" '\]\(metrics\.md\)'

assert_present "docs/metrics.md still hands the automated signals back to it" \
  "docs/metrics.md" '\]\(quality\.md\)'

assert_doc_links_resolve "${QUALITY_DOC}" \
  "no relative links found; the hand-off to ci-cd.md, renovate.md, metrics.md and the tuning policy is gone"

# --- The dashboard table names jobs, steps and workflows that exist ----------
#
# "The signals live where they are produced": every row's middle column points
# at a job, a step or a workflow by name. A renamed job leaves the row pointing
# at nothing, and the reader concludes the signal was removed. The rows are read
# out of the document rather than restated here, so a new signal is checked the
# moment somebody adds its row.

quality_table="$(awk '
  /^\| Signal \| Where to see it \| Runs on \|/ { in_table = 1; next }
  in_table && /^\| *-+ *\|/ { next }
  in_table && /^\|/ { print; next }
  in_table { exit }
' "${QUALITY_DOC}")"

quality_table_rows="$(grep -c '^|' <<<"${quality_table}" || true)"
[[ -n "${quality_table}" ]] || quality_table_rows=0
if ((quality_table_rows >= 10)); then
  pass "the dashboard table still lists the signals (${quality_table_rows} rows)"
else
  fail "the dashboard table still lists the signals" \
    "found ${quality_table_rows} rows under '| Signal | Where to see it | Runs on |'; the table has moved or been reworded"
fi

quality_pointers_checked=0
while IFS= read -r quality_row; do
  [[ -n "${quality_row}" ]] || continue
  quality_where="$(awk -F'|' '{print $3}' <<<"${quality_row}")"
  # A cell can name a step in one workflow and a job in another, separated by
  # a semicolon. Each clause carries its own workflow, so they are resolved
  # one at a time rather than against the union.
  while IFS= read -r quality_clause; do
    [[ -n "${quality_clause}" ]] || continue
    quality_files=()
    if [[ "${quality_clause}" == *"nightly workflow"* ]]; then
      quality_files=("${NIGHTLY_WORKFLOW}")
    elif [[ "${quality_clause}" == *"build workflow"* ]]; then
      quality_files=("${BUILD_WORKFLOW}")
    else
      quality_files=("${quality_workflows[@]+"${quality_workflows[@]}"}")
    fi
    # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
    while IFS= read -r quality_pointer; do
      [[ -n "${quality_pointer}" ]] || continue
      quality_kind="${quality_pointer##* }"
      quality_name="${quality_pointer%\` *}"
      quality_name="${quality_name#\`}"
      [[ -n "${quality_name}" ]] || continue
      quality_found=""
      for quality_file in "${quality_files[@]+"${quality_files[@]}"}"; do
        case "${quality_kind}" in
          job)
            grep -qxF -- "${quality_name}" <<<"$(quality_job_names "${quality_file}")" && quality_found="${quality_file}"
            ;;
          step)
            grep -qxF -- "${quality_name}" <<<"$(quality_step_names "${quality_file}")" && quality_found="${quality_file}"
            ;;
          workflow)
            grep -qxF -- "name: ${quality_name}" "${quality_file}" && quality_found="${quality_file}"
            ;;
        esac
        [[ -n "${quality_found}" ]] && break
      done
      quality_pointers_checked=$((quality_pointers_checked + 1))
      if [[ -n "${quality_found}" ]]; then
        pass "the ${quality_kind} the dashboard sends a reader to exists: ${quality_name} (${quality_found##*/})"
      else
        fail "the ${quality_kind} the dashboard sends a reader to exists: ${quality_name}" \
          "no ${quality_kind} of that name in ${quality_files[*]}"
      fi
    done < <(grep -oE '`[^`]+` (job|step|workflow)' <<<"${quality_clause}")
  done < <(tr ';' '\n' <<<"${quality_where}")
done < <(printf '%s\n' "${quality_table}")

if ((quality_pointers_checked >= 8)); then
  pass "the dashboard's pointers were read out of the table (${quality_pointers_checked} of them)"
else
  fail "the dashboard's pointers were read out of the table" \
    "only ${quality_pointers_checked} were found; the middle column no longer names its jobs and steps in backticks, so the checks above proved nothing"
fi

# The on-demand row is the one pointer that names a script rather than a job.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
quality_review_state="$(grep -oE '`\./scripts/[a-z-]+\.sh`' <<<"${quality_table}" | tr -d '`' | head -n 1)"
if [[ -z "${quality_review_state}" ]]; then
  fail "the review-state script the dashboard names exists" "${QUALITY_DOC} no longer names it"
elif [[ -x "${quality_review_state#./}" ]]; then
  pass "the review-state script the dashboard names exists and is executable: ${quality_review_state}"
else
  fail "the review-state script the dashboard names exists and is executable" \
    "${quality_review_state} is missing or not executable"
fi

# "embedded in the `ai-fix-requested` work order" -- the label that reaches it.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
quality_ai_label="$(grep -oE '`ai-fix-requested`' <<<"${quality_table}" | tr -d '`' | head -n 1)"
assert_quality_needle "the label the dashboard says carries the review state still triggers ai-fix.yml" \
  "${quality_ai_label}" "$(cat .github/workflows/ai-fix.yml)" ".github/workflows/ai-fix.yml"

assert_present "the work order the dashboard names still runs that script" \
  ".github/workflows/ai-fix.yml" "${quality_review_state:-scripts/pr-review-state.sh}"

# --- "that touch code" is load-bearing --------------------------------------
#
# The paragraph under the table quotes build.yml's paths-ignore list and draws
# the conclusion a reader acts on: a pull request showing no checks was skipped,
# not validated. Three copies of that list exist -- the document's, the
# workflow's pull_request trigger, and the labeler rule that puts a
# `documentation` label on exactly the pull requests the workflow skips. All
# three must agree, or the label asserts that no build ran on a pull request
# that built. The push trigger ignores these and more;
# tests/test-pr-review-state.sh reads that list.

quality_doc_ignores="$(grep -oE 'paths-ignore: \[[^]]*\]' "${QUALITY_DOC}" | head -n 1 |
  grep -oE '"[^"]+"' | tr -d '"' | sort | tr '\n' ' ')"
if [[ -z "${quality_doc_ignores}" ]]; then
  fail "the document still quotes the build workflow's paths-ignore list" \
    "no 'paths-ignore: [...]' in ${QUALITY_DOC}; the 'that touch code' paragraph is what this group compares against"
else
  pass "the document still quotes the build workflow's paths-ignore list: ${quality_doc_ignores}"

  quality_ignore_blocks=0
  while IFS= read -r quality_ignore_block; do
    [[ -n "${quality_ignore_block}" ]] || continue
    quality_ignore_blocks=$((quality_ignore_blocks + 1))
    # The pull_request trigger comes first; the push list may only add to it.
    quality_ignore_items="$(tr ' ' '\n' <<<"${quality_ignore_block}" | grep -v '^$' | sort)"
    if ((quality_ignore_blocks > 1)); then
      quality_ignore_items="$(grep -Fx -f <(tr ' ' '\n' <<<"${quality_doc_ignores}" | grep -v '^$') <<<"${quality_ignore_items}")"
    fi
    assert_equal "build.yml's paths-ignore filter #${quality_ignore_blocks} has the list ${QUALITY_DOC} quotes" \
      "$(tr '\n' ' ' <<<"${quality_ignore_items}")" "${quality_doc_ignores}"
  done < <(quality_yaml_seq paths-ignore "${BUILD_WORKFLOW}")

  # Both triggers, not one. `pull_request` alone would still skip the build on
  # a documentation PR while a push to main built it, which is the opposite of
  # what the paragraph tells a reader to expect from the daily schedule.
  assert_equal "both of build.yml's triggers carry that filter" \
    "${quality_ignore_blocks}" "2"

  # The labeler's `documentation` rule is the third copy. Its own comment says
  # it is applied under "exactly the condition under which build.yml's
  # paths-ignore skips the whole build", which is the claim the table's last
  # row repeats -- a label that "marks a PR no build ran on".
  quality_label_globs="$(awk '
    /^documentation:$/ { grab = 1; next }
    grab && /^[A-Za-z]/ { exit }
    grab && /^ *- "/ { item = $0; sub(/^ *- "/, "", item); sub(/"$/, "", item); print item }
  ' "${LABELER_CONFIG}" | sort | tr '\n' ' ')"
  assert_equal "the paths the documentation label covers are the paths the build skips" \
    "${quality_label_globs}" "${quality_doc_ignores}"
fi

# "Workflow static analysis (zizmor) | ... | Any change under `.github/workflows/**`"
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
quality_zizmor_paths="$(grep -oE '`\.github/workflows/\*\*`' <<<"${quality_table}" | tr -d '`' | head -n 1)"
if [[ -z "${quality_zizmor_paths}" ]]; then
  fail "the dashboard still says what zizmor runs on" "${QUALITY_DOC} no longer names the path filter"
else
  quality_zizmor_blocks=0
  while IFS= read -r quality_zizmor_block; do
    [[ -n "${quality_zizmor_block}" ]] || continue
    quality_zizmor_blocks=$((quality_zizmor_blocks + 1))
    assert_equal "zizmor trigger #${quality_zizmor_blocks} runs on the paths ${QUALITY_DOC} names" \
      "$(tr -d ' ' <<<"${quality_zizmor_block}")" "${quality_zizmor_paths}"
  done < <(quality_yaml_seq paths "${ZIZMOR_WORKFLOW}")
  assert_equal "both of the workflow linter's triggers carry that filter" \
    "${quality_zizmor_blocks}" "2"
fi

# "plus a daily schedule" -- a cron that is not daily makes the sentence above
# it ("only the daily schedule and the next code change will exercise those
# paths again") the wrong advice about how long an unbuilt path stays unbuilt.
quality_build_cron="$(grep -oE 'cron: "[^"]+"' "${BUILD_WORKFLOW}" | head -n 1 | sed -E 's/.*"(.*)"/\1/')"
if [[ "${quality_build_cron}" =~ ^[^[:space:]]+[[:space:]]+[^[:space:]]+[[:space:]]+\*[[:space:]]+\*[[:space:]]+\*$ ]]; then
  pass "the build workflow's schedule is daily, as the dashboard says (${quality_build_cron})"
else
  fail "the build workflow's schedule is daily, as the dashboard says" \
    "cron is '${quality_build_cron}'; the table's 'plus a daily schedule' no longer describes it"
fi

# "The README badge tracks the build workflow on `main`."
assert_present "the README badge tracks the build workflow on main" \
  "README.md" 'workflows/build\.yml/badge\.svg\?branch=main' \
  "the badge no longer names build.yml, or no longer pins the branch the document says it tracks"

# --- The coverage gate and its tuning policy --------------------------------

# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
quality_thresholds="$(grep -oE '`\.coverage-thresholds\.json`' "${QUALITY_DOC}" | tr -d '`' | head -n 1)"
if [[ -z "${quality_thresholds}" ]]; then
  fail "the document still names the file the floors live in" "no .coverage-thresholds.json in ${QUALITY_DOC}"
elif [[ -f "${quality_thresholds}" ]]; then
  pass "the floors file the document names exists: ${quality_thresholds}"
else
  fail "the floors file the document names exists" "no such file: ${quality_thresholds}"
fi

assert_quality_needle "the coverage gate reads the floors file the document names" \
  "${quality_thresholds}" "$(cat tests/check-coverage.sh)" "tests/check-coverage.sh"

# A Bash loop over the raw trace took up to nine minutes of the required check's
# 25-minute limit, longer than the tests themselves.
# shellcheck disable=SC2016 # literal ${TRACE_FILE}
assert_absent "the coverage gate does not read the raw trace in a Bash loop" \
  "tests/check-coverage.sh" 'done[[:space:]]*<[[:space:]]*"\$\{TRACE_FILE\}"'

# "The gate also fails when a new executable Bash entry point under `scripts/`
# or the shipped `usr/bin` / `usr/libexec` paths has no floor" -- the sweep is
# what makes the floors a manifest of the image rather than of whatever the
# suite happened to touch, so each root the sentence names is checked.
quality_cov_roots="$(awk '
  /^production_roots=\(/ { grab = 1; next }
  grab && /^\)/ { exit }
  grab { gsub(/[ "]/, ""); print }
' tests/check-coverage.sh)"
quality_sweep_roots=0
for quality_root in scripts/ usr/bin usr/libexec; do
  grep -Fq -- "${quality_root}" "${QUALITY_DOC}" || continue
  quality_sweep_roots=$((quality_sweep_roots + 1))
  if grep -q -- "/${quality_root%/}\$" <<<"${quality_cov_roots}"; then
    pass "the entry-point sweep covers ${quality_root}, as ${QUALITY_DOC} says"
  else
    fail "the entry-point sweep covers ${quality_root}, as ${QUALITY_DOC} says" \
      "no root in tests/check-coverage.sh's production_roots ends in ${quality_root%/}: ${quality_cov_roots//$'\n'/ | }"
  fi
done
assert_equal "all three entry-point roots the document names were checked" \
  "${quality_sweep_roots}" "3"

if [[ ! -f "${TUNING_POLICY}" ]]; then
  fail "the tuning policy the document links exists" "no such file: ${TUNING_POLICY}"
elif ! command -v jq >/dev/null 2>&1; then
  fail "jq is available to read ${TUNING_POLICY}" "jq is not on PATH"
else
  assert_present "the document still links the policy as the place the reasoning lives" \
    "${QUALITY_DOC}" '\]\(\.\./\.github/auto-qa-tuning\.json\)'

  # The policy's own comment points back here. Two documents that name each
  # other stay joined; one that stops being named is the one that goes stale.
  assert_present "the policy still names ${QUALITY_DOC} as its prose half" \
    "${TUNING_POLICY}" 'docs/quality\.md'

  assert_equal "the floors file the policy governs is the one the document names" \
    "$(jq -r '.coverage.thresholdsFile // ""' "${TUNING_POLICY}")" "${quality_thresholds}"

  # "**It raises and never lowers,** and the asymmetry is deliberate"
  assert_equal "the policy is still raise-only, as the document says" \
    "$(jq -r '.coverage.direction // ""' "${TUNING_POLICY}")" "raise-only"

  # "`--apply` is refused unless every version in the policy's `supportedBash`
  # list has been observed." Three halves: the document names the key, the
  # policy carries a non-empty list, and the tool reads that key from that file.
  # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
  quality_supported_key="$(grep -oE '`supportedBash`' "${QUALITY_DOC}" | tr -d '`' | head -n 1)"
  if [[ -z "${quality_supported_key}" ]]; then
    fail "the document still names the list --apply is gated on" "no supportedBash in ${QUALITY_DOC}"
  else
    quality_supported="$(jq -r ".coverage.${quality_supported_key}[]? // empty" "${TUNING_POLICY}" | tr '\n' ' ')"
    if [[ -n "${quality_supported}" ]]; then
      pass "the policy lists the Bash versions --apply is gated on: ${quality_supported}"
    else
      fail "the policy lists the Bash versions --apply is gated on" \
        "${TUNING_POLICY} has no non-empty coverage.${quality_supported_key}; the gate the document describes would have nothing to require"
    fi
    assert_quality_needle "tests/tune-coverage.sh reads that list out of the policy" \
      "${quality_supported_key}" "$(cat tests/tune-coverage.sh)" "tests/tune-coverage.sh"
  fi

  assert_present "tune-coverage.sh reads the policy file the document links" \
    "tests/tune-coverage.sh" 'auto-qa-tuning\.json'

  assert_present "tune-coverage.sh refuses --apply without an observation from every supported version" \
    "tests/tune-coverage.sh" 'needs an observation from every supported Bash version' \
    "the refusal the document calls mechanical is gone, which puts the calibration rule back in prose only"
fi

# "Nothing runs it on a schedule. It is operator-run." The tool appears in the
# workflows only as an operand of a ShellCheck step -- being linted is not
# being run. Any other mention is a scheduled quality gate adjusting itself,
# which is the decision the gate exists to force.
quality_tune_mentions=0
for quality_workflow in "${quality_workflows[@]+"${quality_workflows[@]}"}"; do
  quality_tune_mentions=$((quality_tune_mentions + $(grep -c 'tune-coverage\.sh' "${quality_workflow}" || true)))
done
# A step ends at the next step, the next job or the next file.
quality_tune_linted="$(awk '
  FNR == 1 { grab = 0 }
  /^      - / || /^  [A-Za-z0-9_-]+:/ { grab = ($0 == "      - name: ShellCheck") }
  grab { print }
' "${quality_workflows[@]+"${quality_workflows[@]}"}" | grep -c 'tune-coverage\.sh' || true)"
assert_equal "every workflow mention of tune-coverage.sh is a ShellCheck step linting it, not CI running it" \
  "${quality_tune_mentions}" "${quality_tune_linted}"

quality_tune_apply=""
for quality_workflow in "${quality_workflows[@]+"${quality_workflows[@]}"}"; do
  while IFS= read -r quality_hit; do
    quality_tune_apply+="${quality_workflow}:${quality_hit} "
  done < <(grep -n 'tune-coverage\.sh[^|;&]*--apply' "${quality_workflow}")
done
if [[ -z "${quality_tune_apply}" ]]; then
  pass "no workflow writes a coverage floor with --apply"
else
  fail "no workflow writes a coverage floor with --apply" "${quality_tune_apply}"
fi

# --- Agent guardrails -------------------------------------------------------
#
# The "Agent guardrails" section is a hand copy of .claude/settings.json's three
# permission arrays, and it is read by somebody deciding whether a mistake is
# already fenced off. A command the document says is denied and that no rule
# denies is the one shape of drift that costs something real, so every command
# spelling the section quotes is looked for in the array it is attributed to.

if ! command -v jq >/dev/null 2>&1; then
  fail "jq is available to read ${CLAUDE_SETTINGS}" \
    "jq is not on PATH, so the guardrail section could not be joined to the settings file"
else
  quality_deny="$(jq -r '.permissions.deny[]?' "${CLAUDE_SETTINGS}")"
  quality_ask="$(jq -r '.permissions.ask[]?' "${CLAUDE_SETTINGS}")"
  quality_allow="$(jq -r '.permissions.allow[]?' "${CLAUDE_SETTINGS}")"

  # Each entry is the document's own wording, then the rule spelling it has to
  # be carried by.
  while IFS='|' read -r quality_phrase quality_token; do
    [[ -n "${quality_phrase}" ]] || continue
    assert_quality_permission "the document's denied list still matches a deny rule: ${quality_phrase}" \
      "${quality_phrase}" "${quality_token}" "${quality_deny}" "deny"
  done <<'QUALITY_DENY_CLAIMS'
cosign.key|Read(./cosign.key)
podman system prune|Bash(podman system prune
rm -a|Bash(podman rm -a
rmi -a|Bash(podman rmi -a
buildah rm --all|Bash(buildah rm --all
snapshot-delete|snapshot-delete
reset --hard|Bash(git reset --hard
clean|Bash(git clean
stash|Bash(git stash
QUALITY_DENY_CLAIMS

  # The verb families the section names by fragment rather than in full, each
  # checked against the deny rules for the shared connection only.
  for quality_denied_verb in "destroy" "undefine" "pool-" "vol-" "net-"; do
    assert_quality_permission "the irreversible verb the document names is denied on qemu:///system: ${quality_denied_verb}" \
      "${quality_denied_verb}" "${quality_denied_verb}" \
      "$(grep -F 'qemu:///system' <<<"${quality_deny}")" "deny"
  done

  while IFS='|' read -r quality_phrase quality_token; do
    [[ -n "${quality_phrase}" ]] || continue
    assert_quality_permission "the document's prompted list still matches an ask rule: ${quality_token}" \
      "${quality_phrase}" "${quality_token}" "${quality_ask}" "ask"
  done <<'QUALITY_ASK_CLAIMS'
sudo|Bash(sudo
just lint|Bash(just lint)
virt-install|Bash(virt-install
virsh|Bash(virsh
everything else on `qemu:///system`|Bash(virsh -c qemu:///system *)
branch, commit, push|Bash(git branch
branch, commit, push|Bash(git commit
branch, commit, push|Bash(git push
PR create/edit/merge|Bash(gh pr create
PR create/edit/merge|Bash(gh pr edit
PR create/edit/merge|Bash(gh pr merge
workflow dispatch|Bash(gh workflow run
secret set|Bash(gh secret set
QUALITY_ASK_CLAIMS

  # "`git restore` and `git checkout --` prompt rather than deny", because
  # AGENTS.md names restoring files a failed bind-mount deleted as *the*
  # documented correction. A rule that moved to `deny` blocks the only
  # sanctioned repair while this paragraph still says it is available.
  for quality_prompted in "git restore" "git checkout --"; do
    assert_quality_permission "the recovery the document says prompts is in ask: ${quality_prompted}" \
      "${quality_prompted}" "${quality_prompted}" "${quality_ask}" "ask"
    if grep -Fq -- "${quality_prompted}" <<<"${quality_deny}"; then
      fail "the recovery the document says prompts is not denied: ${quality_prompted}" \
        "a deny rule carries it, so the correction AGENTS.md names cannot be made"
    else
      pass "the recovery the document says prompts is not denied: ${quality_prompted}"
    fi
  done

  # "**Allowed** -- the non-privileged test suite ..." and the manifest
  # paragraph further up, which is the whole reason tests/test-manifest exists.
  for quality_allowed in "./tests/run-tests.sh" "just test" "shellcheck" "bash -n"; do
    assert_quality_permission "the document's allowed list still matches an allow rule: ${quality_allowed}" \
      "${quality_allowed}" "${quality_allowed}" "${quality_allow}" "allow"
  done

  # "the read-only VM/pool name inventories on **both** libvirt connections".
  # The point of allowing the system connection's inventory is that CLAUDE.md
  # requires inventorying both before picking a test VM name; losing one turns
  # that preflight into a prompt an agent is invited to work around.
  for quality_connection in "qemu:///session" "qemu:///system"; do
    for quality_inventory in "list --all --name" "pool-list --all --name"; do
      if grep -Fq -- "${quality_inventory}" < <(grep -F "${quality_connection}" <<<"${quality_allow}"); then
        pass "the read-only inventory the document allows on both connections is allowed: ${quality_connection} ${quality_inventory}"
      else
        fail "the read-only inventory the document allows on both connections is allowed: ${quality_connection} ${quality_inventory}" \
          "no allow rule carries it"
      fi
    done
  done

  # "Two knobs deliberately left unset, because they are the repository owner's
  # call": a knob that acquired a value is a decision this document says nobody
  # made.
  for quality_knob in defaultMode disableBypassPermissionsMode; do
    if ! grep -Fq -- "permissions.${quality_knob}" "${QUALITY_DOC}"; then
      fail "the document still says permissions.${quality_knob} is left unset" \
        "${QUALITY_DOC} no longer names it"
    elif [[ "$(jq -r ".permissions.${quality_knob} // \"unset\"" "${CLAUDE_SETTINGS}")" == "unset" ]]; then
      pass "permissions.${quality_knob} is still unset, as the document says"
    else
      fail "permissions.${quality_knob} is still unset, as the document says" \
        "${CLAUDE_SETTINGS} now sets it to $(jq -r ".permissions.${quality_knob}" "${CLAUDE_SETTINGS}")"
    fi
  done
fi

# --- Where the gaps are -----------------------------------------------------
#
# The gaps section is the half a reader acts on when deciding what to write
# next, and the half that goes stale silently: closing a gap does not fail
# anything, so the sentence describing it survives the work that ended it.

# "Every build boots the image it built": a workflow a pull request runs still
# starts a VM, and the document still says so. The gaps section also says which
# install and upgrade test exists, so it has to name the script a workflow runs.
quality_boot_hits=""
quality_install_hits=""
for quality_workflow in "${quality_workflows[@]+"${quality_workflows[@]}"}"; do
  if grep -qE '^  pull_request:' "${quality_workflow}"; then
    while IFS= read -r quality_hit; do
      quality_boot_hits+="${quality_workflow}:${quality_hit} "
    done < <(grep -nE 'virt-install|qemu-system|bcvk|bootc install' "${quality_workflow}" | grep -v '^[0-9]*:[[:space:]]*#')
  fi
  while IFS= read -r quality_hit; do
    quality_install_hits+="${quality_workflow}:${quality_hit} "
  done < <(grep -nE 'virt-install|bootc install|run: \./scripts/upgrade-test\.sh' "${quality_workflow}" | grep -v '^[0-9]*:[[:space:]]*#')
done
assert_present "the document says every build boots the image it built" \
  "${QUALITY_DOC}" '\*\*Every build boots the image it built\.\*\*'
if [[ -n "${quality_boot_hits}" ]]; then
  pass "a workflow a pull request runs boots the image, as the document says"
else
  fail "a workflow a pull request runs boots the image, as the document says" \
    "no active line in a pull_request workflow names a VM tool"
fi
quality_gaps="$(awk '/^## Where the gaps are$/ { on = 1; next } on && /^## / { exit } on' "${QUALITY_DOC}")"
# Gaps section $1 against the workflow lines in $2 that install the image.
quality_install_verdict() {
  local named=absent want=absent
  if grep -qF 'scripts/upgrade-test.sh' <<<"$1"; then named=named; fi
  if [[ -n "$2" ]]; then want=named; fi
  if [[ "${named}" == "${want}" ]]; then
    printf 'accepted'
  else
    printf 'refused: the script is %s, not %s' "${named}" "${want}"
  fi
}
assert_equal "the gaps section names scripts/upgrade-test.sh exactly while a workflow installs the image with it" \
  "$(quality_install_verdict "${quality_gaps}" "${quality_install_hits}")" "accepted"
# The two disagreements the live page is not in, as fixtures.
assert_equal "a workflow that installs the image while the gaps section names no upgrade test is refused" \
  "$(quality_install_verdict "- **No install or upgrade test in CI.**" "build.yml:1:run: bootc install to-disk ")" \
  "refused: the script is absent, not named"
assert_equal "a gaps section that names the upgrade test while no workflow installs the image is refused" \
  "$(quality_install_verdict "The job runs scripts/upgrade-test.sh." "")" \
  "refused: the script is named, not absent"

# "PR builds additionally skip the rechunk, push, sign, signature-verify and
# move-`latest` steps, so a green PR check exercises less than a push to `main`
# does" -- and the signature row of the dashboard says the same thing about
# signing ("Pushes to `main` only").
for quality_gated_step in "Rechunk image with chunkah" "Push To GHCR" "Sign container image" \
  "Verify the signature as hosts read it" "Move latest to the signed image"; do
  quality_step_if="$(awk -v want="${quality_gated_step}" '
    /^      - name: / { step = substr($0, 15); next }
    step == want && /^        if: / { print substr($0, 13); exit }
  ' "${BUILD_WORKFLOW}")"
  if [[ "${quality_step_if}" == *"!= 'pull_request'"* && "${quality_step_if}" == *"default_branch"* ]]; then
    pass "a pull request build skips the step the document says it skips: ${quality_gated_step}"
  else
    fail "a pull request build skips the step the document says it skips: ${quality_gated_step}" \
      "its condition is '${quality_step_if}'; a green PR check would now exercise it"
  fi
done

# The workflow-body coverage claim, computed rather than restated.
#
# A step's body counts as lifted when some test file names that step, quoted,
# the way every test that executes one does: the name is what `workflow_step_run`
# is handed, so a test that stopped naming it stopped running it. The comparison
# runs in both directions -- a body that gains a test and a body that loses one
# both fail here until the sentence is rewritten, which is the failure this
# document did not have when it spent months claiming three bodies were covered
# and naming two covered ones as uncovered.

quality_bodies_bullet="$(awk '
  /^- \*\*Most workflow `run:` bodies/ { grab = 1; print; next }
  grab && (/^- \*\*/ || /^#/) { exit }
  grab { print }
' "${QUALITY_DOC}" | tr '\n' ' ')"

if [[ -z "${quality_bodies_bullet}" ]]; then
  fail "the gaps section still classifies the workflow run: bodies" \
    "no bullet starting '- **Most workflow \`run:\` bodies' in ${QUALITY_DOC}"
else
  quality_unlifted_claim="${quality_bodies_bullet#*No test lifts these bodies at all: }"
  quality_unlifted_claim="${quality_unlifted_claim%%One more*}"
  # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
  quality_claimed_unlifted="$(grep -oE '`[^`]+`' <<<"${quality_unlifted_claim}" | tr -d '`' | sort -u)"

  # Every step name in every workflow that carries a run: body, and whether any
  # test file names it.
  quality_all_bodies=""
  for quality_workflow in "${quality_workflows[@]+"${quality_workflows[@]}"}"; do
    quality_all_bodies+="$(quality_run_step_names "${quality_workflow}")"$'\n'
  done
  quality_all_bodies="$(grep -v '^$' <<<"${quality_all_bodies}" | sort -u)"

  quality_computed_unlifted=""
  while IFS= read -r quality_body; do
    [[ -n "${quality_body}" ]] || continue
    quality_named=""
    for quality_test_file in "${quality_test_files[@]+"${quality_test_files[@]}"}"; do
      if grep -qF -- "\"${quality_body}\"" "${quality_test_file}" ||
        grep -qF -- "'${quality_body}'" "${quality_test_file}"; then
        quality_named="yes"
        break
      fi
    done
    [[ -n "${quality_named}" ]] || quality_computed_unlifted+="${quality_body}"$'\n'
  done <<<"${quality_all_bodies}"
  quality_computed_unlifted="$(grep -v '^$' <<<"${quality_computed_unlifted}" | sort -u)"

  if [[ -z "${quality_claimed_unlifted}" ]]; then
    fail "the document lists the run: bodies no test lifts" \
      "the 'No test lifts these bodies at all:' sentence names nothing in backticks"
  else
    assert_equal "the run: bodies no test lifts are the ones the document names" \
      "$(tr '\n' ' ' <<<"${quality_computed_unlifted}")" \
      "$(tr '\n' ' ' <<<"${quality_claimed_unlifted}")"
  fi

  # The other direction, per test file: the bullet credits four files by name,
  # and every workflow step it names inside a file's clause must be a step that
  # file actually names. A body moved between test files, or a clause left
  # behind by a deleted case, fails here.
  quality_covered_claim="${quality_bodies_bullet#*so the two stay next to each other: }"
  quality_covered_claim="${quality_covered_claim%%The work-order case*}"
  quality_clauses_checked=0
  while IFS= read -r quality_clause; do
    [[ -n "${quality_clause}" ]] || continue
    # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
    quality_clause_file="$(grep -oE '`tests/[a-z0-9-]+\.sh`' <<<"${quality_clause}" | tr -d '`' | head -n 1)"
    [[ -n "${quality_clause_file}" ]] || continue
    quality_clauses_checked=$((quality_clauses_checked + 1))
    if [[ ! -f "${quality_clause_file}" ]]; then
      fail "the test file the document credits exists: ${quality_clause_file}" "no such file"
      continue
    fi
    if grep -qxF -- "${quality_clause_file#tests/}" tests/test-manifest; then
      pass "the test file the document credits is in the manifest: ${quality_clause_file}"
    else
      fail "the test file the document credits is in the manifest: ${quality_clause_file}" \
        "tests/run-tests.sh refuses to run a file the manifest does not list, so a credited file outside it never runs"
    fi
    # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
    while IFS= read -r quality_token; do
      quality_token="${quality_token//\`/}"
      grep -qxF -- "${quality_token}" <<<"${quality_all_bodies}" || continue
      if grep -qF -- "\"${quality_token}\"" "${quality_clause_file}" ||
        grep -qF -- "'${quality_token}'" "${quality_clause_file}"; then
        pass "${quality_clause_file##*/} names the body the document credits it with: ${quality_token}"
      else
        fail "${quality_clause_file##*/} names the body the document credits it with: ${quality_token}" \
          "the document attributes that body to this file and the file does not name it"
      fi
    done < <(grep -oE '`[^`]+`' <<<"${quality_clause}")
  done < <(tr ';' '\n' <<<"${quality_covered_claim}")

  assert_equal "every test file the document credits with a workflow body was checked" \
    "${quality_clauses_checked}" "6"

  # "One more ... is read for its `env:` block but never executed" -- the suite
  # step is the one body a test names without running, so it must stay on the
  # named side of the classification above.
  quality_env_only="${quality_bodies_bullet#*One more, }"
  # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
  quality_env_only="$(grep -oE '`[^`]+`' <<<"${quality_env_only}" | tr -d '`' | head -n 1)"
  if [[ -z "${quality_env_only}" ]]; then
    fail "the document still names the body a test reads but does not run" "the 'One more' sentence names nothing"
  elif grep -qxF -- "${quality_env_only}" <<<"${quality_all_bodies}"; then
    pass "the body the document says is read for its env: block is still a workflow step: ${quality_env_only}"
  else
    fail "the body the document says is read for its env: block is still a workflow step" \
      "no run: step is named ${quality_env_only}"
  fi
fi

fi

# ---------------------------------------------------------------------------
group "Reflections (docs/reflections/README.md: 'why a mistake was possible, how it was caught, and what would catch it next time')"

# docs/reflections/ is the third place this repository keeps knowledge, and the
# only one nothing read. README.md's documentation table, .memory/README.md and
# .claude/session-summary.md all send a writer here; the contract states a
# filename form, a five-part template and a prohibition on host inventory; and
# the one entry is a chain of claims about the Containerfile, this file and
# .github/workflows/ai-fix.yml.
#
# A stale reflection is worse than a stale runbook, for the reason the quality
# document is: a runbook that names a missing flag fails in the reader's hands,
# while a reflection is read to decide whether a class of mistake is already
# handled. Two of its claims had already gone stale by the time anything looked.
# It named the `sed` that uncomments `pam_wheel.so use_uid` by line number, and
# that line had moved from 166 to 188 -- so the transcript's `sed -i '166d'`
# now deletes a comment, which is the exact failure the section is about. And it
# said the string appears in three comments, which was true when the rationale
# block was three paragraphs and is one today. The same count was restated in
# this file's own `assert_present` comment, so both copies were wrong together.
#
# Every number and name the entry states about the tree is therefore read out of
# the prose here and resolved against the tree, rather than restated. The
# contract's own rules are enforced the same way: the filename form, the
# template's parts and the table of places are parsed from the document, so
# changing the contract fails this group until the entries follow it.
#
# What is deliberately not asserted: the pull request numbers (#161, #162, #163)
# and every sentence about why a mistake was possible. Those are history and
# judgement -- neither is a hand copy of something in the tree.

REFLECTIONS_DIR="docs/reflections"
REFLECTIONS_README="${REFLECTIONS_DIR}/README.md"
REFLECTION_PAM_ENTRY="${REFLECTIONS_DIR}/2026-09-03-checks-that-passed-for-the-wrong-reason.md"
AI_FIX_WORKFLOW=".github/workflows/ai-fix.yml"
SECURITY_AI_DOC="docs/security/SECURITY-AI.md"
CORRECTIONS_LOG=".memory/corrections.jsonl"
MEMORY_README=".memory/README.md"
SESSION_SUMMARY=".claude/session-summary.md"
INVARIANTS_SELF="tests/check-invariants.sh"

# A document flattened to one line, with any leading comment marker removed.
# Both sides of these joins wrap: the reflection's sentences wrap mid-phrase in
# Markdown, and this file's own rationale comments wrap behind a `#`. A phrase
# looked for in either as written is missed for a reason that has nothing to do
# with what it says.
reflection_flat() {
  sed -E 's/^[[:space:]]*#[[:space:]]?//' "$1" | tr '\n' ' ' | tr -s ' '
}

# Every relative link in a document resolves. This is `assert_doc_links_resolve`
# with one difference that matters here: the contract links to directories --
# `docs/` as the place a rule lands, `.memory/` as the place a one-liner does --
# and a directory is not a file. Anchors are still checked, for the targets that
# are files.
assert_reflection_links() {
  local doc="$1"
  local doc_dir="${doc%/*}"
  local link target anchor target_file slugs
  local link_problems="" links_checked=0
  while IFS= read -r link; do
    [[ -n "${link}" ]] || continue
    target="${link%%#*}"
    anchor="${link#*#}"
    [[ "${link}" == *#* ]] || anchor=""
    if [[ -n "${target}" ]]; then
      target_file="${doc_dir}/${target}"
    else
      target_file="${doc}"
    fi
    links_checked=$((links_checked + 1))
    if [[ ! -e "${target_file}" ]]; then
      link_problems+="${link} (no such path) "
      continue
    fi
    [[ -n "${anchor}" && -f "${target_file}" ]] || continue
    slugs="$(grep -E '^#{1,6} ' "${target_file}" | sed -E 's/^#{1,6} //' |
      tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 -]//g; s/ /-/g')"
    grep -qx -- "${anchor}" <<<"${slugs}" || link_problems+="${link} (no such anchor) "
  done < <(grep -oE '\]\([^):]*\)' "${doc}" | sed 's/^](//; s/)$//' | sort -u)

  if ((links_checked == 0)); then
    fail "every relative link in ${doc} resolves" "no relative links found"
  elif [[ -z "${link_problems}" ]]; then
    pass "every relative link in ${doc} resolves (${links_checked})"
  else
    fail "every relative link in ${doc} resolves" "${link_problems}"
  fi
}

if [[ ! -f "${REFLECTIONS_README}" ]]; then
  fail "the reflections contract exists" \
    "${REFLECTIONS_README} is missing; README.md's documentation table, ${MEMORY_README} and ${SESSION_SUMMARY} all send a writer to it"
else

shopt -s nullglob
reflection_dir_files=("${REFLECTIONS_DIR}"/*.md)
shopt -u nullglob
reflection_entries=()
for reflection_file in "${reflection_dir_files[@]}"; do
  [[ "${reflection_file}" == "${REFLECTIONS_README}" ]] || reflection_entries+=("${reflection_file}")
done

# --- The contract is still reachable -----------------------------------------
#
# Three documents send a writer here, and the split between them is the whole
# reason this directory exists. A hand-off that stops pointing at it turns the
# contract into a file nobody is sent to.

assert_present "README.md's documentation table still links to the reflections" \
  "README.md" '\]\(docs/reflections/\)'

assert_present "${MEMORY_README} still hands the long-form lesson to the reflections" \
  "${MEMORY_README}" '\]\(\.\./docs/reflections/\)'

# The link in the session summary's table of places, not merely the directory
# name: both documents also discuss the split in prose a few lines further
# down, so a check that accepts any mention is satisfied by the paragraph
# *about* the row after the row is gone.
assert_present "${SESSION_SUMMARY}'s table of places still names the reflections" \
  "${SESSION_SUMMARY}" '\|[[:space:]]*\[docs/reflections/\]'

assert_reflection_links "${REFLECTIONS_README}"

# --- The table of places names paths that exist ------------------------------
#
# "This is the third place this repository keeps knowledge, so the first thing
# it owes you is a reason to exist rather than to be one of the other two." The
# reason is the table: three rows, each naming where a shape of knowledge lands.
# A row pointing at a path that no longer exists is an argument for a split that
# is no longer the split.

reflection_table="$(awk '
  /^\| Where \| Shape \| Lifetime \|/ { in_table = 1; next }
  in_table && /^\|[ -]*-/ { next }
  in_table && /^\|/ { print; next }
  in_table { exit }
' "${REFLECTIONS_README}")"

reflection_table_rows="$(grep -c '^|' <<<"${reflection_table}" || true)"
[[ -n "${reflection_table}" ]] || reflection_table_rows=0
assert_equal "the contract's table still names the three places knowledge lands" \
  "${reflection_table_rows}" "3"

while IFS= read -r reflection_row; do
  [[ -n "${reflection_row}" ]] || continue
  # shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
  reflection_place="$(grep -oE '`[^`]+`' <<<"${reflection_row}" | head -n 1 | tr -d '`')"
  if [[ -z "${reflection_place}" ]]; then
    fail "every place the contract's table names exists" "a row names no path: ${reflection_row}"
  elif [[ -e "${reflection_place}" ]]; then
    pass "the place the contract's table names exists: ${reflection_place}"
  else
    fail "the place the contract's table names exists: ${reflection_place}" \
      "no such path in the tree"
  fi
done <<<"${reflection_table}"

# "One line of JSON: an instruction was wrong, here is the correction." That is
# a shape claim about a file this table sends a writer to, and a line that does
# not parse makes the index it describes ungreppable in the one way that
# matters -- by field.
if [[ ! -f "${CORRECTIONS_LOG}" ]]; then
  fail "the corrections index the contract's table names exists" "${CORRECTIONS_LOG} is missing"
elif ! command -v jq >/dev/null 2>&1; then
  fail "every line of ${CORRECTIONS_LOG} is one JSON object, as the contract's table says" \
    "jq is not on PATH, so the shape could not be checked"
else
  reflection_bad_lines=""
  reflection_json_lines=0
  while IFS= read -r reflection_line; do
    [[ -n "${reflection_line//[[:space:]]/}" ]] || continue
    reflection_json_lines=$((reflection_json_lines + 1))
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"${reflection_line}" ||
      reflection_bad_lines+="${reflection_line:0:40}... "
  done <"${CORRECTIONS_LOG}"
  if ((reflection_json_lines == 0)); then
    fail "every line of ${CORRECTIONS_LOG} is one JSON object, as the contract's table says" \
      "the file has no entries, so the claim is unverifiable"
  elif [[ -z "${reflection_bad_lines}" ]]; then
    pass "every line of ${CORRECTIONS_LOG} is one JSON object, as the contract's table says (${reflection_json_lines})"
  else
    fail "every line of ${CORRECTIONS_LOG} is one JSON object, as the contract's table says" \
      "does not parse as an object: ${reflection_bad_lines}"
  fi
fi

# --- The entries follow the contract -----------------------------------------

if ((${#reflection_entries[@]} > 0)); then
  pass "the reflections directory still holds at least one entry (${#reflection_entries[@]})"
else
  fail "the reflections directory still holds at least one entry" \
    "${REFLECTIONS_DIR} has only a README, so every rule below is asserted against nothing"
fi

# "One file per episode, named `YYYY-MM-DD-short-topic.md`." The form is read
# out of the contract rather than restated, so renaming the convention is
# checked against the files in the same commit.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
reflection_name_form="$(grep -oE '`[A-Z]{4}-[A-Z]{2}-[A-Z]{2}-[a-z-]+\.md`' "${REFLECTIONS_README}" |
  head -n 1 | tr -d '`')"
if [[ -z "${reflection_name_form}" ]]; then
  fail "the contract still states the filename form" \
    "${REFLECTIONS_README} no longer names a YYYY-MM-DD-topic form"
else
  pass "the contract still states the filename form: ${reflection_name_form}"
  reflection_name_regex="^$(sed -E 's/YYYY/[0-9]{4}/; s/MM/[0-9]{2}/; s/DD/[0-9]{2}/; s/short-topic/[a-z0-9-]+/; s/\.md$/\\.md/' <<<"${reflection_name_form}")$"
  for reflection_entry in "${reflection_entries[@]}"; do
    reflection_base="${reflection_entry##*/}"
    if [[ "${reflection_base}" =~ ${reflection_name_regex} ]]; then
      pass "the entry filename follows the form the contract states: ${reflection_base}"
    else
      fail "the entry filename follows the form the contract states: ${reflection_base}" \
        "does not match ${reflection_name_regex}"
    fi
  done
fi

# The date in the filename is the date in the heading. A reflection is written
# after the thing is settled, and the date is how a reader places it against the
# tree it describes -- two dates disagreeing makes that placement a guess.
for reflection_entry in "${reflection_entries[@]}"; do
  reflection_base="${reflection_entry##*/}"
  reflection_file_date="$(grep -oE '^[0-9]{4}-[0-9]{2}-[0-9]{2}' <<<"${reflection_base}")"
  reflection_heading_date="$(grep -m 1 -E '^# ' "${reflection_entry}" |
    grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}' | head -n 1)"
  assert_equal "the heading date of ${reflection_base} matches its filename" \
    "${reflection_heading_date}" "${reflection_file_date}"
done

# The template's parts, read out of the fenced block in the contract. The entry
# may carry them as bold labels or as headings -- what is asserted is that the
# part is there, since the template is what makes a reflection transfer rather
# than read as a story.
reflection_template="$(awk '
  /^```markdown$/ { in_template = 1; next }
  /^```$/ { in_template = 0 }
  in_template
' "${REFLECTIONS_README}")"
reflection_parts="$(grep -oE '^\*\*[^*]+\*\*' <<<"${reflection_template}" |
  sed -E 's/^\*\*//; s/\*\*$//; s/\.$//')"

if [[ -z "${reflection_parts}" ]]; then
  fail "the contract's template still names the parts a reflection carries" \
    "no bold labels in the template block of ${REFLECTIONS_README}"
else
  pass "the contract's template still names the parts a reflection carries ($(grep -c . <<<"${reflection_parts}"))"
  for reflection_entry in "${reflection_entries[@]}"; do
    reflection_base="${reflection_entry##*/}"
    reflection_entry_flat="$(reflection_flat "${reflection_entry}")"
    while IFS= read -r reflection_part; do
      [[ -n "${reflection_part}" ]] || continue
      if grep -Fq -- "${reflection_part}" <<<"${reflection_entry_flat}"; then
        pass "${reflection_base} carries the template's '${reflection_part}' part"
      else
        fail "${reflection_base} carries the template's '${reflection_part}' part" \
          "the phrase does not appear"
      fi
    done <<<"${reflection_parts}"
    assert_reflection_links "${reflection_entry}"
  done
fi

# "Prompts, transcripts, credentials, personal data, or host inventory -- no VM
# names, pool names, disk paths, or IP addresses." Quoted command output is
# expected here, which is exactly why the prohibition needs a check: the
# evidence a reflection stands on is pasted from a real host.
reflection_host_detail="$(grep -rnE '\b[0-9]{1,3}(\.[0-9]{1,3}){3}\b' "${REFLECTIONS_DIR}" |
  tr '\n' ' ' || true)"
if [[ -z "${reflection_host_detail}" ]]; then
  pass "no reflection carries an IP address, which the contract lists as host inventory"
else
  fail "no reflection carries an IP address, which the contract lists as host inventory" \
    "${reflection_host_detail}"
fi

# --- The 2026-09-03 entry's claims, resolved against the tree -----------------

if [[ ! -f "${REFLECTION_PAM_ENTRY}" ]]; then
  fail "the 2026-09-03 reflection is still here" \
    "${REFLECTION_PAM_ENTRY} is missing; the contract says a reflection that turns out to be wrong is corrected in place, not deleted"
else

reflection_pam_flat="$(reflection_flat "${REFLECTION_PAM_ENTRY}")"

# The section is an argument about a line number, so the line number is the
# claim. It has moved once already, from 166 to 188, and the transcript that
# deletes 166 is left in place as the evidence it is -- which means the pointer
# a reader acts on is the sentence, and the sentence is what is resolved here.
reflection_sed_line="$(grep -oE 'line [0-9]+ of today' <<<"${reflection_pam_flat}" |
  grep -oE '[0-9]+' | head -n 1)"
if [[ -z "${reflection_sed_line}" ]]; then
  fail "the reflection still points at the sed it is about by line number" \
    "no \"line N of today's Containerfile\" sentence in ${REFLECTION_PAM_ENTRY}"
else
  reflection_sed_text="$(sed -n "${reflection_sed_line}p" "${CONTAINERFILE}")"
  if [[ "${reflection_sed_text}" =~ ^[[:space:]]*# ]]; then
    fail "the line the reflection names is the sed that uncomments pam_wheel.so use_uid" \
      "${CONTAINERFILE}:${reflection_sed_line} is a comment line -- deleting it proves nothing, which is this section's own subject"
  elif grep -Fq -- 'pam_wheel.so use_uid' <<<"${reflection_sed_text}" &&
    grep -Fq -- 'sed -i' <<<"${reflection_sed_text}"; then
    pass "the line the reflection names is the sed that uncomments pam_wheel.so use_uid (${CONTAINERFILE}:${reflection_sed_line})"
  else
    fail "the line the reflection names is the sed that uncomments pam_wheel.so use_uid" \
      "${CONTAINERFILE}:${reflection_sed_line} is: ${reflection_sed_text}"
  fi
fi

# How many comments carry the string is the other half of the same argument, and
# it is stated in two places: the reflection's correction, and this file's own
# `assert_present` comment. Both are counted against the Containerfile, so the
# pair cannot go stale together again.
reflection_pam_comments="$(grep -cE '^[[:space:]]*#.*pam_wheel\.so use_uid' "${CONTAINERFILE}")"
reflection_pam_word="$(grep -oE 'appears in [a-z]+ comment rather than' <<<"${reflection_pam_flat}" |
  awk '{print $3}')"
assert_equal "the reflection's correction counts the comments that carry pam_wheel.so use_uid" \
  "${reflection_pam_word}" "$(number_word "${reflection_pam_comments}")"

if [[ ! -f "${INVARIANTS_SELF}" ]]; then
  fail "assert_present's own comment counts them the same way" "${INVARIANTS_SELF} is missing"
else
  # Only the helper's own comment block, not the whole file: the extraction
  # pattern below spells the phrase it looks for, so searching everything would
  # let this assertion be satisfied by its own source after the comment is gone.
  reflection_helper_comment="$(sed -n '1,130p' "${INVARIANTS_SELF}" |
    sed -E 's/^[[:space:]]*#[[:space:]]?//' | tr '\n' ' ' | tr -s ' ')"
  reflection_helper_word="$(grep -oE 'uncomments it and in [a-z]+ comment' <<<"${reflection_helper_comment}" |
    awk '{print $5}')"
  assert_equal "assert_present's own comment counts them the same way" \
    "${reflection_helper_word}" "$(number_word "${reflection_pam_comments}")"
fi

# The other example the same paragraph gives.
reflection_sshd_active="$(grep -cE '^[^#]*PermitRootLogin prohibit-password' "${CONTAINERFILE}")"
assert_equal "the sshd drop-in the reflection names is still one active Containerfile line" \
  "${reflection_sshd_active}" "1"

reflection_sshd_comments="$(grep -cE '^[[:space:]]*#.*PermitRootLogin prohibit-password' "${CONTAINERFILE}")"
if ((reflection_sshd_comments > 0)); then
  pass "and is still restated in a comment, which is what makes a plain grep satisfiable by the explanation (${reflection_sshd_comments})"
else
  fail "and is still restated in a comment, which is what makes a plain grep satisfiable by the explanation" \
    "no comment line in ${CONTAINERFILE} carries PermitRootLogin prohibit-password, so the reflection's example is no longer true of this tree"
fi

# Section 2's fix: "Both affected sites use a here-string and no pipeline." A
# pipeline reintroduced at either site brings back a check that fails roughly
# one run in eight on a tree that is perfectly fine.
reflection_assert_body="$(awk '
  /^assert_present\(\) \{/ { in_body = 1 }
  in_body { print }
  in_body && /^\}/ { exit }
' "${INVARIANTS_SELF}")"
if [[ -z "${reflection_assert_body}" ]]; then
  fail "assert_present, the first site the reflection names, still exists" \
    "no assert_present definition in ${INVARIANTS_SELF}"
else
  # Comment lines are stripped for the same reason assert_present strips them,
  # and this assertion is the case that proves the point: the comment inside
  # that function spells out the pipeline it does not use, so a search over the
  # whole body finds the *explanation* of the shape and reports the shape.
  reflection_assert_code="$(grep -Ev '^[[:space:]]*#' <<<"${reflection_assert_body}")"
  if grep -Fq -- '<<<' <<<"${reflection_assert_code}"; then
    pass "assert_present still matches from a here-string, as the reflection says"
  else
    fail "assert_present still matches from a here-string, as the reflection says" \
      "no here-string in the function body"
  fi
  if grep -Eq '\|[[:space:]]*grep' <<<"${reflection_assert_code}"; then
    fail "assert_present still pipes nothing into grep, as the reflection says" \
      "a pipeline into grep is back: under pipefail, grep -q's SIGPIPE on the upstream makes a satisfied assertion report failure"
  else
    pass "assert_present still pipes nothing into grep, as the reflection says"
  fi
fi

if grep -Eq '^mismatch_branch="\$\(' "${INVARIANTS_SELF}"; then
  pass "the mismatch_branch assignment, the second site the reflection names, still exists"
else
  fail "the mismatch_branch assignment, the second site the reflection names, still exists" \
    "no mismatch_branch assignment in ${INVARIANTS_SELF}"
fi

if grep -Eq 'grep [^|]*<<<"\$\{mismatch_branch\}"' "${INVARIANTS_SELF}"; then
  pass "and still reads it through a here-string rather than a pipeline"
else
  fail "and still reads it through a here-string rather than a pipeline" \
    "mismatch_branch is no longer matched from a here-string"
fi

# The probe the intermittent failure was found with names a real Containerfile
# line. A probe against a line that no longer exists would have failed for a
# reason that has nothing to do with SIGPIPE.
reflection_probe="$(grep -oE 'ARG [A-Z_]+=' "${REFLECTION_PAM_ENTRY}" | head -n 1)"
if [[ -z "${reflection_probe}" ]]; then
  fail "the Containerfile line the reflection's race probe used is still there" \
    "${REFLECTION_PAM_ENTRY} no longer names an ARG"
else
  assert_present "the Containerfile line the reflection's race probe used is still there (${reflection_probe})" \
    "${CONTAINERFILE}" "^${reflection_probe}"
fi

# Section 3: the workflow fix. The step name, the ref it pins, the permissions
# the token carries and the script that would have been run are four hand copies
# of .github/workflows/ai-fix.yml, and the section stops being about this
# repository the moment any of them stops matching.
# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
reflection_step="$(grep -oE 'the `[^`]+` step' <<<"${reflection_pam_flat}" | head -n 1 |
  sed -E 's/^the `//; s/` step$//')"
if [[ -z "${reflection_step}" ]]; then
  fail "the checkout step the reflection names still exists in ${AI_FIX_WORKFLOW}" \
    "${REFLECTION_PAM_ENTRY} no longer names a step"
elif grep -Fq -- "- name: ${reflection_step}" "${AI_FIX_WORKFLOW}"; then
  pass "the checkout step the reflection names still exists in ${AI_FIX_WORKFLOW}: ${reflection_step}"
else
  fail "the checkout step the reflection names still exists in ${AI_FIX_WORKFLOW}" \
    "no step is named ${reflection_step}"
fi

# shellcheck disable=SC2016  # the ${{ }} expression is the document's own text, matched literally
reflection_ref="$(grep -oE '`ref: \$\{\{[^`]+`' <<<"${reflection_pam_flat}" | head -n 1 | tr -d '`')"
if [[ -z "${reflection_ref}" ]]; then
  fail "the checkout still pins the ref the reflection says it pins" \
    "${REFLECTION_PAM_ENTRY} no longer quotes a ref"
elif grep -Fq -- "${reflection_ref}" "${AI_FIX_WORKFLOW}"; then
  pass "the checkout still pins the ref the reflection says it pins: ${reflection_ref}"
else
  fail "the checkout still pins the ref the reflection says it pins" \
    "${AI_FIX_WORKFLOW} does not carry: ${reflection_ref}"
fi

# shellcheck disable=SC2016  # the backticks are the document's own markup, matched literally
reflection_perms="$(grep -oE '`[a-z-]+: write`' <<<"${reflection_pam_flat}" | tr -d '`' | sort -u)"
if [[ -z "${reflection_perms}" ]]; then
  fail "the job still carries the write permissions that made the reflection's scenario possible" \
    "${REFLECTION_PAM_ENTRY} no longer names them"
else
  while IFS= read -r reflection_perm; do
    [[ -n "${reflection_perm}" ]] || continue
    if grep -Eq "^[[:space:]]+${reflection_perm}\$" "${AI_FIX_WORKFLOW}"; then
      pass "the job still carries the permission the reflection names: ${reflection_perm}"
    else
      fail "the job still carries the permission the reflection names: ${reflection_perm}" \
        "${AI_FIX_WORKFLOW} no longer requests it, so the section describes a token this workflow does not hold"
    fi
  done <<<"${reflection_perms}"
fi

reflection_script="$(grep -oE '\./scripts/[a-z0-9-]+\.sh' <<<"${reflection_pam_flat}" | head -n 1)"
if [[ -z "${reflection_script}" ]]; then
  fail "the script the reflection's scenario runs exists and is executable" \
    "${REFLECTION_PAM_ENTRY} no longer names a script"
else
  if [[ -x "${reflection_script}" ]]; then
    pass "the script the reflection's scenario runs exists and is executable: ${reflection_script}"
  else
    fail "the script the reflection's scenario runs exists and is executable" \
      "${reflection_script} is missing or not executable"
  fi
  if grep -Fq -- "${reflection_script}" "${AI_FIX_WORKFLOW}"; then
    pass "and is still what ${AI_FIX_WORKFLOW} runs, which is what put it behind that token"
  else
    fail "and is still what ${AI_FIX_WORKFLOW} runs, which is what put it behind that token" \
      "${AI_FIX_WORKFLOW} no longer runs ${reflection_script}"
  fi
fi

# "The rule had been written down two pull requests earlier." The reflection
# credits the policy with the rule the workflow was not applying to itself; both
# sides are checked, so deleting the rule from either fails here rather than
# leaving a reflection that credits a document with a sentence it no longer has.
reflection_security_flat="$(reflection_flat "${SECURITY_AI_DOC}")"
for reflection_policy_phrase in "diff under review" "base revision"; do
  if ! grep -Fq -- "${reflection_policy_phrase}" <<<"${reflection_pam_flat}"; then
    fail "${SECURITY_AI_DOC} still states the rule the reflection credits it with: ${reflection_policy_phrase}" \
      "the reflection no longer states it either"
  elif grep -Fq -- "${reflection_policy_phrase}" <<<"${reflection_security_flat}"; then
    pass "${SECURITY_AI_DOC} still states the rule the reflection credits it with: ${reflection_policy_phrase}"
  else
    fail "${SECURITY_AI_DOC} still states the rule the reflection credits it with: ${reflection_policy_phrase}" \
      "the phrase is gone from the policy"
  fi
done

# The honest limit: a step with the right shape and the wrong effect passes a
# static check, and only the VM procedure settles it. That procedure is what
# CLAUDE.md is.
if grep -qE '^# .*VM' "CLAUDE.md"; then
  pass "CLAUDE.md is still the VM procedure the reflection's honest limit defers to"
else
  fail "CLAUDE.md is still the VM procedure the reflection's honest limit defers to" \
    "CLAUDE.md's title no longer names a VM, so the only thing that settles what a static check cannot is unclear"
fi

fi

fi

# ---------------------------------------------------------------------------
group "Always-on agent instructions (.cursor/rules/arch-bootc-safety.mdc and .claude/skills/validate-change/SKILL.md are pointers into this tree)"

# Two files in this repository are read by a coding agent before it edits
# anything here, and every claim in both is a pointer rather than prose: at an
# AGENTS.md section, at a Justfile recipe, at a control in the Containerfile,
# at a permission array in .claude/settings.json. A pointer can dangle with
# nothing turning red, and one already had -- the skill told an agent to
# validate with `./tests/run-tests.sh`, which enforces neither the per-script
# coverage floors nor any assertion in this file, so following it exactly
# produced a green local run and a red CI one.
#
# The join below is the same one tests/test-pr-review-state.sh makes for
# .github/'s hand-written agent files. These two serve two other tools and were
# never added to that set.
AGENT_CURSOR_RULE=".cursor/rules/arch-bootc-safety.mdc"
AGENT_SKILL=".claude/skills/validate-change/SKILL.md"
AGENT_POLICY_DOC="AGENTS.md"
AGENT_CONTRIB_DOC="CONTRIBUTING.md"
AGENT_SETTINGS=".claude/settings.json"

# Markdown wraps. A phrase that reads as one clause in the rendered file can be
# split across two source lines -- `daily pacman cache bust` is, today -- so
# every phrase match below runs against the whitespace-squashed file.
agent_squash() {
  tr '\n' ' ' <"$1" | tr -s '[:space:]' ' '
}

agent_files_present=1
for agent_file in "${AGENT_CURSOR_RULE}" "${AGENT_SKILL}"; do
  if git ls-files --error-unmatch -- "${agent_file}" >/dev/null 2>&1; then
    pass "${agent_file} is committed"
  else
    fail "${agent_file} is committed" \
      "the file an agent is loaded with is missing from the tree, so nothing below can be joined to it"
    agent_files_present=0
  fi
done

if ((agent_files_present)); then

agent_skill_flat="$(agent_squash "${AGENT_SKILL}")"
agent_rule_flat="$(agent_squash "${AGENT_CURSOR_RULE}")"

# The rule is only load-bearing because Cursor reads it unprompted. If that
# stops being true the rest of this section is about a file nobody opens.
if grep -Eq '^alwaysApply:[[:space:]]*true[[:space:]]*$' "${AGENT_CURSOR_RULE}"; then
  pass "${AGENT_CURSOR_RULE} still applies to every change (alwaysApply: true)"
else
  fail "${AGENT_CURSOR_RULE} still applies to every change (alwaysApply: true)" \
    "the rule is no longer always-on, so an agent editing this repository may never see it"
fi

# --- The suite the skill names ---------------------------------------------
#
# The skill's "Always safe when relevant" list names one repository suite. That
# name is expanded through the Justfile and compared to the ./tests/*.sh
# commands .github/workflows/build.yml actually runs -- both directions, so
# naming a command CI does not run fails as loudly as omitting one it does.
# shellcheck disable=SC2016 # the backticks are Markdown, not a command substitution
agent_skill_suite="$(grep -oE '^- Run `just [a-z-]+`' "${AGENT_SKILL}" | head -n 1 | grep -oE 'just [a-z-]+')"
if [[ -z "${agent_skill_suite}" ]]; then
  fail "${AGENT_SKILL} names a Justfile recipe as the repository suite to run" \
    "no 'Run \`just <recipe>\`' bullet found; a raw script name skips whatever the recipe adds around it"
else
  pass "${AGENT_SKILL} names a Justfile recipe as the repository suite to run: ${agent_skill_suite}"

  agent_recipe="${agent_skill_suite#just }"
  agent_recipe_body="$(awk -v recipe="^${agent_recipe}:" '
    $0 ~ recipe { inrecipe = 1; next }
    inrecipe && /^[^[:space:]]/ { inrecipe = 0 }
    inrecipe { print }
  ' "${JUSTFILE}" | grep -Ev '^[[:space:]]*#')"

  agent_recipe_cmds="$(grep -oE '\./tests/[a-z-]+\.sh' <<<"${agent_recipe_body}" | sort -u | tr '\n' ' ')"
  # Every ./tests/*.sh command build.yml runs, taken from its `run:` lines,
  # except the advisory mutation job's: it needs a base revision and only
  # reads the lines a pull request changes, so it is not part of the suite.
  agent_ci_cmds="$(grep -oE '^[[:space:]]*run:[[:space:]]*\./tests/[a-z-]+\.sh' "${BUILD_WORKFLOW}" \
    | grep -oE '\./tests/[a-z-]+\.sh' | grep -vxF './tests/mutation-check.sh' | sort -u | tr '\n' ' ')"

  if [[ -z "${agent_ci_cmds}" ]]; then
    fail "${BUILD_WORKFLOW} still runs at least one ./tests/*.sh command directly" \
      "nothing to compare the skill's suite against"
  else
    assert_equal "\`${agent_skill_suite}\` expands to exactly the ./tests/*.sh commands ${BUILD_WORKFLOW} runs" \
      "${agent_recipe_cmds}" "${agent_ci_cmds}"
  fi

  # And that the skill says which commands those are, so a reader is told what
  # the recipe costs rather than having to open the Justfile to find out.
  for agent_ci_cmd in ${agent_ci_cmds}; do
    if grep -Fq -- "\`${agent_ci_cmd}\`" <<<"${agent_skill_flat}"; then
      pass "${AGENT_SKILL} names the command the suite runs: ${agent_ci_cmd}"
    else
      fail "${AGENT_SKILL} names the command the suite runs: ${agent_ci_cmd}" \
        "the skill calls the suite always-safe without saying what it executes"
    fi
  done

  # "Always safe" and "asks for a prompt" cannot both be true.
  if jq -e --arg cmd "Bash(${agent_skill_suite})" \
    '.permissions.allow | index($cmd) != null' "${AGENT_SETTINGS}" >/dev/null 2>&1; then
    pass "${AGENT_SETTINGS} allows \`${agent_skill_suite}\` unprompted, matching the skill calling it always safe"
  else
    fail "${AGENT_SETTINGS} allows \`${agent_skill_suite}\` unprompted, matching the skill calling it always safe" \
      "the skill lists a command under 'Always safe when relevant' that the permission file does not pre-approve"
  fi
fi

# --- The gate the skill puts a prompt in front of ---------------------------
#
# `just lint` is the one repository recipe the skill holds behind consent, and
# it gives a reason: sudo, and a disposable container. Both halves are checked
# against the recipe body, so a recipe that stops doing either leaves the skill
# explaining a cost that is no longer there -- and the permission file has to
# agree that it prompts at all.
if jq -e '.permissions.ask | index("Bash(just lint)") != null' "${AGENT_SETTINGS}" >/dev/null 2>&1; then
  pass "${AGENT_SETTINGS} asks before \`just lint\`, matching the skill's separate consent gate"
else
  fail "${AGENT_SETTINGS} asks before \`just lint\`, matching the skill's separate consent gate" \
    "the skill says to ask before a command the permission file no longer prompts for"
fi

agent_lint_body="$(awk '
  /^lint:/ { inrecipe = 1; next }
  inrecipe && /^[^[:space:]]/ { inrecipe = 0 }
  inrecipe { print }
' "${JUSTFILE}" | grep -Ev '^[[:space:]]*#')"

# shellcheck disable=SC2016 # the backticks are the skill's Markdown around sudo
if grep -Fq 'invokes `sudo`' <<<"${agent_skill_flat}"; then
  if grep -Eq 'sudo ' <<<"${agent_lint_body}"; then
    pass "the \`lint\` recipe still invokes sudo, which is the reason the skill gives for gating it"
  else
    fail "the \`lint\` recipe still invokes sudo, which is the reason the skill gives for gating it" \
      "the skill asks for consent on a ground the recipe no longer has"
  fi
else
  fail "${AGENT_SKILL} still states sudo as a reason to gate \`just lint\`" \
    "the reason for the gate is gone from the skill, so the gate reads as arbitrary"
fi

if grep -Fq 'builds a disposable container' <<<"${agent_skill_flat}"; then
  if grep -Eq 'build -q -t' <<<"${agent_lint_body}"; then
    pass "the \`lint\` recipe still builds a disposable container, the skill's second reason for gating it"
  else
    fail "the \`lint\` recipe still builds a disposable container, the skill's second reason for gating it" \
      "the skill asks for consent on a ground the recipe no longer has"
  fi
else
  fail "${AGENT_SKILL} still states the disposable container as a reason to gate \`just lint\`" \
    "the reason for the gate is gone from the skill, so the gate reads as arbitrary"
fi

# --- Every backticked token in the skill is a claim about something ----------
#
# Classified exhaustively rather than pattern-matched: a repository path must be
# committed, a `just <recipe>` must exist in the Justfile, a privileged command
# must be in .claude/settings.json's `ask` array, and a check must be one
# AGENTS.md or CONTRIBUTING.md asks for. A token that is none of those is a new
# kind of claim nothing has decided how to check, and it fails here rather than
# being silently skipped -- which is how the run-tests.sh bullet survived.
agent_classify_token() {
  local token="$1"
  local path="${token#./}"

  if git ls-files --error-unmatch -- "${path}" >/dev/null 2>&1; then
    printf 'committed path'
    return
  fi
  if [[ "${path}" == */ ]] && [[ -n "$(git ls-files -- "${path}")" ]]; then
    printf 'committed directory'
    return
  fi
  if [[ "${token}" =~ ^just\ ([a-z-]+)$ ]] \
    && grep -Eq "^${BASH_REMATCH[1]}[ :]" "${JUSTFILE}"; then
    printf 'Justfile recipe'
    return
  fi
  if jq -e --arg token "${token}" '
    .permissions.ask
    | map(select(. == "Bash(" + $token + ")"
              or . == "Bash(" + $token + "*)"
              or . == "Bash(" + $token + " *)"))
    | length > 0' "${AGENT_SETTINGS}" >/dev/null 2>&1; then
    printf 'gated privileged command'
    return
  fi
  if grep -Fq -- "\`${token}\`" "${AGENT_POLICY_DOC}" \
    || grep -Fq -- "\`${token}\`" "${AGENT_CONTRIB_DOC}"; then
    printf 'check %s or %s asks for' "${AGENT_POLICY_DOC}" "${AGENT_CONTRIB_DOC}"
    return
  fi
  printf 'unclassified'
}

# shellcheck disable=SC2016 # the backticks are the delimiter being searched for
agent_skill_tokens="$(grep -oE '`[^`]+`' "${AGENT_SKILL}" | tr -d '`' | sort -u)"
if [[ -z "${agent_skill_tokens}" ]]; then
  fail "${AGENT_SKILL} still states its checks as backticked commands and paths" \
    "no backticked token found, so the classification below would vacuously pass"
else
  while IFS= read -r agent_token; do
    [[ -n "${agent_token}" ]] || continue
    agent_token_class="$(agent_classify_token "${agent_token}")"
    if [[ "${agent_token_class}" == "unclassified" ]]; then
      fail "every backticked token in ${AGENT_SKILL} is a claim this file knows how to check: \`${agent_token}\`" \
        "not a committed path, not a Justfile recipe, not in ${AGENT_SETTINGS}'s ask array, and not a check ${AGENT_POLICY_DOC} or ${AGENT_CONTRIB_DOC} names"
    else
      pass "\`${agent_token}\` in ${AGENT_SKILL} is a ${agent_token_class}"
    fi
  done <<<"${agent_skill_tokens}"
fi

# --- The rule's never-weaken list is joined to what implements it ------------
#
# assert_present strips full-line comments first, and that is the point here:
# every one of these controls is described in a rationale comment using the
# same words as the instruction that implements it, so a plain grep is
# satisfied by the *explanation* of a control that has been deleted.
agent_safeguards=(
  # Each pattern names the instruction that *applies* the control, not the
  # control's own spelling. The spelling appears more than once in the file --
  # `pam_wheel.so use_uid` is in the sed that enables it and again in the grep
  # that verifies the edit -- so a pattern matching the bare name is satisfied
  # by the other occurrence and passes on a tree where the control was removed.
  # Both of those were observed passing a weaker form of this list.
  "root-login protections|${CONTAINERFILE}|printf 'PermitRootLogin prohibit-password\\\\n' > /etc/ssh/sshd_config\\.d/"
  "root-login protections|${CONTAINERFILE}|s/\\^#auth.*use_uid/auth[[:space:]]+required[[:space:]]+pam_wheel\\.so use_uid/"
  "root-login protections|${CONTAINERFILE}|is not active in \\\$\\{pamfile\\} after the edit"
  "root-login protections|${CONTAINERFILE}|passwd --expire root"
  "signature policy|${POLICY}|\"type\": \"sigstoreSigned\""
  "signature policy|${CONTAINERFILE}|COPY cosign\\.pub"
  "daily pacman cache bust|${CONTAINERFILE}|cache-bust \\\$\\{PACMAN_CACHE_BUST\\}"
  "bootc provenance|${CONTAINERFILE}|\\\$\\{bootc_head\\}. != .\\\$\\{BOOTC_COMMIT\\}"
  "systemd enablement rules|${CONTAINERFILE}|ln -sf /usr/lib/systemd/system/.*\\.wants/"
)

for agent_safeguard in "${agent_safeguards[@]}"; do
  agent_phrase="${agent_safeguard%%|*}"
  agent_rest="${agent_safeguard#*|}"
  agent_sg_file="${agent_rest%%|*}"
  agent_sg_pattern="${agent_rest#*|}"

  if ! grep -Fq -- "${agent_phrase}" <<<"${agent_rule_flat}"; then
    fail "${AGENT_CURSOR_RULE} still refuses to weaken: ${agent_phrase}" \
      "the always-on rule no longer names it, so the safeguard is unguarded on the instruction side"
    continue
  fi
  assert_present "the control behind the rule's \"${agent_phrase}\" is still present in ${agent_sg_file}: ${agent_sg_pattern}" \
    "${agent_sg_file}" "${agent_sg_pattern}" \
    "no active line in ${agent_sg_file} matches ${agent_sg_pattern}, so the rule protects something that is gone"
done

# --- Both directions on AGENTS.md's guardrail list ---------------------------
#
# The rule is a summary of AGENTS.md's "Repository-specific correctness
# guardrails". The subsections are read out of the document rather than listed
# here, so a seventh guardrail fails until the always-on rule learns about it,
# and deleting one from AGENTS.md fails while the rule still claims it.
agent_guardrail_phrase() {
  # shellcheck disable=SC2016 # the backticks below are the rule's Markdown around Containerfile
  case "$1" in
  "The comments are part of the product") printf 'rationale comments in `Containerfile`' ;;
  "Do not weaken the image's security model") printf 'root-login protections' ;;
  "Package freshness and the build cache") printf 'pacman cache bust' ;;
  "bootc provenance") printf 'bootc provenance' ;;
  "Service enablement policy") printf 'systemd enablement rules' ;;
  "Flavors are separate paths") printf 'Validate each affected flavor independently' ;;
  *) printf '' ;;
  esac
}

agent_guardrails="$(awk '
  /^## Repository-specific correctness guardrails/ { inguardrails = 1; next }
  inguardrails && /^## / { inguardrails = 0 }
  inguardrails && /^### / { sub(/^### /, ""); print }
' "${AGENT_POLICY_DOC}")"

if [[ -z "${agent_guardrails}" ]]; then
  fail "${AGENT_POLICY_DOC} still has a 'Repository-specific correctness guardrails' section with subsections" \
    "nothing to compare the always-on rule against"
else
  agent_seen_guardrails=""
  while IFS= read -r agent_guardrail; do
    [[ -n "${agent_guardrail}" ]] || continue
    agent_seen_guardrails+="${agent_guardrail}"$'\n'
    agent_expected_phrase="$(agent_guardrail_phrase "${agent_guardrail}")"
    if [[ -z "${agent_expected_phrase}" ]]; then
      fail "${AGENT_CURSOR_RULE} covers every guardrail ${AGENT_POLICY_DOC} states: ${agent_guardrail}" \
        "this guardrail is new here; add the phrase the always-on rule carries it under, or the rule summarises a policy it does not cover"
    elif grep -Fq -- "${agent_expected_phrase}" <<<"${agent_rule_flat}"; then
      pass "${AGENT_CURSOR_RULE} covers ${AGENT_POLICY_DOC}'s guardrail: ${agent_guardrail}"
    else
      fail "${AGENT_CURSOR_RULE} covers ${AGENT_POLICY_DOC}'s guardrail: ${agent_guardrail}" \
        "the rule no longer contains: ${agent_expected_phrase}"
    fi
  done <<<"${agent_guardrails}"

  # The other direction: a heading this file knows a phrase for must still be a
  # heading, so a guardrail deleted from the policy cannot leave the rule (and
  # the mapping above) quietly claiming it.
  while IFS= read -r agent_known_guardrail; do
    [[ -n "${agent_known_guardrail}" ]] || continue
    if grep -Fxq -- "${agent_known_guardrail}" <<<"${agent_seen_guardrails}"; then
      pass "${AGENT_POLICY_DOC} still states the guardrail the rule is mapped to: ${agent_known_guardrail}"
    else
      fail "${AGENT_POLICY_DOC} still states the guardrail the rule is mapped to: ${agent_known_guardrail}" \
        "no '### ${agent_known_guardrail}' subsection remains, so the mapping above is dead and checks nothing"
    fi
  done <<<"The comments are part of the product
Do not weaken the image's security model
Package freshness and the build cache
bootc provenance
Service enablement policy
Flavors are separate paths"
fi

# The rule defers to AGENTS.md as the authoritative policy, and the skill opens
# with the same instruction. Both are pointers at a file that has to exist.
for agent_pointer_file in "${AGENT_CURSOR_RULE}" "${AGENT_SKILL}"; do
  if grep -Fq "\`${AGENT_POLICY_DOC}\`" "${agent_pointer_file}"; then
    pass "${agent_pointer_file} still hands the agent to ${AGENT_POLICY_DOC} first"
  else
    fail "${agent_pointer_file} still hands the agent to ${AGENT_POLICY_DOC} first" \
      "the file no longer names the authoritative policy, so its own summary becomes the whole instruction"
  fi
done

fi

# ---------------------------------------------------------------------------
group "VM test procedure (CLAUDE.md: 'Non-negotiable safety rules' for any VM an agent creates)"

# AGENTS.md calls CLAUDE.md "binding", docs/risk-tiers.md requires T3 evidence
# to follow it "exactly", and the validate-change skill hands an agent to it.
# Nothing read it as a subject: the Reflections group above checks only that
# its title still names a VM. Two of its copy-pasteable commands had drifted
# with nothing turning red. The preflight fence inventoried qemu:///session
# alone while the sentence above it asked for "zero collision against both
# connections", and the auto-pool cleanup chained `... pool-destroy <name> &&
# pool-undefine <name>`, whose second half is not a command at all -- run as
# written it leaves the pool defined with autostart on, which is the leftover
# that gotcha exists to prevent.
#
# Everything below reads CLAUDE.md's code -- every fence line and every inline
# span -- as commands and joins them to what they depend on: the permission
# file that gates them, docs/vm-workflow.md's VM, the Justfile's installer, the
# Containerfile's sshd drop-in, the package list, and build.yml's labels.
VM_DOC="CLAUDE.md"
VM_SETTINGS=".claude/settings.json"
VM_WORKFLOW_DOC="docs/vm-workflow.md"

# One code snippet per line: each fence body line, then each inline span of
# the prose with the fences removed. Prose is squashed first because Markdown
# wraps, and a span split across two source lines is still one command.
vm_doc_snippets() {
  awk '
    /^[[:space:]]*```/ { infence = !infence; next }
    infence { sub(/^[[:space:]]+/, ""); if ($0 != "") print }
  ' "${VM_DOC}"
  # shellcheck disable=SC2016 # the backticks are Markdown, not expansions
  awk '/^[[:space:]]*```/ { infence = !infence; next } !infence' "${VM_DOC}" |
    tr '\n' ' ' | tr -s '[:space:]' ' ' | grep -oE '`[^`]+`' | tr -d '`'
}

# Each snippet split into the commands it chains, one per line, trimmed.
vm_doc_segments() {
  vm_doc_snippets | sed -E 's/ *(&&|\|\||;|\|) */\n/g' | sed -E 's/^ +//; s/ +$//' |
    grep -v '^$'
}

if [[ ! -f "${VM_DOC}" ]] || ! command -v jq >/dev/null 2>&1; then
  fail "${VM_DOC} and jq are available" \
    "without both, none of the VM procedure's commands can be joined to anything"
else

vm_segments="$(vm_doc_segments)"
vm_allow="$(jq -r '.permissions.allow[]? // empty' "${VM_SETTINGS}")"
vm_deny="$(jq -r '.permissions.deny[]? // empty' "${VM_SETTINGS}")"
vm_rules="$(jq -r '.permissions | (.allow, .ask, .deny)[]? // empty' "${VM_SETTINGS}")"

if grep -q '^virsh ' <<<"${vm_segments}"; then
  pass "${VM_DOC}'s code still carries virsh commands to check"
else
  fail "${VM_DOC}'s code still carries virsh commands to check" \
    "the snippet reader found none, so every check below would pass on nothing"
fi

# The virsh verbs, derived rather than listed: every verb the permission file
# names on either connection. A verb standing at the head of a command is the
# `&& pool-undefine <name>` shape -- a virsh subcommand with no virsh in front.
vm_verbs="$(sed -nE 's/^Bash\(virsh (-c|--connect) qemu:\/\/\/[a-z]+ ([a-z-]+).*/\2/p' <<<"${vm_rules}" |
  LC_ALL=C sort -u)"
if [[ "$(grep -c . <<<"${vm_verbs}")" -ge 4 ]]; then
  pass "${VM_SETTINGS} still names the virsh verbs a bare-verb command is recognised by"
else
  fail "${VM_SETTINGS} still names the virsh verbs a bare-verb command is recognised by" \
    "found only: ${vm_verbs//$'\n'/ }"
fi
vm_bare=""
while IFS= read -r vm_segment; do
  [[ -z "${vm_segment}" ]] && continue
  vm_head="${vm_segment%% *}"
  if grep -qxF -- "${vm_head}" <<<"${vm_verbs}"; then
    vm_bare+="[${vm_segment}] "
  fi
done <<<"${vm_segments}"
assert_equal "no command in ${VM_DOC} starts with a bare virsh verb" "${vm_bare}" ""

# "Create and manage VMs on qemu:///session only." A virsh command that names
# no connection runs against whatever libvirt defaults to, which for a root
# shell is qemu:///system.
vm_unnamed=""
vm_system=""
vm_denied=""
while IFS= read -r vm_segment; do
  [[ "${vm_segment}" == virsh\ * ]] || continue
  if [[ ! "${vm_segment}" =~ ^virsh\ (-c|--connect)\ qemu:///(session|system)\  ]]; then
    vm_unnamed+="[${vm_segment}] "
    continue
  fi
  # "Never mutate qemu:///system": the only system commands the procedure may
  # carry are the read-only inventories the permission file allows verbatim.
  if [[ "${BASH_REMATCH[2]}" == "system" ]] &&
    ! grep -qxF -- "Bash(${vm_segment})" <<<"${vm_allow}"; then
    vm_system+="[${vm_segment}] "
  fi
  while IFS= read -r vm_rule; do
    [[ "${vm_rule}" == Bash\(*\) ]] || continue
    vm_glob="${vm_rule#Bash(}"
    vm_glob="${vm_glob%)}"
    # shellcheck disable=SC2053 # the rule is a glob on purpose
    if [[ "${vm_segment}" == ${vm_glob} ]]; then
      vm_denied+="[${vm_segment} ~ ${vm_rule}] "
    fi
  done <<<"${vm_deny}"
done <<<"${vm_segments}"
assert_equal "every virsh command in ${VM_DOC} names its connection" "${vm_unnamed}" ""
assert_equal "every qemu:///system command in ${VM_DOC} is a read-only inventory ${VM_SETTINGS} allows" \
  "${vm_system}" ""
assert_equal "no command in ${VM_DOC} is one ${VM_SETTINGS} denies" "${vm_denied}" ""

# The gotchas quote virt-install fragments too (`virt-install --disk
# path=<absolute path>`), so the rule is on the ones that name a connection:
# there has to be one, and none may name another.
vm_virt_install="$(grep -E '^virt-install .*--connect' <<<"${vm_segments}")"
if [[ -n "${vm_virt_install}" ]] &&
  ! grep -qv -- '--connect qemu:///session ' <<<"${vm_virt_install}"; then
  pass "every virt-install in ${VM_DOC} that names a connection targets qemu:///session"
else
  fail "every virt-install in ${VM_DOC} that names a connection targets qemu:///session" \
    "found: ${vm_virt_install:-none}"
fi

# "zero collision against both connections": the preflight fence is the
# inventory an agent actually runs, so it has to be exactly the read-only
# inventories the permission file allows -- which are what docs/quality.md
# says exist "precisely so a new VM cannot collide with something real".
vm_preflight="$(awk '
  /Enumerate existing VMs/ { armed = 1 }
  armed && /^[[:space:]]*```/ { if (infence) exit; infence = 1; next }
  infence { sub(/^[[:space:]]+/, ""); if ($0 != "") print }
' "${VM_DOC}" | LC_ALL=C sort -u)"
vm_inventory_rules="$(sed -nE 's/^Bash\((virsh -c qemu:\/\/\/[a-z]+ (list|pool-list) --all --name)\)$/\1/p' <<<"${vm_allow}" |
  LC_ALL=C sort -u)"
if [[ -n "${vm_preflight}" ]]; then
  pass "${VM_DOC} still has a preflight inventory fence"
else
  fail "${VM_DOC} still has a preflight inventory fence" \
    "no fence follows 'Enumerate existing VMs'"
fi
assert_equal "${VM_DOC}'s preflight fence is exactly the read-only inventories ${VM_SETTINGS} allows" \
  "${vm_preflight//$'\n'/ | }" "${vm_inventory_rules//$'\n'/ | }"
for vm_connection in session system; do
  if grep -q "qemu:///${vm_connection} " <<<"${vm_preflight}"; then
    pass "${VM_DOC}'s preflight inventories qemu:///${vm_connection}"
  else
    fail "${VM_DOC}'s preflight inventories qemu:///${vm_connection}" \
      "the text asks for zero collision against both connections"
  fi
done

# "never touch `arch-bootc-local`. That is the user's own VM, created by
# following docs/vm-workflow.md ... even though docs/vm-workflow.md contains a
# delete-and-recreate snippet". Both halves are claims about the other page.
vm_flat="$(tr '\n' ' ' <"${VM_DOC}" | tr -s '[:space:]' ' ')"
# shellcheck disable=SC2016 # the backticks are Markdown, not expansions
vm_protected="$(grep -oE 'never touch `[^`]+`' <<<"${vm_flat}" | sed -E 's/.*`([^`]+)`/\1/' | head -n1)"
vm_workflow_name="$(sed -nE 's/^[[:space:]]*--name ([^ ]+).*/\1/p' "${VM_WORKFLOW_DOC}" | head -n1)"
if [[ -n "${vm_protected}" ]]; then
  assert_equal "the VM ${VM_DOC} protects is the one ${VM_WORKFLOW_DOC} creates" \
    "${vm_protected}" "${vm_workflow_name}"
  for vm_verb in destroy undefine; do
    if grep -Eq "^virsh -c qemu:///session ${vm_verb} ${vm_protected}( |$)" "${VM_WORKFLOW_DOC}"; then
      pass "${VM_WORKFLOW_DOC} still holds the delete-and-recreate snippet ${VM_DOC} warns about: ${vm_verb}"
    else
      fail "${VM_WORKFLOW_DOC} still holds the delete-and-recreate snippet ${VM_DOC} warns about: ${vm_verb}" \
        "the warning is about a snippet that is no longer there"
    fi
  done
else
  fail "${VM_DOC} still names the user's VM it must never touch" \
    "no 'never touch \`<name>\`' in the file"
fi

# Step 3's installer: every flag it names must be one the Justfile's own
# installer line passes, and --via-loopback -- "Disk images only ever go
# through --via-loopback" -- must be in both.
vm_install="$(grep -E '^bootc install to-disk ' <<<"${vm_segments}" | head -n1)"
vm_just_install="$(grep -Ev '^[[:space:]]*#' "${JUSTFILE}" | grep -E 'bootc install to-disk ' | head -n1 |
  sed -E 's/^[[:space:]]+//')"
vm_flags_missing=""
while IFS= read -r vm_flag; do
  [[ -z "${vm_flag}" ]] && continue
  grep -qE -- "(^| )${vm_flag}( |=|$)" <<<"${vm_just_install}" || vm_flags_missing+="${vm_flag} "
done < <(grep -oE -- '--[a-z-]+' <<<"${vm_install}")
if [[ -n "${vm_install}" && -n "${vm_just_install}" ]]; then
  assert_equal "every installer flag ${VM_DOC} names is one the Justfile passes" "${vm_flags_missing}" ""
else
  fail "${VM_DOC} and the Justfile both still carry a bootc install to-disk line" \
    "doc: '${vm_install}', Justfile: '${vm_just_install}'"
fi
for vm_install_line in "${vm_install}" "${vm_just_install}"; do
  if grep -q -- '--via-loopback' <<<"${vm_install_line}"; then
    pass "the installer goes through --via-loopback: ${vm_install_line%% /*}"
  else
    fail "the installer goes through --via-loopback: ${vm_install_line%% /*}" \
      "'${vm_install_line}' could point bootc at a real block device"
  fi
done

# The password gotcha proves a specific sshd setting. It has to be the one the
# image sets, or the test it describes proves something the image never had.
vm_sshd="$(grep -oE 'PermitRootLogin [a-z-]+' <<<"${vm_flat}" | LC_ALL=C sort -u)"
vm_image_sshd="$(grep -Ev '^[[:space:]]*#' "${CONTAINERFILE}" |
  sed -nE "s/.*printf '(PermitRootLogin [a-z-]+)\\\\n'.*/\1/p")"
if [[ -n "${vm_sshd}" ]]; then
  assert_equal "the sshd setting ${VM_DOC}'s gotcha tests is the one the Containerfile writes" \
    "${vm_sshd}" "${vm_image_sshd}"
else
  fail "${VM_DOC} still names the sshd setting its password gotcha tests" "no PermitRootLogin in the file"
fi

# Step 6 waits on the guest agent, and the gotchas push scripts through it.
# Neither works on an image that does not ship the agent.
if grep -Fq 'guest-ping' <<<"${vm_flat}"; then
  if grep -qx 'qemu-guest-agent' packages-base.txt; then
    pass "the guest agent ${VM_DOC} waits on is in packages-base.txt"
  else
    fail "the guest agent ${VM_DOC} waits on is in packages-base.txt" \
      "step 6 waits on guest-ping from an agent the base image no longer installs"
  fi
else
  fail "${VM_DOC} still waits on the guest agent in step 6" "no guest-ping in the file"
fi

# "check org.opencontainers.image.revision in the image labels against the
# commit SHA you expect". Nothing in this tree writes that label: it is
# docker/metadata-action's default, set to github.sha. It survives only while
# the labels block does not override it and every build step applies the
# action's output -- a hand-written value there would make the check compare a
# SHA against itself, and a dropped `labels:` input leaves the base image's
# own revision label in place, which is Arch's commit, not this repository's.
if grep -Fq 'org.opencontainers.image.revision' <<<"${vm_flat}"; then
  pass "${VM_DOC} still confirms the artifact by its revision label"
else
  fail "${VM_DOC} still confirms the artifact by its revision label" \
    "step 'Confirm you're testing the actual artifact' no longer names the label"
fi
assert_present "build.yml still generates image labels with docker/metadata-action" \
  "${BUILD_WORKFLOW}" '^[[:space:]]+uses: docker/metadata-action@'
assert_absent_in "nothing in the tree overrides the revision label metadata-action sets from github.sha" \
  'org\.opencontainers\.image\.revision' "${BUILD_WORKFLOW}" "${CONTAINERFILE}"
vm_build_steps="$(grep -cE '^[[:space:]]+uses: redhat-actions/buildah-build@' "${BUILD_WORKFLOW}")"
# shellcheck disable=SC2016 # a literal GitHub expression
vm_labelled_steps="$(grep -cF 'labels: ${{ steps.metadata.outputs.labels }}' "${BUILD_WORKFLOW}")"
if ((vm_build_steps > 0)); then
  assert_equal "every buildah build step applies metadata-action's labels" \
    "${vm_labelled_steps}" "${vm_build_steps}"
else
  fail "build.yml still builds with redhat-actions/buildah-build" "no such step"
fi

fi

# ---------------------------------------------------------------------------
group "CI/CD reference (docs/ci-cd.md: what each workflow runs, on what runner, and what a new test file needs)"

# docs/ci-cd.md is the page a contributor reads to learn what CI does, and until
# this group it was cited by many checks and read as a subject by few. The
# review-state and label sections were joined (tests/test-pr-review-state.sh),
# and so was the zizmor version; the rest -- the nightly job table, the runner
# the `test` job uses, the gating between jobs, the prune job's retention and
# the "adding a new test file" rule -- was a hand copy of files that move far
# more often than it does.
#
# Two of those copies had already gone false when this group was written:
#
#   - "Adding a new `tests/test-*.sh` ... picks it up automatically in
#     `run-tests.sh`". Since tests/test-manifest landed, run-tests.sh refuses to
#     start until the file is listed there too. The same sentence had been
#     copied into CONTRIBUTING.md, docs/risk-tiers.md and the review rubric's
#     checklist, so all four were checked, not just the one found first.
#   - The runner. The page said `ubuntu-24.04` "refuses" unprivileged user
#     namespaces and "ships" bash 5.2.21, in the present tense, after every job
#     had moved to `ubuntu-26.04` (CI now traces with bash 5.3.9).
CICD_DOC="docs/ci-cd.md"
NIGHTLY_WORKFLOW=".github/workflows/nightly-compliance.yml"

# The `paths:` list under one trigger, one path per line, quotes removed.
cicd_trigger_paths() {
  awk -v trigger="$2" '
    /^on:/ { in_on = 1; next }
    in_on && /^[^[:space:]#]/ { exit }
    in_on && $0 == "  " trigger ":" { in_trigger = 1; next }
    in_trigger && /^  [A-Za-z_]+:/ { in_trigger = 0 }
    in_trigger && /^    paths:/ { in_paths = 1; next }
    in_paths && /^      - / { sub(/^      - /, ""); gsub(/"/, ""); print; next }
    in_paths && !/^[[:space:]]*#/ { in_paths = 0 }
  ' "$1"
}

# The paragraph (blank-line delimited) or list item containing PATTERN, flattened.
# PATTERN goes through the environment, not `awk -v`: -v runs escape processing
# on its value, so a `\*` meant for the regex arrives as a bare `*`.
cicd_block() {
  CICD_BLOCK_PATTERN="$2" awk '
    BEGIN { pattern = ENVIRON["CICD_BLOCK_PATTERN"] }
    function flush() { if (block ~ pattern) print block; block = "" }
    /^[[:space:]]*$/ { flush(); next }
    /^[[:space:]]*- / { flush() }
    { block = block " " $0 }
    END { flush() }
  ' "$1" | tr -s '[:space:]' ' '
}

if [[ ! -f "${CICD_DOC}" ]]; then
  fail "the CI/CD reference exists" "${CICD_DOC} is missing"
else

cicd_flat="$(tr '\n' ' ' <"${CICD_DOC}" | tr -s '[:space:]' ' ')"

# --- A new test file: every list it has to be added to ----------------------
#
# The set of lists is read out of the tree rather than typed here: the manifest
# run-tests.sh compares its glob against, and each ShellCheck invocation that
# names test files by hand, in the Justfile and in both workflows that carry the
# step. A sixth list would raise the count and fail the docs that say "five".
# shellcheck disable=SC2016 # a literal ${SCRIPT_DIR} in the line being matched
cicd_manifest="$(sed -n 's|^MANIFEST="${SCRIPT_DIR}/\(.*\)"$|tests/\1|p' "${RUN_TESTS}")"
if [[ -n "${cicd_manifest}" ]]; then
  pass "run-tests.sh names the manifest it checks its glob against (${cicd_manifest})"
else
  fail "run-tests.sh names the manifest it checks its glob against" \
    "no MANIFEST=\"\${SCRIPT_DIR}/...\" line in ${RUN_TESTS}"
fi
cicd_just_lists="$(grep -cE '^[[:space:]]+shellcheck .*tests/' "${JUSTFILE}")"
cicd_ci_workflows=("${BUILD_WORKFLOW}" .github/workflows/docs-tests.yml)
cicd_ci_lists="$(cat "${cicd_ci_workflows[@]}" | grep -cE '^[[:space:]]+/mnt/tests/run-tests\.sh')"
cicd_list_count=$((cicd_just_lists + cicd_ci_lists))
[[ -n "${cicd_manifest}" ]] && cicd_list_count=$((cicd_list_count + 1))
assert_equal "a new test file has five lists to join (the manifest and four ShellCheck invocations)" \
  "${cicd_list_count}" "5"

# "No shellcheck invocation globs at all" -- a glob in any of them would make
# the manual-listing half of every copy of the rule false.
# shellcheck disable=SC2016 # literal backticks and a literal glob
if grep -Fq '*' < <(grep -E '^[[:space:]]+shellcheck .*tests/' "${JUSTFILE}") ||
  grep -Fq '*' < <(grep -hE '^[[:space:]]+/mnt/tests/' "${cicd_ci_workflows[@]}"); then
  fail "no ShellCheck invocation lists test files by glob" \
    "a glob appeared in the Justfile lint recipe or a CI ShellCheck step; the docs say each lists files by hand"
else
  pass "no ShellCheck invocation lists test files by glob"
fi

for cicd_rule_doc in "${CICD_DOC}" CONTRIBUTING.md docs/risk-tiers.md docs/review-rubric.md; do
  # shellcheck disable=SC2016 # a literal backticked glob
  cicd_rule="$(cicd_block "${cicd_rule_doc}" '(Adding a|A new|new) `tests/test-\*\.sh`')"
  if [[ -z "${cicd_rule}" ]]; then
    fail "${cicd_rule_doc} still states the rule for adding a test file" \
      "no paragraph or list item about a new \`tests/test-*.sh\` found"
    continue
  fi
  if grep -Fq -- "\`${cicd_manifest}\`" <<<"${cicd_rule}"; then
    pass "${cicd_rule_doc}'s new-test-file rule names ${cicd_manifest}"
  else
    fail "${cicd_rule_doc}'s new-test-file rule names ${cicd_manifest}" \
      "run-tests.sh refuses to start until a new test file is listed there; the rule does not say so"
  fi
  if grep -Eq '(picks it up|is picked up|are picked up) automatically' <<<"${cicd_rule}"; then
    fail "${cicd_rule_doc} does not say a new test file is picked up automatically" \
      "run-tests.sh globs, but refuses an unlisted file: ${cicd_rule}"
  else
    pass "${cicd_rule_doc} does not say a new test file is picked up automatically"
  fi
  # shellcheck disable=SC2016 # literal backticks
  if grep -Fq '`Justfile`' <<<"${cicd_rule}" && grep -Eiq 'shellcheck`? step' <<<"${cicd_rule}"; then
    pass "${cicd_rule_doc}'s new-test-file rule names both ShellCheck lists"
  else
    fail "${cicd_rule_doc}'s new-test-file rule names both ShellCheck lists" \
      "expected the Justfile lint recipe and the CI ShellCheck step: ${cicd_rule}"
  fi
  # A doc that counts the edits must count them right.
  cicd_count_word="$(grep -oE '\b(one|two|three|four|five) edits\b' <<<"${cicd_rule}" | head -n 1)"
  if [[ -n "${cicd_count_word}" ]]; then
    assert_equal "${cicd_rule_doc}'s edit count matches the lists a new test file must join" \
      "${cicd_count_word% edits}" "$(number_word "${cicd_list_count}")"
  fi
done

# --- The runner -------------------------------------------------------------
#
# The label is the `test` job's, because every runner-specific sentence on the
# page is about that job: the AppArmor knob it clears and the Bash it traces
# the coverage floors with. A sentence naming any other Ubuntu label has to be
# in the past tense -- that is history, which the page is right to keep -- and
# a present-tense one is the drift this caught.
cicd_runner="$(cicd_job "${BUILD_WORKFLOW}" test | sed -n 's/^[[:space:]]*runs-on:[[:space:]]*\([^[:space:]#]*\).*/\1/p' | head -n 1)"
if [[ -z "${cicd_runner}" ]]; then
  fail "the build workflow's test job names its runner" "no runs-on under the test job"
else
  if grep -Fq -- "\`${cicd_runner}\`" <<<"${cicd_flat}"; then
    pass "${CICD_DOC} names the runner the test job uses (${cicd_runner})"
  else
    fail "${CICD_DOC} names the runner the test job uses (${cicd_runner})" \
      "the page's runner-specific claims are about a runner it never names"
  fi
  cicd_stale=""
  # shellcheck disable=SC2001 # one sentence per line needs a newline in the replacement
  while IFS= read -r cicd_sentence; do
    [[ -n "${cicd_sentence}" ]] || continue
    cicd_other="$(grep -oE 'ubuntu-[0-9]+\.[0-9]+' <<<"${cicd_sentence}" | grep -vxF -- "${cicd_runner}" || true)"
    [[ -n "${cicd_other}" ]] || continue
    if ! grep -Eq '\b(was|were|did|used|kept|restricted|shipped|refused|skipped)\b' <<<"${cicd_sentence}"; then
      cicd_stale+="[${cicd_sentence}] "
    fi
  done < <(sed 's/\([.!?]\) /\1\n/g' <<<"${cicd_flat}")
  if [[ -z "${cicd_stale}" ]]; then
    pass "${CICD_DOC} names a runner other than ${cicd_runner} only in the past tense"
  else
    fail "${CICD_DOC} names a runner other than ${cicd_runner} only in the past tense" \
      "present-tense claim about a runner the test job no longer uses: ${cicd_stale}"
  fi
  # Test files say which runner CI uses in their comments, to explain why a
  # branch is or is not exercised there. check-invariants.sh itself is excluded:
  # its comments quote the old label as history.
  cicd_test_labels=""
  for cicd_test_file in tests/test-*.sh tests/e2e/test-*.sh tests/run-tests.sh tests/check-coverage.sh; do
    [[ -f "${cicd_test_file}" ]] || continue
    while IFS= read -r cicd_hit; do
      [[ "${cicd_hit#*:}" == "${cicd_runner}" ]] || cicd_test_labels+="${cicd_test_file}:${cicd_hit} "
    done < <(grep -noE 'ubuntu-[0-9]+\.[0-9]+' "${cicd_test_file}" || true)
  done
  if [[ -z "${cicd_test_labels}" ]]; then
    pass "every runner label in a test file's comments is the one the test job uses"
  else
    fail "every runner label in a test file's comments is the one the test job uses" \
      "expected ${cicd_runner}: ${cicd_test_labels}"
  fi
fi

# --- The test job and what it gates -------------------------------------------
cicd_test_job="$(cicd_job "${BUILD_WORKFLOW}" test | grep -Ev '^[[:space:]]*#')"
cicd_build_needs="$(cicd_job "${BUILD_WORKFLOW}" build_push | sed -n 's/^    needs:[[:space:]]*//p' | head -n 1)"
for cicd_needed in lint test; do
  if [[ "${cicd_build_needs}" =~ (^|[^A-Za-z_])${cicd_needed}([^A-Za-z_]|$) ]]; then
    pass "build_push needs ${cicd_needed}, as '${CICD_DOC}' says ('build_push needs [lint, test]')"
  else
    fail "build_push needs ${cicd_needed}, as '${CICD_DOC}' says ('build_push needs [lint, test]')" \
      "needs: ${cicd_build_needs:-<none>}"
  fi
done
# shellcheck disable=SC2016 # literal backticks
assert_equal "${CICD_DOC} quotes build_push's needs exactly" \
  "$(grep -oE 'needs `\[[^]`]*\]`' <<<"${cicd_flat}" | head -n 1)" "needs \`${cicd_build_needs}\`"
for cicd_gate in ./tests/check-coverage.sh ./tests/check-invariants.sh; do
  if grep -Eq "^[[:space:]]+run: ${cicd_gate//./\\.}$" <<<"${cicd_test_job}"; then
    pass "the test job runs ${cicd_gate}"
  else
    fail "the test job runs ${cicd_gate}" \
      "${CICD_DOC} says the test job runs the coverage gate and has the invariants 'also wired into' it"
  fi
done
if grep -Eq '^[[:space:]]+ARCH_BOOTC_NO_SKIPS: "1"$' <<<"${cicd_test_job}"; then
  pass "the test job sets ARCH_BOOTC_NO_SKIPS ('CI sets it')"
else
  fail "the test job sets ARCH_BOOTC_NO_SKIPS ('CI sets it')" "not in the test job's env"
fi
# The namespace step has to run BEFORE the suite, and has to check, not assume.
cicd_ns_line="$(grep -n 'unshare --map-root-user --mount true' <<<"${cicd_test_job}" | head -n 1 | cut -d: -f1)"
cicd_suite_line="$(grep -n 'run: ./tests/check-coverage.sh' <<<"${cicd_test_job}" | head -n 1 | cut -d: -f1)"
if [[ -n "${cicd_ns_line}" && -n "${cicd_suite_line}" ]] && ((cicd_ns_line < cicd_suite_line)); then
  pass "the test job checks unprivileged namespaces before it runs the suite"
else
  fail "the test job checks unprivileged namespaces before it runs the suite" \
    "check at line ${cicd_ns_line:-<none>}, suite at line ${cicd_suite_line:-<none>} of the job"
fi
assert_present "the namespace step clears the AppArmor knob the page names" \
  "${BUILD_WORKFLOW}" 'key="kernel\.apparmor_restrict_unprivileged_userns"'

# --- Workflow linting (zizmor) --------------------------------------------------
for cicd_trigger in pull_request push; do
  assert_equal "zizmor runs on a ${cicd_trigger} touching .github/workflows/** and nothing else" \
    "$(cicd_trigger_paths "${ZIZMOR_WORKFLOW}" "${cicd_trigger}" | tr '\n' ' ' | sed 's/ $//')" ".github/workflows/**"
done
assert_present "the zizmor job runs with GH_TOKEN, so its online audits are active" \
  "${ZIZMOR_WORKFLOW}" '^[[:space:]]+GH_TOKEN: \$\{\{ github\.token \}\}'
# "Several steps in build.yml do this now (`METADATA_TAGS`, `PUSH_DIGEST`,
# `REPO_NAME`)": each name must be an env: key fed by an expression AND be read
# as a shell variable, which is the pattern the page tells readers to follow.
# shellcheck disable=SC2016 # literal backticks
cicd_env_names="$(grep -oE 'Several steps in `build\.yml` do this now \([^)]*\)' <<<"${cicd_flat}" | grep -oE '`[A-Z_]+`' | tr -d '`')"
if [[ -z "${cicd_env_names}" ]]; then
  fail "${CICD_DOC} still names the build.yml steps that pass expansions through env:" \
    "the 'Several steps in build.yml do this now (...)' list is gone"
else
  cicd_bad_env=""
  while IFS= read -r cicd_env; do
    # shellcheck disable=SC2016 # a literal GitHub expression and shell expansion
    grep -Eq "^[[:space:]]+${cicd_env}: \\\$\\{\\{ " "${BUILD_WORKFLOW}" &&
      grep -Eq "\\\$\\{${cicd_env}[},]" "${BUILD_WORKFLOW}" || cicd_bad_env+="${cicd_env} "
  done <<<"${cicd_env_names}"
  if [[ -z "${cicd_bad_env}" ]]; then
    pass "every env name ${CICD_DOC} cites is set from an expression and read as a shell variable in build.yml"
  else
    fail "every env name ${CICD_DOC} cites is set from an expression and read as a shell variable in build.yml" \
      "not both: ${cicd_bad_env}"
  fi
fi

# --- Nightly compliance -----------------------------------------------------------
cicd_nightly_jobs="$(awk '/^jobs:/ {j = 1; next} j && /^  [A-Za-z0-9_-]+:$/ {sub(/^  /, ""); sub(/:$/, ""); print}' "${NIGHTLY_WORKFLOW}" | sort | tr '\n' ' ' | sed 's/ $//')"
# shellcheck disable=SC2016 # literal backticks
cicd_table_jobs="$(awk '
  /^\| Job \| Asks \| Fails when \|/ { t = 1; next }
  t && /^\|[ :-]*-/ { next }
  t && /^\|/ { split($0, cell, "|"); print cell[2]; next }
  t { exit }
' "${CICD_DOC}" | grep -oE '`[^`]+`' | tr -d '`' | sort | tr '\n' ' ' | sed 's/ $//')"
assert_equal "the nightly table lists exactly the nightly workflow's jobs" \
  "${cicd_table_jobs}" "${cicd_nightly_jobs}"
cicd_nightly_count="$(wc -w <<<"${cicd_nightly_jobs}" | tr -d ' ')"
# shellcheck disable=SC2016 # a literal backticked path
assert_equal "the nightly paragraph's check count matches the job count" \
  "$(grep -oE '`\.github/workflows/nightly-compliance\.yml` runs [a-z]+ checks' <<<"${cicd_flat}" | sed -E 's/.* runs ([a-z]+) checks/\1/')" \
  "$(number_word "${cicd_nightly_count}")"
cicd_cron="$(sed -n 's/^[[:space:]]*- cron: "\([^"]*\)".*/\1/p' "${NIGHTLY_WORKFLOW}" | head -n 1)"
cicd_cron_time=""
if [[ "${cicd_cron}" =~ ^([0-9]+)\ ([0-9]+)\ \*\ \*\ \*$ ]]; then
  cicd_cron_time="$(printf '%02d:%02d UTC' "${BASH_REMATCH[2]}" "${BASH_REMATCH[1]}")"
fi
# shellcheck disable=SC2016 # a literal quote in the failure text
assert_equal "the nightly paragraph's time is the workflow's daily cron" \
  "$(grep -oE 'runs [a-z]+ checks at [0-9]{2}:[0-9]{2} UTC' <<<"${cicd_flat}" | grep -oE '[0-9]{2}:[0-9]{2} UTC')" \
  "${cicd_cron_time:-<cron '${cicd_cron}' is not daily>}"
assert_equal "the nightly workflow triggers are the three the page names" \
  "$(cicd_triggers "${NIGHTLY_WORKFLOW}")" "pull_request schedule workflow_dispatch"
assert_equal "the nightly workflow runs on pull requests only for the workflow file itself" \
  "$(cicd_trigger_paths "${NIGHTLY_WORKFLOW}" pull_request | tr '\n' ' ' | sed 's/ $//')" "${NIGHTLY_WORKFLOW}"
cicd_signatures="$(cicd_job "${NIGHTLY_WORKFLOW}" signatures | grep -Ev '^[[:space:]]*#')"
if grep -Eq '^[[:space:]]+fail-fast: false$' <<<"${cicd_signatures}"; then
  pass "the signatures matrix is fail-fast: false, so one bad flavor does not cancel the others"
else
  fail "the signatures matrix is fail-fast: false, so one bad flavor does not cancel the others" \
    "no 'fail-fast: false' in the signatures job"
fi
cicd_sig_flavors="$(sed -n 's/^[[:space:]]*flavor: \[\(.*\)\]$/\1/p' <<<"${cicd_signatures}" | tr -d ' ' | tr ',' ' ')"
cicd_sig_count="$(wc -w <<<"${cicd_sig_flavors}" | tr -d ' ')"
if grep -Fq "does not cancel the other $(number_word $((cicd_sig_count - 1)))" <<<"${cicd_flat}"; then
  pass "'does not cancel the other N' matches the signatures matrix (${cicd_sig_flavors})"
else
  fail "'does not cancel the other N' matches the signatures matrix (${cicd_sig_flavors})" \
    "expected 'the other $(number_word $((cicd_sig_count - 1)))'"
fi
# shellcheck disable=SC2016 # a literal shell expansion
if grep -Eq 'cosign verify[^|]*--key cosign\.pub' <<<"${cicd_signatures}"; then
  pass "the signatures job verifies against cosign.pub from the checkout"
else
  fail "the signatures job verifies against cosign.pub from the checkout" \
    "no 'cosign verify ... --key cosign.pub' in the job"
fi
# The page's reproduce-it-locally command for one flavor names an image the
# build publishes: arch-bootc-<flavor> for a flavor in the matrix.
# It carries --new-bundle-format=false, as the job does: without it cosign v3
# also accepts a bundle hosts cannot read, so a reader reproducing a red night
# by hand could see it pass.
cicd_local_flavor="$(grep -oE 'cosign verify --key cosign\.pub --new-bundle-format=false ghcr\.io/danathar/arch-bootc-[a-z]+:latest' <<<"${cicd_flat}" | sed -E 's/.*arch-bootc-([a-z]+):latest/\1/')"
if [[ -n "${cicd_local_flavor}" && " ${cicd_sig_flavors} " == *" ${cicd_local_flavor} "* ]]; then
  pass "the page's local cosign verify names a published flavor (${cicd_local_flavor})"
else
  fail "the page's local cosign verify names a published flavor" \
    "found '${cicd_local_flavor:-<none>}', matrix is ${cicd_sig_flavors}"
fi
# bootc-pin's reproduce-by-hand command reads the version the way the job does
# and asks upstream for the peeled ref the job compares.
cicd_bootc_job="$(cicd_job "${NIGHTLY_WORKFLOW}" bootc-pin)"
# shellcheck disable=SC2016 # literal shell text
cicd_doc_sed="$(grep -oE "sed -nE '[^']*' Containerfile \| head -1" "${CICD_DOC}" | head -n 1)"
if [[ -n "${cicd_doc_sed}" ]] && grep -Fq -- "${cicd_doc_sed}" <<<"${cicd_bootc_job}"; then
  pass "the page's bootc-pin command reads BOOTC_VERSION the way the job does"
else
  fail "the page's bootc-pin command reads BOOTC_VERSION the way the job does" \
    "doc: '${cicd_doc_sed:-<none>}' is not in the bootc-pin job"
fi
# shellcheck disable=SC2016 # literal shell text
for cicd_needle in 'git ls-remote --tags https://github.com/bootc-dev/bootc.git' '"refs/tags/${version}^{}"'; do
  if grep -Fq -- "${cicd_needle}" "${CICD_DOC}" && grep -Fq -- "${cicd_needle}" <<<"${cicd_bootc_job}"; then
    pass "the page and the bootc-pin job both ask upstream with: ${cicd_needle}"
  else
    fail "the page and the bootc-pin job both ask upstream with: ${cicd_needle}" \
      "missing from the page or from the job"
  fi
done

# --- Pruning old package versions ---------------------------------------------------
cicd_cleanup="$(cicd_job "${BUILD_WORKFLOW}" cleanup_packages | grep -Ev '^[[:space:]]*#')"
cicd_keep="$(sed -n 's/.*--min-versions-to-keep \([0-9][0-9]*\).*/\1/p' <<<"${cicd_cleanup}" | head -n 1)"
assert_equal "the page's retention count is the one cleanup_packages passes" \
  "$(grep -oE 'keeps the [0-9]+ most recently created' <<<"${cicd_flat}" | grep -oE '[0-9]+')" "${cicd_keep:-<none>}"
cicd_prune_flavors="$(sed -n 's/^[[:space:]]*flavor: \[\(.*\)\]$/\1/p' <<<"${cicd_cleanup}" | tr -d ' ' | tr ',' ' ')"
# shellcheck disable=SC2016 # literal backticks
cicd_doc_packages="$(grep -oE '\(`arch-bootc-[a-z]+`(, `-[a-z]+`)*\)' <<<"${cicd_flat}" | grep -oE '`[^`]+`' | tr -d '`' | sed -E 's/^(arch-bootc)?-//' | tr '\n' ' ' | sed 's/ $//')"
assert_equal "the packages the page says need the Admin grant are the flavors cleanup_packages prunes" \
  "${cicd_doc_packages}" "${cicd_prune_flavors}"
# The flavor list is written three times: build_push publishes, cleanup_packages
# prunes, and nightly's signatures job verifies. The checks above join the last
# two to prose, and the rubric and rechunk checks read build.yml's two matrices
# as one union, so a flavor added to build_push alone passes all of them while
# its package is never pruned and its signature never checked. Join the copies
# to the one that publishes, job by job, ignoring order.
cicd_publish_flavors="$(cicd_job "${BUILD_WORKFLOW}" build_push | grep -Ev '^[[:space:]]*#' |
  sed -n 's/^[[:space:]]*flavor: \[\(.*\)\]$/\1/p' | tr -d ' ' | tr ',' '\n' | sort | tr '\n' ' ' | sed 's/ $//')"
if [[ -z "${cicd_publish_flavors}" ]]; then
  fail "the flavors build_push publishes can be read from ${BUILD_WORKFLOW}" "no 'flavor: [...]' matrix in the build_push job"
fi
assert_equal "cleanup_packages prunes every flavor build_push publishes, and no other" \
  "$(tr ' ' '\n' <<<"${cicd_prune_flavors}" | sort | tr '\n' ' ' | sed 's/ $//')" "${cicd_publish_flavors}"
assert_equal "the nightly signatures job verifies every flavor build_push publishes, and no other" \
  "$(tr ' ' '\n' <<<"${cicd_sig_flavors}" | sort | tr '\n' ' ' | sed 's/ $//')" "${cicd_publish_flavors}"
# boot-test.yml writes the list twice more, as the flavors a dispatch may pick
# and as the JSON the daily run boots, and scripts/boot-test.sh accepts its own
# list in a `case`. A flavor published but missing from any of them is never
# booted, and nothing above would notice.
cicd_boot_workflow=".github/workflows/boot-test.yml"
cicd_boot_options="$(awk '
    /^[[:space:]]*options:$/ { in_options = 1; next }
    in_options && /^[[:space:]]*- / { sub(/^[[:space:]]*- /, ""); print; next }
    in_options { exit }
  ' "${cicd_boot_workflow}" | grep -vx all | sort | tr '\n' ' ' | sed 's/ $//')"
cicd_boot_daily="$(grep -oE "'\[\"[a-z0-9\",-]*\"\]'" "${cicd_boot_workflow}" |
  tr -d "'[]\"" | tr ',' '\n' | sort -u | tr '\n' ' ' | sed 's/ $//')"
cicd_boot_script="$(awk '
    /^case "\$\{flavor\}" in$/ { in_case = 1; next }
    in_case && /^esac$/ { exit }
    in_case && /^  [a-z0-9 |-]+\)/ { sub(/\).*/, ""); gsub(/[ |]+/, "\n"); print }
  ' scripts/boot-test.sh | sed '/^$/d' | sort | tr '\n' ' ' | sed 's/ $//')"
assert_equal "a boot-test.yml dispatch offers every flavor build_push publishes, and no other" \
  "${cicd_boot_options}" "${cicd_publish_flavors}"
assert_equal "the daily boot-test.yml run boots every flavor build_push publishes, and no other" \
  "${cicd_boot_daily}" "${cicd_publish_flavors}"
assert_equal "scripts/boot-test.sh accepts every flavor build_push publishes, and no other" \
  "${cicd_boot_script}" "${cicd_publish_flavors}"
# "Every publish pushes `latest`, `latest.YYYYMMDD` and `YYYYMMDD`": the raw
# tags metadata-action generates, with DEFAULT_TAG and the date filled in.
cicd_default_tag="$(sed -n 's/^  DEFAULT_TAG: "\(.*\)"$/\1/p' "${BUILD_WORKFLOW}")"
# shellcheck disable=SC2016 # literal GitHub expressions
cicd_tags="$(sed -n 's/^[[:space:]]*type=raw,value=//p' "${BUILD_WORKFLOW}" |
  sed -e "s/\${{ env\.DEFAULT_TAG }}/${cicd_default_tag}/" -e "s/{{date 'YYYYMMDD'}}/YYYYMMDD/" | tr '\n' ' ' | sed 's/ $//')"
# shellcheck disable=SC2016 # literal backticks
assert_equal "the tags the page says every publish pushes are the ones metadata-action generates" \
  "$(grep -oE 'Every publish pushes `[^`]+`, `[^`]+` and `[^`]+`' <<<"${cicd_flat}" | grep -oE '`[^`]+`' | tr -d '`' | tr '\n' ' ' | sed 's/ $//')" \
  "${cicd_tags}"

# The boot-test.yml lists above name the flavors; the boot job still has to
# boot them. A scheduled run has no inputs, so inputs.flavor is '' there, and a
# dispatch may pick `all`: both have to expand to the whole list, and any other
# pick to that one flavor. Drop either arm and the daily run (or `all`) boots a
# flavor called "" (or "all"), which scripts/boot-test.sh refuses. The boot
# step then has to hand the matrix flavor to both the image and --flavor: with
# either one fixed, every job boots one flavor's image, or runs one flavor's
# checks against every image, and stays green.
cicd_boot_job="$(cicd_job "${cicd_boot_workflow}" boot | grep -Ev '^[[:space:]]*#')"
cicd_boot_matrix="$(sed -n 's/^        flavor: //p' <<<"${cicd_boot_job}")"
# shellcheck disable=SC2016 # literal GitHub expressions
assert_equal "boot-test.yml's matrix boots the whole list on a schedule and on 'all', and only the picked flavor otherwise" \
  "$(sed -E "s/'\\[\"[a-z0-9\",-]*\"\\]'/LIST/" <<<"${cicd_boot_matrix}")" \
  '${{ fromJSON((inputs.flavor == '"''"' || inputs.flavor == '"'all'"') && LIST || format('"'[\"{0}\"]'"', inputs.flavor)) }}'
assert_equal "the list boot-test.yml's matrix expands to is every flavor build_push publishes, and no other" \
  "$(grep -oE "'\[\"[a-z0-9\",-]*\"\]'" <<<"${cicd_boot_matrix}" |
    tr -d "'[]\"" | tr ',' '\n' | sort | tr '\n' ' ' | sed 's/ $//')" "${cicd_publish_flavors}"
cicd_boot_step="$(awk '
    /^      - name: Boot the image and check it$/ { in_step = 1; next }
    in_step && /^      - / { exit }
    in_step { print }
  ' <<<"${cicd_boot_job}")"
cicd_build_registry="$(sed -n 's/^  IMAGE_REGISTRY: "\(.*\)"$/\1/p' "${BUILD_WORKFLOW}")"
cicd_build_name="$(sed -n 's/^  IMAGE_NAME: "\(.*\)"$/\1/p' "${BUILD_WORKFLOW}")"
# shellcheck disable=SC2016 # literal GitHub expressions
assert_equal "the boot step boots the image build_push publishes for its matrix flavor, at DEFAULT_TAG" \
  "$(sed -n 's/^          IMAGE: //p' <<<"${cicd_boot_step}")" \
  "${cicd_build_registry}/${cicd_build_name}-\${{ matrix.flavor }}:${cicd_default_tag}"
# shellcheck disable=SC2016 # literal GitHub expressions
assert_equal "the boot step runs the checks for its matrix flavor" \
  "$(sed -n 's/^          FLAVOR: //p' <<<"${cicd_boot_step}")" '${{ matrix.flavor }}'
# build_push lowercases the registry and name before it pushes, and the owner
# here is Danathar, so the reference has to be lowercased the same way to pull.
# shellcheck disable=SC2016 # literal shell expansions
assert_equal "the boot step passes the lowercased image and the matrix flavor to scripts/boot-test.sh" \
  "$(sed -n 's/^        run: //p' <<<"${cicd_boot_step}")" \
  './scripts/boot-test.sh --image "${IMAGE,,}" --flavor "${FLAVOR}" --work "${WORK}"'

# build_push boots the image it built before it publishes it (#890). That only
# protects `latest` while the step runs on every event, on the image the
# rechunk step reads, ahead of the push. An `if:` on it, a move below the push,
# or a fixed image or flavor would leave every job green with nothing gated.
# test-nightly-compliance.sh refuses continue-on-error on it.
cicd_build_job="$(cicd_job "${BUILD_WORKFLOW}" build_push | grep -Ev '^[[:space:]]*#')"
cicd_step() { # job-text step-name
  awk -v want="      - name: $2" '
    /^      - / { grab = ($0 == want) }
    grab && !/^[[:space:]]*(#|$)/
  ' <<<"$1"
}
# Matched in the awk program, not passed as a quoted name: the quality group
# takes a quoted step name in a test file to mean a test runs that body.
cicd_built_step="$(awk '
    /^      - / { grab = /^      - name: Boot the built image and check it$/; next }
    grab && NF
  ' <<<"${cicd_build_job}")"
assert_equal "build_push boots the image before it rechunks and pushes it, with the VM tools installed before the registry login" \
  "$(grep -E '^      - name: (Prepare the host|Give the runner|Install the VM|Log in to GHCR|Build Image|Prune buildah|Boot the built|Rechunk image|Push To GHCR)' <<<"${cicd_build_job}" |
    sed -E 's/^      - name: ([A-Za-z]+ [A-Za-z]+).*/\1/' | tr '\n' ',')" \
  "Prepare the,Give the,Install the,Log in,Build Image,Prune buildah,Boot the,Rechunk image,Push To,"
# shellcheck disable=SC2016 # literal GitHub expressions and shell expansions
assert_equal "build_push boots the image it built for its matrix flavor, on every event" \
  "${cicd_built_step}" \
  '        env:
          FLAVOR: ${{ matrix.flavor }}
          WORK: ${{ runner.temp }}/boot-test
        run: ./scripts/boot-test.sh --local --image "localhost/${IMAGE_NAME}:${DEFAULT_TAG}" --flavor "${FLAVOR}" --work "${WORK}"'
# The VM setup is written twice, once per workflow. A bcvk or host setup pin
# moved in one copy only would have the two boots test different things.
while IFS= read -r cicd_setup_name; do
  cicd_setup_daily="$(cicd_step "${cicd_boot_job}" "${cicd_setup_name}")"
  if [[ -z "${cicd_setup_daily}" ]]; then
    fail "boot-test.yml's setup step can be read: ${cicd_setup_name}" "no such step in the boot job"
  else
    assert_equal "build_push runs boot-test.yml's setup step unchanged: ${cicd_setup_name}" \
      "$(cicd_step "${cicd_build_job}" "${cicd_setup_name}")" "${cicd_setup_daily}"
  fi
done <<'CICD_VM_SETUP'
Prepare the host the way bcvk's CI does
Give the runner user KVM
Install the VM stack
CICD_VM_SETUP
# The upgrade job (#889) runs the same flavors after the same host setup. Its
# failure has to fail the run, on a pull request too, so nothing in it may be
# skipped or allowed to fail.
cicd_upgrade_job="$(cicd_job "${cicd_boot_workflow}" upgrade | grep -Ev '^[[:space:]]*#')"
assert_equal "the upgrade job upgrades the flavors the boot job boots" \
  "$(sed -n 's/^        flavor: //p' <<<"${cicd_upgrade_job}")" "${cicd_boot_matrix}"
assert_equal "no upgrade job step may fail quietly, and only the two log steps have an if:" \
  "$(grep -E 'continue-on-error|^ +if:' <<<"${cicd_upgrade_job}" | tr -s ' ' | tr '\n' ',')" " if: always(), if: always(),"
cicd_upgrade_step="$(awk '
    /^      - / { grab = /^      - name: Install an older build, run bootc upgrade, reboot and check it$/; next }
    grab && NF
  ' <<<"${cicd_upgrade_job}")"
# shellcheck disable=SC2016 # literal GitHub expressions and shell expansions
assert_equal "the upgrade step upgrades the published image of its matrix flavor" \
  "${cicd_upgrade_step}" \
  "${cicd_boot_step/boot-test.sh/upgrade-test.sh}"
for cicd_setup_name in "Prepare the host" "Give the runner"; do
  cicd_setup_daily="$(cicd_step "${cicd_boot_job}" "$(grep -oE "${cicd_setup_name}.*" <<<"${cicd_boot_job}" | head -n 1)")"
  assert_equal "the upgrade job runs the boot job's setup step unchanged: ${cicd_setup_name}" \
    "$(cicd_step "${cicd_upgrade_job}" "$(grep -oE "${cicd_setup_name}.*" <<<"${cicd_upgrade_job}" | head -n 1)")" \
    "${cicd_setup_daily:-no such step in the boot job}"
done
# The work directory also holds the VM's SSH key, the seed with its password
# hash and the disk, and anyone can download the artifact of a public run.
assert_equal "the upgrade job uploads its four logs and nothing else" \
  "$(awk '/^          path:/ { on = 1; sub(/^ *path: *\|?/, ""); if (NF) print $NF; next }
    on && !/^            / { on = 0 }
    on { print $NF }' <<<"${cicd_upgrade_job}" | sed 's|.*/||' | tr '\n' ' ')" \
  "checks.log console.log journal.log qemu.log "
assert_equal "a pull request starts boot-test.yml only when the upgrade test's own files change" \
  "$(cicd_trigger_paths "${cicd_boot_workflow}" pull_request | tr '\n' ' ')" \
  ".github/workflows/boot-test.yml scripts/upgrade-test.sh "
assert_present "a newer push to a pull request cancels the older boot-test.yml run, and no other event cancels one" \
  ".github/workflows/boot-test.yml" "^  cancel-in-progress: [$][{][{] github\.event_name == 'pull_request' [}][}]\$"

fi

# ---------------------------------------------------------------------------
group "Branch protection (docs/branch-protection.md: the ruleset on main, and the one check every pull request gets)"

# Every gate above sits behind a pull request, and until 2026-09-24 nothing made
# anyone open one: `main` had no branch protection and no ruleset, so anything
# that could push a branch here could push to `main`, and build.yml would sign
# and publish the result. .github/rulesets/main.json is what GitHub now
# enforces, and docs/branch-protection.md explains it rule by rule.
#
# A pull request cannot read the live ruleset, only the committed file an admin
# applies with PUT. So three things are checked here:
#
#   - the file still says what the page says it does, both ways, so a loosened
#     rule cannot hide behind an unchanged explanation;
#   - every check the file requires is a job that every pull request to `main`
#     gets. A required check that some pull requests never get leaves them
#     unmergeable, and the first fix anyone reaches for then is deleting the
#     ruleset. build.yml skips documentation-only pull requests, so the job is
#     required by name from build.yml and docs-tests.yml together, whose
#     filters are each other's complement;
#   - every other job a pull request can start is named on the page as not
#     required, so a new one is classified rather than missed.

PROTECTION_RULESET=".github/rulesets/main.json"
PROTECTION_DOC="docs/branch-protection.md"
PROTECTION_ACTIONS_APP_ID=15368

if [[ ! -f "${PROTECTION_DOC}" ]]; then
  fail "the branch protection page exists" "${PROTECTION_DOC} is missing"
elif ! jq -e '.rules | type == "array"' "${PROTECTION_RULESET}" >/dev/null 2>&1; then
  fail "the ruleset is committed and readable" \
    "${PROTECTION_RULESET} is missing, is not JSON, or has no .rules array"
else
  pass "the ruleset is committed and readable"

  bp_rs() {
    jq -r "$1" "${PROTECTION_RULESET}"
  }

  # --- The ruleset itself -----------------------------------------------------

  assert_equal "the ruleset is enforced, not evaluated or disabled" "$(bp_rs '.enforcement')" "active"
  assert_equal "the ruleset applies to branches" "$(bp_rs '.target')" "branch"
  assert_equal "the ruleset targets the default branch" \
    "$(bp_rs '.conditions.ref_name.include // [] | join(",")')" "~DEFAULT_BRANCH"
  assert_equal "the ruleset excludes nothing from it" \
    "$(bp_rs '.conditions.ref_name.exclude // [] | length')" "0"
  # A bypass for an App or for Actions is the obvious fix to reach for when a
  # push is refused, and it hands back exactly the direct push this is for.
  assert_equal "nothing may bypass the ruleset" "$(bp_rs '.bypass_actors // [] | length')" "0"
  assert_equal "the ruleset carries the four rules the page explains" \
    "$(bp_rs '[.rules[].type] | sort | join(",")')" \
    "deletion,non_fast_forward,pull_request,required_status_checks"
  # GitHub does not let anyone approve their own pull request, so on a
  # single-maintainer repository one approval would stop everything merging.
  assert_equal "a pull request needs no approval a sole maintainer cannot give" \
    "$(bp_rs '.rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count')" "0"
  # A strict policy makes GitHub refuse a merge until the branch is up to date
  # with `main`, so two green pull requests are tested together. The cost is a
  # rebuild per update, Renovate's included (rebaseWhen only decides when
  # Renovate itself rebases, not when GitHub allows the merge).
  assert_equal "the required check also demands an up-to-date branch" \
    "$(bp_rs '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy')" "true"
  # The live ruleset has this on (#557). The file is what the documented PUT
  # applies, so a file that drops the key or sets it false turns it off on
  # GitHub, and every check that reads only the file stays green.
  assert_equal "an unattributed change still needs extra approval, as the live ruleset has it" \
    "$(bp_rs '.rules[] | select(.type == "pull_request") | .parameters.require_extra_approval_for_unattributed_changes')" "true"
  # docs/renovate.md says twice that this setting, not Renovate's rebaseWhen,
  # decides when a branch behind `main` may merge. Both sentences are false the
  # day strict flips.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_equal "renovate.md says the main ruleset requires an up-to-date branch exactly when it does, in both places" \
    "$(tr '\n' ' ' <"${RENOVATE_DOC}" | tr -s ' ' | grep -oE 'The `main` ruleset (also )?requires an up-to-date branch' | grep -c .)" \
    "$([[ "$(bp_rs '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy')" == true ]] && echo 2 || echo 0)"

  bp_contexts="$(bp_rs '.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.context' | LC_ALL=C sort)"
  if [[ -n "${bp_contexts}" ]]; then
    pass "the ruleset requires at least one check"
  else
    fail "the ruleset requires at least one check" \
      "no required_status_checks context was read, so the checks below would assert nothing"
  fi
  # Without integration_id, a commit status any token posts under the same name
  # satisfies the rule.
  assert_equal "every required check must be reported by GitHub Actions (app ${PROTECTION_ACTIONS_APP_ID})" \
    "$(bp_rs "[.rules[] | select(.type == \"required_status_checks\") | .parameters.required_status_checks[]? | select(.integration_id != ${PROTECTION_ACTIONS_APP_ID})] | length")" "0"

  # --- Every required check runs on every pull request -------------------------

  # The keys set under one trigger of a workflow's block-style `on:`.
  bp_trigger_keys() { # workflow trigger
    awk -v trigger="$2" '
      /^on:/ { in_on = 1; next }
      in_on && /^[^[:space:]#]/ { exit }
      in_on && /^  [A-Za-z_]/ { in_trigger = ($0 == "  " trigger ":"); next }
      in_trigger && /^    [A-Za-z_-]+:/ { key = $0; sub(/^    /, "", key); sub(/:.*/, "", key); print key }
    ' "$1"
  }

  # The items of the list KEY under one trigger, one per line, quotes removed.
  bp_trigger_list() { # workflow trigger key
    awk -v trigger="$2" -v key="$3" '
      /^on:/ { in_on = 1; next }
      in_on && /^[^[:space:]#]/ { exit }
      in_on && /^  [A-Za-z_]/ { in_trigger = ($0 == "  " trigger ":"); in_key = 0; next }
      in_trigger && /^    [A-Za-z_-]+:/ { in_key = ($0 == "    " key ":"); next }
      in_key && /^      - / { item = substr($0, 9); gsub(/^["'"'"']|["'"'"']$/, "", item); print item; next }
      in_key && !/^[[:space:]]*#/ { in_key = 0 }
    ' "$1" | LC_ALL=C sort
  }

  # Every job of a workflow as `id<TAB>check name`: its `name:` if it has one,
  # otherwise its id, which is what GitHub reports it under.
  bp_jobs() { # workflow
    awk '
      function flush() { if (id != "") print id "\t" (name == "" ? id : name); id = "" }
      /^jobs:/ { in_jobs = 1; next }
      in_jobs && /^[^[:space:]#]/ { flush(); in_jobs = 0 }
      !in_jobs { next }
      /^  [A-Za-z0-9_-]+:/ { flush(); id = $0; sub(/^  /, "", id); sub(/:.*/, "", id); name = ""; next }
      /^    name:/ && name == "" { name = $0; sub(/^    name:[[:space:]]*/, "", name); gsub(/^["'"'"']|["'"'"']$/, "", name) }
      END { flush() }
    ' "$1"
  }

  # A job's lines with comments and blank lines removed: what GitHub runs.
  bp_active_job() { # workflow job
    cicd_job "$1" "$2" | grep -Ev '^[[:space:]]*(#|$)'
  }

  bp_pr_workflows=()
  for bp_workflow in "${workflows[@]}"; do
    grep -qxF 'pull_request' <<<"$(cicd_triggers "${bp_workflow}" | tr ' ' '\n')" &&
      bp_pr_workflows+=("${bp_workflow}")
  done

  # Every job a pull request to main can start, by the name it reports under.
  bp_pr_jobs=""
  for bp_workflow in "${bp_pr_workflows[@]+"${bp_pr_workflows[@]}"}"; do
    bp_pr_jobs+="$(bp_jobs "${bp_workflow}" | cut -f2)"$'\n'
  done
  bp_pr_jobs="$(grep -v '^$' <<<"${bp_pr_jobs}" | LC_ALL=C sort -u)"

  bp_context_workflows=""
  while IFS= read -r bp_context; do
    [[ -n "${bp_context}" ]] || continue
    bp_providers=()
    for bp_workflow in "${bp_pr_workflows[@]+"${bp_pr_workflows[@]}"}"; do
      while IFS=$'\t' read -r bp_job bp_name; do
        [[ "${bp_name}" == "${bp_context}" ]] && bp_providers+=("${bp_workflow}|${bp_job}")
      done < <(bp_jobs "${bp_workflow}")
    done
    if ((${#bp_providers[@]} == 0)); then
      fail "required check '${bp_context}' is a job that pull requests start" \
        "no job in a workflow with a pull_request trigger reports under that name; every pull request would wait for it"
      continue
    fi
    pass "required check '${bp_context}' is a job that pull requests start (${#bp_providers[@]} workflow(s))"

    bp_unfiltered=0
    bp_ignores=()
    bp_paths=()
    bp_first_job=""
    for bp_provider in "${bp_providers[@]}"; do
      bp_workflow="${bp_provider%|*}"
      bp_job="${bp_provider#*|}"
      bp_context_workflows+="${bp_workflow##*/}"$'\n'
      bp_block="$(bp_active_job "${bp_workflow}" "${bp_job}")"
      # A skipped job reports success, so a condition, or a dependency that
      # fails, turns the required check into one that passes without running.
      # A matrix reports it as `<name> (<value>)`, which is not the name.
      for bp_key in if needs strategy; do
        if grep -Eq "^    ${bp_key}:" <<<"${bp_block}"; then
          fail "'${bp_context}' in ${bp_workflow##*/} has no ${bp_key}:" \
            "a job with ${bp_key}: can be skipped or renamed, and the required check then passes or waits without the job running"
        else
          pass "'${bp_context}' in ${bp_workflow##*/} has no ${bp_key}:"
        fi
      done
      assert_equal "'${bp_context}' in ${bp_workflow##*/}: the pull_request trigger filters only by branch and path" \
        "$(bp_trigger_keys "${bp_workflow}" pull_request | grep -vxE 'branches|paths|paths-ignore' | tr '\n' ' ')" ""
      assert_equal "'${bp_context}' in ${bp_workflow##*/}: the pull_request trigger covers pull requests to main" \
        "$(bp_trigger_list "${bp_workflow}" pull_request branches | tr '\n' ' ')" "main "
      bp_ignore="$(bp_trigger_list "${bp_workflow}" pull_request paths-ignore | tr '\n' ' ')"
      bp_path="$(bp_trigger_list "${bp_workflow}" pull_request paths | tr '\n' ' ')"
      [[ -z "${bp_ignore}" && -z "${bp_path}" ]] && bp_unfiltered=1
      [[ -n "${bp_ignore}" && -z "${bp_path}" ]] && bp_ignores+=("${bp_ignore}")
      [[ -n "${bp_path}" && -z "${bp_ignore}" ]] && bp_paths+=("${bp_path}")
      # The same name has to mean the same check, whichever workflow reports it.
      if [[ -z "${bp_first_job}" ]]; then
        bp_first_job="${bp_block}"
        bp_first_provider="${bp_workflow##*/}"
      else
        assert_equal "'${bp_context}' in ${bp_workflow##*/} runs exactly what it runs in ${bp_first_provider}" \
          "${bp_block}" "${bp_first_job}"
      fi
    done

    # GitHub skips a paths-ignore workflow only when every changed file matches
    # a pattern, and starts a paths workflow when any changed file does. Two
    # workflows whose lists are the same globs therefore cover every pull
    # request between them.
    bp_covered=""
    if ((bp_unfiltered)); then
      bp_covered="one workflow has no path filter"
    else
      for bp_ignore in "${bp_ignores[@]+"${bp_ignores[@]}"}"; do
        for bp_path in "${bp_paths[@]+"${bp_paths[@]}"}"; do
          [[ "${bp_ignore}" == "${bp_path}" ]] && bp_covered="paths-ignore and paths are both: ${bp_path}"
        done
      done
    fi
    if [[ -n "${bp_covered}" ]]; then
      pass "every pull request to main gets '${bp_context}' (${bp_covered% })"
    else
      fail "every pull request to main gets '${bp_context}'" \
        "no provider is unfiltered and no paths-ignore list is matched by another provider's paths list; paths-ignore: ${bp_ignores[*]:-none}; paths: ${bp_paths[*]:-none}"
    fi
  done <<<"${bp_contexts}"
  bp_context_workflows="$(grep -v '^$' <<<"${bp_context_workflows}" | LC_ALL=C sort -u)"

  # --- The page, joined to the ruleset both ways ------------------------------

  # The top-level `- ` bullets of one `## ` section, fenced blocks skipped, each
  # flattened to one line.
  bp_bullets() { # heading
    awk -v want="## $1" '
      /^```/ { fenced = !fenced; next }
      fenced { next }
      $0 == want { inside = 1; next }
      inside && /^## / { exit }
      !inside { next }
      /^- / { if (item != "") print item; item = substr($0, 3); next }
      item != "" && /^  / { sub(/^ +/, " "); item = item $0; next }
      item != "" { print item; item = "" }
      END { if (item != "") print item }
    ' "${PROTECTION_DOC}"
  }

  # The bold lead of a bullet: what it says it explains.
  bp_lead() { # pattern
    grep -oE '^\*\*[^*]+\*\*' <<<"${bp_rule_bullets}" | sed -E 's/^\*\*//; s/\*\*$//' | grep -E -- "$1" | head -n 1
  }

  bp_rule_bullets="$(bp_bullets "The ruleset")"
  if (($(grep -c '^\*\*' <<<"${bp_rule_bullets}") >= 5)); then
    pass "the page's rule bullets were read ($(grep -c '^\*\*' <<<"${bp_rule_bullets}"))"
  else
    fail "the page's rule bullets were read" \
      "fewer than five bullets with a bold lead under '## The ruleset'; the joins below would assert nothing"
  fi

  # Rule types the page explains: the ones a bold lead spells in backticks, plus
  # required_status_checks for the lead about required checks, which names the
  # rule by what it does rather than by its JSON spelling.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  bp_named_rules="$(
    grep -oE '^\*\*[^*]+\*\*' <<<"${bp_rule_bullets}" | grep -oE '`[a-z_]+`' | tr -d '`'
    grep -qiE 'required checks?' <<<"$(grep -oE '^\*\*[^*]+\*\*' <<<"${bp_rule_bullets}")" && echo required_status_checks
  )"
  assert_equal "the rules the page explains are the rules in the ruleset, both ways" \
    "$(LC_ALL=C sort -u <<<"${bp_named_rules}" | tr '\n' ' ')" \
    "$(bp_rs '.rules[].type' | LC_ALL=C sort -u | tr '\n' ' ')"

  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_equal "the branch the page says it targets is the ruleset's" \
    "$(bp_lead '^Targets ' | grep -oE '`[^`]+`' | tr -d '`' | tr '\n' ',' | sed 's/,$//')" \
    "$(bp_rs '.conditions.ref_name.include // [] | join(",")')"

  bp_page_bypass="$(bp_lead 'bypass')"
  if [[ -z "${bp_page_bypass}" ]]; then
    fail "the page states the bypass list" "no bold lead mentions bypass"
  else
    assert_equal "'${bp_page_bypass}' is what the ruleset's bypass list says" \
      "$([[ "${bp_page_bypass}" == "No bypass actors."* ]] && echo none || echo some)" \
      "$(bp_rs 'if (.bypass_actors // []) == [] then "none" else "some" end')"
  fi

  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_equal "the approval count the page states is the ruleset's" \
    "$(bp_lead '^`pull_request` with ' | sed -nE 's/^`pull_request` with ([0-9]+) approvals?.*/\1/p')" \
    "$(bp_rs '.rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count')"

  bp_check_lead="$(bp_lead 'required checks?')"
  bp_check_bullet="$(grep -E '^\*\*[^*]*required checks?' <<<"${bp_rule_bullets}" | head -n 1)"
  if [[ -z "${bp_check_lead}" ]]; then
    fail "the page has a bullet about the required checks" "no bold lead mentions a required check"
  else
    bp_context_count="$(grep -c . <<<"${bp_contexts}")"
    assert_equal "the number of required checks the page states is the ruleset's" \
      "$(sed -nE 's/^([A-Za-z]+) required checks?.*/\1/p' <<<"${bp_check_lead}" | tr '[:upper:]' '[:lower:]')" \
      "$(number_word "${bp_context_count}")"
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    assert_equal "the required checks the page names are the ruleset's, both ways" \
      "$(grep -oE '`[^`]+`' <<<"${bp_check_lead}" | tr -d '`' | LC_ALL=C sort | tr '\n' '|')" \
      "$(tr '\n' '|' <<<"${bp_contexts}")"
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    assert_equal "the integration_id the page explains is the one the ruleset pins" \
      "$(grep -oE '`integration_id` [0-9]+' <<<"${bp_check_bullet}" | grep -oE '[0-9]+$' | LC_ALL=C sort -u | tr '\n' ' ')" \
      "$(bp_rs '.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.integration_id' | LC_ALL=C sort -u | tr '\n' ' ')"
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    assert_equal "the workflows the page says run the required check are the ones that do" \
      "$(grep -oE '`[A-Za-z0-9_-]+\.ya?ml`' <<<"${bp_check_bullet}" | tr -d '`' | LC_ALL=C sort -u | tr '\n' ' ')" \
      "$(tr '\n' ' ' <<<"${bp_context_workflows}")"
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    assert_equal "the required-check bullet calls the check strict exactly when the ruleset makes it so" \
      "$(grep -qF 'The check is also strict (`strict_required_status_checks_policy`)' <<<"${bp_check_bullet}" && echo true || echo false)" \
      "$(bp_rs '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy')"
  fi

  # Every job a pull request can start is required or named as not required,
  # and a name listed as not required is a real job that is not required.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  bp_not_required="$(bp_bullets "Checks that are not required" | sed -nE 's/^`([^`]+)`.*/\1/p' | LC_ALL=C sort)"
  if [[ -z "${bp_not_required}" ]]; then
    fail "the page lists the checks that are not required" "no bullet under '## Checks that are not required' opens with a job name"
  else
    assert_equal "every job a pull request can start is required or named on the page as not required, both ways" \
      "$(tr '\n' '|' <<<"${bp_not_required}")" \
      "$(grep -vxF -f <(printf '%s\n' "${bp_contexts}") <<<"${bp_pr_jobs}" | tr '\n' '|')"
  fi

  # Each of those bullets also says why its job is not required, and the reason
  # is a claim about a workflow: the one file that defines the job, the if:
  # that skips it on pull requests, the paths or label it waits for, the matrix
  # it reports under. The names alone are joined above, so an if: dropped or a
  # filter widened left the page calling a job optional for a reason that had
  # stopped being true. Each reason is read back from the workflow here, and a
  # bullet that gives none this check can read fails rather than passing empty.

  # Where a check name comes from: `workflow<TAB>job id` for every workflow with
  # a pull_request trigger that defines a job reporting under that name.
  bp_job_homes() { # check name
    local bp_w
    for bp_w in "${bp_pr_workflows[@]+"${bp_pr_workflows[@]}"}"; do
      bp_jobs "${bp_w}" | awk -F '\t' -v w="${bp_w}" -v n="$1" '$2 == n { print w "\t" $1 }'
    done
  }

  # A job's `if:` as one line, a folded `>-` block joined with single spaces.
  bp_job_if() { # workflow job
    bp_active_job "$1" "$2" | awk '
      /^    if:/ { inside = 1; sub(/^    if:[[:space:]]*/, ""); sub(/^>-?[[:space:]]*$/, ""); text = $0; next }
      inside && /^    [A-Za-z_-]+:/ { exit }
      inside { sub(/^[[:space:]]+/, ""); text = (text == "" ? $0 : text " " $0) }
      END { print text }
    '
  }

  while IFS= read -r bp_bullet; do
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    bp_name="$(sed -nE 's/^`([^`]+)`.*/\1/p' <<<"${bp_bullet}")"
    [[ -n "${bp_name}" ]] || continue
    bp_homes="$(bp_job_homes "${bp_name}")"
    bp_home_workflow="$(head -n 1 <<<"${bp_homes}" | cut -f1)"
    bp_home_job="$(head -n 1 <<<"${bp_homes}" | cut -f2)"
    bp_reasons=0

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    bp_only_in="$(sed -nE 's/.*runs only in `([^`]+)`.*/\1/p' <<<"${bp_bullet}")"
    if [[ -n "${bp_only_in}" ]]; then
      bp_reasons=$((bp_reasons + 1))
      assert_equal "'${bp_name}': the page says only ${bp_only_in} runs it on a pull request" \
        "$(cut -f1 <<<"${bp_homes}" | sed 's|.*/||' | LC_ALL=C sort -u | tr '\n' ' ')" "${bp_only_in} "
    fi

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    if grep -qF 'skipped on every pull request by its `if:`' <<<"${bp_bullet}"; then
      bp_reasons=$((bp_reasons + 1))
      bp_if="$(bp_job_if "${bp_home_workflow}" "${bp_home_job}")"
      if grep -qE "^github\.event_name != 'pull_request'( && |$)" <<<"${bp_if}"; then
        pass "'${bp_name}': its if: skips every pull request, as the page says"
      else
        fail "'${bp_name}': its if: skips every pull request, as the page says" \
          "the if: in ${bp_home_workflow:-no workflow} does not open with github.event_name != 'pull_request' &&: ${bp_if:-none}"
      fi
    fi

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    bp_when="$(sed -nE 's/.*only when `([^`]+)` (itself )?changes.*/\1|\2/p' <<<"${bp_bullet}")"
    if [[ -n "${bp_when}" ]]; then
      bp_reasons=$((bp_reasons + 1))
      bp_when_path="${bp_when%|*}"
      [[ "${bp_when_path}" == */* ]] || bp_when_path=".github/workflows/${bp_when_path}"
      assert_equal "'${bp_name}': a pull request starts it only when ${bp_when_path} changes, as the page says" \
        "$(bp_trigger_list "${bp_home_workflow}" pull_request paths | tr '\n' ' ')|$(bp_trigger_list "${bp_home_workflow}" pull_request paths-ignore | tr '\n' ' ')" \
        "${bp_when_path} |"
      if [[ "${bp_when#*|}" == "itself " ]]; then
        assert_equal "'${bp_name}': the file the page says changes is the job's own workflow" \
          "${bp_home_workflow}" "${bp_when_path}"
      fi
    fi

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    bp_label="$(sed -nE 's/.*only when the `([^`]+)` label is added.*/\1/p' <<<"${bp_bullet}")"
    if [[ -n "${bp_label}" ]]; then
      bp_reasons=$((bp_reasons + 1))
      assert_equal "'${bp_name}': a pull request starts its workflow only by being labeled, as the page says" \
        "$(bp_trigger_list "${bp_home_workflow}" pull_request types | tr '\n' ' ')" "labeled "
      bp_if="$(bp_job_if "${bp_home_workflow}" "${bp_home_job}")"
      if grep -qF "github.event.label.name == '${bp_label}'" <<<"${bp_if}"; then
        pass "'${bp_name}': its if: waits for the ${bp_label} label the page names"
      else
        fail "'${bp_name}': its if: waits for the ${bp_label} label the page names" \
          "no github.event.label.name == '${bp_label}' in its if: ${bp_if:-none}"
      fi
    fi

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    if grep -qF 'its `if:` skips pull requests from forks' <<<"${bp_bullet}"; then
      bp_reasons=$((bp_reasons + 1))
      assert_equal "'${bp_name}': its if: skips pull requests from forks, as the page says" \
        "$(bp_job_if "${bp_home_workflow}" "${bp_home_job}")" \
        "github.event.pull_request.head.repo.full_name == github.repository"
    fi

    # shellcheck disable=SC2016 # the backticks are the page's own markup
    bp_reports="$(sed -nE 's/.*reports it as (`[^.]*)\.?$/\1/p' <<<"${bp_bullet}" | grep -oE '`[^`]*\(([^)`]+)\)`' | sed -E 's/.*\(([^)]+)\)`$/\1/')"
    if [[ -n "${bp_reports}" ]]; then
      bp_reasons=$((bp_reasons + 1))
      assert_equal "'${bp_name}': the names the page says its matrix reports are the matrix's values" \
        "$(tr '\n' ' ' <<<"${bp_reports}")" \
        "$(bp_active_job "${bp_home_workflow}" "${bp_home_job}" | sed -nE 's/^        [A-Za-z_-]+: \[(.*)\]$/\1/p' | head -n 1 | sed 's/, */ /g') "
    fi

    if ((bp_reasons > 0)); then
      pass "'${bp_name}': the page's reason it is not required was read (${bp_reasons})"
    else
      fail "'${bp_name}': the page's reason it is not required was read" \
        "the bullet names no workflow it runs only in, no if: that skips it, and no path or label it waits for"
    fi
  done < <(bp_bullets "Checks that are not required")

  # The required-check bullet counts the globs that make the two filters each
  # other's complement; the count is the one in the workflow it names.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  bp_glob_claim="$(sed -nE 's/.*the same ([a-z]+) globs as `([^`]+)`.s `paths-ignore`.*/\1 \2/p' <<<"${bp_check_bullet}")"
  if [[ -z "${bp_glob_claim}" ]]; then
    fail "the page says how many globs the two filters share" "no 'the same <number> globs as \`<workflow>\`'s \`paths-ignore\`' in the required-check bullet"
  else
    assert_equal "the number of globs the page says the two filters share is the count in ${bp_glob_claim#* }" \
      "${bp_glob_claim%% *}" \
      "$(number_word "$(bp_trigger_list ".github/workflows/${bp_glob_claim#* }" pull_request paths-ignore | grep -c .)")"
  fi

  # The page holds back two pull_request settings until there is a second
  # reviewer. Each must be a setting the ruleset really has, spelled as GitHub
  # spells it so the PUT that applies it later changes something, and must be
  # off today: with one maintainer, an approval the last pusher cannot give is
  # an approval nobody can give.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  bp_later="$(awk '/^## When there is a second reviewer$/ { inside = 1; next } inside && /^## / { exit } inside' "${PROTECTION_DOC}" | grep -oE '`[a-z_]+`' | tr -d '`' | LC_ALL=C sort -u)"
  if [[ -z "${bp_later}" ]]; then
    fail "the page names the settings to change when there is a second reviewer" "no backticked setting under '## When there is a second reviewer'"
  else
    while IFS= read -r bp_setting; do
      assert_equal "'${bp_setting}', saved for a second reviewer, is a pull_request setting the ruleset has, and is off" \
        "$(bp_rs ".rules[] | select(.type == \"pull_request\") | .parameters | if has(\"${bp_setting}\") then (.\"${bp_setting}\" | if . == 0 or . == false then \"off\" else \"on: \\(.)\" end) else \"missing\" end")" \
        "off"
    done <<<"${bp_later}"
  fi
  # A code-owner review is an approval too, and the one owner cannot give it on
  # their own pull request.
  assert_equal "a pull request needs no code-owner review a sole maintainer cannot give" \
    "$(bp_rs '.rules[] | select(.type == "pull_request") | .parameters.require_code_owner_review')" "false"

  # The page says nothing pushes to `main` outside a pull request, Renovate
  # included, because its automerge type is the default, `pr`. A branch
  # automerge pushes straight to `main`, which the ruleset refuses, so Renovate
  # would stop landing anything without a failing check to say why.
  assert_equal "renovate.json never sets an automergeType other than pr, as the page says" \
    "$(jq -r '[.. | objects | .automergeType? // empty | select(. != "pr")] | join(",")' renovate.json)" ""

  # --- The Status section and the commands --------------------------------------

  bp_flat="$(tr '\n' ' ' <"${PROTECTION_DOC}" | tr -s '[:space:]' ' ')"
  bp_status="$(awk '/^## Status$/ { inside = 1; next } inside && /^## / { exit } inside' "${PROTECTION_DOC}" | tr '\n' ' ' | tr -s '[:space:]' ' ')"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_equal "the Status section names the ruleset a reader should see listed" \
    "$(grep -oE 'lists `[^`]+`' <<<"${bp_status}" | sed -E 's/^lists `//; s/`$//' | head -n 1)" \
    "$(bp_rs '.name')"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  bp_status_id="$(grep -oE 'as ruleset `[0-9]+`' <<<"${bp_status}" | grep -oE '[0-9]+' | LC_ALL=C sort -u)"
  if [[ "$(grep -c . <<<"${bp_status_id}")" == 1 ]]; then
    pass "the Status section records the live ruleset's id (${bp_status_id})"
  else
    fail "the Status section records the live ruleset's id" \
      "expected one 'as ruleset \`<number>\`' in ## Status, found: ${bp_status_id:-none}"
  fi
  assert_equal "the update command names the ruleset the Status section records" \
    "$(grep -oE 'gh api --method PUT repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/rulesets/[^ ]+' <<<"${bp_flat}" | sed 's|.*/||' | tr '\n' ' ')" \
    "${bp_status_id} "
  for bp_verb in POST PUT; do
    assert_equal "the ${bp_verb} command applies the committed ruleset file" \
      "$(grep -oE "gh api --method ${bp_verb} [^ ]+ \\\\ --input [^ ]+" <<<"${bp_flat}" | sed 's/.* //' | tr '\n' ' ')" \
      "${PROTECTION_RULESET} "
  done
  assert_equal "every gh api command on the page names this repository" \
    "$(grep -oE 'gh api (--method [A-Z]+ )?repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/' <<<"${bp_flat}" | sed -E 's|.*repos/||; s|/$||' | LC_ALL=C sort -u | tr '\n' ' ')" \
    "$(grep -oE 'github\.com/[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+\.git' README.md | head -n 1 | sed -E 's|github\.com/||; s|\.git$||') "

  # --- The ruleset is routed like the other load-bearing files ------------------

  bp_t3="$(awk '/^## T3 — /{ inside = 1; next } inside && /^## /{ exit } inside' docs/risk-tiers.md)"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  if grep -Fq '`.github/rulesets/**`' <<<"${bp_t3}"; then
    pass "docs/risk-tiers.md tiers the ruleset as T3"
  else
    fail "docs/risk-tiers.md tiers the ruleset as T3" "no \`.github/rulesets/**\` in its T3 section"
  fi
  assert_present "docs/security/SECURITY-AI.md sends a reader to the page" \
    "docs/security/SECURITY-AI.md" '\]\(\.\./branch-protection\.md\)'
  assert_present "README.md's documentation table links to the page" \
    "README.md" '\]\(docs/branch-protection\.md\)'
fi

# ---------------------------------------------------------------------------
group "Multi-agent page (docs/multi-agent.md: who works here, how work reaches an agent, and what keeps agents apart)"

# docs/multi-agent.md describes machinery it does not own: a ruleset, three
# workflows, a label config, the README's Hive policy and renovate.json. Each
# of those can change without anyone opening the page, and nothing else reads
# it, so a ruleset made strict or a workflow that starts running a model would
# leave an agent being told something false.
#
# What is checked here is what the tree can show:
#
#   - the sentences about the ruleset (strictness, the one required check, no
#     bypass, no approval) against .github/rulesets/main.json;
#   - the sentences about what this repository does not run, against every
#     workflow: nothing pushes, opens or merges a pull request, no model name or
#     credential appears, and SIGNING_SECRET is the only secret;
#   - the label list against .github/labeler.yml, and the claim that no
#     workflow applies `hold` or `needs-human`;
#   - the intake path (ai-fix-requested -> ai-fix.yml -> a comment) against
#     ai-fix.yml, and the merge policy against the README and renovate.json;
#   - every repository path and relative link the page names, so a rename
#     fails here rather than leaving a dead pointer.
#
# What the tree cannot show is the roster itself (who the agents are, their
# branch prefixes and signatures) and the labels that live on GitHub. Those
# are read from pull request and issue history, and the page gives the command.

MA_DOC="docs/multi-agent.md"
MA_RULESET=".github/rulesets/main.json"
MA_AI_FIX=".github/workflows/ai-fix.yml"
MA_LABELER_WORKFLOW=".github/workflows/labeler.yml"
MA_LABELER_CONFIG=".github/labeler.yml"

if [[ ! -f "${MA_DOC}" ]]; then
  fail "the multi-agent page exists" "${MA_DOC} is missing"
elif ! jq -e '.rules | type == "array"' "${MA_RULESET}" >/dev/null 2>&1; then
  fail "the multi-agent page can be joined to the ruleset" \
    "${MA_RULESET} is missing, is not JSON, or has no .rules array"
else
  pass "the multi-agent page exists"

  # The page with line breaks collapsed, so a sentence that wraps still matches.
  ma_flat="$(tr '\n' ' ' <"${MA_DOC}" | tr -s ' ')"

  ma_says() { # description fixed-text
    if grep -Fq -- "$2" <<<"${ma_flat}"; then
      pass "$1"
    else
      fail "$1" "${MA_DOC} no longer says: $2"
    fi
  }

  ma_rs() {
    jq -r "$1" "${MA_RULESET}"
  }

  # --- The sections an agent is sent to ----------------------------------------

  # Named rather than discovered: a renamed heading must fail here, not leave
  # the anchors below pointing nowhere.
  for ma_heading in \
    "Who works here" \
    "How work reaches an agent" \
    "Staying out of each other's way" \
    "Who merges" \
    "What every agent shares" \
    "What this repository does not run" \
    "What is in flight right now"; do
    if grep -qxF "## ${ma_heading}" "${MA_DOC}"; then
      pass "the multi-agent page has the '${ma_heading}' section"
    else
      fail "the multi-agent page has the '${ma_heading}' section" "no '## ${ma_heading}' heading in ${MA_DOC}"
    fi
  done
  ma_says "the page's own anchor for the live view resolves" "](#what-is-in-flight-right-now)"

  # --- The roster ---------------------------------------------------------------

  # The README names three roles beyond the finders; each needs a row, or the
  # roster would describe a fleet smaller than the policy it sits under.
  for ma_role in reviewer architect strategist; do
    assert_present "README.md names the ${ma_role} role" README.md "\\*\\*${ma_role}\\*\\*"
    if grep -Eq "^\\| ${ma_role} " "${MA_DOC}"; then
      pass "the roster has a ${ma_role} row"
    else
      fail "the roster has a ${ma_role} row" "no table row starting '| ${ma_role} ' in ${MA_DOC}"
    fi
  done
  # Every signed role's row names the signature field that role writes.
  ma_bad_rows=""
  while IFS='|' read -r _ ma_role_cell ma_sig_cell _; do
    ma_role_cell="$(tr -d ' ' <<<"${ma_role_cell}")"
    ma_sig_cell="$(tr -d ' `' <<<"${ma_sig_cell}")"
    case "${ma_sig_cell}" in
      agent=*) [[ "${ma_sig_cell}" == "agent=${ma_role_cell}" ]] || ma_bad_rows+="${ma_role_cell}:${ma_sig_cell} " ;;
    esac
  done < <(grep -E '^\| [a-z-]+ +\| `agent=' "${MA_DOC}")
  assert_equal "each signed role's signature names its own role" "${ma_bad_rows}" ""
  ma_says "the page shows the shape of the signature line" '— hive: agent=<role> backend=claude'
  # The two pages that explain the marks must not disagree. The trace page owns
  # them; this page names the signature line as primary and links there.
  ma_says "the page sends a reader to the trace page for the other marks" "](agent-tasks/README.md)"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_present "the trace page exists and describes the signature line" docs/agent-tasks/README.md '`— hive:`'
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_absent "the page does not claim the bot trailer or author marks every agent change" "${MA_DOC}" \
    'trailer for `danathar-atomic-hive|author is `app/danathar-atomic-hive`'
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  if grep -Eq '^\| dashboard +\| `agent=dashboard`' "${MA_DOC}"; then
    pass "the roster has a dashboard row, the signer of the ACMM issues"
  else
    fail "the roster has a dashboard row, the signer of the ACMM issues" "no dashboard row in ${MA_DOC}"
  fi
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ma_says "the page names the acmm/ branch prefix among the non-Hive ones" '`acmm/` branches'

  # --- The ruleset --------------------------------------------------------------

  ma_strict="$(ma_rs '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy')"
  # The page says a pull request behind `main` is updated before it merges.
  # That sentence is false the day this flips, so it is asserted, not echoed.
  assert_equal "the page's claim that the required check is strict holds" "${ma_strict}" "true"
  ma_says "the page quotes the strict setting the ruleset has" \
    "\`strict_required_status_checks_policy\` to \`${ma_strict}\`"
  ma_says "the page says a pull request behind main is updated before it merges" \
    "that is behind \`main\` therefore has to be updated from \`main\` before it can merge"
  ma_says "the page's live-setting command prints the strict setting the ruleset has" \
    "It prints \`${ma_strict}\`."
  ma_contexts="$(ma_rs '.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.context')"
  assert_equal "the ruleset requires the one check the page says" "$(grep -c . <<<"${ma_contexts}")" "1"
  while IFS= read -r ma_context; do
    [[ -n "${ma_context}" ]] || continue
    ma_says "the page names the required check '${ma_context}'" "\`${ma_context}\`"
  done <<<"${ma_contexts}"
  assert_equal "nothing may bypass the ruleset, as the page says" "$(ma_rs '.bypass_actors // [] | length')" "0"
  ma_says "the page says no actor can bypass" "It has no bypass actor"
  assert_equal "a pull request needs no approval, as the page says" \
    "$(ma_rs '.rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count')" "0"
  ma_says "the page says the ruleset needs no approval" "It needs no approval"
  ma_says "the page's live-setting command selects the required-checks rule" \
    '.type == "required_status_checks"'

  # --- How work reaches an agent ------------------------------------------------

  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ma_says "the page names the label that starts a work order" '`ai-fix-requested`'
  assert_present "ai-fix.yml acts only on the ai-fix-requested label" "${MA_AI_FIX}" \
    "github\\.event\\.label\\.name == 'ai-fix-requested'"
  assert_present "ai-fix.yml answers by posting a comment" "${MA_AI_FIX}" 'gh issue comment'
  assert_present "ai-fix.yml reads review state through scripts/pr-review-state.sh" "${MA_AI_FIX}" \
    '\./scripts/pr-review-state\.sh'
  assert_present "labeler.yml labels only pull requests from this repository" "${MA_LABELER_WORKFLOW}" \
    "github\\.event\\.pull_request\\.head\\.repo\\.full_name == github\\.repository"

  # The path labels the page lists, against the keys of the label config.
  ma_config_labels="$(grep -oE '^[a-z][a-z/_-]*:' "${MA_LABELER_CONFIG}" | tr -d ':' | LC_ALL=C sort | tr '\n' ' ')"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ma_doc_labels="$(grep -oE '`(area/[a-z-]+|documentation)`' <<<"${ma_flat}" | tr -d '`' | LC_ALL=C sort -u | tr '\n' ' ')"
  assert_equal "the path labels the page lists are the ones labeler.yml defines" \
    "${ma_doc_labels}" "${ma_config_labels}"
  # The page says no workflow applies `hold` or `needs-human`. A path-label
  # config key with either name would be a workflow applying it.
  assert_absent "labeler.yml defines no hold or needs-human label" "${MA_LABELER_CONFIG}" \
    '^(hold|needs-human):'
  assert_absent_in "no workflow applies a hold label" '\bhold\b' "${workflows[@]}"
  assert_absent_in "no workflow applies a needs-human label" 'needs-human' "${workflows[@]}"
  ma_says "the page says Hive applies hold and no workflow here does" \
    "Hive applies \`hold\`. No workflow in this repository does."

  # --- Staying out of each other's way -----------------------------------------

  ma_repo="$(grep -oE 'github\.com/[A-Za-z0-9_-]+/[A-Za-z0-9_.-]+\.git' README.md | head -n 1 | sed -E 's|github\.com/||; s|\.git$||')"
  assert_equal "every gh command on the page names this repository" \
    "$(grep -oE -- '--repo [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+|repos/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/' <<<"${ma_flat}" |
      sed -E 's|^--repo ||; s|^repos/||; s|/$||' | LC_ALL=C sort -u | tr '\n' ' ')" \
    "${ma_repo} "
  assert_present "renovate.json rebases only a conflicting branch, as the page says" renovate.json \
    '"rebaseWhen": "conflicted"'
  ma_says "the page says Renovate rebases only when a branch conflicts" "it rebases a branch only when it conflicts"
  # shellcheck disable=SC2016 # the backticks are AGENTS.md's own markup
  assert_present "AGENTS.md keeps main clean, as the page says" AGENTS.md 'Keep `main` clean'

  # --- Who merges ----------------------------------------------------------------

  ma_readme_heading="$(grep -m1 '^## Maintained with Hive' README.md | sed 's/^## //')"
  ma_readme_anchor="$(tr '[:upper:]' '[:lower:]' <<<"${ma_readme_heading}" | sed -E 's/[^a-z0-9 -]//g; s/ /-/g')"
  if [[ -n "${ma_readme_heading}" ]]; then
    pass "README.md has a 'Maintained with Hive' section"
  else
    fail "README.md has a 'Maintained with Hive' section" "no '## Maintained with Hive' heading"
  fi
  ma_says "the page links to the README's Hive section by its current anchor" \
    "](../README.md#${ma_readme_anchor})"
  # shellcheck disable=SC2016 # the backticks are the README's own markup
  assert_present "the README says non-outreach agent pull requests have no level hold" README.md \
    'Non-outreach pull requests have no level hold'
  assert_present "the README says outreach pull requests stay held for human review" README.md \
    'outreach pull requests remain held for human review'
  assert_equal "renovate.json automerges by default" \
    "$(jq -r '[.packageRules[] | select((.matchUpdateTypes // []) | index("major")) | select(.matchPackageNames == null) | .automerge] | first' renovate.json)" "true"
  assert_equal "renovate.json does not automerge a major bootc-dev/bootc bump" \
    "$(jq -r '[.packageRules[] | select(.matchPackageNames == ["bootc-dev/bootc"]) | select(.matchUpdateTypes == ["major"]) | .automerge] | first' renovate.json)" "false"
  ma_says "the page says a major bootc-dev/bootc bump does not automerge" \
    "a major \`bootc-dev/bootc\` bump"

  # --- What this repository does not run ----------------------------------------

  # Active lines only (assert_absent_in skips comments), because ai-fix.yml's
  # header explains the decision using the very words searched for here.
  assert_absent_in "no workflow commits or pushes" '\bgit (commit|push)\b' "${workflows[@]}"
  assert_absent_in "no workflow opens, edits or merges a pull request" \
    '\bgh pr (create|edit|merge|review|close)\b|\bgh api\b.*(pulls|merge)' "${workflows[@]}"
  assert_absent_in "no workflow runs a model or names a model credential" \
    '[Aa]nthropic|ANTHROPIC|claude-code|CLAUDE_CODE|[Oo]pen[Aa][Ii]|OPENAI|[Cc]opilot|[Gg]emini|GEMINI' "${workflows[@]}"
  assert_equal "SIGNING_SECRET is the only secret any workflow reads" \
    "$(cat "${workflows[@]}" | grep -Ev '^[[:space:]]*#' | grep -oE 'secrets\.[A-Za-z_]+' | LC_ALL=C sort -u | tr '\n' ' ')" \
    "secrets.SIGNING_SECRET "
  ma_says "the page names SIGNING_SECRET as the only secret" "The only secret is \`SIGNING_SECRET\`"
  if grep -Fq 'No model' "${MA_AI_FIX}" && grep -Fq 'credentials exist in this' "${MA_AI_FIX}"; then
    pass "ai-fix.yml's header still gives the reason the page cites"
  else
    fail "ai-fix.yml's header still gives the reason the page cites" \
      "${MA_AI_FIX} no longer says no model credentials exist in this repository's CI"
  fi

  # --- Every path and link the page names ---------------------------------------

  ma_missing=""
  # Backticked repository paths: relative to the repository root.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  while IFS= read -r ma_path; do
    [[ -e "${ma_path}" ]] || ma_missing+="${ma_path} "
  done < <(grep -oE '`[A-Za-z0-9_.][A-Za-z0-9_./-]*\.(md|yml|json|sh)`' "${MA_DOC}" | tr -d '`' | LC_ALL=C sort -u)
  assert_equal "every repository path the page names exists" "${ma_missing}" ""

  # Link targets: relative to docs/, where the page lives. Fragments that point
  # into another page are checked against that page's headings.
  ma_dead=""
  while IFS= read -r ma_target; do
    ma_file="${ma_target%%#*}"
    ma_frag=""
    [[ "${ma_target}" == *'#'* ]] && ma_frag="${ma_target#*#}"
    [[ -z "${ma_file}" ]] && ma_file="multi-agent.md"
    if [[ ! -e "docs/${ma_file}" ]]; then
      ma_dead+="${ma_target} "
    elif [[ -n "${ma_frag}" && "${ma_file}" == *.md ]]; then
      ma_found=""
      while IFS= read -r ma_h; do
        ma_slug="$(sed -E 's/^#+ +//' <<<"${ma_h}" | tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 -]//g; s/ /-/g')"
        [[ "${ma_slug}" == "${ma_frag}" ]] && ma_found=1
      done < <(grep -E '^#{1,6} ' "docs/${ma_file}")
      [[ -n "${ma_found}" ]] || ma_dead+="${ma_target} "
    fi
  done < <(grep -oE '\]\([^)]+\)' "${MA_DOC}" | sed -E 's/^\]\(//; s/\)$//' | grep -Ev '^(https?:|mailto:)' | LC_ALL=C sort -u)
  assert_equal "every link on the page resolves, fragment included" "${ma_dead}" ""

  # --- Reachable from the front door ---------------------------------------------

  assert_present "README.md's documentation table links to the page" README.md '\]\(docs/multi-agent\.md\)'
fi

# ---------------------------------------------------------------------------
group "AI operations runbook (docs/ai-ops-runbook.md names every workflow, quotes their messages and steps, and sends a reader to the pages that hold the detail)"

# docs/ai-ops-runbook.md is what a maintainer opens when a workflow goes red or
# an agent's output looks wrong. It is prose around things the tree owns: the
# six workflow files, the steps and jobs it says go red, the messages those
# steps print, the schedules behind "a scheduled run is missing", and the
# refusals the PreToolUse gate prints. Each of those moves independently of the
# page, and a runbook that names a step that was renamed or quotes a message
# that was reworded fails exactly when someone is reading it under pressure.
#
# Asserted below:
#
#   - the page names every workflow file, and every workflow file it names exists;
#   - each workflow has its own section, and the table's `name:` column is the
#     workflow's declared name;
#   - the nightly table is the nightly workflow's checking steps (those with a
#     `run:` body), job by job, in file order;
#   - the build table's `job` / `step` pairs are real jobs and real steps;
#   - every message the page quotes is still printed by the file that prints it
#     and still on the page;
#   - the schedules, the `fail-fast: false` matrices, the `needs:` gate and the
#     inputs and label the page relies on are still in the workflows;
#   - every repository path the page puts in backticks exists;
#   - every relative link and anchor resolves, and the pages it hands off to are
#     all still linked.
RUNBOOK_DOC="docs/ai-ops-runbook.md"

if [[ ! -f "${RUNBOOK_DOC}" ]]; then
  fail "the AI operations runbook exists" "${RUNBOOK_DOC} is missing; README.md's documentation table links to it"
else

  assert_present "README.md's documentation table links to the AI operations runbook" \
    "README.md" '\]\(docs/ai-ops-runbook\.md\)'

  # The page with its line breaks folded, so a quoted message wrapped across
  # two lines is still one string.
  runbook_flat="$(tr '\n' ' ' <"${RUNBOOK_DOC}" | tr -s ' ')"

  # The checking steps of every job of one workflow, as `job|step`, in file
  # order: the steps that carry a `run:` body. Steps that run an action
  # (checkout, install cosign) check nothing themselves.
  runbook_run_steps() {
    awk '
      /^jobs:$/ { in_jobs = 1; next }
      /^[A-Za-z_]/ { in_jobs = 0 }
      in_jobs && /^  [A-Za-z_][A-Za-z0-9_-]*:$/ { job = substr($0, 3, length($0) - 3); step = ""; next }
      /^      - name: / { step = substr($0, 15); next }
      /^        run:/ { if (step != "") { print job "|" step; step = "" } }
    ' "$1"
  }

  # Every step name of one job, whether or not it has a `run:` body.
  runbook_job_steps() {
    awk -v job="$2" '
      /^jobs:$/ { in_jobs = 1; next }
      /^[A-Za-z_]/ { in_jobs = 0 }
      in_jobs && /^  [A-Za-z_][A-Za-z0-9_-]*:$/ { current = substr($0, 3, length($0) - 3); next }
      in_jobs && current == job && /^      - name: / { print substr($0, 15) }
    ' "$1"
  }

  # A section's lines: from its `## ` heading to the next one.
  runbook_section() {
    awk -v want="## $1" '
      $0 == want { inside = 1; next }
      inside && /^## / { exit }
      inside
    ' "${RUNBOOK_DOC}"
  }

  # --- Every workflow is named, and every named workflow exists ----------------

  runbook_tree_workflows="$(find .github/workflows -maxdepth 1 -type f \( -name '*.yml' -o -name '*.yaml' \) | LC_ALL=C sort)"
  runbook_named_workflows="$(grep -oE '\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml' "${RUNBOOK_DOC}" | LC_ALL=C sort -u)"
  if [[ -z "${runbook_tree_workflows}" ]]; then
    fail "the repository still has workflows for the runbook to describe" "no file under .github/workflows/"
  else
    runbook_unnamed="$(comm -23 <(printf '%s\n' "${runbook_tree_workflows}") <(printf '%s\n' "${runbook_named_workflows}") | tr '\n' ' ')"
    runbook_ghosts="$(comm -13 <(printf '%s\n' "${runbook_tree_workflows}") <(printf '%s\n' "${runbook_named_workflows}") | tr '\n' ' ')"
    assert_equal "every workflow under .github/workflows/ is named on the AI operations runbook" \
      "${runbook_unnamed}" ""
    assert_equal "every workflow the AI operations runbook names exists under .github/workflows/" \
      "${runbook_ghosts}" ""

    # Each one has a section of its own, and the table says what GitHub calls it.
    while IFS= read -r runbook_wf; do
      [[ -n "${runbook_wf}" ]] || continue
      if grep -qxF -- "## \`${runbook_wf}\`" "${RUNBOOK_DOC}"; then
        pass "the runbook has a section for ${runbook_wf}"
      else
        fail "the runbook has a section for ${runbook_wf}" "no '## \`${runbook_wf}\`' heading"
      fi
      runbook_declared="$(sed -nE 's/^name: (.+)$/\1/p' "${runbook_wf}" | head -n 1)"
      assert_equal "the runbook's table gives ${runbook_wf}'s declared workflow name" \
        "$(grep -F -- "| \`${runbook_wf}\` |" "${RUNBOOK_DOC}" | head -n 1 | awk -F'|' '{ gsub(/^ *`|` *$/, "", $3); print $3 }')" \
        "${runbook_declared}"
    done <<<"${runbook_tree_workflows}"
  fi

  # --- The incident sections the page promises exist ---------------------------

  runbook_missing_sections=""
  while IFS= read -r want; do
    grep -qxF -- "## ${want}" "${RUNBOOK_DOC}" || runbook_missing_sections+="${want}; "
  done <<'RUNBOOK_SECTIONS'
Start here
`main` is red
A scheduled run is missing
Renovate automerge went wrong
An agent's pull request looks wrong
An issue for work that is already done
A gate refusal from `.claude/hooks/gate-git-diff.sh`
An agent acted on text it read
RUNBOOK_SECTIONS
  if [[ -z "${runbook_missing_sections}" ]]; then
    pass "the runbook still has a section for every situation it exists to cover"
  else
    fail "the runbook still has a section for every situation it exists to cover" \
      "missing: ${runbook_missing_sections}"
  fi

  # --- The nightly table is the nightly workflow's checking steps --------------

  runbook_nightly_tree="$(runbook_run_steps "${NIGHTLY_WORKFLOW}")"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  runbook_nightly_page="$(runbook_section '`.github/workflows/nightly-compliance.yml`' |
    awk -F'|' '/^\| `/ { for (i = 2; i <= 3; i++) gsub(/^ *`|` *$/, "", $i); print $2 "|" $3 }')"
  if [[ -z "${runbook_nightly_tree}" || -z "${runbook_nightly_page}" ]]; then
    fail "the nightly table and the nightly workflow's checking steps are both readable" \
      "tree='${runbook_nightly_tree//$'\n'/ ; }' page='${runbook_nightly_page//$'\n'/ ; }'"
  else
    assert_equal "the runbook's nightly table has one row per checking step of the nightly workflow, in order" \
      "${runbook_nightly_page//$'\n'/ ; }" \
      "${runbook_nightly_tree//$'\n'/ ; }"
  fi

  # --- The build table's job / step pairs are real -----------------------------

  # shellcheck disable=SC2016 # the backticks are the page's own markup
  runbook_build_pairs="$(runbook_section '`.github/workflows/build.yml`' |
    sed -nE 's/^\| `([A-Za-z_]+)` \/ `([^`]+)` \|.*/\1|\2/p')"
  if [[ -z "${runbook_build_pairs}" ]]; then
    fail "the runbook's build table still names job / step pairs" "no '| \`job\` / \`step\` |' row found"
  else
    runbook_bad_pairs=""
    while IFS='|' read -r runbook_job runbook_step; do
      # The prune step's name carries a matrix expression; the page says <flavor>.
      runbook_step="${runbook_step//<flavor>/\$\{\{ matrix.flavor \}\}}"
      grep -qxF -- "${runbook_step}" <<<"$(runbook_job_steps "${BUILD_WORKFLOW}" "${runbook_job}")" ||
        runbook_bad_pairs+="${runbook_job} / ${runbook_step}; "
    done <<<"${runbook_build_pairs}"
    if [[ -z "${runbook_bad_pairs}" ]]; then
      pass "every job / step the runbook's build table names is a step of that job in build.yml"
    else
      fail "every job / step the runbook's build table names is a step of that job in build.yml" \
        "not found: ${runbook_bad_pairs}"
    fi
  fi

  # Steps the prose of the other sections names, as `file|job|step`.
  runbook_bad_steps=""
  while IFS='|' read -r runbook_file runbook_job runbook_step; do
    [[ -n "${runbook_file}" ]] || continue
    grep -qxF -- "${runbook_step}" <<<"$(runbook_job_steps "${runbook_file}" "${runbook_job}")" ||
      runbook_bad_steps+="${runbook_file} ${runbook_job}: ${runbook_step}; "
    grep -qF -- "\`${runbook_step}\`" "${RUNBOOK_DOC}" ||
      runbook_bad_steps+="${runbook_step} is no longer on the page; "
  done <<'RUNBOOK_STEPS'
.github/workflows/zizmor.yaml|zizmor|Run zizmor
.github/workflows/labeler.yml|label|Ensure every configured label exists
.github/workflows/labeler.yml|label|Apply labels from changed paths
.github/workflows/zizmor.yaml|zizmor|Install uv
.github/workflows/agent-audit.yml|audit|Audit merged agent pull requests
RUNBOOK_STEPS
  if [[ -z "${runbook_bad_steps}" ]]; then
    pass "the steps the runbook names outside its tables exist in their workflows"
  else
    fail "the steps the runbook names outside its tables exist in their workflows" "${runbook_bad_steps}"
  fi
  # The page says `Log in to GHCR`, the first words of that step's name.
  assert_present "the build_push step the runbook calls 'Log in to GHCR' still exists" \
    "${BUILD_WORKFLOW}" '^      - name: Log in to GHCR'

  # --- Quoted messages are still printed, and still quoted ---------------------

  runbook_bad_quotes=""
  while IFS='|' read -r runbook_file runbook_fragment; do
    [[ -n "${runbook_file}" ]] || continue
    grep -qF -- "${runbook_fragment}" "${runbook_file}" ||
      runbook_bad_quotes+="${runbook_file} no longer prints '${runbook_fragment}'; "
    grep -qF -- "${runbook_fragment}" <<<"${runbook_flat}" ||
      runbook_bad_quotes+="the page no longer quotes '${runbook_fragment}'; "
  done <<'RUNBOOK_QUOTES'
.github/workflows/build.yml|unprivileged user + mount namespaces are still refused
.github/workflows/build.yml|is missing or unreadable
.github/workflows/build.yml|buildcache: FAILED to delete version
.github/workflows/nightly-compliance.yml|now resolves to
.github/workflows/nightly-compliance.yml|no longer exists upstream
.github/workflows/nightly-compliance.yml|supply-chain event
.github/workflows/labeler.yml|is configured but has no catalog entry in .github/workflows/labeler.yml
.github/workflows/labeler.yml|has a catalog entry but no path rule in .github/labeler.yml
.github/workflows/ai-fix.yml|target must be a number
.github/workflows/agent-audit.yml|agent pull request(s) merged since
.github/workflows/agent-audit.yml|reached the
.github/workflows/agent-audit.yml|since must be
.github/workflows/agent-audit.yml|audit it by hand
scripts/prune-package-versions.sh|prune: FAILED on
scripts/prune-package-versions.sh|tagged latest but outside the newest
.claude/hooks/gate-git-diff.sh|blocked: this git diff would compare paths as plain files
.claude/hooks/gate-git-diff.sh|blocked: git --output=FILE
.claude/hooks/gate-git-diff.sh|blocked: an output redirection
RUNBOOK_QUOTES
  if [[ -z "${runbook_bad_quotes}" ]]; then
    pass "every message the runbook quotes is still printed by the file it comes from"
  else
    fail "every message the runbook quotes is still printed by the file it comes from" "${runbook_bad_quotes}"
  fi

  # --- Schedules, gates and inputs the prose relies on -------------------------

  assert_present "build.yml still runs daily at 10:05 UTC, as the runbook says" \
    "${BUILD_WORKFLOW}" 'cron: "05 10 \* \* \*"'
  assert_present "nightly-compliance.yml still runs daily at 05:40 UTC, as the runbook says" \
    "${NIGHTLY_WORKFLOW}" 'cron: "40 5 \* \* \*"'
  assert_present "agent-audit.yml still runs monthly on the 1st at 05:23 UTC, as the runbook says" \
    ".github/workflows/agent-audit.yml" 'cron: "23 5 1 \* \*"'
  assert_present "auto-issues.yml still runs daily at 14:17 UTC, as the runbook says" \
    ".github/workflows/auto-issues.yml" 'cron: "17 14 \* \* \*"'
  assert_present "boot-test.yml still runs daily at 12:07 UTC, as the runbook says" \
    ".github/workflows/boot-test.yml" 'cron: "7 12 \* \* \*"'
  runbook_scheduled="$(grep -lE '^  schedule:' .github/workflows/*.y*ml | LC_ALL=C sort | tr '\n' ' ')"
  assert_equal "agent-audit.yml, auto-issues.yml, boot-test.yml, build.yml and nightly-compliance.yml are the only scheduled workflows, as the runbook says" \
    "${runbook_scheduled}" \
    ".github/workflows/agent-audit.yml .github/workflows/auto-issues.yml .github/workflows/boot-test.yml .github/workflows/build.yml .github/workflows/nightly-compliance.yml "
  # The "scheduled run is missing" section queries each scheduled workflow on
  # its own, by file, so one running cannot hide the other's absence. Derive
  # the expected pair from the tree rather than restating it.
  runbook_sched_cmds="$(grep -oE 'gh run list -R [A-Za-z0-9_./-]+ --workflow [A-Za-z0-9_.-]+ --event schedule' "${RUNBOOK_DOC}" |
    sed -E 's/.*--workflow ([A-Za-z0-9_.-]+) --event schedule/\1/' | LC_ALL=C sort -u | tr '\n' ' ')"
  assert_equal "the runbook queries every scheduled workflow's schedule runs, each by its own file" \
    "${runbook_sched_cmds}" "$(tr ' ' '\n' <<<"${runbook_scheduled}" | sed -E 's#^\.github/workflows/##' | grep -v '^$' | LC_ALL=C sort | tr '\n' ' ')"
  assert_present "the runbook's main-is-red command lists build.yml runs on main of every event" \
    "${RUNBOOK_DOC}" 'gh run list -R [A-Za-z0-9_./-]+ --workflow build\.yml --branch main --limit [0-9]+$'
  assert_equal "the runbook never filters main's builds by --event push, which would hide the scheduled and dispatched ones" \
    "$(grep -cE -- '--branch main[^`]*--event push' "${RUNBOOK_DOC}")" "0"

  assert_equal "build_push still needs lint and test, so a red lint or test publishes nothing" \
    "$(cicd_job "${BUILD_WORKFLOW}" build_push | sed -nE 's/^    needs: (.+)$/\1/p')" \
    "[lint, test]"
  assert_equal "build_push's flavor matrix still has fail-fast: false, as the runbook says" \
    "$(cicd_job "${BUILD_WORKFLOW}" build_push | grep -cE '^      fail-fast: false$')" "1"
  assert_equal "the nightly signatures matrix still has fail-fast: false, as the runbook says" \
    "$(cicd_job "${NIGHTLY_WORKFLOW}" signatures | grep -cE '^      fail-fast: false$')" "1"
  assert_present "ai-fix.yml still takes the manual number input the runbook names" \
    ".github/workflows/ai-fix.yml" '^      number:$'
  assert_present "ai-fix.yml still acts only on the ai-fix-requested label" \
    ".github/workflows/ai-fix.yml" "github\.event\.label\.name == 'ai-fix-requested'"
  assert_present "zizmor.yaml still pins ZIZMOR_VERSION, which the runbook says stops a release turning main red" \
    ".github/workflows/zizmor.yaml" '^  ZIZMOR_VERSION: '
  # setup-uv's cache keys on a Python dependency file, and this repo has none,
  # so the action warns on every run unless the cache is turned off.
  assert_present "zizmor.yaml's Install uv step turns off the setup-uv cache, which has no dependency file to key on" \
    ".github/workflows/zizmor.yaml" '^          enable-cache: false$'
  assert_present "build.yml still passes PACMAN_CACHE_BUST, which the runbook says not to remove" \
    "${BUILD_WORKFLOW}" 'PACMAN_CACHE_BUST='
  assert_present "the build workflow's prune step still passes the retention floor the runbook defers to ci-cd.md for" \
    "${BUILD_WORKFLOW}" '--min-versions-to-keep 30'
  assert_absent "renovate.json does not set rebaseWhen to never, which the runbook warns against" \
    "renovate.json" '"rebaseWhen"[[:space:]]*:[[:space:]]*"never"'

  # --- The page's own copies of the triggers, jobs, gates and commands --------
  #
  # The checks above read the workflow side: the cron lines, the `needs:` gate,
  # the matrices. The page says each of those again in its own words -- the
  # "Starts on" column, "daily 10:05 UTC", "Five jobs", "`build_push` needs
  # `lint` and `test`" -- and the reader acts on those words, not on the YAML.
  # Rewording the page to say 11:05, or dropping a trigger from a workflow while
  # the table still lists it, used to pass. Each claim below is derived from the
  # workflow and compared with what the page says, both ways.

  # The jobs of one workflow, in file order.
  runbook_jobs() {
    awk '
      /^jobs:$/ { in_jobs = 1; next }
      /^[A-Za-z_]/ { in_jobs = 0 }
      in_jobs && /^  [A-Za-z_][A-Za-z0-9_-]*:$/ { print substr($0, 3, length($0) - 3) }
    ' "$1"
  }

  # The `types:` listed under the `issues:` and `pull_request:` triggers.
  runbook_event_types() {
    awk '
      /^on:/ { in_on = 1; next }
      in_on && /^[^[:space:]#]/ { exit }
      in_on && /^  [A-Za-z_]+:/ { event = $1; next }
      in_on && /^    [A-Za-z_]+:/ { key = $1; next }
      in_on && (event == "issues:" || event == "pull_request:") && key == "types:" && /^      - / { print $2 }
    ' "$1" | LC_ALL=C sort -u
  }

  # One cron line in the page's words: "daily HH:MM UTC" or "monthly on the
  # 1st, HH:MM UTC". Anything else prints nothing, so a new kind of schedule
  # fails below until the page and this function learn to say it.
  runbook_cron_words() {
    local minute hour dom month dow
    read -r minute hour dom month dow <<<"$1"
    [[ "${minute}" =~ ^[0-9]+$ && "${hour}" =~ ^[0-9]+$ && "${month}" == "*" && "${dow}" == "*" ]] || return 0
    case "${dom}" in
      "*") printf 'daily %02d:%02d UTC' "$((10#${hour}))" "$((10#${minute}))" ;;
      1) printf 'monthly on the 1st, %02d:%02d UTC' "$((10#${hour}))" "$((10#${minute}))" ;;
    esac
  }

  # The table's "Starts on" cell: every trigger the workflow has, and none it
  # does not. Event types are matched in the page's words.
  runbook_type_words="opened|opened
reopened|reopened
synchronize|pushed to
ready_for_review|ready for review
labeled|labelled"
  runbook_sched_section="$(runbook_section 'A scheduled run is missing' | tr '\n' ' ' | tr -s ' ')"
  runbook_sched_stated=0
  while IFS= read -r runbook_wf; do
    [[ -n "${runbook_wf}" ]] || continue
    runbook_cell="$(grep -F -- "| \`${runbook_wf}\` |" "${RUNBOOK_DOC}" | head -n 1 | awk -F'|' '{ print tolower($4) }')"
    runbook_triggers=" $(cicd_triggers "${runbook_wf}") "
    runbook_cell_bad=""

    runbook_has_manual=no
    [[ "${runbook_triggers}" == *" workflow_dispatch "* ]] && runbook_has_manual=yes
    runbook_says_manual=no
    grep -qwF -- "manual" <<<"${runbook_cell}" && runbook_says_manual=yes
    [[ "${runbook_has_manual}" == "${runbook_says_manual}" ]] ||
      runbook_cell_bad+="workflow_dispatch is '${runbook_has_manual}' but the cell's 'manual' is '${runbook_says_manual}'; "

    runbook_has_issues=no
    [[ "${runbook_triggers}" == *" issues "* ]] && runbook_has_issues=yes
    runbook_says_issue=no
    grep -qwF -- "issue" <<<"${runbook_cell}" && runbook_says_issue=yes
    [[ "${runbook_has_issues}" == "${runbook_says_issue}" ]] ||
      runbook_cell_bad+="the issues trigger is '${runbook_has_issues}' but the cell's 'issue' is '${runbook_says_issue}'; "

    runbook_types="$(runbook_event_types "${runbook_wf}")"
    while IFS='|' read -r runbook_type runbook_words; do
      runbook_has_type=no
      grep -qxF -- "${runbook_type}" <<<"${runbook_types}" && runbook_has_type=yes
      runbook_says_type=no
      grep -qF -- "${runbook_words}" <<<"${runbook_cell}" && runbook_says_type=yes
      [[ "${runbook_has_type}" == "${runbook_says_type}" ]] ||
        runbook_cell_bad+="event type ${runbook_type} is '${runbook_has_type}' but the cell's '${runbook_words}' is '${runbook_says_type}'; "
    done <<<"${runbook_type_words}"
    runbook_unworded="$(comm -23 <(printf '%s\n' "${runbook_types}" | grep -v '^$') \
      <(cut -d'|' -f1 <<<"${runbook_type_words}" | LC_ALL=C sort -u) | tr '\n' ' ')"
    [[ -z "${runbook_unworded}" ]] ||
      runbook_cell_bad+="event types this check has no words for: ${runbook_unworded}; "

    runbook_crons="$(sed -nE 's/^ *- cron: "([^"]+)".*$/\1/p' "${runbook_wf}")"
    if [[ -z "${runbook_crons}" ]]; then
      grep -qiE -- 'daily|weekly|monthly|utc' <<<"${runbook_cell}" &&
        runbook_cell_bad+="the cell gives a schedule but the workflow has none; "
    else
      while IFS= read -r runbook_cron; do
        runbook_cron_text="$(runbook_cron_words "${runbook_cron}")"
        if [[ -z "${runbook_cron_text}" ]]; then
          runbook_cell_bad+="cron '${runbook_cron}' is a schedule this check cannot word; "
          continue
        fi
        grep -qF -- "${runbook_cron_text,,}" <<<"${runbook_cell}" ||
          runbook_cell_bad+="cron '${runbook_cron}' is '${runbook_cron_text}', not in the cell; "
        runbook_sched_stated=$((runbook_sched_stated + 1))
        grep -qiF -- "\`${runbook_wf##*/}\` (${runbook_cron_text})" <<<"${runbook_sched_section}" ||
          runbook_cell_bad+="'A scheduled run is missing' does not say \`${runbook_wf##*/}\` (${runbook_cron_text}); "
      done <<<"${runbook_crons}"
    fi

    if [[ -z "${runbook_cell}" ]]; then
      fail "the runbook's 'Starts on' cell for ${runbook_wf} is the workflow's triggers" "no table row for it"
    elif [[ -z "${runbook_cell_bad}" ]]; then
      pass "the runbook's 'Starts on' cell for ${runbook_wf} is the workflow's triggers"
    else
      fail "the runbook's 'Starts on' cell for ${runbook_wf} is the workflow's triggers" "${runbook_cell_bad}"
    fi
  done <<<"${runbook_tree_workflows}"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_equal "'A scheduled run is missing' gives a time for every schedule and for nothing else" \
    "$(grep -oiE -- '`[A-Za-z0-9_.-]+\.ya?ml` \((daily|weekly|monthly)[^)]*\)' <<<"${runbook_sched_section}" | grep -c .)" \
    "${runbook_sched_stated}"

  # "Five jobs: `lint`, ...", "One job, `test`", "one job (`audit`)": the count
  # word, and the backticked job names when the sentence gives them, are the
  # workflow's jobs in file order. A job the sentence marks "`main` only" is
  # exactly a job whose `if:` refuses pull requests and every branch but the
  # default one.
  runbook_main_only_if="    if: github.event_name != 'pull_request' && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)"
  runbook_counted=0
  runbook_number_alt="$(IFS='|'; printf '%s' "${NUMBER_WORDS[*]:1}")"
  while IFS= read -r runbook_wf; do
    [[ -n "${runbook_wf}" ]] || continue
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    runbook_wf_flat="$(runbook_section "\`${runbook_wf}\`" | tr '\n' ' ' | tr -s ' ')"
    # A sentence ends at a full stop followed by a space, so `build.yml` does
    # not end one.
    runbook_jobs_sentence="$(grep -oiE -- "(^|[^A-Za-z])(${runbook_number_alt}) jobs?[,:( ]([^.]|\\.[^ ])*\\.( |\$)" <<<"${runbook_wf_flat}" |
      head -n 1 | sed -E 's/^[^A-Za-z]+//; s/ $//')"
    [[ -n "${runbook_jobs_sentence}" ]] || continue
    runbook_counted=$((runbook_counted + 1))
    runbook_tree_jobs="$(runbook_jobs "${runbook_wf}")"
    runbook_tree_count="$(grep -c . <<<"${runbook_tree_jobs}")"
    assert_equal "the runbook's job count for ${runbook_wf} is the number of jobs it has" \
      "$(awk '{ print tolower($1) }' <<<"${runbook_jobs_sentence}")" \
      "$(number_word "${runbook_tree_count}")"
    # shellcheck disable=SC2016 # the backticks are the page's own markup
    runbook_named_jobs="$(grep -oE -- '`[A-Za-z_][A-Za-z0-9_-]*`' <<<"${runbook_jobs_sentence%%, one *}" |
      tr -d '`' | grep -vxF -- 'main' | awk '!seen[$0]++')"
    [[ -n "${runbook_named_jobs}" ]] || continue
    assert_equal "the jobs the runbook lists for ${runbook_wf} are its jobs, in order" \
      "${runbook_named_jobs//$'\n'/ }" "${runbook_tree_jobs//$'\n'/ }"
    runbook_main_only_bad=""
    while IFS= read -r runbook_job; do
      # shellcheck disable=SC2016 # the backticks are the page's own markup
      runbook_note="$(grep -oE -- "\`${runbook_job}\`( \([^)]*\))?" <<<"${runbook_jobs_sentence}" | head -n 1)"
      runbook_says_main=no
      # shellcheck disable=SC2016 # the backticks are the page's own markup
      [[ "${runbook_note}" == *'`main` only'* ]] && runbook_says_main=yes
      runbook_is_main=no
      grep -qxF -- "${runbook_main_only_if}" <<<"$(cicd_job "${runbook_wf}" "${runbook_job}")" && runbook_is_main=yes
      [[ "${runbook_says_main}" == "${runbook_is_main}" ]] ||
        runbook_main_only_bad+="${runbook_job}: page '${runbook_says_main}', workflow '${runbook_is_main}'; "
    done <<<"${runbook_tree_jobs}"
    assert_equal "the jobs the runbook marks \`main\` only in ${runbook_wf} are the ones whose if: refuses pull requests and other branches" \
      "${runbook_main_only_bad}" ""
  done <<<"${runbook_tree_workflows}"
  assert_equal "seven workflow sections still say how many jobs they have" "${runbook_counted}" "7"

  # "Three jobs, one checking step each": each nightly job has exactly one.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  assert_present "the runbook still says each nightly job has one checking step" \
    "${RUNBOOK_DOC}" '^Three jobs, one checking step each\.'
  assert_equal "each nightly job has exactly one checking step" \
    "$(cut -d'|' -f1 <<<"${runbook_nightly_tree}" | uniq -d | tr '\n' ' ')$(comm -23 \
      <(runbook_jobs "${NIGHTLY_WORKFLOW}" | LC_ALL=C sort) \
      <(cut -d'|' -f1 <<<"${runbook_nightly_tree}" | LC_ALL=C sort -u) | tr '\n' ' ')" ""

  # zizmor: "one checking step (`Run zizmor`, after `Checkout` and `Install uv`)".
  # agent-audit: "one step (`Audit merged agent pull requests`)".
  assert_equal "zizmor.yaml's steps are the three the runbook lists, checking step last" \
    "$(runbook_job_steps .github/workflows/zizmor.yaml zizmor | tr '\n' '|')$(runbook_run_steps .github/workflows/zizmor.yaml | tr '\n' '|')" \
    "Checkout|Install uv|Run zizmor|zizmor|Run zizmor|"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  if grep -qF -- 'one job, one checking step (`Run zizmor`, after `Checkout` and `Install uv`)' <<<"${runbook_flat}"; then
    pass "the runbook still lists zizmor.yaml's one job and its steps in that order"
  else
    fail "the runbook still lists zizmor.yaml's one job and its steps in that order" "the sentence is gone or now says something else"
  fi
  assert_equal "agent-audit.yml's audit job has the one step the runbook names" \
    "$(runbook_job_steps .github/workflows/agent-audit.yml audit | tr '\n' '|')" \
    "Audit merged agent pull requests|"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  if grep -qF -- 'one job (`audit`), one step (`Audit merged agent pull requests`)' <<<"${runbook_flat}"; then
    pass "the runbook still says agent-audit.yml has one job with one step"
  else
    fail "the runbook still says agent-audit.yml has one job with one step" "the sentence is gone or now says something else"
  fi

  # The gate and the matrices, as the prose words them.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  runbook_needs="$(cicd_job "${BUILD_WORKFLOW}" build_push | sed -nE 's/^    needs: \[(.+)\]$/\1/p' |
    sed -E 's/([A-Za-z_]+)/`\1`/g; s/, ([^,]+)$/ and \1/')"
  if grep -qF -- "\`build_push\` needs ${runbook_needs}," <<<"${runbook_flat}"; then
    pass "the runbook's 'build_push needs' sentence lists build_push's needs: (${runbook_needs})"
  else
    fail "the runbook's 'build_push needs' sentence lists build_push's needs: (${runbook_needs})" \
      "no '\`build_push\` needs ${runbook_needs},' on the page"
  fi
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  for runbook_ff in "the matrix has \`fail-fast: false\`" "The \`signatures\` matrix has \`fail-fast: false\`"; do
    if grep -qF -- "${runbook_ff}" <<<"${runbook_flat}"; then
      pass "the runbook still says: ${runbook_ff}"
    else
      fail "the runbook still says: ${runbook_ff}" "the sentence is gone or now says something else"
    fi
  done
  assert_present "labeler.yml still sets sync-labels: true, which the runbook says removes unsupported labels" \
    ".github/workflows/labeler.yml" '^          sync-labels: true$'
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  if grep -qF -- '(`sync-labels` removes ones the paths do not support)' <<<"${runbook_flat}"; then
    pass "the runbook still says sync-labels removes labels the paths do not support"
  else
    fail "the runbook still says sync-labels removes labels the paths do not support" "the sentence is gone"
  fi

  # --- Every gh command names the repository and a real workflow --------------
  #
  # The page says `-R` is given because this repository is a fork and a bare
  # `gh` defaults to the parent. A command without it, or one that names a
  # workflow file that does not exist, returns somebody else's runs or nothing.
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  runbook_gh_cmds="$( {
    awk '/^```/ { fence = !fence; next } fence && /^gh / { print }' "${RUNBOOK_DOC}"
    # A span that is only `gh <noun> <verb>` names an API call a workflow
    # makes (`gh label list`), not a command for the reader to run.
    grep -oE '`gh [^`]+`' <<<"${runbook_flat}" | tr -d '`' | grep -vxE 'gh [a-z]+ [a-z]+'
  } )"
  runbook_gh_count="$(grep -c . <<<"${runbook_gh_cmds}")"
  runbook_gh_repos="$(grep -oE -- ' -R [^ ]+' <<<"${runbook_gh_cmds}" | LC_ALL=C sort -u | tr '\n' ' ')"
  runbook_gh_bare="$(grep -vE -- ' -R [A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+( |$)' <<<"${runbook_gh_cmds}" | tr '\n' ';')"
  if ((runbook_gh_count < 10)); then
    fail "every gh command on the runbook passes -R" "only ${runbook_gh_count} gh command(s) found; the extractor is broken"
  else
    assert_equal "every gh command on the runbook passes -R (${runbook_gh_count} checked)" "${runbook_gh_bare}" ""
  fi
  assert_equal "every gh command on the runbook names the same repository" \
    "$(wc -w <<<"${runbook_gh_repos}" | tr -d ' ')" "2"
  runbook_gh_ghosts=""
  while IFS= read -r runbook_gh_wf; do
    [[ -n "${runbook_gh_wf}" ]] || continue
    [[ -f ".github/workflows/${runbook_gh_wf}" ]] || runbook_gh_ghosts+="${runbook_gh_wf} "
  done < <(grep -oE -- '--workflow [^ ]+' <<<"${runbook_gh_cmds}" | cut -d' ' -f2 | LC_ALL=C sort -u)
  assert_equal "every --workflow a gh command on the runbook names is a file under .github/workflows/" \
    "${runbook_gh_ghosts}" ""

  # --- Repository paths in backticks exist -------------------------------------

  runbook_missing_paths=""
  runbook_paths_checked=0
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  while IFS= read -r runbook_path; do
    [[ -n "${runbook_path}" ]] || continue
    runbook_paths_checked=$((runbook_paths_checked + 1))
    [[ -e "${runbook_path#./}" ]] || runbook_missing_paths+="${runbook_path} "
  done < <(grep -oE '`[A-Za-z0-9_./-]+`' "${RUNBOOK_DOC}" | tr -d '`' |
    grep -E '^(\./)?((\.github|\.claude|docs|scripts|tests|system_files)/|\.coverage-thresholds\.json$)' | LC_ALL=C sort -u)
  if ((runbook_paths_checked == 0)); then
    fail "the runbook still names repository paths" "no backticked path found"
  elif [[ -z "${runbook_missing_paths}" ]]; then
    pass "every repository path the runbook puts in backticks exists (${runbook_paths_checked} checked)"
  else
    fail "every repository path the runbook puts in backticks exists" "missing: ${runbook_missing_paths}"
  fi

  # --- Links -------------------------------------------------------------------

  assert_doc_links_resolve "${RUNBOOK_DOC}" \
    "no relative links found; the hand-off to quality.md, ci-cd.md and the other pages is gone"

  runbook_missing_links=""
  while IFS= read -r want; do
    grep -qF -- "](${want}" "${RUNBOOK_DOC}" || runbook_missing_links+="${want}; "
  done <<'RUNBOOK_LINKS'
../AGENTS.md
../CLAUDE.md
../SECURITY.md
quality.md
ci-cd.md
risk-tiers.md
branch-protection.md
renovate.md
review-rubric.md
security/SECURITY-AI.md
reflections/README.md
RUNBOOK_LINKS
  if [[ -z "${runbook_missing_links}" ]]; then
    pass "the runbook still hands a reader to the pages that hold the detail"
  else
    fail "the runbook still hands a reader to the pages that hold the detail" "no link to: ${runbook_missing_links}"
  fi

fi

# ---------------------------------------------------------------------------
group "Dangling restructuring symlinks (AGENTS.md, docs/review-rubric.md, docs/security/SECURITY-AI.md: the paths a bind-mount must never target)"

# Four documents hand an agent the list of paths a `--mount=type=bind` must not
# target, because a failed bind-mount under a dangling symlink has been observed
# deleting real files from the host. Each list was a hand copy of one `ln -sT`
# chain in the Containerfile, and all four named `/mnt`, `/root`, `/srv` and
# `/opt` while the same step also points `/home`, `/usr/local` and `/ostree` at
# directories nothing in the build creates. The review-rubric group above checks
# only that each path the rubric names is symlinked -- the direction that cannot
# notice an omission -- and only against the rubric's own list.
#
# So the set is computed here from the step itself: a link is dangling when it
# resolves under a directory that step creates empty with `mkdir -p` and no
# later step creates its target. Every copy of the list must equal that set.

dangling_cf_active="$(grep -Ev '^[[:space:]]*#' "${CONTAINERFILE}" |
  sed -e ':a' -e '/\\$/N; s/\\\n[[:space:]]*/ /; ta')"
dangling_step="$(grep -E '^RUN .*rm -rf [^&]*/boot' <<<"${dangling_cf_active}" | head -n 1)"
dangling_step_line="$(grep -nE '^RUN .*rm -rf [^&]*/boot' "${CONTAINERFILE}" | head -n 1 | cut -d: -f1)"
dangling_later="$(grep -Ev '^[[:space:]]*#' "${CONTAINERFILE}" | tail -n +"$((${dangling_step_line:-1} + 1))" |
  sed -e ':a' -e '/\\$/N; s/\\\n[[:space:]]*/ /; ta')"

# Lexically resolve TARGET relative to the directory holding LINK.
dangling_resolve() {
  local link="$1" target="$2" path part out=()
  if [[ "${target}" == /* ]]; then path="${target}"; else path="${link%/*}/${target}"; fi
  local IFS=/
  for part in ${path}; do
    case "${part}" in
    "" | .) ;;
    ..) ((${#out[@]})) && unset 'out[${#out[@]}-1]' ;;
    *) out+=("${part}") ;;
    esac
  done
  printf '/%s\n' "${out[*]}"
}

dangling_links=""
dangling_created="$(grep -oE 'mkdir -p( +/[^ &;]+)+' <<<"${dangling_step}" | sed 's/^mkdir -p //' | tr ' ' '\n')"
dangling_pairs="$(grep -oE 'ln -sT? +[^ ]+ +/[^ &;]+' <<<"${dangling_step}" | sed -E 's/^ln -sT? +//')"
dangling_pair_count=0
while read -r dangling_target dangling_link; do
  [[ -n "${dangling_link:-}" ]] || continue
  dangling_pair_count=$((dangling_pair_count + 1))
  dangling_to="$(dangling_resolve "${dangling_link}" "${dangling_target}")"
  grep -qxF -- "${dangling_to}" <<<"${dangling_created}" && continue
  grep -qxF -- "${dangling_to%/*}" <<<"${dangling_created}" || continue
  grep -qE "mkdir [^&;]*${dangling_to}([[:space:]/;&]|$)" <<<"${dangling_later}" && continue
  dangling_links+="${dangling_link}"$'\n'
done <<<"${dangling_pairs}"
dangling_links="$(sort -u <<<"${dangling_links}" | sed '/^$/d' | tr '\n' ' ')"

if [[ -z "${dangling_step}" || "${dangling_pair_count}" -eq 0 ]]; then
  fail "the Containerfile's directory-restructuring step symlinks directories into /var" \
    "no RUN step with 'rm -rf ... /boot' and 'ln -sT' found in ${CONTAINERFILE}"
elif [[ -z "${dangling_links}" ]]; then
  fail "the directory-restructuring step leaves dangling symlinks the documents can be checked against" \
    "none of its ${dangling_pair_count} link(s) resolves under a directory it creates empty"
else
  pass "the directory-restructuring step leaves ${dangling_links% } dangling"
fi

# Each copy is the backticked paths between two phrases of its own sentence.
# Markdown wraps, so the document is flattened first; an anchor that no longer
# matches extracts nothing and fails rather than passing on an empty set.
dangling_doc_list() {
  local file="$1" from="$2" to="$3"
  # shellcheck disable=SC2016 # the backticks are the documents' own markup
  tr '\n' ' ' <"${file}" | tr -s ' ' | grep -oE "${from}.{0,200}${to}" | head -n 1 |
    grep -oE '`/[a-z/]+`' | tr -d '`' | sort -u | tr '\n' ' '
}

for dangling_copy in \
  "AGENTS.md|intentionally converts|into symlinks into" \
  "AGENTS.md|that means avoiding|as mount targets" \
  "docs/review-rubric.md|targets a path under|after the directory-restructuring step" \
  "docs/security/SECURITY-AI.md|one of the dangling symlinks \\(|\\) the image creates"; do
  IFS='|' read -r dangling_file dangling_from dangling_to_phrase <<<"${dangling_copy}"
  dangling_named="$(dangling_doc_list "${dangling_file}" "${dangling_from}" "${dangling_to_phrase}")"
  if [[ -z "${dangling_named}" ]]; then
    fail "${dangling_file} ('${dangling_from//\\/}') names the dangling symlinks" \
      "the sentence listing them is gone or reworded; nothing was extracted"
  else
    assert_equal "${dangling_file} ('${dangling_from//\\/}') names exactly the symlinks the Containerfile leaves dangling" \
      "${dangling_named% }" "${dangling_links% }"
  fi
done

# The rule itself, against the computed set rather than any document's copy:
# no bind-mount after the restructuring step targets a dangling path.
dangling_bad=""
while IFS= read -r dangling_bind; do
  [[ -n "${dangling_bind}" ]] || continue
  for dangling_link in ${dangling_links}; do
    [[ "${dangling_bind}" == "${dangling_link}" || "${dangling_bind}" == "${dangling_link}/"* ]] &&
      dangling_bad+="${dangling_bind} "
  done
done < <(grep -oE 'type=bind[^[:space:]]*' <<<"${dangling_later}" | grep -oE 'target=[^ ,]+' | cut -d= -f2 | sort -u)
if [[ -z "${dangling_links}" ]]; then
  fail "no bind-mount after the restructuring step targets a dangling symlink" "no dangling set to check against"
elif [[ -z "${dangling_bad}" ]]; then
  pass "no bind-mount after the restructuring step targets a dangling symlink"
else
  fail "no bind-mount after the restructuring step targets a dangling symlink" "${dangling_bad}"
fi

# ---------------------------------------------------------------------------
group "Agent permission boundary (docs/risk-tiers.md T3, docs/security/SECURITY-AI.md invariants: .claude/settings.json, the PreToolUse gate, skills)"

# docs/risk-tiers.md maps paths to tiers and says to take the highest one any
# file in the diff matches. Before these paths were named there, the permission
# table and the gate matched no tier at all and a skill's SKILL.md matched T0's
# `*.md`, so the page routed a new allow row or a relaxed refusal -- which the
# next agent executes with no prompt -- as documentation or as nothing. The T3
# section and the SECURITY-AI.md invariant list are where a reader looks, so
# both are held to naming each path.
boundary_t3="$(awk '/^## T3 — /{ inside = 1; next } inside && /^## /{ exit } inside' docs/risk-tiers.md)"
boundary_invariants="$(awk '/^## Invariants that may not be weakened/{ inside = 1; next } inside && /^## /{ exit } inside' docs/security/SECURITY-AI.md)"
for boundary_path in .claude/settings.json '.claude/hooks/**' '.claude/skills/**'; do
  if grep -Fq "\`${boundary_path}\`" <<<"${boundary_t3}"; then
    pass "docs/risk-tiers.md tiers ${boundary_path} as T3"
  else
    fail "docs/risk-tiers.md tiers ${boundary_path} as T3" "no \`${boundary_path}\` in its T3 section"
  fi
done
for boundary_path in .claude/settings.json .claude/hooks/gate-git-diff.sh '.claude/skills/**'; do
  if grep -Fq "\`${boundary_path}\`" <<<"${boundary_invariants}"; then
    pass "docs/security/SECURITY-AI.md lists ${boundary_path} among the invariants"
  else
    fail "docs/security/SECURITY-AI.md lists ${boundary_path} among the invariants" \
      "no \`${boundary_path}\` under '## Invariants that may not be weakened'"
  fi
done
# The paths must still be the ones that exist, or the two documents name a
# boundary that moved.
for boundary_path in .claude/settings.json .claude/hooks/gate-git-diff.sh; do
  if [[ -f "${boundary_path}" ]]; then
    pass "${boundary_path} exists where the tier table says"
  else
    fail "${boundary_path} exists where the tier table says" "file is missing"
  fi
done
if [[ -n "$(git ls-files -- .claude/skills)" ]]; then
  pass ".claude/skills/ exists where the tier table says"
else
  fail ".claude/skills/ exists where the tier table says" "no tracked file under .claude/skills/"
fi

# ---------------------------------------------------------------------------
group "Risk tiers config (risk-config.json is docs/risk-tiers.md as data: tiers, reach, evidence, path claims, selection rule)"

# docs/risk-tiers.md is read by people. risk-config.json holds the same four
# tiers in a form a program can read -- per tier its id, name, what it reaches,
# the extra evidence it asks for, the evidence commands the page shows, and the
# repository paths the page assigns to it -- plus the rule for choosing among
# them. It is only worth keeping if it cannot drift, so this group reads the
# page and the file against each other and the file against the tree. Nothing
# here changes the policy: the page stays the source and the file is its copy.
#
# A "path claim" is read from the same paragraphs the tier-completeness checks in
# tests/test-pr-review-state.sh read: each tier section's first paragraph, its
# "Plus" paragraphs and (T3) its bold-led bullets. Of the backticked tokens in
# those, a token counts when it has no space, does not start with `/` (an
# in-image path) and either contains a `/` or is exactly a tracked root-level
# file; `*.md` (where the page says "anywhere") and `packages-*.txt` are the two
# root globs. The rest are prose (`BOOTC_VERSION`, `deny`, `ai-fix.yml`) and are
# not paths. The first
# occurrence wins, so `cosign.pub` is listed once, under T3, where it first
# appears.

RISK_CONFIG="risk-config.json"
RISK_DOC="docs/risk-tiers.md"
RISK_ROOT_GLOBS=('packages-*.txt')

risk_trim() { # text
  local text="$1"
  text="${text#"${text%%[![:space:]]*}"}"
  printf '%s' "${text%"${text##*[![:space:]]}"}"
}

risk_section() { # tier id
  awk -v want="## $1 — " 'index($0, want) == 1 { inside = 1; next } inside && /^## / { exit } inside' "${RISK_DOC}"
}

risk_assigning_paragraphs() { # tier id
  risk_section "$1" | awk '
    BEGIN { blank = 1 }
    /^[[:space:]]*$/ { blank = 1; next }
    blank { blank = 0; paragraph++; keep = (paragraph == 1 || /^Plus / || /^- \*\*/) }
    keep'
}

risk_doc_paths() { # tier id
  local section token
  section="$(risk_assigning_paragraphs "$1")"
  # shellcheck disable=SC2016 # the page's own backtick markup
  while IFS= read -r token; do
    [[ -z "${token}" || "${token}" == *" "* || "${token}" == /* ]] && continue
    if [[ "${token}" == */* ]]; then
      printf '%s\n' "${token}"
    elif [[ "${token}" == *'*'* ]]; then
      if [[ "${section}" == *"\`${token}\` anywhere"* ]] ||
        [[ " ${RISK_ROOT_GLOBS[*]} " == *" ${token} "* ]]; then
        printf '%s\n' "${token}"
      fi
    elif git ls-files --error-unmatch -- "${token}" >/dev/null 2>&1; then
      printf '%s\n' "${token}"
    fi
  done < <(grep -oE '`[^`]+`' <<<"${section}" | tr -d '`' | awk '!seen[$0]++')
}

risk_doc_commands() { # tier id: the fenced command lines, comment after two or more spaces
  risk_section "$1" | awk '/^```/ { fenced = !fenced; next } fenced' | sed -E 's/ {2,}# /\t/; s/[[:space:]]+$//'
}

risk_path_exists() { # path from the config
  case "$1" in
    */ | *'*'*) [[ -n "$(git ls-files -- "$1")" ]] ;;
    *) git ls-files --error-unmatch -- "$1" >/dev/null 2>&1 ;;
  esac
}

risk_flat() { tr '\n' ' ' | sed -E 's/\*\*//g; s/ +/ /g'; }

# TOKEN is in stdin as a whole token: a word character at either end of TOKEN
# may not continue into a word character of the text, so `compose` is not
# found in `composefs`. Punctuation at an end (`.wants`, `/usr/lib/...`) needs
# no boundary there.
risk_holds_token() { # token, text on stdin
  awk -v tok="$1" '
    function w(c) { return c ~ /[A-Za-z0-9_]/ }
    {
      s = $0
      while ((i = index(s, tok)) > 0) {
        before = substr(s, i - 1, 1)
        after = substr(s, i + length(tok), 1)
        if ((!w(substr(tok, 1, 1)) || !w(before)) && (!w(substr(tok, length(tok), 1)) || !w(after))) { found = 1; exit }
        s = substr(s, i + 1)
      }
    }
    END { exit !found }'
}

# The T3 section's bold-led bullets, one per line, flattened, markup kept so
# backticked tokens can still be read.
risk_t3_bullets() {
  risk_section T3 | awk '
    /^- \*\*/ { if (b != "") print b; b = $0; next }
    b != "" && /^  [^ ]/ { sub(/^ +/, ""); b = b " " $0; next }
    { if (b != "") print b; b = "" }
    END { if (b != "") print b }'
}

if git ls-files --error-unmatch -- "${RISK_CONFIG}" >/dev/null 2>&1; then
  pass "${RISK_CONFIG} is tracked"
else
  fail "${RISK_CONFIG} is tracked" "git does not track it, so a clean checkout has no machine-readable tiers"
fi

if jq -e '(.tiers | type == "array") and (.rule | type == "object")' "${RISK_CONFIG}" >/dev/null 2>&1; then
  pass "${RISK_CONFIG} parses and has tiers and rule"

  # The tier set, in order, against the page's table and its section headings.
  # Order is part of the contract: "highest" means later in this list.
  risk_table_ids="$(grep -oE '^\| \*\*T[0-9]\*\*' "${RISK_DOC}" | grep -oE 'T[0-9]')"
  risk_heading_ids="$(grep -oE '^## T[0-9] — ' "${RISK_DOC}" | grep -oE 'T[0-9]')"
  risk_config_ids="$(jq -r '.tiers[].id' "${RISK_CONFIG}")"
  assert_equal "${RISK_CONFIG} lists the tiers of the ${RISK_DOC} table, in order" \
    "${risk_config_ids}" "${risk_table_ids}"
  assert_equal "${RISK_DOC} has one section per tier in its table" \
    "${risk_heading_ids}" "${risk_table_ids}"
  assert_equal "every tier in ${RISK_CONFIG} has exactly the keys id, name, reaches, evidence, evidence_commands, paths (T3 adds content_triggers)" \
    "$(jq -r '[.tiers[] | del(.content_triggers) | keys | join(",")] | unique | join(";")' "${RISK_CONFIG}")" \
    "evidence,evidence_commands,id,name,paths,reaches"

  while IFS= read -r risk_id; do
    [[ -z "${risk_id}" ]] && continue
    risk_row="$(grep -E "^\| \*\*${risk_id}\*\* " "${RISK_DOC}")"
    IFS='|' read -r _ risk_cell_name risk_cell_reach risk_cell_evidence _ <<<"${risk_row}"
    risk_cell_name="$(risk_trim "${risk_cell_name}")"
    risk_heading_name="$(grep -E "^## ${risk_id} — " "${RISK_DOC}")"
    risk_cfg() { jq -r --arg id "${risk_id}" ".tiers[] | select(.id == \$id) | $1" "${RISK_CONFIG}"; }

    assert_equal "${risk_id} name in ${RISK_CONFIG} is the table's" \
      "$(risk_cfg .name)" "${risk_cell_name#*\*\* }"
    assert_equal "${risk_id} name in ${RISK_CONFIG} is its section heading's" \
      "$(risk_cfg .name)" "${risk_heading_name#"## ${risk_id} — "}"
    assert_equal "${risk_id} 'reaches' in ${RISK_CONFIG} is the table's" \
      "$(risk_cfg .reaches)" "$(risk_trim "${risk_cell_reach}")"
    assert_equal "${risk_id} 'evidence' in ${RISK_CONFIG} is the table's" \
      "$(risk_cfg .evidence)" "$(risk_trim "${risk_cell_evidence}")"
    assert_equal "${risk_id} paths in ${RISK_CONFIG} are the page's path claims, in the page's order" \
      "$(risk_cfg '.paths[]')" "$(risk_doc_paths "${risk_id}")"
    assert_equal "${risk_id} evidence commands in ${RISK_CONFIG} are the page's fenced commands" \
      "$(risk_cfg '.evidence_commands[] | [.command, .comment // empty] | join("\t")')" \
      "$(risk_doc_commands "${risk_id}")"

    risk_missing=""
    while IFS= read -r risk_path; do
      [[ -z "${risk_path}" ]] && continue
      risk_path_exists "${risk_path}" || risk_missing+="${risk_path} "
    done < <(risk_cfg '.paths[]')
    assert_equal "every ${risk_id} path in ${RISK_CONFIG} is tracked in the tree" "" "${risk_missing}"
  done <<<"${risk_table_ids}"

  # The selection rule, as the page words it. "highest" is defined by the order
  # asserted above; the two sentences are quoted so rewording one on either side
  # fails here instead of leaving the file describing a rule the page dropped.
  risk_doc_flat="$(risk_flat <"${RISK_DOC}")"
  assert_equal "${RISK_CONFIG} selects the highest tier" \
    "$(jq -r '.rule.selection' "${RISK_CONFIG}")" "highest"
  assert_equal "${RISK_CONFIG} rounds up when two tiers look defensible" \
    "$(jq -r '.rule.when_unsure' "${RISK_CONFIG}")" "round-up"
  for risk_key in text when_unsure_text path_match_text; do
    risk_sentence="$(jq -r --arg key "${risk_key}" '.rule[$key]' "${RISK_CONFIG}")"
    if [[ -n "${risk_sentence}" && "${risk_sentence}" != null && "${risk_doc_flat}" == *"${risk_sentence}"* ]]; then
      pass "${RISK_DOC} still says: ${risk_sentence}"
    else
      fail "${RISK_DOC} still says: ${risk_sentence}" "rule.${risk_key} in ${RISK_CONFIG} is not a sentence of the page"
    fi
  done

  # The path claims are a floor. The page says "Classify by what the diff does"
  # because no rule over file paths tells a Containerfile comment fix from a
  # change to how bootc is fetched; a program that only matched `paths` would put
  # a BOOTC_COMMIT edit in T2 and a signing edit in T1. So T3 also carries the
  # page's content triggers as data. Each trigger's page tokens must still be in
  # the page's T3 section, and its file tokens must still be in the files it
  # names, so neither side can move without the other.
  assert_equal "${RISK_CONFIG} treats the path match as a minimum, not a classification" \
    "$(jq -r '.rule.path_match' "${RISK_CONFIG}")" "minimum"
  assert_equal "only T3 carries content_triggers in ${RISK_CONFIG}" \
    "$(jq -r '[.tiers[] | select(has("content_triggers")) | .id] | join(",")' "${RISK_CONFIG}")" "T3"
  risk_t3_flat="$(risk_section T3 | risk_flat)"
  risk_trigger_count=0
  while IFS= read -r risk_trigger; do
    [[ -z "${risk_trigger}" ]] && continue
    risk_trigger_count=$((risk_trigger_count + 1))
    risk_tcfg() { jq -r --arg id "${risk_trigger}" ".tiers[3].content_triggers[] | select(.id == \$id) | $1" "${RISK_CONFIG}"; }
    risk_gone=""
    while IFS= read -r risk_token; do
      [[ -z "${risk_token}" ]] && continue
      [[ "${risk_t3_flat}" == *"${risk_token}"* ]] || risk_gone+="'${risk_token}' "
    done < <(risk_tcfg '.page_tokens[]')
    assert_equal "T3 trigger ${risk_trigger}: every page token is still in the page's T3 section" "" "${risk_gone}"
    risk_gone=""
    while IFS= read -r risk_file; do
      [[ -z "${risk_file}" ]] && continue
      if [[ ! -f "${risk_file}" ]]; then
        risk_gone+="${risk_file}(missing) "
        continue
      fi
      git ls-files --error-unmatch -- "${risk_file}" >/dev/null 2>&1 || risk_gone+="${risk_file}(untracked) "
    done < <(risk_tcfg '.files[]')
    while IFS= read -r risk_token; do
      [[ -z "${risk_token}" ]] && continue
      risk_found=0
      while IFS= read -r risk_file; do
        # Active lines only, as assert_present does: a rationale comment that
        # names the token survives deleting the code that uses it.
        [[ -f "${risk_file}" ]] || continue
        risk_active="$(grep -Ev '^[[:space:]]*#' "${risk_file}")"
        risk_holds_token "${risk_token}" <<<"${risk_active}" && risk_found=1
      done < <(risk_tcfg '.files[]')
      ((risk_found)) || risk_gone+="'${risk_token}' "
    done < <(risk_tcfg '.file_tokens[]')
    assert_equal "T3 trigger ${risk_trigger}: its files are tracked and still hold its tokens" "" "${risk_gone}"
  done < <(jq -r '.tiers[3].content_triggers[].id' "${RISK_CONFIG}")
  check_triggers="$((risk_trigger_count > 0 ? 0 : 1))"
  if ((check_triggers == 0)); then
    pass "${RISK_CONFIG} has T3 content triggers"
  else
    fail "${RISK_CONFIG} has T3 content triggers" "tiers[3] has none, so content-only T3 changes match no tier"
  fi

  # The checks above read the file's tokens against the page and the tree, which
  # holds every token that is listed. They read nothing that is NOT listed: a
  # trigger with no file tokens matches no hunk, a misspelled key reads as an
  # empty list, and a trigger the page still asks for can be deleted outright.
  # So the shape is fixed here, and each trigger is tied to the one T3 bullet
  # it quotes, and each T3 bullet that names no path -- whose only way into the
  # file is a trigger -- must have one.
  assert_equal "${RISK_CONFIG} has exactly the top-level keys \$comment, rule, tiers" \
    "$(jq -r 'keys | join(",")' "${RISK_CONFIG}")" "\$comment,rule,tiers"
  assert_equal "${RISK_CONFIG} rule has exactly the keys selection, text, when_unsure, when_unsure_text, path_match, path_match_text" \
    "$(jq -r '.rule | keys | join(",")' "${RISK_CONFIG}")" \
    "path_match,path_match_text,selection,text,when_unsure,when_unsure_text"
  assert_equal "every T3 content trigger has exactly the keys id, page_tokens, files, file_tokens, each list non-empty and of non-empty strings" \
    "$(jq -r '[.tiers[3].content_triggers[]
        | select((keys != ["file_tokens", "files", "id", "page_tokens"])
          or any(.page_tokens, .files, .file_tokens; type != "array" or length == 0 or any(.[]; type != "string" or . == "")))
        | .id] | join(",")' "${RISK_CONFIG}")" ""
  assert_equal "T3 content trigger ids are unique" \
    "$(jq -r '[.tiers[3].content_triggers[].id] | group_by(.) | map(select(length > 1) | .[0]) | join(",")' "${RISK_CONFIG}")" ""

  # A rule sentence is checked as a substring of the page, so it has to be a
  # whole sentence there: ending in a full stop and starting where one starts.
  # Otherwise "Take the highest tier" or "round up." passes for the sentence.
  for risk_key in text when_unsure_text path_match_text; do
    risk_sentence="$(jq -r --arg key "${risk_key}" '.rule[$key] // ""' "${RISK_CONFIG}")"
    risk_whole=0
    if [[ -n "${risk_sentence}" && "${risk_sentence}" == *[.!?] && "${risk_sentence}" == [A-Z]* ]]; then
      for risk_lead in ". " "! " "? " ": " "| "; do
        [[ "${risk_doc_flat}" == *"${risk_lead}${risk_sentence}"* ]] && risk_whole=1
      done
      [[ "${risk_doc_flat}" == "${risk_sentence}"* ]] && risk_whole=1
    fi
    if ((risk_whole)); then
      pass "rule.${risk_key} in ${RISK_CONFIG} is a whole sentence of ${RISK_DOC}"
    else
      fail "rule.${risk_key} in ${RISK_CONFIG} is a whole sentence of ${RISK_DOC}" \
        "'${risk_sentence}' is not a sentence that starts and ends where one of the page's does"
    fi
  done

  risk_bullets="$(risk_t3_bullets)"
  risk_bullet_count="$(grep -c . <<<"${risk_bullets}")"
  if ((risk_bullet_count >= 8)); then
    pass "${RISK_DOC}'s T3 section reads as bold-led bullets (${risk_bullet_count})"
  else
    fail "${RISK_DOC}'s T3 section reads as bold-led bullets" \
      "read ${risk_bullet_count}; the bullet checks below would pass by reading nothing"
  fi
  risk_anchored=""
  risk_unanchored=""
  while IFS= read -r risk_trigger; do
    [[ -z "${risk_trigger}" ]] && continue
    risk_hits=0
    risk_hit_bullet=""
    while IFS= read -r risk_bullet; do
      [[ -z "${risk_bullet}" ]] && continue
      risk_in=1
      while IFS= read -r risk_token; do
        [[ -z "${risk_token}" ]] && continue
        [[ "${risk_bullet}" == *"${risk_token}"* ]] || risk_in=0
      done < <(jq -r --arg id "${risk_trigger}" '.tiers[3].content_triggers[] | select(.id == $id) | .page_tokens[]?' "${RISK_CONFIG}")
      if ((risk_in)); then
        risk_hits=$((risk_hits + 1))
        risk_hit_bullet="${risk_bullet}"
      fi
    done <<<"${risk_bullets}"
    if ((risk_hits == 1)); then
      risk_anchored+="${risk_hit_bullet}"$'\n'
    else
      risk_unanchored+="${risk_trigger}(${risk_hits} bullets) "
    fi
  done < <(jq -r '.tiers[3].content_triggers[].id' "${RISK_CONFIG}")
  assert_equal "every T3 content trigger quotes exactly one of ${RISK_DOC}'s T3 bullets" "" "${risk_unanchored}"

  risk_pathless=0
  risk_unanchored=""
  while IFS= read -r risk_bullet; do
    [[ -z "${risk_bullet}" ]] && continue
    risk_bullet_paths=0
    # shellcheck disable=SC2016 # the page's own backtick markup
    while IFS= read -r risk_token; do
      [[ -z "${risk_token}" || "${risk_token}" == *" "* || "${risk_token}" == /* ]] && continue
      if [[ "${risk_token}" == */* ]] || git ls-files --error-unmatch -- "${risk_token}" >/dev/null 2>&1; then
        risk_bullet_paths=1
      fi
    done < <(grep -oE '`[^`]+`' <<<"${risk_bullet}" | tr -d '`')
    ((risk_bullet_paths)) && continue
    risk_pathless=$((risk_pathless + 1))
    if ! grep -qxF -- "${risk_bullet}" <<<"${risk_anchored}"; then
      risk_heading="${risk_bullet#- \*\*}"
      risk_unanchored+="'${risk_heading%%\*\**}' "
    fi
  done <<<"${risk_bullets}"
  assert_equal "every T3 bullet in ${RISK_DOC} that names no path has a content trigger in ${RISK_CONFIG}" "" "${risk_unanchored}"
  if ((risk_pathless >= 4)); then
    pass "${RISK_DOC} still has T3 bullets that only a content trigger can carry (${risk_pathless})"
  else
    fail "${RISK_DOC} still has T3 bullets that only a content trigger can carry" \
      "read ${risk_pathless}; the check above would pass by reading none"
  fi
else
  fail "${RISK_CONFIG} parses and has tiers and rule" "missing, not valid JSON, or tiers/rule have the wrong type"
fi

# The file is itself a harness file, so the page has to say so by name.
# shellcheck disable=SC2016 # the page's own backtick markup
if grep -Fq '`risk-config.json`' <<<"$(risk_section T1)"; then
  pass "${RISK_DOC} tiers ${RISK_CONFIG} as T1"
else
  fail "${RISK_DOC} tiers ${RISK_CONFIG} as T1" "no \`risk-config.json\` in its T1 section"
fi

# ---------------------------------------------------------------------------
group "Supply chain (docs/security/SECURITY-AI.md: every dependency is pinned, and the pins are tracked)"

# The "Supply chain" section is a table of dependency KINDS -- what pins each
# one, and what moves the pin -- plus the one exception, Arch packages, and the
# one automerge carve-out. Other groups check the pins themselves (every
# action on a SHA, the FROM digests, renovate.json's regexes against the
# workflows). Nothing read this table, so it could name a kind the tree
# stopped having, or miss one it gained, and the page an agent is told to read
# before touching the trust model would still pass.
#
# Every row is joined to the tree in both directions:
#
#   - The `Digest` row names every image the Containerfile builds FROM by the
#     last component of its repository. It said "Base image" while two FROMs
#     are digest-pinned, and the `brew` payload is the one it left out.
#   - The custom-manager rows name exactly the dependencies renovate.json has a
#     custom manager for, and each row's "Pinned by" is what that manager
#     reads: a commit when the regex captures `currentDigest`, a tag when the
#     datasource is `docker`, a version string otherwise.
#   - The Actions row's "version in a trailing comment" is held on every
#     `uses:` line; the SHA check elsewhere accepts a pin without one, and
#     Renovate needs the comment to say which release the SHA is.
SUPPLY_DOC="docs/security/SECURITY-AI.md"
supply_section="$(awk '/^## Supply chain$/{ inside = 1; next } inside && /^## /{ exit } inside' "${SUPPLY_DOC}")"
supply_flat="$(tr '\n' ' ' <<<"${supply_section}" | tr -s '[:space:]' ' ')"
# Table body rows: `| a | b | c |`, minus the header and the `| --- |` rule.
supply_rows="$(grep -E '^\|' <<<"${supply_section}" | tail -n +3)"

# The page's threat model depends on how an update arrives. Nothing in the image
# starts one: no timer runs `bootc upgrade`, so it waits for the machine's owner.
supply_whole="$(tr '\n' ' ' <"${SUPPLY_DOC}" | tr -s '[:space:]' ' ')"
# shellcheck disable=SC2016 # literal backticks
if grep -Eq 'timers\.target\.wants/bootc-fetch-apply-updates\.timer' "${CONTAINERFILE}"; then
  fail "${SUPPLY_DOC} says how an update reaches a machine" \
    "the Containerfile now enables bootc's update timer; describe automatic updates in ${SUPPLY_DOC} and change this check"
elif [[ "${supply_whole}" == *'arriving with the next `bootc upgrade` its owner runs'* ]]; then
  pass "${SUPPLY_DOC} says how an update reaches a machine"
else
  fail "${SUPPLY_DOC} says how an update reaches a machine" \
    "the image enables no update timer, so machines do not update by themselves"
fi

# cell ROW N -> the Nth cell, trimmed.
supply_cell() {
  awk -F'|' -v n="$2" '{ c = $(n + 1); gsub(/^[[:space:]]+|[[:space:]]+$/, "", c); print c }' <<<"$1"
}
# Dependency cell -> one lowercase name per line: the first word of each
# comma-separated entry, backticks and parentheses stripped.
supply_names() {
  tr ',' '\n' <<<"$1" | sed -E 's/^[[:space:]]+//; s/[`()]//g; s/[[:space:]].*//' | tr '[:upper:]' '[:lower:]' | grep -v '^$'
}

if [[ -z "${supply_rows}" ]]; then
  fail "${SUPPLY_DOC} still has its supply-chain table" "no table rows under '## Supply chain'"
else
  pass "${SUPPLY_DOC} still has its supply-chain table"
fi

# The Digest row against the Containerfile's external FROMs. A FROM naming an
# earlier stage (`FROM base-core AS kde`) consumes nothing new; one naming a
# registry path does.
supply_digest_row="$(while IFS= read -r row; do
  [[ "$(supply_cell "${row}" 2)" == "Digest" ]] && printf '%s\n' "${row}"
done <<<"${supply_rows}")"
# The parenthesised names are the images; the words around them are prose.
# shellcheck disable=SC2016 # backticks are the doc's literal markup
supply_digest_names="$(supply_cell "${supply_digest_row}" 1 | grep -oE '\(`[^`]+`\)' | tr -d '()`' | sort -u | tr '\n' ' ')"
supply_from_images="$(grep -E '^FROM [^[:space:]]+/' "${CONTAINERFILE}" | awk '{print $2}')"
supply_from_names="$(sed -E 's/[@:].*//; s#.*/##' <<<"${supply_from_images}" | sort -u | tr '\n' ' ')"
assert_equal "${SUPPLY_DOC}'s Digest row names every image the Containerfile builds FROM, and no other" \
  "${supply_digest_names}" "${supply_from_names}"
supply_unpinned="$(grep -vE '@sha256:[0-9a-f]{64}$' <<<"${supply_from_images}" | tr '\n' ' ')"
if [[ -n "${supply_from_images}" && -z "${supply_unpinned}" ]]; then
  pass "every image the Containerfile builds FROM is pinned by digest, as the Digest row says"
else
  fail "every image the Containerfile builds FROM is pinned by digest, as the Digest row says" \
    "not digest-pinned: ${supply_unpinned:-no external FROM found}"
fi

# The custom-manager rows against renovate.json's customManagers.
supply_doc_managed=""
supply_doc_pinned=""
while IFS= read -r row; do
  [[ "$(supply_cell "${row}" 3)" == *"custom manager"* ]] || continue
  row_pinned="$(supply_cell "${row}" 2)"
  while IFS= read -r name; do
    supply_doc_managed+="${name}"$'\n'
    supply_doc_pinned+="${name}=${row_pinned}"$'\n'
  done < <(supply_names "$(supply_cell "${row}" 1)")
done <<<"${supply_rows}"
supply_tree_managed="$(jq -r '.customManagers[].depNameTemplate | split("/") | last | ascii_downcase' "${RENOVATE}" | sort -u)"
assert_equal "${SUPPLY_DOC}'s custom-manager rows name every dependency renovate.json has a custom manager for, and no other" \
  "$(sort -u <<<"${supply_doc_managed}" | grep -v '^$' | tr '\n' ' ')" "$(tr '\n' ' ' <<<"${supply_tree_managed}")"

supply_wrong_pin=""
while IFS=$'\t' read -r name datasource digest; do
  [[ -n "${name}" ]] || continue
  if [[ "${digest}" == "true" && "${datasource}" == "docker" ]]; then
    expected="digest"
  elif [[ "${digest}" == "true" && "${datasource}" == "github-release-attachments" ]]; then
    expected="SHA-256"
  elif [[ "${digest}" == "true" ]]; then
    expected="commit"
  elif [[ "${datasource}" == "docker" ]]; then
    expected="Version tag"
  else
    expected="Version string"
  fi
  stated="$(grep -m1 "^${name}=" <<<"${supply_doc_pinned}")"
  stated="${stated#*=}"
  [[ "${stated}" == *"${expected}"* ]] ||
    supply_wrong_pin+="${name}: renovate.json reads a ${expected}, the row says '${stated}' | "
done < <(jq -r '.customManagers[] |
  [(.depNameTemplate | split("/") | last | ascii_downcase), .datasourceTemplate,
   (.matchStrings | join(" ") | test("\\?<currentDigest>"))] | @tsv' "${RENOVATE}")
if [[ -z "${supply_wrong_pin}" ]]; then
  pass "each custom-manager row's 'Pinned by' is what renovate.json's manager for it reads"
else
  fail "each custom-manager row's 'Pinned by' is what renovate.json's manager for it reads" "${supply_wrong_pin}"
fi

# The Actions row: a SHA, with the version in a trailing comment.
supply_actions_row="$(grep -E '^\| GitHub Actions \|' <<<"${supply_rows}")"
if [[ "$(supply_cell "${supply_actions_row}" 2)" == "Commit SHA, with the version in a trailing comment" ]]; then
  pass "${SUPPLY_DOC} says actions are pinned by commit SHA with the version in a trailing comment"
else
  fail "${SUPPLY_DOC} says actions are pinned by commit SHA with the version in a trailing comment" \
    "row is '${supply_actions_row}'"
fi
supply_uncommented=""
while IFS= read -r uses_line; do
  supply_uncommented+="${uses_line} | "
done < <(grep -HE '^[[:space:]]*-?[[:space:]]*uses:' .github/workflows/*.y*ml |
  grep -vE 'uses:[[:space:]]*[^@[:space:]]+@[0-9a-f]{40} # v[0-9][^[:space:]]*[[:space:]]*$')
if [[ -z "${supply_uncommented}" ]]; then
  pass "every workflow action pin carries its version in a trailing comment"
else
  fail "every workflow action pin carries its version in a trailing comment" "${supply_uncommented}"
fi

# The Arch exception: the lists it names are the lists there are, they carry
# no version constraint, no Renovate manager reads them, the build takes
# whatever pacman -Syu gives it, and PACMAN_CACHE_BUST exists.
# shellcheck disable=SC2016 # backticks are the doc's literal markup
supply_doc_lists="$(grep -oE '`packages-[a-z]+\.txt`' <<<"${supply_section}" | tr -d '`' | sort -u | tr '\n' ' ')"
supply_tree_lists="$(git ls-files -- 'packages-*.txt' | sort -u | tr '\n' ' ')"
assert_equal "${SUPPLY_DOC}'s Arch-package exception names every package list, and no other" \
  "${supply_doc_lists}" "${supply_tree_lists}"
supply_constrained=""
for list in ${supply_tree_lists}; do
  while IFS= read -r hit; do
    supply_constrained+="${list}: ${hit} | "
  done < <(grep -vE '^[[:space:]]*(#|$)' "${list}" | grep -E '[<>=]')
done
if [[ -z "${supply_constrained}" ]]; then
  pass "the package lists carry no version constraints, as ${SUPPLY_DOC} says"
else
  fail "the package lists carry no version constraints, as ${SUPPLY_DOC} says" "${supply_constrained}"
fi
supply_tracked_lists=""
while IFS= read -r pattern; do
  pattern="${pattern#/}"
  pattern="${pattern%/}"
  for list in ${supply_tree_lists}; do
    grep -qE -- "${pattern}" <<<"${list}" && supply_tracked_lists+="${list} by ${pattern} | "
  done
done < <(jq -r '.customManagers[].managerFilePatterns[]' "${RENOVATE}")
if [[ -z "${supply_tracked_lists}" ]]; then
  pass "no Renovate custom manager reads a package list, as ${SUPPLY_DOC} says"
else
  fail "no Renovate custom manager reads a package list, as ${SUPPLY_DOC} says" "${supply_tracked_lists}"
fi
# Per list: each stage runs its own -Syu, so one surviving line would satisfy a
# whole-file match for all of them.
for list in ${supply_tree_lists}; do
  assert_present "the build installs ${list} with pacman -Syu, as ${SUPPLY_DOC} says" \
    "${CONTAINERFILE}" "^[[:space:]]*pacman -Syu .*/tmp/${list//./\\.}"
done
assert_present "PACMAN_CACHE_BUST, which ${SUPPLY_DOC} gives as the reason for the exception, still exists" \
  "${CONTAINERFILE}" '^ARG PACMAN_CACHE_BUST='
supply_t2="$(awk '/^## T2 — /{ inside = 1; next } inside && /^## /{ exit } inside' docs/risk-tiers.md)"
# shellcheck disable=SC2016 # backticks are the doc's literal markup
if [[ "${supply_flat}" == *"Adding a package name to one of those lists is a normal T2 change"* ]] &&
  grep -Fq '`packages-*.txt`' <<<"${supply_t2}"; then
  pass "adding a package is T2 in both ${SUPPLY_DOC} and docs/risk-tiers.md"
else
  fail "adding a package is T2 in both ${SUPPLY_DOC} and docs/risk-tiers.md" \
    "the sentence is gone from ${SUPPLY_DOC}, or risk-tiers.md's T2 no longer names \`packages-*.txt\`"
fi

# "Renovate automerges most updates ... with three carve-outs": major
# `bootc-dev/bootc` bumps, a digest that changes under the same version, and the
# same for actions pinned to a full release. The count is the claim: another
# `automerge: false` rule would make "three" false and go unmentioned here.
supply_carveouts="$(jq '[.packageRules[] | select(.automerge == false)] | length' "${RENOVATE}")"
supply_carveout_word="$(grep -oE 'accepted risk with [a-z]+ carve-outs?' <<<"${supply_flat}" | awk '{print $4}')"
assert_equal "${SUPPLY_DOC} counts renovate.json's automerge carve-outs" \
  "${supply_carveout_word}" "$(number_word "${supply_carveouts}")"
supply_carveout_rule="$(jq -c '[.packageRules[] | select(.automerge == false) | {matchPackageNames, matchUpdateTypes}
  + (if .matchCurrentValue then {matchManagers, matchCurrentValue} else {} end)]' "${RENOVATE}")"
# shellcheck disable=SC2016 # backticks are the doc's literal markup
if [[ "${supply_flat}" == *'**major `bootc-dev/bootc` bumps never automerge**'* &&
  "${supply_flat}" == *'**a digest that changes under the same version never automerges**'* &&
  "${supply_flat}" == *'**the same holds for actions pinned to a full release**'* &&
  "${supply_carveout_rule}" == '[{"matchPackageNames":["bootc-dev/bootc"],"matchUpdateTypes":["major"]},{"matchPackageNames":["bootc-dev/bootc","SELinuxProject/selinux","quay.io/coreos/chunkah"],"matchUpdateTypes":["digest"]},{"matchPackageNames":null,"matchUpdateTypes":["digest"],"matchManagers":["github-actions"],"matchCurrentValue":"/^v\\d+\\.\\d+\\.\\d+$/"}]' ]]; then
  pass "${SUPPLY_DOC}'s carve-outs are the three renovate.json has"
else
  fail "${SUPPLY_DOC}'s carve-outs are the three renovate.json has" \
    "renovate.json's automerge:false rules are ${supply_carveout_rule}"
fi

# BOOTC_COMMIT, LIBSELINUX_COMMIT and the chunkah digest exist so that a moved
# upstream tag stops the build. Renovate reports a moved tag as a `digest`
# update, so merging those unread would undo the pin. The last matching rule
# wins, as in Renovate itself.
for pinned_dep in bootc-dev/bootc SELinuxProject/selinux quay.io/coreos/chunkah; do
  assert_equal "a moved ${pinned_dep} release tag is not merged automatically" \
    "$(jq -r --arg dep "${pinned_dep}" '[.packageRules[]
      | select(has("automerge"))
      | select(.matchManagers == null)
      | select(.matchPackageNames == null or (.matchPackageNames | index($dep)))
      | select(.matchUpdateTypes == null or (.matchUpdateTypes | index("digest")))
      | .automerge] | last | tostring' "${RENOVATE}")" "false"
done

# The same for actions. A pin commented with a full `vX.Y.Z` names one release,
# so a new commit under it is a moved tag. A major tag such as `v7` moves on
# every upstream release and keeps automerging. Read every pin in the workflows,
# so a new one is covered without being listed here.
action_full_pins=0
while read -r action version; do
  expected=true
  if [[ "${version}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    expected=false
    action_full_pins=$((action_full_pins + 1))
  fi
  assert_equal "a digest update of ${action} ${version} has automerge ${expected}" \
    "$(jq -r --arg dep "${action}" --arg version "${version}" '[.packageRules[]
      | select(has("automerge"))
      | select(.matchManagers == null or (.matchManagers | index("github-actions")))
      | select(.matchPackageNames == null or (.matchPackageNames | index($dep)))
      | select(.matchUpdateTypes == null or (.matchUpdateTypes | index("digest")))
      | select(.matchCurrentValue == null or
          (.matchCurrentValue[1:-1] as $re | $version | test($re)))
      | .automerge] | last | tostring' "${RENOVATE}")" "${expected}"
done < <(sed -nE 's/^[[:space:]]*-?[[:space:]]*uses:[[:space:]]*([^@[:space:]]+)@[0-9a-f]{40} # (v[^[:space:]]+).*/\1 \2/p' \
  .github/workflows/*.y*ml | sort -u)
if ((action_full_pins > 0)); then
  pass "the moved-tag check found actions pinned to a full release"
else
  fail "the moved-tag check found actions pinned to a full release" "no vX.Y.Z pin was read"
fi

# ---------------------------------------------------------------------------
group "Per-package rechunking (docs/ci-cd.md: chunkah reads the pacman database, and no stage tags files for it)"
# chunkah learns which package owns a file from the pacman database, which it
# finds through DBPath in /etc/pacman.conf. A user.component xattr overrides
# that, and on a directory it covers everything untagged below it. The tagging
# pass this repository used to run tagged /usr/bin and /usr/lib through the
# /bin and /lib symlinks, so bootc and the initramfs shared one layer that
# changed every day (issue #909).
CHUNK_DOC="docs/ci-cd.md"
CHUNK_GATED_STEPS=("Rechunk image with chunkah" "Push To GHCR" "Sign container image"
  "Verify the signature as hosts read it" "Move latest to the signed image")

assert_absent "no Containerfile stage tags files for chunkah" \
  "${CONTAINERFILE}" 'setfattr|user\.component|CHUNK_TAG' \
  "an xattr tag overrides the pacman database chunkah reads"
assert_absent "the build workflow passes no file-tagging build argument" \
  "${BUILD_WORKFLOW}" 'CHUNK_TAG' \
  "no Containerfile stage declares CHUNK_TAG, so nothing reads it"

# The rewrite that moves the database out of /var, run on the lines the Arch
# image ships. A DBPath left commented out sends chunkah to /var/lib/pacman,
# which the image does not have, and no file would belong to a package.
chunk_conf_sed="$(stage_instructions base-core | grep -oE 'sed -i -e "/= \*[^&|]*/etc/pacman\.conf' | sed -E 's/^sed -i /sed /; s# /etc/pacman\.conf$##')"
assert_equal "the pacman.conf rewrite sets the DBPath chunkah reads to the database's new place" \
  "$(printf '[options]\n#DBPath      = /var/lib/pacman/\n' | bash -c "${chunk_conf_sed:-false}" | grep '^DBPath')" \
  "DBPath      = /usr/lib/sysimage/lib/pacman/"

# An image is rechunked exactly when it is published. The steps' conditions are
# compared whole: checking only that each mentions `pull_request` would pass a
# condition with one branch dropped.
chunk_step_if() {
  awk -v want="$1" '
    /^      - name: / { step = substr($0, 15); next }
    step == want && /^        if: / { print substr($0, 13); exit }
  ' "${BUILD_WORKFLOW}"
}
chunk_cond="$(chunk_step_if "${CHUNK_GATED_STEPS[0]}")"
if [[ -n "${chunk_cond}" ]]; then
  pass "the ${CHUNK_GATED_STEPS[0]} step has a condition to compare the publishing steps against"
else
  fail "the ${CHUNK_GATED_STEPS[0]} step has a condition to compare the publishing steps against" \
    "no 'if:' was read from ${BUILD_WORKFLOW}"
fi
for chunk_gated in "${CHUNK_GATED_STEPS[@]:1}"; do
  assert_equal "the image is rechunked exactly when the ${chunk_gated} step runs" \
    "${chunk_cond}" "$(chunk_step_if "${chunk_gated}")"
done

# The page, read as a subject rather than cited.
if [[ ! -f "${CHUNK_DOC}" ]]; then
  fail "${CHUNK_DOC} exists" "the rechunking section cannot be checked"
else
  chunk_section="$(awk '
    /^## / { inside = ($0 ~ /^## Per-package rechunking/) ; if (!inside && done) exit ; if (inside) done = 1 }
    inside
  ' "${CHUNK_DOC}" | tr '\n' ' ' | tr -s '[:space:]' ' ')"
  if [[ -n "${chunk_section}" ]]; then
    pass "${CHUNK_DOC} has the per-package rechunking section"
  else
    fail "${CHUNK_DOC} has the per-package rechunking section" "no '## Per-package rechunking' heading"
  fi
  # shellcheck disable=SC2016 # literal backticks
  chunk_doc_step="$(grep -oE '`[^`]+` step' <<<"${chunk_section}" | head -n 1 | sed -E 's/^`([^`]+)` step$/\1/')"
  assert_equal "the rechunk step ${CHUNK_DOC} names is the one ${BUILD_WORKFLOW} runs" \
    "${chunk_doc_step}" "${CHUNK_GATED_STEPS[0]}"
  # shellcheck disable=SC2016 # literal backticks
  for chunk_claim in 'It finds the database through `DBPath` in `/etc/pacman.conf`.' \
    'No stage of the `Containerfile` tags files for it.'; do
    if [[ "${chunk_section}" == *"${chunk_claim}"* ]]; then
      pass "${CHUNK_DOC} says: ${chunk_claim}"
    else
      fail "${CHUNK_DOC} says: ${chunk_claim}" "the sentence changed; re-check it against the checks above"
    fi
  done
fi

# ---------------------------------------------------------------------------
group "README project status (the beta section's claims about CI are joined to the workflows)"

# README.md's "Project status" section tells a reader what CI does and does not
# prove, and lists the criteria for calling the image stable as unticked boxes.
# Two of those boxes describe CI jobs, and the prose above them says the same
# thing in the present tense. Nothing read the section, so a boot or upgrade job
# added to a workflow would leave the README still telling users that it does
# not exist, and a job removed would leave its box ticked.
#
# The tree side is computed, not assumed: every active (non-comment) line in
# .github/workflows/ that runs a VM or moves a deployment. The boot box asks
# for a boot on every pull request, so only a boot in a workflow that runs on
# `pull_request` can tick it, as build.yml's does; a boot of the published
# image on a schedule (boot-test.yml) cannot. While either exists the README
# must name it rather than say nothing in CI boots the image. The box and the
# workflows must agree in both directions, so whoever adds or removes the boot
# updates the README in the same change.
# docs/quality.md's "Where the gaps are" list carries the same
# statement and is joined the same way.

STATUS_DOC="README.md"
STATUS_QUALITY_DOC="docs/quality.md"
status_section="$(awk '/^## Project status$/ { on = 1; print; next } on && /^## / { exit } on' "${STATUS_DOC}")"

if [[ -z "${status_section}" ]]; then
  fail "${STATUS_DOC} still has its Project status section" \
    "no '## Project status' heading; every check below would pass by reading nothing"
else
  pass "${STATUS_DOC} still has its Project status section"

  # Active workflow lines that boot an image or upgrade a deployment. Comments
  # are dropped first: a rationale comment naming virt-install is not a job.
  status_boot_hits=""
  status_pr_boot_hits=""
  status_boot_workflows=""
  status_upgrade_hits=""
  for status_wf in .github/workflows/*.yml .github/workflows/*.yaml; do
    [[ -f "${status_wf}" ]] || continue
    status_wf_boots=""
    while IFS= read -r status_hit; do
      status_boot_hits+="${status_wf}:${status_hit} "
      status_wf_boots=1
      if grep -qE '^  pull_request:' "${status_wf}"; then
        status_pr_boot_hits+="${status_wf}:${status_hit} "
      fi
    done < <(grep -nE -- 'qemu-system|virt-install|virsh[[:space:]]|systemd-vmspawn|bcvk' "${status_wf}" |
      grep -v '^[0-9]*:[[:space:]]*#')
    [[ -z "${status_wf_boots}" ]] || status_boot_workflows+="${status_wf##*/} "
    while IFS= read -r status_hit; do
      status_upgrade_hits+="${status_wf}:${status_hit} "
    done < <(grep -nE -- 'bootc[[:space:]]+(upgrade|switch)' "${status_wf}" |
      grep -v '^[0-9]*:[[:space:]]*#')
  done

  # Each box is read by its own words, and must be present exactly once, so a
  # rewrite that deletes the criterion fails here instead of skipping the join.
  # $2 is the section to read.
  status_box_state() {
    local needle="$1" lines
    lines="$(grep -E -- "^- \[[ xX]\] ${needle}" <<<"$2")"
    if [[ -z "${lines}" ]]; then
      printf 'missing'
    elif [[ "$(wc -l <<<"${lines}")" -ne 1 ]]; then
      printf 'duplicated'
    elif [[ "${lines}" == "- [ ] "* ]]; then
      printf 'open'
    else
      printf 'ticked'
    fi
  }

  status_boot_box="$(status_box_state 'CI boots the built image' "${status_section}")"

  # The upgrade box in section $1, judged against the workflow lines in $2 that
  # upgrade a deployment (empty when none does). A test that has never passed
  # proves nothing, and no file here can show that it has. So the box may stay
  # open beside the test only while the section says why, and that sentence goes
  # when the box is ticked.
  status_upgrade_verdict() {
    local box want=ticked
    box="$(status_box_state 'CI upgrades a system deployed from the previous' "$1")"
    if [[ -z "$2" ]] ||
      grep -qF 'no run of it has passed yet' <<<"$(tr '\n' ' ' <<<"$1" | tr -s ' ')"; then
      want=open
    fi
    if [[ "${box}" == "${want}" ]]; then
      printf 'accepted'
    else
      printf 'refused: the box is %s, not %s' "${box}" "${want}"
    fi
  }

  if [[ -z "${status_pr_boot_hits}" ]]; then
    assert_equal "${STATUS_DOC}'s 'CI boots the built image' criterion is open while no pull request workflow boots a VM" \
      "${status_boot_box}" "open"
  else
    assert_equal "${STATUS_DOC}'s 'CI boots the built image' criterion is ticked while a pull request workflow boots a VM" \
      "${status_boot_box}" "ticked"
  fi
  # A workflow that boots the image on any trigger is named in the section, so
  # the prose cannot go on implying that nothing in CI boots it.
  for status_boot_wf in ${status_boot_workflows}; do
    if [[ "${status_section}" == *"${status_boot_wf}"* ]]; then
      pass "${STATUS_DOC}'s Project status section names ${status_boot_wf}, which boots the image"
    else
      fail "${STATUS_DOC}'s Project status section names ${status_boot_wf}, which boots the image" \
        "the section does not mention it, so a reader is not told CI boots the image"
    fi
  done
  assert_equal "${STATUS_DOC}'s upgrade criterion is ticked once a workflow upgrades a deployment, or open while none does or the section says no run of it has passed yet" \
    "$(status_upgrade_verdict "${status_section}" "${status_upgrade_hits}")" "accepted"

  # The README is only ever in one of these states, so the others are fixtures.
  # The sentence is the one way to keep the box open beside a workflow that
  # upgrades; every other disagreement is refused.
  status_fixture_check() {
    assert_equal "the upgrade criterion rule reads $1" \
      "$(status_upgrade_verdict "$2" "$3")" "$4"
  }
  status_fixture_hit="boot-test.yml:1:run: bootc upgrade "
  status_fixture_open="- [ ] CI upgrades a system deployed from the previous image."
  status_fixture_ticked="- [x] CI upgrades a system deployed from the previous image."
  # Wrapped, as the README wraps it.
  status_fixture_unproven=$'  It is new and no run of it\n  has passed yet.\n'
  status_fixture_check "an open box beside an upgrade workflow, with no reason given, as refused" \
    "${status_fixture_open}" "${status_fixture_hit}" "refused: the box is open, not ticked"
  status_fixture_check "an open box beside an upgrade workflow no run of which has passed as accepted" \
    "${status_fixture_unproven}${status_fixture_open}" "${status_fixture_hit}" "accepted"
  status_fixture_check "a ticked box while the section says no run has passed as refused" \
    "${status_fixture_unproven}${status_fixture_ticked}" "${status_fixture_hit}" "refused: the box is ticked, not open"
  status_fixture_check "a ticked box beside an upgrade workflow as accepted" \
    "${status_fixture_ticked}" "${status_fixture_hit}" "accepted"
  status_fixture_check "a ticked box with no upgrade workflow as refused" \
    "${status_fixture_ticked}" "" "refused: the box is ticked, not open"
  status_fixture_check "an open box with no upgrade workflow as accepted" \
    "${status_fixture_open}" "" "accepted"
  status_fixture_check "a section that lost the box as refused, whatever it says about runs" \
    "${status_fixture_unproven}" "${status_fixture_hit}" "refused: the box is missing, not open"

  # The prose statement the boxes back. Joined to both hit lists: it is true
  # only while both are empty.
  # The sentence wraps, so compare it with line breaks and indentation folded.
  if [[ "$(tr '\n' ' ' <<<"${status_section}" | tr -s ' ')" == *"Nothing in CI boots the result, runs first boot, or upgrades a deployed system to the new image."* ]]; then
    status_says_no_boot=1
  else
    status_says_no_boot=0
  fi
  if [[ -z "${status_boot_hits}${status_upgrade_hits}" ]]; then
    assert_equal "${STATUS_DOC} still says nothing in CI boots or upgrades the image, which is true" \
      "${status_says_no_boot}" "1"
  else
    assert_equal "${STATUS_DOC} no longer says nothing in CI boots or upgrades the image, since a workflow now does" \
      "${status_says_no_boot}" "0"
  fi

  # docs/quality.md's gap list is where the README sends the reader for the
  # full picture, and it opens with the same claim.
  if grep -qF -- '- **No boot or upgrade test in CI.**' "${STATUS_QUALITY_DOC}"; then
    status_quality_says=1
  else
    status_quality_says=0
  fi
  if [[ -z "${status_boot_hits}${status_upgrade_hits}" ]]; then
    assert_equal "${STATUS_QUALITY_DOC}'s gap list still names the missing boot/upgrade test the README points to" \
      "${status_quality_says}" "1"
  else
    assert_equal "${STATUS_QUALITY_DOC}'s gap list no longer names a boot/upgrade gap a workflow has closed" \
      "${status_quality_says}" "0"
  fi

  # "Every pull request ... runs the shell suite and a quickstart dry run."
  # Every pull request to main runs build.yml or docs-tests.yml (their
  # complementary path filters are asserted elsewhere in this file); each must
  # still run check-coverage.sh, which must still run run-tests.sh, whose
  # manifest must still list the dry run.
  for status_wf in "${BUILD_WORKFLOW}" .github/workflows/docs-tests.yml; do
    assert_present "${status_wf} still runs the shell suite the Project status section says every pull request runs" \
      "${status_wf}" '^[[:space:]]*run:[[:space:]]*\./tests/check-coverage\.sh[[:space:]]*$'
  done
  # shellcheck disable=SC2016 # literal ${BASH} and ${SCRIPT_DIR}
  assert_present "tests/check-coverage.sh still runs tests/run-tests.sh" \
    "tests/check-coverage.sh" '"\$\{BASH\}" "\$\{SCRIPT_DIR\}/run-tests\.sh"'
  assert_present "the quickstart dry run the Project status section names is still in the test manifest" \
    "tests/test-manifest" '^e2e/test-quickstart-dry-run\.sh$'

  # "Installs follow `:latest`." The tag every publish repoints.
  # shellcheck disable=SC2016 # literal backticks
  if [[ "${status_section}" == *'Installs follow `:latest`'* ]]; then
    status_default_tag="$(sed -n 's/^[[:space:]]*DEFAULT_TAG:[[:space:]]*"\{0,1\}\([A-Za-z0-9._-]*\)"\{0,1\}[[:space:]]*$/\1/p' "${BUILD_WORKFLOW}" | head -1)"
    assert_equal "the tag the Project status section says installs follow is build.yml's DEFAULT_TAG" \
      "${status_default_tag}" "latest"
  else
    fail "the tag the Project status section says installs follow is build.yml's DEFAULT_TAG" \
      "the 'Installs follow \`:latest\`' sentence changed; re-check it against DEFAULT_TAG"
  fi

  # "Every pull request that changes more than documentation builds the image."
  # build.yml's pull_request trigger has a paths-ignore list, and a pull request
  # that matches only those paths runs docs-tests.yml, which does not build. The
  # README said every pull request built the image until #428; the scope has to
  # stay while the filter does. Read from the pull_request block itself, since
  # the push trigger carries the same list.
  status_flat="$(tr '\n' ' ' <<<"${status_section}" | tr -s ' ')"
  status_pr_ignore="$(awk '
    /^  pull_request:[[:space:]]*$/ { pr = 1; next }
    pr && /^  [^ ]/ { exit }
    pr && /^    paths-ignore:/ { grab = 1; next }
    pr && grab && /^      - / { item = substr($0, 9); gsub(/"/, "", item); printf "%s ", item; next }
    grab { grab = 0 }
  ' "${BUILD_WORKFLOW}")"
  if [[ -n "${status_pr_ignore// /}" ]]; then
    if [[ "${status_flat}" == *"Every pull request that changes more than documentation builds the image"* ]]; then
      pass "${STATUS_DOC} scopes the build claim to the pull requests build.yml does not skip"
    else
      fail "${STATUS_DOC} scopes the build claim to the pull requests build.yml does not skip" \
        "build.yml's pull_request trigger ignores ${status_pr_ignore% }, but the 'Every pull request that changes more than documentation builds the image' sentence is gone"
    fi
  else
    fail "${STATUS_DOC} scopes the build claim to the pull requests build.yml does not skip" \
      "build.yml's pull_request trigger no longer has a paths-ignore list; every pull request builds now, so drop the scope"
  fi

  # "Each publish also pushes a dated tag, `YYYYMMDD`, but old images are
  # pruned." Both halves are build.yml: the metadata step's date-only tag rule,
  # and cleanup_packages running the prune script with a floor.
  # shellcheck disable=SC2016 # literal backticks
  if [[ "${status_flat}" == *'Each publish also pushes a dated tag, `YYYYMMDD`, but old images are pruned'* ]]; then
    pass "${STATUS_DOC} still says each publish pushes a dated tag that is later pruned"
  else
    fail "${STATUS_DOC} still says each publish pushes a dated tag that is later pruned" \
      "the dated-tag sentence changed; re-check it against build.yml's metadata tags and cleanup_packages"
  fi
  # Every publish on one UTC day pushes the same YYYYMMDD tag, so today's tag
  # moves with each publish and only an earlier day's stands still.
  if [[ "${status_flat}" == *"today's can still move"* && "${status_flat}" != *'A dated tag never moves'* ]]; then
    pass "${STATUS_DOC} says today's dated tag can still move"
  else
    fail "${STATUS_DOC} says today's dated tag can still move" \
      "build.yml pushes the same YYYYMMDD tag on every publish of a day, so a dated tag does move"
  fi
  assert_present "build.yml still pushes the date-only tag the Project status section names" \
    "${BUILD_WORKFLOW}" "^[[:space:]]*type=raw,value=\{\{date 'YYYYMMDD'\}\}[[:space:]]*$"
  if grep -qE -- '(^|[[:space:]/])prune-package-versions\.sh[[:space:]]' <<<"${cicd_cleanup}" && [[ -n "${cicd_keep}" ]]; then
    pass "cleanup_packages still prunes old images, as the Project status section says"
  else
    fail "cleanup_packages still prunes old images, as the Project status section says" \
      "no active prune-package-versions.sh --min-versions-to-keep line in cleanup_packages"
  fi

  # Criterion 3 asks for release tags that are never pruned. Every tag rule the
  # metadata step applies outside pull requests is today either repointed
  # (DEFAULT_TAG) or dated and pruned, so the box must be open. A new rule fails
  # here so whoever adds it decides whether it is that release tag.
  status_release_box="$(status_box_state 'Images are published under release tags that are never pruned' "${status_section}")"
  status_tag_rules="$(awk '
    /^[[:space:]]*- name: Image Metadata[[:space:]]*$/ { on = 1; next }
    on && /^[[:space:]]*- name: / { exit }
    on && /^[[:space:]]*labels:/ { exit }
    on && /^[[:space:]]*type=/ { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); print }
  ' "${BUILD_WORKFLOW}")"
  status_unknown_rules=""
  status_known_rules=0
  while IFS= read -r status_rule; do
    [[ -n "${status_rule}" ]] || continue
    case "${status_rule}" in
      "type=raw,value=\${{ env.DEFAULT_TAG }}" | \
        "type=raw,value=\${{ env.DEFAULT_TAG }}.{{date 'YYYYMMDD'}}" | \
        "type=raw,value={{date 'YYYYMMDD'}}" | \
        "type=sha,enable=\${{ github.event_name == 'pull_request' }}" | \
        'type=ref,event=pr')
        status_known_rules=$((status_known_rules + 1))
        ;;
      *) status_unknown_rules+="${status_rule} | " ;;
    esac
  done <<<"${status_tag_rules}"
  if ((status_known_rules == 0)); then
    fail "${STATUS_DOC}'s never-pruned release tag criterion is open while every published tag is repointed or pruned" \
      "no tag rule read from build.yml's Image Metadata step; the extraction is empty"
  elif [[ -n "${status_unknown_rules}" ]]; then
    fail "${STATUS_DOC}'s never-pruned release tag criterion is open while every published tag is repointed or pruned" \
      "build.yml has a new tag rule (${status_unknown_rules% | }); decide whether it is a release tag and update the Project status section"
  else
    assert_equal "${STATUS_DOC}'s never-pruned release tag criterion is open while every published tag is repointed or pruned" \
      "${status_release_box}" "open"
  fi

  # The second way back: `bootc switch` to a dated tag. The image has to be one
  # the build publishes, and the tag the dated placeholder, not a moving tag.
  status_switch_refs="$(grep -Eo 'bootc switch ghcr\.io/[^ `]+' <<<"${status_section}" | sed 's/^bootc switch //' | sort -u)"
  status_switch_bad=""
  while IFS= read -r status_ref; do
    [[ -n "${status_ref}" ]] || continue
    status_image="${status_ref##*/}"
    status_flavor="${status_image%%:*}"
    status_flavor="${status_flavor#arch-bootc-}"
    grep -qw -- "${status_flavor}" <<<"${workflow_flavors}" ||
      status_switch_bad+="${status_ref} (flavor '${status_flavor}' is not in the build matrix) "
    [[ "${status_image##*:}" == "YYYYMMDD" ]] ||
      status_switch_bad+="${status_ref} (not the dated tag) "
  done <<<"${status_switch_refs}"
  if [[ -z "${status_switch_refs}" ]]; then
    fail "the dated-tag way back in ${STATUS_DOC}'s Project status section switches to a published image" \
      "no 'bootc switch ghcr.io/...' command in the section"
  elif [[ -n "${status_switch_bad}" ]]; then
    fail "the dated-tag way back in ${STATUS_DOC}'s Project status section switches to a published image" \
      "${status_switch_bad}"
  else
    pass "the dated-tag way back in ${STATUS_DOC}'s Project status section switches to a published image"
  fi

  # The section's own links: the gap list anchor, the manual VM procedure, and
  # the in-page anchor. Same slug rule as assert_doc_links_resolve above.
  status_links=0
  status_link_failures=""
  while IFS= read -r status_link; do
    [[ -n "${status_link}" ]] || continue
    status_links=$((status_links + 1))
    status_target="${status_link%%#*}"
    status_anchor=""
    [[ "${status_link}" == *#* ]] && status_anchor="${status_link#*#}"
    [[ -n "${status_target}" ]] || status_target="${STATUS_DOC}"
    if [[ ! -f "${status_target}" ]]; then
      status_link_failures+="${status_link} (no such file) "
      continue
    fi
    [[ -n "${status_anchor}" ]] || continue
    status_slugs="$(grep -E '^#{1,6} ' "${status_target}" | sed -E 's/^#{1,6} //' |
      tr '[:upper:]' '[:lower:]' | sed -E 's/[^a-z0-9 -]//g; s/ /-/g')"
    grep -qx -- "${status_anchor}" <<<"${status_slugs}" ||
      status_link_failures+="${status_link} (no such anchor) "
  done < <(grep -oE '\]\([^):]*\)' <<<"${status_section}" | sed 's/^](//; s/)$//' | sort -u)
  if ((status_links < 3)); then
    fail "every link in ${STATUS_DOC}'s Project status section resolves" \
      "found ${status_links} link(s); the gap list, CLAUDE.md and About-this-project hand-offs were 3"
  elif [[ -n "${status_link_failures}" ]]; then
    fail "every link in ${STATUS_DOC}'s Project status section resolves" "${status_link_failures}"
  else
    pass "every link in ${STATUS_DOC}'s Project status section resolves"
  fi
  # The manual check the last criterion names has to still be a VM procedure.
  assert_present "CLAUDE.md, which the Project status section names as the manual VM check, still runs virt-install" \
    "CLAUDE.md" 'virt-install'
fi

# ---------------------------------------------------------------------------
group "Agent boundaries page (docs/agent-boundaries.md: each limit an agent works inside, and what enforces it)"

# docs/agent-boundaries.md sorts the limits an agent works inside by what holds
# them: GitHub, the required check, the agent's tool, or instruction only. Every
# row is a claim about a file the page does not own -- the ruleset, the two
# copies of the required job, .claude/settings.json, renovate.json, the Cursor
# rule, and the signing step in build.yml. Any of those can move without anyone
# opening the page, and a limit that silently moved from "GitHub" to
# "instruction only" is the one a reader most needs to hear about.
#
# The sharpest claim is the last one: that merging to `main`, not push access,
# reaches SIGNING_SECRET, because the key is a secret of the main-only
# `production-signing` environment and only build_push on `main` names it.
# That is asserted from the tree (the trigger, the one step that reads the
# secret, the one `environment:` key and its condition), so the day the
# environment is dropped or named on a pull request run, this fails and the
# page is corrected rather than left reassuring a reader about a gap that
# reopened.
#
# What the tree cannot show -- the live ruleset, the environment's deployment
# branch rule, and whether the secret is a repository or an environment secret
# on GitHub -- is left to docs/branch-protection.md's commands.

AB_DOC="docs/agent-boundaries.md"
AB_RULESET=".github/rulesets/main.json"
AB_SETTINGS=".claude/settings.json"
AB_CURSOR_RULE=".cursor/rules/arch-bootc-safety.mdc"
AB_DOCS_TESTS=".github/workflows/docs-tests.yml"

if [[ ! -f "${AB_DOC}" ]]; then
  fail "the agent boundaries page exists" "${AB_DOC} is missing"
elif ! jq -e '.rules | type == "array"' "${AB_RULESET}" >/dev/null 2>&1; then
  fail "the agent boundaries page can be joined to the ruleset" \
    "${AB_RULESET} is missing, is not JSON, or has no .rules array"
elif ! jq -e '.permissions | type == "object"' "${AB_SETTINGS}" >/dev/null 2>&1; then
  fail "the agent boundaries page can be joined to the permission table" \
    "${AB_SETTINGS} is missing, is not JSON, or has no .permissions object"
else
  pass "the agent boundaries page exists"

  # The page with line breaks collapsed, so a sentence that wraps still matches.
  ab_flat="$(tr '\n' ' ' <"${AB_DOC}" | tr -s ' ')"

  ab_says() { # description fixed-text
    if grep -Fq -- "$2" <<<"${ab_flat}"; then
      pass "$1"
    else
      fail "$1" "${AB_DOC} no longer says: $2"
    fi
  }

  # --- The sections -------------------------------------------------------------

  for ab_heading in \
    "How the boundaries are enforced" \
    "Enforced by GitHub" \
    "Enforced by the required check" \
    "Enforced by the agent's tool" \
    "Instruction only" \
    "What none of this stops" \
    "Changing a boundary"; do
    if grep -qxF "## ${ab_heading}" "${AB_DOC}"; then
      pass "the agent boundaries page has the '${ab_heading}' section"
    else
      fail "the agent boundaries page has the '${ab_heading}' section" "no '## ${ab_heading}' heading in ${AB_DOC}"
    fi
  done

  # --- Enforced by GitHub ---------------------------------------------------------

  # "is the ruleset on `main`" holds only while it is enforced and scoped to the
  # default branch; rules and bypass list alone would still pass a ruleset set
  # to "disabled" or "evaluate", or moved to another branch.
  assert_equal "the ruleset the page cites is enforced, not evaluated or disabled" \
    "$(jq -r '.enforcement' "${AB_RULESET}")" "active"
  assert_equal "the ruleset the page cites applies to main and nothing else" \
    "$(jq -r '[.target, (.conditions.ref_name.include // [] | join(",")), (.conditions.ref_name.exclude // [] | length)] | join(" ")' "${AB_RULESET}")" \
    "branch ~DEFAULT_BRANCH 0"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ab_says "the page says the ruleset is the one on main" 'is the ruleset on `main`'
  assert_equal "nothing may bypass the ruleset, as the page says" \
    "$(jq -r '.bypass_actors // [] | length' "${AB_RULESET}")" "0"
  ab_says "the page says the ruleset has no bypass actor" "It has no bypass actor"
  # The three limits the page lists, one rule each.
  for ab_rule in pull_request deletion non_fast_forward required_status_checks; do
    if jq -e --arg t "${ab_rule}" 'any(.rules[]; .type == $t)' "${AB_RULESET}" >/dev/null; then
      pass "the ruleset has the ${ab_rule} rule the page describes"
    else
      fail "the ruleset has the ${ab_rule} rule the page describes" "no rule of type ${ab_rule} in ${AB_RULESET}"
    fi
  done
  assert_equal "a pull request needs no approval, as the page says" \
    "$(jq -r '.rules[] | select(.type == "pull_request") | .parameters.required_approving_review_count' "${AB_RULESET}")" "0"
  ab_says "the page says the ruleset needs no approval" "It needs no approval"
  ab_contexts="$(jq -r '.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[]?.context' "${AB_RULESET}")"
  assert_equal "the ruleset requires one check, the one the page names" "${ab_contexts}" "Shell tests and coverage"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ab_says "the page names the required check" '`Shell tests and coverage`'

  # --- Enforced by the required check ---------------------------------------------

  # Both copies of the required job carry the name and run the invariants, which
  # is what makes "the second one is where most boundaries become mechanical"
  # true for a documentation-only pull request as well as for any other.
  for ab_workflow in "${BUILD_WORKFLOW}" "${AB_DOCS_TESTS}"; do
    assert_present "${ab_workflow} names a job 'Shell tests and coverage', as the page says" \
      "${ab_workflow}" '^[[:space:]]+name: Shell tests and coverage$'
    assert_present "${ab_workflow}'s required job runs tests/check-invariants.sh" \
      "${ab_workflow}" 'run: \./tests/check-invariants\.sh'
  done
  ab_says "the page names the documentation-only copy of the required job" "](../${AB_DOCS_TESTS})"

  # --- Enforced by the agent's tool -----------------------------------------------

  assert_equal "the permission table's hooks block registers the gate the page names" \
    "$(jq -r '[.hooks.PreToolUse[]?.hooks[]?.command] | map(select(test("/\\.claude/hooks/gate-git-diff\\.sh"))) | length' "${AB_SETTINGS}")" "1"
  for ab_deny in 'Read(./cosign.key)' 'Bash(git reset --hard*)' 'Bash(git push --force*)' 'Bash(podman system prune*)'; do
    if jq -e --arg r "${ab_deny}" '.permissions.deny | index($r)' "${AB_SETTINGS}" >/dev/null; then
      pass "the permission table denies ${ab_deny}, as the page says"
    else
      fail "the permission table denies ${ab_deny}, as the page says" "no '${ab_deny}' in .permissions.deny"
    fi
  done
  for ab_ask in 'Bash(sudo *)' 'Bash(git push*)' 'Bash(gh pr create*)' 'Bash(gh pr merge*)'; do
    if jq -e --arg r "${ab_ask}" '.permissions.ask | index($r)' "${AB_SETTINGS}" >/dev/null; then
      pass "the permission table prompts for ${ab_ask}, as the page says"
    else
      fail "the permission table prompts for ${ab_ask}, as the page says" "no '${ab_ask}' in .permissions.ask"
    fi
  done
  # The page names this knob as unset, and so a limit of the table. Setting it
  # closes that limit, and the page has to stop listing it.
  assert_equal "permissions.disableBypassPermissionsMode is unset, as the page says" \
    "$(jq -r '.permissions.disableBypassPermissionsMode // "unset"' "${AB_SETTINGS}")" "unset"
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ab_says "the page says the bypass knob is not set" '`permissions.disableBypassPermissionsMode` is not set'
  assert_equal "no .claude/settings.local.json is tracked, as the page says" \
    "$(git ls-files -- .claude/settings.local.json)" ""
  assert_equal "renovate.json does not automerge a major bootc-dev/bootc bump, as the page says" \
    "$(jq -r '[.packageRules[] | select(.matchPackageNames == ["bootc-dev/bootc"]) | select(.matchUpdateTypes == ["major"]) | .automerge] | first' renovate.json)" "false"

  # --- Instruction only -------------------------------------------------------------

  assert_present "the Cursor rule applies to every session, as the page says" "${AB_CURSOR_RULE}" '^alwaysApply: true$'
  assert_present "AGENTS.md still lists the consent gates the page summarizes" AGENTS.md \
    '^Treat these as separate consent gates:$'

  # --- What none of this stops ------------------------------------------------------

  # Four facts carry the claim that only merging to `main` reaches SIGNING_SECRET:
  # build.yml runs on pull_request, the secret is read by one step only, that
  # step runs only on the default branch, and the one GitHub environment any
  # workflow names is `production-signing`, named by build_push only off a pull
  # request on the default branch.
  assert_present "build.yml runs on pull_request, as the page says" "${BUILD_WORKFLOW}" '^  pull_request:$'
  ab_secret_reads="$(cat "${workflows[@]}" | grep -Ev '^[[:space:]]*#' | grep -c 'secrets\.SIGNING_SECRET')"
  assert_equal "SIGNING_SECRET is read in exactly one place, as the page says" "${ab_secret_reads}" "1"
  ab_sign_step="$(awk '/^      - name: Sign container image$/{ inside = 1; print; next } inside && /^      - /{ exit } inside' "${BUILD_WORKFLOW}")"
  if grep -Fq 'secrets.SIGNING_SECRET' <<<"${ab_sign_step}"; then
    pass "the one read of SIGNING_SECRET is in the 'Sign container image' step"
  else
    fail "the one read of SIGNING_SECRET is in the 'Sign container image' step" \
      "no secrets.SIGNING_SECRET inside that step of ${BUILD_WORKFLOW}"
  fi
  if grep -Fq "if: github.event_name != 'pull_request' && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)" <<<"${ab_sign_step}"; then
    pass "the signing step runs only on the default branch and never on a pull request, as the page says"
  else
    fail "the signing step runs only on the default branch and never on a pull request, as the page says" \
      "the 'Sign container image' step's if: changed"
  fi
  ab_environments="$(cat "${workflows[@]}" | grep -E '^[[:space:]]+environment:')"
  assert_equal "the one environment any workflow names is production-signing, off a pull request on the default branch" \
    "${ab_environments}" \
    "    environment: \${{ (github.event_name != 'pull_request' && github.ref == format('refs/heads/{0}', github.event.repository.default_branch)) && 'production-signing' || '' }}"
  ab_build_push="$(awk '/^  build_push:$/{ inside = 1; print; next } inside && /^  [a-z_]+:$/{ exit } inside' "${BUILD_WORKFLOW}")"
  if grep -Eq '^    environment:' <<<"${ab_build_push}"; then
    pass "the environment is named by build_push, the job with the signing step"
  else
    fail "the environment is named by build_push, the job with the signing step" \
      "no environment: key in build_push of ${BUILD_WORKFLOW}"
  fi
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ab_says "the page says the key is a secret of the main-only environment" \
    'a secret of the `production-signing` environment, whose deployment branch rule admits only `main`'
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  ab_says "the page names the step that reads the key" '`Sign container image`'

  # --- Changing a boundary ----------------------------------------------------------

  # Every boundary file the page calls T3 has to be T3 in docs/risk-tiers.md, or
  # the page hands a reader a tier the classification page does not give.
  ab_t3="$(awk '/^## T3 — /{ inside = 1; next } inside && /^## /{ exit } inside' docs/risk-tiers.md)"
  for ab_path in '.github/rulesets/**' .claude/settings.json '.claude/hooks/**' '.claude/skills/**' \
    "${AB_CURSOR_RULE}" .github/policies/workflow-permissions.json; do
    if grep -Fq "\`${ab_path}\`" <<<"${ab_t3}"; then
      pass "docs/risk-tiers.md tiers ${ab_path} as T3, as the page says"
    else
      fail "docs/risk-tiers.md tiers ${ab_path} as T3, as the page says" "no \`${ab_path}\` in its T3 section"
    fi
  done
  ab_says "the page says a change to a boundary is T3" "are all T3"

  # --- Every path and link the page names -------------------------------------------

  # Every backticked repository path, except the one the page names precisely
  # because it is not tracked.
  ab_missing=""
  # shellcheck disable=SC2016 # the backticks are the page's own markup
  while IFS= read -r ab_path; do
    [[ "${ab_path}" == .claude/settings.local.json ]] && continue
    [[ -e "${ab_path}" ]] || ab_missing+="${ab_path} "
  done < <(grep -oE '`[A-Za-z0-9_.][A-Za-z0-9_./-]*/[A-Za-z0-9_./-]*\.(md|mdc|yml|json|sh)`' "${AB_DOC}" | tr -d '`' | LC_ALL=C sort -u)
  assert_equal "every repository path the page names exists" "${ab_missing}" ""
  assert_doc_links_resolve "${AB_DOC}" \
    "no relative links found; the hand-offs to branch-protection.md, risk-tiers.md and SECURITY-AI.md are gone"
  assert_present "README.md's documentation table links to the page" README.md '\]\(docs/agent-boundaries\.md\)'
fi

# ---------------------------------------------------------------------------
group "Registry reads skip the tag list (every skopeo inspect CI runs passes --no-tags or --raw)"

# Without --no-tags (or --raw, which prints only the manifest), `skopeo
# inspect` reads the image's manifest and then makes a second request for the
# repository's whole tag list, which it reports as RepoTags. Nothing here reads
# RepoTags, and that request can fail on its own while the manifest read
# succeeds. Scope is what CI runs: .github/workflows/, .github/actions/ and
# scripts/. Snippets people run by hand in docs and issue templates are left
# out, as are the tests, whose skopeo is a stub.
#
# Commands are read as logical lines, with each backslash-newline joined first,
# because sites wrap their flags across lines. Each call is read up to the end
# of its own command (the next |, ;, & or `)`), so a `jq --raw-output` after a
# pipe does not count as --raw. Comment lines are skipped.
SKOPEO_INSPECT_RE='(^|[^[:alnum:]_-])skopeo[[:space:]]+inspect([[:space:]]|$)'
SKOPEO_NO_TAGS_RE='(^|[[:space:]])--(no-tags|raw)([[:space:]=]|$)'

# skopeo_inspect_sites <file>... -- print "<file>:<line>:<ok|missing>" for each
# `skopeo inspect` outside a comment line, at the line its command starts on.
skopeo_inspect_sites() {
  local file entry text rest command
  for file in "$@"; do
    while IFS= read -r entry; do
      # "<line>:<text>"; the line number carries no colon.
      text="${entry#*:}"
      [[ "${text}" =~ ^[[:space:]]*# ]] && continue
      rest="${text}"
      while [[ "${rest}" =~ ${SKOPEO_INSPECT_RE} ]]; do
        rest="${rest#*"${BASH_REMATCH[0]}"}"
        command="${rest%%[|;&)]*}"
        if [[ " ${command}" =~ ${SKOPEO_NO_TAGS_RE} ]]; then
          printf '%s:%s:ok\n' "${file}" "${entry%%:*}"
        else
          printf '%s:%s:missing\n' "${file}" "${entry%%:*}"
        fi
      done
    done < <(awk '
      buf == "" { start = FNR }
      /\\$/ { buf = buf substr($0, 1, length($0) - 1) " "; next }
      { print start ":" buf $0; buf = "" }
      END { if (buf != "") print start ":" buf }
    ' "${file}")
  done
}

skopeo_work="$(mktemp -d)"
cat >"${skopeo_work}/fixture.yml" <<'FIXTURE'
        run: |
          # skopeo inspect in a comment is not a call
          actual="$(skopeo inspect --format '{{.Digest}}' \
                     --authfile "${AUTH_FILE}" \
                     "docker://${IMAGE_FULL}:${tag}")"
          raw="$(skopeo inspect --authfile "${AUTH_FILE}" \
                  --no-tags "docker://${IMAGE_FULL}:latest")"
          skopeo inspect --raw "oci:${DIR}:chunked" | jq '.layers | length'
          skopeo inspect "docker://${IMAGE_FULL}" | jq --raw-output .Digest
          skopeo inspect --no-tags "docker://a" && skopeo inspect "docker://b"
          echo "two skopeo inspects against a registry"
FIXTURE
assert_equal "the skopeo inspect reader finds each call, at the line it starts on, with the right verdict" \
  "$(skopeo_inspect_sites "${skopeo_work}/fixture.yml" | cut -d: -f2,3 | tr '\n' ' ')" \
  "3:missing 6:ok 8:ok 9:missing 10:ok 10:missing "
rm -rf "${skopeo_work}"

mapfile -t skopeo_scanned < <(git ls-files -- .github/workflows .github/actions scripts)
skopeo_sites="$(skopeo_inspect_sites "${skopeo_scanned[@]}")"

# A scan that finds nothing passes everything, so the files with a call today
# must still be seen. Drop a file from this list when its call goes away.
for skopeo_expected in .github/workflows/build.yml scripts/boot-test.sh; do
  if grep -q "^${skopeo_expected}:" <<<"${skopeo_sites}"; then
    pass "the scan still sees the skopeo inspect in ${skopeo_expected}"
  else
    fail "the scan still sees the skopeo inspect in ${skopeo_expected}" \
      "no skopeo inspect found there; update this list if the call was removed"
  fi
done

assert_equal "every skopeo inspect CI runs passes --no-tags or --raw (nothing here reads RepoTags)" \
  "$(grep ':missing$' <<<"${skopeo_sites}" | tr '\n' ' ')" ""

# ---------------------------------------------------------------------------
group "Known blocked updates (docs/renovate.md: each hold names the version the Containerfile is still pinned to)"

# docs/renovate.md says a red Renovate pull request is how an update is held,
# and that the reason goes under "Known blocked updates" as a subsection headed
# `<package>, held at <version> since <date>`. Nothing read those subsections,
# and the bootc one stayed written up as live (held at v1.16.10, "Both stay
# open") for a month after the Containerfile started building libselinux, the
# blocking pull request merged, and the pin moved on to v1.17.x. A reader then
# goes looking for a red pull request that is not there.
#
# The check: every `###` under that section must have the heading shape above,
# and its version must still be the value of an active `ARG ..._VERSION=` line
# in the Containerfile. When the pin moves past it, the hold has cleared and
# the subsection has to go in the same change. Fenced blocks are skipped.

# renovate_hold_verdicts <doc> <containerfile> -- print "<heading>:<verdict>"
# for each `###` heading under `## Known blocked updates`: live (the version is
# still pinned), stale (it is not) or malformed (not the documented shape).
renovate_hold_verdicts() {
  local doc="$1" containerfile="$2" heading version
  local pinned
  pinned="$(awk '/^ARG [A-Z0-9_]+_VERSION=/ { sub(/^ARG [A-Z0-9_]+_VERSION=/, ""); print }' "${containerfile}")"
  while IFS= read -r heading; do
    if [[ "${heading}" =~ ^[^,]+,\ held\ at\ ([^ ]+)\ since\ [0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
      version="${BASH_REMATCH[1]}"
      if grep -qxF -- "${version}" <<<"${pinned}"; then
        printf '%s:live\n' "${heading}"
      else
        printf '%s:stale\n' "${heading}"
      fi
    else
      printf '%s:malformed\n' "${heading}"
    fi
  done < <(awk '
    /^```/ { fenced = !fenced; next }
    fenced { next }
    /^## / { in_section = ($0 == "## Known blocked updates"); next }
    in_section && /^### / { print substr($0, 5) }
  ' "${doc}")
}

# renovate_hold_problems <doc> <containerfile> -- the verdicts that are not live.
renovate_hold_problems() {
  renovate_hold_verdicts "$1" "$2" | grep -v ':live$'
}

hold_work="$(mktemp -d)"
cat >"${hold_work}/doc.md" <<'FIXTURE'
## Known blocked updates

```markdown
### quoted, held at v9 since 2026-01-01
```

### bootc, held at v1.16.10 since 2026-09-03
### foo, held at 2.0 since 2026-10-01
### foo2, held at 2 since 2026-10-01
### digest, held at v3 since 2026-10-01
### qux, held at v1.16.10 since last week
### bar is held
## The Dependency Dashboard
### baz, held at v0.1 since 2026-01-01
FIXTURE
cat >"${hold_work}/Containerfile" <<'FIXTURE'
ARG BOOTC_VERSION=v1.17.3
# ARG OLD_VERSION=v1.16.10
ARG FOO_VERSION=2.0
ARG DIGEST=v3
FIXTURE
assert_equal "the hold reader finds each hold under the section, outside fences, with the right verdict" \
  "$(renovate_hold_verdicts "${hold_work}/doc.md" "${hold_work}/Containerfile" | tr '\n' '|')" \
  "bootc, held at v1.16.10 since 2026-09-03:stale|foo, held at 2.0 since 2026-10-01:live|foo2, held at 2 since 2026-10-01:stale|digest, held at v3 since 2026-10-01:stale|qux, held at v1.16.10 since last week:malformed|bar is held:malformed|"
assert_equal "the hold check reports every hold that is not live, and only those" \
  "$(renovate_hold_problems "${hold_work}/doc.md" "${hold_work}/Containerfile" | cut -d, -f1 | tr '\n' ' ')" \
  "bootc foo2 digest qux bar is held:malformed "
rm -rf "${hold_work}"

# The reader finds nothing when the section is renamed, and nothing passes
# everything, so the heading it looks under must still be there.
# (Not assert_present: it drops lines starting with `#`, which is every heading.)
if grep -qx '## Known blocked updates' docs/renovate.md; then
  pass "docs/renovate.md still has the section holds are written under"
else
  fail "docs/renovate.md still has the section holds are written under" \
    "no '## Known blocked updates' heading; the hold check below would read nothing"
fi

assert_equal "every hold in docs/renovate.md names a version the Containerfile still pins (delete a hold's subsection when it clears)" \
  "$(renovate_hold_problems docs/renovate.md "${CONTAINERFILE}" | tr '\n' '|')" ""

# ---------------------------------------------------------------------------
group "Mutation check (docs/ci-cd.md: what the mutation job runs, when, for how long, and on which scripts)"

# docs/ci-cd.md "### Mutation check on changed lines" is the page a contributor
# reads when the mutation job fails on their pull request, and it states facts
# about build.yml's `mutation` job and tests/mutation-check.sh that nothing
# read: that it runs on pull requests, that build_push does not wait for it,
# the 40-minute budget, the command to run it locally, which file is left out,
# and where the ledger and the per-script test table live. The script's own
# behaviour is tested in tests/test-mutation-check.sh; these checks join the
# page to the job and to the script's configuration.

MUTATION_SCRIPT="tests/mutation-check.sh"
mutation_section="$(awk '
  /^```/ { fenced = !fenced }
  !fenced && /^##/ { in_section = ($0 == "### Mutation check on changed lines"); next }
  in_section { print }
' docs/ci-cd.md)"
mutation_job="$(cicd_job "${BUILD_WORKFLOW}" mutation)"

if [[ -z "${mutation_section}" || -z "${mutation_job}" ]]; then
  fail "docs/ci-cd.md has the mutation check section and ${BUILD_WORKFLOW} has the mutation job" \
    "section: ${#mutation_section} bytes, job: ${#mutation_job} bytes; the checks below would read nothing"
else
  pass "docs/ci-cd.md has the mutation check section and ${BUILD_WORKFLOW} has the mutation job"

  # "On a pull request, the `mutation` job ... asks that for the lines the
  # pull request changes."
  assert_equal "the mutation job runs on pull requests only, as the page says" \
    "$(sed -nE 's/^    if:[[:space:]]*//p' <<<"${mutation_job}")" "github.event_name == 'pull_request'"

  # "The run stops after `MUTATION_BUDGET` seconds (40 minutes in CI)".
  mutation_doc_minutes="$(grep -oE '\(([0-9]+) minutes in CI\)' <<<"${mutation_section}" | grep -oE '[0-9]+')"
  mutation_budget="$(sed -nE 's/^[[:space:]]+MUTATION_BUDGET:[[:space:]]*"?([0-9]+)"?[[:space:]]*$/\1/p' <<<"${mutation_job}")"
  if [[ -z "${mutation_doc_minutes}" || -z "${mutation_budget}" ]]; then
    fail "the page's CI budget for the mutation run is the job's MUTATION_BUDGET" \
      "page minutes: '${mutation_doc_minutes}', job MUTATION_BUDGET: '${mutation_budget}'"
  else
    assert_equal "the page's CI budget for the mutation run (${mutation_doc_minutes} minutes) is the job's MUTATION_BUDGET" \
      "$((mutation_doc_minutes * 60))" "${mutation_budget}"
  fi
  assert_present "${MUTATION_SCRIPT} reads the budget from MUTATION_BUDGET, the name the page and the job use" \
    "${MUTATION_SCRIPT}" '^BUDGET="\$\{MUTATION_BUDGET:-[0-9]+\}"$'

  # The job's own timeout is a backstop for a hang past the budget, so it has
  # to be longer than the budget, or the job is killed before the script can
  # name the edits it did not reach.
  mutation_timeout="$(sed -nE 's/^    timeout-minutes:[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' <<<"${mutation_job}")"
  assert_equal "the mutation job's timeout-minutes is longer than its MUTATION_BUDGET" \
    "$([[ -n "${mutation_timeout}" && -n "${mutation_budget}" ]] && ((mutation_timeout * 60 > mutation_budget)) && echo longer)" "longer"

  # "The job is advisory: `build_push` does not wait for it". (That it is not
  # a required check is joined in the branch protection group.)
  mutation_build_needs="$(cicd_job "${BUILD_WORKFLOW}" build_push | sed -nE 's/^    needs:[[:space:]]*//p')"
  if [[ -z "${mutation_build_needs}" ]]; then
    fail "build_push does not wait for the mutation job" "no needs: line read from build_push"
  elif grep -qwF mutation <<<"${mutation_build_needs}"; then
    fail "build_push does not wait for the mutation job" "build_push needs: ${mutation_build_needs}"
  else
    pass "build_push does not wait for the mutation job (needs: ${mutation_build_needs})"
  fi

  # "Run it locally with `./tests/mutation-check.sh origin/main`": the same
  # script the job runs, tracked as executable so the command works as written.
  # shellcheck disable=SC2016 # backticks are Markdown, not command substitution
  mutation_doc_cmd="$(grep -oE '`\./tests/[a-z-]+\.sh [^`]*`' <<<"${mutation_section}" | head -1 | tr -d '`')"
  mutation_job_cmd="$(sed -nE 's/^        run:[[:space:]]*(\.\/tests\/[a-z-]+\.sh).*/\1/p' <<<"${mutation_job}")"
  assert_equal "the page's local command runs the script the mutation job runs" \
    "${mutation_doc_cmd%% *}" "${mutation_job_cmd}"
  assert_equal "${MUTATION_SCRIPT} is tracked as executable, so the page's local command runs as written" \
    "$(git ls-files -s -- "${MUTATION_SCRIPT}" | cut -d' ' -f1)" "100755"

  # A "`<file>` is left out." line on the page, one per EXCLUDED_TARGETS entry.
  mutation_excluded="$(sed -nE 's/^EXCLUDED_TARGETS=\((.*)\)$/\1/p' "${MUTATION_SCRIPT}" | grep -oE '"[^"]+"' | tr -d '"' | LC_ALL=C sort)"
  # shellcheck disable=SC2016 # backticks are Markdown, not command substitution
  mutation_doc_excluded="$(grep -E '^- `[^`]+` is left out\.' <<<"${mutation_section}" | sed -nE 's/^- `([^`]+)`.*/\1/p' | LC_ALL=C sort)"
  # An empty list is read as such, so the page then has to name no file left out.
  if ! grep -qE '^EXCLUDED_TARGETS=\(' "${MUTATION_SCRIPT}"; then
    fail "the files the page says are left out are ${MUTATION_SCRIPT}'s EXCLUDED_TARGETS" "no EXCLUDED_TARGETS line read"
  else
    assert_equal "the files the page says are left out are ${MUTATION_SCRIPT}'s EXCLUDED_TARGETS" \
      "${mutation_doc_excluded}" "${mutation_excluded}"
  fi

  # "A changed script with no row stops the run, so add a row with a new
  # script's floor": every file the floors gate or UNTRACED_TARGETS lists, less
  # the ones left out, has a TESTS_FOR row, and no row names anything else. Without this a script added
  # to .coverage-thresholds.json without a row is only noticed by the first
  # pull request that changes it, and then as a stopped run.
  mutation_rows="$(awk '
    /^declare -A TESTS_FOR=\(/ { in_table = 1; next }
    in_table && /^\)/ { exit }
    in_table { print }
  ' "${MUTATION_SCRIPT}")"
  mutation_row_scripts="$(sed -nE 's/^[[:space:]]*\["([^"]+)"\]=.*/\1/p' <<<"${mutation_rows}" | LC_ALL=C sort)"
  # Files in UNTRACED_TARGETS are targets too, though the floors cannot gate them.
  mutation_untraced="$(sed -nE 's/^UNTRACED_TARGETS=\((.*)\)$/\1/p' "${MUTATION_SCRIPT}" | grep -oE '"[^"]+"' | tr -d '"' | LC_ALL=C sort)"
  mutation_gated="$({ jq -r 'keys[]' .coverage-thresholds.json; printf '%s\n' "${mutation_untraced}"; } | grep -v '^$' | grep -vxF -f <(printf '%s\n' "${mutation_excluded}") | LC_ALL=C sort)"
  if [[ -z "${mutation_row_scripts}" || -z "${mutation_gated}" ]]; then
    fail "TESTS_FOR has a row for every gated script except those left out, and no other row" \
      "rows: '${mutation_row_scripts}', gated: '${mutation_gated}'"
  else
    assert_equal "TESTS_FOR has a row for every gated script except those left out, and no other row" \
      "${mutation_row_scripts}" "${mutation_gated}"
  fi
  # "`system_files/etc/profile.d/homebrew.sh` is edited too": the files the page
  # says are checked without a floor are UNTRACED_TARGETS.
  # shellcheck disable=SC2016 # backticks are Markdown, not command substitution
  mutation_doc_untraced="$(grep -E '^- `[^`]+` is edited too' <<<"${mutation_section}" | sed -nE 's/^- `([^`]+)`.*/\1/p' | LC_ALL=C sort)"
  if [[ -z "${mutation_untraced}" ]]; then
    fail "the files the page says are edited without a floor are ${MUTATION_SCRIPT}'s UNTRACED_TARGETS" "no UNTRACED_TARGETS entry read"
  else
    assert_equal "the files the page says are edited without a floor are ${MUTATION_SCRIPT}'s UNTRACED_TARGETS" \
      "${mutation_doc_untraced}" "${mutation_untraced}"
  fi
  mutation_missing_tests=""
  while read -r -a mutation_tests; do
    for mutation_test in "${mutation_tests[@]}"; do
      git ls-files --error-unmatch -- "${mutation_test}" >/dev/null 2>&1 || mutation_missing_tests+="${mutation_test} "
    done
  done < <(sed -nE 's/^[[:space:]]*\["[^"]+"\]="([^"]*)"$/\1/p' <<<"${mutation_rows}")
  assert_equal "every test file a TESTS_FOR row names is tracked" "${mutation_missing_tests}" ""

  # "unless that exact edit is listed in `tests/mutation-survivors.txt`".
  assert_present "${MUTATION_SCRIPT} reads its ledger from tests/mutation-survivors.txt, the file the page names" \
    "${MUTATION_SCRIPT}" '^LEDGER="\$\{REPO_ROOT\}/tests/mutation-survivors\.txt"$'
  # shellcheck disable=SC2016 # backticks are Markdown, not command substitution
  assert_equal "the page names the ledger file the script reads" \
    "$(grep -oE '`tests/mutation-survivors\.txt`' <<<"${mutation_section}" | head -1)" '`tests/mutation-survivors.txt`'

  # "(a comparison flipped, `&&` swapped for `||`, an exit status changed, the
  # line replaced by `:`)": one operator of each kind the page names.
  assert_present "the script flips a comparison, as the page says" "${MUTATION_SCRIPT}" "^  \\\$' == \\\\t != '$"
  assert_present "the script swaps && for ||, as the page says" "${MUTATION_SCRIPT}" "^  \\\$' && \\\\t \\|\\| '$"
  assert_present "the script changes an exit status, as the page says" "${MUTATION_SCRIPT}" "^  \\\$'exit 0\\\\texit 1'$"
  assert_present "the script replaces a line by \`:\`, as the page says" "${MUTATION_SCRIPT}" \
    "edits\\+=\\(\\\$'delete\\\\t'\"\\\$\\{text%%\\[!\\[:space:\\]\\]\\*\\}:\"\\)"
fi

# ---------------------------------------------------------------------------
group "Repository shape (CONTRIBUTING.md: the table of top-level paths, and the build targets over one shared stage)"

# CONTRIBUTING.md's "The shape of the repository" is where a new contributor
# learns where things live: a table of paths and what each holds, then a
# sentence saying the build targets share one stage, so evidence from one
# flavor is not evidence for another. Nothing read it. A path renamed, a flavor
# added to the build, or the quickstart recipe renamed would leave the table
# sending a contributor to something that is not there, and "reaches all
# three" would still say three.
#
# The checks: every path in the table is committed (a trailing `/` is a
# directory with committed files in it, a `*` a glob that matches at least one
# committed file at that depth); the targets the Containerfile row names are
# the flavors build_push builds, each a `FROM <stage> AS <target>` over the
# same stage, which is not itself a target; the count the page writes is the
# number of targets; the per-flavor package lists are exactly
# packages-<target>.txt; and the rows that say what the tree does with a path
# (copied to `/`, driven by `just quickstart`, plain bash) still hold.

# contrib_shape_rows <doc> -- print "<path><TAB><what lives there>" for each row
# of the table under `## The shape of the repository`. Fenced blocks are skipped.
contrib_shape_rows() {
  awk '
    /^```/ { fenced = !fenced; next }
    fenced { next }
    /^## / { in_section = ($0 == "## The shape of the repository"); next }
    in_section && /^\| `[^`]+` \| / {
      line = substr($0, 4)
      path = line; sub(/`.*/, "", path)
      what = substr(line, length(path) + 5); sub(/ *\|$/, "", what)
      printf "%s\t%s\n", path, what
    }
  ' "$1"
}

# contrib_shape_missing <doc> <tracked> -- print each path in the table that
# matches nothing in <tracked>, a list of committed files one per line.
contrib_shape_missing() {
  local doc="$1" tracked="$2" path file hit
  while IFS=$'\t' read -r path _; do
    hit=""
    while IFS= read -r file; do
      if [[ "${path}" == */ ]]; then
        [[ "${file}" == "${path}"* ]] && hit=1
      elif [[ "${path}" == *'*'* ]]; then
        # shellcheck disable=SC2053 # the table's glob is meant to match
        [[ "${file}" == ${path} && "${file//[^\/]/}" == "${path//[^\/]/}" ]] && hit=1
      else
        [[ "${file}" == "${path}" ]] && hit=1
      fi
      [[ -n "${hit}" ]] && break
    done <"${tracked}"
    [[ -n "${hit}" ]] || printf '%s\n' "${path}"
  done < <(contrib_shape_rows "${doc}")
}

# contrib_shape_targets <doc> -- the backticked names after "targets:" in the
# Containerfile row, sorted, space-separated.
contrib_shape_targets() {
  # shellcheck disable=SC2016 # literal backticks
  contrib_shape_rows "$1" | awk -F'\t' '$1 == "Containerfile" { print $2 }' |
    sed -n 's/.*targets: //p' | grep -oE '`[^`]+`' | tr -d '`' | sort | tr '\n' ' ' | sed 's/ $//'
}

# contrib_stage_from <containerfile> <stage> -- what `FROM ... AS <stage>` builds on.
contrib_stage_from() {
  awk -v stage="$2" '$1 == "FROM" && toupper($3) == "AS" && $4 == stage { print $2 }' "$1"
}

shape_work="$(mktemp -d)"
cat >"${shape_work}/doc.md" <<'FIXTURE'
## The shape of the repository

| Path | What lives there |
| --- | --- |
| `Containerfile` | The image, as two targets: `one`, `two` |
| `lists-*.txt` | Lists |
| `deep-*.txt` | Not at this depth |
| `dir/` | A directory |
| `empty/` | Nothing committed |
| `gone.sh` | Renamed away |

```markdown
| `fenced.sh` | Quoted, not a row |
```

## Next section
| `later.sh` | Not this table |
FIXTURE
printf '%s\n' Containerfile lists-a.txt sub/deep-a.txt dir/x.sh empty >"${shape_work}/tracked"
cat >"${shape_work}/Containerfile" <<'FIXTURE'
FROM scratch AS shared
FROM shared AS one
FROM shared as two
FIXTURE
assert_equal "the shape reader finds each row of the table, outside fences, and only that table" \
  "$(contrib_shape_rows "${shape_work}/doc.md" | cut -f1 | tr '\n' ' ')" "Containerfile lists-*.txt deep-*.txt dir/ empty/ gone.sh "
# shellcheck disable=SC2016 # literal backticks
assert_equal "the shape reader keeps a row's description whole" \
  "$(contrib_shape_rows "${shape_work}/doc.md" | head -n 1 | cut -f2)" 'The image, as two targets: `one`, `two`'
assert_equal "the shape check reports each path, glob or directory that matches nothing committed, and only those" \
  "$(contrib_shape_missing "${shape_work}/doc.md" "${shape_work}/tracked" | tr '\n' ' ')" "deep-*.txt empty/ gone.sh "
assert_equal "the shape reader reads the targets the Containerfile row names" \
  "$(contrib_shape_targets "${shape_work}/doc.md")" "one two"
assert_equal "the stage reader finds what each target builds on, whatever the case of AS" \
  "$(contrib_stage_from "${shape_work}/Containerfile" one) $(contrib_stage_from "${shape_work}/Containerfile" two)" "shared shared"
rm -rf "${shape_work}"

SHAPE_DOC="CONTRIBUTING.md"
# The reader finds nothing when the section is renamed, and nothing passes
# everything, so the heading and a full table must still be there.
# (Not assert_present: it drops lines starting with `#`, which is every heading.)
if grep -qx '## The shape of the repository' "${SHAPE_DOC}"; then
  pass "${SHAPE_DOC} still has the section the table is under"
else
  fail "${SHAPE_DOC} still has the section the table is under" \
    "no '## The shape of the repository' heading; the checks below would read nothing"
fi
shape_rows="$(contrib_shape_rows "${SHAPE_DOC}")"
if (($(grep -c . <<<"${shape_rows}") >= 7)); then
  pass "the table in ${SHAPE_DOC} can be read (at least the seven rows it had when this check was written)"
else
  fail "the table in ${SHAPE_DOC} can be read (at least the seven rows it had when this check was written)" \
    "read: ${shape_rows//$'\n'/ | }"
fi

shape_tracked="$(mktemp)"
git ls-files >"${shape_tracked}"
assert_equal "every path in ${SHAPE_DOC}'s table is committed" \
  "$(contrib_shape_missing "${SHAPE_DOC}" "${shape_tracked}" | tr '\n' ' ' | sed 's/ $//')" ""

# The targets, three ways: the page, the build matrix, the Containerfile.
shape_targets="$(contrib_shape_targets "${SHAPE_DOC}")"
shape_flavors="$(cicd_job "${BUILD_WORKFLOW}" build_push | grep -Ev '^[[:space:]]*#' |
  sed -n 's/^[[:space:]]*flavor: \[\(.*\)\]$/\1/p' | tr -d ' ' | tr ',' '\n' | sort | tr '\n' ' ' | sed 's/ $//')"
if [[ -z "${shape_targets}" ]]; then
  fail "the Containerfile row of ${SHAPE_DOC}'s table names the build targets" "no 'targets: \`...\`' in the Containerfile row"
fi
assert_equal "the targets ${SHAPE_DOC} names are the flavors build_push builds" "${shape_targets}" "${shape_flavors:-<none>}"
shape_count="$(number_word "$(wc -w <<<"${shape_targets}")")"
shape_flat="$(awk '
    /^## / { in_section = ($0 == "## The shape of the repository"); next }
    in_section { print }
  ' "${SHAPE_DOC}" | tr '\n' ' ')"
assert_equal "the Containerfile row counts the targets it names" \
  "$(grep -oE 'as [a-z]+ targets:' <<<"${shape_flat}" | awk '{ print $2 }')" "${shape_count:-<none>}"
assert_equal "the sentence under the table counts the targets the shared stage reaches" \
  "$(grep -oE 'reaches all [a-z]+' <<<"${shape_flat}" | awk '{ print $3 }')" "${shape_count:-<none>}"
shape_parents=""
for shape_target in ${shape_targets}; do
  shape_parent="$(contrib_stage_from "${CONTAINERFILE}" "${shape_target}")"
  if [[ -z "${shape_parent}" ]]; then
    fail "${CONTAINERFILE} builds the ${shape_target} target ${SHAPE_DOC} names" "no 'FROM <stage> AS ${shape_target}'"
  fi
  shape_parents+="${shape_parent:-<none>}"$'\n'
done
shape_shared="$(sort -u <<<"${shape_parents%$'\n'}" | tr '\n' ' ' | sed 's/ $//')"
if [[ "${shape_shared}" != *' '* && "${shape_shared}" != '<none>' && -n "${shape_shared}" ]] &&
  [[ " ${shape_targets} " != *" ${shape_shared} "* ]] &&
  [[ -n "$(contrib_stage_from "${CONTAINERFILE}" "${shape_shared}")" ]]; then
  pass "every target ${SHAPE_DOC} names builds on the one shared stage, which is a stage and not a target (${shape_shared})"
else
  fail "every target ${SHAPE_DOC} names builds on the one shared stage, which is a stage and not a target" \
    "the targets build on: ${shape_shared:-nothing}"
fi
assert_equal "the per-flavor package lists are exactly one packages-<target>.txt per target" \
  "$(grep -xE 'packages-[^/]*\.txt' "${shape_tracked}" | sort | tr '\n' ' ' | sed 's/ $//')" \
  "$(for shape_target in ${shape_targets}; do printf 'packages-%s.txt\n' "${shape_target}"; done | sort | tr '\n' ' ' | sed 's/ $//')"

# What the rows say the tree does with a path.
shape_row() { awk -F'\t' -v path="$1" '$1 == path { print $2 }' <<<"${shape_rows}"; }
# shellcheck disable=SC2016 # literal backticks
shape_dest="$(shape_row system_files/ | sed -n 's/.* at `\([^`]*\)`$/\1/p')"
assert_present "${CONTAINERFILE} copies system_files/ to ${shape_dest:-<none>}, where ${SHAPE_DOC} says it lands" \
  "${CONTAINERFILE}" "^COPY system_files/ ${shape_dest:-<none>}\$"
# shellcheck disable=SC2016 # literal backticks
shape_recipe="$(shape_row scripts/quickstart.sh | sed -n 's/.*driven by `just \([a-z-]*\)`$/\1/p')"
assert_equal "the Justfile recipe ${SHAPE_DOC} says drives scripts/quickstart.sh runs it" \
  "$(awk -v recipe="${shape_recipe:-<none>}" '
      $1 == recipe || index($1, recipe ":") == 1 { in_recipe = 1; next }
      in_recipe && /^[^[:space:]]/ { exit }
      in_recipe && /^[[:space:]]+\.\/scripts\/quickstart\.sh( |$)/ { print "runs"; exit }
    ' "${JUSTFILE}")" "runs"
if [[ "$(shape_row tests/)" == Plain-bash* ]]; then
  shape_not_bash=""
  while IFS= read -r shape_file; do
    [[ "$(head -n 1 -- "${shape_file}")" == '#!/usr/bin/env bash' ]] || shape_not_bash+="${shape_file} "
  done < <(grep -E '^tests/.*\.sh$' "${shape_tracked}")
  assert_equal "every test script is plain bash, as ${SHAPE_DOC} says" "${shape_not_bash% }" ""
  assert_equal "no test framework's files are committed under tests/, as ${SHAPE_DOC} says" \
    "$(grep -E '^tests/.*\.bats$' "${shape_tracked}" | tr '\n' ' ' | sed 's/ $//')" ""
else
  fail "the tests/ row of ${SHAPE_DOC} still says the tests are plain bash" "row reads: $(shape_row tests/)"
fi
rm -f -- "${shape_tracked}"

# ---------------------------------------------------------------------------
group "Renovate operations (docs/renovate.md: who runs it, how an update reaches main, instant merges, common tasks and gotchas)"

# The other groups read the page's tables. These five sections are what someone
# reads when Renovate has gone quiet or a change to its setup is due, and nothing
# read them: "Common tasks" went on telling a reader to copy a bootc annotation
# that the page itself says was removed on purpose, because bringing it back lets
# the tag move without its commit.
#
# `delete_branch_on_merge` and `allow_auto_merge` are repository settings, which
# no file here records, so those two sentences stay unread.

# One section of the page on one line, so a sentence reads the same wherever the
# page wraps it.
renovate_section() {
  awk -v heading="$1" '
    /^```/ { fenced = !fenced }
    !fenced && /^##/ { in_section = ($0 == heading); next }
    in_section { print }
  ' "${RENOVATE_DOC}" | tr '\n' ' ' | tr -s ' '
}

renovate_says() {
  local description="$1" section="$2" phrase="$3"
  if [[ "${section}" == *"${phrase}"* ]]; then
    pass "${description}"
  else
    fail "${description}" "the section does not say: ${phrase}"
  fi
}

# The `if:` of one step of build_push.
renovate_step_if() {
  cicd_job "${BUILD_WORKFLOW}" build_push | awk -v step="      - name: $1" '
    /^      - name: / { in_step = ($0 == step) }
    in_step && /^        if:/ { sub(/^        if:[[:space:]]*/, ""); print }
  '
}

renovate_who="$(renovate_section '## Who runs it')"
renovate_flow="$(renovate_section '## The flow, step by step')"
renovate_instant="$(renovate_section '### If you ever want instant merges')"
renovate_tasks="$(renovate_section '## Common tasks')"
renovate_gotchas="$(renovate_section '## Gotchas')"
renovate_build_job="$(cicd_job "${BUILD_WORKFLOW}" build_push)"
renovate_flavors="$(sed -nE 's/^[[:space:]]+flavor:[[:space:]]*\[(.*)\][[:space:]]*$/\1/p' <<<"${renovate_build_job}" | tr -d ' ' | tr ',' ' ')"

if [[ -z "${renovate_who}" || -z "${renovate_flow}" || -z "${renovate_instant}" ||
  -z "${renovate_tasks}" || -z "${renovate_gotchas}" || -z "${renovate_flavors}" ]]; then
  fail "${RENOVATE_DOC} has its five operations sections and build_push has its flavor matrix" \
    "who: ${#renovate_who}, flow: ${#renovate_flow}, instant: ${#renovate_instant}, tasks: ${#renovate_tasks}, gotchas: ${#renovate_gotchas} bytes, flavors: '${renovate_flavors}'; the checks below would read nothing"
else
  pass "${RENOVATE_DOC} has its five operations sections and build_push has its flavor matrix"

  # "## Who runs it": the hosted app, on a schedule this repository does not set.
  renovate_says "the page says no workflow here runs Renovate" "${renovate_who}" \
    "There is no Renovate workflow in \`.github/workflows/\`"
  assert_equal "no workflow runs Renovate itself, as the page says" \
    "$(grep -lE '^[^#]*(renovatebot/|renovate-config|npx .*renovate)' .github/workflows/*.yml .github/workflows/*.yaml 2>/dev/null)" ""
  assert_equal "${RENOVATE} sets no schedule of its own, as the page says" \
    "$(jq -r 'has("schedule")' "${RENOVATE}")" "false"
  assert_equal "the forkProcessing value the page quotes is the one ${RENOVATE} sets" \
    "$(grep -oE '"forkProcessing": "[a-z]+"' <<<"${renovate_who}" | sed -E 's/.*: "(.*)"/\1/')" \
    "$(jq -r '.forkProcessing' "${RENOVATE}")"
  # The manual trigger the page sends a reader to is on the dashboard, which
  # config:best-practices turns on.
  assert_equal "${RENOVATE} leaves on the Dependency Dashboard the page's manual trigger lives on" \
    "$(jq -r '[(.extends | index("config:best-practices") != null), (.extends | index(":disableDependencyDashboard") == null), (has("dependencyDashboard") | not)] | all' "${RENOVATE}")" "true"

  # "## The flow, step by step".
  renovate_says "the page names the renovate/ branches" "${renovate_flow}" "\`renovate/<something>\`"
  assert_equal "${RENOVATE} keeps Renovate's renovate/ branch prefix" \
    "$(jq -r 'has("branchPrefix")' "${RENOVATE}")" "false"
  renovate_says "the page says the pull request does not wait for a build" "${renovate_flow}" \
    "**It opens a PR immediately.** It does *not* wait for a build first."
  assert_equal "${RENOVATE} opens the pull request at once, as the page says" \
    "$(jq -r '.prCreation // "immediate"' "${RENOVATE}")" "immediate"
  assert_equal "${BUILD_WORKFLOW} triggers on the pull request and on the merge, the page's steps 4 and 6" \
    "$(cicd_triggers "${BUILD_WORKFLOW}" | tr ' ' '\n' | grep -xE 'pull_request|push' | tr '\n' ' ')" "pull_request push "
  assert_equal "build_push has no job-level if:, so the page's step 4 build runs on a pull request" \
    "$(grep -cE '^    if:' <<<"${renovate_build_job}")" "0"
  # shellcheck disable=SC2016
  assert_equal "the flavors the page lists are the build_push matrix" \
    "$(grep -oE 'compiles all [a-z]+ flavors \(`[a-z]+`(, `[a-z]+`)*\)' <<<"${renovate_flow}" | grep -oE '`[a-z]+`' | tr -d '`' | tr '\n' ' ' | sed 's/ $//')" \
    "${renovate_flavors}"
  read -ra renovate_flavor_list <<<"${renovate_flavors}"
  renovate_says "the count of flavors and check runs the page gives is the matrix's" "${renovate_flow}" \
    "compiles all $(number_word "${#renovate_flavor_list[@]}") flavors"
  renovate_says "the page gives one check run per flavor" "${renovate_flow}" "$(number_word "${#renovate_flavor_list[@]}") check runs"
  renovate_says "the page says the merge squashes" "${renovate_flow}" "Green → it squash-merges."
  assert_equal "every automerging rule squashes, as the page says" \
    "$(jq -r '[.packageRules[] | select(.automerge == true) | .automergeStrategy] | unique | join(" ")' "${RENOVATE}")" "squash"
  renovate_says "the page gives the publish order of step 6" "${renovate_flow}" \
    "build → rechunk with chunkah → push to GHCR → sign with cosign."
  assert_equal "${BUILD_WORKFLOW} rechunks, pushes and signs in the order the page gives" \
    "$(grep -E '^      - name: (Rechunk image with chunkah|Push To GHCR|Sign container image)$' <<<"${renovate_build_job}" | sed 's/^      - name: //' | tr '\n' ',')" \
    "Rechunk image with chunkah,Push To GHCR,Sign container image,"
  for renovate_step in "Rechunk image with chunkah" "Push To GHCR" "Install Cosign" "Sign container image"; do
    if [[ "$(renovate_step_if "${renovate_step}")" == *"github.event_name != 'pull_request'"* ]]; then
      pass "'${renovate_step}' does not run on a pull request, as the page's step 4 says"
    else
      fail "'${renovate_step}' does not run on a pull request, as the page's step 4 says" \
        "its if: is '$(renovate_step_if "${renovate_step}")'"
    fi
  done

  # "### If you ever want instant merges".
  renovate_says "the page names one build check per flavor" "${renovate_instant}" \
    "\`Build and push image (${renovate_flavors// /|})\`"
  assert_equal "the build job carries the check name the page gives" \
    "$(sed -nE 's/^    name:[[:space:]]*//p' <<<"${renovate_build_job}")" "Build and push image"
  renovate_says "the page says which check the ruleset requires" "${renovate_instant}" \
    "the ruleset requires only \`Shell tests and coverage\` today"
  assert_equal "the ruleset requires that check and no other" \
    "$(jq -r '[.rules[] | select(.type == "required_status_checks") | .parameters.required_status_checks[].context] | join(",")' .github/rulesets/main.json)" \
    "Shell tests and coverage"
  renovate_says "the page says the build skips documentation-only pull requests" "${renovate_instant}" \
    "\`build.yml\` skips them"
  assert_equal "${BUILD_WORKFLOW} skips docs-only pull requests on the two globs" \
    "$(awk '
      /^  pull_request:/ { in_pr = 1; next }
      in_pr && /^  [a-z]/ { exit }
      in_pr && /^      - / { sub(/^      - /, ""); gsub(/"/, ""); print }
      ' "${BUILD_WORKFLOW}" | grep -xE '\*\*/\*\.md|docs/\*\*' | sort | tr '\n' ' ')" \
    "**/*.md docs/** "

  # "## Common tasks".
  renovate_says "the page says what reads an annotation comment" "${renovate_tasks}" \
    "The \`customManagers:dockerfileVersions\` preset in \`renovate.json\` reads it."
  assert_equal "${RENOVATE} extends that preset" \
    "$(jq -r '.extends | index("customManagers:dockerfileVersions") != null' "${RENOVATE}")" "true"
  # The preset matches a comment directly above an `ARG ..._VERSION=` line.
  assert_equal "the page's annotation example has the shape that preset reads" \
    "$(grep -A1 -E '^# renovate: datasource=[a-z-]+ depName=[^ ]+$' "${RENOVATE_DOC}" | grep -cE '^ARG [A-Z0-9_]+_VERSION=')" "1"
  renovate_says "the page says no ARG carries an annotation yet" "${renovate_tasks}" \
    "No \`ARG\` in the \`Containerfile\` uses one today"
  assert_equal "no ARG in the Containerfile carries an annotation comment" \
    "$(grep -cE '^[[:space:]]*#[[:space:]]*renovate:' Containerfile)" "0"
  renovate_says "the page names its two workflow examples" "${renovate_tasks}" \
    "the chunkah and cosign entries are the two worked examples"
  for renovate_example in quay.io/coreos/chunkah sigstore/cosign; do
    assert_equal "${RENOVATE} has the ${renovate_example} regex manager over the workflow files" \
      "$(jq -r --arg dep "${renovate_example}" '[.customManagers[] | select(.depNameTemplate == $dep and .customType == "regex") | .managerFilePatterns[] | select(contains(".github/workflows"))] | length' "${RENOVATE}")" "1"
  done
  renovate_says "the page validates the file it says holds the configuration" "${renovate_tasks}" \
    "renovate-config-validator ${RENOVATE}"
  renovate_says "the page warns about the option an old validator rejects" "${renovate_tasks}" \
    "reject \`managerFilePatterns\` as unknown"
  assert_equal "every custom manager uses managerFilePatterns, the option the page warns about" \
    "$(jq -r '[.customManagers[] | has("managerFilePatterns")] | all' "${RENOVATE}")" "true"
  renovate_says "the page says to place a stop rule after the automerge rule" "${renovate_tasks}" \
    "place it after the automerge rule, as the shellcheck rule does"
  assert_equal "the shellcheck rule stops updates with the keys the page gives, after the automerge rule" \
    "$(jq -r '
      (.packageRules | map(.automerge == true) | index(true)) as $automerge
      | (.packageRules | map(.enabled == false and ((.matchPackageNames // []) | index("koalaman/shellcheck") != null)) | index(true)) as $stop
      | $automerge != null and $stop != null and $stop > $automerge' "${RENOVATE}")" "true"

  # "## Gotchas".
  assert_equal "the rebaseWhen value the page quotes is the one ${RENOVATE} sets" \
    "$(grep -oE 'It is set to `?"[a-z-]+"' <<<"${renovate_gotchas}" | grep -oE '"[a-z-]+"' | tr -d '"')" \
    "$(jq -r '.rebaseWhen' "${RENOVATE}")"
  renovate_says "the page says the ruleset wants an up-to-date branch" "${renovate_gotchas}" \
    "(\`strict_required_status_checks_policy\`)"
  assert_equal "the ruleset's check is strict, as the page says" \
    "$(jq -r '.rules[] | select(.type == "required_status_checks") | .parameters.strict_required_status_checks_policy' .github/rulesets/main.json)" "true"
  renovate_fork="$(grep -oE 'gh repo set-default [^ ]+' "${RENOVATE_DOC}" | awk '{ print $4 }')"
  assert_present "the fork the page tells gh to default to is the repository README.md's build badge reads (${renovate_fork})" \
    README.md "^\[!\[Build container image\]\(https://github\.com/${renovate_fork}/actions/"
fi

# ---------------------------------------------------------------------------
group "No fixed folder name in the shared temporary folder (tests/tmp-path-allowlist.txt: the reviewed exceptions)"

# Any account on a machine can create /tmp/<name> before the program that
# expects to own it does, so a shipped file or instruction that uses a fixed
# folder name there can be pre-claimed (the Homebrew setup unit did, and
# PrivateTmp=yes fixed it). /var/tmp and /dev/shm are open to every account in
# the same way (PrivateTmp= covers /var/tmp for that reason), so they count too.
# The rule: a tracked text file outside tests/ and .claude/ may not name
# /tmp/<name>, /var/tmp/<name> or /dev/shm/<name> unless
# tests/tmp-path-allowlist.txt lists that exact file and name with the reason it
# is safe. Every current use runs
# only inside the throwaway image build, or describes the earlier problem or an
# attack example.
#
# A match counts only where the folder starts an absolute path: when the text
# just before it ends in a path name, as in /usr/tmp/x or build/tmp/x, it is a
# part of another path. /var/tmp/x is matched whole, as /var/tmp/x. A name never starts with "-", so `-I/tmp/x` is a hit: the
# "-I" before it is an option, and this is not "preceded by a non-word
# character".
#
# The shell reaches the same fixed path through other spellings, so they count
# too: a fallback (${TMPDIR:-/tmp}/x, with or without quotes), quote or brace
# characters around the folder or the name ("/tmp"/x, /tmp/'x'), a doubled
# slash (/tmp//x), a backslash (/tmp/\x), and a variable as the name
# (/tmp/$X, /tmp/${X}): a mktemp result is already a full path, so a name
# joined onto /tmp is fixed when the file is written. The hit is reported, and
# allowlisted, as the text matched. ${TMPDIR}/x is not a hit, and neither is a
# bare /tmp followed by relative names (cd /tmp && cp x name,
# WorkingDirectory=/tmp): those are left to review. This is the pattern the
# owner chose for the same check in Danathar/dns-failover#166.
TMP_ALLOWLIST="tests/tmp-path-allowlist.txt"

# Tracked file names on stdin (one per line) -> file<TAB>line<TAB>/<folder>/<name>
# for each hit. Files under tests/ and .claude/ are not shipped and are
# skipped, as are binary files and anything that is not a regular file.
tmp_scan() {
  local file
  local -a files=()
  while IFS= read -r file; do
    case "${file}" in tests/* | .claude/*) continue ;; esac
    [[ -f "${file}" ]] && grep -Iq . -- "${file}" && files+=("${file}")
  done
  ((${#files[@]} > 0)) || return 0
  awk '
    {
      off = 0
      while (match(substr($0, off + 1), /\/(var\/tmp|dev\/shm|tmp)["\047}]*\/+["\047\\$]*[{]?[A-Za-z0-9._-]+/)) {
        start = off + RSTART
        len = RLENGTH
        before = substr($0, 1, start - 1)
        if (!match(before, /[A-Za-z0-9._-]+$/) || substr(before, RSTART, 1) == "-")
          printf "%s\t%d\t%s\n", FILENAME, FNR, substr($0, start, len)
        off = start + 3
      }
    }
  ' "${files[@]}"
}

# Hits on stdin, allowlist file as $1 -> one line per problem:
#   unlisted<TAB>file:line<TAB>/tmp/<name>   a hit the allowlist does not list
#   stale<TAB>file<TAB>/tmp/<name>           an entry that matches no hit
#   malformed<TAB>line                       an entry without three fields
tmp_judge() {
  awk -F'\t' -v allow="$1" '
    BEGIN {
      while ((getline line < allow) > 0) {
        if (line ~ /^[[:space:]]*(#|$)/) continue
        n = split(line, f, "\t")
        if (n < 3 || f[1] == "" || f[2] == "" || f[3] == "") { print "malformed\t" line; continue }
        listed[f[1] SUBSEP f[2]] = 1
        entry[++count] = f[1] SUBSEP f[2]
      }
    }
    {
      key = $1 SUBSEP $3
      if (key in listed) used[key] = 1
      else print "unlisted\t" $1 ":" $2 "\t" $3
    }
    END {
      for (i = 1; i <= count; i++) {
        if (entry[i] in used) continue
        split(entry[i], part, SUBSEP)
        print "stale\t" part[1] "\t" part[2]
      }
    }
  '
}

# Each case runs in a throwaway tree, so the rule is checked against the shapes
# it has to tell apart before the real tree is judged by it.
tmp_fixture="$(mktemp -d)"
mkdir -p "${tmp_fixture}/system_files" "${tmp_fixture}/tests" "${tmp_fixture}/.claude" "${tmp_fixture}/docs"
printf '[Service]\nExecStart=/usr/bin/true /tmp/fixed-name\n' >"${tmp_fixture}/system_files/unit.service"
printf 'work=/tmp/fixed-name\n' >"${tmp_fixture}/tests/check.sh"
printf 'work=/tmp/fixed-name\n' >"${tmp_fixture}/.claude/hook.sh"
printf 'other=/usr/tmp/y\nrel=build/tmp/z\nnested=/srv/var/tmp/w\n' >"${tmp_fixture}/docs/othertmp.md"
printf 'dir=/var/tmp/x\nshm=/dev/shm/y\n' >"${tmp_fixture}/docs/vartmp.md"
printf 'RUN make CPPFLAGS=-I/tmp/selinux\n' >"${tmp_fixture}/Containerfile"
printf 'a /tmp/ok\nb /tmp/other\n' >"${tmp_fixture}/docs/listed.md"
printf 'x=/tmp/a/tmp/b\ny=/tmp/\nz=/tmpfoo\n' >"${tmp_fixture}/docs/nested.md"
printf '\0/tmp/binary\n' >"${tmp_fixture}/blob.bin"
cat >"${tmp_fixture}/docs/spellings.md" <<'SPELLINGS'
a ${TMPDIR:-/tmp}/s1
b ${TMPDIR:-"/tmp"}/s2
c "${TMPDIR:-/tmp}"/s3
d cp x /tmp//s4
e cp x "/tmp"/s5
f cp x /tmp/"s6" /tmp/'s7'
g cp x /tmp/$S8 /tmp/${S9} /tmp/'$S10'
h cp x /tmp/\s11 /var/tmp//s12 "/dev/shm"/s13
i ${TMPDIR}/x /tmp/ /tmp https://example.com/tmp/x
SPELLINGS

# description, expected output, allowlist text, then the tracked file names.
tmp_fixture_check() {
  local description="$1" expected="$2" allow="$3"
  shift 3
  printf '%s' "${allow}" >"${tmp_fixture}/allow.txt"
  assert_equal "${description}" \
    "$(cd -- "${tmp_fixture}" && printf '%s\n' "$@" | tmp_scan | tmp_judge allow.txt)" "${expected}"
}
tmp_fixture_check "a fixed /tmp/<name> in a shipped file fails with its file and line" \
  $'unlisted\tsystem_files/unit.service:2\t/tmp/fixed-name' "" system_files/unit.service
tmp_fixture_check "the same text under tests/ or .claude/ passes" \
  "" "" tests/check.sh .claude/hook.sh
tmp_fixture_check "paths that only end in /tmp/<name> or /var/tmp/<name> pass" \
  "" "" docs/othertmp.md
tmp_fixture_check "a fixed /var/tmp/<name> or /dev/shm/<name> fails like /tmp/<name>" \
  $'unlisted\tdocs/vartmp.md:1\t/var/tmp/x\nunlisted\tdocs/vartmp.md:2\t/dev/shm/y' "" docs/vartmp.md
tmp_fixture_check "-I/tmp/x is reported, not read as part of another path" \
  $'unlisted\tContainerfile:1\t/tmp/selinux' "" Containerfile
tmp_fixture_check "an allowlisted file and name passes, another name in the same file fails" \
  $'unlisted\tdocs/listed.md:2\t/tmp/other' $'docs/listed.md\t/tmp/ok\treviewed\n' docs/listed.md
tmp_fixture_check "an allowlisted name in a different file still fails" \
  $'unlisted\tsystem_files/unit.service:2\t/tmp/fixed-name\nstale\tdocs/listed.md\t/tmp/fixed-name' \
  $'docs/listed.md\t/tmp/fixed-name\treviewed\n' system_files/unit.service
tmp_fixture_check "an allowlist line that matches nothing fails" \
  $'stale\tdocs/othertmp.md\t/tmp/y' $'docs/othertmp.md\t/tmp/y\treviewed\n' docs/othertmp.md
tmp_fixture_check "an allowlist line for a file outside the scope is stale" \
  $'stale\ttests/check.sh\t/tmp/fixed-name' $'tests/check.sh\t/tmp/fixed-name\treviewed\n' tests/check.sh
tmp_fixture_check "an allowlist line without a reason fails" \
  $'malformed\tdocs/listed.md\t/tmp/ok\nunlisted\tdocs/listed.md:1\t/tmp/ok\nunlisted\tdocs/listed.md:2\t/tmp/other' \
  $'docs/listed.md\t/tmp/ok\n' docs/listed.md
tmp_fixture_check "comments and blank lines in the allowlist are ignored" \
  "" $'# why\n\ndocs/listed.md\t/tmp/ok\treviewed\ndocs/listed.md\t/tmp/other\treviewed\n' docs/listed.md
tmp_fixture_check "a second /tmp/<name> after the first on one line is judged on its own" \
  $'unlisted\tdocs/nested.md:1\t/tmp/a' "" docs/nested.md
tmp_fixture_check "a binary file is skipped" "" "" blob.bin
tmp_fixture_check "fallback, quoted, doubled-slash, backslash and variable spellings fail; \${TMPDIR}/x, bare /tmp and URLs pass" \
  $'unlisted\tdocs/spellings.md:1\t/tmp}/s1\nunlisted\tdocs/spellings.md:2\t/tmp\"}/s2\nunlisted\tdocs/spellings.md:3\t/tmp}\"/s3\nunlisted\tdocs/spellings.md:4\t/tmp//s4\nunlisted\tdocs/spellings.md:5\t/tmp\"/s5\nunlisted\tdocs/spellings.md:6\t/tmp/\"s6\nunlisted\tdocs/spellings.md:6\t/tmp/\'s7\nunlisted\tdocs/spellings.md:7\t/tmp/$S8\nunlisted\tdocs/spellings.md:7\t/tmp/${S9\nunlisted\tdocs/spellings.md:7\t/tmp/\'$S10\nunlisted\tdocs/spellings.md:8\t/tmp/\\s11\nunlisted\tdocs/spellings.md:8\t/var/tmp//s12\nunlisted\tdocs/spellings.md:8\t/dev/shm\"/s13' "" docs/spellings.md
rm -rf -- "${tmp_fixture}"

if [[ ! -f "${TMP_ALLOWLIST}" ]]; then
  fail "no shipped file uses a fixed /tmp/<name> outside ${TMP_ALLOWLIST}" "${TMP_ALLOWLIST} does not exist"
else
  tmp_problems="$(git ls-files | tmp_scan | tmp_judge "${TMP_ALLOWLIST}")"
  if [[ -z "${tmp_problems}" ]]; then
    pass "no shipped file uses a fixed /tmp/<name> outside ${TMP_ALLOWLIST}"
  else
    fail "no shipped file uses a fixed /tmp/<name> outside ${TMP_ALLOWLIST}" \
      "$(awk -F'\t' '
        $1 == "unlisted" { print $2 " uses " $3 ": any account can create that folder first. Use PrivateTmp=yes, RuntimeDirectory=/StateDirectory=, mktemp -d, or a root-owned /run/<name>; or, if it is safe, add file<TAB>path<TAB>reason to tests/tmp-path-allowlist.txt" }
        $1 == "stale" { print "tests/tmp-path-allowlist.txt lists " $3 " in " $2 ", which no longer uses it: remove the line" }
        $1 == "malformed" { print "tests/tmp-path-allowlist.txt line is not file<TAB>path<TAB>reason: " $2 }
      ' <<<"${tmp_problems}")"
  fi
fi

# ---------------------------------------------------------------------------
group "Docs section map (docs/section-map.txt: every section of every documentation page is joined to a test or marked prose)"

# The documentation pages state facts about the machine -- what a workflow
# runs, what .claude/settings.json allows, what the ruleset requires -- and the
# groups above join many of those sections to the files they describe. Which
# sections nothing reads was never written down, so a new or reworded section
# of such claims went unchecked by default and nobody saw it happen.
#
# docs/section-map.txt lists every `##` and `###` heading of every tracked page
# with one row under it: `joined: tests/<file>` when that test reads what the
# section states, or `prose: narrative: <reason>` / `prose: unchecked:
# <reason>` when nothing does. The checks below fail when a page gains a heading
# with no row, when a row names a heading the page no longer has, when a page
# is tracked but not listed (or listed but not tracked), and when a `joined:`
# test is missing or names the page only in a comment.
#
# What it cannot see: whether a joined test reads *that* section rather than
# another part of the same page. That is the reviewer's call, made when the row
# is written. It proves no sentence true. It makes an unchecked section a
# visible `prose: unchecked:` line in the diff that adds it.
DOCMAP="docs/section-map.txt"

# Tracked pages: every tracked Markdown file at the root and in docs/ (not its
# dated subdirectories), docs/security/, and the always-on Copilot brief.
docmap_tracked() {
  git ls-files -- '*.md' |
    grep -E '^([^/]+|docs/[^/]+|docs/security/[^/]+|\.github/copilot-instructions)\.md$'
}

# One problem per line, nothing when the map holds. Paths are relative to the
# current directory, so the fixtures below can run it on a tree of their own.
docmap_problems() { # map, file listing the tracked pages one per line
  # shellcheck disable=SC2016 # the backticks are the fence markers awk matches
  awk -v map="$1" -v listing="$2" '
    function problem(text) { print text; bad++ }
    function read_headings(page,   line, fence) {
      fence = 0
      while ((getline line < page) > 0) {
        if (line ~ /^ {0,3}(```|~~~)/) { fence = !fence; continue }
        if (!fence && line ~ /^###? /) { sub(/[ \t]+$/, "", line); on_page[page SUBSEP line]++ }
      }
      close(page)
    }
    function opens(test, page,   line, found) {
      found = 0
      while ((getline line < test) > 0) {
        if (line ~ /^[ \t]*#/) continue
        if (index(line, page)) { found = 1; break }
      }
      close(test)
      return found
    }
    BEGIN {
      while ((getline p < listing) > 0) if (p != "") tracked[p] = 1
      close(listing)
      page = ""; waiting = 0
      while ((getline line < map) > 0) {
        n++
        if (line == "" || line ~ /^#( |$)/) continue
        if (line ~ /^\[[^]]+\]$/) {
          if (waiting) problem(map ":" at ": no row under " heading)
          waiting = 0
          page = substr(line, 2, length(line) - 2)
          if (page in listed) problem(map ":" n ": " page " is listed twice")
          listed[page] = 1
          if (!(page in tracked)) problem(map ":" n ": " page " is not a tracked page")
          else read_headings(page)
          continue
        }
        if (line ~ /^###? /) {
          if (page == "") { problem(map ":" n ": heading before any [page] line"); continue }
          if (waiting) problem(map ":" at ": no row under " heading)
          sub(/[ \t]+$/, "", line)
          heading = line; at = n; waiting = 1
          in_map[page SUBSEP line]++
          continue
        }
        if (line ~ /^  (joined|prose): /) {
          if (!waiting) { problem(map ":" n ": a row with no heading above it"); continue }
          waiting = 0
          value = line
          sub(/^  (joined|prose): /, "", value)
          if (line ~ /^  joined: /) {
            if (value !~ /^tests\/[^ ]+$/ || value ~ /\.\./)
              problem(map ":" n ": " page " " heading ": joined to " value ", not a file under tests/")
            else if ((getline probe < value) < 0)
              problem(map ":" n ": " page " " heading ": joined to " value ", which does not exist")
            else {
              close(value)
              if (!opens(value, page))
                problem(map ":" n ": " page " " heading ": " value " never names " page " outside a comment")
            }
          } else if (value !~ /^(narrative|unchecked): [^ ]/) {
            problem(map ":" n ": " page " " heading ": a prose row says narrative: or unchecked: and why")
          }
          continue
        }
        problem(map ":" n ": not a [page], heading, row, comment or blank line: " line)
      }
      close(map)
      if (waiting) problem(map ":" at ": no row under " heading)
      for (p in tracked) if (!(p in listed)) problem(p " is a tracked page with no [" p "] in " map)
      for (k in on_page) if (on_page[k] != in_map[k]) {
        split(k, part, SUBSEP)
        problem(part[1] " has \"" part[2] "\" " on_page[k] " time(s), " map " " (in_map[k] + 0))
      }
      for (k in in_map) if (!(k in on_page)) {
        split(k, part, SUBSEP)
        problem(map " has a row for \"" part[2] "\", which " part[1] " no longer has")
      }
      exit (bad > 0)
    }'
}

if [[ ! -f "${DOCMAP}" ]]; then
  fail "the docs section map exists" "${DOCMAP} is missing"
else
  docmap_pages="$(mktemp)"
  docmap_tracked >"${docmap_pages}"
  docmap_found="$(docmap_problems "${DOCMAP}" "${docmap_pages}")"
  assert_equal "every heading of every tracked page has one row in ${DOCMAP}, and every joined test names its page" \
    "${docmap_found}" ""
  rm -f -- "${docmap_pages}"

  # A tracked-page filter that matched nothing, or a map whose rows the reader
  # skipped, would pass the check above by comparing nothing.
  docmap_count="$(docmap_tracked | grep -c .)"
  if ((docmap_count >= 20)); then
    pass "the section map is checked against ${docmap_count} tracked pages"
  else
    fail "the section map is checked against the tracked pages" "only ${docmap_count} found; the filter is broken"
  fi
  docmap_rows="$(grep -cE '^  (joined|prose): ' "${DOCMAP}")"
  if ((docmap_rows >= 150)); then
    pass "the section map has a row for each of ${docmap_rows} headings"
  else
    fail "the section map has a row for each heading" "only ${docmap_rows} rows; the map was truncated"
  fi
fi

# The reader itself, on small trees with one fault each. A reader that stopped
# seeing a fault would otherwise pass the real tree forever.
docmap_fixture="$(mktemp -d)"
(
  cd -- "${docmap_fixture}" || exit 1
  mkdir -p docs tests
  # shellcheck disable=SC2016 # the backticks are a fenced block in the fixture
  printf '%s\n' '# Page' '## One' 'text' '```' '## Inside a fence' '```' '### Two' >docs/page.md
  printf '%s\n' '#!/usr/bin/env bash' 'grep -q x docs/page.md' >tests/reads.sh
  printf '%s\n' '#!/usr/bin/env bash' '# docs/page.md is mentioned only here' 'true' >tests/comment-only.sh
  printf '%s\n' docs/page.md >pages
  printf '%s\n' '# comment' '' '[docs/page.md]' '## One' '  joined: tests/reads.sh' \
    '### Two' '  prose: narrative: an aside' >good.txt
)
docmap_case() { # description, expected substring (empty = clean), map text
  local got
  printf '%s\n' "$3" >"${docmap_fixture}/case.txt"
  got="$(cd -- "${docmap_fixture}" && docmap_problems case.txt pages)"
  if [[ -z "$2" ]]; then
    assert_equal "section map reader: $1" "${got}" ""
  elif [[ "${got}" == *"$2"* ]]; then
    pass "section map reader: $1"
  else
    fail "section map reader: $1" "expected a problem containing '$2', got: ${got:-nothing}"
  fi
}
docmap_case "a complete map passes, and a heading inside a fence needs no row" "" "$(cat "${docmap_fixture}/good.txt")"
docmap_case "a heading with no row fails" '"### Two" 1 time(s), case.txt 0' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  joined: tests/reads.sh')"
docmap_case "a row for a heading the page lost fails" 'no longer has' \
  "$(printf '%s\n' "$(cat "${docmap_fixture}/good.txt")" '## Gone' '  prose: narrative: x')"
docmap_case "a heading line followed by another heading fails" 'no row under ## One' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '### Two' '  prose: narrative: x')"
docmap_case "a last heading with no row under it fails" 'no row under ### Two' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  joined: tests/reads.sh' '### Two')"
docmap_case "a joined test that names the page only in a comment fails" 'never names docs/page.md outside a comment' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  joined: tests/comment-only.sh' '### Two' '  prose: narrative: x')"
docmap_case "a joined test that does not exist fails" 'which does not exist' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  joined: tests/nope.sh' '### Two' '  prose: narrative: x')"
docmap_case "a join outside tests/ fails" 'not a file under tests/' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  joined: docs/page.md' '### Two' '  prose: narrative: x')"
docmap_case "a prose row with no narrative:/unchecked: reason fails" 'narrative: or unchecked:' \
  "$(printf '%s\n' '[docs/page.md]' '## One' '  prose: fine' '### Two' '  prose: narrative: x')"
docmap_case "a malformed line fails" 'not a [page], heading, row' \
  "$(printf '%s\n' "$(cat "${docmap_fixture}/good.txt")" 'joined: tests/reads.sh')"
docmap_case "a listed page that is not tracked fails" 'docs/other.md is not a tracked page' \
  "$(printf '%s\n' "$(cat "${docmap_fixture}/good.txt")" '[docs/other.md]')"
docmap_case "a tracked page with no [page] line fails" 'docs/page.md is a tracked page with no [docs/page.md]' \
  "$(printf '%s\n' '# nothing listed')"
rm -rf -- "${docmap_fixture}"

# ---------------------------------------------------------------------------
group "Every command this script calls exists"

# Plain pass/fail rather than assert_equal, and read again in the exit test
# below, so a missing helper cannot also take away the check that reports it.
if [[ -s "${UNDEFINED_COMMANDS}" ]]; then
  fail "no function or program called above was missing" \
    "$(LC_ALL=C sort -u "${UNDEFINED_COMMANDS}" | tr '\n' ' ')"
else
  pass "no function or program called above was missing"
fi

printf '\n1..%d\n' "${checks_run}"
if ((failures > 0)) || [[ -s "${UNDEFINED_COMMANDS}" ]]; then
  printf 'invariants: %d of %d check(s) failed\n' "${failures}" "${checks_run}" >&2
  exit 1
fi
printf 'invariants: all %d check(s) passed\n' "${checks_run}"
