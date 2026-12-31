# Dependency updates with Renovate

This repo keeps its build tooling up to date with [Renovate](https://docs.renovatebot.com/).
Renovate watches the pinned versions in `Containerfile` and under `.github/workflows/` —
every workflow there pins at least one action — opens a PR when something newer exists, and
merges it. Renovate's own merge waits for every check, the image builds included. The hive
does not: it merges as soon as the one required check, `Shell tests and coverage`, is green.
So an update can merge while the four `Build and push image` checks are still running, and
one of them can fail after the merge. A failed build leaves the published image (`latest`)
unchanged, because nothing is pushed or signed unless the build succeeds.

Everything is configured in [`renovate.json`](../renovate.json) at the repo root.

## Who runs it

The **hosted Renovate GitHub App** (`app/renovate`), installed on this fork. There is no
Renovate workflow in `.github/workflows/` — the app runs on its own schedule, which this repo
does not control. To make it run now, use the manual trigger on the Dependency Dashboard
(see below).

Because this repo is a fork, `renovate.json` sets `"forkProcessing": "enabled"`. Renovate
skips forks by default; without that line nothing would run at all.

## What is tracked

| Dependency | Pinned as | Where | How Renovate finds it |
| --- | --- | --- | --- |
| `bootc-dev/bootc` | git tag **and** commit SHA, built from source | `Containerfile` `ARG BOOTC_VERSION` + `ARG BOOTC_COMMIT` | custom regex manager (`github-tags`, with digest) |
| `SELinuxProject/selinux` (libselinux) | git tag **and** commit SHA, built from source | `Containerfile` `ARG LIBSELINUX_VERSION` + `ARG LIBSELINUX_COMMIT` | custom regex manager (`github-tags`, with digest) |
| Arch base image | `docker.io/archlinux/archlinux:latest@sha256:…` | `Containerfile` `FROM` | `dockerfile` manager |
| `ublue-os/brew` | `ghcr.io/ublue-os/brew:latest@sha256:…` | `Containerfile` `FROM … AS brew` | `dockerfile` manager |
| `actions/checkout` | commit SHA | `build.yml` | `github-actions` manager |
| `docker/metadata-action` | commit SHA | `build.yml` | `github-actions` manager |
| `redhat-actions/buildah-build` | commit SHA | `build.yml` | `github-actions` manager |
| `sigstore/cosign-installer` | commit SHA | `build.yml` | `github-actions` manager |
| `actions/labeler` | commit SHA | `labeler.yml` | `github-actions` manager |
| `astral-sh/setup-uv` | commit SHA | `zizmor.yaml` | `github-actions` manager |
| `actions/upload-artifact` | commit SHA | `boot-test.yml`, and build.yml | `github-actions` manager |
| cosign CLI | `cosign-release: vX.Y.Z` | `build.yml` | custom regex manager |
| chunkah image | `quay.io/coreos/chunkah:v…@sha256:…` | `build.yml` env | custom regex manager (with digest) |
| shellcheck image | `docker.io/koalaman/shellcheck:vX.Y.Z` | `build.yml` `SHELLCHECK_IMAGE` env | custom regex manager |
| zizmor | `ZIZMOR_VERSION: X.Y.Z` | `zizmor.yaml` env | custom regex manager (`pypi`) |
| zizmor (local commands) | `uvx zizmor@…` | `docs/ci-cd.md` | custom regex manager (`pypi`), same branch as the row above |
| `bootc-dev/bcvk` | release tarball `https://github.com/bootc-dev/bcvk/releases/download/v…` checked by SHA-256 | `boot-test.yml`, and the same step in build.yml | custom regex manager (`github-release-attachments`, with digest) |
| runner image | `ubuntu-26.04` | `build.yml` `runs-on` | `github-actions` manager |

Four of these need explanation.

**bootc** is not a container image reference — it is an `ARG` consumed by
`git clone --branch "${BOOTC_VERSION}"`, and it is pinned twice: by tag, and by the commit
that tag resolved to when it was reviewed.

```dockerfile
ARG BOOTC_VERSION=vX.Y.Z
ARG BOOTC_COMMIT=<40-hex commit sha>
```

A git tag is mutable, so the tag alone would let a re-pointed upstream tag ship a different
bootc than the one released — and bootc is the root-privileged tool that composes and upgrades
every machine booting this image. The `Containerfile` therefore compares `git rev-parse HEAD`
against `BOOTC_COMMIT` immediately after cloning and **fails the build**, naming both SHAs,
before `make` ever runs.

`BOOTC_COMMIT` is the *peeled* commit. These are annotated tags, so `refs/tags/vX.Y.Z` is the
tag object and `refs/tags/vX.Y.Z^{}` is the commit; the latter is what a `--branch <tag>` clone
leaves at `HEAD`, and therefore what the check compares. To resolve it by hand for a manual
bump, take the `^{}` row from:

```bash
git ls-remote --tags https://github.com/bootc-dev/bootc.git 'vX.Y.Z*'
```

(Renovate rewrites both values in place, so the real file always shows whatever is current —
check `Containerfile` rather than this doc for the pinned values.)

There is deliberately **no** inline `# renovate:` annotation above `ARG BOOTC_VERSION` any
more. A single custom regex manager captures both lines in one `matchString` — the tag as
`currentValue`, the commit as `currentDigest` — so they can only move together. Restoring that
comment would let `customManagers:dockerfileVersions` bump the tag on its own again, and a tag
bumped without its commit is a guaranteed failed build.

If that manager's `matchStrings` ever stop matching — a reformatted `ARG` line, a tag that is
not `vX.Y.Z` — bootc silently freezes at whatever version it is on. Nothing will fail; updates
just stop arriving.

**libselinux** is pinned the same way, for the same reason. bootc links libselinux through the
`selinux` crate (since bootc v1.16.11), and Arch's official repositories do not ship it, so the
`Containerfile` clones `SELinuxProject/selinux` at `LIBSELINUX_VERSION`, checks `HEAD` against
`LIBSELINUX_COMMIT`, and builds only `libselinux/src` and `libselinux/include` in the same step
that builds bootc. Its tags have no `v` prefix (`3.11`). `semver-coerced` reads a release candidate
(`3.12-rc3`) as a stable `3.12`, and writing that back would not match the manager, so a
`packageRules` entry with `allowedVersions` offers only final `X.Y` or `X.Y.Z` tags. The bootc
manager has the same filter (`vX.Y.Z` only), and so does every other
`semver-coerced` manager (zizmor, cosign, chunkah, shellcheck, bcvk); the invariants test requires one for each. This is not a hold on a broken release (see "Known
blocked updates"): it only keeps tags that are not releases out, and the real version still
arrives by itself. One custom regex manager captures both lines, exactly like
bootc's; the peeled commit comes from the `^{}` row of:

```bash
git ls-remote --tags https://github.com/SELinuxProject/selinux.git 'X.Y*'
```

**chunkah** is pinned by tag and digest. Its manager's `matchStrings` capture an optional
`@sha256:` after the tag, the same pattern `zfs-kinoite-complex` uses for its chunkah pin, so
Renovate can read and rewrite the digest. The reference carries the multi-arch index digest, and
every tag bump moves tag and digest together. The digest matters here more
than for most pins: chunkah rewrites each flavor's image on `main` immediately before the
push and `cosign sign` steps, so a tag that was moved upstream would put unreviewed content
into an image that this repository's key then signs.

**shellcheck** is pinned by tag only. A `packageRule` explicitly disables
`digest`/`pin`/`pinDigest` updates for it, so Renovate offers new tagged releases but never
rewrites the reference into a digest. Its custom regex manager's `matchStrings` capture only
a semver tag, with no digest capture group, so letting Renovate's default digest-pinning apply
to it fails to find anywhere to write the digest and errors the branch. This happened for
real: to chunkah in #18, before its manager captured a digest, and to shellcheck in #68. Any
future custom regex manager on the `docker` datasource needs the same exclusion unless its
`matchStrings` also captures a digest.

**ublue-os/brew** is pinned on a `FROM … AS brew` line rather than on the `COPY --from=` that
uses it. The `dockerfile` manager finds it either way; the stage name is what lets the
`Containerfile` bind-mount the payload and read its file list without copying 154MB into the
image twice. That matters here more than for the other pins, because this one is a whole
third-party filesystem tree landing in `/`, and a digest bump is reviewed as a 64-hex string.
So the step before the `COPY` compares the payload against
[`brew-payload.manifest`](../brew-payload.manifest) — every path it ships, with a note on why
each is allowed — and fails the build on any difference. A bump that brings a new file with it
does not merge until somebody has read that file and added the line, which is the one place in
this config where automerge is deliberately not the whole story.

## What is *not* tracked

`packages-base.txt`, `packages-kde.txt`, `packages-xfce.txt` and `packages-gnome.txt` carry
**no version constraints**, and the `Containerfile` runs `pacman -Syu`, a full system upgrade. Every build
therefore installs whatever Arch ships that day.

This is deliberate — Arch is a rolling distro and Renovate has no pacman datasource — but it
has a consequence worth being explicit about:

> The **recipe** is pinned. The **contents** are not. Two builds of the same commit are not
> the same image.

The scheduled daily build (`cron: "05 10 * * *"`) rebuilds, rechunks, pushes and signs a fresh
image every morning with no commits involved. The digest pins above fix the starting layer,
but `pacman -Syu` immediately upgrades past it.

The Flathub `.flatpakrepo` file is vendored at `system_files/etc/flatpak/remotes.d/` (no
longer fetched live with `curl` at build time) and has no Renovate datasource — Flathub's
URL/key have been stable since ~2018, but there's no automation watching it. Re-check it
manually if Flathub ever changes it.

Nothing watches Flathub for you, but `tests/check-invariants.sh` does pin what is committed:
it asserts the `Url=`, and it decodes the inline `GPGKey=` and computes the key's OpenPGP
fingerprint rather than grepping for the blob, so a hand edit that swaps the key fails the
build. Updating the vendored file to a genuinely new upstream key therefore means updating
`FLATHUB_KEY_FINGERPRINT` in that script in the same commit — deliberately, because
repointing the remote or its key changes what every desktop install trusts.

`boot-test.yml` and `build.yml` also clone `bootc-dev/actions` for its host setup scripts, at the
commit in `BOOTC_ACTIONS_SHA`, which must be the same in both. Renovate does not move it: the pin follows no release, and following a
branch would open a pull request for every upstream commit. Move it by hand when the boot test
needs a newer host setup.

## The flow, step by step

1. **Renovate runs** and compares each tracked pin against its upstream source.
2. **It creates a branch** — `renovate/<something>` — containing just the version bump.
3. **It opens a PR immediately.** It does *not* wait for a build first. The PR is open and
   visibly "unchecked" for roughly the length of a build.
4. **`build.yml` triggers on the PR** and compiles all four flavors (`base`, `kde`, `xfce`, `gnome`)
   in parallel: four check runs, around 20 minutes.
   On PRs the workflow *only builds*: the rechunk, push-to-GHCR and cosign steps are gated to
   non-PR events, so nothing is published from a PR.
5. **On a later Renovate run**, it looks at the PR's status. Green → it squash-merges. Red or
   still running → it leaves the PR alone and checks again next time. The hive may merge the
   PR sooner, once `Shell tests and coverage` is green, whatever the build checks show then
   (see [What merges automatically](#what-merges-automatically)).
6. **The merge to `main` triggers `build.yml` again**, and this time the full path runs:
   build → rechunk with chunkah → push to GHCR → sign with cosign.

Step 5 is the important one: **Renovate or the hive does the merging, not GitHub.** See
[Why merging is Renovate's job](#why-merging-is-renovates-job).

## What merges automatically

Almost all of it (`digest`, `pin`, `pinDigest`, `patch`, `minor` and `major`) is squash-merged.
Renovate does the merge once every check is green, the four build checks included.

There are three exceptions. First, a **major** version bump of `bootc-dev/bootc` never automerges, regardless
of build status. The PR build only proves the Containerfile still compiles bootc and passes
`bootc container lint`, and that the image boots once in a VM. It does not install or upgrade
anything, so a breaking change to bootc's on-disk format, CLI, or upgrade behavior would otherwise merge automatically like everything
else. Its `pin`, `patch` and `minor` updates still automerge normally.

Second, a `digest` update of `bootc-dev/bootc`, `SELinuxProject/selinux` or
`quay.io/coreos/chunkah` never automerges. Those pins name a fixed release, so a new digest
under the same version means the upstream tag was moved. That is what the pinned commit or
digest is there to catch, and a person has to look first. An ordinary new release moves the
version and the digest together and still automerges.

Third, a `digest` update of an action pinned to a full `vX.Y.Z` release, such as
`sigstore/cosign-installer`, never automerges, for the same reason. Actions pinned to a major
tag, such as `actions/checkout` at `v7`, still automerge: upstream moves that tag on purpose
with each release.

Every PR that Renovate would automerge also carries the `hive-review` label, which lets the hive
merge it as soon as its one required check, `Shell tests and coverage`, is green, instead of
waiting for the image builds or for Renovate's next run. So the four `Build and push image`
checks may still be running when the hive merges, or may fail after it. Renovate's own
automerge, which does wait for them, stays as the fallback. The rules for all three exceptions set
`"labels": []`, because a later rule's `labels` replaces the earlier value, so those PRs get no
label and the hive leaves them alone.

For a hive merge the only gate is `Shell tests and coverage`. The PR build is not a gate there:
it is a signal that can arrive after the merge. A build that fails after the merge shows up as
a red build on `main` and publishes nothing, so `latest` stays on the previous image until a
later build succeeds. Where Renovate does the merge, the PR build is the gate, and it is worth
knowing precisely what that proves and what it does not:

- ✅ The image **compiles** for all four flavors.
- ✅ Each flavor **boots** once in a VM, from a read-only root.
- ❌ It is **not installed or upgraded**. A change that boots there but breaks installed first
  boot or `bootc upgrade` will merge.
- ❌ **Three tracked dependencies are never exercised by it at all.** The rechunk, push and
  sign steps are gated to non-PR events, so `quay.io/coreos/chunkah`,
  `sigstore/cosign-installer` and the `cosign-release` CLI version are not run on a PR. An
  update to any of those gets a green build that never touched it, automerges, and is first
  exercised on `main` — where a failure means no image is published or signed that run.

That last point is the weakest link in the automerge gate, whichever of the two merges. If a publish step starts failing on
`main` shortly after an automerged update, check those three first.

A new **GitHub Actions** release waits three days (`minimumReleaseAge`) before Renovate takes
it. A compromised action usually ships as a fresh release that is found and pulled within days,
and `sigstore/cosign-installer` would otherwise reach the signing job on `main` untested. The
wait applies to the `github-actions` manager and to `bootc-dev/bcvk`, which also runs in the
signing job. It is not set globally: container digest updates often carry no release date, and
a wait on them could stall them.

That trade is accepted deliberately: this is an experimental image, not production. A bad
update surfaces either as a red build on `main` (GitHub notifies) or on the next
`bootc upgrade`, and is then investigated.

The one exception is shellcheck digest updates, which are disabled entirely (see above).

## Why merging is Renovate's job

Renovate can either merge a PR itself, or hand off to GitHub's native auto-merge
(`platformAutomerge`, which defaults to `true`). This repo sets it to **`false`** on purpose.

GitHub's native auto-merge gates only on **required** status checks. The ruleset on `main`
([branch-protection.md](branch-protection.md)) requires one, `Shell tests and coverage`, which
finishes in a few minutes, so a PR would qualify roughly 20 minutes before its build finishes.
The hive's merge has the same property by design: it also waits only for that required check.
Renovate's own documentation warns about the extreme case of this:

> If you don't select any status check, and you use platform automerge, then GitHub might
> automerge PRs with failing tests!

With `platformAutomerge: false`, Renovate performs the merge and checks branch status first,
so a red or still-running build holds the PR from Renovate. The hive does not hold it: a PR
with the `hive-review` label merges once `Shell tests and coverage` is green, which was a
deliberate choice for faster merges. The cost of Renovate's own route is latency: its merges
land on Renovate's run cadence rather than the instant CI turns green.

The repo setting `allow_auto_merge` is also **off**, which blocks the same path independently.
Both guards must stay in place, or be replaced together — see below.

### If you ever want instant merges

Add the four `Build and push image (base|kde|xfce|gnome)` checks to the ruleset's required checks,
then set `platformAutomerge: true` and enable `allow_auto_merge` on the repo. That makes native
auto-merge safe *and* immediate, because GitHub now has real checks to gate on. Give
documentation-only pull requests those checks first: `build.yml` skips them, so as the
workflows stand a docs-only pull request would wait for the build checks forever. That is why
the ruleset requires only `Shell tests and coverage` today.

## Known blocked updates

An update whose build fails is **already held from Renovate**: `platformAutomerge` is off, so
Renovate does its own merging and waits for every branch check to pass. Renovate never merges a
red PR. The hive does not read the build checks, so it can merge a `hive-review` PR whose build
is still running or has failed, once `Shell tests and coverage` is green. Such a merge leaves
`main` red and the published image (`latest`) unchanged, and the next successful build
publishes again. To keep the hive off a PR, take the `hive-review` label off that PR. Either
way a broken upstream release needs **no `allowedVersions` pin** to keep it out, and adding
one would be actively harmful. A version pin stops Renovate opening PRs at
all, which removes the only signal that would tell you when the problem is fixed. That is how a
"temporary" hold becomes a year on an old dependency.

So the rule here is: **leave the PR open and red.** Renovate reuses one branch per package
range (`renovate/bootc-dev-bootc-1.x`), so when a newer version appears it updates that same
branch and rebuilds. Either the build fails again and nothing moves, or upstream fixed it, the
build goes green, and Renovate merges it on its own. The update clears itself; nobody has to
remember to go and check.

One limit on that. This repo sets `rebaseWhen: "conflicted"`, so Renovate refreshes the branch
when the *dependency* gains a new version, but does **not** rebase it onto a moved `main` unless
the branch actually conflicts. (The `main` ruleset requires an up-to-date branch, so a Renovate
branch that is behind `main` gets updated before GitHub lets it merge. `rebaseWhen` controls when
Renovate itself rebases, not when GitHub allows the merge.) So the self-clearing path covers an upstream fix, not a fix made
here: if the blocker is resolved on our side instead — say by building the missing library in
the image — the open PR may still be testing the old base and need a manual rebase before it
goes green.

The cost is that a red PR sitting open is meaningless unless the reason is written down. So
write it here.

Write each hold as its own `###` subsection headed `<package>, held at <version> since
<date>`, where `<version>` is the version the tree is still pinned to. `tests/check-invariants.sh`
fails when that version no longer appears in a `Containerfile` `ARG ..._VERSION=` line, so a
hold that has cleared cannot stay written up as live. Delete the subsection in the change that
clears it.

Nothing is held right now. The last hold was bootc, at v1.16.10 from 2026-09-03 to
2026-09-26: v1.16.11 started linking libselinux, which Arch does not ship. It cleared when the
`Containerfile` began building libselinux from source (see [What is tracked](#what-is-tracked)),
after which the Renovate PR (#143) went green and merged and the CI record (#168) was closed.
The full write-up is in this file's git history.

## The Dependency Dashboard

Renovate maintains an issue titled **Dependency Dashboard** listing everything it tracks and
everything pending. It is the main control surface.

It only exists because **Issues are enabled** on this repo. If Issues get turned off, the
dashboard silently disappears and there is no other place Renovate can put it.

Useful sections:

- **Open** — PRs already raised. Ticking one forces a rebase/retry.
- **Other Branches** — update branches that exist but have no PR yet. Ticking one forces the
  PR to be created. This section should normally be empty: `"prHourlyLimit": 0` stops branches
  being created faster than their PRs. If entries start accumulating here again, suspect
  `rebaseWhen` (see Gotchas) before anything else — a branch stranded without a PR is that
  bug's first symptom.
- **Detected Dependencies** — the full inventory Renovate sees, with available updates. The
  quickest way to confirm a new pin is actually being tracked.
- **Bottom checkbox** — requests a fresh Renovate run. This is the manual trigger.

## Common tasks

**Force a run now** — tick the last checkbox on the Dependency Dashboard.

**Check whether something is tracked** — open the dashboard and look under *Detected
Dependencies*. If a pin is not listed there, Renovate cannot see it.

**Add a new tracked version** that isn't a container image or an action — add an annotation
comment above it. The `customManagers:dockerfileVersions` preset in `renovate.json` reads it. No
`ARG` in the `Containerfile` uses one today (bootc has its own regex manager, see above), so
copy this shape:

```dockerfile
# renovate: datasource=github-releases depName=owner/repo
ARG SOMETHING_VERSION=v1.2.3
```

For a value inside a workflow file, add a custom regex manager to `renovate.json` instead —
the chunkah and cosign entries are the two worked examples.

**Validate config changes before pushing:**

```bash
npx --yes --package renovate renovate-config-validator renovate.json
```

Pin the package version (`renovate@43.280.4` or later) if `npx` resolves a stale cached copy —
an old validator will reject `managerFilePatterns` as unknown, which is a false positive.

**Stop a specific dependency from updating** — add a `packageRule` with
`"enabled": false` and `matchPackageNames`. Later rules win, so place it after the automerge
rule, as the shellcheck rule does.

## Gotchas

**This repo is a fork.** Renovate runs on the fork, not on `bootcrew/arch-bootc` upstream. The
`gh` CLI defaults to the *parent* repo, so `gh pr list` can show upstream's PRs and make it
look like Renovate is not running. Fix it once per clone:

```bash
gh repo set-default Danathar/arch-bootc
```

PR numbers in commit messages inherited from upstream refer to *upstream's* numbering, not
this fork's.

**`rebaseWhen` must not be `"never"`.** It is set to `"conflicted"`, which rebases a PR only
when it actually conflicts — keeping rebuild churn low, since each rebase costs a ~20 minute
four-flavor build. The `main` ruleset also requires an up-to-date branch
(`strict_required_status_checks_policy`), so a Renovate branch that is behind `main` gets updated
before it merges; `rebaseWhen` stays `"conflicted"` because it controls when Renovate itself
rebases, not when GitHub allows the merge.

Do not change it back to `"never"`. That value makes Renovate's branch worker return early
with `result: "no-work"` for *any* branch that already exists, before it reaches the automerge
step — so automerge silently stops working, and update branches that exist without a PR never
get one. The only thing that reaches past it is a Dependency Dashboard checkbox, which is an
explicit bypass in that code path. This repo hit exactly that on 2026-07-25: three green,
mergeable PRs sat unmerged across two Renovate runs with no error anywhere, and the logs showed
`rebaseWhen=never so skipping branch update check` followed by `"result": "no-work"` while the
same summary reported `"automerge": true`.

**Branches are not deleted on merge** (`delete_branch_on_merge` is off), so merged
`renovate/*` branches accumulate. Harmless, but they build up.
