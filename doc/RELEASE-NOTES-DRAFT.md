# netbeans-lsp.nvim release notes (local draft)

> **Local draft — not published.** The release version, tag, merged candidate
> SHA, hosted CI run, and remote install acceptance are not selected or recorded
> yet. Do not publish these notes until the release checklist records those
> items for the merged release commit. See [release evidence](RELEASE-EVIDENCE.md)
> for the separate local and pending verification records.

## Overview

netbeans-lsp.nvim runs the headless Java language server bundled with Apache
NetBeans' VS Code extension inside Neovim and LazyVim. It uses Neovim's native
LSP client and adds managed runtime installation, project trust and activation,
Maven/Gradle workflows, persistent indexing, and optional nvim-dap run/debug
support.

## Shipped features

- **Native Java editing:** completion, hover, go-to-definition, live
  diagnostics, cross-file navigation, and source navigation into dependency
  source JARs and JDK `src.zip` entries (`jar:` and `nbjrt:` locations in
  read-only buffers at the requested line/column). Includes Lombok generated
  member support when the project's Lombok version is compatible with the
  NetBeans compiler bundle.
- **Project discovery and trust:** Maven aggregator/multi-module and Gradle
  settings roots, nested independent builds, background activation, one-time
  trust prompts and `:NbTrust`/`:NbUntrust` gating for imports and build
  wrappers, status/conflict diagnostics, and build-file reload detection.
- **Managed installation:** pinned Apache NetBeans 32.0.1 bundle download with
  SHA-512 verification, managed Temurin JDK provisioning, managed Apache Maven
  for the full profile, resumable downloads, advisory install locks, staged
  replacement/backup, rollback/repair/cancel, and a persisted manifest outside
  project checkouts. Explicit launcher/JDK overrides remain available.
- **Interactive setup and profiles:** `full` (default, Maven/Gradle/debug
  integrations and shortcuts) and `core` profiles, first-run `:NbSetup` wizard,
  saved profile preferences, and `:checkhealth netbeans-lsp.nvim`.
- **Persistent indexing:** detached stdio sessions reuse per-project NetBeans
  index caches across sequential launches with validity checks for
  interrupted/abrupt exits and build changes and safe isolation for concurrent
  sessions; DAP socket sessions use an isolated per-session cache instead, and
  `:NbReload`/`:NbClearCache` manage caches.
- **Maven and Gradle integrations:** Maven (`maven.nvim`/`nui.nvim`) project and
  goal execution with keymaps, and Gradle (`overseer.nvim`) task discovery,
  execution, cancellation, and wrapper/JDK compatibility handling. Both respect
  project trust and keep state outside the checkout.
- **Run, debug, test, and refactoring:** optional nvim-dap integration through
  NetBeans' embedded `java+` adapter over socket transport, `:NbRun`,
  `:NbDebug`, `:NbTest`, `:NbDebugTest`, a persistent bottom Run panel with
  streaming compile/application output, breakpoints/continue/step, scoped Stop
  controls (`[■ Stop]`, `Shift+F5`, `:NbRunStop`/`:NbStop`), dual Maven+Gradle
  direct Java/JDWP launch for projects such as Spring PetClinic, and interactive
  Extract Superclass/Interface refactoring prompts.
- **LazyVim and plain Neovim:** copyable GitHub core setup for LazyVim, a
  bundled full-profile `lazyvim.lua` spec builder, and a plain Neovim package
  layout. `require("netbeans_lsp").setup(opts)`, the `launcher`/`NETBEANS_LSP`
  overrides, and `NB_LSP_*` environment names are preserved.
- **Upgrade path:** one-time migration from the previous `nb-lsp` data paths
  for saved preferences, trust decisions, and the managed-install manifest,
  with fresh caches and fail-safe trust handling; see [Migration](#migration).

## Quick start (GitHub core setup)

For LazyVim, disable the `lang.java` extra in `:LazyExtras` (or remove its
explicit import) so Eclipse JDT LS does not attach, then add this in
`lua/plugins/netbeans.lua`:

```lua
return {
  "mohsenetc/netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = { profile = "core", wizard = true },
}
```

Open a Java project and accept the trust prompt only if you trust the
project's build logic (importing and build wrappers can execute project-controlled
code), then run `:checkhealth netbeans-lsp.nvim`. For the full profile with
Maven, Gradle, and debug helpers, use the [LazyVim spec
builder](../README.md#lazyvim); plain Neovim installation is covered under
[Plain Neovim packages](../README.md#plain-neovim-packages).
Managed installation can fetch NetBeans and a compatible Temurin JDK on first
use, or you can provide an existing `nbcode` launcher and JDK 21+ explicitly.

## Prerequisites

- Neovim 0.12 or newer.
- JDK 21 or newer for the NetBeans language server, or allow `setup()` to
  provision a managed Temurin JDK when downloads are enabled.
- `curl`, `tar`, and `unzip` on `PATH` for managed downloads/extraction and
  archive source navigation.
- The Apache NetBeans 32.0.1 headless bundle (`extension/nbcode/bin/nbcode`)
  if not using managed installation.
- Network access for the first managed download (and for project dependency or
  wrapper resolution as usual).
- Optional full-profile plugins (`maven.nvim`, `nui.nvim`, `overseer.nvim`,
  `nvim-dap`, optionally `nvim-dap-ui`); the bundled LazyVim spec declares the
  selected profile's dependencies. `nvim-dap` is required for `:NbRun`/`:NbDebug`
  main launches and JUnit debug.

## Migration

Earlier releases used `stdpath("data")/nb-lsp` and `stdpath("cache")/nb-lsp`.
This release uses `stdpath("data")/netbeans-lsp.nvim` and
`stdpath("cache")/netbeans-lsp.nvim`.

- On first access, legacy `setup-<profile>.json`, `trust.json`, and
  `manifest.json` are copied once into the new data directory when the
  destination file does not exist. Existing newer files win; legacy files and
  managed component directories are left untouched. Each file has an
  independent durable completion marker; unreadable or failed files retry,
  while completed files are not re-imported (trust publication has the
  fail-closed exception below).
- Trust migration fails closed: if legacy trust data cannot be read or its
  completion marker cannot be written, trust stays unset and the next
  interactive use prompts again (use `:NbTrust` or accept the prompt). If
  publishing the final trust file fails after its completion marker already
  exists, the legacy trust file is not retried or re-imported; trust remains
  unset across restarts and requires a fresh decision via `:NbTrust` or the
  next trust prompt.
- Session logs and detached-stdio persistent index caches are intentionally
  fresh and rebuild under the new cache directory; DAP socket sessions use an
  isolated per-session cache. The old cache directory is left untouched and
  can be removed manually after verifying the upgrade.
- The migrated manifest is copied as-is. Keep the old data directory while its
  managed components remain referenced; `:NbInstall` reuses valid entries
  recorded there, while new installs and updates target the new directory.
- `require("netbeans_lsp").setup(opts)`, `launcher`/`NETBEANS_LSP` overrides,
  and `NB_LSP_*` environment names are unchanged.

## Local verification

Local acceptance is on macOS 27.2.1 ARM64 with Neovim 0.13.0 and pinned 0.12.6,
Apache NetBeans 32.0.1, Corretto 21.0.8 and managed Temurin 21.0.13.1 server
JDKs, Temurin 17.0.21.1 as the Gradle/Maven runtime JDK for Java 17 fixtures,
Gradle 8.8, Maven 3.9.6 (and PetClinic's Maven wrapper 3.10.2), Lombok 1.18.48,
and Spring PetClinic `3be767b` (Spring Boot 4.2.0). Unit suites (193 checks per
Neovim version), package smoke, real NetBeans scenarios (192 checks, no skips),
fresh LazyVim/plain/managed installs, and the isolated PetClinic run/debug/Stop
workflow (116 checks) passed locally. See [local release evidence](RELEASE-EVIDENCE.md).

**Not yet verified for a tagged release:** the merged `origin/main` candidate
SHA, hosted Linux GitHub Actions run, GitHub quick-start install from that
candidate SHA, clean-checkout/remote acceptance, and tag publication. Local
results are not hosted or remote acceptance.

## Known limitations

- Local platform verification is macOS ARM64. Linux is supported by the
  launcher/installer paths and has a GitHub Actions unit workflow, but hosted
  Linux verification is pending on the release candidate; Windows is not
  verified.
- Reload detection uses `BufWritePost`/`FileChangedShellPost` events, not a
  continuous filesystem watcher. Interactive `vim.ui.select` prompts are
  covered headlessly, not in a visual terminal session.
- Archive navigation requires `unzip`; class-only entries without a source JAR
  receive an actionable warning (no decompilation), and `nbjrt:` URIs are
  unit-verified only in the current NetBeans bundle.
- Lombok compatibility depends on the NetBeans compiler bundle; the tested
  combination is NetBeans 32.0.1 with Lombok 1.18.48.
- Run/debug requires the dap feature plus `nvim-dap` (socket transport, stdio
  otherwise). JUnit debug requires `junit-platform-console` on the test
  classpath; Gradle debug classpath resolution is unit-tested but not live-run.
- The dual Maven+Gradle direct-launch path is intentionally narrow: compile plus
  `dependency:build-classpath`, no `spring-boot:run`, AOT, package/repackage, or
  build-plugin JVM arguments; direct `:NbRun` has no debugger controls. The
  PetClinic attach-timeout path is unit-covered but was not separately run in
  the real session.
- Refactoring prompts cover Extract Superclass/Interface only; HTML-page
  refactorings (Move, Change Method Parameters) and multi-step generator flows
  are not wired.
- Performance comparison against JDT LS/IntelliJ LSP remains incomplete; only a
  NetBeans-driven smoke run is recorded in `doc/BENCHMARKS.md`.

## License

[Apache License 2.0](../LICENSE)
