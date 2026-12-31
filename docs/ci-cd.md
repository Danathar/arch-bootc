# CI/CD & Automated Builds

If your repo is a fork, enable Actions in GitHub first.

## Enable GitHub Actions + Cosign Secret

Generate an empty-passphrase keypair:

```bash
COSIGN_PASSWORD="" cosign generate-key-pair
```

Upload the private key as a secret of the `production-signing` environment,
not as a repository secret, which any branch's workflow could read. In
Settings, Environments, give that environment a deployment branch rule that
admits only `main`, then:

```bash
gh secret set SIGNING_SECRET --env production-signing -R <your-user>/<your-repo> < cosign.key
```

Commit public key:

```bash
git add cosign.pub
git commit -m "chore: update cosign public key"
git push origin main
```

## Update the in-image signature policy for your fork

The built image ships `/etc/containers/policy.json` and
`/etc/containers/registries.d/arch-bootc.yaml`, which require a valid cosign
signature (from the key above) for anything pulled from this repository's own
published repositories — one entry per flavor:
`ghcr.io/danathar/arch-bootc-base`, `ghcr.io/danathar/arch-bootc-kde`,
`ghcr.io/danathar/arch-bootc-xfce` and `ghcr.io/danathar/arch-bootc-gnome`. Every other repository is left at
`insecureAcceptAnything`, so this doesn't affect ordinary `bootc switch` /
`podman pull` of third-party images, including the owner's other projects
under `ghcr.io/danathar`, which are signed with different keys (or keylessly).
The entries are per repository rather than one `ghcr.io/danathar` namespace key
for exactly that reason: a namespace key matches every repository under it.

CI automatically publishes a fork's images to
`ghcr.io/<your-username-or-org>/<your-repo-name>-<flavor>`
(`IMAGE_REGISTRY: "ghcr.io/${{ github.repository_owner }}"` and
`IMAGE_NAME=${IMAGE_NAME,,}-${{ matrix.flavor }}` in `build.yml`), but the
policy files above do **not** pick that up automatically — they still say
`ghcr.io/danathar/arch-bootc-<flavor>`. If you don't update them,
your fork's images simply won't match the scoped policy and will fall through
to the `insecureAcceptAnything` default (harmless, but the in-image
verification you presumably wanted won't do anything). To fix:

1. In `system_files/etc/containers/policy.json`, change each of the four
   `transports.docker` keys (`"ghcr.io/danathar/arch-bootc-base"`,
   `"ghcr.io/danathar/arch-bootc-kde"`, `"ghcr.io/danathar/arch-bootc-xfce"`
   and `"ghcr.io/danathar/arch-bootc-gnome"`) to `"ghcr.io/<your-username-or-org>/<your-repo-name>-<flavor>"`.
2. In `system_files/etc/containers/registries.d/arch-bootc.yaml`, change the
   four keys under `docker:` the same way.
3. In `tests/check-invariants.sh`, change `signed_registry` and `signed_repo`
   in the "Signature chain" group to match; that check compares the policy
   keys against every flavor in `build.yml`'s matrix.
4. In `docs/customizations.md`, change the four repository names in the line
   about the required cosign signature the same way. The same script compares
   that line with the policy, and no image is built while it fails.
5. Commit all four, alongside your own `cosign.pub` from the step above.

If you add a flavor to the build matrix, add its repository to both policy
files too; `tests/check-invariants.sh` fails until you do.

### Rotating the signing key

The policy verifies against whatever key is baked into `/etc/pki/containers/arch-bootc.pub`
at build time — an already-deployed machine keeps using the key from the image
version it's currently running, not the one CI is signing with today. If you
rotate `cosign.key`/`cosign.pub`, machines still on an old image will hard-fail
to verify anything newly signed with the new key until they pick up a build
that ships the new `cosign.pub`. Make sure a new build has actually reached
those machines (via a normal `bootc upgrade`) before CI fully switches to
signing with the rotated key, or they can end up unable to verify — and
therefore unable to pull — any `ghcr.io/danathar/arch-bootc-<flavor>` image in the meantime.

## Shell tests and coverage gate

The tests live in `tests/` and are plain bash — no framework, no root, no
container runtime, no network — so the same command CI runs works locally:

```bash
just test        # or: ./tests/check-coverage.sh
```

One group is a partial exception, and only a partial one. `ostree-pkg-diff`
re-executes itself under `sudo` when `EUID` is not 0 and reads `/proc/cmdline`
with no path argument, so its deployment discovery — the half of the script
below the "real program" marker — cannot be reached by sourcing it or by
handing it a fixture. The cases in `tests/test-ostree-pkg-diff.sh` that cover
that half run the script inside a `unshare --map-root-user --mount` namespace:
`EUID` is 0 there, so the program runs in process, and a bind mount puts a
fixture at `/proc/cmdline` for that process tree alone. This is still not root
— the only uid mapped into the namespace is the unprivileged one running the
suite — and every system command the program reaches (`mount`, `pacman`,
`ostree`, `mountpoint`, `umount`) is a stub earlier on `PATH`, so nothing is
mounted, no loop device is opened and no package database is read.

Unprivileged user namespaces can be disabled kernel-side, and some hosts do
disable them. Those cases then report `ok - <name> # SKIP <reason>`, with the
kernel's own message in the reason, and repeat it on stderr — so a run that
stopped exercising deployment discovery says so in the job log. They still count
towards the `1..N` total, which keeps the "a lower total is a real lost test"
rule below usable; but a run full of `# SKIP` lines has not earned the
`ostree-pkg-diff` floor, so read the log before concluding that floor is safe.

**GitHub's `ubuntu-24.04` runners were one of those hosts, and the `test` job
works around it.** Ubuntu 24.04 restricted unprivileged user namespaces through
AppArmor, and GitHub's image kept that restriction, so every one of these cases
used to skip with `unshare: write failed /proc/self/uid_map: Operation not
permitted` while the job stayed green. The job now clears
`kernel.apparmor_restrict_unprivileged_userns` and then *checks* that the
namespace can be created, before the suite runs — see the `test` job below for
why the check, and not the sysctl alone, is the part that keeps this from coming
undone. The job has since moved to `ubuntu-26.04`, whose kernel still has the
knob, and it clears it there the same way. A return to skipping now fails twice over: at that check, and at
`ARCH_BOOTC_NO_SKIPS`, which CI sets.

`tests/check-coverage.sh` runs the suite under Bash xtrace and fails if any
shipped script drops below its minimum unique traced-line count in
`.coverage-thresholds.json`. The report also shows traced lines as a percentage
of non-comment lines for context. Thresholds are separate per script so strong
coverage of one helper cannot hide another script disappearing from the suite.
The gate also fails when a new executable Bash entry point under `scripts/` or
the shipped `usr/bin`/`usr/libexec` paths has no threshold. Raise a floor when
tests add coverage; do not lower one to make a regression pass.

**Set a floor to the lowest count across supported Bash versions, not the
highest one CI happens to print.** Bash's xtrace output is not identical between
releases: the same `ostree-pkg-diff` code, under a suite whose per-file
assertion totals are identical in both, traces 117 lines under bash 5.2.21 (what the
`ubuntu-24.04` runners CI used at the time shipped) and 116 under 5.3.9 (what
the `ubuntu-26.04` runners it uses now ship). A floor calibrated to whichever
Bash CI runs therefore fails on a machine with a different one while CI stays
green — which is exactly what happened to the `ostree-pkg-diff` floor the first time it
was set from a 5.2 host alone. The report prints the Bash version it
traced with so this is visible in the log rather than mysterious.

That is also the difference to check first when a floor fails by a line or two:
compare the **assertion totals** (`1..N` and `all N assertions passed`) against
a CI run. A lower total is a real lost test, full stop.

Identical totals are weaker evidence than they look, though, and are not on
their own a licence to lower the floor. A change can stop exercising a branch
while every assertion still runs — an assertion made vacuous, or a code path
deleted along with nothing that asserted on it — and the totals would not move.
To actually distinguish the two, run the **same revision** under both Bash
versions and compare: if the counts differ there, it is the interpreter; if they
match each other but sit below the floor, coverage genuinely regressed. The
report names the Bash that produced it precisely so that comparison is
possible.

`tests/run-tests.sh` is the ungated runner. It executes every
`tests/test-*.sh` and `tests/e2e/test-*.sh`, and fails if any of them does.
`tests/test-prune-esp.sh` covers `arch-bootc-prune-esp`: argument
handling, candidate discovery, the keep-set parsed out of BLS entries (including
a deployment bootc has staged, whose entry is still under `loader/entries.staged/`,
CRLF line endings, a final line with no newline, and an `initrd` line naming a
directory the `linux` line does not), the refuse-to-prune guard when no
finalized entry under `loader/entries/` references `/EFI/Linux/<id>/` (a staged
entry alone does not pass it, and neither does a path directly under
`EFI/Linux/`), `--dry-run`, the check that asks `bootc status` first and
prunes nothing while a deployment is staged (including one whose entry sits in
a directory the script does not read) or while bootc is missing, fails, or
answers without a `.status` object, and the fail-closed
rejections in `is_genuine_esp` — the check that stops the script from treating a
plugged-in bootable USB stick as the ESP.

Its last group covers the three systemd files that start the script on a real
system: `arch-bootc-prune-esp.service`, `arch-bootc-prune-esp.timer`, and the
`bootc-fetch-apply-updates.service.d/10-prune-esp.conf` drop-in. It reads
`ExecStart=` out of the unit and runs that exact command line against a fixture
ESP, and it joins the unit to the rest of the tree: `ConditionPathExists=` to the
binary `ExecStart=` runs, `Before=` to the unit the drop-in directory is named
for, and the timer's `WantedBy=` to the `.wants` directory the Containerfile
symlinks it into. `systemd-analyze verify` does not substitute for this. It runs
only in the image build and in `just lint`, so it needs a container runtime, and
both callers list units with `-maxdepth 1 -type f`, which excludes every
`*.service.d/` drop-in. A drop-in directory named for a unit that does not exist
is an error at no point — it simply never applies — and a stale
`ConditionPathExists=` makes systemd skip the unit and report success, so the
timer keeps firing, the journal stays clean, and the ESP fills up anyway.

Most of those tests point the script at a throwaway fixture directory via
`BOOTC_PRUNE_ESP_PATH`. That is not optional: with the variable unset the script
discovers ESPs from the real mount table, and the tests would delete real boot
artifacts on whatever machine ran them. Keep new tests on the same escape hatch.

The `is_genuine_esp` tests are the one exception, because that check is only
reached when the escape hatch is unset. They are safe because they replace the
mount table rather than read it: each runs with a `PATH` holding nothing but a
fixture `findmnt`/`lsblk` pair and symlinks to the few real tools the script
needs, so the host's mounts are never consulted, and each passes `--dry-run`, so
nothing is deletable even if a stub were wrong. A test that unsets
`BOOTC_PRUNE_ESP_PATH` must keep both properties.

Most of those tests reach the rejections that need no real block device:
`findmnt` or `lsblk` missing, a mountpoint lookup that fails, `findmnt` output
missing `SOURCE=` or `FSTYPE=`, a non-`vfat` filesystem, and a source that is
empty or not a block device.

Everything past that point — the `lsblk` lookup and the ESP partition type
GUID, `RM` and `HOTPLUG` comparisons, which are the three that actually reject a
plugged-in USB stick — sits behind `[[ -b "$source" ]]`, so reaching it needs a
mount source that names a real block device node. Those tests borrow whatever
node `/dev` already offers, found by enumerating `/dev` rather than by guessing
a name. The node is used as a string and nothing more: `[[ -b ]]` stats it,
`lsblk` is a stub that ignores its arguments, and nothing opens, reads, writes,
partitions or mounts it. On a host with no block device node at all — a minimal
container — that group prints `# SKIP` and the run still reports how many were
skipped, so a skipped run cannot be mistaken for a full pass. Contrast
`tests/test-quickstart-baremetal.sh`, which fails outright in that situation.

A skip is honest and a skip is also easy to miss. `tests/run-tests.sh` collects
every `# SKIP` line the suite prints and repeats them in one block at the end,
so the summary of a partial run cannot read like a full pass. Set
`ARCH_BOOTC_NO_SKIPS=1` and any skip fails the run instead. CI sets it, because
on the runner every prerequisite the suite asks for is present, so a skip there
means a case stopped running rather than that the host is modest. Leave it unset
locally, where a container without a block device node in `/dev` is a normal
place to work.

A missing helper is easier still to miss. The test files run without `set -e`
and count their own failures, so a call to an assert that does not exist — a
typo, or a helper deleted along with the case that defined it — returns 127
without being counted, and the file still exits 0. `tests/run-tests.sh` exports
a `command_not_found_handle` that records any such call made from a file under
`tests/`, and fails the test file that made it, naming the command and line.
Calls from the scripts under test are not recorded: several suites run them on
purpose with a `PATH` that lacks programs. `tests/check-invariants.sh` does the
same for itself, in its last check.

The group's positive control, `test_fixed_internal_esp_is_genuine`, is not
optional. Every other case in it ends in the same refusal, and a fixture the
script could never accept for some unrelated reason would produce those
refusals just as convincingly. It feeds an upper-case partition type GUID so
that accepting it also pins the script's lower-casing of `PARTTYPE`, which no
refusal test can observe.

`tests/test-ostree-pkg-diff.sh` covers `ostree-pkg-diff`'s parsing: the
`composefs=`/`ostree=` kernel-argument lookups, the `ostree admin status` parse
that picks the booted and rollback deployments, and the `join`+`awk` that turns
two `pacman -Q` listings into the `+`/`-`/`!` report.

That script is split in half to make this possible. Everything above its
`--- real program ---` marker is pure — it reads only what it is handed — and
everything below it mounts erofs images, shells out to pacman, and re-executes
under sudo. Sourcing returns at the marker, so the tests get the helpers and
none of the side effects. Two consequences worth knowing before editing it:

- New parsing logic belongs *above* the marker, taking its input as a
  parameter (as `karg_value` takes the cmdline path) rather than reading a
  fixed system path. Below the marker it is untestable off a real deployment.
- `test_sourcing_does_not_run_the_program` is what enforces the marker. It runs
  the source with a stub `sudo` on `PATH`, so if the guard is ever dropped the
  suite reports a failure instead of hanging on a real password prompt.

`tests/test-prune-package-versions.sh` covers
`scripts/prune-package-versions.sh` against a stubbed `gh`: the retention
boundary in both directions, the refusal to accept a floor of 0, the guard that
keeps a version tagged `latest` even when the ordering would take it, the
tie-break when two versions share a creation timestamp, the user-versus-
organization REST path, and every API failure that would otherwise be
indistinguishable from an empty package. The stub records the deletions it is
asked for, so the assertions name version ids rather than counting calls. See
[Pruning old package versions](#pruning-old-package-versions) for what the job
itself does.

It also covers the two inputs that decide what that REST path *is*.

A path that names *nothing* is already handled: `gh` exits non-zero on a 404 and
the script turns that into `exit 2` ("could not list versions of …"), which
`test-prune-package-versions.sh` pins as "a failed version listing is an error,
not an empty package". The risk is a path that names *something else*. If
`--package-type` were parsed and ignored, `--package-type npm --package foo`
would build the `container` path instead — and where a container package of that
name exists, the job lists and deletes versions of the wrong package while
reporting success. That is the failure worth a test: not silence, but a
confident prune of something nobody asked to prune. So the flag is asserted in
both directions, the requested type present in the list *and* delete paths and
the `container` default absent, which an ignored flag cannot satisfy.

`--owner` is asserted against its `GITHUB_REPOSITORY_OWNER` fallback three ways:
the guard refuses when neither is available *and makes no API call at all*, the
fallback is consulted when only the variable is set, and the flag wins when both
are. Without the guard an unset variable builds `users//packages/…`, which
GitHub also answers 404 — so the guard is not what prevents damage, it is what
turns a confusing 404 naming an empty owner into `pass --owner OWNER` at the
point the mistake was made. The guard's case removes the variable from the
environment rather than declining to set it: GitHub Actions always sets it, so a
case that only avoided setting it would stop testing the guard the moment it ran
in CI.

`tests/e2e/test-quickstart-dry-run.sh` drives the complete VM path through the
interactive quickstart. It shadows every mutating command with a failing stub,
supplies deterministic responses for the read-only host probes, and verifies
the printed install keeps the loopback, `qemu:///session`, sparse-image, and
cloud-init boundaries. This tests orchestration without building an image,
writing a disk, or touching libvirt. It is not evidence that an image boots; the
authorized VM procedure in `CLAUDE.md` remains the runtime test for that.

`tests/test-gate-git-diff.sh` runs `.claude/hooks/gate-git-diff.sh`, the
`PreToolUse` hook on Bash that `.claude/settings.json` registers, against the
corpus of commands it exists to refuse and the ordinary commands it has to
leave unprompted. The hook is extracted from `settings.json` with `jq` and
executed, not grepped for. Each exposure is demonstrated first in a temporary
directory — git printing a plain file, git writing a file through
`--output=FILE`, bash rebuilding both out of a brace — and each rule of the
hook is mutation-tested: one line rewritten into a temporary copy, and a corpus
row that then stops being refused. It writes one fixture directory into the
checkout, `tests/.git-diff-paths.*`, because the hook's containment rule is
about paths inside the working tree, and removes it before it exits. It is the
longest file in the suite by a wide margin, about two minutes, which is why it
is here and not in `tests/check-invariants.sh`, whose other groups read the
tree in a few seconds. See [SECURITY-AI.md](security/SECURITY-AI.md) for what
the hook refuses and why.

`tests/test-gate-rows.sh` runs the same hook against the rows that need only a
command and a verdict: the settings-environment spellings and the fleet's
shared refusal corpus (`tests/fixtures/gate-refusal-corpus.json`, pinned by
SHA-256 there). It takes seconds, so the mutation check runs it for every edit
of a changed hook line.

`just lint` shellchecks the test scripts too, so they are held to the same bar as
the scripts they cover.

`build.yml` runs the tests and coverage gate: a `test` job checks out the repo
and runs `./tests/check-coverage.sh`, and `build_push` needs `[lint, test]`, so no
image is built or published from a revision whose tests or coverage floors
fail. The job also runs the `lint` job's `ShellCheck` step, because it is the
check the ruleset on `main` requires and `lint` is not: a pull request with a
ShellCheck finding cannot merge. The job needs only the checkout and the pinned
ShellCheck container, and finishes well before the build would, so it costs no
meaningful wall-clock time. Both jobs pull that container in a step of its own
first, with a two-minute limit on each of four attempts, so one stalled or
refused request to Docker Hub does not turn the check red. Four failed attempts
still do.

One step now runs ahead of it, for the tests that run a shipped script as a
program rather than sourcing its helpers. `ostree-pkg-diff` is the case in
hand: it re-executes itself under `sudo` when `EUID` is not 0, so the only way
to reach its deployment discovery without giving the suite real root is
`unshare --map-root-user --mount` — root inside a namespace whose one mapped uid
is still the unprivileged runner. Ubuntu restricts unprivileged user
namespaces through AppArmor's `kernel.apparmor_restrict_unprivileged_userns`;
the `ubuntu-24.04` runner the job used when this was found refused them by
default, so cases written that way skipped rather than ran and the job went
green over them. The job runs on `ubuntu-26.04` now, and clears the same knob. Clearing the sysctl costs the
job nothing it did not already have — the runner user has passwordless `sudo` —
and keeps `tests/` root-free, which is the property this document claims for it
a few paragraphs up.

The step then checks that `unshare --map-root-user --mount` actually works, and
fails the job if it does not, rather than clearing the sysctl and assuming. That
check is why this does not quietly come undone: if a future runner image refuses
the namespace some other way, the job says so in one line instead of going back
to skipping in silence. With `ARCH_BOOTC_NO_SKIPS` above, that is two
independent places a silent return to skipping turns red.

`build.yml` skips pull requests that touch only Markdown or `docs/`, so
`docs-tests.yml` runs the same `test` job on every pull request that touches
those paths. The ruleset on `main` requires `Shell tests and coverage` on every
pull request, and without the second workflow a documentation pull request
would wait for it forever. `tests/check-invariants.sh` fails if the active lines
of the two copies differ, or if the second workflow's `paths` stop being the
first one's `paths-ignore`. See [branch-protection.md](branch-protection.md).

Adding a new `tests/test-*.sh` or `tests/e2e/test-*.sh` file takes five
edits. `run-tests.sh` globs both locations, but it refuses to start until the
new file is also listed in `tests/test-manifest` — the glob is checked against
that committed list in both directions, for the reason
[quality.md](quality.md) gives. No shellcheck invocation globs at all:
add the file to the `shellcheck` line in the `Justfile`'s `lint` recipe and to
the `/mnt/tests/...` arguments of all three copies of the `ShellCheck` step
(`lint` and `test` in `build.yml`, and `test` in `docs-tests.yml`), or it
silently escapes linting. `tests/check-invariants.sh` fails when a test file is
missing from any of these lists.

### Mutation check on changed lines

The coverage floors prove a line ran under the suite. They cannot tell whether
any test would notice that line being wrong. On a pull request, the `mutation`
job in `build.yml` asks that for the lines the pull request changes.
`tests/mutation-check.sh` takes each changed line in a script
`.coverage-thresholds.json` gates, makes one small edit at a time in a copy of
the checkout (a comparison flipped, `&&` swapped for `||`, an exit status
changed, the line replaced by `:`), and runs that script's tests. An edit the
tests fail on is caught. An edit they still pass under is a survivor, and the
job fails unless that exact edit is listed in `tests/mutation-survivors.txt`
with the reason no test can tell.

The job is advisory: `build_push` does not wait for it, and it is not a
required check. Run it locally with `./tests/mutation-check.sh origin/main`.

- Which tests run for which script is the `TESTS_FOR` table at the top of the
  script. A changed script with no row stops the run, so add a row with a new
  script's floor.
- Each script's tests run once on the unedited copy first. If they fail there
  (a host without block devices, say), the run stops instead of counting every
  edit as caught.
- `.claude/hooks/gate-git-diff.sh` runs `tests/test-gate-rows.sh`, the
  settings-environment rows and the shared refusal corpus, which take seconds.
  `tests/test-gate-git-diff.sh` takes minutes and is not run per edit. Each
  test file runs with `MUTATION_CHECK=1`, and the rows file stops at its first
  failure then.
- `system_files/etc/profile.d/homebrew.sh` is edited too, though it has no
  floor. It is sourced, so its tests load a copy and the coverage trace never
  names it, but that copy comes from the edited checkout. Such files are
  `UNTRACED_TARGETS` in the script. The fish half,
  `system_files/etc/fish/conf.d/homebrew.fish`, is not: every edit is Bash
  syntax and is dropped unless `bash -n` accepts the file.
- The run stops after `MUTATION_BUDGET` seconds (140 minutes in CI) and fails,
  naming how many edits it did not reach.

## Workflow linting (zizmor)

`.github/workflows/zizmor.yaml` runs [zizmor](https://docs.zizmor.sh/) against this repo's
own workflow files on any PR or push that touches `.github/workflows/**`. zizmor is a static
analyzer for GitHub Actions: it catches things like credential persistence and template
injection, which are easy to introduce and invisible in review.

Two classes of finding it already fixed here, both worth understanding because they are easy
to reintroduce:

- **`artipacked`** — `actions/checkout` leaves the job's `GITHUB_TOKEN` in `.git/config` by
  default, where any later step (or an uploaded artifact that happens to include `.git/`) can
  read it. Every checkout in this repo now sets `persist-credentials: false`. Add that to any
  new checkout step unless you actually need the credential to push.
- **`template-injection`** — a `${{ ... }}` inside a `run:` block is pasted in as raw text
  *before* the shell parses the script, so a value containing a quote or `$(...)` executes as
  code. The fix is to pass the expansion through the step's `env:` and reference it as an
  ordinary shell variable. Several steps in `build.yml` do this now (`METADATA_TAGS`,
  `PUSH_DIGEST`, `REPO_NAME`) — follow that pattern rather than interpolating directly.

The job runs with `GH_TOKEN` set so zizmor's online audits are active; without it zizmor
silently drops to offline mode and checks less than it looks like it does.

To reproduce locally before pushing:

```bash
uvx zizmor@1.34.0 --no-progress .          # offline
GH_TOKEN="$(gh auth token)" uvx zizmor@1.34.0 --no-progress .   # matches CI
```

The version is pinned in the workflow's `ZIZMOR_VERSION` env var rather than tracking
`latest`, so a new zizmor release adding new audits can't turn `main` red on its own —
Renovate bumps it as a PR whose own run proves it still passes.

## Review state and the `ai-fix-requested` work order

Two pieces, one purpose: make the *thread-aware* review state of a pull request
available, because neither the pull request UI's flat comment list nor
`gh pr view --comments` will tell you whether the thread a comment belongs to is
still unresolved, or has been marked outdated by a later push. Acting on a flat
list means re-fixing settled feedback and missing live feedback.
[AGENTS.md](../AGENTS.md) and [review-rubric.md](review-rubric.md) both require
the distinction; nothing provided it.

### `scripts/pr-review-state.sh`

Read-only. One GraphQL query, so the threads and the checks are read at the
*same* head SHA rather than from two calls that could straddle a push.

```bash
./scripts/pr-review-state.sh 161            # the current repo
./scripts/pr-review-state.sh --repo owner/name 161
./scripts/pr-review-state.sh --json 161     # for scripting
```

It prints the head SHA, every review thread with resolved/outdated state and an
excerpt, and the checks at that SHA. Exit status is the useful part when it is
used as a gate:

| Exit | Meaning |
| --- | --- |
| `0` | No unresolved threads and no failing checks |
| `1` | Something is outstanding |
| `2` | Usage or API error |

A check counts as **failing** unless its state means it passed (`SUCCESS`,
`NEUTRAL`, `SKIPPED`) or that it is still running (`REQUESTED`, `QUEUED`,
`IN_PROGRESS`, `WAITING`, `PENDING`, `EXPECTED`). The list is of what passes,
not of what fails, so a check that never started (`STARTUP_FAILURE`), went
`STALE`, or reports a state GitHub adds later fails the gate instead of passing
it by omission. A workflow that fails before it creates a job (invalid YAML, a
bad `uses:`) leaves no check run behind, only a check suite, so the script also
reads each finished Actions check suite that has no check runs and counts it by
its conclusion. A check still running does not fail the gate: exit `0` with
checks still running means nothing has failed *yet*.

Review threads are **paginated**, and that is load-bearing rather than tidy: an
exit code of `0` has to mean the script looked at every thread, not at the first
hundred. The loop is bounded and refuses to continue on a cursor that does not
advance, because it is meant to run unattended. The check rollup is *not*
paginated — it is capped at 100 contexts, which is a property of this
repository's workflows rather than of what reviewers did — and the script warns
if that cap is ever reached instead of quietly reporting a short list.

Two things it deliberately does not claim. A **resolved thread is not evidence
the underlying issue was fixed** — only that someone marked it resolved. And an
empty check list is a *skip*, not a pass; the report says so in place. Such a
pull request cannot merge either, because the ruleset on `main` requires
`Shell tests and coverage`.

### `.github/workflows/ai-fix.yml`

Fires when the `ai-fix-requested` label lands on an issue or a pull request, or
on `workflow_dispatch` with a number. It posts one comment: the context an agent
needs before touching anything, plus the boundaries it works inside — the
untrusted-input rule, that policy is read from `main` rather than from the
branch under review, the consent gates, the tier question, and the evidence a
response owes. For a pull request it embeds the review-state report above.

**It writes no code and applies no review suggestions**, and the comment says
so. No model credentials exist in this repository's CI, and giving a workflow
the ability to push changes in response to a label would defeat every consent
gate in `AGENTS.md` — the point of those gates is that a person decides. What is
automated is the part that was manual and easy to get wrong: assembling the
thread-aware state, and putting the rules in front of the work instead of
leaving them to be looked up afterwards.

**The checkout is pinned to the default branch, not to the event's ref.** On a
`pull_request` event that ref is the merge commit, so labelling a pull request
that edits `scripts/pr-review-state.sh` would run *the branch's* copy of it with
a token carrying `issues: write` and `pull-requests: write` — enough to falsify
the work order or mutate issues far beyond the one comment the job exists for.
This is the rule in [security/SECURITY-AI.md](security/SECURITY-AI.md) applied
to itself: the diff under review is data, not trusted code. Same-repository
branches are exactly where it matters, because that is where this repository's
own agent-authored work lands.

Whether the target is a pull request is **asked**, not inferred from the event
payload: a `workflow_dispatch` run has neither a `pull_request` event nor an
`issue` payload, so deriving it would treat every manually dispatched pull
request as an issue and silently drop the review-state section. One API call is
correct for all three triggers.

Every other value originating outside the repository reaches the script through
`env:` and none is interpolated into it; the target number is rejected unless it
is digits. The only untrusted text that reaches the comment is review excerpts,
written to a file and fenced rather than passed through a shell. Fork pull
requests are skipped — a fork's `GITHUB_TOKEN` is read-only regardless of the
permissions the job requests.

The work-order step's shell is executed by `tests/test-pr-review-state.sh`,
which lifts the `run:` body out of the workflow and runs it against the same
stubbed `gh` the script's own cases use. It lives there rather than in a file
of its own because the step's whole job is to call that script, and the
interesting part is the seam: the script is invoked by a relative path, so a
checkout at the wrong root or a moved script breaks the job; the script exits
non-zero whenever anything is outstanding, which is the *normal* case, so the
call is `|| true` and the test asserts the comment is still posted; and the
script's stderr is redirected into the captured report, so a failed query
appears in the fence instead of vanishing into the job log while the comment
claims a clean review state.

## Pull request labels

`.github/workflows/labeler.yml` applies path-based labels to pull requests from
this repository, driven by the path-to-label map in `.github/labeler.yml`.

| Label | Applied when |
| --- | --- |
| `documentation` | **Every** changed file is Markdown or under `docs/` |
| `area/image` | `Containerfile`, `packages-*.txt`, `system_files/` |
| `area/ci` | `.github/workflows/`, `.github/labeler.yml`, `renovate.json` |
| `area/tests` | `tests/`, `.coverage-thresholds.json` |
| `area/scripts` | `scripts/`, `Justfile` |
| `area/security-model` | `cosign.pub`, `system_files/etc/containers/`, `docs/security/` |
| `area/agent-policy` | `AGENTS.md`, `CLAUDE.md`, `CONTRIBUTING.md`, editor and agent rule files |

Four details are deliberate rather than incidental.

**`documentation` uses `any-glob-to-all-files`.** It lands only when *every*
changed file is Markdown or under `docs/` — which is exactly when `build.yml`'s
`paths-ignore` skips the build entirely. The label therefore means "no build ran
on this pull request; only the `Shell tests and coverage` job did, in
`docs-tests.yml`," which is worth seeing at a glance on a pull request whose one
green check is not a build. See
[quality.md](quality.md).

**Nothing here reuses an approval label.** The `quality`, `testing`, `ci` and
`security` labels in this repository mean "approved by an owner for auto-merge
on green CI." A label that means someone approved something must never be
reachable from a file path, so the path labels live under an `area/` prefix that
no automation acts on.

**It keeps the labels honest.** `sync-labels` is on, so a label is removed again
when the paths stop supporting it. `documentation` is what makes that
non-negotiable: a pull request that starts as documentation and gains code on a
later push *does* run the build, and a surviving `documentation` label would
assert the opposite of what happened. The cost is that a hand-applied label is
removed again if the paths do not support it — the right trade here, because
these labels are derived rather than editorial, and a label that lies about
whether CI ran is worse than automation overriding a manual one. Only the seven
labels in the configuration are ever touched; `hold`, `needs-human`, and the
approval labels are not.

**It runs on `pull_request`, not `pull_request_target`.** The target variant
would run with this repository's write token against a fork's branch; the only
thing it would buy is labelling fork pull requests, and a fork's `GITHUB_TOKEN`
is read-only regardless of the permissions a workflow requests. The job is
skipped for fork pull requests instead. See
[security/SECURITY-AI.md](security/SECURITY-AI.md).

The workflow creates any label it needs that does not exist yet, so no manual
repository setup is required; existing labels are left untouched. Colours and
descriptions live in the workflow's catalog while paths live in
`.github/labeler.yml`, and the workflow **fails in either direction** — a
configured label with no catalog entry, or a catalog entry with no path rule —
so the two cannot drift apart silently. The second direction is the quieter
one: it is how a deleted path rule leaves a repository label behind that
nothing will ever apply.

A label is a triage hint, not a verdict. No path rule can tell a `Containerfile`
comment fix from a change to how `bootc` is fetched — both touch the same file.
Classify a change by what the diff does; see [risk-tiers.md](risk-tiers.md).

## Nightly compliance

`.github/workflows/nightly-compliance.yml` runs three checks at 05:40 UTC, on
`workflow_dispatch`, and — for the workflow file itself — on pull requests.
They share a theme: each one can change from true to false with **no commit
happening at all**, which is precisely what a build-triggered check cannot
notice.

| Job | Asks | Fails when |
| --- | --- | --- |
| `invariants` | Are the load-bearing properties still in the tree? | `./tests/check-invariants.sh` finds one missing |
| `bootc-pin` | Do `BOOTC_VERSION` and `LIBSELINUX_VERSION` still resolve to their pinned commits upstream? | Either tag was re-pointed or deleted |
| `signatures` | Do the published images still verify against `cosign.pub`? | Any flavor's `latest` fails `cosign verify` |

Each is a separate job so a failure names itself in the run list instead of
hiding behind whichever check ran first, and the `signatures` job uses a
`fail-fast: false` matrix so one bad flavor does not cancel the other three.

**`invariants`.** Also wired into the build workflow's `test` job, so it gates
every code change as well as running nightly. See
[quality.md](quality.md) for what it asserts and — more usefully — what it
cannot see.

**`bootc-pin`.** The `Containerfile` already refuses to build when the tag no
longer resolves to the pinned commit. That check only fires when something
triggers a build, and it surfaces as a build failure, which reads like broken CI
rather than what it is. This job asks upstream the same question daily and
reports it as its own event, because a git tag is mutable, `bootc` runs as root
on every machine booting this image, and a re-pointed tag is a supply-chain
problem rather than a version bump. Run it by hand with:

```bash
version=$(sed -nE 's/^ARG BOOTC_VERSION=(.+)$/\1/p' Containerfile | head -1)
git ls-remote --tags https://github.com/bootc-dev/bootc.git "refs/tags/${version}^{}"
```

The `^{}` row is the one that matters: these are annotated tags, so the plain
row is the tag object and `BOOTC_COMMIT` is the commit it peels to.

The same step then asks the same of `LIBSELINUX_VERSION` and `LIBSELINUX_COMMIT`
against `SELinuxProject/selinux`, because bootc links that library.

`tests/test-nightly-compliance.sh` executes this job's actual `run:` body with
fixture `Containerfile` pins and a stubbed `git ls-remote`. Its annotated-tag
cases arrive in both row orders, and the discriminating failure makes the plain
tag object match while the peeled commit differs. Lightweight tags, a deleted
tag, either missing `ARG`, and the exact refs sent to upstream are
covered alongside it. The stub makes this test deterministic and network-free;
the scheduled job remains the check against the live upstream repository.

**`signatures`.** Runs `cosign verify --key cosign.pub --new-bundle-format=false`
against the published `latest` of each flavor, deliberately **without registry
credentials**. A pass
therefore means the signature verifies for anyone pulling the published image,
which is the property the in-image policy depends on — not merely that CI can
verify its own artifact with its own token. Because `cosign.pub` comes from the
checkout, it also catches the key in the repository drifting away from the key
the pipeline signs with. The flag restricts the check to the legacy `.sig` tag,
which is the format a host's `containers/image` policy reads; without it cosign
v3 also accepts a new-format bundle stored as an OCI referrer, which hosts never
see, so an image every host refuses would still pass. `build.yml` runs the same
check on each new digest right after signing it, and moves `latest` onto the
digest only once it passes. Reproduce it locally with no setup:

```bash
cosign verify --key cosign.pub --new-bundle-format=false ghcr.io/danathar/arch-bootc-base:latest
```

The `cosign-release` version is written as a literal rather than through an env
var, because `renovate.json`'s custom manager matches that exact string — an
expansion would quietly drop this workflow out of its reach and let signing and
verification drift onto different cosign majors.

This does not make signature verification end-to-end. Nothing yet pulls an image
under the shipped `policy.json` and confirms it accepts a signed image and
rejects an unsigned one; see the gaps section of [quality.md](quality.md).

## Agent audit trail

`.github/workflows/agent-audit.yml` is a read-only job that reads back the record
an agent-written pull request is supposed to leave. It runs on the 1st of each
month at 05:23 UTC, covering the previous calendar month, and on `workflow_dispatch`
with an optional `since` date (`YYYY-MM-DD`). Dropping the `schedule:` trigger
and keeping the manual one is a three-line change.

A blank `since` (every scheduled run, and a manual run with the field left
empty) searches from the first to the last day of the previous month, both days
included, in UTC. Consecutive months therefore neither overlap nor leave a gap,
and a pull request merged on the 1st, even before that day's run, is audited the
following month. The month is counted from the day the step runs: a late run
audits the same one unless it starts in a later month. An explicit `since` has
no upper bound.

The record is a `— hive:` signature line at the bottom of the pull request
description (it may carry `agent=`, `backend=`, `model=` and `effort=`; any can be
absent, and the row shows what is missing rather than failing) and a `Signed-off-by` trailer on every
commit. Nothing checked either after the merge: the DCO app is not a required
check in the ruleset ([branch-protection.md](branch-protection.md)), and an
omp-backed run pushes under the maintainer's own login, so the author alone
cannot say which merged pull requests an agent wrote.

The job's token is `contents: read` and `pull-requests: read`, declared on the
job and written down in `.github/policies/workflow-permissions.json`; it checks
nothing out and runs no action. It uses only `gh` and `jq`. It lists the pull
requests merged in the window, keeps the ones the Hive app opened
(`app/danathar-atomic-hive`) or whose description has a line starting
`— hive:`, fetches each one's commits and files, and writes one row per pull
request to the run summary: merged date, author, who merged it, backend, model
and agent, commit count, how many commits are signed off, and the T3 paths it
touched.

| Finding | Result |
| --- | --- |
| A Hive-app pull request with no `— hive:` line | Fails the run |
| A commit with no `Signed-off-by` trailer | Fails the run. A merge commit (more than one parent, read with `gh api repos/…/commits/<oid>` for each commit that lacks a trailer) is exempt, as the DCO app exempts it; a commit headlined `Merge …` with one parent is not. The Signed-off column counts real trailers across every commit |
| A path in [T3](risk-tiers.md), including anything under a `system_files/usr/lib/systemd/system/*.wants/` directory (service enablement) | Reported in the row, not failed: an agent may touch one behind review |
| `Containerfile`, `.github/workflows/build.yml` | Reported as "T3 by content": the root-login model and `bootc` provenance live in the first, the publish and sign jobs in the second, and a path cannot say which hunk changed |
| A window of 500 or more merged pull requests | Refused with exit 2 rather than audited in part |
| A `since` that is not a real calendar date, or an agent pull request with 100 commits or with fewer files listed than it changed (the API returns at most 100 of each) | Refused with exit 2 |

A pull request that merely quotes `— hive:` mid-line is neither selected nor
counted as signed; the line must start the line. A human pull request without
the line is not audited, and neither is a Renovate pull request: the Hive app
is matched by login, not by the bot flag.

A finding here cannot be fixed, because a merged description is history.
`.github/workflows/agent-signature.yml` asks the signature half of the question
earlier, while the pull request is open. It runs on `pull_request` (opened,
reopened, pushed to) for a pull request the Hive app opened or one
whose branch starts with `ai-fix/`, and fails when the description has no line
starting `— hive:`. Its jq program carries the audit's `signature` definition,
copied exactly; `tests/test-agent-audit.sh` fails when the two differ. Its
token has no permissions, it checks nothing out, runs no action, and reads
the description only from an environment variable. It is advisory: the
ruleset does not require it, and the owner can make it required once it has
run clean for a month.

**The rules were chosen against live data.** Run by hand on 2026-10-03 against
this repository, the step body listed 106 agent pull requests of the 191 merged
since 2026-09-02 and reported nine findings: three Hive-app pull requests with
no signature line (#194, #398 and #414, of the 94 the app opened) and six pull
requests with eight commits that lack a trailer (#283, #287, #334, #350, #389
and #407). Both are exceptions, not the routine, so both fail the run instead of
being report-only. Two more pull requests (#210 and #352) each carry an unsigned
`Merge origin/main` commit, which is why that case is exempt. None of the
findings is from October: with `since` set to 2026-10-01 the step listed 12
agent pull requests of 15 and exited 0, which is the window the first scheduled
run covers.

`tests/test-agent-audit.sh` executes the step's actual `run:` body against a
`gh` stub serving staged JSON and the real `jq`: the clean window, a missing
signature, one and two unsigned commits, the exempt merge commit, a quoted
mention that is not a signature, the cap, a malformed date and the default
window on pinned run dates. It also joins the step's T3 path list to the T3 section of
[risk-tiers.md](risk-tiers.md) in both directions and to the tree, and feeds
the step every listed path plus a set of look-alikes. The stub makes the test
deterministic and network-free; the first scheduled run is the check against
the live API.

## Boot test

Two workflows start the image in a VM and check it over SSH, both with
`scripts/boot-test.sh`. One of them also installs an older build and upgrades
it, with `scripts/upgrade-test.sh`. Every other check here reads the image as
files.

**Before publication.** `build_push` in `.github/workflows/build.yml` runs
`Boot the built image and check it` for each flavor on every event, on the image
in local storage (`--local`), before the rechunk step. On a pull request a
failure turns the build red. On `main` it stops the job before the push, so
`latest` stays on the last image that booted. Three limits:

- A pull request merges on `Shell tests and coverage`, not on the image build,
  so a red boot does not by itself block a merge. It does block publication.
- What boots is the image before rechunking. The daily run below boots the
  rechunked one.
- A runner fault can hold back a publish until the next run. The script already
  boots a second time when the guest reported nothing.

On failure the job uploads the logs as `build-boot-<flavor>-<run id>-<attempt>`.
The VM tools are installed before the step that writes the registry credential.
Those setup steps are a copy of `boot-test.yml`'s, and
`tests/check-invariants.sh` fails if the two differ.

**After publication.** `.github/workflows/boot-test.yml` boots each flavor's
published `:latest` once a day, as users pull it.

It runs at 12:07 UTC, after the daily build has published, and on
`workflow_dispatch` with a `flavor` input (`all`, `base`, `kde`, `xfce` or `gnome`). It
runs on a clock rather than with `workflow_run` after `build.yml`, because
`workflow_run` is a privileged trigger that the
[workflow hygiene](quality.md) checks in `tests/check-invariants.sh` refuse. So
the published result of a push to `main` is booted the next day, with that
day's build. It reports and gates nothing: by the time it runs, `latest` has already moved.

The `boot` job runs once per flavor on `ubuntu-26.04` with a `fail-fast:
false` matrix. It prepares the host the way bcvk's own CI does, gives the
runner user `/dev/kvm`, installs QEMU, virtiofsd and the pinned bcvk release
(checked by sha256), moves container storage to the larger disk, and runs
`scripts/boot-test.sh`. The script:

1. Resolves `:latest` to a digest and reads its
   `org.opencontainers.image.revision` label, so the summary names the exact
   artifact and commit that booted. With `--local` it records the image ID
   instead and contacts no registry.
2. Pulls the digest (not with `--local`) and boots it with `bcvk ephemeral run-ssh`: the image's own
   kernel and initramfs in QEMU, with the image as a read-only virtiofs root.
   Nothing is installed to a disk and nothing is upgraded.
3. Logs in as root with a key bcvk provisions, and runs the checks below.

| Check | Passes when |
| --- | --- |
| `boot:finished` | `systemctl is-system-running --wait` reports `running` or `degraded` within five minutes |
| `unit:NetworkManager` | `NetworkManager.service` is active |
| `unit:firewalld` | `firewalld.service` is active |
| `unit:display-manager` | `display-manager.service` is active (kde, xfce and gnome only) |
| `bootc:version` | `bootc --version` runs |

The login is itself a check: the script does not start sshd, so reaching the
checks means the image enabled it. Failed units are listed in the summary and
not judged. A boot is retried once, only when the guest reported nothing at
all; once any check has reported, that boot is the answer.

Two units are injected into the boot, never into the image. One creates
`/var/roothome` before tmpfiles writes root's key under `/root`. The other
clears root's password expiry in that boot's `/etc`. The image expires root's
password on purpose (see the root login model in [AGENTS.md](../AGENTS.md)),
and an expired password closes even a key login for the password change, so
bcvk's non-interactive session never runs a command without it. Neither unit
changes the sshd or PAM settings that model rests on.

The job's token is `contents: read`, declared on the job and written down in
`.github/policies/workflow-permissions.json`. It reads no secret and writes
nothing but its own artifact: `result.json`, each boot's `bcvk.log`, the
guest's journal and console, and the check script it ran. A red scheduled run
opens an issue through [Auto issues](#auto-issues-for-failed-scheduled-runs).
[ai-ops-runbook.md](ai-ops-runbook.md#githubworkflowsboot-testyml) says how to
tell an image failure from a runner failure.

`tests/test-boot-test.sh` runs the script against stubbed `skopeo`, `podman`
and `bcvk`. The `bcvk` stub runs the generated check script itself against
stub `systemctl` and `bootc`, so the script the real guest runs is executed.
It covers a passing boot per flavor, each check failing, a check missing from
the output, a failed check cut off before the end (not retried), a boot that
reported nothing (retried once), a boot that hit its time limit, an image
that does not resolve or pull, and a `--local` image that boots, fails, or is
not there. It also pins what the real run depends on but a
stub would not notice: the exact `bcvk` and `timeout` arguments, the CR LF line
ends of the SSH terminal, skopeo's `<no value>` for a missing label, the guest's
pager and `--wait` settings, and what the two injected units run.

The boot in the build is what ticks the README's first criterion. Neither boot
installs the image or upgrades a system, which the second one asks for. The
`upgrade` job below ticks that one.

**After an install and an upgrade.** The `upgrade` job in the same workflow
runs `scripts/upgrade-test.sh` once per flavor. The script:

1. Resolves `:latest`, and picks the newest `YYYYMMDD` tag with a different
   digest. If there is none it fails, because nothing was tested.
2. Installs that older digest to a raw disk file with the flags
   [installation.md](installation.md) documents, `--target-imgref` included.
   `tests/check-invariants.sh` compares the two.
3. Boots the disk in QEMU under UEFI, with the cloud-init seed
   `scripts/quickstart.sh` writes, and logs in over SSH as the user it creates.
4. Runs `sudo bootc upgrade` and reboots.
5. Checks that the running digest is the one step 1 resolved, then runs the
   checks in the table above, which `scripts/boot-test.sh --print-checks` gives
   it.

A system installed without `--target-imgref` follows a digest that never
changes, so step 5 fails for it. If a publish moves `:latest` during the run,
step 5 fails too, and the next run answers.

It runs daily with the boot test, and on a pull request that changes
`boot-test.yml` or the script. There it tests the published images, not
anything the pull request builds. It is not a required check. Its token is
`contents: read`, and it reads no secret. Its first three daily runs passed for
base, kde and xfce, on
[2026-12-27](https://github.com/Danathar/arch-bootc/actions/runs/52148881357),
[2026-12-28](https://github.com/Danathar/arch-bootc/actions/runs/52397854747) and
[2026-12-29](https://github.com/Danathar/arch-bootc/actions/runs/52600914933),
so the README's second criterion is ticked. The runner's disk had room for two
kde deployments. `tests/test-upgrade-test.sh` runs the script against stubs,
one case being the install without `--target-imgref`.

## Auto issues for failed scheduled runs

`.github/workflows/auto-issues.yml` turns a red scheduled run into an issue.
Without it, a daily build that fails with no commit behind it shows up only as
a red row in the Actions tab and an email to whoever is subscribed, and the
images quietly stop being refreshed. It runs daily at 14:17 UTC, after the
daily workflows have finished, and on `workflow_dispatch`.

It reads every scheduled workflow except itself, each on its own: `build.yml`,
`nightly-compliance.yml`, `agent-audit.yml` and `boot-test.yml`. The audit is included because
its findings fail its run on purpose ([Agent audit trail](#agent-audit-trail)),
and a failed monthly run nobody opens is a finding nobody reads.
`tests/test-auto-issues.sh` fails when a scheduled workflow is added and not
read here. For each, it takes the newest **completed** **scheduled** run on
`main` and decides:

| Newest run | What the job does |
| --- | --- |
| `failure`, `timed_out`, `startup_failure` or `cancelled` | Opens an issue, or comments on the one already open |
| Started more than 48 hours ago (33 days for the monthly `agent-audit.yml`), whatever its result | Opens or comments the same way: the schedule stopped running |
| `success` | Closes the open issue, if any, with a comment linking the run |
| `skipped` or anything else | Nothing; a skipped run says nothing about the image |
| No scheduled run at all | Nothing; a fork that just enabled Actions has none yet |

A job stopped at its time limit ends `cancelled`, and so does its run, the
same as a run somebody stopped by hand. The job cannot tell them apart, so it
reports both. Only scheduled runs are read: a push or pull request run
cancelled because a newer one replaced it is never reported. A scheduled
`build.yml` run that a newer run replaced while it was still queued is
reported like any other cancelled one.

There is at most one open issue per workflow. The job finds it by a hidden
marker in its body (`<!-- auto-issues:build.yml -->`) **and** by its author,
`github-actions`, so an issue a person wrote that quotes the marker is never
written on. Each issue or comment also carries a run marker, so a run that is
already on the issue is not reported a second time when the job is dispatched
again by hand.

A run already on one of the job's **closed** issues, in its body or in a
comment the job wrote, is not filed again either. Closing an issue while its
run is still the newest therefore holds until the next run: a newer failure,
or the same run going stale, opens a new issue. Before this, a closed issue
came back as a new one every day. A failed agent audit cannot be fixed
([Agent audit trail](#agent-audit-trail)), so its issue was closed and
reopened as #627, #658, #661 and #689 for one run in November 2026.

The job's token is `actions: read` and `issues: write`, declared on the job and
written down in `.github/policies/workflow-permissions.json`. It checks nothing
out and runs no action. Everything it writes into an issue comes from the
Actions API (run id, URL, conclusion, start time, commit) or is a fixed
sentence in the step, so nothing an outsider typed reaches the issue. The issue
is a pointer to the run, not a diagnosis: what to do next for each workflow is
in [ai-ops-runbook.md](ai-ops-runbook.md).

This does not catch the case GitHub's 60-day inactivity rule causes: that rule
disables every scheduled workflow at once, this one included.

`tests/test-auto-issues.sh` executes the step's actual `run:` body against a
`gh` stub serving staged JSON and the real `jq`: a first failure, `timed_out`
and `startup_failure`, a comment on the open issue, a person's look-alike
issue, a run already reported, a close on success, a cancelled scheduled run
with and without an issue open, a cancelled push or pull request run, a stale
schedule on either side of 48 hours, a failed agent audit and an audit
schedule on either side of 33 days, a failed boot test, a run already on a
closed issue (in its body or the job's comment, and not in a person's), no runs
at all, and a failed API read, which must fail the step rather than open a
duplicate.

## Pruning old package versions

Every publish pushes `latest`, `latest.YYYYMMDD` and `YYYYMMDD` for all four
flavors, daily, forever. `build.yml`'s `cleanup_packages` job keeps that from
growing without bound: for each flavor it runs
`scripts/prune-package-versions.sh`, which lists the package's versions and
removes them in three passes. Untagged versions go first: every publish pushes
by tag, so an image is untagged only once a newer build has taken its date tag.
Of the tagged images, it keeps the 30 most recently created and removes the
rest. Last, it removes each cosign signature (`sha256-<hex>.sig`) whose image
is gone, and keeps every signature whose image stays. Signatures and untagged
versions do not count toward the 30, so the floor holds 30 dated builds. When
it counted every version, a floor of 30 held 15 images and about four days of
dated tags.

Two things about that job are worth knowing before touching it.

**It can break installed systems.** A published version may be what a machine
running this image upgrades from, and a cosign signature is a separate manifest
that a careless prune can orphan or strip from an image it keeps. The script
pairs them by the digest in the signature's tag, and keeps a signature whose
image failed to delete. The untagged pass assumes two things `build.yml` does
today: each image is a single manifest (a multi-arch index lists its
per-platform manifests as untagged versions), and cosign stores signatures as
`.sig` tags (`--new-bundle-format=false`; the newer format stores them as
untagged referrers). Change either and the script has to change with it. The retention rule is meant to keep the
version tagged `latest` safe on its own — `latest` is repointed at the newest
version on every publish, so it is always among the newest 30 — but the script
does not only rely on that argument: it refuses to remove a version tagged
`latest` whatever the ordering says, and says so loudly if one ever turns up
outside the retained set. Use `--dry-run` to see exactly what a retention change
would take before letting it run.

**It needs a permission that is not in this repository.** The default
`GITHUB_TOKEN`'s `packages: write` is enough to *push* images but not to delete
versions. Each package (`arch-bootc-base`, `-kde`, `-xfce`, `-gnome`) must
additionally grant this repository the Admin role under its own Package settings on ghcr.io.
Until that is set once per package the job fails, and the script reports the API
error rather than exiting quietly — a prune job that has silently stopped
pruning is the failure mode worth avoiding.

This used to be `actions/delete-package-versions`, which has had no release
since 2024-02-07 and which Renovate's dependency dashboard flags as abandoned.
It was also the only step in the workflow holding delete rights over every
published image, so leaving it unmaintained put the worst-placed dependency in
the least-maintained state. The replacement makes the same REST calls through
`gh`, which is already on every GitHub-hosted runner, and
`tests/test-prune-package-versions.sh` covers the selection logic — the
retention boundary, the `latest` guard, the untagged pass, signature pairing,
tie-breaking, and every API failure that
would otherwise look like an empty package — without touching the network.

That covers what the script decides once it is called correctly. What calls it
is two `run:` bodies in `cleanup_packages`, and those are covered by the same
file: it lifts both bodies out of `build.yml` by job and step name and runs them
against the same stubbed `gh`, with the real script in between. The step names
have to be qualified by job — `build_push` has a `Prepare environment` step of
its own — and an extraction that comes back empty fails the case, so renaming or
reindenting either step is a test failure rather than a test that quietly stops
covering anything. What that pins is the wiring rather than the arithmetic: the
repository name is lowercased into `IMAGE_NAME` before the package name is built
from it, the flavor is appended, the owner type from the event payload is
forwarded instead of leaving the script to look it up, and the retention floor
the job passes is 30. A dropped `,,` or a changed floor is not a loud failure in
production — the first prunes a package that 404s, the second succeeds while
deleting versions nobody asked to delete — so both are asserted here.

## Pruning old build-cache versions

`build_push` also pushes buildah layer-cache entries, for all four flavors, to
one shared package, `buildcache`, so a later build can reuse layers instead of
rebuilding them. Nothing removed those entries until `build.yml`'s
`cleanup_buildcache` job: on 2026-10-04 the package held 12,221 versions and was
gaining a few hundred a day.

Almost none of them can be used again after a day. `PACMAN_CACHE_BUST` changes
every UTC day, so every layer from the `pacman -Syu` step down gets a new cache
key daily. So the job prunes by **age**, not by count: it deletes versions
created more than 7 days ago, oldest first, at most 300 per run.
`scripts/prune-package-versions.sh` is the wrong tool for this package. It keeps
the newest N tagged images, every cache entry is tagged, and at a few hundred new
entries a day any fixed N is either less than a day of cache or has to track the
publish rate.

The cap exists because `GITHUB_TOKEN` gets 1,000 REST requests an hour per
repository, and `cleanup_packages` needs some of them in the same hour. At about
four publishes a day the existing backlog clears in roughly nine days. The first
failed delete stops the run, so a missing permission does not spend the rest of
the budget on the same error. The one exception is a transient server error
(HTTP 5xx, or an error reply whose JSON body is empty or cut off, for which `gh`
prints no status), which is retried up to three times after 2, 5 and 10 seconds before
the run stops: one GitHub 502 on one delete used to turn the whole daily build
red, although a missed delete costs nothing because the next run removes it.
Rate limits (403, 429) are never retried. A 502 can hide a delete that applied,
so a 404 on a retry counts as removed; a 404 on the first attempt still stops
the run. Deletes are also paced one second apart: GitHub's
secondary rate limit charges a DELETE 5 of the 900 points it allows a minute,
so an unpaced loop is refused after about 180 deletes and the run stops red.

Deleting a cache entry cannot break a build or an installed system. buildah
treats a missing entry as a cache miss, rebuilds the layer, and pushes it again.
Like the flavor packages, `buildcache` must grant this repository the Admin role
under its own Package settings on ghcr.io before the job can delete anything;
until then the job fails on its first delete.

The job's `run:` body is covered by `tests/test-prune-package-versions.sh`, which
lifts it out of `build.yml` and runs it against the same stubbed `gh`. It pins the
seven-day cut in both directions and in UTC, the oldest-first order, the 300
cap, the owner scope, the stop on a failed delete, the bounded retry of a 5xx
(and that a 429 or a first-attempt 404 is not retried), that the listing is read past
its first page (the stub returns only the first page to a call without
`--paginate`, as `gh` does, and the API lists the newest first), and that the
package it lists is the last path segment of the `CACHE_IMAGE` that `build_push`
writes.

## Per-package rechunking

On `main`, the `Rechunk image with chunkah` step (see [Renovate](renovate.md))
splits the published OCI image into per-package layers instead of one monolithic
layer, which is what lets `bootc upgrade` on an installed system re-download
only the layers that actually changed. Pull request builds and local
`just build-*` builds are not rechunked.

chunkah reads the pacman database in the image to learn which package owns each
file. It finds the database through `DBPath` in `/etc/pacman.conf`. No stage of
the `Containerfile` tags files for it. An earlier version set a `user.component`
xattr on every packaged file. That pass followed symlinks and tagged `/usr/bin`
and `/usr/lib` themselves, which put `bootc`, the initramfs and other unowned
files into one layer that changed every day.

chunkah gives each file of 1 MB or more that no package owns a component of its
own. The `bootc` binaries are recompiled every day, so the `Containerfile` sets
their modification time to that of the pinned `bootc` commit. Without that,
identical binaries would count as changed.

## Keeping pinned versions up to date

`bootc`, the base images, the GitHub Actions and the cosign/chunkah/zizmor versions are all
pinned, and Renovate keeps them current, opening a PR per update and merging it. Renovate
waits for the build to pass; the hive merges once `Shell tests and coverage` is green, so the
build can still be running or fail afterwards, and a failed build leaves the published image
unchanged. See [Renovate](renovate.md) for how that works and how to control it.
