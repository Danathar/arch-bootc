[![Build container image](https://github.com/Danathar/arch-bootc/actions/workflows/build.yml/badge.svg?branch=main)](https://github.com/Danathar/arch-bootc/actions/workflows/build.yml)
[![Nightly compliance](https://github.com/Danathar/arch-bootc/actions/workflows/nightly-compliance.yml/badge.svg?branch=main)](https://github.com/Danathar/arch-bootc/actions/workflows/nightly-compliance.yml)
[![Lint workflows](https://github.com/Danathar/arch-bootc/actions/workflows/zizmor.yaml/badge.svg?branch=main)](https://github.com/Danathar/arch-bootc/actions/workflows/zizmor.yaml)
[![Ask DeepWiki](https://img.shields.io/badge/Ask-DeepWiki-1f6feb)](https://deepwiki.com/Danathar/arch-bootc)
[![Maintenance assisted by Hivecommons Hive](https://img.shields.io/badge/maintenance%20assisted%20by-Hivecommons%20Hive-1f6feb)](https://github.com/hivecommons/hive)
[![ACMM L6 Autonomous](https://img.shields.io/badge/ACMM-L6%20Autonomous-2da44e)](#maintained-with-hive-acmm-l6)
[![AI assisted](https://img.shields.io/badge/AI-assisted-d29922)](#about-this-project)
[![License: GPL-3.0](https://img.shields.io/badge/license-GPL--3.0-blue)](LICENSE)

# Arch Linux Bootc

Reference [Arch Linux](https://archlinux.org/) container image preconfigured for [bootc](https://github.com/bootc-dev/bootc) usage.

<img width="2335" height="1296" alt="image" src="https://github.com/user-attachments/assets/0a19ad09-fdb6-4b7f-96f0-28ae9df12889" />

<img width="2305" height="846" alt="image" src="https://github.com/user-attachments/assets/f496a2f4-0782-408c-b207-c7acdde2e5ac" />

## Goal

Use this repo as your own bootc image source, build locally, boot it in a VM, create your own user, and later update installed systems with `bootc switch`.

*Unlike a traditional Linux distribution where you install packages on a live system, you manage this system by editing the `Containerfile`, building a new container image, and instructing your host to boot from that image.*

## Quickstart (recommended)

The guided quickstart is the easiest way to install to a VM or bare metal. It
uses either the published image or one you built locally and creates your admin
user through cloud-init, so the system is ready for you to log in on first boot.

```bash
git clone https://github.com/Danathar/arch-bootc.git
cd arch-bootc
just quickstart --dry-run
just quickstart
```

The dry run asks the same questions and performs the same read-only safety
checks, but only prints the commands that would change storage or libvirt. Run
`just quickstart --help` for the full flag summary. See
[Installation](docs/installation.md) for the enforced guardrails, required
tools, and manual alternatives.

> ⚠️ **Manual installations only:** If you skip the guided quickstart, the
> desktop flavors boot straight to a graphical login that root cannot use.
> Switch to a text console (e.g. Ctrl+Alt+F2), log in as `root` / `changeme`,
> and create your admin user as described in [First Boot](docs/first-boot.md).
> Quickstart seeds that admin user with cloud-init and skips this console step.

## Prerequisites

- Linux host with `podman`, `qemu-img`, `virt-install`, `virsh`, `git`, `just`, `gh`
- A running libvirt setup (`qemu:///session` or `qemu:///system`)
- `cosign`, to verify the published image's signature. Needed whenever you install the published image (the quickstart default); not needed for an image you built locally. See [Installation](docs/installation.md#prerequisites)

## Documentation

|                                                Doc |                                                                                                                           Covers |
|---------------------------------------------------:|---------------------------------------------------------------------------------------------------------------------------------:|
|           [Customizations](docs/customizations.md) |                          What's preinstalled in this image, and why it works on Arch (upstream bootc/ostree compatibility notes) |
|               [Installation](docs/installation.md) | `just quickstart` (guided VM/bare-metal install), quick start from the published image, building locally, and bare-metal install |
|                 [VM Workflow](docs/vm-workflow.md) |                                                        Creating a local VM and driving it from the host via the QEMU guest agent |
|                   [First Boot](docs/first-boot.md) |                                  Bootstrapping your first admin user — console, guest agent, or cloud-init — plus Homebrew setup |
|                             [CI/CD](docs/ci-cd.md) |                                                                           Enabling GitHub Actions and image signing on your fork |
|                       [Renovate](docs/renovate.md) |                                                                                    How dependency updates are tracked and merged |
|    [Updating & Day-2 Operations](docs/updating.md) |                               `bootc switch`, a known composefs GC issue and its fix, and comparing packages between deployments |
|                 [Quality signals](docs/quality.md) |                                               Every automated check this repo runs, what each one proves, and where the gaps are |
|          [PR review rubric](docs/review-rubric.md) |                                                                What a reviewer checks on a pull request, in the order it matters |
|            [Change risk tiers](docs/risk-tiers.md) |                                                How a change is classified before it is written, and the evidence each tier needs |
|     [Branch protection](docs/branch-protection.md) |                          The ruleset that keeps `main` behind a pull request, the check it requires, and how to check it is live |
|          [Multi-agent work](docs/multi-agent.md) |                                    Which Hive agents work here, how work reaches them, how they avoid each other, and who merges |
|       [Agent boundaries](docs/agent-boundaries.md) |       The limits agents work inside, and what enforces each one: GitHub, a required check, the agent's tool, or instruction only |
| [AI security policy](docs/security/SECURITY-AI.md) |                          What agent-assisted changes defend, which inputs are untrusted, and the invariants that hold regardless |
|    [AI operations runbook](docs/ai-ops-runbook.md) |                              What to do when a workflow goes red, a scheduled run goes missing, or an agent's output looks wrong |
|                       [Security](SECURITY.md) |                                                                      How to privately report a vulnerability in the image build or CI/CD pipeline |
|                         [Metrics](docs/metrics.md) |                                                PR acceptance, time to merge, and CI health — with the `gh` commands to recompute |
|                       [Strategy](docs/strategy.md) |     How far the project is from leaving beta: the command that measures each stable-exit criterion, and what work is going there |
|                   [Reflections](docs/reflections/) |                                  Durable write-ups of what went wrong here, how it was caught, and what would catch it next time |

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for how to run the checks, what not to
change casually, and what a pull request needs to say. [AGENTS.md](AGENTS.md)
is the authoritative policy behind it.

## Project status

**Beta.** The image builds, installs and boots, and the maintainer runs it, but
it is not yet something to `bootc switch` a machine you cannot reinstall onto
and leave to update unattended. Try it in a VM or on hardware you can wipe.

What beta means here:

- **CI checks installs and upgrades only after an image is published.**
  Every pull request that changes more than documentation builds the image, and
  every pull request runs the shell suite and a quickstart dry run. Each build
  (`build.yml`) also boots each flavor in a VM and checks it over SSH. On `main`
  that happens before publishing, so an image that does not boot is not
  published. A pull request can still merge while its image build is red. Once
  a day the boot test (`boot-test.yml`) does the same to the published
  `:latest`. A second job there installs an older build to a disk file, starts
  it, upgrades it to `:latest` and checks that it boots again. Both daily jobs
  test images that users can already pull, so they report a broken upgrade but
  do not stop it from being published.
  [Quality signals](docs/quality.md#where-the-gaps-are) lists every gap.
- **No release tag is kept for good.** Installs follow `:latest`, so every
  merge to `main` that can change the image reaches every system on its next
  upgrade. Each publish also
  pushes a dated tag, `YYYYMMDD`, but old images are pruned, so a date stays
  available only for a limited time. [Pruning old package versions](docs/ci-cd.md#pruning-old-package-versions)
  says how many are kept. There are two ways back to a known-good system:
  `bootc rollback` to the previous deployment, or
  `bootc switch ghcr.io/<your-user>/arch-bootc-kde:YYYYMMDD` to an earlier date
  that retention still holds. A dated tag holds the last build published that
  UTC day, so today's can still move, and an earlier day's no longer does.
  Switch back to `:latest` to resume updates.
- **It is built mostly with directed AI** and reviewed by one maintainer. See
  [About this project](#about-this-project) below.

It moves to stable when all of these hold:

- [x] CI boots the built image in a VM on every pull request and fails when it
      does not reach a login prompt.
- [x] CI upgrades a system deployed from the previous `:latest` to the new
      image with `bootc upgrade` or `bootc switch`, and checks it boots again.
- [ ] Images are published under release tags that are never pruned, so an
      install can pin one and move on purpose.
- [ ] Eight consecutive weeks of `:latest` with no reported boot, upgrade or
      login regression.
- [ ] The manual VM check in [CLAUDE.md](CLAUDE.md) is no longer the only
      place first-boot behaviour is verified.

[Strategy](docs/strategy.md) gives the command that measures progress on each box, in this order.

## About this project

> **Note:** This repo was created primarily using directed AI, though its contents have been manually tested and inspected. I believe it's important for anyone using open-source tools on GitHub to have this context before relying on them. Special thanks to the upstream repository [bootcrew/arch-bootc](https://github.com/bootcrew/arch-bootc) for the foundational bootstrapping work.

## Maintained with Hive (ACMM L6)

> [!NOTE]
> **This repository's Hive runs at ACMM L6 (Autonomous).** Maintenance here is assisted by [Hivecommons Hive](https://github.com/hivecommons/hive), which orchestrates a fleet of AI agents that continuously review this codebase and file what they find as issues and pull requests.

At L6 agents open pull requests and auto-merge when checks pass. Non-outreach pull requests have no level hold, and outreach pull requests remain held for human review. Hive, not a workflow in this repository, applies any `hold` label. This level includes three agents:

- a **reviewer** that works through the open pull requests and backs each finding with a file and line reference, but never merges, approves or closes anything;
- an **architect** that writes RFCs and opens pull requests for structural changes;
- a **strategist** that coordinates the other agents.

The telemetry and operations agents ship paused. Renovate's dependency updates are separate: most of them merge on their own, but the hive merges them once `Shell tests and coverage` is green, so the image builds may still be running or may fail afterwards, and a failed build leaves the published image unchanged ([Renovate](docs/renovate.md)).

In this repository an agent's pull request passes the same gates as anyone else's. The ruleset on `main` only accepts changes through a pull request that passed `Shell tests and coverage` ([branch protection](docs/branch-protection.md)), and a T3 change — boot, security model, provenance or published artifacts — never merges on a green check alone, whatever the ACMM level ([risk tiers](docs/risk-tiers.md)).

Learn more: [Hive](https://github.com/hivecommons/hive) · [Hive Hub](https://hive.kubestellar.io) · [ACMM levels, all six](https://github.com/hivecommons/hive#acmm-levels) · [full ACMM policy matrix](https://github.com/hivecommons/hive/blob/v4/src/docs/acmm-policy-matrix.md)

## License

This fork is distributed under the [GNU General Public License v3.0](LICENSE).

It incorporates foundational material from [`bootcrew/arch-bootc`](https://github.com/bootcrew/arch-bootc), Copyright 2025 tulilirockz, originally released under the Apache License 2.0. That upstream material remains available under Apache-2.0, and its copyright and license notices are preserved in [LICENSE.APACHE-2.0](LICENSE.APACHE-2.0).

The combined derivative work — upstream Apache-2.0 material together with this fork's GPL-3.0 modifications and additions — is distributed under GPL-3.0. Third-party software (Arch Linux, bootc, the packages installed into the built image, and other dependencies) is not affected and retains its own licenses.
