I really like this direction. I think **netbeans-lsp.nvim should become a complete Java development package for Neovim**, with Apache NetBeans as its engine.

The goal should be that a developer installs one plugin, opens a Java project, and starts working without manually configuring language servers, downloading JDKs, or configuring build tools.

I've reviewed `doc/Mileston1-Impl.md`, the current implementation, and your existing LazyVim configuration.

# Milestone 2 — Java development environment

## 1. What we already have

Milestone 1 established a good foundation.

| Feature | Status |
|---|---|
| Headless NetBeans integration | ✅ Implemented |
| Completion, hover, diagnostics | ✅ Implemented |
| Maven and Gradle root detection | ✅ Implemented |
| Multi-module project detection | ✅ Implemented |
| Separate Gradle runtime JDK | ✅ Implemented |
| Import progress and warnings | ✅ Implemented |
| Health check | ✅ Implemented |
| Automatic NetBeans installation | ✅ Implemented |
| Automatic JDK installation | ✅ Implemented |
| Maven integration | ✅ Implemented |
| Gradle integration | ✅ Implemented |
| Persistent project indexing | ✅ Implemented |
| Project activation without Java files | ✅ Implemented |

The biggest opportunity now is moving everything we've configured manually on your Mac into a reusable package.

---

# 2. Automatic installation

**Priority — P0**

When someone installs netbeans-lsp.nvim, it should manage its own runtime.

### First launch workflow

```text
Open Java project
        │
        ▼
Detect existing installation
        │
        ├── NetBeans missing
        │     └── Download headless NetBeans
        │
        ├── Compatible JDK missing
        │     └── Download Temurin JDK
        │
        ├── Detect Maven / Gradle
        │     └── Resolve build runtime
        │
        ▼
Start NetBeans LSP
        │
        ▼
Import and index project
        │
        ▼
Ready
```

### Requirements

- Automatically download a pinned NetBeans version.
- Automatically download a compatible server JDK when needed.
- Detect operating system and CPU architecture.
- Verify download checksums.
- Display download progress.
- Recover from interrupted installations.
- Prevent simultaneous installations from multiple Neovim instances.
- Support existing local installations and custom paths.
- Avoid downloading anything when the required runtime is already installed.
- Support explicit updates and rollback.

### Proposed directory structure

```text
~/.local/share/nvim/netbeans-lsp.nvim/
├── netbeans/
│   └── 32.0.1/
├── jdks/
│   ├── 17/
│   └── 21/
├── maven/
├── downloads/
└── manifest.json

~/.cache/nvim/netbeans-lsp.nvim/
├── projects/
│   ├── <project-hash>/
│   └── <project-hash>/
└── logs/
```

Everything managed by netbeans-lsp.nvim stays outside the user's source tree.

### Installation commands

| Command | Purpose |
|---|---|
| `:NbInstall` | Install missing components |
| `:NbUpdate` | Update managed components |
| `:NbStatus` | Show installation and server status |
| `:NbRepair` | Repair a broken installation |
| `:checkhealth netbeans-lsp.nvim` | Diagnose configuration problems |

I would initially target macOS and Linux, supporting ARM64 and x86_64 where verified bundles are available.

---

# 3. Maven integration

**Priority — P0**

Continue using `oclay1st/maven.nvim`. We already have a working configuration on your machine, so there's little reason to build our own Maven UI.

### Responsibilities

- Include Maven integration through the full package's plugin dependencies.
- Reuse an existing installation.
- Preserve existing user configuration and shortcuts.
- Prefer the project's `mvnw` where supported.
- Fall back to an existing Maven installation or managed Maven.
- Resolve the appropriate Java runtime.
- Detect nested Maven projects.
- Support multi-module projects.

### Proposed shortcuts

| Shortcut | Action |
|---|---|
| `<Space>mm` | Maven projects and goals |
| `<Space>me` | Execute Maven command |
| `<Space>mc` | Maven clean |
| `<Space>mt` | Maven test |
| `<Space>mp` | Maven package |
| `<Space>mi` | Maven install |
| `<Space>mv` | Maven verify |

I would make `mm` and `me` the required defaults for Milestone 2. The remaining shortcuts can be optional.

---

# 4. Gradle integration

**Priority — P0**

I recommend continuing with **Overseer.nvim and our Gradle task provider**. We already have this working in your LazyVim setup.

### Responsibilities

- Include Overseer if missing.
- Reuse an existing Overseer configuration.
- Register Gradle tasks automatically.
- Detect `gradlew` and the Gradle wrapper version.
- Select a compatible JDK.
- Support Groovy and Kotlin DSL build files.
- Discover additional Gradle tasks on demand.
- Allow cancellation and viewing task output.

### Proposed shortcuts

| Shortcut | Action |
|---|---|
| `<Space>Gg` | Gradle task picker |
| `<Space>Ge` | Execute Gradle command |
| `<Space>Gb` | Gradle build |
| `<Space>Gt` | Gradle test |
| `<Space>Gr` | Gradle run |
| `<Space>Gc` | Gradle clean |
| `<Space>Gw` | View running tasks |

I suggest uppercase `G` because LazyVim already uses lowercase `<Space>g` for Git. We should check for existing mappings before registering any defaults.

### Important architectural decision

The Gradle task runner and NetBeans importer should share the same JDK resolution logic.

Currently, we have related logic in two places, our plugin and your personal LazyVim Gradle configuration. Maintaining both independently could eventually cause different Java versions to be selected.

---

# 5. Automatic project activation

**Priority — P0**

## Do we need the JetBrains `BUILD_FILE_MARKERS` idea?

**Yes, absolutely.** This is one of the improvements I would prioritize.

Currently, your LazyVim configuration loads netbeans-lsp.nvim through `ft = "java"`. That means NetBeans starts when you open a Java file.

Imagine opening your SSO project and spending 30 seconds looking through the explorer or editing configuration files. We could use that time to prepare the Java project in the background.

### Current behavior

```text
nvim .
  └── Open project explorer
       └── Open Java file
            └── Start NetBeans
                 └── Wait for indexing
```

### Proposed behavior

```text
nvim .
  ├── Open project explorer
  └── Detect Java build
       └── Start NetBeans in background
            └── Import and index

Open Java file
  └── Attach to existing server
```

We should verify that NetBeans actually begins importing without an open Java document before considering this feature complete.

## Separate three types of markers

This is the most valuable design lesson from the JetBrains example.

### A. Activation markers

Files that justify preparing a project before opening Java source.

| Marker | Activate |
|---|---|
| `pom.xml` | ✅ |
| `build.gradle` | ✅ |
| `build.gradle.kts` | ✅ |
| `settings.gradle` | ✅ |
| `settings.gradle.kts` | ✅ |
| `.git` | ❌ |
| `build.xml` | ❌ Initially |
| `BUILD.bazel` | ❌ Initially |
| `MODULE.bazel` | ❌ Initially |
| `gradlew` alone | ❌ |
| `mvnw` alone | ❌ |

I wouldn't add Bazel until we verify that our NetBeans distribution can properly import Bazel projects.

Gradle also supports non-Java projects, so automatic activation should be configurable.

### B. Root markers

Used after we know we're working with Java.

We already have a reasonably sophisticated implementation in `root.lua`, including Maven aggregators, Gradle settings, nested builds, and `.git` fallback.

We should preserve that work.

### C. Reload markers

Files whose modification may require reloading a project.

- `pom.xml`
- `build.gradle`
- `build.gradle.kts`
- `settings.gradle`
- `settings.gradle.kts`
- `gradle.properties`
- `gradle-wrapper.properties`
- `libs.versions.toml`
- `.mvn/maven.config`
- `.mvn/jvm.config`

When one changes, offer to reload the project, accounting for anything NetBeans already handles automatically.

## Nested project detection

This is particularly important for your projects.

```text
sso/
├── app/
│   ├── build.gradle
│   └── settings.gradle
├── docker/
└── kubernetes/
```

Opening `nvim .` inside `sso/` should discover `app/`.

I'd implement bounded discovery at the current directory and one directory below it initially.

If several independent builds are discovered, offer a project picker instead of starting multiple expensive servers automatically.

### Project trust

Automatic import can execute project-controlled build logic. I recommend a one-time trust prompt for unfamiliar projects before importing or executing wrappers, with remembered decisions stored outside the repository.

---

# 6. Persistent indexing

**Priority — P0**

This is my biggest additional recommendation.

Our current implementation creates a temporary NetBeans user directory for each session. That helps isolate sessions, but we need to improve index reuse.

We should aim for the following behavior.

| Scenario | Expected behavior |
|---|---|
| First project opening | Full import and indexing |
| Reopen unchanged project | Reuse existing indexes |
| Dependency changes | Refresh affected project data |
| Two Neovim sessions | Safely isolate conflicting state |
| NetBeans upgrade | Invalidate incompatible caches |
| Corrupted index | Allow rebuilding |

Proposed commands include `:NbRestart`, `:NbReload`, and `:NbClearCache`.

We need to verify which NetBeans directories can be safely reused across launches and which require exclusive access.

This could make a significant difference to the everyday experience.

---

# 7. Unified Java environment management

**Priority — P0**

Based on our experience with SSO, this deserves its own component.

We have already encountered three different Java version requirements in one development environment.

| Component | Example |
|---|---|
| NetBeans runtime | JDK 21 |
| Gradle 8.3 runtime | JDK 17 |
| Project compilation target | Java 17 |
| Another Maven project | Java 21 |

The package should manage these independently.

### Detection sources

- Explicit user configuration.
- Project-specific configuration.
- Gradle wrapper compatibility.
- Maven compiler and toolchain configuration.
- `.java-version`.
- `.sdkmanrc`.
- `JAVA_HOME`.
- Existing installed JDKs.
- Managed JDK downloads.

The plugin should avoid changing the user's global `JAVA_HOME` or modifying project build files automatically.

---

# 8. Project status and diagnostics

**Priority — P1**

We've already encountered several real-world issues that justify this feature.

- Gradle runtime incompatibility.
- Lombok annotation processing failures.
- Maven repository timeouts.
- Missing dependencies.
- Long-running project imports.

I would like `:NbStatus` to provide something like this.

```text
NetBeans Java
─────────────────────────────────────
Server          Running
Version         32.0.1
Server JDK      Temurin 21
Project         sso/app
Build system    Gradle 8.3
Gradle JDK      Temurin 17
Java target     17
Indexing        Complete
Maven plugin    Available
Gradle plugin   Available
Diagnostics     0 errors
─────────────────────────────────────

[r] Restart    [l] Logs    [i] Reimport
```

This is a proposed interface. Information that cannot be reliably determined should appear as unknown.

We should also detect when another Java language server, such as JDT LS, is attached to the same buffer and warn the user about potential conflicts.

---

# 9. Package architecture

I strongly recommend supporting two installation profiles within the same repository.

| Feature | Core | Full Java |
|---|:---:|:---:|
| NetBeans LSP | ✅ | ✅ |
| Automatic runtime installation | ✅ | ✅ |
| JDK management | ✅ | ✅ |
| Project detection | ✅ | ✅ |
| Health checks | ✅ | ✅ |
| Maven UI | Optional | ✅ |
| Gradle tasks | Optional | ✅ |
| Default build shortcuts | Optional | ✅ |
| Which-key integration | Optional | ✅ |

**Full Java should be the recommended installation experience.**

For LazyVim and lazy.nvim users, we can provide a single importable plugin specification that declares the required dependencies. For plain Neovim, we should provide an equivalent installation path using its package management facilities.

The plugin should never rewrite someone's Neovim configuration automatically.

### Proposed internal structure

```text
netbeans-lsp.nvim/
├── lua/
│   └── netbeans_lsp/
│       ├── init.lua
│       ├── config.lua
│       ├── installer.lua
│       ├── download.lua
│       ├── manifest.lua
│       ├── platform.lua
│       ├── jdk.lua
│       ├── root.lua
│       ├── activation.lua
│       ├── workspace.lua
│       ├── gradle.lua
│       ├── progress.lua
│       ├── healthcheck.lua
│       ├── state.lua
│       ├── commands.lua
│       └── integrations/
│           ├── maven.lua
│           ├── gradle.lua
│           ├── lazyvim.lua
│           └── whichkey.lua
├── plugin/
├── tests/
├── doc/
└── README.md
```

---

# 10. Suggested implementation order

| Phase | Deliverable | Priority | Complexity |
|---|---|---|---|
| 2.1 | Package configuration and installation profiles | P0 | Low |
| 2.2 | NetBeans automatic installer | P0 | High |
| 2.3 | Automatic JDK management | P0 | High |
| 2.4 | Project activation and trust | P0 | Medium |
| 2.5 | Persistent indexing | P0 | High |
| 2.6 | Maven integration | P0 | Low |
| 2.7 | Gradle integration | P0 | Medium |
| 2.8 | Status, commands and conflict detection | P1 | Medium |
| 2.9 | Build-file reload detection | P1 | Medium |
| 2.10 | Integration tests and documentation | P0 | Medium |

# 11. What I would postpone

Our existing roadmap originally planned dependency and JDK source navigation for Milestone 2. I would move that to Milestone 3 to accommodate this new direction.

| Milestone | Focus |
|---|---|
| **Milestone 1** | Reliable Java language server foundation |
| **Milestone 2** | Complete installation and Java environment |
| **Milestone 2.5** | Performance benchmarks and reproducible comparisons |
| **Milestone 3** | Dependency navigation, JDK sources, advanced editing |
| **Milestone 4** | Running, testing and debugging Java applications |
| **Milestone 5** | Advanced refactoring and IDE workflows |

# 12. Definition of done

Milestone 2 should be considered complete when we can start with a clean machine that has Neovim installed, install our package, and successfully:

- [x] Automatically download NetBeans and required JDKs.
- [x] Open a Maven project.
- [x] Open a Gradle project.
- [x] Open a nested Java project.
- [x] Use `<Space>mm` and `<Space>me`.
- [x] Execute Gradle tasks.
- [x] Resolve Lombok-generated members in a compatible project.
- [x] Reopen projects using cached indexes.
- [x] Avoid starting NetBeans in unrelated repositories.
- [x] Avoid creating IDE metadata inside source repositories.
- [x] Preserve existing user plugins, configuration, and keymaps.
- [x] Work in both plain Neovim and LazyVim.

Implementation phases 2.1–2.10 are complete. Public fixtures, real headless
NetBeans integration checks, package smoke checks, and verified versions/limits
are documented in the repository README. Installer download/install/rollback
paths are covered by isolated regression fixtures; a fresh-VM online bootstrap
was not rerun as part of the local phase 2.10 verification.

---

**My honest opinion:** This is a stronger direction for the project than simply providing another Java LSP integration.

The real opportunity is making Java development in Neovim easy to set up and maintain. NetBeans already provides the language intelligence. Our responsibility is to make the installation, project management, build tools, and developer experience work together seamlessly.

I'd keep the name `netbeans-lsp.nvim` for now and position it as **a batteries-included Java development environment for Neovim, powered by Apache NetBeans.**

No code or files have been changed.

---

# Milestone 2.5 — Performance benchmarks

After Milestone 2, measure how quickly a developer can start editing Java and how responsive the editor stays once the project is ready. This is a separate milestone from implementation phase 2.5, which covers persistent indexing.

Compare Apache NetBeans with netbeans-lsp.nvim and Eclipse JDT LS with nvim-jdtls. Include IntelliJ LSP when available on the same machine. All results are pending.

## What counts as ready?

Start the clock when Neovim launches with the same Java file open. Record server initialization separately. Stop the **time to productive editing** clock when completion returns a known dependency member and go-to-definition reaches the expected project source. Record timeouts and incorrect answers as failures.

## Measurements

| Metric | NetBeans | JDT LS | IntelliJ LSP (optional) |
|---|---|---|---|
| Cold startup to LSP initialization (s) | TBD | TBD | TBD |
| Warm startup to LSP initialization (s) | TBD | TBD | TBD |
| Initial Maven import (s) | TBD | TBD | TBD |
| Initial Gradle import (s) | TBD | TBD | TBD |
| First useful completion (s) | TBD | TBD | TBD |
| Time to productive editing, cold and warm (s) | TBD | TBD | TBD |
| Completion latency after indexing (ms) | TBD | TBD | TBD |
| Go-to-definition latency (ms) | TBD | TBD | TBD |
| Time from edit to correct diagnostics (ms) | TBD | TBD | TBD |
| Idle memory (MiB) | TBD | TBD | TBD |
| Peak memory during import (MiB) | TBD | TBD | TBD |
| Idle CPU (%) | TBD | TBD | TBD |
| Disk cache size (MiB) | TBD | TBD | TBD |
| IDE files created in the checkout (count and paths) | TBD | TBD | TBD |

## Test projects

| Public fixture | What it tests |
|---|---|
| Simple Java application | Startup overhead |
| Spring Boot with Maven | Dependency resolution in a typical service |
| Micronaut with Gradle | Annotation processing during import |
| Lombok project | Correct completion and diagnostics for generated members |
| Multi-module Maven build | Navigation across modules |
| Large Gradle build | Indexing time and resource use at scale |
| Apache Commons project pinned to a commit | Reproducibility on an existing open-source codebase |

## How to run and report the comparison

1. Pin fixture revisions and record hardware, OS, Neovim, plugins, servers, JDKs, build tools, and JVM settings. Use the same project targets and equivalent editor settings. Enable one Java server per run.
2. Preinstall the tools. For cold runs, clear only the isolated test indexes and keep build dependencies cached. For warm runs, reopen the unchanged project with its indexes intact. Measure first-time dependency downloads separately.
3. Repeat each scenario at least five times per server, rotating the order. Report the median and range for startup and import. Collect enough repeated editing requests to report median and 95th-percentile latency.
4. Measure server processes and build daemons separately. Use the same idle interval after indexing. Compare checkout contents before and after each run, including hidden files, and separate build outputs from IDE metadata.
5. Publish the benchmark scripts, fixtures, raw timings, configuration, and failures. Mark unavailable measurements explicitly. Limit performance claims to the tested versions, projects, and conditions.
