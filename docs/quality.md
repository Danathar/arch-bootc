# Quality signals

Every automated signal this repository produces, what each one actually proves,
and where to look at it. The point of writing it down is the second column: a
green check here means something specific and narrower than "it works."

## The dashboard

There is no separate dashboard service. The signals live where they are
produced:

| Signal | Where to see it | Runs on |
| --- | --- | --- |
| Shell tests + coverage floors | `test` job, build workflow; `test` job, `Shell tests for documentation changes` workflow | PRs and pushes to `main` that touch code, plus a daily schedule; PRs that touch Markdown or `docs/` |
| ShellCheck | `lint` job, build workflow; `test` job, build workflow; `test` job, `Shell tests for documentation changes` workflow | PRs and pushes to `main` that touch code, plus a daily schedule; PRs that touch Markdown or `docs/` |
| Four-flavor image build | `build_push` job, build workflow | Same |
| `bootc container lint`, `systemd-analyze verify`, dangling-symlink check | Inside the build, per flavor | Same |
| Workflow static analysis (zizmor) | `Lint workflows` workflow | Any change under `.github/workflows/**` |
| Image signature (cosign) | `Sign container image` step | Pushes to `main` only |
| Repository invariants | `Assert repository invariants` step, build workflow; `invariants` job, nightly workflow | Same as the tests, plus nightly |
| bootc and libselinux tags still resolve to their pinned commits | `bootc-pin` job, nightly workflow | Nightly |
| Published image signature verifies against `cosign.pub` | `signatures` job, nightly workflow | Nightly, per flavor |
| Dependency freshness | Renovate PRs | Continuously |
| Thread-aware review state | `./scripts/pr-review-state.sh` | On demand; embedded in the `ai-fix-requested` work order |
| Agent pull requests leave their record (signature line, sign-off) | `Audit merged agent pull requests` step, `Agent audit trail` workflow | Monthly; on demand |
| An open agent pull request carries its signature line (advisory) | `Look for the signature line in the description` step, `Agent PR signature` workflow | Agent pull requests: opened, reopened, pushed to |
| Path labels (incl. `documentation`, which marks a PR no build ran on) | Labels on the PR | Pull requests from this repository |

```bash
gh run list --branch main --limit 10
gh run view <run-id>
```

**"that touch code" is load-bearing.** The build workflow sets
`paths-ignore: ["**/*.md", "docs/**"]`, so a change touching only Markdown or
`docs/` gets no build. It still gets ShellCheck, the shell tests and the
repository invariants: `docs-tests.yml` runs the build workflow's `test` job on
every pull request that touches those paths, which includes every one the build
skips, because the ruleset on `main` requires `Shell tests and coverage` on
every pull request ([branch-protection.md](branch-protection.md)). A
documentation PR therefore shows one check. A PR showing none has not been
validated, and cannot merge. Only the daily schedule and the next code change
will build those paths again.

A push to `main` skips more, because a push publishes: a merge that changes only
tests, agent settings or repository settings starts no build. Its pull request
was already tested on current `main`, and the daily run tests `main` again.

The README badge tracks the build workflow on `main`.

## What each signal proves

**Shell tests and the coverage gate.** `./tests/check-coverage.sh` runs the
suite under Bash xtrace and fails if any shipped script drops below its minimum
unique traced-line count in `.coverage-thresholds.json`. Floors are per script
on purpose: strong coverage of one helper cannot mask another script
disappearing from the suite entirely. The gate also fails when a new executable
Bash entry point under `scripts/` or the shipped `usr/bin` / `usr/libexec` paths
has no floor, so the manifest cannot silently fall behind the image.

It proves the covered lines execute and assert correctly. It does not prove the
uncovered ones do anything; the percentages printed alongside each floor are
context, not a target.

**Tuning the floors.** `./tests/tune-coverage.sh` compares each floor against
what the suite actually reaches and reports which could be raised; `--apply`
writes them. Pass each interpreter you want observed and it writes the
*minimum* across all of them:

```bash
./tests/tune-coverage.sh                                    # report only
./tests/tune-coverage.sh --bash /usr/bin/bash --bash /opt/bash-5.2 --apply
```

That is the whole reason it exists. The calibration rule below — a floor is the
lowest count across supported Bash versions, never the highest one CI happens
to produce — lived only in prose, which means it held only as long as everyone
remembered it. Here it is mechanical, and mechanical means enforced:
**`--apply` is refused unless every version in the policy's `supportedBash`
list has been observed.** Raising a floor to 44 from a 5.2 host alone would
leave every 5.3 environment failing a gate that nothing is wrong with, which is
the exact mistake the rule exists to prevent — so the tool will not let you make
it. Reporting is not gated, because it changes nothing.

**It raises and never lowers,** and the asymmetry is deliberate rather than
cautious. The evidence for raising a floor is complete: the suite demonstrably
reached that many lines. The evidence for lowering one is an absence, and a lost
test and a Bash-version trace difference are indistinguishable from the count
alone — only assertion totals separate them. So a floor above what the suite
reaches is reported as a regression and left alone, with a pointer at what to
compare. The policy, and the reasoning for each knob, is in
[.github/auto-qa-tuning.json](../.github/auto-qa-tuning.json).

Nothing runs it on a schedule. It is operator-run and edits one local file: a
bot that adjusted the quality gate on its own would be automating exactly the
decision the gate exists to force.

*Known sharp edge:* traced-line counts are bash-version sensitive. Identical
code traces 117 lines of `ostree-pkg-diff` under bash 5.2.21 and 116 under
5.3.9, so a floor calibrated to one environment fails in the other for no real
reason.
Floors are therefore set to the lowest count across supported bash versions, not
the highest one CI happens to produce. If a floor fails locally by a line or two
and you did not touch the script, check the Bash version the report names
before assuming a regression. Assertion totals are the first thing to compare --
a lower total is unambiguously a lost test -- but identical totals do not by
themselves prove the shortfall is a trace difference, since a change can stop
exercising a branch without changing how many assertions run. Running the same
revision under both Bash versions is what actually settles it; see
[ci-cd.md](ci-cd.md).

**ShellCheck.** Catches quoting, word-splitting, and unset-variable classes in
the shipped scripts and the test scripts alike — the tests are held to the same
bar as the code they cover. Both the `Justfile` `lint` recipe and the CI step
list files explicitly, and **the two lists are maintained by hand**, so a new
test file escapes linting until you add it to both. The CI step is written out
three times (the `lint` and `test` jobs in `build.yml`, and `test` in
`docs-tests.yml`), so that the required check runs it too, and
`tests/check-invariants.sh` fails if the copies differ. That is not hypothetical:
`tests/test-ostree-pkg-diff-db.sh` reached `main` in the `Justfile` list but not
the CI one, and went ungated in CI until it was noticed in review.

**The test manifest.** `tests/run-tests.sh` finds its test files by glob, and
`.claude/settings.json` allow-lists `./tests/run-tests.sh` and `just test`
without a prompt. Writing one file into `tests/` was therefore enough to execute
anything that file's `deny` and `ask` arrays exist to gate — the `podman` and
`buildah` prune and remove set, the `virsh … destroy`/`undefine`/`pool-delete`/
`vol-wipe` set, `git reset --hard`, `git clean`, `git push --force`, `sudo`,
`gh pr merge` — with no confirmation, through a command marked safe in the same
file. `tests/test-manifest` is what the glob is checked against: the run refuses
to start when the two disagree in either direction, and
`tests/check-invariants.sh` fails on the same mismatch statically, before
anything in `tests/` is executed.

It is not a sandbox and does not claim to be. Whoever can write a test file can
write a line in the manifest too. What it removes is the silent case — adding to
what an allow-listed command runs is now an edit to a committed list, visible in
`git diff` and gated in CI, rather than a file appearing in a directory nothing
reads. The manifest is only ever compared as text; the glob's own results are
what execute, so a line in it cannot become a command.

**The four-flavor build.** `base`, `kde`, `xfce`, and `gnome` each build from the
`Containerfile`, and each re-runs `bootc container lint`, `systemd-analyze
verify` on the shipped units, and a dangling-symlink check. A successful build
therefore carries real signal beyond "the syntax parsed."

**Every build boots the image it built.** After the build, each flavor starts
once in a VM on the runner and is checked over SSH, with the same script and
checks as the daily boot test below. On a pull request a failure turns the
build red; on `main` it stops the job before the push, so `latest` stays on the
last image that booted ([ci-cd.md](ci-cd.md#boot-test)).

A green build therefore proves the image **builds and boots**. It does not
prove that an installed system's first boot succeeds, that logins at the console
or login screen behave, or that `bootc upgrade` works from a previously
deployed version. PR builds additionally
skip the rechunk, push, sign, signature-verify and move-`latest` steps, so a
green PR check exercises less than a push to `main` does.

**The daily boot test.** `.github/workflows/boot-test.yml` boots each flavor's
published `:latest` in a VM once a day, after it is published, and checks over
SSH that boot finished, NetworkManager and firewalld are active, the display
manager is active on kde, xfce and gnome, and `bootc` runs
([ci-cd.md](ci-cd.md#boot-test)). It covers what the boot in the build cannot:
the rechunked image, as users pull it. It gates nothing. Both boot ephemerally
rather than from an installed disk, and neither exercises first-boot setup or
`bootc upgrade`.

**The daily upgrade test.** The `upgrade` job in the same workflow installs an
older published build of each flavor to a disk file, boots it, logs in as a
user its cloud-init seed created, runs `bootc upgrade`, reboots, and checks
that the system runs the `:latest` it resolved at the start
([ci-cd.md](ci-cd.md#boot-test)). Its daily runs have passed for
base, kde and xfce; gnome has had none yet. It gates nothing; see the gap below.

**The bare-metal guard tests.** `tests/test-quickstart-baremetal.sh` covers the
four functions in `scripts/quickstart.sh` whose only job is to refuse an install
that would destroy the machine running it — a partition instead of a whole disk,
a disk backing `/` or `/boot`, a disk with anything mounted, a disk carrying
ZFS/LVM/RAID/LUKS signatures, and a target whose path or identity changed while
the operator was reading the confirmation.

They are worth more than the line count suggests, because **a guard that stops
nothing still exits 0 and prints a plausible transcript** — the happy-path dry
run cannot tell a working refusal from a deleted one. Neutering the
self-destruction check turns exactly three assertions red.

Reaching them needed a sourcing guard at the bottom of `quickstart.sh`
(`[ "${BASH_SOURCE[0]}" = "${0}" ]`), because `validate_baremetal_target`'s
first statement is `[ -b ]`, which no `PATH` stub can satisfy and which needs
`CAP_MKNOD` to fake. The tests answer it with a block device that already
exists on the host, used purely as a token: every command run against it is
stubbed, and none of these functions writes anything. If no block device is
found the file **fails** rather than skipping — an absent check is not a passed
one.

**The invariant checks.** `./tests/check-invariants.sh` asserts, statically over
the checked-out tree, that the properties `AGENTS.md` calls load-bearing are
still where they are supposed to be: the root-login controls, the signature
chain (including that `policy.json`'s `keyPath` still matches where the
`Containerfile` copies `cosign.pub`), the vendored Flathub remote — whose
inline `GPGKey=` is decoded and fingerprinted rather than grepped for, so a
substituted key fails the check instead of keeping the file's shape — the
`bootc` tag-and-commit pin and its
hard failure on a mismatch, `PACMAN_CACHE_BUST` still preceding the first
`pacman -Syu`, the absence of third-party package sources, the systemd
enablement layout, SHA-pinned actions with `persist-credentials: false` and
`timeout-minutes`, each job's token permissions matching
`.github/policies/workflow-permissions.json`, and — the one that had already
gone wrong — that every shell file appears in **both** hand-maintained
ShellCheck lists. It also pins the `.claude/settings.json` entries the
`PreToolUse` hook is built on — `Bash(git diff*)`, `Bash(git log*)` and
`Bash(git show*)` allowed, `Read(./cosign.key)` and `Read(./.env)` denied, no
prefix rule pretending to gate `--no-index` or `--output` — and that
`.claude/hooks/gate-git-diff.sh` exists and is executable. Running the hook is
not static work, so it happens in
`tests/test-gate-git-diff.sh` instead, under `run-tests.sh`: the hook is
extracted with `jq` and executed rather than grepped for, since a hook asserted
by grep is a hook asserted by its own comment. That file checks that the gate
keeps an allow-listed `git diff` from reading, as a plain file, what the
`Read(...)` deny rules name — and from *writing*, via `--output=FILE`, over any
path this uid can reach, which is the same command family's other half and
reaches `git log` and `git show` too. Each refusal is asserted against a
demonstrated exposure in a throwaway fixture, and each rule of the hook is
mutation-tested: disabled in a temporary copy, and a corpus row shown to stop
being refused. Because it runs under `run-tests.sh`, the hook's lines are
traced by the coverage gate and have a floor in `.coverage-thresholds.json`.

It exists because a build proves the image *builds*, and an image that has
quietly lost `pam_wheel.so use_uid` builds perfectly well. It runs in the build
workflow's `test` job on every code change and again nightly.

Two design points are worth knowing, because both were mistakes first:

- **Presence assertions ignore comment lines.** Every control here is described
  in a nearby rationale comment using the same words as the instruction that
  implements it — `PermitRootLogin prohibit-password` appears in the sshd
  drop-in *and* in the comment above it. A plain `grep` is therefore satisfied
  by the surviving *explanation* of a control that has been deleted, which is
  exactly backwards.
- **Checks that can be reached from more than one place look in all of them.**
  `COPY system_files/ /` lands in the base stage before the desktop flavors run
  their own `pacman -Syu`, so a pacman fragment copied through that tree can
  redirect those installs without a suspicious line in the `Containerfile`.
  Likewise, enablement under `/etc` is matched by the state (any `.wants`
  directory under `/etc/systemd/system`, `systemctl enable`, or a symlink
  committed under `system_files/etc/systemd`) rather than by one spelling of
  `ln -s`. The root-login group is held to the same rule: its assertions
  read the `Containerfile`, but `COPY system_files/ /` lands *before* the sshd
  drop-in and the `pam_wheel` sed, so an sshd drop-in sorting ahead of
  `10-no-root-password.conf`, an `/etc/pam.d/su` with no `pam_wheel` line for
  the sed to uncomment, or a committed `/etc/shadow` would each defeat a
  control while its assertion still passed. Any sshd, PAM, `/etc/security`,
  sudoers or account-database file arriving through `system_files/` therefore
  fails the group outright: none exists today, and introducing one is a change
  to the root-login model whatever it contains.

It reads the `Containerfile` as text, so a step with the right shape and the
wrong effect passes it; only a VM boot test settles that. It checks that the
`kde`, `xfce` and `gnome` stages add the PAM rule that refuses root at the login
screen, but not that the login screen obeys it. And a failure means an invariant
is no longer *visible* where it was — a deliberate security change updates the
script in the same commit and says so.

**The nightly bootc pin check.** The `Containerfile` already refuses to build
when `BOOTC_VERSION`'s tag no longer resolves to `BOOTC_COMMIT`. That check only
fires when something triggers a build, and it surfaces as a build failure, which
reads like broken CI rather than what it is. The nightly job asks upstream the
same question on its own schedule and names it: a git tag is mutable, `bootc`
runs as root on every machine booting this image, and a re-pointed tag is a
supply-chain event. The same job asks it of the libselinux tag bootc links.

**The nightly signature verification.** Runs `cosign verify --key cosign.pub
--new-bundle-format=false` against the published `latest` of each flavor,
**with no registry credentials**. That is the point: a pass means the signature
verifies for anyone pulling the published image, not merely that CI can verify
its own artifact with its own token. It also catches `cosign.pub` in the
repository drifting away from the key the pipeline actually signs with. The flag
restricts it to the legacy `.sig` tag, the format a host's `containers/image`
policy reads; without it cosign v3 also accepts a new-format bundle hosts cannot
see, and an image every host refuses would pass.

**zizmor.** Static analysis of the workflow files themselves — credential
persistence, template injection, and similar. Two findings it already fixed here
are easy to reintroduce: every `actions/checkout` sets `persist-credentials:
false`, and `${{ ... }}` expansions reach `run:` blocks through `env:` rather
than being pasted in as raw text. See [ci-cd.md](ci-cd.md) for the detail.

**cosign signing.** Only images pushed from `main` are signed, and the in-image
policy at `system_files/etc/containers/policy.json` requires a valid signature
for this repository's published images. A signature proves the image came
from this pipeline; it says nothing about whether the contents are correct.

**Renovate.** Keeps `bootc`, the base image digest, the pinned actions, and the
cosign/chunkah/zizmor versions current, automerging once the PR build is green.
The carve-outs matter: major `bootc-dev/bootc` bumps never automerge, because a
green build does not test an install or an upgrade and a breaking change to bootc's
on-disk format or upgrade behavior would otherwise merge unattended. See
[renovate.md](renovate.md).

## Agent guardrails

`.claude/settings.json` is checked in and encodes part of [AGENTS.md](../AGENTS.md)
as permission rules, so the highest-consequence mistakes fail closed rather than
relying on an agent having read the policy carefully:

- **Denied** — reading `cosign.key` or other private-key and secret shapes;
  broad container cleanup (`podman system prune`, `rm -a`, `rmi -a`, `buildah rm
  --all`); the *irreversible* verbs on the shared `qemu:///system` connection
  (`destroy`, `undefine`, the `pool-`/`vol-`/`net-` deletions, `snapshot-delete`);
  and the git commands that are never a legitimate recovery (`reset --hard`,
  `clean`, force-push, `stash`).
- **Prompted** — anything under `sudo`, local image builds, `just lint`,
  `virt-install` and `virsh`, everything else on `qemu:///system`, and every git
  or `gh` write: branch, commit, push, PR create/edit/merge, workflow dispatch,
  secret set. These map to the consent gates in `AGENTS.md`.
- **Allowed** — the non-privileged test suite, `shellcheck`, `bash -n`,
  read-only git and host inspection, and the read-only VM/pool name inventories
  on **both** libvirt connections. "Read-only" is about the *repository*, not
  about the disk: `git diff` and `shellcheck` both print the contents of any
  path they are handed, so both are re-gated by the `PreToolUse` hook described
  in [SECURITY-AI.md](security/SECURITY-AI.md) rather than by the permission
  rules alone.

Two of those splits are deliberate and easy to get wrong in the opposite
direction:

- **`qemu:///system` is denied by verb, not wholesale.** `CLAUDE.md` requires
  inventorying *both* connections before choosing a test VM name, precisely so a
  new VM cannot collide with something real. A blanket deny on the system
  connection would block that preflight and push an agent toward bypassing
  permissions in order to do the safe thing — so the irreversible verbs are
  denied, the read-only `list --all --name` / `pool-list --all --name` are
  allowed, and everything else there prompts.
- **`git restore` and `git checkout --` prompt rather than deny.** `AGENTS.md`
  forbids them as improvised recovery but names one exception: restoring files
  that a failed buildah bind-mount deleted from the host is *the* documented
  correction. Denying them outright would block the only sanctioned repair.
  `git reset --hard`, `clean` and force-push have no such exception and stay
  denied. `git stash` is denied too, which is stricter than `AGENTS.md`'s
  "not without approval" — the recovery there is to ask, not to stash.

Be clear about the limits. These are prefix matches on command strings, so a
differently-spelled or composed command reaches the same effect without matching
a rule; they cover the well-known spellings, not the space of equivalents.
Nothing here constrains what a human types, and `.claude/settings.local.json`
(untracked) can add allowances on top for a specific machine. The rules are a
backstop for the obvious mistake, not a sandbox.

Two knobs deliberately left unset, because they are the repository owner's call
rather than a default worth imposing: `permissions.defaultMode`, and
`permissions.disableBypassPermissionsMode`, which would prevent
`--dangerously-skip-permissions` from being used in this checkout at all.

## Where the gaps are

Stated plainly so nobody mistakes silence for coverage:

- **Installs and upgrades are tested only after the image is published.** The
  largest gap. The `upgrade` job in `boot-test.yml` runs
  `scripts/upgrade-test.sh` once a day on published images, not on the one a
  pull request builds. A change that breaks installed first boot or
  `bootc upgrade` is found by the next daily run, not stopped. Before a merge,
  only the manual VM procedure in [CLAUDE.md](../CLAUDE.md) covers them.
  Console and login screen logins are verified only there in any case.
- **The rechunked image is booted only after it is published.** The build boots
  the image before rechunking. A fault the rechunk step introduces is found by
  the daily boot test, within a day, not stopped.
- **Coverage floors are line-based, not branch-based**, and bash-version
  sensitive as described above.
- **`flow_baremetal`'s orchestration is exercised in dry-run only.** The four
  guards it depends on — `validate_baremetal_target`, `running_system_disks`,
  `block_identity`, `assert_target_identity` — are covered directly by
  `tests/test-quickstart-baremetal.sh`, which sources the script and stubs the
  commands they consult. The same file now also drives `flow_baremetal` itself
  through that sourcing entry point with `DRY_RUN=1`, answering its prompts on
  stdin, which covers the order the guards are applied in: the target is
  resolved before it is validated, the image is pulled before the identity is
  re-read, the re-read happens before the installer is invoked, and the device
  named to the installer is the resolved one rather than the one that was
  typed. `sudo`, `mount`, `umount` and `mountpoint` are stubbed to fail loudly,
  so a dry run that stopped being dry fails a case. What is still not covered
  is the `DRY_RUN=0` half of the seed step — discovering partition 3, mounting
  it, and writing the NoCloud seed into the fresh deployment — which needs a
  real installed disk and root.
- **`verify_published_image` is never executed by any test.** It is the
  signature check `scripts/quickstart.sh` makes before a published image is
  handed to `podman run --privileged` with `/dev` bound in: it refuses when
  `cosign` is missing, when `cosign.pub` is unreadable, when the pulled image
  reports no manifest digest, and when `cosign verify` fails, and on success it
  repins `IMAGE` from the tag to the digest that verified. Every test that
  reaches the published-image path drives it with `--dry-run`, where
  `prepare_image` prints what a real run would verify and never calls the
  function. `tests/e2e/test-quickstart-dry-run.sh` asserts that the step is
  announced, names `cosign.pub`, and promises the digest rather than the tag;
  none of the four refusals and neither the digest read-back nor the repin is
  executed. The nightly signature job verifies the published image against
  `cosign.pub` independently, so a broken signature would still be noticed
  there, but a regression in this function — a refusal that stopped refusing,
  or an install that went back to the tag — would not fail anything.
- **`make_seed_iso`'s `DRY_RUN=0` half is covered without a real install.**
  Everything else that drives `quickstart.sh` runs it with `--dry-run`, where
  that function prints one sentence and creates nothing, so the half that
  writes the admin password hash to disk went unexecuted by any test.
  `tests/test-quickstart-baremetal.sh` now also sources the script and calls
  that function directly with `DRY_RUN=0` and a stubbed ISO tool, along with
  `cleanup_task_resources` — the `EXIT` handler whose guards are evaluated on
  every run but whose every acting branch was likewise unreached, and which is
  what deletes the staged hash when the ISO tool fails. The stub matters for a
  reason worth reusing elsewhere: it runs at the only instant the staging
  directory still exists, so it is also the probe. A case that inspects the
  work directory after the call can only ever observe an absence, so the stub
  records the directory's mode, each staged file's mode, and each staged
  file's content from inside the run. Neither section needs a block device,
  root, or a user namespace, which is why both sit *above* that file's
  block-device check rather than after it: nothing about the seed step should
  stop being covered on a host that happens to have no block device node.
- **The prune script's two path-shaping inputs are covered.** Everything
  `tests/test-prune-package-versions.sh` asserted about which versions go was
  reached through one fixed REST path, so the two things that decide what that
  path *is* were never varied: `--package-type`, which supplies the segment
  between the owner scope and the package name, and the
  `GITHUB_REPOSITORY_OWNER` fallback that fills in an omitted `--owner`.
  A path that names *nothing* was never the risk — `gh` exits non-zero on a 404
  and the list call turns that into `exit 2`, which this file has always pinned
  as "a failed version listing is an error, not an empty package". The risk is a
  path that names *something else*: an ignored `--package-type` leaves the
  `container` default in place, so `--package-type npm --package foo` prunes the
  container package `foo` where one exists — versions nobody asked to delete,
  removed, with the job reporting success. The file now runs `--package-type`
  against a non-container path and asserts the list path, the delete path and
  the summary line, paired with a case demanding `container` when the flag is
  omitted so an ignored flag cannot pass. It runs the owner default with the
  variable unset, asserting the refusal happens *before any API call*, and pairs
  that with the variable set and with `--owner` given alongside it, so the guard
  cannot be satisfied by a script that stopped reading the environment and the
  flag's precedence over it stays pinned.
- **Most workflow `run:` bodies are executed by tests; some are not.**
  Shell inside a workflow is shipped code that nothing else executes: the shell
  suite runs scripts, and CI runs the workflow only against real
  infrastructure, where a wrong argument shows up as a job that failed for a
  plausible-looking reason. Each covered body is hosted by the test file for
  the script or the property that body drives, so the two stay next to each
  other: `tests/test-prune-package-versions.sh` lifts `cleanup_packages`'s
  `Prepare environment` and `Delete old ${{ matrix.flavor }} package versions`
  out of `build.yml` and pins the package name, owner scope and retention floor
  the job passes, runs `cleanup_buildcache`'s
  `Delete build-cache versions older than 7 days` and pins its seven-day cut
  in UTC, oldest-first 300 cap, one-second pacing between deletes, a listing
  read past its first page and package name,
  and runs `build_push`'s own
  `Prepare environment` and `Get current date` against the same fixtures so
  the image reference and the cache package cannot drift apart between jobs;
  `tests/test-nightly-compliance.sh` runs
  `bootc-pin`'s tag peel, the `signatures` job's
  `Verify the published image against cosign.pub`, and the six `build_push`
  steps a published signature is split across —
  `Log in to GHCR for the build cache and image signing`,
  `Rechunk image with chunkah`, `Push To GHCR`, `Sign container image`,
  `Verify the signature as hosts read it` and `Move latest to the signed image`,
  and the `lint` job's `Pull the ShellCheck image`, whose retries keep one
  failed registry request from turning the required check red;
  `tests/test-pr-review-state.sh` runs `ai-fix.yml`'s
  `Build and post the work order`, which is that script's only caller in CI,
  and `labeler.yml`'s `Ensure every configured label exists` catalog drift
  check, and `build.yml`'s `Free runner disk space`, which has to delete only on
  a runner that starts short of room; and `tests/test-homebrew-shell-integration.sh` runs the `test` job's
  `Install fish` and `Allow unprivileged user namespaces`, which are what make
  its fish cases a failure rather than a skip in CI; and
  `tests/test-agent-audit.sh` runs `agent-audit.yml`'s
  `Audit merged agent pull requests`, the monthly read-back of the record an
  agent pull request leaves, and `agent-signature.yml`'s
  `Look for the signature line in the description`, the same signature rule
  asked while the pull request is open; and `tests/test-auto-issues.sh` runs
  `auto-issues.yml`'s `File or close issues for scheduled runs`, which turns a
  red scheduled run into an issue. The work-order case covers
  what neither side can see alone — that the script is reached by the relative
  path Actions gives it, that its **non-zero exit is the normal result** and
  does not abort the job before the comment is posted, that its stderr is
  captured into the fenced report rather than lost to the job log, and that
  the review-state section appears for a pull request and not for an issue.
  No test lifts these bodies at all: `ShellCheck`,
  `Prune buildah build cache`, `Assert repository invariants` (in both the
  build and the nightly workflow), `Run zizmor`, and the boot tests' host
  setup: `Prepare the host the way bcvk's CI does`, `Give the runner user KVM`,
  `Install the VM stack`, `Put container storage on the larger disk` and
  `Boot the image and check it` and `Boot the built image and check it`, which
  only call the boot test script that has its own test file, and `Edit changed lines and run their tests`, which
  only calls the mutation check script that has its own test file. The same
  is true of the upgrade job's
  `Install QEMU and the installer's tools`,
  `Put the disk file on the larger disk` and `Show the disk space left`, and of
  `Install an older build, run bootc upgrade, reboot and check it`, which only
  calls the upgrade script that has its own test file.
  One more, `Run shell tests and enforce coverage floors`, is read for its
  `env:` block but never executed — it is the step that runs the suite, so
  running it here would run the suite inside itself.
- **`Containerfile` has no unit tests.** Its correctness rests on the build's
  own lint steps, the rationale comments, and review.
- **Signature verification is tested, but not end to end.** The nightly
  `signatures` job confirms each published flavor verifies against `cosign.pub`
  with no credentials, which is the property a user depends on. What still is
  not tested is the *policy* path: nothing pulls the image under the shipped
  `system_files/etc/containers/policy.json` and confirms that
  `sigstoreSigned` + `matchRepository` accepts it and rejects an unsigned image.
  `check-invariants.sh` asserts that policy's `keyPath` matches where
  `cosign.pub` is copied, which closes the most likely way the two drift apart,
  but that is a static check, not an execution of the policy.

Trend data for the process around all this — how much lands, how fast, how often
review finds something — lives in [metrics.md](metrics.md).
