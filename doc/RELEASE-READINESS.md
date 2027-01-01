# Public release plan for netbeans-lsp.nvim

The first tagged public release will ship the Lua plugin from a verified commit on `main`. The planned GitHub Actions workflow will run the fast test suite on pushes and pull requests. The maintainer will run real NetBeans acceptance before tagging and publish the GitHub Release manually.

## Current state

| Item | Status |
| --- | --- |
| Repository | Public at [mohsenetc/netbeans-lsp.nvim](https://github.com/mohsenetc/netbeans-lsp.nvim). Local `origin` uses the renamed SSH URL. |
| Default branch | Remote HEAD is `main` at `0b1c9cb` at the time of this review. `fde7662` is titled “Release version 0.3.” The Lua code, test tree, and root LazyVim helper match `v3`, including the run panel and Stop work. Release-readiness changes are still local on `feat/prepare-for-release`; the release candidate SHA remains to be recorded after merge. |
| Installation docs | Working tree README/skills/Docker/docs use `netbeans-lsp.nvim`, add a quick-start core spec with the bundled full-profile helper linked nearby, verify requirements/manual checksum extraction, require disabling LazyVim's Java Extra, and document upgrade migration, preserved settings, fresh caches, and fail-closed trust fallback. Fresh remote installation still needs acceptance on the release candidate. |
| CI and versions | Working tree adds `.github/workflows/ci.yml` (unfiltered `push`/`pull_request`, read-only contents, **Unit tests (Linux)** on Ubuntu 24.04 with pinned Neovim 0.12.6 and failure propagation). Local workflow validation and unit runs passed; hosted GitHub Actions checks remain pending until branch push/PR. The remote advertised no tags during this review; check [GitHub Releases](https://github.com/mohsenetc/netbeans-lsp.nvim/releases) before choosing the version. |

## 1. Run CI on pushes and PRs

- [ ] Add `.github/workflows/ci.yml` with `push` and `pull_request` triggers and no branch, tag, or path filters. Run the same suite on every branch and tag push and when a PR is opened, reopened, or updated. A push to a branch with an open PR can trigger both checks.
- [ ] Add a **Unit tests (Linux)** job on GitHub-hosted Ubuntu 24.04 with pinned Neovim 0.12.6 and read-only repository permissions. Run the command below and let a failing test fail the job. Review the passing check on the PR before merging. Automated merge enforcement requires a repository setting outside this plan.
- [ ] Verify a passing GitHub Actions run on the first branch push and PR containing the workflow.
- Run the network-dependent package smoke and real NetBeans checks during release acceptance.

```sh
nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/unit.lua
```

## 2. Verify the release candidate

- [ ] Merge the intended release changes through PRs. Refresh remote refs and record the full SHA of the candidate on `origin/main`. Use a clean checkout of that exact SHA for the following checks and rerun them if the candidate changes.
- [ ] Confirm the README and any public screenshots reflect that revision. Verify requirements, managed installation and manual launcher instructions, the project trust prompt, and the instruction for disabling LazyVim's Java Extra when using NetBeans. Keep the GitHub core spec easy to find and the bundled full-profile setup linked nearby.
- [ ] Run the unit suite, the package smoke, and the real NetBeans suite. Supply the actual paths in the example below. A missing launcher/JDK produces `SKIP` in the real suite and does not qualify as a verified release run.
- [ ] Test the README's GitHub install snippet using a fresh LazyVim config and the candidate SHA. Check a fresh plain Neovim package install as well. Use disposable fixtures and isolated Neovim state. Test first-use provisioning and project trust, confirm a single NetBeans client attaches at the expected root, and exercise hover, completion, go-to-definition, and a live diagnostic that clears after fixing an unsaved error.
- [ ] Use the real suite for Maven, Gradle, nested Git, warm cache reopen, Lombok, and shutdown. Keep the server JDK, Gradle runtime JDK, and project target distinct. If run/debug is advertised, follow the README's PetClinic procedure to verify the Run panel, breakpoint/continue, Stop, and cleanup.
- [ ] Record the candidate SHA, CI run, OS and architecture, Neovim and NetBeans versions, JDKs, fixture and build-tool versions, results, and any skips in the release evidence. Prior macOS ARM64 results are historical. Call a platform verified only after the relevant checks pass on the release candidate.
- [ ] Review the public files and history, including old branches and tracked docs, for credentials, private project details, and unintended artifacts before announcing the release. Review the license and keep test logs and runtime files outside the source tree. (See [Pre-release audit notes](#pre-release-audit-notes-local) for open findings.)

```sh
./tests/package_smoke.sh

NB_LSP_LAUNCHER=/path/to/nbcode/bin/nbcode \
NB_LSP_JDK_HOME=/path/to/jdk-21 \
NB_LSP_GRADLE_JDK_HOME=/path/to/jdk-17 \
./tests/real_integration.sh
```

## 3. Tag and publish

- [ ] Pick the version after checking remote tags and releases. Use `v0.3.0` if publishing the existing 0.3 milestone with readiness fixes. Choose a later version if the public release represents a later feature milestone. Use consistent `vMAJOR.MINOR.PATCH` tags going forward.
- [ ] Prepare release notes for the recorded SHA. Include user-visible changes, the GitHub quick start, prerequisites, known limitations, and the tested environments. For the first tagged release, summarize the shipped features. Local drafts are ready: [release notes draft](RELEASE-NOTES-DRAFT.md) and [release evidence](RELEASE-EVIDENCE.md); fill in the merged SHA, hosted CI, and remote acceptance once verified.
- [ ] Create and push a single annotated tag for the recorded, tested SHA after CI and acceptance pass. Confirm the tag points to that SHA on GitHub. Replace the example version and SHA with the selected values.
- [ ] Wait for the CI run triggered by the tag push to pass. The tag runs the same unit suite as a branch push. Release publication is manual.
- [ ] Draft a GitHub Release using the existing tag, preview the notes, and publish it. The plugin installs from source and GitHub provides source archives for the tag. A binary build and uploaded runtime bundle are unnecessary for this release. [GitHub release management](https://docs.github.com/en/repositories/releasing-projects-on-github/managing-releases-in-a-repository) · [GitHub source archives](https://docs.github.com/en/repositories/working-with-files/using-files/downloading-source-code-archives)
- [ ] Verify the public release page and a clean install pinned to the published tag. Announce the release after that check. If a change is needed after publication, merge the fix and publish a new patch tag. Keep the original tag pointing to the release users installed.

```sh
release_tag=v0.3.0
release_commit="REPLACE_WITH_TESTED_COMMIT_SHA"
git tag -a "$release_tag" "$release_commit" -m "Release $release_tag"
git push origin "refs/tags/$release_tag"
git ls-remote origin "refs/tags/$release_tag" "refs/tags/$release_tag^{}"
```

## Pre-release audit notes (local)

Local preparation for this branch:

- `.github/workflows/ci.yml` was validated locally with actionlint and the unit suite passed locally on macOS ARM64 with Neovim 0.12.6 and 0.13.0 (193 checks each; focused rename/migration suite 158 checks each). Hosted Linux CI has not run yet; do not treat these as hosted acceptance.
- README, `doc/CHEATSHEET.md`, tracked skills, Docker docs, and runtime paths were renamed to `netbeans-lsp.nvim`; upgrade/migration behavior is documented in the README, including preserved settings, fresh caches, per-file retries, and fail-closed trust migration. No screenshots are tracked or referenced by the public docs.
- Public documentation links, local file links/anchors, and tested external URLs resolve at this revision; commands and examples were reviewed for current names and paths, including the manual download/checksum/extraction example.
- Step 4 local acceptance on the uncommitted working tree (`feat/prepare-for-release` at `88765b3`, macOS 27.2.1 ARM64) passed: full unit suite 193 checks on Neovim 0.13.0 and pinned 0.12.6; focused rename/migration 158 checks on both; `tests/package_smoke.sh` (LazyVim/lazy.nvim full spec, maven.nvim console unload, Overseer Gradle, plain package, clean-runtimepath spec); and the real NetBeans 32.0.1 suite (Maven, Gradle 8.8, nested Git, warm cache, debug, JUnit debug, refactor, archive, Lombok 1.18.48; 192 checks, no skips) with Corretto 21.0.8 server JDK and Temurin 17.0.21.1 Gradle JDK against Java 17 fixtures. The README manual install snippet now runs in a subshell; success, download-failure, and checksum-failure checks confirmed parent shell options, cwd, `TMP`, and trap state unchanged, cleanup left no temp directories, and the downloaded VSIX SHA-512 matched the pinned checksum.
- Isolated fresh-install and workflow acceptance also passed: LazyVim starter config using the README quick-start core spec with a local `dir` for the uncommitted tree (22 checks; managed NetBeans 32.0.1 and Temurin 21.0.13.1), plain Neovim package install with explicit launcher/JDK (21 checks) and managed provisioning (24 checks), covering headless trust refusal, interactive prompt, single client at the expected root, go-to-definition, hover, completion, baseline error-free diagnostics, and a live error appearing and clearing. Disposable Spring PetClinic `3be767b` acceptance passed 116 checks with server JDK 21.0.8, Maven/direct-launch JDK 17.0.21.1, Maven wrapper 3.10.2, and Spring Boot 4.2.0: trust gate, breakpoint at line 33, pause/continue, HTTP 200, panel show/minimize/hide/restore and retained logs, Stop via source `Shift+F5` with hidden panel, expanded and minimized `[■ Stop]`, `:NbStop`, compile-failure handling, and cleanup.
- Still pending and unverified for release: the exact merged candidate SHA, hosted Linux GitHub Actions run, GitHub quick-start install from the pushed candidate SHA (local acceptance substituted `dir` for the GitHub spec), clean-checkout remote acceptance, and tag/publication steps. Windows remains unverified; terminal-UI visuals and the PetClinic attach-timeout error path were not separately exercised in the real session (unit coverage only). These local results are not hosted or remote acceptance.
- Step 4 local acceptance was independently approved. The independent checks on Neovim 0.12.6 with real NetBeans 32.0.1 and Corretto 21.0.8 passed Maven and cold/warm cache checks (50/50), and README shell isolation passed all three cases (3/3). Local Step 5 drafts are finalized in [release notes draft](RELEASE-NOTES-DRAFT.md) and [release evidence](RELEASE-EVIDENCE.md); final version/tag, merged SHA, hosted CI, and remote acceptance remain pending.

Open audit findings before public announcement (no history rewrite, branch deletion, or external change was performed here):

- Tracked `doc/Mileston1-Impl.md` is a raw internal development transcript containing private/local material and third-party excerpts; it is not suitable for public release documentation and was left untouched for maintainer decision before announcement.
- Older public branches and history still contain the transcript and earlier development snapshots; review with maintainer approval before announcement.
- Tracked files outside the transcript contain no detected credential files, private keys, API tokens, binaries, screenshots, runtime logs, or cache artifacts. The repository ships an Apache License 2.0 `LICENSE` file and no vendored third-party source outside the public fixtures and documentation; third-party excerpts in the transcript still need review.

## After the first release

- Add a tag-triggered release workflow if manual publication becomes repetitive. Limit write access to the release job, verify the tag resolves to an approved `main` commit, and keep release notes reviewable before publication.
- Revisit the upstream LazyVim Extra proposal after the direct install and release have been verified.
