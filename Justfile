image_name := env("BUILD_IMAGE_NAME", "arch-bootc")
image_tag := env("BUILD_IMAGE_TAG", "latest")
base_dir := env("BUILD_BASE_DIR", ".")
filesystem := env("BUILD_FILESYSTEM", "ext4")
selinux := env("BUILD_SELINUX", `[ -e /sys/fs/selinux/enforce ] && echo true || echo false`)
# Apparent size of the raw disk `generate-bootable-image` installs into. The
# file is sparse, so this reserves nothing up front -- it only sets how large
# the disk (and therefore the root filesystem bootc creates on it) appears to
# the guest. 100G matches docs/installation.md and the `arch-bootc-100g.qcow2`
# name used from there on.
disk_size := env("BUILD_DISK_SIZE", "100G")
# Which locally-built image `bootc`/`generate-bootable-image` should target.
# `kde` matches build-containerfile's default (unsuffixed) tag, kept as the
# default so existing workflows are unaffected. `base`/`xfce`/`gnome` match
# build-base/build-xfce/build-gnome's `-base`/`-xfce`/`-gnome` suffixed tags.
flavor := env("BUILD_FLAVOR", "kde")

options := if selinux == "true" { "-v /var/lib/containers:/var/lib/containers:Z -v /etc/containers:/etc/containers:Z -v /sys/fs/selinux:/sys/fs/selinux --security-opt label=type:unconfined_t" } else { "-v /var/lib/containers:/var/lib/containers -v /etc/containers:/etc/containers" }
container_runtime := env("CONTAINER_RUNTIME", `command -v podman >/dev/null 2>&1 && echo podman || echo docker`)
image_ref := if flavor == "kde" { image_name + ":" + image_tag } else { image_name + "-" + flavor + ":" + image_tag }

# This is the one place that knows how a flavor maps to its image tag suffix
# (kde is unsuffixed for backwards compatibility; the others get a
# `-base`/`-xfce`/`-gnome` suffix). build-containerfile/build-base/
# build-xfce/build-gnome below are kept only as stable entry points for docs
# and muscle memory, and just forward into this recipe.
#
# Build a single flavor locally. FLAVOR must match a Containerfile target: kde, base, xfce, or gnome.
build-flavor flavor $image_name=image_name:
    sudo {{container_runtime}} build --security-opt label=disable --target "{{flavor}}" -f Containerfile -t "${image_name}{{ if flavor == "kde" { "" } else { "-" + flavor } }}:{{image_tag}}" .

# Referenced by name in docs/installation.md, docs/customizations.md, and
# this Justfile's own `bootc` recipe below -- kept working even though
# build-flavor is now the single source of truth for how a flavor is built.
#
# Backwards-compatible alias for build-flavor kde.
build-containerfile image_name=image_name: (build-flavor "kde" image_name)

# Backwards-compatible alias for build-flavor base.
build-base image_name=image_name: (build-flavor "base" image_name)

# Backwards-compatible alias for build-flavor xfce.
build-xfce image_name=image_name: (build-flavor "xfce" image_name)

# Alias for build-flavor gnome.
build-gnome image_name=image_name: (build-flavor "gnome" image_name)

bootc *ARGS:
    #!/usr/bin/env bash
    set -euo pipefail
    if ! sudo {{container_runtime}} image exists "{{image_ref}}"; then
        echo "error: image '{{image_ref}}' not found locally." >&2
        echo "Build it first (just build-containerfile / just build-base / just build-xfce / just build-gnome)," >&2
        echo "or set BUILD_FLAVOR (kde/base/xfce/gnome) to match what you already built." >&2
        exit 1
    fi
    sudo {{container_runtime}} run \
        --rm --privileged --pid=host \
        -it \
        {{options}} \
        -v /dev:/dev \
        -e RUST_LOG=debug \
        -v "{{base_dir}}:/data" \
        "{{image_ref}}" bootc {{ARGS}}

# Runs the whole sequence (sparse disk, bootc install, qcow2 convert,
# cloud-init seed, virt-install) that docs/installation.md +
# docs/vm-workflow.md + docs/first-boot.md otherwise walk through by hand.
# The cloud-init seed is what removes the first-boot console step: the admin
# user already exists when the VM comes up.
#
# just --list shows only the LAST comment line, so keep the summary here:
# Guided install to a VM or bare metal. Add --dry-run to print mutations after read-only validation.
quickstart *ARGS:
    ./scripts/quickstart.sh {{ARGS}}

generate-bootable-image $base_dir=base_dir $filesystem=filesystem $disk_size=disk_size:
    #!/usr/bin/env bash
    set -euo pipefail
    # podman reads `-v out:/data` as a volume named "out", not the folder ./out,
    # so a relative folder needs "./". The install step also pastes the folder
    # into a quoted shell string, where " $ ` and \ would name a different one,
    # and that install wipes what it finds. Refuse those and an empty name.
    case "${base_dir}" in
        "" | *[\"\$\`\\]*)
            echo "error: unusable disk image folder: '${base_dir}'" >&2
            exit 1
            ;;
        /* | . | .. | ./* | ../*) ;;
        *) base_dir="./${base_dir}" ;;
    esac
    # truncate, not fallocate: this must stay sparse. fallocate reserves every
    # byte on the host up front, so the file costs its full size the moment it
    # is created; truncate leaves a hole and only consumes what the install
    # actually writes. docs/installation.md creates the file this way too, so
    # running that flow or this recipe standalone behaves identically.
    if [ ! -e "${base_dir}/bootable.img" ] ; then
        truncate -s "${disk_size}" "${base_dir}/bootable.img"
    fi
    just base_dir="${base_dir}" bootc install to-disk --composefs-backend --via-loopback /data/bootable.img --filesystem "${filesystem}" --wipe --bootloader systemd

# Plain bash tests under tests/. They need no root, no container runtime and no
# network, so they run anywhere `just lint` does -- unlike the VM procedure in
# CLAUDE.md, which is the only other way these scripts get exercised.
#
# Run the shell tests, enforce per-script coverage floors, and assert the
# repository invariants. check-invariants.sh is static and reads only the
# checked-out tree, so it costs nothing to run alongside the suite -- and it is
# the only check that notices an invariant AGENTS.md calls load-bearing having
# quietly stopped being true.
#
# Run the shell tests, the coverage floors, and the repository invariant checks.
test:
    ./tests/check-coverage.sh
    ./tests/check-invariants.sh

# The unit files reference paths (ExecStart=/usr/libexec/arch-bootc-prune-esp,
# plus standard systemd targets like multi-user.target/timers.target) that
# don't exist as such on an arbitrary dev host, so verify runs inside a
# disposable container built from the same Arch base image with
# system_files/ overlaid on top -- matching how they're actually laid out at
# runtime -- rather than against the host's own systemd install.
#
# Static checks: shellcheck on system_files scripts, systemd-analyze verify on the unit files.
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    echo "==> shellcheck"
    if ! command -v shellcheck >/dev/null 2>&1; then
        echo "error: shellcheck not found on PATH." >&2
        echo "Install it (e.g. 'sudo pacman -S shellcheck', 'apt install shellcheck'," >&2
        echo "or 'brew install shellcheck') and re-run 'just lint'." >&2
        exit 1
    fi
    shellcheck system_files/usr/bin/ostree-pkg-diff system_files/usr/libexec/arch-bootc-prune-esp scripts/quickstart.sh scripts/pr-review-state.sh scripts/prune-package-versions.sh scripts/boot-test.sh scripts/upgrade-test.sh tests/run-tests.sh tests/check-coverage.sh tests/check-invariants.sh .claude/hooks/gate-git-diff.sh tests/tune-coverage.sh tests/mutation-check.sh tests/test-gate-git-diff.sh tests/test-gate-rows.sh tests/test-prune-esp.sh tests/test-agent-audit.sh tests/test-auto-issues.sh tests/test-boot-test.sh tests/test-claude-settings-git.sh tests/test-homebrew-profile.sh tests/test-homebrew-shell-integration.sh tests/test-mutation-check.sh tests/test-nightly-compliance.sh tests/test-ostree-pkg-diff.sh tests/test-ostree-pkg-diff-db.sh tests/test-pr-review-state.sh tests/test-prune-package-versions.sh tests/test-quickstart-baremetal.sh tests/test-upgrade-test.sh tests/e2e/test-quickstart-dry-run.sh
    # homebrew.sh is sourced by /etc/profile.d, not executed directly, so it
    # has no shebang of its own -- tell shellcheck what to assume.
    shellcheck --shell=bash system_files/etc/profile.d/homebrew.sh

    echo "==> systemd-analyze verify"
    lint_tag="arch-bootc-lint-systemd-$$"
    printf 'FROM docker.io/archlinux/archlinux:latest\nCOPY system_files/ /\nRUN systemd-analyze verify /usr/lib/systemd/system/arch-bootc-prune-esp.service /usr/lib/systemd/system/arch-bootc-prune-esp.timer\n' \
        | sudo {{container_runtime}} build -q -t "${lint_tag}" -f - .
    sudo {{container_runtime}} rmi "${lint_tag}" >/dev/null
