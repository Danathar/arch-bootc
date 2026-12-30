# The Homebrew payload, as a named stage rather than an image reference spelled
# out in the `COPY --from=` further down. Naming it is what lets the inventory
# check before that COPY bind-mount the payload and read its file list without
# copying 154MB into the image a second time to do it. Renovate tracks a `FROM`
# with its `dockerfile` manager exactly as it tracked the `COPY --from=`
# (docs/renovate.md, "What is tracked").
FROM ghcr.io/ublue-os/brew:latest@sha256:4f76d1863640cfadda2a9ac44a7617b44df2422f68e3c2309e6b212676307ff6 AS brew

FROM docker.io/archlinux/archlinux:latest@sha256:1aed91f98fc1cbbf557306c4f796f3f034469456ba7e4fd72e6ed53f36be2073 AS base-core

# Move everything from `/var` to `/usr/lib/sysimage` so behavior around pacman remains the same on `bootc usroverlay`'d systems
RUN grep "= */var" /etc/pacman.conf | sed "/= *\/var/s/.*=// ; s/ //" | xargs -n1 sh -c 'mkdir -p "/usr/lib/sysimage/$(dirname $(echo $1 | sed "s@/var/@@"))" && mv -v "$1" "/usr/lib/sysimage/$(echo "$1" | sed "s@/var/@@")"' '' && \
    sed -i -e "/= *\/var/ s/^#//" -e "s@= */var@= /usr/lib/sysimage@g" -e "/DownloadUser/d" /etc/pacman.conf

# Remove NoExtract rules, otherwise no additional languages and help pages can be installed
# See https://gitlab.archlinux.org/archlinux/archlinux-docker/-/blob/master/pacman-conf.d-noextract.conf?ref_type=heads
RUN sed -i 's/^[[:space:]]*NoExtract/#&/' /etc/pacman.conf

# CI's remote buildah layer cache (see build.yml) keys a RUN step purely on
# its instruction text + parent layer digest -- it has no way to know Arch's
# live repositories changed underneath it. Left alone, a cache hit here would
# silently *skip* pacman -Syu entirely and ship whatever was cached, possibly
# missing days of security updates and contradicting this project's "every
# build gets today's Arch" design (see docs/renovate.md). CI passes today's
# date so this step (and everything after it in this stage, including the
# bootc-from-source compile below) misses cache once per calendar day --
# same-day reruns still benefit. That cascade is accepted deliberately: a
# stale package set is a real security concern, a once-daily bootc recompile
# is just CI minutes.
ARG PACMAN_CACHE_BUST=0

# Install core base packages from external file. glibc is explicitly listed
# alongside them (even though it is already part of the base image) because
# pacman always reinstalls an explicitly-named target even when it is already
# up to date -- this is what actually restores the language/locale files
# stripped by the NoExtract rules removed above. A plain `pacman -Syu` with
# no explicit targets does NOT do this. Naming glibc here has the same effect
# as a standalone reinstall step, so folding it into this one transaction is
# equivalent.
RUN --mount=type=cache,dst=/usr/lib/sysimage/cache/pacman \
    --mount=type=bind,source=packages-base.txt,target=/tmp/packages-base.txt \
    : "cache-bust ${PACMAN_CACHE_BUST}" && \
    pacman -Syu --noconfirm glibc $(grep -vE '^[[:space:]]*#|^[[:space:]]*$' /tmp/packages-base.txt) && \
    (pacman -Qq nano >/dev/null 2>&1 && pacman -Rns --noconfirm nano || true) && \
    pacman -S --clean --noconfirm

# https://github.com/bootc-dev/bootc/issues/1801
# BOOTC_COMMIT is the commit BOOTC_VERSION's tag currently points to, verified
# against below after the clone: a git tag is mutable, so this catches a tag
# re-point (compromised upstream credentials/CI, or an accidental
# force-push) instead of silently compiling and shipping whatever commit the
# tag resolves to at build time. Matches the pin-and-verify pattern already
# used for every `uses:` reference in .github/workflows/*.yaml. Both values
# are tracked together by the "Track bootc-dev/bootc release + pinned commit"
# customManager in renovate.json.
#
# BOOTC_COMMIT is the *peeled* commit. These are annotated tags, so
# refs/tags/vX.Y.Z is the tag object and refs/tags/vX.Y.Z^{} is the commit --
# the latter is what a `--branch <tag>` clone leaves at HEAD, and so what the
# check below compares. Resolve it with:
#   git ls-remote --tags https://github.com/bootc-dev/bootc.git 'vX.Y.Z*'
# and take the ^{} row, not the bare tag row.
ARG BOOTC_VERSION=v1.17.7
ARG BOOTC_COMMIT=27de8cf007d639078b806018288026ddb8175476
# bootc >= v1.16.11 links libselinux through the `selinux` crate
# (bootc-dev/bootc#2431), and its `selinux-sys` build script needs
# libselinux's headers and shared library. Arch's official repositories do
# not ship libselinux (only the AUR does), so it is built here from the
# SELinux userspace repository, pinned exactly like bootc above: the release
# tag in LIBSELINUX_VERSION and the peeled commit it resolved to in
# LIBSELINUX_COMMIT, checked after the clone. Resolve it with:
#   git ls-remote --tags https://github.com/SELinuxProject/selinux.git 'X.Y*'
# and take the ^{} row. Both values are tracked together by the
# "Track SELinuxProject/selinux release + pinned commit" customManager in
# renovate.json. Only libselinux's src/ and include/ are built; load_policy.c
# needs libsepol's headers (CPPFLAGS below) but dlopen()s libsepol at runtime.
# libselinux.so.1 stays in the image: the bootc binary links it dynamically.
ARG LIBSELINUX_VERSION=3.11
ARG LIBSELINUX_COMMIT=2233a23a4d4f1bf29054037babec13f30d038e65
# base-devel is deliberately NOT installed here (or in packages-base.txt).
# The `rust` package already hard-depends on gcc/lld/llvm-libs/compiler-rt,
# which is all the C toolchain `cargo build` needs for linking. The only
# other thing bootc's Makefile actually invokes beyond cargo is GNU `make`
# itself, so that's added explicitly. `elfutils` is added too so dracut
# still gets its optional binary-stripping pass (`eu-strip`) exactly as
# before; everything else base-devel would have pulled in (autoconf,
# automake, bison, gdb, libtool, texinfo, ~400 MiB total) is genuinely
# unused by this build. `clang` is the one exception to "the rust toolchain
# is enough": the `selinux-sys` crate (see libselinux above) generates its
# bindings with bindgen, which loads libclang at build time.
#
# These are removed again by name at the end of this same layer. Do NOT
# replace this with a generic `pacman -Qdtq | xargs pacman -Rns` orphan
# sweep instead of naming the packages: pacman's orphan detection (-Qdt)
# permanently excludes anything listed as another installed package's
# optional dependency, and `pacman` itself lists `base-devel` as an optdep
# ("required to use makepkg") -- an orphan-only sweep would silently leave
# a full build toolchain in the shipped image forever.
#
# Three things about the bootc install below keep daily updates small
# (issue #909). `bootc upgrade` downloads every image layer that changed.
#   - CARGO_PROFILE_RELEASE_DEBUG=false: bootc's release profile sets
#     `debug = true` because it expects RPM packaging to split the debug data
#     out. Nothing here does, and it was 409 of the 450 MB of /usr/bin/bootc.
#   - `install install-ostree-hooks`, not `install-all`: `install-all` is those
#     two targets plus /usr/bin/bootc-integration-tests, an 86 MB test program.
#   - `touch`: bootc is recompiled every day, and `install` stamps the binaries
#     with the build time. A file whose bytes are the same but whose mtime is
#     new makes a new layer, so the binaries get the time of BOOTC_COMMIT,
#     which changes only when the pin does.
RUN --mount=type=tmpfs,dst=/tmp --mount=type=tmpfs,dst=/root \
    pacman -S --needed --asdeps --noconfirm rust make go-md2man elfutils clang && \
    pacman -S --needed --noconfirm pcre2 && \
    git clone --branch "${LIBSELINUX_VERSION}" --depth 1 "https://github.com/SELinuxProject/selinux.git" /tmp/selinux && \
    selinux_head="$(git -C /tmp/selinux rev-parse HEAD)" && \
    if [ "${selinux_head}" != "${LIBSELINUX_COMMIT}" ]; then \
        printf 'selinux tag %s resolved to %s, expected %s -- refusing to build a re-pointed tag\n' \
            "${LIBSELINUX_VERSION}" "${selinux_head}" "${LIBSELINUX_COMMIT}" >&2; \
        exit 1; \
    fi && \
    make -C /tmp/selinux/libselinux/include install PREFIX=/usr && \
    make -C /tmp/selinux/libselinux/src install \
        PREFIX=/usr LIBDIR=/usr/lib SHLIBDIR=/usr/lib DISABLE_RPM=y CFLAGS="-O2 -pipe" CPPFLAGS=-I/tmp/selinux/libsepol/include \
        PCRE_MODULE=libpcre2-8 PCRE_CFLAGS="-DUSE_PCRE2 -DPCRE2_CODE_UNIT_WIDTH=8" PCRE_LDLIBS=-lpcre2-8 && \
    git clone --branch "${BOOTC_VERSION}" --depth 1 "https://github.com/bootc-dev/bootc.git" /tmp/bootc && \
    bootc_head="$(git -C /tmp/bootc rev-parse HEAD)" && \
    if [ "${bootc_head}" != "${BOOTC_COMMIT}" ]; then \
        printf 'bootc tag %s resolved to %s, expected %s -- refusing to build a re-pointed tag\n' \
            "${BOOTC_VERSION}" "${bootc_head}" "${BOOTC_COMMIT}" >&2; \
        exit 1; \
    fi && \
    CARGO_PROFILE_RELEASE_DEBUG=false make -C /tmp/bootc bin install install-ostree-hooks && \
    touch -d "@$(git -C /tmp/bootc show -s --format=%ct "${BOOTC_COMMIT}")" \
        /usr/bin/bootc /usr/bin/system-reinstall-bootc /usr/lib/bootc/initramfs-setup && \
    printf "systemdsystemconfdir=/etc/systemd/system\nsystemdsystemunitdir=/usr/lib/systemd/system\n" | tee /usr/lib/dracut/dracut.conf.d/30-bootcrew-fix-bootc-module.conf && \
    printf 'reproducible=yes\nhostonly=no\ncompress=zstd\nadd_dracutmodules+=" ostree bootc "' | tee "/usr/lib/dracut/dracut.conf.d/30-bootcrew-bootc-container-build.conf" && \
    dracut --force "$(find /usr/lib/modules -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)/initramfs.img" && \
    pacman -Rns --noconfirm rust make go-md2man elfutils clang && \
    pacman -S --clean --noconfirm

# Necessary for general behavior expected by image-based systems
RUN sed -i 's|^HOME=.*|HOME=/var/home|' "/etc/default/useradd" && \
    echo -e '\n# Source profile.d scripts for non-login shells. /etc/profile has already done\n# it for a login shell. append_path is copied from /etc/profile, which unsets it.\nif ! shopt -q login_shell; then\n  append_path () {\n    case ":$PATH:" in\n      *:"$1":*) ;;\n      *) PATH="${PATH:+$PATH:}$1" ;;\n    esac\n  }\n  for script in /etc/profile.d/*.sh; do\n    [ -r "$script" ] && . "$script"\n  done\n  unset script\n  unset -f append_path\nfi' >> /etc/bash.bashrc && \
    rm -rf /boot /home /root /usr/local /srv /opt /mnt /usr/lib/sysimage/log /usr/lib/sysimage/cache/pacman/pkg && \
    mkdir -p /sysroot /boot /usr/lib/ostree /var && \
    ln -sT sysroot/ostree /ostree && ln -sT var/roothome /root && ln -sT var/srv /srv && ln -sT var/opt /opt && ln -sT var/mnt /mnt && ln -sT var/home /home && ln -sT ../var/usrlocal /usr/local && \
    echo "$(for dir in opt home srv mnt usrlocal ; do echo "d /var/$dir 0755 root root -" ; done)" | tee -a "/usr/lib/tmpfiles.d/bootc-base-dirs.conf" && \
    printf "d /var/roothome 0700 root root -\nd /run/media 0755 root root -" | tee -a "/usr/lib/tmpfiles.d/bootc-base-dirs.conf" && \
    printf '[composefs]\nenabled = yes\n[sysroot]\nreadonly = true\n' | tee "/usr/lib/ostree/prepare-root.conf"

# Pre-seed a default timezone so systemd-firstboot's interactive "Initial
# Setup" wizard (which prompts for timezone when /etc/localtime is unset)
# doesn't block first boot on systems with no console attached (e.g. VMs
# provisioned headlessly). Users can change it afterward with
# `timedatectl set-timezone`.
RUN ln -sf /usr/share/zoneinfo/UTC /etc/localtime

# Keep small EFI System Partitions from filling with stale bootc kernel/initrd artifacts.
COPY system_files/ /

# Install this repo's cosign public key so the signature verification policy
# shipped above (system_files/etc/containers/policy.json) can check images
# published as ghcr.io/danathar/arch-bootc-<flavor>. cosign.pub is NOT
# duplicated under system_files/: it already lives at the repo root as the
# single source of truth CI signs against and that docs/ci-cd.md tells users
# to commit, so COPYing it directly here keeps one copy in sync rather than
# requiring both to be updated whenever the key rotates.
#
# Only this repo's own published repositories (one policy entry per flavor,
# ghcr.io/danathar/arch-bootc-{base,kde,xfce,gnome}) are scoped to require a
# signature -- not the whole ghcr.io/danathar account, whose other projects
# are signed with different keys or keylessly and would otherwise be refused.
# The "default" entry in policy.json stays insecureAcceptAnything so
# `bootc switch` / `podman pull` of any other image keeps working unmodified.
# Forks must regenerate their own keypair (see docs/ci-cd.md) AND edit every
# per-flavor key in both system_files/etc/containers/policy.json and
# system_files/etc/containers/registries.d/arch-bootc.yaml from
# "ghcr.io/danathar/arch-bootc-<flavor>" to their own
# "ghcr.io/<their-github-username-or-org>/<their-repo-name>-<flavor>"
# (CI already publishes there automatically; the policy files do not follow
# that automatically).
COPY cosign.pub /etc/pki/containers/arch-bootc.pub

# Default root credential, reachable ONLY from a physical console.
#
# A locked root account meant a freshly installed system had no way in at all:
# console, serial and KVM/IPMI logins were all rejected, and the desktop flavors
# boot straight to a graphical login nobody can sign into. Recovery required the
# QEMU guest agent (VMs only) or hand-editing a cloud-init seed onto the offline
# disk. Neither is something you can do at a keyboard in front of the machine.
#
# `changeme` is safe here specifically because every remote, graphical, and
# local-escalation path to root is closed, leaving only physical console
# access — the same bar as editing the disk directly:
#   - SSH:      PermitRootLogin prohibit-password, pinned below so this does
#               not silently depend on an upstream OpenSSH default.
#   - Graphical: the kde, xfce and gnome stages below each add a PAM rule
#               refusing root.
#   - su:       Arch ships /etc/pam.d/su with its pam_wheel.so line commented
#               out, so by default ANY local account — wheel or not — can
#               `su` to root with a bare password check, no console or group
#               membership required. That silently defeated the console-only
#               argument above: a non-wheel local account or a compromised
#               service could become root without ever touching a console.
#               Uncommenting Arch's own `pam_wheel.so use_uid` line restricts
#               `su` to wheel members. This doesn't weaken the intended path —
#               a wheel user already has full root via sudo, so gaining
#               nothing extra from `su` is fine — it only removes the path
#               for accounts that were never supposed to reach root at all.
#
#               Both PAM services, not just the obvious one. util-linux's su
#               authenticates a login shell against /etc/pam.d/su-l, not
#               /etc/pam.d/su -- su(1) lists it as "PAM configuration file if
#               --login is specified" -- and Arch ships that file with the
#               same line commented out. Editing only /etc/pam.d/su leaves
#               `su root` restricted and `su - root` open, which is the form
#               anyone reaching for root would use.
#
#               The result is checked rather than assumed. `sed` exits 0 when
#               it matches nothing, and Renovate automerges base-image digest
#               bumps, so an upstream change to either file's wording would
#               otherwise turn this into a silent no-op behind a green build.
#   - Console:   works — and this is the point.
#
# `passwd --expire` forces a change on that first login, so the well-known
# password cannot survive being used once.
#
# Do NOT extend this to a non-root user. Arch's sshd ships
# `PasswordAuthentication yes`, so a default *user* password WOULD be remotely
# exploitable on every published image; root is not.
RUN echo 'root:changeme' | chpasswd && \
    passwd --expire root && \
    mkdir -p /etc/ssh/sshd_config.d && \
    printf 'PermitRootLogin prohibit-password\n' > /etc/ssh/sshd_config.d/10-no-root-password.conf && \
    for pamfile in /etc/pam.d/su /etc/pam.d/su-l; do \
        sed -i 's/^#auth\s\+required\s\+pam_wheel\.so use_uid/auth            required        pam_wheel.so use_uid/' "${pamfile}" && \
        grep -Eq '^auth[[:space:]]+required[[:space:]]+pam_wheel\.so[[:space:]]+use_uid' "${pamfile}" || \
          { echo "error: pam_wheel.so use_uid is not active in ${pamfile} after the edit" >&2; exit 1; }; \
    done

# Grant sudo to whoever is placed in the wheel group — whether by the console
# bootstrap above, cloud-init, or the QEMU guest agent. This is opt-in per user,
# not a blanket grant, since only the user(s) explicitly added to wheel gain
# anything. It is how a freshly provisioned system gets an admin account that
# isn't root.
RUN mkdir -p /etc/sudoers.d && \
    echo '%wheel ALL=(ALL:ALL) ALL' > /etc/sudoers.d/10-wheel && \
    chmod 0440 /etc/sudoers.d/10-wheel && \
    visudo -cf /etc/sudoers.d/10-wheel

# Service enablement policy for this image: enablement symlinks below live
# under /usr/lib/systemd/system/<target>.wants/, not /etc/systemd/system/. In
# bootc, /etc is machine-local state that gets a three-way merge on upgrade;
# an enablement symlink dropped there at build time is really only a
# *first-boot default* that a later image update cannot reliably keep
# re-asserting once the machine's /etc has diverged (e.g. after a user or
# systemd itself touches it). A /usr symlink, by contrast, is a normal
# vendored file like any other the image ships, so it tracks the image on
# every upgrade the same way a binary or config file would.
#
# This intentionally does NOT use /usr/lib/systemd/system-preset/ +
# `systemctl preset-all`: Arch's own 90-systemd.preset ships `enable
# systemd-networkd.service` and `enable systemd-networkd-wait-online.service`,
# so running preset-all would enable the exact units this image masks below.
# Hand-placed .wants symlinks avoid that at build time. On its first boot an
# installed machine applies the presets by itself, and there
# system_files/usr/lib/systemd/system-preset/10-arch-bootc.preset avoids it.
#
# A user who wants a different choice on their own machine still can: a plain
# `systemctl disable` against one of these is a silent no-op (exit 0, /usr
# symlink untouched, unit comes back on next boot) because disable only ever
# writes to /etc, but `systemctl mask <unit>` (which always creates
# /etc/systemd/system/<unit> -> /dev/null, regardless of where the unit is
# enabled from) overrides it, and so does a local `systemctl enable`/`disable`
# pair once the user is willing to manage that unit from /etc themselves.
#
# Mask (not just disable) systemd-networkd-wait-online.service: this image
# uses NetworkManager, not systemd-networkd, so that unit can never succeed.
# It has no enablement symlink of its own — network-online.target pulls it in
# via a static dependency — so a plain `systemctl disable` is a no-op; masking
# is what actually stops it from being started at all. Left unmasked, it
# burns its full 2-minute timeout blocking network-online.target on every
# boot, delaying anything ordered after it (graphical login, cloud-init's
# network stage, etc.). This mask itself must stay in /etc, not /usr: the
# desktop stages below run their own `pacman -Syu`, and a package upgrade
# unconditionally overwrites files it owns, so a same-path mask under /usr
# would be silently restored to the real unit file the next time the systemd
# package is reinstalled or upgraded (verified). /etc is never touched by
# pacman, so it is the only location where the mask reliably survives.
# Arch's systemd package declares autovt@.service only as an Alias of
# getty@.service; it does not ship the alias file itself. `systemctl enable`
# or `preset` would materialize it, but this image deliberately avoids
# preset-all because Arch's preset would also enable the systemd-networkd
# units masked below. Vendor the alias directly so logind can start
# autovt@tty2..tty6 on demand when a user switches VTs.
#
# NetworkManager.service also names its dispatcher with `Also=`, which a
# hand-placed symlink does not follow. NetworkManager starts it over D-Bus by
# the alias name, so the alias is linked here too.
RUN mkdir -p /usr/lib/systemd/system/multi-user.target.wants && \
    ln -sf /usr/lib/systemd/system/getty@.service /usr/lib/systemd/system/autovt@.service && \
    ln -sf /usr/lib/systemd/system/NetworkManager.service /usr/lib/systemd/system/multi-user.target.wants/NetworkManager.service && \
    ln -sf /usr/lib/systemd/system/NetworkManager-dispatcher.service /usr/lib/systemd/system/dbus-org.freedesktop.nm-dispatcher.service && \
    ln -sf /usr/lib/systemd/system/firewalld.service /usr/lib/systemd/system/multi-user.target.wants/firewalld.service && \
    ln -sf /usr/lib/systemd/system/sshd.service /usr/lib/systemd/system/multi-user.target.wants/sshd.service && \
    mkdir -p /usr/lib/systemd/system/timers.target.wants && \
    ln -sf /usr/lib/systemd/system/arch-bootc-prune-esp.timer /usr/lib/systemd/system/timers.target.wants/arch-bootc-prune-esp.timer && \
    systemctl mask systemd-networkd-wait-online.service

# zram swap: the zram-generator package ships a boot-time systemd generator
# (no service to enable — it runs automatically on every boot) but no config
# of its own, so no zram device is created without one. Vendor packages are
# meant to drop their defaults in /usr/lib/systemd/zram-generator.conf.d/
# rather than the single /usr/lib/systemd/zram-generator.conf file, leaving
# /etc/systemd/zram-generator.conf.d/ free for a local admin override (see
# zram-generator.conf(5)). No fs-type/mount-point is set, so the device is
# formatted as swap (the package default).
RUN mkdir -p /usr/lib/systemd/zram-generator.conf.d && \
    printf '[zram0]\nzram-size = min(ram / 2, 4096)\ncompression-algorithm = zstd\n' | tee /usr/lib/systemd/zram-generator.conf.d/10-arch-bootc.conf

# systemd-oomd: shipped and enabled by the systemd package itself, but with
# ManagedOOMSwap=/ManagedOOMMemoryPressure= defaulting to "auto" on every
# unit, oomd never actually kills anything unless something opts a cgroup in
# with "kill" (systemd.resource-control(5)). Mirror the drop-ins the
# systemd-oomd-defaults approach uses elsewhere: -.slice (the root slice,
# systemd.slice(5)) opts the whole system in for swap-based protection, and
# user@.service opts user sessions in for memory-pressure-based protection,
# which is what actually makes oomd useful instead of a no-op.
RUN mkdir -p /usr/lib/systemd/system/-.slice.d /usr/lib/systemd/system/user@.service.d && \
    printf '[Slice]\nManagedOOMSwap=kill\n' | tee /usr/lib/systemd/system/-.slice.d/10-arch-bootc-oomd.conf && \
    printf '[Service]\nManagedOOMMemoryPressure=kill\nManagedOOMMemoryPressureLimit=50%%\n' | tee /usr/lib/systemd/system/user@.service.d/10-arch-bootc-oomd.conf && \
    mkdir -p /usr/lib/systemd/system/multi-user.target.wants /usr/lib/systemd/system/sockets.target.wants && \
    ln -sf /usr/lib/systemd/system/systemd-oomd.service /usr/lib/systemd/system/multi-user.target.wants/systemd-oomd.service && \
    ln -sf /usr/lib/systemd/system/systemd-oomd.socket /usr/lib/systemd/system/sockets.target.wants/systemd-oomd.socket

# Arch's `filesystem` package ships /etc/resolv.conf as an empty, 0700
# root-only placeholder. NetworkManager's own default is rc-manager=symlink
# (replace it with a symlink to its own correctly-permissioned stub), but
# that only kicks in for a missing or already-symlinked path -- finding a
# real pre-existing file there instead, it writes its DNS config directly
# into it, inheriting the 0700 bits rather than fixing them. systemd-resolved
# runs as the unprivileged systemd-resolve user and can never open a file
# with no group/other read bit, so it logs "Permission denied" continuously,
# every boot, for as long as the system runs.
#
# This cannot be fixed at build time. /etc/resolv.conf is a genuine bind
# mount for the duration of every RUN step (buildah's build-time DNS
# handling) -- `chmod` on it silently doesn't survive into the committed
# layer (verified: the file was stripped from the image entirely), and `mv`
# onto it fails outright with "Device or resource busy", confirming it's an
# active mountpoint, not just a managed regular file. Fix it at boot instead
# with a tmpfiles.d rule: `z` enforces mode/owner on an existing path without
# recursing, runs via systemd-tmpfiles-setup well before NetworkManager
# starts, and self-heals on every boot regardless of what created the file.
RUN printf 'z /etc/resolv.conf 0644 root root -\n' > /usr/lib/tmpfiles.d/bootc-resolv-conf-perms.conf

# qemu-guest-agent is installed via packages-base.txt. It is intentionally NOT
# symlinked into multi-user.target.wants: the package ships a udev rule
# (99-qemu-guest-agent.rules) that starts the service only when the
# org.qemu.guest_agent.0 virtio channel is present. The unit has an empty
# [Install] section and Restart=always, so force-enabling it would restart-loop
# on bare-metal hosts that have no agent channel.

# cloud-init: an easier way to bootstrap the first admin user than manually
# editing an offline disk (see README). Pin the datasource to NoCloud so it
# looks only at a local seed directory instead of spending boot time probing
# for a cloud provider's metadata service that doesn't exist here.
# cloud-init.target itself ships no [Install] section, so it must be linked
# into multi-user.target.wants directly; the five services below declare
# `WantedBy=cloud-init.target` in their own [Install] sections. This Arch
# build runs cloud-init as a single `cloud-init-main.service` daemon
# (`cloud-init --all-stages`); the four stage services are thin clients that
# trigger it over local Unix sockets, so the daemon must be enabled too or
# each stage silently no-ops (socket connection refused). As with the network
# services above, all of these enablement symlinks go into
# /usr/lib/systemd/system/ rather than /etc, so cloud-init stays enabled as a
# real image default rather than as machine-local /etc state.
RUN printf 'datasource_list: [ NoCloud ]\ngrowpart:\n  mode: "off"\nresize_rootfs: false\n' > /etc/cloud/cloud.cfg.d/99-nocloud.cfg && \
    mkdir -p /usr/lib/systemd/system/cloud-init.target.wants && \
    ln -sf /usr/lib/systemd/system/cloud-init-main.service /usr/lib/systemd/system/cloud-init.target.wants/cloud-init-main.service && \
    ln -sf /usr/lib/systemd/system/cloud-init-local.service /usr/lib/systemd/system/cloud-init.target.wants/cloud-init-local.service && \
    ln -sf /usr/lib/systemd/system/cloud-init-network.service /usr/lib/systemd/system/cloud-init.target.wants/cloud-init-network.service && \
    ln -sf /usr/lib/systemd/system/cloud-config.service /usr/lib/systemd/system/cloud-init.target.wants/cloud-config.service && \
    ln -sf /usr/lib/systemd/system/cloud-final.service /usr/lib/systemd/system/cloud-init.target.wants/cloud-final.service && \
    ln -sf /usr/lib/systemd/system/cloud-init.target /usr/lib/systemd/system/multi-user.target.wants/cloud-init.target

# https://bootc-dev.github.io/bootc/bootc-images.html#standard-metadata-for-bootc-compatible-images
LABEL containers.bootc 1

# Fail the build (rather than shipping a broken image) if any systemd
# enablement symlink created above is dangling, and verify the two unit
# files this repo ships parse correctly. Scans both /etc/systemd/system and
# /usr/lib/systemd/system since this image enables services from both trees
# (see the network/basic services comment earlier in this file for why most
# enablement lives under /usr). This same check is repeated before every
# `bootc container lint` call below (base, kde, xfce, gnome) since each stage
# adds its own enablement symlinks on top of base-core's.
RUN --mount=type=bind,source=system_files/usr/lib/systemd/system,target=/tmp/shipped-units,ro \
    dangling="$(find /etc/systemd/system /usr/lib/systemd/system -xtype l)" && \
    if [ -n "$dangling" ]; then echo "error: dangling systemd enablement symlink(s):" >&2; printf '%s\n' "$dangling" >&2; exit 1; fi && \
    units="$(find /tmp/shipped-units -maxdepth 1 -type f -printf '%f ')" && \
    systemd-analyze verify $(printf '/usr/lib/systemd/system/%s ' $units)

# Empty /var, turning each package-owned directory in it into a tmpfiles.d
# line first. bootc copies /var out of the image once, at install, and never on
# `bootc upgrade`, so anything a build leaves there is a snapshot from whichever
# build a machine was installed from. Every `pacman -S` fills it: packages own
# directories there (systemd's /var/log/journal, sudo, cups, AccountsService,
# udisks2, xkb) and pacman's hooks write caches (fontconfig, ldconfig,
# AppStream). `bootc container lint` reports what is left as var-tmpfiles.
# Deleting it all would lose the directories that nothing recreates at boot, so
# each directory no tmpfiles.d line creates becomes a `d` line with its
# build-time mode and owner, which systemd-tmpfiles applies on every boot, on
# fresh installs and existing machines alike. Only line types that create a
# path count as covering one: `z`, `h`, `a` and the like only adjust a path
# that already exists, and systemd names /var/log/journal only in those, so
# without its `d` line journald's Storage=auto falls back to the volatile
# /run/log/journal. base-core's cleanup above leaves /var alone for the same
# reason: deleting it there would drop base-core's directories before this
# step could convert them. Symlinks get the same treatment as `L` lines:
# systemd recreates /var/run and /var/lock itself, but nothing recreates the
# filesystem package's /var/mail -> spool/mail. A covered path is matched both
# resolved and as written (`realpath -ms`), since resolving turns systemd's
# `L /var/run` into /run. Files are dropped: the caches rebuild at runtime.
# Home directories and /var/tmp's contents are never package state and are
# skipped.
# The lines are printed to the build log. This runs before every lint call,
# like the /run and /tmp reset below, because each flavor installs packages.
RUN covered="$(systemd-tmpfiles --no-pager --cat-config | awk '$1 ~ /^[fFdDvqQpLcbC]/ && NF >= 2 { print $2 }' | xargs -r -d '\n' sh -c 'realpath -m -- "$@"; realpath -ms -- "$@"' sh)" && \
    lines="$(find /var -mindepth 1 \( -type d -o -type l \) \
      ! -path /var/home ! -path '/var/home/*' ! -path /var/roothome ! -path '/var/roothome/*' ! -path '/var/tmp/*' \
      | sort | while IFS= read -r path; do \
        printf '%s\n' "${covered}" | grep -qxF -- "${path}" || \
          if [ -L "${path}" ]; then printf 'L "%s" - - - - %s\n' "${path}" "$(readlink -- "${path}")"; \
          else stat -c 'd "%n" %a %U %G -' "${path}"; fi; \
      done)" && \
    if printf '%s\n' "${lines}" | grep -q ' UNKNOWN '; then echo "error: /var directory with an owner or group that has no name:" >&2; printf '%s\n' "${lines}" | grep ' UNKNOWN ' >&2; exit 1; fi && \
    if [ -n "${lines}" ]; then printf '%s\n' "${lines}" | tee -a /usr/lib/tmpfiles.d/arch-bootc-var.conf; fi && \
    find /var -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# Empty /run and /tmp before the lint. Both are tmpfs on a booted system, so
# anything the build leaves in them is hidden at boot and only adds weight to
# the image; `bootc container lint` reports it as nonempty-run-tmp. The build
# refills them in every stage: pacman's systemd-tmpfiles hook runs
# `systemd-tmpfiles --create` on each package install, and the unit-verify RUN
# above writes under /run/systemd. So this runs before every lint call, not
# once. .containerenv is the build engine's own marker, mounted into each RUN
# and never committed. `|| true` keeps a busy mount from failing the build; the
# lint on the next line still reports anything this could not remove.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv \
      -exec rm -rf {} + || true

# --fatal-warnings: a lint that only warns cannot fail the build, and one that
# warns on every build hides the next warning in a log nobody reads
# (nonempty-run-tmp and var-tmpfiles both arrived that way). runtime-deps is
# skipped because it reports exactly one missing command, chcon: Arch's
# coreutils ships none. bootc install uses chcon to relabel itself install_t
# when it runs on an SELinux host, so until an install from an SELinux-
# enforcing host has been checked by hand (issue #425), docs/installation.md
# and scripts/quickstart.sh say to install from a host without SELinux
# enforcing. Every lint call in this file carries the same flags.
RUN bootc container lint --fatal-warnings --skip runtime-deps

# Copy ublue-os/brew and enable its systemd services. `systemctl preset` has
# no way to target /usr — it always writes to /etc — so this is intentionally
# NOT converted to the /usr-based enablement policy used elsewhere in this
# file (see the network/basic services comment above); this one stays on
# /etc-based enablement.
# What that COPY lands is a whole third-party tree in this image's root, and the
# digest above makes it reproducible without making it reviewed: what a person
# sees on a Renovate bump is a 64-hex string, and reading what came with it means
# unpacking layers out of a registry by hand. The two checks after the COPY each
# read one file out of eleven -- the three shell fragments, and brew-setup.service
# -- and say nothing about the rest. A payload that added
# /etc/sudoers.d/brew, a tmpfiles.d entry, or a second unit would pass both and
# ship, and the COPY lands at this point in the file, after the root-login
# controls above, so an added file wins over them.
#
# So compare the payload's complete file list against the one somebody read.
# brew-payload.manifest at the repo root is that list, one path per line with a
# note on why each is allowed; any difference fails the build here, before the
# COPY, before the preset, and before either of the checks that act on the
# payload's contents.
#
# Paths, not hashes, deliberately: the 154MB tarball's bytes change on every
# upstream release, so a content check would fire on every bump and train people
# to wave it through. A new *path* is new surface, and that is what is worth
# stopping a build for.
#
# The walk is `! -type d` rather than a list of the types worth worrying about.
# Regular files and symlinks are all the payload ships today, but that is a
# property of one digest and this check exists because the next one is not it:
# `COPY --from=brew` carries a FIFO, a socket or a character/block device node
# into / as readily as a regular file, and an entry the walk never produces is
# not an entry the comparison can fail on -- it is a silent pass. Inverting the
# one case that genuinely is not an entry leaves no fourth type to forget.
#
# The payload is bind-mounted from the `brew` stage rather than copied, so
# reading a list of names costs the image nothing; the mount disappears with the
# step.
RUN --mount=type=bind,from=brew,source=/system_files,target=/tmp/brew-payload,ro \
    --mount=type=bind,source=brew-payload.manifest,target=/tmp/brew-payload.manifest,ro \
    scratch="$(mktemp -d)" && \
    (cd /tmp/brew-payload && find . ! -type d -printf '%P\n') | \
      LC_ALL=C sort > "${scratch}/landed" && \
    sed -e 's/#.*//' -e 's/[[:space:]]*$//' /tmp/brew-payload.manifest | \
      grep -v '^$' | LC_ALL=C sort > "${scratch}/expected" && \
    if [ "$(cat "${scratch}/landed")" != "$(cat "${scratch}/expected")" ]; then \
        echo "error: the ublue-os/brew payload no longer matches brew-payload.manifest:" >&2; \
        grep -vxF -f "${scratch}/expected" "${scratch}/landed" | sed 's/^/  added:   /' >&2 || true; \
        grep -vxF -f "${scratch}/landed" "${scratch}/expected" | sed 's/^/  missing: /' >&2 || true; \
        echo "Read every added file before listing it in brew-payload.manifest: all of it is" >&2; \
        echo "copied into / below, and then signed and published from there." >&2; \
        rm -rf "${scratch}"; \
        exit 1; \
    fi && \
    rm -rf "${scratch}"

COPY --from=brew /system_files /
RUN systemctl preset brew-setup.service brew-update.timer brew-upgrade.timer

# That /system_files carries shell integration alongside the units and the
# tarball, and none of it is guarded:
#
#   /etc/profile.d/brew.sh                        evals `brew shellenv`
#   /etc/profile.d/brew-bash-completion.sh        runs `brew completions link`,
#                                                 then sources every file in
#                                                 the prefix's
#                                                 etc/bash_completion.d
#   /usr/share/fish/vendor_conf.d/ublue-brew.fish the fish equivalent
#
# All three read /home/linuxbrew/.linuxbrew, and brew-setup.service above ends
# with `chown -R 1000:1000 /home/linuxbrew`. In root's interactive shell each
# one is therefore UID 1000 choosing what root executes, without a password and
# without a sudo record — the path this image's console-only root model exists
# to close, reached from a local session.
#
# The guarded fragments this repository ships (/etc/profile.d/homebrew.sh,
# /etc/fish/conf.d/homebrew.fish) do not displace them. The filenames differ, so
# every one of them is sourced, and /etc/profile.d is read in collation order,
# which puts brew-bash-completion.sh and brew.sh ahead of homebrew.sh. The one
# condition that could have saved it — brew.sh skipping when HOMEBREW_PREFIX is
# already set — never fires, because homebrew.sh runs afterwards and correctly
# refuses to set it for root.
#
# `brew`'s bash completion goes with brew-bash-completion.sh. Sourcing files out
# of a prefix one unprivileged account can rewrite is the vulnerability, so it
# cannot simply be kept; re-adding it behind homebrew.sh's ownership guard
# belongs in that fragment, with its own cases.
#
# The sweep is the load-bearing half. Deleting three names fixes this digest and
# says nothing about the next one, so anything under the three shell-integration
# directories that names brew, and is not one of the two guarded fragments,
# fails the build here instead of shipping.
RUN rm -f /etc/profile.d/brew.sh \
          /etc/profile.d/brew-bash-completion.sh \
          /usr/share/fish/vendor_conf.d/ublue-brew.fish && \
    unguarded="$(grep -rlI -- brew \
        /etc/profile.d /etc/fish/conf.d /usr/share/fish/vendor_conf.d 2>/dev/null | \
      grep -vxF -e /etc/profile.d/homebrew.sh -e /etc/fish/conf.d/homebrew.fish || true)" && \
    if [ -n "${unguarded}" ]; then \
        echo "error: unguarded Homebrew shell integration in the image:" >&2; \
        printf '%s\n' "${unguarded}" >&2; \
        echo "Guard it the way system_files/etc/profile.d/homebrew.sh does, or remove it." >&2; \
        exit 1; \
    fi

# How that prefix gets created is the other half of the same trust boundary.
# `brew-setup.service`, preset above, stages the payload's 154MB tarball through
# the fixed path /tmp/homebrew as root: `mkdir -p`, `tar -C`, then
# `cp -R -n /tmp/homebrew/home/linuxbrew/.linuxbrew /home/linuxbrew`, then
# `chown -R 1000:1000`. /tmp is world-writable on a booted system and `mkdir -p`
# exits 0 on an existing symlink instead of replacing it, so an account that
# creates that name first has root extract through its symlink and has its own
# extra files copied into the prefix the chown then hands to UID 1000 — the
# account docs/first-boot.md puts in wheel, and the account brew-update.timer
# runs as ten minutes after every boot. The ownership guard in
# system_files/etc/profile.d/homebrew.sh does not catch that: after the chown the
# planted files are genuinely owned by the user whose shell it is.
#
# The containment is a drop-in, system_files/usr/lib/systemd/system/
# brew-setup.service.d/10-private-tmp.conf, which arrives with the
# `COPY system_files/ /` in this stage and gives the unit a private /tmp and
# /var/tmp. A drop-in rather than a replacement unit, because restating
# upstream's ExecStart= chain would go stale the first time the pinned digest
# moves.
#
# Which is why this step is here rather than nowhere: `PrivateTmp=` contains
# staging under /tmp and /var/tmp and nothing else, and the unit is not ours to
# read at any revision — only the build sees the one that actually landed. A
# payload that stops staging there, or a payload that ships its own drop-in of
# the same name, turns the containment into decoration, and fails the build
# instead.
RUN unit=/usr/lib/systemd/system/brew-setup.service && \
    dropin=/usr/lib/systemd/system/brew-setup.service.d/10-private-tmp.conf && \
    if [ ! -f "${unit}" ]; then \
        echo "error: ${unit} is not in the brew payload; re-read the payload before" >&2; \
        echo "assuming the drop-in below still has a unit to contain." >&2; \
        exit 1; \
    fi && \
    if [ ! -f "${dropin}" ] || \
       ! grep -Eq '^[[:space:]]*PrivateTmp=yes[[:space:]]*$' "${dropin}"; then \
        echo "error: ${dropin} is missing or does not set PrivateTmp=yes, so brew-setup.service" >&2; \
        echo "stages its payload through a path any local account can claim first." >&2; \
        exit 1; \
    fi && \
    if ! grep -E '^ExecStart=' "${unit}" | \
         grep -qE '(^|[=[:space:]])/(var/)?tmp(/|[[:space:]]|$)'; then \
        echo "error: brew-setup.service no longer stages under /tmp or /var/tmp:" >&2; \
        grep -E '^ExecStart=' "${unit}" >&2; \
        echo "PrivateTmp= in ${dropin} cannot contain that. Re-read the unit, then" >&2; \
        echo "either widen the drop-in to cover the new path or remove it." >&2; \
        exit 1; \
    fi


# --- base (CLI) target ---
# No stage tags files for the CI rechunk step. chunkah reads the pacman database
# itself (it finds it through DBPath in /etc/pacman.conf) and splits the OCI
# layers per package from that. Do not add `setfattr -n user.component` back: a
# pass over every packaged file was tried, and setfattr follows symlinks, so
# tagging the `filesystem` package's /bin and /lib tagged /usr/bin and /usr/lib.
# chunkah applies a directory's tag to everything untagged below it, so bootc,
# the initramfs and other unowned files shared one layer that changed every day
# (issue #909).
FROM base-core AS base

# Same dangling-symlink + systemd-analyze verify check as base-core above,
# re-run here because this stage adds its own enablement symlinks on top of
# base-core's.
RUN --mount=type=bind,source=system_files/usr/lib/systemd/system,target=/tmp/shipped-units,ro \
    dangling="$(find /etc/systemd/system /usr/lib/systemd/system -xtype l)" && \
    if [ -n "$dangling" ]; then echo "error: dangling systemd enablement symlink(s):" >&2; printf '%s\n' "$dangling" >&2; exit 1; fi && \
    units="$(find /tmp/shipped-units -maxdepth 1 -type f -printf '%f ')" && \
    systemd-analyze verify $(printf '/usr/lib/systemd/system/%s ' $units)

# Same /var reset as base-core's. This stage installs no packages, so it finds
# /var empty today; it is repeated so that every lint call runs after it.
RUN covered="$(systemd-tmpfiles --no-pager --cat-config | awk '$1 ~ /^[fFdDvqQpLcbC]/ && NF >= 2 { print $2 }' | xargs -r -d '\n' sh -c 'realpath -m -- "$@"; realpath -ms -- "$@"' sh)" && \
    lines="$(find /var -mindepth 1 \( -type d -o -type l \) \
      ! -path /var/home ! -path '/var/home/*' ! -path /var/roothome ! -path '/var/roothome/*' ! -path '/var/tmp/*' \
      | sort | while IFS= read -r path; do \
        printf '%s\n' "${covered}" | grep -qxF -- "${path}" || \
          if [ -L "${path}" ]; then printf 'L "%s" - - - - %s\n' "${path}" "$(readlink -- "${path}")"; \
          else stat -c 'd "%n" %a %U %G -' "${path}"; fi; \
      done)" && \
    if printf '%s\n' "${lines}" | grep -q ' UNKNOWN '; then echo "error: /var directory with an owner or group that has no name:" >&2; printf '%s\n' "${lines}" | grep ' UNKNOWN ' >&2; exit 1; fi && \
    if [ -n "${lines}" ]; then printf '%s\n' "${lines}" | tee -a /usr/lib/tmpfiles.d/arch-bootc-var.conf; fi && \
    find /var -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# Same /run and /tmp reset as base-core's, re-run here because this stage
# installs packages or re-runs the unit check, and both write to /run again.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv \
      -exec rm -rf {} + || true

# Same flags as base-core's lint; the comment there says why.
RUN bootc container lint --fatal-warnings --skip runtime-deps


# --- Desktop Layer ---
FROM base-core AS kde

# Install KDE and desktop packages from external file
RUN --mount=type=cache,dst=/usr/lib/sysimage/cache/pacman \
    --mount=type=bind,source=packages-kde.txt,target=/tmp/packages-kde.txt \
    pacman -Syu --noconfirm $(grep -vE '^[[:space:]]*#|^[[:space:]]*$' /tmp/packages-kde.txt) && \
    pacman -S --clean --noconfirm

# One kernel, with the bootc initramfs, and an empty /boot. base-core runs
# dracut for the kernel it installs, and its layer is rebuilt once a day
# (PACMAN_CACHE_BUST), but the `pacman -Syu` above runs again whenever this
# stage misses the cache. If Arch shipped a new kernel after base-core was
# built, that upgrade installs it here (linux 7.2.7 -> 7.2.8 on 2026-10-01),
# and the dracut pacman hook builds its initramfs in /boot, which bootc does
# not boot from and `bootc container lint` reports as nonempty-boot. base-core
# wrote the initramfs bootc does boot from, /usr/lib/modules/<kver>/
# initramfs.img, for the old kernel only, and pacman does not remove that
# untracked file with the old kernel. So: drop a modules directory that holds
# nothing but an initramfs.img, require exactly one kernel, build its
# initramfs with base-core's dracut config if it has none, and empty /boot.
RUN for dir in /usr/lib/modules/*/; do \
        if [ ! -f "${dir}vmlinuz" ] && [ "$(ls -A "${dir}")" = initramfs.img ]; then rm -rf "${dir}"; fi; \
    done && \
    kvers="$(find /usr/lib/modules -mindepth 2 -maxdepth 2 -name vmlinuz -printf '%h\n' | xargs -r -n1 basename)" && \
    if [ "$(printf '%s\n' "${kvers}" | grep -c .)" -ne 1 ]; then \
        echo "error: expected exactly one kernel under /usr/lib/modules, found:" >&2; \
        printf '%s\n' "${kvers}" >&2; \
        exit 1; \
    fi && \
    if [ ! -f "/usr/lib/modules/${kvers}/initramfs.img" ]; then \
        dracut --force "/usr/lib/modules/${kvers}/initramfs.img" "${kvers}"; \
    fi && \
    find /boot -mindepth 1 -delete

# mariadb (KDE PIM/Akonadi) and packagekit-qt6 are installed via
# packages-kde.txt. (systemd-networkd-wait-online.service is already
# disabled in base-core.)

# Additional desktop services (enabled into /usr, not /etc — see the
# network/basic services comment above for why). cups.socket, not
# cups.service: the cups package ships cups.socket with
# `[Install] WantedBy=sockets.target`, not multi-user.target.
# avahi answers mDNS here, so systemd-resolved's own mDNS responder is turned
# off: with both running, avahi renames the machine to <name>-2.local.
RUN sed -i 's/^hosts: .*/hosts: mymachines mdns_minimal [NOTFOUND=return] resolve [!UNAVAIL=return] files myhostname dns/' /etc/nsswitch.conf && \
    mkdir -p /usr/lib/systemd/system/multi-user.target.wants /usr/lib/systemd/system/sockets.target.wants && \
    ln -sf /usr/lib/systemd/system/power-profiles-daemon.service /usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service && \
    ln -sf /usr/lib/systemd/system/bluetooth.service /usr/lib/systemd/system/multi-user.target.wants/bluetooth.service && \
    ln -sf /usr/lib/systemd/system/avahi-daemon.service /usr/lib/systemd/system/multi-user.target.wants/avahi-daemon.service && \
    mkdir -p /usr/lib/systemd/resolved.conf.d && \
    printf '[Resolve]\nMulticastDNS=no\n' > /usr/lib/systemd/resolved.conf.d/10-arch-bootc-mdns.conf && \
    ln -sf /usr/lib/systemd/system/cups.socket /usr/lib/systemd/system/sockets.target.wants/cups.socket

# Enable graphical login for KDE. default.target already resolves to
# graphical.target out of the box — that's systemd's own upstream default —
# not something this image needs to set, so the /etc/systemd/system/
# default.target symlink that used to be here has been removed as a no-op.
# plasma-login-manager's plasmalogin.service already declares
# `Alias=display-manager.service` in its own [Install] section, so the alias
# symlink below just materializes what the package itself declares.
RUN mkdir -p /usr/lib/systemd/system/graphical.target.wants && \
    ln -sf /usr/lib/systemd/system/plasmalogin.service /usr/lib/systemd/system/graphical.target.wants/plasmalogin.service && \
    ln -sf /usr/lib/systemd/system/plasmalogin.service /usr/lib/systemd/system/display-manager.service

# Refuse root at the KDE login screen. Arch's /usr/lib/pam.d/plasmalogin
# includes system-login, which accepts any account with a valid password, so
# without this line root can start a desktop session. Line 1 makes it the first
# rule, ahead of anything that could accept the login. `required`, not
# `requisite`, so a refused root looks the same as a wrong password. The grep
# fails the build if the edit did not take effect.
RUN sed -i '1i auth required pam_succeed_if.so uid ne 0 quiet_success' /usr/lib/pam.d/plasmalogin && \
    { head -n 1 /usr/lib/pam.d/plasmalogin | grep -Eq '^auth[[:space:]]+required[[:space:]]+pam_succeed_if\.so[[:space:]]+uid ne 0' || \
      { echo "error: root is not refused in /usr/lib/pam.d/plasmalogin after the edit" >&2; exit 1; }; }

# Flathub system-wide remote is now vendored (not curled at build time) as
# system_files/etc/flatpak/remotes.d/flathub.flatpakrepo, copied into every
# flavor (including the flatpak-less `base` CLI image, where it's inert) by
# the `COPY system_files/ /` in base-core.

# --- Optional AUR package layering (UNTESTED, see README "How to add your
# own packages (AUR)") ---
# `bootc` images are immutable at runtime, so any AUR package you add here
# must make no runtime writes to /usr, no assumptions about classic mutable
# /var paths, and have no interactive install/runtime requirements. Uncomment
# and adapt the block below to build one with makepkg using a temporary,
# unprivileged build user. base-devel is NOT installed by packages-base.txt
# (it was removed to keep ~400 MiB of compiler toolchain out of every
# shipped image; see the bootc-build RUN step above for why only
# `rust make go-md2man elfutils` are needed there instead). Install it here
# for the duration of the AUR build and remove it again afterward so it
# doesn't linger in this image either.
#
# RUN pacman -S --needed --noconfirm base-devel && \
#     useradd -m -u 10000 aurbuilder && \
#     echo 'aurbuilder ALL=(ALL) NOPASSWD: /usr/bin/pacman' >> /etc/sudoers.d/aurbuilder && \
#     su - aurbuilder -c ' \
#       set -e && \
#       cd /tmp && \
#       curl -fsSL -o example-pkg.tar.gz "https://aur.archlinux.org/cgit/aur.git/snapshot/example-pkg.tar.gz" && \
#       tar xf example-pkg.tar.gz && \
#       cd example-pkg && \
#       makepkg -si --noconfirm \
#     ' && \
#     rm -f /etc/sudoers.d/aurbuilder && \
#     userdel -r aurbuilder && \
#     pacman -Rns --noconfirm base-devel && \
#     pacman -S --clean --noconfirm

# Same dangling-symlink + systemd-analyze verify check as base-core above,
# re-run here because this stage adds its own enablement symlinks on top of
# base-core's.
RUN --mount=type=bind,source=system_files/usr/lib/systemd/system,target=/tmp/shipped-units,ro \
    dangling="$(find /etc/systemd/system /usr/lib/systemd/system -xtype l)" && \
    if [ -n "$dangling" ]; then echo "error: dangling systemd enablement symlink(s):" >&2; printf '%s\n' "$dangling" >&2; exit 1; fi && \
    units="$(find /tmp/shipped-units -maxdepth 1 -type f -printf '%f ')" && \
    systemd-analyze verify $(printf '/usr/lib/systemd/system/%s ' $units)

# Same /var reset as base-core's, re-run here because this stage installs
# packages, and pacman fills /var again.
RUN covered="$(systemd-tmpfiles --no-pager --cat-config | awk '$1 ~ /^[fFdDvqQpLcbC]/ && NF >= 2 { print $2 }' | xargs -r -d '\n' sh -c 'realpath -m -- "$@"; realpath -ms -- "$@"' sh)" && \
    lines="$(find /var -mindepth 1 \( -type d -o -type l \) \
      ! -path /var/home ! -path '/var/home/*' ! -path /var/roothome ! -path '/var/roothome/*' ! -path '/var/tmp/*' \
      | sort | while IFS= read -r path; do \
        printf '%s\n' "${covered}" | grep -qxF -- "${path}" || \
          if [ -L "${path}" ]; then printf 'L "%s" - - - - %s\n' "${path}" "$(readlink -- "${path}")"; \
          else stat -c 'd "%n" %a %U %G -' "${path}"; fi; \
      done)" && \
    if printf '%s\n' "${lines}" | grep -q ' UNKNOWN '; then echo "error: /var directory with an owner or group that has no name:" >&2; printf '%s\n' "${lines}" | grep ' UNKNOWN ' >&2; exit 1; fi && \
    if [ -n "${lines}" ]; then printf '%s\n' "${lines}" | tee -a /usr/lib/tmpfiles.d/arch-bootc-var.conf; fi && \
    find /var -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# Same /run and /tmp reset as base-core's, re-run here because this stage
# installs packages or re-runs the unit check, and both write to /run again.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv \
      -exec rm -rf {} + || true

# Same flags as base-core's lint; the comment there says why.
RUN bootc container lint --fatal-warnings --skip runtime-deps


# --- Desktop Layer (XFCE) ---
FROM base-core AS xfce

# Install XFCE and desktop packages from external file
RUN --mount=type=cache,dst=/usr/lib/sysimage/cache/pacman \
    --mount=type=bind,source=packages-xfce.txt,target=/tmp/packages-xfce.txt \
    pacman -Syu --noconfirm $(grep -vE '^[[:space:]]*#|^[[:space:]]*$' /tmp/packages-xfce.txt) && \
    pacman -S --clean --noconfirm

# Same kernel, initramfs and /boot step as kde's; the comment there says why.
RUN for dir in /usr/lib/modules/*/; do \
        if [ ! -f "${dir}vmlinuz" ] && [ "$(ls -A "${dir}")" = initramfs.img ]; then rm -rf "${dir}"; fi; \
    done && \
    kvers="$(find /usr/lib/modules -mindepth 2 -maxdepth 2 -name vmlinuz -printf '%h\n' | xargs -r -n1 basename)" && \
    if [ "$(printf '%s\n' "${kvers}" | grep -c .)" -ne 1 ]; then \
        echo "error: expected exactly one kernel under /usr/lib/modules, found:" >&2; \
        printf '%s\n' "${kvers}" >&2; \
        exit 1; \
    fi && \
    if [ ! -f "/usr/lib/modules/${kvers}/initramfs.img" ]; then \
        dracut --force "/usr/lib/modules/${kvers}/initramfs.img" "${kvers}"; \
    fi && \
    find /boot -mindepth 1 -delete

# (systemd-networkd-wait-online.service is already disabled in base-core.)

# Additional desktop services (enabled into /usr, not /etc — see the
# network/basic services comment above for why). cups.socket, not
# cups.service: the cups package ships cups.socket with
# `[Install] WantedBy=sockets.target`, not multi-user.target.
# avahi answers mDNS here, so systemd-resolved's own mDNS responder is turned
# off: with both running, avahi renames the machine to <name>-2.local.
RUN sed -i 's/^hosts: .*/hosts: mymachines mdns_minimal [NOTFOUND=return] resolve [!UNAVAIL=return] files myhostname dns/' /etc/nsswitch.conf && \
    mkdir -p /usr/lib/systemd/system/multi-user.target.wants /usr/lib/systemd/system/sockets.target.wants && \
    ln -sf /usr/lib/systemd/system/power-profiles-daemon.service /usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service && \
    ln -sf /usr/lib/systemd/system/bluetooth.service /usr/lib/systemd/system/multi-user.target.wants/bluetooth.service && \
    ln -sf /usr/lib/systemd/system/avahi-daemon.service /usr/lib/systemd/system/multi-user.target.wants/avahi-daemon.service && \
    mkdir -p /usr/lib/systemd/resolved.conf.d && \
    printf '[Resolve]\nMulticastDNS=no\n' > /usr/lib/systemd/resolved.conf.d/10-arch-bootc-mdns.conf && \
    ln -sf /usr/lib/systemd/system/cups.socket /usr/lib/systemd/system/sockets.target.wants/cups.socket

# Enable graphical login for XFCE via LightDM. default.target already
# resolves to graphical.target out of the box — that's systemd's own
# upstream default — not something this image needs to set, so the
# /etc/systemd/system/default.target symlink that used to be here has been
# removed as a no-op. lightdm.service already declares
# `Alias=display-manager.service` in its own [Install] section, so the alias
# symlink below just materializes what the package itself declares.
RUN mkdir -p /usr/lib/systemd/system/graphical.target.wants && \
    ln -sf /usr/lib/systemd/system/lightdm.service /usr/lib/systemd/system/graphical.target.wants/lightdm.service && \
    ln -sf /usr/lib/systemd/system/lightdm.service /usr/lib/systemd/system/display-manager.service

# Refuse root at the XFCE login screen. Arch's /etc/pam.d/lightdm
# includes system-login, which accepts any account with a valid password, so
# without this line root can start a desktop session. Line 1 makes it the first
# rule, ahead of anything that could accept the login. `required`, not
# `requisite`, so a refused root looks the same as a wrong password. The grep
# fails the build if the edit did not take effect.
RUN sed -i '1i auth required pam_succeed_if.so uid ne 0 quiet_success' /etc/pam.d/lightdm && \
    { head -n 1 /etc/pam.d/lightdm | grep -Eq '^auth[[:space:]]+required[[:space:]]+pam_succeed_if\.so[[:space:]]+uid ne 0' || \
      { echo "error: root is not refused in /etc/pam.d/lightdm after the edit" >&2; exit 1; }; }

# Flathub system-wide remote is now vendored (not curled at build time) as
# system_files/etc/flatpak/remotes.d/flathub.flatpakrepo, copied into every
# flavor (including the flatpak-less `base` CLI image, where it's inert) by
# the `COPY system_files/ /` in base-core.

# Same dangling-symlink + systemd-analyze verify check as base-core above,
# re-run here because this stage adds its own enablement symlinks on top of
# base-core's.
RUN --mount=type=bind,source=system_files/usr/lib/systemd/system,target=/tmp/shipped-units,ro \
    dangling="$(find /etc/systemd/system /usr/lib/systemd/system -xtype l)" && \
    if [ -n "$dangling" ]; then echo "error: dangling systemd enablement symlink(s):" >&2; printf '%s\n' "$dangling" >&2; exit 1; fi && \
    units="$(find /tmp/shipped-units -maxdepth 1 -type f -printf '%f ')" && \
    systemd-analyze verify $(printf '/usr/lib/systemd/system/%s ' $units)

# Same /var reset as base-core's, re-run here because this stage installs
# packages, and pacman fills /var again.
RUN covered="$(systemd-tmpfiles --no-pager --cat-config | awk '$1 ~ /^[fFdDvqQpLcbC]/ && NF >= 2 { print $2 }' | xargs -r -d '\n' sh -c 'realpath -m -- "$@"; realpath -ms -- "$@"' sh)" && \
    lines="$(find /var -mindepth 1 \( -type d -o -type l \) \
      ! -path /var/home ! -path '/var/home/*' ! -path /var/roothome ! -path '/var/roothome/*' ! -path '/var/tmp/*' \
      | sort | while IFS= read -r path; do \
        printf '%s\n' "${covered}" | grep -qxF -- "${path}" || \
          if [ -L "${path}" ]; then printf 'L "%s" - - - - %s\n' "${path}" "$(readlink -- "${path}")"; \
          else stat -c 'd "%n" %a %U %G -' "${path}"; fi; \
      done)" && \
    if printf '%s\n' "${lines}" | grep -q ' UNKNOWN '; then echo "error: /var directory with an owner or group that has no name:" >&2; printf '%s\n' "${lines}" | grep ' UNKNOWN ' >&2; exit 1; fi && \
    if [ -n "${lines}" ]; then printf '%s\n' "${lines}" | tee -a /usr/lib/tmpfiles.d/arch-bootc-var.conf; fi && \
    find /var -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# Same /run and /tmp reset as base-core's, re-run here because this stage
# installs packages or re-runs the unit check, and both write to /run again.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv \
      -exec rm -rf {} + || true

# Same flags as base-core's lint; the comment there says why.
RUN bootc container lint --fatal-warnings --skip runtime-deps


# --- Desktop Layer (GNOME) ---
FROM base-core AS gnome

# Install GNOME and desktop packages from external file. `gnome` and
# `gnome-extra` are Arch package groups, and --noconfirm takes every member.
RUN --mount=type=cache,dst=/usr/lib/sysimage/cache/pacman \
    --mount=type=bind,source=packages-gnome.txt,target=/tmp/packages-gnome.txt \
    pacman -Syu --noconfirm $(grep -vE '^[[:space:]]*#|^[[:space:]]*$' /tmp/packages-gnome.txt) && \
    pacman -S --clean --noconfirm

# Same kernel, initramfs and /boot step as kde's; the comment there says why.
RUN for dir in /usr/lib/modules/*/; do \
        if [ ! -f "${dir}vmlinuz" ] && [ "$(ls -A "${dir}")" = initramfs.img ]; then rm -rf "${dir}"; fi; \
    done && \
    kvers="$(find /usr/lib/modules -mindepth 2 -maxdepth 2 -name vmlinuz -printf '%h\n' | xargs -r -n1 basename)" && \
    if [ "$(printf '%s\n' "${kvers}" | grep -c .)" -ne 1 ]; then \
        echo "error: expected exactly one kernel under /usr/lib/modules, found:" >&2; \
        printf '%s\n' "${kvers}" >&2; \
        exit 1; \
    fi && \
    if [ ! -f "/usr/lib/modules/${kvers}/initramfs.img" ]; then \
        dracut --force "/usr/lib/modules/${kvers}/initramfs.img" "${kvers}"; \
    fi && \
    find /boot -mindepth 1 -delete

# (systemd-networkd-wait-online.service is already disabled in base-core.)

# Same desktop services as the kde stage enables; the comment there says why.
RUN sed -i 's/^hosts: .*/hosts: mymachines mdns_minimal [NOTFOUND=return] resolve [!UNAVAIL=return] files myhostname dns/' /etc/nsswitch.conf && \
    mkdir -p /usr/lib/systemd/system/multi-user.target.wants /usr/lib/systemd/system/sockets.target.wants && \
    ln -sf /usr/lib/systemd/system/power-profiles-daemon.service /usr/lib/systemd/system/multi-user.target.wants/power-profiles-daemon.service && \
    ln -sf /usr/lib/systemd/system/bluetooth.service /usr/lib/systemd/system/multi-user.target.wants/bluetooth.service && \
    ln -sf /usr/lib/systemd/system/avahi-daemon.service /usr/lib/systemd/system/multi-user.target.wants/avahi-daemon.service && \
    mkdir -p /usr/lib/systemd/resolved.conf.d && \
    printf '[Resolve]\nMulticastDNS=no\n' > /usr/lib/systemd/resolved.conf.d/10-arch-bootc-mdns.conf && \
    ln -sf /usr/lib/systemd/system/cups.socket /usr/lib/systemd/system/sockets.target.wants/cups.socket

# Enable graphical login for GNOME via GDM. gdm.service declares
# `Alias=display-manager.service` in its own [Install] section, so the alias
# symlink below just materializes what the package itself declares.
RUN mkdir -p /usr/lib/systemd/system/graphical.target.wants && \
    ln -sf /usr/lib/systemd/system/gdm.service /usr/lib/systemd/system/graphical.target.wants/gdm.service && \
    ln -sf /usr/lib/systemd/system/gdm.service /usr/lib/systemd/system/display-manager.service

# Refuse root at the GNOME login screen. GDM has one PAM file per way to log in
# (password, fingerprint, smart card, automatic login), and none of them refuses
# root, so each one gets the rule the kde and xfce stages add to their single
# file. `required`, not `requisite`, so a refused root looks the same as a wrong
# password.
#
# The rule is added to `account` as well as `auth`. A smart card names its user
# only while it authenticates, after the first `auth` rule has run; `account`
# rules run after that, on the user who is about to be logged in.
#
# gdm-launch-environment is left alone: it starts the login screen itself, no
# person logs in through it, and it already admits only GDM's own accounts.
#
# The second loop reads every other gdm-* file the package ships, not the four
# names above it. So the build fails if an edit did not take effect, and also if
# a new gdm release adds a way to log in that nothing here protects.
RUN for service in gdm-password gdm-fingerprint gdm-smartcard gdm-autologin; do \
        sed -i \
            -e '1i auth required pam_succeed_if.so uid ne 0 quiet_success' \
            -e '1i account required pam_succeed_if.so uid ne 0 quiet_success' \
            "/usr/lib/pam.d/${service}" || exit 1; \
    done && \
    for pamfile in /usr/lib/pam.d/gdm-*; do \
        if [ "${pamfile##*/}" = gdm-launch-environment ]; then continue; fi; \
        for kind in auth account; do \
            head -n 2 "${pamfile}" | grep -Eq "^${kind}[[:space:]]+required[[:space:]]+pam_succeed_if\.so[[:space:]]+uid ne 0" || \
              { echo "error: root is not refused by an ${kind} rule in ${pamfile} after the edit" >&2; exit 1; }; \
        done; \
    done

# Keep the services that share the screen or files over the network off until
# somebody turns them on. The `gnome` group brings gnome-remote-desktop,
# gnome-user-share and rygel. Their packages do not enable them today, but
# systemd enables a unit that no preset names, and Arch ships a catch-all
# `disable *` for system units only, not for user units. So both preset
# directories say it here, in files that exist in this flavor alone. The check
# after them fails the build if a package starts enabling one by itself, with an
# enablement symlink or a login autostart entry.
RUN mkdir -p /usr/lib/systemd/system-preset /usr/lib/systemd/user-preset && \
    printf 'disable %s\n' 'gnome-remote-desktop*' 'gnome-user-share*' 'rygel*' | \
      tee /usr/lib/systemd/system-preset/10-arch-bootc-gnome.preset > /usr/lib/systemd/user-preset/10-arch-bootc-gnome.preset && \
    sharing="$(find /etc/systemd /usr/lib/systemd /etc/xdg/autostart \
      \( -name 'gnome-remote-desktop*' -o -name 'gnome-user-share*' -o -name 'rygel*' \) \
      \( -path '*.wants/*' -o -path '*.requires/*' -o -path '*/autostart/*' \))" && \
    if [ -n "${sharing}" ]; then echo "error: a network sharing service is on by default:" >&2; printf '%s\n' "${sharing}" >&2; exit 1; fi

# Do not ship a braille service key that everybody can read. GNOME's screen
# reader depends on brltty, whose install script writes a random
# /etc/brlapi.key. Made during a build it is the same on every machine and
# public in the published image, so it protects nothing, and it would change
# this layer on every build. Someone with a braille display makes their own with
# `brltty-genkey` (docs/customizations.md).
RUN rm -f /etc/brlapi.key

# Flathub system-wide remote is now vendored (not curled at build time) as
# system_files/etc/flatpak/remotes.d/flathub.flatpakrepo, copied into every
# flavor (including the flatpak-less `base` CLI image, where it's inert) by
# the `COPY system_files/ /` in base-core.

# Same dangling-symlink + systemd-analyze verify check as base-core above,
# re-run here because this stage adds its own enablement symlinks on top of
# base-core's.
RUN --mount=type=bind,source=system_files/usr/lib/systemd/system,target=/tmp/shipped-units,ro \
    dangling="$(find /etc/systemd/system /usr/lib/systemd/system -xtype l)" && \
    if [ -n "$dangling" ]; then echo "error: dangling systemd enablement symlink(s):" >&2; printf '%s\n' "$dangling" >&2; exit 1; fi && \
    units="$(find /tmp/shipped-units -maxdepth 1 -type f -printf '%f ')" && \
    systemd-analyze verify $(printf '/usr/lib/systemd/system/%s ' $units)

# Same /var reset as base-core's, re-run here because this stage installs
# packages, and pacman fills /var again.
RUN covered="$(systemd-tmpfiles --no-pager --cat-config | awk '$1 ~ /^[fFdDvqQpLcbC]/ && NF >= 2 { print $2 }' | xargs -r -d '\n' sh -c 'realpath -m -- "$@"; realpath -ms -- "$@"' sh)" && \
    lines="$(find /var -mindepth 1 \( -type d -o -type l \) \
      ! -path /var/home ! -path '/var/home/*' ! -path /var/roothome ! -path '/var/roothome/*' ! -path '/var/tmp/*' \
      | sort | while IFS= read -r path; do \
        printf '%s\n' "${covered}" | grep -qxF -- "${path}" || \
          if [ -L "${path}" ]; then printf 'L "%s" - - - - %s\n' "${path}" "$(readlink -- "${path}")"; \
          else stat -c 'd "%n" %a %U %G -' "${path}"; fi; \
      done)" && \
    if printf '%s\n' "${lines}" | grep -q ' UNKNOWN '; then echo "error: /var directory with an owner or group that has no name:" >&2; printf '%s\n' "${lines}" | grep ' UNKNOWN ' >&2; exit 1; fi && \
    if [ -n "${lines}" ]; then printf '%s\n' "${lines}" | tee -a /usr/lib/tmpfiles.d/arch-bootc-var.conf; fi && \
    find /var -mindepth 1 -maxdepth 1 -exec rm -rf {} +

# Same /run and /tmp reset as base-core's, re-run here because this stage
# installs packages or re-runs the unit check, and both write to /run again.
RUN find /run /tmp -mindepth 1 -maxdepth 1 ! -name .containerenv \
      -exec rm -rf {} + || true

# Same flags as base-core's lint; the comment there says why.
RUN bootc container lint --fatal-warnings --skip runtime-deps
