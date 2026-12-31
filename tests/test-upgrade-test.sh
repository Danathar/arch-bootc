#!/usr/bin/env bash
set -uo pipefail

# Exercise scripts/upgrade-test.sh against stubbed skopeo, podman, QEMU and ssh.
#
# The script's job is a verdict on an upgrade nobody watches, so the stubs keep
# the state a real system would: the podman stub reads from the install command
# which digest is installed and which reference the system follows, and the
# guest's bootc finds an update only when that reference is a tag. Dropping
# --target-imgref from the install therefore fails here the way it fails on a
# real machine. Whether the disk boots at all only a real run can show.
#
# No network, no root, no VM. The cloud-init seed is written by the real
# scripts/quickstart.sh and the checks come from the real scripts/boot-test.sh.

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
SCRIPT="${REPO_ROOT}/scripts/upgrade-test.sh"

failures=0
tests_run=0

WORK_DIR="$(mktemp -d)"
cleanup() {
  [[ -n "${WORK_DIR:-}" && -d "${WORK_DIR}" ]] && rm -rf -- "${WORK_DIR}"
}
trap cleanup EXIT
WORK_DIR="$(cd -- "${WORK_DIR}" && pwd -P)"
STUB_DIR="${WORK_DIR}/bin"
GUEST_DIR="${WORK_DIR}/guest"
STATE="${WORK_DIR}/state"
CALLS="${WORK_DIR}/calls"
mkdir -p "${STUB_DIR}" "${GUEST_DIR}" "${WORK_DIR}/ovmf"
: >"${WORK_DIR}/ovmf/OVMF_VARS_4M.fd"

check() {
  local description="$1" result="$2"
  shift 2
  tests_run=$((tests_run + 1))
  if [[ "${result}" == "0" ]]; then
    printf 'ok - %s\n' "${description}"
    return
  fi
  printf 'not ok - %s\n' "${description}${*:+: $*}" >&2
  failures=$((failures + 1))
  # One failure is enough to catch an edit (tests/mutation-check.sh).
  [[ -z "${MUTATION_CHECK:-}" ]] || exit 1
}
assert_equal() {
  local description="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    check "${description}" 0
  else
    check "${description}" 1 "expected '${expected}', got '${actual}'"
  fi
}
assert_contains() {
  local description="$1" haystack="$2" needle="$3"
  if [[ "${haystack}" == *"${needle}"* ]]; then
    check "${description}" 0
  else
    check "${description}" 1 "output did not contain '${needle}': ${haystack}"
  fi
}
assert_absent() {
  local description="$1" haystack="$2" needle="$3"
  if [[ "${haystack}" != *"${needle}"* ]]; then
    check "${description}" 0
  else
    check "${description}" 1 "output unexpectedly contained '${needle}'"
  fi
}

REPO="ghcr.io/danathar/arch-bootc-kde"
LATEST="sha256:$(printf '%064d' 1)"
OLDER="sha256:$(printf '%064d' 2)"
OLDEST="sha256:$(printf '%064d' 3)"

# --- the host's commands ----------------------------------------------------

# 20261226 is today's tag, the same build as latest. The list is out of order
# and carries tags that are not dates.
cat >"${STUB_DIR}/skopeo" <<'STUB'
#!/usr/bin/env bash
printf 'skopeo %s\n' "$*" >>"${STUB_CALLS}"
ref="${!#}"
if [[ "$1" == "list-tags" ]]; then
  printf '{"Tags": ["20261224", "latest", "sha256-0123.sig", "%s", "latest.20261227", "20261226"]}\n' "${OLDER_TAG:-20261225}"
  exit 0
fi
[[ "${ref}" != *":${SKOPEO_FAIL_TAG:-none}" ]] || exit 1
case "${ref##*:}" in
  latest | 20261226) echo "${LATEST}" ;;
  20261225) echo "${OLDER}" ;;
  20261224) echo "${OLDEST_DIGEST}" ;;
esac
STUB

cat >"${STUB_DIR}/sudo" <<'STUB'
#!/usr/bin/env bash
exec "$@"
STUB

# `podman run` is the install: keep what it installed and what it follows.
cat >"${STUB_DIR}/podman" <<'STUB'
#!/usr/bin/env bash
printf 'podman %s\n' "$*" >>"${STUB_CALLS}"
[[ "$1" != "${PODMAN_FAIL:-none}" ]] || exit 125
[[ "$1" == "run" ]] || exit 0
follows=""
while (($# > 0)); do
  case "$1" in
    *@sha256:*) installed="${1##*@}" ;;
    --target-imgref) follows="$2" ;;
  esac
  shift
done
printf '%s' "${BOOTS_INSTEAD:-${installed}}" >"${STATE}/booted"
printf '%s' "${follows:-the installed digest}" >"${STATE}/follows"
STUB

cat >"${STUB_DIR}/truncate" <<'STUB'
#!/usr/bin/env bash
printf 'truncate %s\n' "$*" >>"${STUB_CALLS}"
STUB

# Keeps the seed's files, which quickstart.sh removes once the ISO is written.
cat >"${STUB_DIR}/xorriso" <<'STUB'
#!/usr/bin/env bash
cp -- "${!#}/user-data" "${!#}/meta-data" "${STATE}/"
: >"$4"
STUB

cat >"${STUB_DIR}/qemu-system-x86_64" <<'STUB'
#!/usr/bin/env bash
printf 'qemu %s\n' "$*" >>"${STUB_CALLS}"
printf '%s' "$$" >"${STATE}/qemu.pid"
echo "a line from QEMU"
[[ -z "${QEMU_EXITS:-}" ]] || exit 1
exec "${REAL_SLEEP}" 30
STUB

cat >"${STUB_DIR}/sleep" <<'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >>"${STUB_CALLS}"
STUB

# Runs the command the way sshd would, against the guest's commands. The first
# try finds a guest that is still booting.
cat >"${STUB_DIR}/ssh" <<'STUB'
#!/usr/bin/env bash
printf 'ssh %s\n' "$*" >>"${STUB_CALLS}"
[[ -z "${SSH_DOWN:-}" ]] || exit 255
if [[ ! -e "${STATE}/up" ]]; then
  : >"${STATE}/up"
  exit 255
fi
while [[ "$1" != *@* ]]; do shift; done
shift
PATH="${GUEST_PATH}:${PATH}" exec bash -c "$*"
STUB

# --- the guest's commands ---------------------------------------------------

cat >"${GUEST_DIR}/cat" <<'STUB'
#!/usr/bin/env bash
if [[ "$1" == "/proc/sys/kernel/random/boot_id" ]]; then
  echo "boot-$(<"${STATE}/boots")"
fi
STUB

# Takes the password from stdin and refuses one the seed did not set.
cat >"${GUEST_DIR}/sudo" <<'STUB'
#!/usr/bin/env bash
[[ "$1 $2 [$3]" == "-S -p []" ]] || exit 1
shift 3
read -r password
hash="$(sed -n "s/^    passwd: '\(.*\)'$/\1/p" "${STATE}/user-data")"
salt="${hash#\$6\$}"
[[ -n "${hash}" && "$(openssl passwd -6 -salt "${salt%%\$*}" "${password}")" == "${hash}" ]] || {
  echo "sudo: a password is required" >&2
  exit 1
}
exec "$@"
STUB

cat >"${GUEST_DIR}/bootc" <<'STUB'
#!/usr/bin/env bash
printf 'bootc %s\n' "$*" >>"${STUB_CALLS}"
case "$1" in
  --version) echo "bootc 1.17.0" ;;
  status) printf '{"status": {"booted": {"image": {"imageDigest": "%s"}}}}\n' "$(<"${STATE}/booted")" ;;
  upgrade)
    [[ -z "${UPGRADE_FAILS:-}" ]] || exit 1
    if [[ "$(<"${STATE}/follows")" == *:latest ]]; then
      printf '%s' "${LATEST}" >"${STATE}/staged"
    else
      echo "No changes"
    fi
    ;;
esac
STUB

cat >"${GUEST_DIR}/systemd-run" <<'STUB'
#!/usr/bin/env bash
printf 'systemd-run %s\n' "$*" >>"${STUB_CALLS}"
[[ -z "${NEVER_REBOOTS:-}" ]] || exit 0
[[ ! -e "${STATE}/staged" ]] || mv -- "${STATE}/staged" "${STATE}/booted"
echo 2 >"${STATE}/boots"
STUB

cat >"${GUEST_DIR}/systemctl" <<'STUB'
#!/usr/bin/env bash
case "$1" in
  is-system-running) echo running ;;
  is-active)
    if [[ "$2" == "${INACTIVE:-none}" ]]; then
      echo inactive
      exit 3
    fi
    echo active
    ;;
esac
STUB

cat >"${GUEST_DIR}/journalctl" <<'STUB'
#!/usr/bin/env bash
echo "a line from the journal"
STUB
chmod +x "${STUB_DIR}"/* "${GUEST_DIR}"/*
REAL_SLEEP="$(command -v sleep)"

# Run the script from the work directory, with a relative --work. Arguments
# before `--` are extra environment assignments; the rest go to the script.
run_upgrade() {
  local -a envs=()
  while (($# > 0)) && [[ "$1" != "--" ]]; do
    envs+=("$1")
    shift
  done
  shift
  rm -rf -- "${STATE}" "${WORK_DIR}/work" "${WORK_DIR}/upgrade-test"
  mkdir -p "${STATE}"
  echo 1 >"${STATE}/boots"
  : >"${CALLS}"
  : >"${WORK_DIR}/step-summary"
  (
    cd -- "${WORK_DIR}" &&
      env PATH="${STUB_DIR}:${PATH}" STUB_CALLS="${CALLS}" STATE="${STATE}" \
        GUEST_PATH="${GUEST_DIR}" REAL_SLEEP="${REAL_SLEEP}" OVMF_DIR="${WORK_DIR}/ovmf" \
        LATEST="${LATEST}" OLDER="${OLDER}" OLDEST_DIGEST="${OLDEST}" \
        GITHUB_STEP_SUMMARY="${WORK_DIR}/step-summary" "${envs[@]}" \
        "${BASH}" "${TESTED_SCRIPT:-${SCRIPT}}" "$@" 2>&1 </dev/null
  )
}
KDE=(--image "${REPO}:latest" --flavor kde --work work)

calls_of() {
  grep "^$1" "${CALLS}"
}

# --- arguments ----------------------------------------------------------------

output="$(run_upgrade -- --help)"
assert_equal "--help exits 0" 0 "$?"
assert_equal "--help says how to call it and what it needs" \
  "Usage: upgrade-test.sh --image REF:TAG --flavor FLAVOR [--work DIR]

Install the newest older build of REF, upgrade it to REF:TAG in a VM and check it.
FLAVOR is base, kde, xfce or gnome. DIR (default ./upgrade-test) needs room for the disk.
Needs sudo, podman, skopeo, jq, xorriso, openssl, ssh, OVMF, QEMU and /dev/kvm." "${output}"

output="$(run_upgrade -- --image)"
assert_equal "an option without its value is a usage error" 2 "$?"
assert_contains "the option missing its value is named" "${output}" "error: --image needs a value"
output="$(run_upgrade -- --bogus x)"
assert_equal "an unknown argument is a usage error" 2 "$?"
assert_contains "the unknown argument is named" "${output}" "error: unknown argument --bogus"
output="$(run_upgrade -- --flavor kde)"
assert_equal "a missing image is a usage error" 2 "$?"
assert_contains "the missing image is named" "${output}" "--image must name a tag, got ''"
output="$(run_upgrade -- --image localhost:5000/arch-bootc-kde --flavor kde)"
assert_equal "a registry port is not taken for a tag" 2 "$?"
output="$(run_upgrade -- --image "${REPO}:latest")"
assert_equal "a missing flavor is a usage error" 2 "$?"
assert_contains "the missing flavor is named" "${output}" "--flavor is required"

# --- choosing what to install -------------------------------------------------

output="$(run_upgrade SKOPEO_FAIL_TAG=latest -- --image "${REPO}:latest" --flavor kde)"
assert_equal "an image that does not resolve is a setup error" 2 "$?"
assert_contains "the image that does not resolve is named" "${output}" "could not resolve ${REPO}:latest"
check "the work directory defaults to ./upgrade-test" "$([[ -f "${WORK_DIR}/upgrade-test/checks.sh" ]] && echo 0 || echo 1)"
output="$(run_upgrade SKOPEO_FAIL_TAG=20261225 -- "${KDE[@]}")"
assert_equal "a dated tag that does not resolve is a setup error" 2 "$?"
assert_contains "the dated tag that does not resolve is named" "${output}" "could not resolve ${REPO}:20261225"

output="$(run_upgrade OLDER_TAG=20261226 OLDEST_DIGEST="${LATEST}" -- "${KDE[@]}")"
assert_equal "no older build to upgrade from fails, not passes" 2 "$?"
assert_contains "the missing older build is explained" "${output}" \
  "no dated tag of ${REPO} differs from ${REPO}:latest, so there is nothing to upgrade from"
assert_equal "nothing is installed without an older build" "" "$(calls_of 'podman ')"

output="$(run_upgrade PODMAN_FAIL=pull -- "${KDE[@]}")"
assert_equal "a failed pull is a setup error" 2 "$?"
assert_contains "the digest that could not be pulled is named" "${output}" "could not pull ${REPO}@${OLDER}"

# --- an upgrade that works ------------------------------------------------------

output="$(run_upgrade -- "${KDE[@]}")"
assert_equal "a system that upgrades passes" 0 "$?"
assert_contains "the log says what is installed and what it should become" "${output}" \
  "Installing ${REPO}@${OLDER} (20261225), to upgrade to ${LATEST}"
assert_contains "the log says what the first boot runs" "${output}" \
  "First boot: logged in as upgradetest, running ${OLDER}"
passed_line="Upgrade test passed for kde: ${OLDER} (20261225) to ${LATEST}, 5 checks passed"
assert_contains "the pass names both digests and counts kde's checks" "${output}" "${passed_line}"
assert_equal "the pass reaches the job summary" "${passed_line}" "$(cat "${WORK_DIR}/step-summary")"
assert_absent "a pass does not dump QEMU's output" "${output}" "a line from QEMU"
assert_equal "the older digest is pulled, installed with the documented flags, then removed" \
  "podman pull --quiet --retry 3 ${REPO}@${OLDER}
podman run --rm --privileged --pid=host --pull=never --security-opt label=type:unconfined_t -v /dev:/dev -v ${WORK_DIR}/work:/data ${REPO}@${OLDER} bootc install to-disk --composefs-backend --via-loopback /data/disk.img --filesystem ext4 --wipe --bootloader systemd --target-imgref ${REPO}:latest
podman rmi --force ${REPO}@${OLDER}" "$(calls_of 'podman ')"
assert_equal "the disk is a sparse file in the work directory" \
  "truncate -s 60G -- ${WORK_DIR}/work/disk.img" "$(calls_of 'truncate ')"
assert_equal "QEMU boots that disk under UEFI, with the seed and an SSH port on localhost only" \
  "qemu -machine q35,accel=kvm -cpu host -m 4G -smp 2 -drive if=pflash,unit=0,format=raw,readonly=on,file=${WORK_DIR}/ovmf/OVMF_CODE_4M.fd -drive if=pflash,unit=1,format=raw,file=${WORK_DIR}/work/vars.fd -drive if=virtio,format=raw,file=${WORK_DIR}/work/disk.img -drive media=cdrom,format=raw,readonly=on,file=${WORK_DIR}/work/seed.iso -nic user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:2222-:22 -smbios type=11,value=io.systemd.boot.kernel-cmdline-extra=console=tty0 console=ttyS0 -display none -serial file:${WORK_DIR}/work/console.log" \
  "$(calls_of 'qemu ')"
check "the UEFI variables are a copy the VM may write" "$([[ -f "${WORK_DIR}/work/vars.fd" ]] && echo 0 || echo 1)"
assert_equal "the VM is stopped at the end" "" "$(ps -o pid= -p "$(cat "${STATE}/qemu.pid")" | tr -d ' ')"
assert_equal "a guest that is still booting is tried again after ten seconds" "sleep 10" "$(calls_of 'sleep ')"
assert_equal "the reboot waits for the SSH session to end" \
  "systemd-run --on-active=2 systemctl reboot" "$(calls_of 'systemd-run ')"
assert_equal "the seed creates the admin user with this run's key" "1" \
  "$(grep -cF -- "      - $(cat "${WORK_DIR}/work/key.pub")" "${STATE}/user-data")"
assert_equal "the seed is the one quickstart writes" "local-hostname: arch-bootc-upgrade" \
  "$(grep hostname "${STATE}/meta-data")"

output="$(run_upgrade -- --image "${REPO/kde/base}:latest" --flavor base --work work)"
assert_equal "base passes without a display manager check" 0 "$?"
assert_contains "base runs its own four checks" "${output}" "4 checks passed"

# --- the fault this exists for (#889) -------------------------------------------

# The script with one line removed: a system that follows the digest it was
# installed from.
mkdir -p "${WORK_DIR}/copy/scripts"
cp -- "${REPO_ROOT}/scripts/boot-test.sh" "${REPO_ROOT}/scripts/quickstart.sh" "${WORK_DIR}/copy/scripts/"
sed '/^  --target-imgref /d' "${SCRIPT}" >"${WORK_DIR}/copy/scripts/upgrade-test.sh"
assert_absent "the copy installs without --target-imgref" \
  "$(grep -v '^#' "${WORK_DIR}/copy/scripts/upgrade-test.sh")" "--target-imgref"
output="$(TESTED_SCRIPT="${WORK_DIR}/copy/scripts/upgrade-test.sh" run_upgrade -- "${KDE[@]}")"
assert_equal "an install without --target-imgref fails" 1 "$?"
assert_contains "the failure says the system still runs the old digest" "${output}" \
  "after bootc upgrade and a reboot the system runs ${OLDER}, not ${LATEST}, which ${REPO}:latest was when this test started"

# --- other failures -------------------------------------------------------------

output="$(run_upgrade PODMAN_FAIL=run -- "${KDE[@]}")"
assert_equal "a failed install fails" 1 "$?"
assert_contains "the failed install is named" "${output}" "error: bootc install failed"

output="$(run_upgrade BOOTS_INSTEAD="${LATEST}" -- "${KDE[@]}")"
assert_equal "a first boot that already runs latest fails" 1 "$?"
assert_contains "it says the upgrade would prove nothing" "${output}" "already runs ${LATEST}, so an upgrade would prove nothing"

output="$(run_upgrade UPGRADE_FAILS=1 -- "${KDE[@]}")"
assert_equal "a failed bootc upgrade fails" 1 "$?"
assert_contains "the failed upgrade is named" "${output}" "error: bootc upgrade failed"

output="$(run_upgrade NEVER_REBOOTS=1 -- "${KDE[@]}")"
assert_equal "a system that does not come back from the reboot fails" 1 "$?"
assert_contains "the boot that never came is named" "${output}" "no login as upgradetest over SSH after the upgrade"

output="$(run_upgrade SSH_DOWN=1 -- "${KDE[@]}")"
assert_equal "a disk that never boots fails" 1 "$?"
assert_contains "the first boot is named" "${output}" "no login as upgradetest over SSH after the install"
assert_equal "the first boot gets ten minutes of tries" "60" "$(calls_of 'sleep ' | grep -c .)"
assert_contains "the failure shows QEMU's output" "${output}" "a line from QEMU"

output="$(run_upgrade QEMU_EXITS=1 SSH_DOWN=1 -- "${KDE[@]}")"
assert_equal "a QEMU that exits fails" 1 "$?"
assert_contains "the exit is reported, not a boot that timed out" "${output}" "QEMU exited before the guest answered"

output="$(run_upgrade INACTIVE=display-manager.service -- "${KDE[@]}")"
assert_equal "a failed check after the upgrade fails" 1 "$?"
assert_contains "the checks are counted" "${output}" "after the upgrade 4 of 5 checks passed"
assert_contains "the failed check is in the log" "${output}" "unit:display-manager fail inactive"
assert_equal "the guest's journal is kept on a failure" "a line from the journal" "$(cat "${WORK_DIR}/work/journal.log")"

printf '1..%d\n' "${tests_run}"
if ((failures > 0)); then
  printf 'FAILED %d of %d assertion(s)\n' "${failures}" "${tests_run}" >&2
  exit 1
fi
printf 'All %d assertion(s) passed.\n' "${tests_run}"
