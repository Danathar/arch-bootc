#!/usr/bin/env bash
set -euo pipefail

# Install an older published image to a disk file, boot it, upgrade it to the
# current one with `bootc upgrade`, reboot, and check the result.
#
# scripts/boot-test.sh boots an image from a read-only root, so it cannot see
# an installed system that is unable to update itself. For about 15 weeks
# scripts/quickstart.sh made such systems: it installed by digest and named no
# tag to follow, so `bootc upgrade` always answered that there was nothing new
# (#196, fixed in #879). This runs the whole path once.
#
#   1. Resolves the image's tag to a digest, and picks the newest YYYYMMDD tag
#      that has a different one. With none there is nothing to upgrade from,
#      and that fails: a test that did not run must not look like a pass.
#   2. Installs that older digest to a raw disk file with the flags of
#      docs/installation.md, --target-imgref included.
#   3. Boots the disk in QEMU under UEFI, with the cloud-init seed
#      scripts/quickstart.sh writes, and logs in over SSH as the admin user that
#      seed creates. So installed first boot is covered too.
#   4. Upgrades and reboots.
#   5. Checks that the running digest is the one step 1 resolved, then runs the
#      checks of scripts/boot-test.sh.
#
# Nothing is published and no credential is read. It needs root for podman, so
# it is meant for a throwaway runner (.github/workflows/boot-test.yml), not for
# a machine in use.
#
# Exit status: 0 upgraded and every check passed, 1 the install, a boot, the
# upgrade or a check failed, 2 usage error, or an image could not be resolved
# or pulled.

usage() {
  cat <<'USAGE'
Usage: upgrade-test.sh --image REF:TAG --flavor FLAVOR [--work DIR]

Install the newest older build of REF, upgrade it to REF:TAG in a VM and check it.
FLAVOR is base, kde, xfce or gnome. DIR (default ./upgrade-test) needs room for the disk.
Needs sudo, podman, skopeo, jq, xorriso, openssl, ssh, OVMF, QEMU and /dev/kvm.
USAGE
}

die() { printf 'error: %s\n' "$2" >&2; exit "$1"; }

REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
firmware="${OVMF_DIR:-/usr/share/OVMF}"
ADMIN_USER="upgradetest"
SSH_PORT=2222
# Sparse: it costs what the two deployments write, not its full size.
DISK_SIZE="60G"
# Tries at reaching a booted guest, ten seconds apart.
BOOT_TRIES=60

image=""
flavor=""
work="upgrade-test"

if [[ "${1:-}" == "--help" ]]; then
  usage
  exit 0
fi
while (($# > 0)); do
  (($# > 1)) || die 2 "$1 needs a value"
  case "$1" in
    --image) image="$2"; shift 2 ;;
    --flavor) flavor="$2"; shift 2 ;;
    --work) work="$2"; shift 2 ;;
    *) die 2 "unknown argument $1" ;;
  esac
done
[[ "${image##*/}" == *:* ]] || die 2 "--image must name a tag, got '${image}'"
repository="${image%:*}"

mkdir -p -- "${work}"
work="$(cd -- "${work}" && pwd)"
# Refuses an unknown flavor, so nothing below has to.
"${REPO_ROOT}/scripts/boot-test.sh" --image "${image}" --flavor "${flavor}" --print-checks >"${work}/checks.sh"

digest_of() { skopeo inspect --no-tags --retry-times 3 --format '{{.Digest}}' "docker://$1"; }

latest="$(digest_of "${image}")" || die 2 "could not resolve ${image}"
old=""
while read -r tag; do
  digest="$(digest_of "${repository}:${tag}")" || die 2 "could not resolve ${repository}:${tag}"
  if [[ "${digest}" != "${latest}" ]]; then
    old="${digest}"
    break
  fi
done < <(skopeo list-tags --retry-times 3 "docker://${repository}" |
  jq -r '.Tags[] | select(test("^[0-9]{8}$"))' | sort -r)
[[ -n "${old}" ]] || die 2 "no dated tag of ${repository} differs from ${image}, so there is nothing to upgrade from"
echo "Installing ${repository}@${old} (${tag}), to upgrade to ${latest}"

sudo podman pull --quiet --retry 3 "${repository}@${old}" || die 2 "could not pull ${repository}@${old}"

# The install of docs/installation.md. tests/check-invariants.sh fails if the
# flags differ. Without --target-imgref the system follows the digest it was
# installed from, and step 5 fails.
truncate -s "${DISK_SIZE}" -- "${work}/disk.img"
sudo podman run --rm --privileged --pid=host --pull=never \
  --security-opt label=type:unconfined_t \
  -v /dev:/dev \
  -v "${work}:/data" \
  "${repository}@${old}" \
  bootc install to-disk --composefs-backend --via-loopback /data/disk.img \
  --filesystem ext4 --wipe --bootloader systemd \
  --target-imgref "${image}" \
  || die 1 "bootc install failed"
# The disk holds its own copy now, and the upgrade needs the room.
sudo podman rmi --force "${repository}@${old}"

# A password and key for this run only, in the seed quickstart writes. sudo in
# the image asks wheel members for a password.
password="$(openssl rand -hex 16)"
ssh-keygen -q -t ed25519 -N '' -f "${work}/key"
(
  # shellcheck source=/dev/null
  source "${REPO_ROOT}/scripts/quickstart.sh"
  # shellcheck disable=SC2034 # read by make_seed_iso
  VM_HOSTNAME="arch-bootc-upgrade" ISO_TOOL="xorriso"
  make_seed_iso "${work}" "${ADMIN_USER}" "$(openssl passwd -6 "${password}")" "$(<"${work}/key.pub")" "${work}/seed.iso"
)

guest() {
  # shellcheck disable=SC2029 # the command is meant to expand here
  ssh -i "${work}/key" -p "${SSH_PORT}" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=10 -o ServerAliveInterval=15 "${ADMIN_USER}@127.0.0.1" "$@"
}
guest_sudo() { guest "sudo -S -p '' $1" <<<"${password}"; }

# The installed kernel command line names no serial port. systemd-boot adds the
# one passed through SMBIOS, for these boots only, so a system that never
# answers SSH still leaves a console log.
cp -- "${firmware}/OVMF_VARS_4M.fd" "${work}/vars.fd"
qemu-system-x86_64 -machine q35,accel=kvm -cpu host -m 4G -smp 2 \
  -drive "if=pflash,unit=0,format=raw,readonly=on,file=${firmware}/OVMF_CODE_4M.fd" \
  -drive "if=pflash,unit=1,format=raw,file=${work}/vars.fd" \
  -drive "if=virtio,format=raw,file=${work}/disk.img" \
  -drive "media=cdrom,format=raw,readonly=on,file=${work}/seed.iso" \
  -nic "user,model=virtio-net-pci,hostfwd=tcp:127.0.0.1:${SSH_PORT}-:22" \
  -smbios "type=11,value=io.systemd.boot.kernel-cmdline-extra=console=tty0 console=ttyS0" \
  -display none -serial "file:${work}/console.log" >"${work}/qemu.log" 2>&1 </dev/null &
vm=$!

finish() {
  local status=$?
  set +e
  if ((status != 0)); then
    guest_sudo 'journalctl --no-pager' >"${work}/journal.log" 2>&1
    tail -n 40 -- "${work}/qemu.log" "${work}/console.log" >&2
  fi
  kill "${vm}" 2>/dev/null; wait "${vm}" 2>/dev/null
}
trap finish EXIT

# Wait for a boot other than the one named in $1, and leave its ID in boot_id.
wait_for_boot() {
  local try id
  for ((try = 0; try < BOOT_TRIES; try++)); do
    kill -0 "${vm}" 2>/dev/null || die 1 "QEMU exited before the guest answered"
    id="$(guest cat /proc/sys/kernel/random/boot_id 2>/dev/null </dev/null)" || id=""
    if [[ -n "${id}" && "${id}" != "$1" ]]; then
      boot_id="${id}"
      return 0
    fi
    sleep 10
  done
  die 1 "no login as ${ADMIN_USER} over SSH after $2"
}

booted_digest() {
  guest_sudo 'bootc status --format=json --format-version=1' | jq -r '.status.booted.image.imageDigest'
}

wait_for_boot "" "the install"
before="$(booted_digest)"
echo "First boot: logged in as ${ADMIN_USER}, running ${before}"
[[ "${before}" != "${latest}" ]] || die 1 "the installed system already runs ${latest}, so an upgrade would prove nothing"

guest_sudo 'bootc upgrade' || die 1 "bootc upgrade failed"
# Two seconds later, so this SSH session ends before the network does.
guest_sudo 'systemd-run --on-active=2 systemctl reboot'
wait_for_boot "${boot_id}" "the upgrade"
after="$(booted_digest)"
[[ "${after}" == "${latest}" ]] || die 1 "after bootc upgrade and a reboot the system runs ${after}, not ${latest}, which ${image} was when this test started"

guest bash -s <"${work}/checks.sh" | tee "${work}/checks.log" || die 1 "the checks did not finish after the upgrade"
expected="$(awk '/^echo "ARCH-BOOTC-BOOT-CHECK / { n++ } END { print n + 0 }' "${work}/checks.sh")"
passed="$(awk '/ARCH-BOOTC-BOOT-CHECK [^ ]+ pass/ { n++ } END { print n + 0 }' "${work}/checks.log")"
((expected > 0 && passed == expected)) || die 1 "after the upgrade ${passed} of ${expected} checks passed"

echo "Upgrade test passed for ${flavor}: ${old} (${tag}) to ${latest}, ${passed} checks passed" |
  tee -a "${GITHUB_STEP_SUMMARY:-/dev/null}"
