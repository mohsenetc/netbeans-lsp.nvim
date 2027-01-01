# Release evidence (local)

Local evidence for the next tagged release of
[netbeans-lsp.nvim](../README.md). This document separates **passed local
acceptance** from **pending release-candidate gates**. It is not hosted or
remote acceptance, and no release version or candidate SHA has been invented.

## Release metadata

| Field | Status |
| --- | --- |
| Final version / tag | Pending maintainer selection after reviewing remote tags and releases |
| Merged candidate SHA on `origin/main` | Pending merge through PRs; not recorded yet |
| Tested local tree | `feat/prepare-for-release` at `88765b3f2fc1cd9530aad884b74a19744e1040de` plus uncommitted working-tree changes |
| Hosted Linux CI | Pending branch push/PR; GitHub Actions has not run yet |
| Remote install acceptance | Pending merged candidate SHA and published tag |

## Local environment

| Component | Version / detail |
| --- | --- |
| Platform | macOS 27.2.1, Darwin 27.2.0, ARM64 (Apple M1) |
| Neovim | 0.13.0 and pinned 0.12.6 |
| Apache NetBeans bundle | 32.0.1 from Apache VSIX `apache-netbeans-java-32.0.1.vsix`; downloaded SHA-512 matched the pinned checksum |
| Server JDK | Amazon Corretto 21.0.8 (`21.0.8-amzn`); managed JDK acceptance used Eclipse Temurin 21.0.13.1 |
| Gradle / Maven runtime JDK | Eclipse Temurin 17.0.21.1 (fixtures target Java 17) |
| Build tools | Gradle 8.8 (wrapper/distribution); Maven 3.9.6 host and PetClinic Maven wrapper 3.10.2 |
| Fixtures / projects | Public Maven, Gradle, archive, JUnit, Lombok fixtures; Lombok 1.18.48; Spring PetClinic `3be767b` (Spring Boot 4.2.0) |
| nvim-dap | Disposable checkout used for PetClinic and debug integration |

All fixtures, generated state, caches, logs, and temporary downloads were in
disposable directories outside the repository. No repository logs, build
outputs, or IDE metadata were produced by acceptance.

## Local checks passed

| Check | Result |
| --- | --- |
| Full unit suite on Neovim 0.13.0 and 0.12.6 | `ALL PASS (193 checks)` on both |
| Focused rename/migration suite on Neovim 0.13.0 and 0.12.6 | `RENAME PASS (158 checks)` on both |
| `tests/package_smoke.sh` | Pass: LazyVim/lazy.nvim full spec, `maven.nvim` console unload (7 checks), Overseer Gradle (59 checks), plain package install, clean runtimepath |
| `tests/real_integration.sh` with real `NB_LSP_LAUNCHER`, `NB_LSP_JDK_HOME`, `NB_LSP_GRADLE_BIN`, `NB_LSP_GRADLE_JDK_HOME` | `REAL INTEGRATION PASS`, all 10 scenarios, 192 checks, no `SKIP`: Maven 22, Gradle 24 (Gradle 8.8 and effective Java 17 verified), nested 15, warm-cold 13, warm-warm 15, debug 27, JUnit 15, refactor 14, archive 32, Lombok 15 |
| README manual install snippet safety | Pass: success, download-failure (exit 22), and checksum-failure (exit 1) cases kept parent shell options, cwd, `TMP`, and trap/sentinel intact and removed temporary directories; `bash -n` clean; real VSIX SHA-512 matched pinned checksum |
| Fresh LazyVim starter with README quick-start core spec (local `dir` substitution for the uncommitted tree) | `22/22` checks; managed NetBeans 32.0.1 and Temurin 21.0.13.1 installed under isolated XDG data; headless trust refusal + interactive prompt; single client at expected root; definition, hover, completion, baseline/live diagnostics clearing; clean client stop |
| Fresh plain Neovim package install | Explicit launcher/JDK `21/21` checks; managed provisioning `24/24` checks (managed NetBeans 32.0.1 + Temurin 21 under isolated data) with the same trust and Java feature checks |
| Disposable Spring PetClinic `3be767b` run/debug/Stop acceptance | `116/116` checks: untrusted trust gate, `:NbTrust`, full profile, F9 breakpoint at `PetClinicApplication.java` line 33, F5 stop/pause, continue to HTTP 200, panel expanded/minimize/restore/hide, `:NbRunLog` retained logs, source `Shift+F5` Stop with hidden panel, expanded/minimized `[■ Stop]` clicks, `:NbStop`, compile failure handling, source restore, client stop, no leftover listener/process |
| Independent Step 4 review | Local acceptance approved; independent checks on Neovim 0.12.6 with real NetBeans 32.0.1 and Corretto 21.0.8 passed Maven and cold/warm cache checks `50/50`, and README shell isolation `3/3` |

For the detailed Step 4 local runs, see
[Pre-release audit notes](RELEASE-READINESS.md#pre-release-audit-notes-local).

## Pending release-candidate gates

Follow these steps in order from PR review through announcement.

1. Open the release PR, complete review, and wait for the hosted **Unit tests
   (Linux)** GitHub Actions run to pass on the PR before merging.
2. Merge the release changes through the PR, refresh remote refs, and record
   the full candidate SHA on `origin/main`; verify the hosted **Unit tests
   (Linux)** run passes on `main` after merge, and rerun acceptance if that SHA
   changes.
3. Test the README's GitHub quick-start core setup in a fresh LazyVim config
   from the recorded candidate SHA, plus a fresh plain Neovim package install
   from that commit. Local fresh-install acceptance used a local `dir`
   substitution because the working tree is uncommitted.
4. Rerun unit, package smoke, and real NetBeans checks on a clean checkout of
   the recorded candidate SHA with actual launcher/JDK paths, keeping server,
   Gradle/Maven runtime, and project target JDKs distinct.
5. Review public files and history for credentials, private material, and
   unintended artifacts, and resolve all open release blockers before tagging
   (open findings remain in the internal
   [release-readiness checklist](RELEASE-READINESS.md)).
6. Select the final version/tag only after checking remote tags and releases;
   create and push the annotated tag.
7. Wait for the tag-triggered CI run to pass before publishing.
8. Preview and publish the GitHub Release after the tag CI run passes.
9. Verify a clean install pinned to the published tag before public
   announcement.

Unverified areas separate from the gates above: Windows; visual terminal UI
sessions for interactive prompts; the PetClinic attach-timeout error path in a
real session (unit coverage only); live Gradle debug classpath execution;
performance comparison against JDT LS/IntelliJ LSP.

## Related documents

- [Local draft release notes](RELEASE-NOTES-DRAFT.md)
- [Public release plan and internal checklist](RELEASE-READINESS.md)
- [README](../README.md) · [Cheat sheet](CHEATSHEET.md)
