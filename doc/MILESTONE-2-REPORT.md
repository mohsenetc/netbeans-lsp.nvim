# Milestone 2 completion report

Status: **Milestone 2 implementation complete** (phases 2.1–2.10).
This report maps the work back to `doc/full-road-map.md`, records the
verification that was run, and lists what remains outside Milestone 2.
The remaining-work section below was updated after the follow-up
Steps 1–4 (Milestones 2.5 harness, 3, 4, and the first Milestone 5
refactoring flow), each reviewed and approved by mini-reviewer.

Phase 2.10 was reviewed and approved at commit `3048cb0`; phase 2.9 was approved
at `3ee9b94`, phase 2.8 at `099c2b4`, and phase 2.7 at `96e84cb`.

## 1. Completed work mapped to `doc/full-road-map.md`

### Section 1 — What we already had

Milestone 1 foundations were preserved throughout:

- Headless Apache NetBeans LSP integration, completion, hover, diagnostics.
- Maven/Gradle root and multi-module project detection.
- Separate Gradle runtime JDK, import progress/warnings, health check.

### Section 2 — Automatic installation (phases 2.1–2.3)

Implemented:

- Pinned Apache NetBeans 32.0.1 installer with SHA-512 verification, staged
  extraction, backup/rollback/repair, resumeable downloads, cancellation, and
  cross-process installation locks.
- Automatic managed server JDK installation via Adoptium/Temurin metadata with
  SHA-256 verification, staging/backup transactions, and recovery.
- Managed state lives under `stdpath("data")/netbeans-lsp.nvim/` (netbeans, jdks, maven,
  downloads, locks, manifest); session logs/userdirs and project caches live
  under `stdpath("cache")/netbeans-lsp.nvim/`; nothing is written into source checkouts.
- Explicit `launcher`, `NETBEANS_LSP`, `jdk_home`, `gradle_jdk`, and `maven_jdk`
  overrides are preserved; existing installations are not replaced.
- Commands: `:NbInstall`, `:NbUpdate [version]` (including `:NbUpdate rollback`
  / `:NbRollback`), `:NbRepair`, `:NbCancel`, `:NbStatus`, and
  `:checkhealth netbeans-lsp.nvim`.
- Coverage: `tests/installer.lua`, `tests/jdk.lua`, `tests/activation.lua`,
  `tests/unit.lua`.

### Section 3 — Maven integration (phase 2.6)

Implemented:

- `full` profile declares `oclay1st/maven.nvim` + `nui.nvim`; preserves existing
  maven.nvim configuration, commands, and user keymaps.
- Default shortcuts: `<Space>mm`, `<Space>me`, `<Space>mc`, `<Space>mt`,
  `<Space>mp`, `<Space>mi`, `<Space>mv` (each configurable/disableable).
- `mvnw`/ancestor wrapper discovery, fallback to existing/managed Maven 3.9.11,
  nested/multi-module project detection, separate Maven runtime JDK and Maven
  toolchain resolution, generated per-invocation launchers, and preservation of
  user configuration/keymaps.
- Trust gating covers build roots, inherited wrappers, symlink real owners,
  POM selectors (CLI/config/inherited args), `.mvn` configuration, and changed
  arguments before dispatch; console unload cancels parked commands.
- Coverage: `tests/maven.lua` and `tests/maven_console_unload.lua` (real
  maven.nvim integration run through `tests/package_smoke.sh`).

### Section 4 — Gradle integration (phase 2.7)

Implemented:

- `full` profile declares `stevearc/overseer.nvim`; preserves existing Overseer
  setup/actions/keymaps/output settings.
- Default shortcuts: `<Space>Gg`, `<Space>Ge`, `<Space>Gb`, `<Space>Gt`,
  `<Space>Gr`, `<Space>Gc`, `<Space>Gw` (each configurable/disableable).
- Groovy and Kotlin DSL detection, project/ancestor wrapper discovery, wrapper
  version parsing, wrapper/module launch context retention, shared JDK resolver
  with NetBeans importer, wrapper compatibility interval selection, and
  on-demand task discovery/caching/cancellation.
- Trust gates cover effective build/settings roots, selectors (`-p`, `-b`, `-c`,
  `-I`, `--include-build`, `-g`/`--gradle-user-home`), symlink real owners,
  user-home init/config scripts, attached/separated/equal `-D`/`--system-prop`
  homes, and a pre-start Overseer guard component.
- Coverage: `tests/gradle.lua` and `tests/gradle_overseer.lua` (real Overseer
  task execution/cancellation/output run through `tests/package_smoke.sh`).

### Section 5 — Automatic project activation, roots, reload markers, trust

Implemented:

- Activation markers: `pom.xml`, `build.gradle`, `build.gradle.kts`,
  `settings.gradle`, `settings.gradle.kts`; `.git`, wrappers, and Bazel markers
  are not activation markers by default.
- Bounded nested discovery with a project picker, background activation before a
  Java buffer, and convergence with foreground root resolution.
- Root policies honor explicit `root_dir`/`root_markers`, Maven aggregators,
  Gradle settings roots, nested independent builds, symlink canonicalization,
  and deferred root callbacks.
- Trust store at `stdpath("data")/netbeans-lsp.nvim/trust.json`; one-time prompt, headless
  refusal, `:NbTrust`/`:NbUntrust`, workspace-folder and per-buffer owner
  validation, and trust revalidation after prompts/runtime provisioning and
  immediately before build task/reload operations.
- Phase 2.9 build-file reload detection: watches all roadmap reload markers
  (`pom.xml`, Gradle build/settings files, `gradle.properties`,
  `gradle-wrapper.properties`, `libs.versions.toml`, `.mvn/maven.config`,
  `.mvn/jvm.config`) on Neovim writes and observed external reloads, offers a
  prompt with UI, emits an actionable `:NbReload <root>` hint headlessly, supports
  `reload.prompt = false` auto-reload, custom `reload.markers`, exact active-root
  targeting (including native-root overrides), independent nested-build
  ownership checks, trust/workspace revocation rechecks, and stale prompt
  invalidation when nested client ownership changes.
- Coverage: `tests/activation.lua` and `tests/reload.lua`.

### Section 6 — Persistent indexing (phase 2.5)

Implemented:

- Per-project cache under `stdpath("cache")/netbeans-lsp.nvim/projects/<project>-<hash>/`
  with metadata, advisory cross-process lock, per-generation ownership records,
  clean-exit/writer-PID validation, and warm reuse after clean shutdown.
- Concurrent sessions fall back to isolated caches; build-file/dependency
  changes, NetBeans version/launcher changes, corrupt metadata/cache, abrupt
  exits, and filesystem errors invalidate/isolate safely.
- Commands `:NbRestart`, `:NbReload [path|all]`, `:NbClearCache [path|all]` with
  project-scoped/exact-root targeting and busy-cache-safe behavior.
- Coverage: `tests/index.lua` and real warm-cache scenario in
  `tests/real_integration.sh`.

### Section 7 — Unified Java environment management (phases 2.3/2.6/2.7)

Implemented:

- Independent server runtime JDK, Maven runtime JDK, Gradle runtime JDK, and
  project compilation target.
- Detection priority: explicit options, project signals (`.java-version`,
  `.sdkmanrc`, Gradle toolchains/`sourceCompatibility`, Maven compiler
  properties/toolchains), `JAVA_HOME`, installed JDKs, managed downloads.
- Shared NetBeans-importer/Gradle-runner resolver, wrapper compatibility bounds,
  background Gradle JDK provisioning/queue/cancellation, platform definition and
  Gradle preference seeding in the session userdir; global `JAVA_HOME` and
  project files are not modified.
- Coverage: `tests/jdk.lua`, `tests/gradle.lua`, `tests/maven.lua`,
  `tests/activation.lua`.

### Section 8 — Project status and diagnostics (phase 2.8)

Implemented:

- Rich `:NbStatus` structured collection/rendering and interactive status window
  (Restart/Logs/Reimport actions) with headless notification fallback. Fields:
  Server, Version, Server JDK, Project, Build system, Gradle JDK, Java target,
  Indexing, Maven plugin, Gradle plugin, Diagnostics, plus Conflicts/Setup
  error/Manifest error rows; unknown/unreliable values reported explicitly.
- Live active-session metadata takes precedence over refreshed next-launch
  configuration; untrusted projects avoid resolver/probe execution; panel subject
  is preserved across refreshes; project-scoped log lookup/order is deterministic.
- Conflicting Java LSP detection (JDT LS-style servers) with deduplicated
  warnings across repeated setup/unrelated detaches, `conflict_warning = false`
  support, and no interference with the other server.
- `:NbLogs [messages|output|stderr]` and read-only log viewer.
- Coverage: `tests/status.lua`.

### Section 9 — Package architecture (phases 2.1/2.10)

Implemented:

- `full` and `core` profiles; `lazyvim.lua` first-install spec builder;
  plain-Neovim `pack/start` support; runtime setup never rewrites user
  configuration.
- `tests/package_smoke.sh` verifies real lazy.nvim loading, plain package
  loading, runtimepath builder selection, real maven.nvim console unload, and
  real Overseer execution in isolated state.

### Section 10 — Implementation order (phases 2.1–2.10)

All phases are complete and reviewed:

| Phase | Deliverable | Status |
|---|---|---|
| 2.1 | Package configuration and installation profiles | Complete |
| 2.2 | NetBeans automatic installer | Complete |
| 2.3 | Automatic JDK management | Complete |
| 2.4 | Project activation and trust | Complete |
| 2.5 | Persistent indexing | Complete |
| 2.6 | Maven integration | Complete |
| 2.7 | Gradle integration | Complete |
| 2.8 | Status, commands, conflict detection | Complete |
| 2.9 | Build-file reload detection | Complete |
| 2.10 | Integration tests and documentation | Complete |

### Section 12 — Definition of done

All items in the roadmap checklist are implemented and covered by automated or
real-bundle verification:

- Automatic NetBeans/JDK download, install, update, rollback, repair, lock and
  checksum behavior: `tests/installer.lua`, `tests/jdk.lua`.
- Open Maven/Gradle/nested projects: `tests/real_integration.sh` scenarios and
  `tests/fixtures/`.
- `<Space>mm`/`<Space>me` shortcuts and config preservation:
  `tests/package_smoke.sh`, `tests/maven.lua`.
- Execute Gradle tasks: `tests/package_smoke.sh` real Overseer run and
  `tests/gradle.lua`.
- Lombok-generated members: `tests/fixtures/lombok-app/` (Lombok 1.18.48) and
  the real Lombok integration scenario.
- Reopen cached indexes: `tests/index.lua` and real warm-cache scenario.
- Avoid unrelated repositories / IDE metadata in checkouts: activation tests and
  real nested/unrelated Git scenario plus project-tree checks.
- Preserve plugins/config/keymaps; plain Neovim and LazyVim: package smoke,
  integration suites, and keymap-preservation checks.

## 2. Verification record

- `nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/unit.lua` →
  `ALL PASS (182 checks)`.
- `./tests/package_smoke.sh` → all PASS: lazy.nvim, plain package, clean
  runtimepath spec, real maven.nvim console unload (7 checks), real Overseer
  Gradle task smoke (59 checks).
- `./tests/real_integration.sh` with real NetBeans 32.0.1 on macOS ARM64,
  Neovim 0.13.0, Corretto 21.0.9 server JDK, Corretto 17.0.16 Gradle JDK,
  Gradle 8.8, Lombok 1.18.48 → `REAL INTEGRATION PASS`:
  - Maven fixture: 22 checks (import, status, completion, hover, definition,
    live diagnostics, no IDE metadata, clean shutdown).
  - Gradle fixture: 24 checks (import, wrapper/version match, effective
    Gradle/Java runtime marker, status, live diagnostics, no IDE metadata,
    clean shutdown).
  - Nested Maven-in-Git + unrelated repository: 15 checks.
  - Warm cache cold/warm reopen: 13 + 15 checks (persistent cache hit, sentinel
    preserved, ready/clean-exit metadata).
  - Lombok fixture: 15 checks (generated accessor diagnostics, completion,
    definition, clean shutdown).
  - No leftover NetBeans processes; no-environment skip path works; forced
    process-inspection failure fails the harness.
- Public fixtures: `tests/fixtures/maven-app/`, `tests/fixtures/gradle-app/`,
  `tests/fixtures/lombok-app/`, documented in `tests/fixtures/README.md`.

## 3. Remaining work from `doc/full-road-map.md` (updated after Steps 1–4)

All four remaining milestones were implemented in follow-up steps
(each reviewed and approved by mini-reviewer), with the limits below.

### Milestone 2.5 — Performance benchmarks: harness delivered, comparison pending

Delivered (`doc/BENCHMARKS.md`):

- Pure statistics/env helpers (`lua/netbeans_lsp/bench.lua`, 43+ checks),
  one measured headless scenario (`tests/bench_scenario.lua`: startup,
  indexed, productive editing, completion/definition samples,
  diagnostics latency, clean-shutdown gate), and a runner
  (`tests/benchmark.sh`: cold/warm modes, ≥5 repeats by default,
  rotating server order, per-repeat sample validation before appending,
  raw TSV + env record with fixture tree hash/git rev and full Java
  version, Markdown summary). Generic servers use per-run `{data}`
  index isolation; unconfigured servers render UNAVAILABLE.
- One recorded NetBeans-only smoke run (maven-app fixture, 2 repeats):
  cold startup median 3774 ms / indexed 11009 ms / productive 11183 ms;
  warm 1986 / 5210 / 5149 ms; completion median ~39–42 ms; no IDE files
  created. See `doc/BENCHMARKS.md` for the pinned environment.

Still pending: the ≥5-repeat multi-fixture comparison against
JDT LS/nvim-jdtls (and optional IntelliJ LSP), memory/CPU sampling
(not collected by the scenario), and the remaining roadmap fixtures
(Spring Boot, Micronaut, multi-module, large Gradle, Commons-lang).

### Milestone 3 — Dependency and JDK source navigation: delivered

Delivered (`lua/netbeans_lsp/archive.lua`):

- `jar:file:<container>!/<entry>` and `nbjrt:` locations (including
  NetBeans' `nbjrt:file:<jdk>!/modules/<module>/<path>` syntax) open in
  read-only buffers at the encoding-correct cursor position, through
  both the definition handler and native `vim.lsp.buf.definition()`
  (quickfix/location-list repair included). Spaces in paths, sibling
  `-sources.jar` fallback for class entries, and actionable messages
  for class-only entries are covered. Live-verified against the JDK
  `lib/src.zip` (String/ArrayList) and a commons-lang3 sources jar;
  79→126 unit checks across review rounds.

Limits: no decompiler for class-only entries; `nbjrt:` is not emitted
by the tested 32.0.1 bundle (covered by unit tests with a fake
`src.zip`); Micronaut real-project navigation was not re-verified
(commons-lang3 dependency check substitutes).

### Milestone 4 — Running, testing, debugging: delivered

Delivered (`lua/netbeans_lsp/integrations/dap.lua`, socket transport):

- When the dap feature is enabled and nvim-dap is installed, the server
  runs co-located with NetBeans' embedded `java+` debug adapter over
  sockets (stdio otherwise unchanged; socket sessions always use an
  isolated index cache). `:NbRun` (noDebug), `:NbDebug`, `:NbTest`
  (build-tool test run), and `:NbDebugTest` (attach) resolve the
  Maven/Gradle classpath through the shared gated invocations
  (prepare-before-JDK, per-owner trust revalidation, live-config
  identity checks) and always run the incremental compile lifecycle.
- Live-verified end to end with real nvim-dap: breakpoint stop +
  continue, noDebug run without stopping, recompiled-source relaunch,
  JUnit surefire single-method run, and ConsoleLauncher attach debug
  (selected method only). Socket supervision (process-group kill,
  fresh-userdir fallback, per-project adapter resolution) is covered
  by unit + live SIGKILL/graceful-stop checks.

Limits: Gradle debug classpath resolution is unit-tested but not
live-run; a single global dap adapter resolves the port from the
matching project session (multi-project sequential use is supported,
concurrent debug sessions in different projects share the resolver).

### Milestone 5 — Advanced refactoring: first flow delivered

Delivered (`lua/netbeans_lsp/refactoring.lua`):

- Interactive prompt handlers (`window/showQuickPick`,
  `window/showInputBox`) with Esc-cancel semantics and always-list
  quick-pick results; `:NbExtractSuperclass` / `:NbExtractInterface`
  run the multi-step refactoring (member quick-pick, class-name input,
  workspace/applyEdit) under live multi-root trust revalidation.
  Live-verified: extract superclass creates `BaseGreeter.java` and
  rewrites the source class to extend it.

Still pending: HTML-page refactorings (Move, Change Method
Parameters) and `window/showMultiStepInput` generator flows, which
need a webview/multi-step host not yet wired in Neovim.

### Milestone 2 caveats / items not rerun locally

- A fresh-VM online bootstrap downloading NetBeans + JDK from scratch was not
  rerun in phase 2.10; installer download/install/rollback behavior is covered
  by isolated regression fixtures, and real managed Maven installation was
  verified earlier.
- Platform verification is macOS ARM64. Linux paths are implemented/supported
  but were not run in phase 2.10; Windows is not verified.
- Lombok compatibility depends on the NetBeans bundle's `nb-javac`; NetBeans
  32.0.1 + Lombok 1.18.48 is verified, while older versions such as 1.18.28
  reproduced missing generated members.
- Reload detection is event-driven (`BufWritePost` and observed
  `FileChangedShellPost`), not a continuous background filesystem watcher.
- Visual interactive terminal sessions for `vim.ui.select` prompts were tested
  through headless/UI-stub and real-float command paths, not an interactive
  terminal recording.
- No JDT LS performance/memory comparison has been measured yet.
