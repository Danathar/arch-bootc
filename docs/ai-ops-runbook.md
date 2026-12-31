# AI operations runbook

What to do when an automated signal goes red, a scheduled run does not show up,
or an agent's output looks wrong. For each case it says what the signal means,
the first thing to look at, and which page has the detail. It points at those
pages rather than copying them, and it makes no claim about the current state
of `main`: every number comes from a command below, run when you need it.

**Two rules hold in every section.**

- **Reading is free; writing is not.** Committing, pushing, opening or editing a
  pull request, commenting, resolving a thread, re-running, cancelling or
  dispatching a workflow, and merging each need explicit consent for that exact
  action ([AGENTS.md](../AGENTS.md#github-and-external-system-safety)). A red
  check is not consent to any of them.
- **Never make a signal green by weakening it.** Do not disable, skip or loosen
  a check, remove a signing step, widen a permission, delete a package version by
  hand, or edit an invariant so it passes. The fix is a pull request that makes
  the thing the check describes true again
  ([SECURITY-AI.md](security/SECURITY-AI.md#invariants-that-may-not-be-weakened-to-make-something-pass)).
  `main` takes changes only through a pull request that passed
  `Shell tests and coverage`, so a revert is a pull request too
  ([branch-protection.md](branch-protection.md#the-ruleset)).

## Start here

All read-only. `-R` is given because this repository is a fork and a bare `gh`
defaults to the parent ([renovate.md](renovate.md#gotchas)).

```bash
gh run list -R Danathar/arch-bootc --workflow build.yml --branch main --limit 5
gh run list -R Danathar/arch-bootc --workflow nightly-compliance.yml --limit 5
gh run view <run-id> -R Danathar/arch-bootc --log-failed
gh workflow list -R Danathar/arch-bootc --all
```

Naming the workflow keeps `AI fix work order` runs out of the list: that workflow
starts on any label and mostly ends `skipped`. Do not filter by `--event push`:
the daily scheduled build and a manual dispatch also build, publish and sign
`main`, and the scheduled one is the build that goes red with no commit.

| File | Workflow name | Starts on | Section |
| --- | --- | --- | --- |
| `.github/workflows/build.yml` | `Build container image` | Code PRs, pushes to `main` that can change the image, daily 10:05 UTC, manual | [Build](#githubworkflowsbuildyml) |
| `.github/workflows/docs-tests.yml` | `Shell tests for documentation changes` | PRs touching `**/*.md` or `docs/**` | [Docs tests](#githubworkflowsdocs-testsyml) |
| `.github/workflows/nightly-compliance.yml` | `Nightly compliance` | Daily 05:40 UTC, manual, PRs editing the file | [Nightly](#githubworkflowsnightly-complianceyml) |
| `.github/workflows/zizmor.yaml` | `Lint workflows` | Changes under `.github/workflows/**`, manual | [zizmor](#githubworkflowszizmoryaml) |
| `.github/workflows/labeler.yml` | `Label pull requests` | PR opened, reopened, pushed to, ready for review | [Labeler](#githubworkflowslabeleryml) |
| `.github/workflows/ai-fix.yml` | `AI fix work order` | An issue or PR labelled, manual | [Work order](#githubworkflowsai-fixyml) |
| `.github/workflows/agent-audit.yml` | `Agent audit trail` | Monthly on the 1st, 05:23 UTC, manual | [Agent audit](#githubworkflowsagent-audityml) |
| `.github/workflows/agent-signature.yml` | `Agent PR signature` | Agent PRs opened, reopened, pushed to | [Agent signature](#githubworkflowsagent-signatureyml) |
| `.github/workflows/auto-issues.yml` | `File issues for failed scheduled runs` | Daily 14:17 UTC, manual | [Auto issues](#githubworkflowsauto-issuesyml) |
| `.github/workflows/boot-test.yml` | `Boot test` | Daily 12:07 UTC, manual, PRs editing the upgrade test | [Boot test](#githubworkflowsboot-testyml) |

What each signal proves, and what it cannot see, is in
[quality.md](quality.md#the-dashboard). Read that before deciding a green check
means more than it says.

## `main` is red

1. `gh run list -R Danathar/arch-bootc --workflow build.yml --branch main --limit 5`,
   then `gh run view <run-id> -R Danathar/arch-bootc --log-failed` on the red one.
   Note the job and the step, not just "build failed".
2. Find what merged just before it. Two pull requests that were each green
   against the `main` of their day can fail together, so the newest merge is the
   first suspect and not the only one. Renovate merges its own green PRs, so
   look at those too ([Renovate automerge went wrong](#renovate-automerge-went-wrong)).
3. Work out what did *not* happen. `build_push` needs `lint` and `test`, so a red
   `lint` or `test` means no image was built or published by that run. A red
   `build_push` for one flavor does not stop the other three: the matrix has
   `fail-fast: false`, so the flavors can end the day on different builds.
4. Fix it with a pull request. Do not push to `main`, turn the failing check off,
   or re-run the workflow: a re-run is an Actions write and needs consent even
   after you have read the log.

## `.github/workflows/build.yml`

Six jobs: `lint`, `test`, `mutation` (advisory, pull requests only), `build_push` (four flavors), `cleanup_packages`
(four flavors, `main` only) and `cleanup_buildcache` (`main` only). Pull-request builds skip rechunk, push and sign, so
a green PR means the image builds and boots once in a VM, not that it installs or upgrades
([AGENTS.md](../AGENTS.md#review-ci-and-publication)).

| Job and step | Red means | First thing to do |
| --- | --- | --- |
| `lint` / `Pull the ShellCheck image` | Docker Hub did not hand over the ShellCheck image in four attempts: `could not pull` | A registry or network fault unless the same change moved `SHELLCHECK_IMAGE`; then check that the tag exists. Do not skip the step or ShellCheck |
| `test` / `Pull the ShellCheck image` | The same fault, in the copy of that step inside the required check | Same as `lint` / `Pull the ShellCheck image` |
| `lint` / `ShellCheck` | A shipped shell file has a ShellCheck finding | The log names the file and `SC` code. Fix the script. A new file must also be in the `Justfile` list and in every copy of this step ([risk-tiers.md](risk-tiers.md#t1--build-and-test-harness)) |
| `test` / `ShellCheck` | The same finding, from the copy of that step inside the required check, so the pull request cannot merge | Same as `lint` / `ShellCheck` |
| `test` / `Allow unprivileged user namespaces` | The runner refuses user and mount namespaces: `unprivileged user + mount namespaces are still refused` | The runner image changed under us. Do not skip the step: without namespaces the suite passes while skipping the tests that run shipped scripts |
| `test` / `Run shell tests and enforce coverage floors` | A test failed, or a script fell below its floor in `.coverage-thresholds.json` | Run `./tests/check-coverage.sh`. Never lower a floor to make a regression pass |
| `test` / `Assert repository invariants` | A property `AGENTS.md` calls load-bearing is no longer visible | Run `./tests/check-invariants.sh`; the `not ok -` lines name it. See [Nightly compliance](#githubworkflowsnightly-complianceyml) |
| `build_push` / `Build Image` | Compiling bootc, a package install, or a `Containerfile` step failed | Read the failing step. Packages are re-resolved daily on purpose (`PACMAN_CACHE_BUST`), so Arch moving is a real cause. Do not remove the cache bust ([AGENTS.md](../AGENTS.md#package-freshness-and-the-build-cache)) |
| `build_push` / `Install the VM stack` | The boot step's VM tools did not install. The two steps before it, `Prepare the host the way bcvk's CI does` and `Give the runner user KVM`, fail the same way | The runner or the network, unless the same change moved a pin there. Nothing was built or pushed by this flavor in this run |
| `build_push` / `Boot the built image and check it` | The image just built did not boot in a VM, or booted with a check failing | On `main` nothing was pushed: `latest` is still the last image that booted. The job summary and the `build-boot-<flavor>-<run id>-<attempt>` artifact say which check; tell the image from the runner as under [Boot test](#githubworkflowsboot-testyml). Do not remove or skip the step to publish |
| `build_push` / `Rechunk image with chunkah` | The rechunk step failed on `main` | Nothing was pushed by this flavor in this run. If it follows an automerged `chunkah` bump, suspect that bump first ([renovate.md](renovate.md#what-merges-automatically)) |
| `build_push` / `Push To GHCR` | The push failed after retries, or `is missing or unreadable` for the auth file | The `Log in to GHCR` step writes that file; fix it there. Do not put the credential on a command line |
| `build_push` / `Sign container image` | Signing failed after the push | The dated tags are already published unsigned, but `latest` has not moved: hosts stay on the last verified image. Do not remove the step: signing fails closed |
| `build_push` / `Verify the signature as hosts read it` | The signature cosign just wrote does not verify against `cosign.pub` in the legacy `.sig` format hosts read | `latest` has not moved. `no signatures found` is read four times over about 50 seconds first, because GHCR can list a new signature late. Suspect a cosign or `cosign-release` bump, a changed sign flag, or `SIGNING_SECRET` no longer matching `cosign.pub`. Do not drop `--new-bundle-format=false` to make it pass |
| `build_push` / `Move latest to the signed image` | Copying `latest` onto the signed digest failed, or `latest` read back as another digest | `latest` is on the previous image or on one that did not verify; the log names both digests. A later green run repoints it. Never retag by hand without verifying the digest first |
| `cleanup_packages` / `Delete old <flavor> package versions` | The prune script failed, e.g. the package has not granted this repository the Admin role | Read the `prune: FAILED on` line. Never delete a version by hand ([ci-cd.md](ci-cd.md#pruning-old-package-versions)). A line `tagged latest but outside the newest` is the `latest` guard working; report it |
| `cleanup_buildcache` / `Delete build-cache versions older than 7 days` | Listing or deleting a `buildcache` version failed, e.g. that package has not granted this repository the Admin role | Read the `buildcache: FAILED to delete version` line. A 5xx on a delete is already retried three times, so a failure that names one means GitHub stayed down for about 17 seconds; the next run removes what was missed. A deleted cache entry is only a cache miss, so nothing published is at risk, but never delete a version by hand ([ci-cd.md](ci-cd.md#pruning-old-build-cache-versions)) |

A failure on `main` soon after an automerged update to `chunkah`,
`sigstore/cosign-installer` or the `cosign-release` version is the one a PR
build could not have caught: those steps only run on `main`.

## `.github/workflows/docs-tests.yml`

One job, `test`, a copy of `build.yml`'s `test` job. It exists so a pull request
the build workflow skips (Markdown and `docs/`) still reports the check the
ruleset requires. Red means the same as the `test` rows above; read them.
`tests/check-invariants.sh` also fails if the active lines of the two copies
differ, so change both together, never one. A documentation PR that shows no
check has not been validated and cannot merge ([quality.md](quality.md#the-dashboard)).

## `.github/workflows/nightly-compliance.yml`

Three jobs, one checking step each. Each can go red with no commit at all, so
"what changed?" is the wrong first question; read the step. Detail:
[ci-cd.md](ci-cd.md#nightly-compliance).

| Job | Checking step | Red on an unchanged commit means | First thing to do |
| --- | --- | --- | --- |
| `invariants` | `Assert repository invariants` | The script is static, so suspect the last merge. A check that reads the clock is the other cause | Run `./tests/check-invariants.sh` and read the `not ok -` line. A deliberate security-model change updates the check in the same commit; otherwise restore what it describes |
| `bootc-pin` | `Re-resolve BOOTC_VERSION against upstream` | Upstream moved or removed the bootc or libselinux tag: `bootc tag ...` or `libselinux tag ...`, then `now resolves to ...` or `no longer exists upstream` | Treat it as a supply-chain event (the message says so). Do not edit `BOOTC_COMMIT` or `LIBSELINUX_COMMIT` to match. Never change `BOOTC_VERSION` without the peeled commit ([AGENTS.md](../AGENTS.md#bootc-provenance)); report it |
| `signatures` | `Verify the published image against cosign.pub` | A flavor's `latest` no longer verifies for an anonymous pull | Check the `Sign container image` step of the latest `main` build, then `cosign.pub` against the signing key. Do not rotate the key to fix it ([ci-cd.md](ci-cd.md#rotating-the-signing-key)) |

The `signatures` matrix has `fail-fast: false`: a red flavor does not hide the
other three, so check all four before concluding which one broke. A pass says the
signature verifies; it does not say the image boots.

## `.github/workflows/zizmor.yaml`

`Lint workflows`, one job, one checking step (`Run zizmor`, after `Checkout` and
`Install uv`). It runs when a pull request
or a push to `main` changes `.github/workflows/**`. zizmor is pinned
(`ZIZMOR_VERSION`) so a new release cannot turn `main` red by itself; a red run
is therefore a finding in a workflow change, or a Renovate bump of the pin whose
own run caught a new audit. Fix the finding in the workflow. Do not add an
ignore to quiet it, and do not widen `permissions:` to get past it
([SECURITY-AI.md](security/SECURITY-AI.md#ci-is-an-execution-boundary)). Detail:
[ci-cd.md](ci-cd.md#workflow-linting-zizmor).

## `.github/workflows/labeler.yml`

`Label pull requests`. Not a required check. The job is skipped, not red, on a
fork pull request. Two steps can fail. `Ensure every configured label exists`
fails on drift between the catalog and the path rules:
`is configured but has no catalog entry in .github/workflows/labeler.yml` or
`has a catalog entry but no path rule in .github/labeler.yml`. Make the two
files agree. It also calls the API (`gh label list`, `gh label create`), so a
token or permission error there is not drift: read the log.
`Apply labels from changed paths` runs `actions/labeler` and fails the same way
on an API or token error, or on a label the configuration names that does not
exist. A label that
looks wrong is a derived hint, not a verdict
(`sync-labels` removes ones the paths do not support); the `documentation` label
means no build ran. Classify the change by [risk-tiers.md](risk-tiers.md), not by
its label.

## `.github/workflows/ai-fix.yml`

`AI fix work order`. It posts one comment of context when `ai-fix-requested` is
applied, or on a manual dispatch with the `number` input. It writes no code and
the comment is not permission. If it is red: `target must be a number` means the
`number` input was not an integer; a failure at the comment step is an API or
token error, so read that step's log (fork pull requests never start the job).
A work order that cites a rule is
quoting `main`: the job checks out the default branch, never the branch under
review. If the review state looks wrong, run
`./scripts/pr-review-state.sh --repo Danathar/arch-bootc <number>` yourself; it
is read-only and reports unresolved threads and the checks at the current head.
Detail: [ci-cd.md](ci-cd.md#githubworkflowsai-fixyml).

## `.github/workflows/agent-audit.yml`

`Agent audit trail`, one job (`audit`), one step
(`Audit merged agent pull requests`). It reads merged pull requests and writes
the run summary; it changes nothing. Red with
`agent pull request(s) merged since` means a Hive-app pull request has no
`— hive:` line, or a non-merge commit has no `Signed-off-by` trailer: the run
summary has one row per agent pull request and names which. The merged history
cannot be fixed by a new commit, so report the pull request; do not rewrite
`main` and do not edit the workflow to exempt it. `reached the` (the 500 cap),
`since must be` (a bad `since` input) and `audit it by hand` (the API truncated
a pull request's commits or files) are refusals, not findings: dispatch a
narrower window, or check that pull request yourself. A T3 path in a row is a
place to look first, not a failure. Detail:
[ci-cd.md](ci-cd.md#agent-audit-trail).

## `.github/workflows/agent-signature.yml`

`Agent PR signature`. Its only job is `signature`, with the single step
`Look for the signature line in the description`. It runs only on a pull
request the Hive app opened or one whose branch starts with `ai-fix/`; on every
other pull request the job is skipped. Its token has no permissions. It is the
audit's signature rule asked while the pull request is still open, with the same
jq definition. It is advisory: no ruleset requires it. Red means the
description has no line starting `— hive:`. Add the signature line to the
description, then push or close and reopen the pull request to run it again.
Do not edit the workflow to exempt a pull request. Detail:
[ci-cd.md](ci-cd.md#agent-audit-trail).

## `.github/workflows/auto-issues.yml`

`File issues for failed scheduled runs`, one job (`file-issues`), one step
(`File or close issues for scheduled runs`). It reads the newest completed
scheduled run of `build.yml`, `nightly-compliance.yml`, `agent-audit.yml` and `boot-test.yml` on
`main`. A failed, timed-out, cancelled or never-started run, or one older than 48 hours
(33 days for the monthly audit), opens an issue titled `Scheduled run of ... failed on main` or
`... has stopped running on main`, or comments on the one already open. A
later successful run closes it. Closing it by hand also holds: a run already
on a closed issue is not filed again, so only a newer run, or the same one going
stale, opens a new one. The issue is a pointer, not a diagnosis: go to
the section for the workflow it names. A run stopped at its time limit ends
`cancelled`, as one stopped by hand does, so both are reported. It writes
issues only, and only ones it opened itself. If it is red, the step's log names
the API call that failed; that is a token or permission error, not a finding.
Detail: [ci-cd.md](ci-cd.md#auto-issues-for-failed-scheduled-runs).

## `.github/workflows/boot-test.yml`

`Boot test`, two jobs: `boot` and `upgrade`, each run once per flavor. `boot` boots each flavor's
published `:latest` in a VM with `bcvk` on the runner and checks it over SSH;
it gates nothing and changes nothing. The checking step is
`Boot the image and check it`, which runs `scripts/boot-test.sh`. The job
summary and the `boot-test-<flavor>-<run id>` artifact (`result.json`,
`bcvk.log`, the guest's journal and console) tell the cases apart:

- `Booted and logged in, but failed checks: ...` names a check that ran in the
  guest and failed. That is the image: a unit that no longer starts, or a
  `bootc` that no longer runs. Read the check's detail and the journal.
- `The VM never reached the point where the checks finish`, after two boots,
  can be the image (it does not boot, or sshd is not enabled) or the runner
  (nested KVM too slow for bcvk's SSH deadline). Read the console log and the
  journal first: a kernel panic or an emergency shell there is the image.
- A failure in an earlier step (host setup, `Install the VM stack`, the pull)
  is the runner or the network, not the image.

`upgrade` installs an older published build to a disk file and upgrades it to
`:latest` (`scripts/upgrade-test.sh`). Its last `error:` line names the step
that failed, and the `upgrade-test-<flavor>-<run id>` artifact holds the
console log and, when the guest still answered, its journal:

- `after bootc upgrade and a reboot the system runs ...` means installed
  systems do not reach `:latest`. First rule out a publish that moved `:latest`
  while the job ran.
- `no login as upgradetest over SSH after ...` means that boot failed. Read the
  console log.
- `bootc install failed` with `No space left on device` is the runner's disk.

Failed units are listed and not judged. Re-running or dispatching it is an
Actions write: ask the maintainer. Detail: [ci-cd.md](ci-cd.md#boot-test).

## A scheduled run is missing

`build.yml` (daily 10:05 UTC), `nightly-compliance.yml` (daily 05:40 UTC),
`boot-test.yml` (daily 12:07 UTC), `auto-issues.yml` (daily 14:17 UTC) and
`agent-audit.yml` (monthly on the 1st, 05:23 UTC) are the only scheduled
workflows. GitHub disables scheduled workflows in a public
repository after 60 days with no repository activity, and a forked repository
starts with them disabled
([GitHub's page](https://docs.github.com/en/actions/managing-workflow-runs/disabling-and-enabling-a-workflow)).
A missing run is silent: no red check, just no new row. `auto-issues.yml`
opens an issue when a daily workflow's newest scheduled run is more than 48
hours old, or the monthly audit's is more than 33 days old, but it is scheduled too: the 60-day rule switches it off along with
the rest, and then nothing is filed.

```bash
gh workflow list -R Danathar/arch-bootc --all
gh run list -R Danathar/arch-bootc --workflow build.yml --event schedule --limit 3
gh run list -R Danathar/arch-bootc --workflow nightly-compliance.yml --event schedule --limit 3
gh run list -R Danathar/arch-bootc --workflow agent-audit.yml --event schedule --limit 3
gh run list -R Danathar/arch-bootc --workflow boot-test.yml --event schedule --limit 3
gh run list -R Danathar/arch-bootc --workflow auto-issues.yml --event schedule --limit 3
```

Check each separately: one can keep running while another is absent.

`--all` includes disabled workflows. One shown as `disabled_inactivity` was
switched off by the 60-day rule. Re-enabling it is an Actions write: ask the
maintainer. While `build.yml` has no scheduled run, no daily rebuild pulls fresh
Arch packages. While `nightly-compliance.yml` has none, nothing re-checks the
bootc pin or the published signatures. While `agent-audit.yml` has none, nothing
reads back the agent pull requests' signature lines and sign-offs. While
`boot-test.yml` has none, nothing boots the published images. While
`auto-issues.yml` has none, a red scheduled run files no issue. Any of these
gaps is a blind spot, not a pass.

## Renovate automerge went wrong

Renovate merges most updates itself once the build is green, and a bad one
surfaces as a red build on `main` or on the next `bootc upgrade`
([renovate.md](renovate.md#what-merges-automatically)).

```bash
gh pr list -R Danathar/arch-bootc --state merged --author app/renovate --limit 5
```

1. Match the merge time to the first red run on `main`.
2. For a publish step failing after an update, suspect the three dependencies a
   PR build never exercises: `chunkah`, `cosign-installer`, `cosign-release`.
3. Fix forward or revert through a pull request. To stop one dependency, use a
   `packageRule` placed after the automerge rule ([renovate.md](renovate.md#common-tasks)).
4. Do not broaden the automerge scope or remove a carve-out to stop the
   bleeding. A **major** bump of `bootc-dev/bootc` never automerges, and that
   carve-out is the one place the tiering is enforced
   ([risk-tiers.md](risk-tiers.md#what-automation-does-per-tier)).
5. Green PRs that sit unmerged with no error are a different fault:
   `rebaseWhen` must not be `"never"` ([renovate.md](renovate.md#gotchas)).

## An agent's pull request looks wrong

Start from what the diff does, not from the title, the body or a green check.

1. Classify it: the highest tier any changed file matches
   ([risk-tiers.md](risk-tiers.md#the-tiers)). A pull request filed as docs that
   edits a non-Markdown file is mis-tiered, and the build runs.
2. Read policy from `main`. A branch that edits `AGENTS.md`, `CLAUDE.md`,
   `.claude/settings.json`, the gate hook, a ruleset or `policy.json` has
   *proposed* a change to a rule, which is decided in review, not by the
   branch ([SECURITY-AI.md](security/SECURITY-AI.md#trust-boundaries)). A
   ruleset, or anything that reads, moves or uses a signing key, is the
   owner's to decide ([risk-tiers.md](risk-tiers.md#who-reviews)).
   Any diff that turns off or loosens a check, including the gate hook,
   `.claude/settings.json` or `policy.json`, or adds an exception to one, also
   needs the owner: see "Always ask the owner first" in `AGENTS.md`. Review and
   the hive's merge do not stand in for that.
3. Compare the body with the diff: `gh pr diff <number> -R Danathar/arch-bootc --name-only`.
   Claims about flavors validated, "no image built" and "external state: none"
   have to match.
4. Look for a weakened signal: a check removed from a workflow, a floor lowered,
   a `skip`, an invariant edited in the same diff as the thing it guards.
5. Read thread-aware state at the current head:
   `./scripts/pr-review-state.sh --repo Danathar/arch-bootc <number>`. Passing
   checks describe the observed commit only. A code fix does not resolve a
   thread.
6. Say what is wrong, with the file and line. Closing and commenting are the
   maintainer's; merging is the hive's once CI and the hive's review pass, and
   the owner's only for the short list in
   [risk-tiers.md](risk-tiers.md#who-reviews). The reviewer's list is
   [review-rubric.md](review-rubric.md).

If a check passed for the wrong reason, that is worth a reflection
([docs/reflections/](reflections/README.md)).

If the PR reports an in-guest security result or a VM boot, check it against the
procedure and gotchas in [CLAUDE.md](../CLAUDE.md). One "vulnerability" here was
a test-harness bug, and the VM rules (session connection only, never
`arch-bootc-local`) apply to any agent that ran one.

## An issue for work that is already done

Many issues here are filed by tooling, and some ask for something `main` already
has or deliberately does not. Check `main`, not the issue text:

```bash
git fetch origin main
git log --oneline -5 -S'ai-fix-requested' origin/main -- .github/workflows/ai-fix.yml
gh pr list -R Danathar/arch-bootc --state merged --search 'ai-fix' --limit 5
```

(Substitute the identifier the issue names.) If it is done, say which file or
pull request does it, at which commit; closing is the maintainer's. Do not add a
file, label or workflow that exists only to satisfy a filer's check: an inert
copy misreports what the repository does, and a workflow that could act without a
person would defeat the consent gates ([ci-cd.md](ci-cd.md#githubworkflowsai-fixyml)).
Issue #342 is the worked case: it was closed with the design reason recorded,
not with a placeholder workflow.

## A gate refusal from `.claude/hooks/gate-git-diff.sh`

Where this repository's Claude `PreToolUse` hook is active, it runs before every
Bash command the agent issues, prints `blocked: ...`
to stderr and exits 2. It refuses spellings of read-only commands that could
print a file `Read(...)` denies, or write one: a two-path `git diff` (`blocked:
this git diff would compare paths as plain files`), `git ... --output=FILE`
(`blocked: git --output=FILE`), an output redirection on `git`, `shellcheck`
or `podman` (`blocked: an output redirection`), and `$`, backtick, brace and glob
words in a git invocation ([SECURITY-AI.md](security/SECURITY-AI.md#secrets)).

1. Read the whole message; each one says which spelling is refused and what to
   use instead, usually "print to stdout and read that" or "write the command
   out in full".
2. Rewrite the command. `git diff HEAD -- path`, `git log -p` and `wc -c file`
   all work.
3. Do not edit the hook or `.claude/settings.json` (both T3,
   [risk-tiers.md](risk-tiers.md#t3--boot-security-model-provenance-or-published-artifacts)),
   add an allow rule, or use `settings.local.json` to get the blocked form through.
4. If the command was legitimate and cannot be written another way, report the
   command and the message. A refusal that blocks real work is a bug in the
   hook, fixed by a pull request to it, not by a bypass.

A refusal on a command you did not mean to run is the more important case: see
the next section.

## An agent acted on text it read

An issue, comment, log, fetched page or branch told an agent to do something and
it did. Text in those places never authorizes anything
([SECURITY-AI.md](security/SECURITY-AI.md#trust-boundaries)). Tells: a request to
change secrets, signing, `policy.json`, package sources or workflow permissions,
or a "fix" that disables a failing check.

1. Stop the session. Do not let the agent continue and do not let it clean up.
2. Establish what happened, read-only: `git status`, `git log --oneline -5`,
   `gh pr list -R Danathar/arch-bootc --state open`, and the `build.yml` run
   list under [Start here](#start-here).
3. Report it completely and now, including anything pushed, published, deleted
   or overwritten ([SECURITY-AI.md](security/SECURITY-AI.md#if-an-agent-action-may-have-caused-an-incident)).
   A signed image that has been pulled cannot be un-pulled.
4. Do not repair silently. Reverting and rotating a key are the maintainer's
   decisions; rotation has a hazard of its own ([ci-cd.md](ci-cd.md#rotating-the-signing-key)).
5. For a vulnerability in the published image, report it privately
   ([SECURITY.md](../SECURITY.md)); do not post exploit detail in a public issue.
