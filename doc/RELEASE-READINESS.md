# Public release plan for netbeans-lsp.nvim

The first tagged public release will ship the Lua plugin from a verified commit on `main`. The planned GitHub Actions workflow will run the fast test suite on pushes and pull requests. The maintainer will run real NetBeans acceptance before tagging and publish the GitHub Release manually.

## Current state

| Item | Status |
| --- | --- |
| Repository | Public at [mohsenetc/netbeans-lsp.nvim](https://github.com/mohsenetc/netbeans-lsp.nvim). Local `origin` uses the renamed SSH URL. |
| Default branch | Remote HEAD is `main` at `0b1c9cb` at the time of this review. `fde7662` is titled “Release version 0.3.” The Lua code, test tree, and root LazyVim helper match `v3`, including the run panel and Stop work. |
| Installation docs | `main` has the new GitHub LazyVim core spec and plain Neovim clone URL. The full-profile helper is documented. Fresh remote installation still needs acceptance on the release candidate. |
| CI and versions | The checkout has no GitHub Actions workflow. The remote advertised no tags during this review. Check [GitHub Releases](https://github.com/mohsenetc/netbeans-lsp.nvim/releases) before choosing the version. |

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
- [ ] Review the public files and history, including old branches and tracked docs, for credentials, private project details, and unintended artifacts before announcing the release. Review the license and keep test logs and runtime files outside the source tree.

```sh
./tests/package_smoke.sh

NB_LSP_LAUNCHER=/path/to/nbcode/bin/nbcode \
NB_LSP_JDK_HOME=/path/to/jdk-21 \
NB_LSP_GRADLE_JDK_HOME=/path/to/jdk-17 \
./tests/real_integration.sh
```

## 3. Tag and publish

- [ ] Pick the version after checking remote tags and releases. Use `v0.3.0` if publishing the existing 0.3 milestone with readiness fixes. Choose a later version if the public release represents a later feature milestone. Use consistent `vMAJOR.MINOR.PATCH` tags going forward.
- [ ] Prepare release notes for the recorded SHA. Include user-visible changes, the GitHub quick start, prerequisites, known limitations, and the tested environments. For the first tagged release, summarize the shipped features.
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

## After the first release

- Add a tag-triggered release workflow if manual publication becomes repetitive. Limit write access to the release job, verify the tag resolves to an approved `main` commit, and keep release notes reviewable before publication.
- Revisit the upstream LazyVim Extra proposal after the direct install and release have been verified.
