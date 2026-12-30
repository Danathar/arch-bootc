#!/usr/bin/env bash
set -euo pipefail

# Gate on the minimum number of unique production lines reached by the shell
# suite. Bash xtrace provides the source file and line number without adding a
# framework or executing anything beyond the tests themselves. Thresholds are
# deliberately per script: one well-tested helper cannot hide a regression that
# stops another shipped script from being exercised at all.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
THRESHOLDS="${REPO_ROOT}/.coverage-thresholds.json"
WORK_DIR="$(mktemp -d)"
TRACE_FILE="${WORK_DIR}/bash.trace"
TRACE_ENV="${WORK_DIR}/trace-env.sh"
COVERED_FILE="${WORK_DIR}/covered-lines"

cleanup() {
  rm -rf -- "${WORK_DIR}"
}
trap cleanup EXIT

cat >"${TRACE_ENV}" <<'EOF'
if [[ -n "${ARCH_BOOTC_COVERAGE_TRACE:-}" ]]; then
  exec 9>>"${ARCH_BOOTC_COVERAGE_TRACE}"
  BASH_XTRACEFD=9
  export PS4='+${BASH_SOURCE[0]:-$0}:${LINENO}:'
  set -x
fi
EOF

# "${BASH}", not a bare `bash`: the point of reporting a version is to make a
# cross-version comparison trustworthy, so the interpreter that runs the suite
# has to be the one this report names. A bare `bash` would take whatever is on
# PATH, so `/opt/bash-5.2 tests/check-coverage.sh` would trace under 5.2's
# checker but produce the trace under PATH's Bash and label it 5.2.
# run-tests.sh passes "${BASH}" down to each test file for the same reason.
ARCH_BOOTC_COVERAGE_TRACE="${TRACE_FILE}" \
BASH_ENV="${TRACE_ENV}" \
  "${BASH}" "${SCRIPT_DIR}/run-tests.sh"

# Traced-line counts vary slightly by Bash version for identical code (see the
# threshold note in docs/ci-cd.md), so record which Bash produced this report.
# Without it, a one-line miss looks like a coverage regression rather than the
# environment difference it usually is.
printf 'coverage: traced with bash %s (%s) on %s\n' "${BASH_VERSION}" "${BASH}" "$(uname -s)"

# One awk pass, not a `read` loop: the trace is over a gigabyte and eleven million
# lines, and a Bash loop over it took longer than the suite that wrote it. Only
# the unique lines, about ten thousand, reach the loop below. Written to a file
# so that a failed pass stops the gate here. The root goes in through the
# environment because `-v` would expand backslashes in it.
COVERAGE_ROOT="${REPO_ROOT}/" LC_ALL=C awk -F: '
  BEGIN { root = ENVIRON["COVERAGE_ROOT"] }
  {
    path = $1
    sub(/^\++/, "", path)
    if (index(path, root) != 1 || $2 !~ /^[0-9]+$/) next
    key = substr(path, length(root) + 1) ":" $2
    if (!(key in seen)) { seen[key] = 1; print key }
  }
' "${TRACE_FILE}" >"${COVERED_FILE}"

declare -A covered_lines=()
while IFS= read -r key; do
  covered_lines["${key}"]=1
done <"${COVERED_FILE}"

failures=0
thresholds_seen=0
while IFS=' ' read -r source_path minimum; do
  [[ -n "${source_path}" ]] || continue
  thresholds_seen=$((thresholds_seen + 1))
  if [[ ! -f "${REPO_ROOT}/${source_path}" ]]; then
    printf 'coverage: FAIL %-55s source file is missing\n' "${source_path}" >&2
    failures=$((failures + 1))
    continue
  fi

  covered=0
  for key in "${!covered_lines[@]}"; do
    [[ "${key}" == "${source_path}:"* ]] && covered=$((covered + 1))
  done

  total="$({
    sed -e '/^[[:space:]]*$/d' -e '/^[[:space:]]*#/d' "${REPO_ROOT}/${source_path}"
  } | wc -l)"
  percent=$((covered * 100 / total))
  if ((covered < minimum)); then
    printf 'coverage: FAIL %-55s %3d/%3d lines (%2d%%), minimum %d traced lines\n' \
      "${source_path}" "${covered}" "${total}" "${percent}" "${minimum}" >&2
    failures=$((failures + 1))
  else
    printf 'coverage: PASS %-55s %3d/%3d lines (%2d%%), minimum %d traced lines\n' \
      "${source_path}" "${covered}" "${total}" "${percent}" "${minimum}"
  fi
done < <(
  sed -nE 's/^[[:space:]]*"([^"]+)":[[:space:]]*([0-9]+),?$/\1 \2/p' "${THRESHOLDS}"
)

if ((thresholds_seen == 0)); then
  echo "coverage: no thresholds found in ${THRESHOLDS}" >&2
  exit 1
fi

# Keep the manifest complete as the image grows. Sourced snippets without a
# shebang are linted elsewhere; every executable Bash entry point shipped from
# these directories must have its own floor here.
production_roots=(
  "${REPO_ROOT}/scripts"
  "${REPO_ROOT}/system_files/usr/bin"
  "${REPO_ROOT}/system_files/usr/libexec"
)
while IFS= read -r -d '' production_path; do
  IFS= read -r first_line <"${production_path}" || true
  [[ "${first_line}" == '#!'*bash* ]] || continue
  relative_path="${production_path#"${REPO_ROOT}/"}"
  if ! grep -Fq "\"${relative_path}\":" "${THRESHOLDS}"; then
    printf 'coverage: FAIL %-55s no threshold is configured\n' "${relative_path}" >&2
    failures=$((failures + 1))
  fi
done < <(find "${production_roots[@]}" -type f -print0 | sort -z)

if ((failures > 0)); then
  printf 'coverage: %d threshold(s) failed\n' "${failures}" >&2
  exit 1
fi
printf 'coverage: all %d per-script thresholds passed\n' "${thresholds_seen}"
