# netbeans-lsp.nvim

Run Apache NetBeans' Java language server from Neovim or LazyVim. This prototype uses the headless server bundled with Apache's VS Code extension.

## Why NetBeans?

If you prefer Java tooling built on OpenJDK's compiler, Apache NetBeans gives you an alternative to Eclipse JDT LS in Neovim. Its Java editor uses [nb-javac](https://github.com/oracle/nb-javac), a version of `javac` adapted for interactive editing. The headless server brings completion, hover, navigation, and diagnostics to Neovim's native LSP client without requiring a desktop IDE or a paid subscription.

The plugin also handles three practical issues when working across Java projects.

- **Finding the right build.** Open a Java file in a nested module and the plugin looks for the Maven aggregator or Gradle settings that define its build.
- **Keeping editor state outside the checkout.** Each server session stores its NetBeans user directory and logs under Neovim's cache directory, while per-project NetBeans index caches are reused across sequential launches. Maven and Gradle can still create their usual build outputs.
- **Running different JDKs side by side.** For example, you can run NetBeans on JDK 21 and import a Gradle 8.3 project with JDK 17 without changing the project's Java target.

Automatic runtime installation, Maven and Gradle integration, project status/conflict diagnostics, build-file reload detection, public fixtures, and real headless NetBeans integration checks are implemented. See [Scope](#scope) for verified versions, limits, and unverified areas; we haven't benchmarked speed or memory use against JDT LS yet.

For a compact reference of commands, keymaps, debugging, testing, refactoring, and troubleshooting, see [doc/CHEATSHEET.md](doc/CHEATSHEET.md).

## Requirements

- Neovim 0.12 or newer
- JDK 21 or newer
- The headless Apache NetBeans server bundle

Download the [Apache NetBeans VS Code extension](https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/) and extract the `extension/nbcode` directory from the VSIX. The rest of the extension is unnecessary for this setup.

```sh
unzip apache-netbeans-java-32.0.1.vsix 'extension/nbcode/*' -d "$HOME/.local/share/netbeans-lsp"
```

Use the extracted `extension/nbcode/bin/nbcode` as your launcher on macOS and Linux. Keep the whole `nbcode` directory together. Apache publishes a [SHA-512 checksum](https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/apache-netbeans-java-32.0.1.vsix.sha512) alongside the archive.

### Interactive setup

Call `require("netbeans_lsp").setup()` to open a first-run checklist in Neovim. If you already pass options, add `wizard = true` to show it on first use, or run **`:NbSetup`** whenever you want to change your choices. Headless startup skips the prompt.

Use **j/k** or the arrow keys to move, **Space** to toggle, **Enter** to save and apply, and **q** or **Esc** to cancel. Cancelling first-run setup leaves initialization paused until you run `:NbSetup` or restart. Cancelling a later edit keeps the current settings.

- Select Maven and Gradle independently. These switches control the optional build integrations. NetBeans still recognizes both project types.
- Allow automatic downloads of missing NetBeans and JDK runtimes separately. Existing launchers and compatible JDKs are reused. `auto_install = false` disables both downloads.
- Enable nvim-dap, the [Java debug shortcuts](doc/CHEATSHEET.md#4-debugging-java-nvim-dap), and optionally nvim-dap-ui. The full wizard preselects the shortcuts. They only apply to Java buffers and skip existing mappings.

Preferences live in `stdpath("data")/nb-lsp/setup-<profile>.json`. Explicit Lua settings take priority and appear as locked rows. Use `wizard = false` to ignore saved preferences and disable the wizard. Your Neovim config and project files stay unchanged.

The included LazyVim builder reads preferences when it builds the dependency list, before the wizard opens. Restart Neovim after changing plugin selections so Lazy can resolve the new dependencies and running servers can pick up transport changes. Plain Neovim users install optional plugins separately and configure `require("dapui").setup()` if using the debug UI.

### Managed installation

You do not need to install NetBeans manually. When no `launcher`, `NETBEANS_LSP`, or `nbcode` on `PATH` is found, `setup()` downloads the pinned Apache NetBeans 32.0.1 bundle on macOS and Linux (ARM64 and x86_64), verifies its pinned SHA-512 checksum, extracts it in a staging directory, and installs it under Neovim's data directory:

```text
stdpath("data")/nb-lsp/
  netbeans/<version>/bin/nbcode
  jdks/<major>/               managed Temurin JDKs (for example jdks/21)
  maven/<version>/bin/mvn     managed Apache Maven (3.9.11)
  downloads/                  verified archives and resumable .part files
  locks/                      cross-process installation locks
  manifest.json               current/previous versions and installed components
```

Downloads resume after interruption, stalled transfers are bounded and can be cancelled with `:NbCancel` (the partial file is kept for resume), and an OS-level advisory lock prevents two Neovim instances from installing at the same time. Each transfer uses its own partial file and stops if Neovim exits; a partial is only adopted after its writer process is gone. A killed or interrupted process releases its lock automatically. The previous bundle is kept as a backup until a replacement is validated and the manifest is committed (writes, fsync, close, and rename are checked); `:NbRepair` restores a valid backup offline if a process was interrupted mid-replacement. Background setup starts at most one install and always applies the latest `setup()` configuration when it finishes. Existing custom launchers are never replaced. Downloads show progress in the progress line; installation failures report the archive path and error.

Managed installation runs in the background when triggered from `setup()`, so Neovim stays responsive while downloading; Java buffers attach automatically once it finishes. `:NbInstall` from a command runs synchronously and refreshes the plugin configuration afterwards. Updates, rollbacks, and repairs also refresh future server starts; a running NetBeans client keeps its current version until Neovim or the client is restarted, and the command reports that explicitly. Custom launcher overrides remain in effect.

Version selectors must be safe single path components, and custom `netbeans.url`/`netbeans.sha512` overrides apply only to the configured `netbeans.version`; installing another version uses the official Apache URL for that release and its `.sha512` sidecar.

| Command | Purpose |
|---|---|
| `:NbInstall` | Install missing managed components (NetBeans, server JDK, and managed Apache Maven for the full profile) and enable future server starts |
| `:NbUpdate [version]` | Install/update to the pinned or requested version |
| `:NbUpdate rollback` / `:NbRollback` | Switch back to the previously installed NetBeans version |
| `:NbRepair` | Verify and repair a broken managed installation (restoring backups or reusing the cached archive when valid) |
| `:NbCancel` | Cancel a background installation while keeping the partial download |
| `:NbStatus` | Show server, project, build tool, JDK, indexing, plugin, diagnostic, and conflict status with interactive Restart/Logs/Reimport actions |
| `:NbLogs [messages|output|stderr]` | Open a NetBeans session log (`messages` by default) |
| `:NbRestart` | Restart active NetBeans LSP client(s) using the current configuration |
| `:NbReload` | Clear persistent project index cache(s) and restart active client(s) |
| `:NbClearCache [path|all]` | Clear one project's (or all) persistent NetBeans index cache |
| `:NbRun [MainClass] [program args...]` | Compile incrementally, resolve the project classpath, and launch a main class through nvim-dap without debugging (`noDebug`; requires the dap feature and socket transport) |
| `:NbDebug [MainClass] [program args...]` | Launch a main class for debugging through nvim-dap (set breakpoints with your normal nvim-dap mappings) |
| `:NbTest [Class[#method]]` | Run one JUnit test class/method through the build tool's test runner (Maven Surefire / Gradle Test) under the same gated invocations |
| `:NbDebugTest [Class[#method]]` | Debug one JUnit test: spawn the JUnit Platform Console Launcher suspended on JDWP and attach the NetBeans adapter (requires junit-platform-console on the test classpath) |
| `:NbExtractSuperclass` / `:NbExtractInterface` | Interactive Extract Superclass/Interface refactoring at the cursor (member quick-pick, then class-name prompt; applied via LSP workspace edits) |
| `:checkhealth nb-lsp` | Report launcher/bundle version, server JDK, project/Gradle runtime, session logs, and cache reuse state |

Set `auto_install = false` to disable automatic download in `setup()`. Managed archives live outside project checkouts; `:NbRepair` removes leftover staging directories after recovering backups.

### Status, logs, and language-server conflicts

`:NbStatus` opens a small interactive status window when Neovim has a UI (or prints the same text in headless/notification contexts):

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

Fields are derived from the live plugin/client state, project root/build markers, wrapper/compiler configuration, shared Gradle JDK resolver, progress/indexing state, Java buffer diagnostics, and plugin availability; values that cannot be determined reliably are shown as `unknown` (the Gradle runtime line reports `not used (Maven)` for Maven projects). For an untrusted project, project-specific Gradle JDK resolution is not invoked/probed and is shown as `unknown (project not trusted)`. Optional rows appear for `Conflicts`, `Setup error`, or `Manifest error` when applicable.

In the status window, `r` restarts active NetBeans clients, `l` opens a session log viewer, `i` reimports (`:NbReload`), and `q`/`<Esc>` closes it. The viewer opened by `l` (or `:NbLogs [messages|output|stderr]`) shows the last 2000 lines of the selected log in a read-only scratch buffer with `q` to close. `require("netbeans_lsp.status").collect()` / `.render()` expose the same structured status and rendered text programmatically.

When another Java language server such as JDT LS (`jdtls`, `eclipse.jdt.ls`, `java-language-server`, or a command mentioning JDT LS) attaches to the same Java buffer as NetBeans, the plugin warns once per detected server conflict per buffer and points out potential duplicate diagnostics/completions/edits. It never stops or reconfigures the other server. Set `conflict_warning = false` in `setup()` to disable both the warning and its autocmds. `require("netbeans_lsp.conflicts").conflict_names(bufnr)` exposes detected server names.

### Build-file reload detection

Saving (or observing an external reload of) one of the build-file markers for a project with an initialized NetBeans client offers to reload that exact project root:

- `pom.xml`, `build.gradle`, `build.gradle.kts`, `settings.gradle`, `settings.gradle.kts`
- `gradle.properties`, `gradle-wrapper.properties` (`gradle/wrapper/...`), `libs.versions.toml` (`gradle/...`)
- `.mvn/maven.config`, `.mvn/jvm.config`

With a UI, `reload.prompt = true` (default) asks whether to reload the project; choosing reload uses the same project-scoped `:NbReload <root>` path without rediscovering a native root override or touching other active projects. In headless sessions it emits an actionable notification with the project root and `:NbReload` command instead of blocking. Set `reload.prompt = false` to reload automatically, `reload.enabled = false` to disable detection, or `reload.markers` to replace the marker list. Ordinary source edits are left to NetBeans' LSP handlers, and changes in projects without an active initialized client are picked up automatically by the next launch's index fingerprint. NetBeans does not reimport external build-file writes by itself, so the plugin owns this prompt. Trust is rechecked immediately before a reload using the same project-root and workspace-folder scopes as launch preflight, so revoking trust in a primary or secondary workspace while a prompt is open (or before an automatic reload) never stops the server or clears its cache. Delayed prompt answers also re-match the changed path and are discarded if a more specific nested client became its owner. The headless `:NbReload` hint prefers an exact active client root before build-root discovery, and inactive nested independent builds are not claimed by an active ancestor. Closing or replacing setup invalidates pending prompts.

```lua
require("netbeans_lsp").setup({
  reload = {
    enabled = true,
    prompt = true,
    -- markers = { "pom.xml", "build.gradle" }, -- optional replacement list
  },
})
```

### Automatic project activation and trust

Open a Java project directory (`nvim .`) and the plugin discovers a Java build from activation markers and starts NetBeans in the background before you open a Java source file. Opening a Java file later attaches to that existing client.

- Activation markers: `pom.xml`, `build.gradle`, `build.gradle.kts`, `settings.gradle`, `settings.gradle.kts`. `.git`, wrapper scripts (`gradlew`, `mvnw`), `build.xml`, and Bazel markers do not activate by default. Set `activation.markers`, `activation.gradle_projects = false`, or `activation.enabled = false` to configure this.
- Nested builds: when the opened directory has no marker itself, discovery checks one directory level below (configurable with `activation.nested_depth`, bounded) while ignoring hidden/ignored directories such as `.git`, `node_modules`, `target`, and `build`. Effective roots are resolved consistently with the Java buffer resolver and the configured `root_dir`/`root_markers` policy (including Maven/Gradle aggregator roots and canonical symlink paths) so background and foreground starts converge on one client; a dynamic `root_dir` callback defers background startup until a Java buffer supplies its root. If several independent builds are found, a project picker chooses one; nothing is started headlessly without a selection. Background activation shares the Gradle runtime preflight queue with foreground starts, deferring the first client until any managed Gradle JDK is ready.
- Trust: automatic import may execute project-controlled build logic. A one-time prompt asks whether to trust an unfamiliar project before importing or running wrappers; the decision is stored atomically under an installer lock at `stdpath("data")/nb-lsp/trust.json` outside the repository. Trust is validated for the project root, every explicit `workspace_folders` entry, and each Java buffer's owning build root before either foreground or background launch, including when the root resolver returns nil and when an already-running client would be reused; standalone Java buffers without a build stay allowed. The actual launch configuration is rechecked at client creation and attachment so later native config changes are honored (valid explicit lists are preserved). Untrusted projects are skipped with an actionable message (headless sessions never auto-trust), and current trust/enablement is revalidated after prompts and runtime provisioning before any client starts. Use `:NbTrust [path]` and `:NbUntrust [path]`; module/child paths and explicit workspace folder arguments resolve to the same converged effective trust root used at startup (exact or deepest matching workspace folder), while no-argument commands use the current root selection.

### Persistent indexing and cache commands

Persistent per-project NetBeans caches live outside project checkouts under Neovim's cache directory:

```text
stdpath("cache")/nb-lsp/projects/<project>-<hash>/
  lock                   advisory cross-process lock for this project cache
  metadata.json          schema, canonical root, NetBeans version/launcher, build fingerprint,
                         active generation, writer pid, readiness and open count
  owners/<generation>.json  persistent per-generation writer ownership and clean-exit record
  cache-<generation>/    persistent NetBeans `var/cache` (index and parsing caches)
```

Each server process still gets its own session directory and userdir for logs, lock files, and Gradle platform/preferences files. Only the session's `var/cache` is symlinked to its writable cache generation, and only while the session holds the exclusive project lock. A second Neovim session that opens the same project concurrently safely falls back to an isolated per-session cache instead of sharing mutable NetBeans index files. Every acquisition marks the generation in progress and records the actual language-server writer pid in a per-generation owner sidecar; readiness is published only when NetBeans reports indexing complete (observed independently of replaceable UI handlers), and clean exit is recorded separately before ownership is released. Warm reuse requires indexing completion, a clean exit (code 0, no terminating signal), and a confirmed-dead writer. If an editor is killed while its detached server is still alive, the next session sees the live writer and creates a fresh generation (leaving the orphan writing only to its old path); per-generation ownership is also checked by cache clearing, so targeted clears and `:NbClearCache all` refuse generations with live or unconfirmed writers even after successors or metadata loss. Reopening an unchanged project sequentially reuses the ready, cleanly closed cache; changing build/dependency files (including nested module POM/build files, Gradle properties/catalogs, and Maven config, including symlinked build files), upgrading NetBeans (version/launcher change), corrupt metadata/cache, abrupt or interrupted initial/warm exits, or filesystem errors invalidate the cache and rebuild it on the next start. Filesystem failures fall back to an isolated session with the actual error instead of leaking locks or reporting false clears. Set `index = { enabled = false }` to disable persistent caching. Non-detached launches (`lsp.detached = false`) always use an isolated per-session cache because their child writer process lifetime cannot be reliably tracked after the launcher exits.

`:NbClearCache [path|all]` removes persistent cache generations and metadata (stopping an active client that holds it if needed; the next start rebuilds; read-only/nonempty filesystem failures are reported instead of claiming success). `:NbReload [path|all]` clears the cache and restarts the project client(s), reattaching loaded Java buffers; a busy cache held by another process leaves an isolated local client running, and a failed clear restores a stopped local client. `:NbRestart` restarts active client(s) without clearing the warm cache. `:NbClearCache all` and `:NbReload all` skip caches currently held by another live Neovim session and report skipped counts.

### Maven integration

The `full` profile declares and loads [`oclay1st/maven.nvim`](https://github.com/oclay1st/maven.nvim) with its `nui.nvim` dependency. The integration preserves existing `maven.nvim` options, commands, and user keymaps, and only registers default shortcuts that are not already mapped. `maven.keymaps` controls the shortcut table; set a value to `false` to omit it.

| Default shortcut | Action |
|---|---|
| `<leader>mm` | Maven projects and goals (`:Maven`) |
| `<leader>me` | Execute Maven command (`:MavenExec`) |
| `<leader>mc` | Maven clean |
| `<leader>mt` | Maven test |
| `<leader>mp` | Maven package |
| `<leader>mi` | Maven install |
| `<leader>mv` | Maven verify |

The goal shortcuts execute at the effective Maven project root (outermost aggregator for multi-module projects, and independent roots for nested builds), so multi-module goals run recursively. Maven project detection reuses the same nested/multi-module root rules as NetBeans; `require("netbeans_lsp.integrations.maven").discover_projects(dir)` and `.modules(root)` expose these helpers.

Every Maven invocation resolves its own executable and Java runtime without changing global `JAVA_HOME` or project files:

- Trust: Maven goals are gated by the same project trust policy as automatic activation. The effective Maven build root, the effective descriptor owner (an alternate POM, a default POM in the final launch cwd, including module cwds, or a directory-selected POM), the checkout and real target owner of an actually selected `mvnw` wrapper, the effective `.mvn` configuration owner (including inherited `.mvn` directories and explicit `MAVEN_BASEDIR`), and the real filesystem owners reached through symlinked POM, wrapper, or configuration paths must be trusted before a goal is queued or launched; explicitly denied and unknown headless projects are refused (`:NbTrust [path]` records trust, or `activation.trust = false` disables the gate). Configured global Maven executables retain precedence and do not require trusting an unused wrapper checkout. POM selectors are reconciled across CLI arguments (including short and single-dash long spellings such as `-f`, `--file`, `-file=`, and attached `-f<path>`), inherited `MAVEN_ARGS`, and the applicable `.mvn/maven.config`; competing selectors fail closed instead of letting trust inspect a different POM than Maven runs. Parked console commands retain their originating buffer/project context, re-resolve their current invocation and trust roots immediately before dispatch, and are rejected if Maven arguments/configuration change to an untrusted target, so revocation, failed trust-store writes, or changed inherited arguments/config cannot authorize a stale build. Closing maven.nvim's console cancels parked commands, fails each pending callback once, and never spawns them. User-initiated Maven goals are refused rather than queued while untrusted, and interactive sessions can use the existing trust prompt.
- Executable precedence: explicit `maven.executable`, project `mvnw` (including an ancestor wrapper in the same checkout), `MAVEN_HOME`/`M2_HOME`, existing `mvn` on `PATH`, then managed Apache Maven 3.9.11 under `stdpath("data")/nb-lsp/maven/<version>`. If none is available, `:NbInstall` (when the Maven feature is enabled) or the first Maven invocation installs the pinned Maven archive after SHA-512 verification (disable with `maven.auto_install = false` or top-level `auto_install = false`). Custom `maven.nvim` `mvn_executable` settings are preserved and used instead of this resolution. Managed replacements keep the previous installation as a `.old-*` backup until validation and manifest commit; a validated backup is recovered under the per-version lock on the next ensure/install even offline.
- Java runtime: explicit `maven_jdk` (or `maven.jdk_home`), then project signals (`.java-version`, `.sdkmanrc`, Maven compiler configuration), selecting an exact JDK when available and a newer compatible JDK for compile targets. Maven JDK toolchain requirements are resolved separately from the Maven runtime JVM using `toolchains.xml` (exact version or version ranges/unions and case-insensitive vendor matching), so an older toolchain does not force Maven itself onto that older JDK. With no project runtime target, the resolved server JDK is preferred. A generated launcher under Neovim's cache sets `JAVA_HOME`/`PATH` only for that Maven child process.

```lua
require("netbeans_lsp").setup({
  profile = "full",
  maven = {
    executable = nil, -- optional explicit mvn/mvnw path
    jdk_home = nil, -- optional explicit Maven runtime JDK
    auto_install = true,
    keymaps = {
      projects = "<leader>mm",
      execute = "<leader>me",
      -- Optional: clean/test/package/install/verify or false to disable
    },
  },
  maven_jdk = "/path/to/jdk-17", -- or a function(root) returning a path
})
```

### Gradle integration

The `full` profile declares and loads [`stevearc/overseer.nvim`](https://github.com/stevearc/overseer.nvim). The plugin reuses an existing Overseer setup, actions, task-list keymaps, and output settings without replacing them, and only initializes Overseer's commands/templates if they are not already active. `gradle.keymaps` controls the default shortcuts; set a value to `false` to omit it, and existing user mappings are never overwritten.

| Default shortcut | Action |
|---|---|
| `<leader>Gg` | Gradle task picker (discovers tasks on demand) |
| `<leader>Ge` | Execute Gradle command |
| `<leader>Gb` | Gradle build |
| `<leader>Gt` | Gradle test |
| `<leader>Gr` | Gradle run |
| `<leader>Gc` | Gradle clean |
| `<leader>Gw` | View running tasks (Overseer task list) |

The integration detects Groovy (`settings.gradle`/`build.gradle`) and Kotlin DSL (`settings.gradle.kts`/`build.gradle.kts`) projects using the same nested/multi-module root rules as NetBeans, prefers the project's executable `gradlew` (including a module-local wrapper inside a reactor), and reads the wrapper version from `gradle/wrapper/gradle-wrapper.properties` (including escaped URLs and inherited wrapper checkouts). Without a project wrapper it falls back to `GRADLE_HOME/bin/gradle` and then `gradle` on `PATH`; a wrapper that exists but is not executable is reported instead of silently switching Gradle versions. The originating module/build context is retained through discovery and the Overseer pre-start guard so the same wrapper stays selected, and JDK compatibility is evaluated against that selected wrapper's distribution version rather than a different reactor wrapper.

Gradle execution shares the exact runtime JDK resolver used by the NetBeans importer, including wrapper compatibility, project Java targets/toolchains, explicit `gradle_jdk` strings/functions, `netbeans.hint.jdkPlatform` handling, and on-demand managed JDK provisioning when `auto_install` is enabled. `JAVA_HOME` and `PATH` are set only for each spawned Gradle invocation (or hidden build task), so the global environment and project files are untouched.

- Automatic tasks and discovery: standard build/test/run/clean tasks are registered with Overseer as soon as the plugin is configured for a trusted Gradle project. Opening `<leader>Gg` (or calling `require("netbeans_lsp.integrations.gradle").discover_tasks(...)`) runs the project's wrapper with `tasks --all` on demand, parses task groups/descriptions (including subproject tasks), caches the result with a build-file fingerprint, and makes additional tasks available to the Overseer picker. Concurrent discovery requests join one process and cache/cancel by compatible invocation context (effective build root, selected wrapper/module, wrapper version, launch cwd, Gradle user home, resolved Java runtime, and configuration/setup generation), so reactor/module wrappers and dynamic or reconfigured Java runtimes stay separate, equivalent requests coalesce, and an older generation cannot repopulate a newer configuration's cache; cache lookups require a matching runtime identity (falling back to standard tasks on a miss). Pending discovery metadata, cache lookup, cancellation, and the Overseer pre-start guard do not invoke dynamic `gradle_jdk` resolvers or probe project-supplied JDK binaries until project trust is validated; runtime resolution happens only after approval. Discovery coalescing is deferred to the post-trust runtime key, so requests with distinct per-request `jdk_opts` stay separate while equivalent requests share one process. Failed or cancelled discovery invokes its callback once and reports the error. Pending discovery during a held trust prompt is tracked and can be cancelled with `cancel_discovery(...)`; disabling/reconfiguring the integration while a prompt is pending prevents any spawn. This covers build logic discovery without adding wrapper/download files to the project.
- Trust: Gradle discovery and task execution are gated by the same activation trust policy. The build root, the effective settings/build root discovered from the launch cwd or a project-directory selector (including an enclosing build above the selected module, while keeping the original editor/wrapper context separate), the selected wrapper checkout and real target owner of symlinked wrappers, symlinked build/settings/properties files (including nested subprojects), explicitly included builds (`--include-build`) and their descriptor real owners, and explicit Gradle selectors (`-p`/`--project-dir`, `-b`/`--build-file`, `-c`/`--settings-file`, `-I`/`--init-script`, `--include-build`, and `-g`/`--gradle-user-home`) must be trusted before discovery or a task starts; relative selectors and relative Gradle homes are resolved against the actual child launch cwd used by the spawned process and preserved through guard revalidation. The effective Gradle user home follows Gradle's precedence (`-g` > `-D`/`--system-prop` `gradle.user.home` from CLI in attached/separate/equal forms or JVM options > `GRADLE_USER_HOME` > `~/.gradle`); selected custom homes with init scripts/config files (`init.gradle[.kts]`, `init.d/*.gradle[.kts]`, `gradle.properties`), their symlink real owners, and explicitly denied homes are added to trust roots while routine use of the normal `~/.gradle` home remains ungated. Competing project selectors fail closed. Interactive sessions may use the normal trust prompt; decisions are revalidated after prompts and again immediately before task dispatch. A guard component re-resolves the invocation and trust owners right before Overseer starts a task, so revoking trust, retargeting a wrapper symlink, changing the active setup, or a failed trust-store write blocks an already-created or selected task.
- Cancellation and output: each task runs as a normal Overseer task with your configured components, so the task list supports cancel/stop and opening or focusing live output. `require("netbeans_lsp.integrations.gradle").cancel_task(task)` and `.open_output(task, direction)` expose the same operations programmatically; `<leader>Gw` toggles the Overseer task list.

```lua
require("netbeans_lsp").setup({
  profile = "full",
  gradle = {
    keymaps = {
      picker = "<leader>Gg",
      execute = "<leader>Ge",
      -- Optional: build/test/run/clean/tasks or false to disable
    },
  },
  gradle_jdk = "/path/to/jdk-17", -- or a function(root) returning a path
})
```

### Automatic JDK management

The plugin manages the server runtime JDK and the Gradle runtime JDK separately without changing global `JAVA_HOME` or project build files.

- Server runtime: explicit `jdk_home`, then a compatible `JAVA_HOME`, then a managed JDK under `stdpath("data")/nb-lsp/jdks/<major>`, then existing installed JDKs (system directories, SDKMAN, Homebrew, `~/.jdks`, Maven `toolchains.xml`). Java 21 or newer is required for NetBeans 32.0.1. If no compatible JDK exists, `setup()` downloads Eclipse Temurin from the Adoptium API in the background, verifies its SHA-256 checksum, extracts it into a staging directory, and activates it after installation.
- Project/Gradle runtime: explicit `gradle_jdk`, then project signals in priority order: `.java-version`, `.sdkmanrc`, Gradle toolchains/`sourceCompatibility`, Maven compiler properties/toolchain configuration. Gradle wrapper compatibility is read from `gradle/wrapper/gradle-wrapper.properties` and constrains the daemon runtime interval (for example Gradle 8.3 supports up to Java 20, so a Java 17 target selects JDK 17; Gradle 9.0 requires Java 17+, so a Java 8 compile target still uses a JDK 17+ daemon). Compilation/toolchain targets are kept separate from the daemon runtime, and an automatically downloaded JDK is accepted only if it falls inside the wrapper's supported interval. The resolver only runs for Gradle build roots (Maven-only roots never trigger Gradle JDK work) and offers a compatible explicit server JDK (`jdk_home`) as a candidate within the wrapper interval. During native LSP startup, a project whose Gradle JDK is missing is provisioned in the background before its first NetBeans client starts; this preflight applies to the default root resolver as well as `root_markers` and `root_dir` overrides while preserving their precedence and deferred callback semantics. Provisioning requests are queued and joined by Java major (for example a Gradle 8.3 root needing Java 17 and a Gradle 7.2 root needing Java 11), every waiting root resumes when its runtime is ready, continuations are skipped if NetBeans was disabled, the setup was superseded, or the buffer/root became stale, and cancellation/errors are reported explicitly without starting a client with an unready runtime. `:NbCancel` also clears queued Gradle requests and pending retries even when another component's installation is active. Explicit `gradle_jdk` overrides keep working. The NetBeans importer and the Gradle integration share this resolver.
- Managed JDKs live at `stdpath("data")/nb-lsp/jdks/<major>` with entries in `manifest.json`; checksums use the Adoptium SHA-256 metadata, installs use staging/backup transactions, and interrupted installs recover backups on the next ensure/repair.
- `:checkhealth nb-lsp` reports the resolved server JDK source, missing-JDK warnings, and managed JDK validity.

```lua
require("netbeans_lsp").setup({
  jdk_home = "/path/to/jdk-21",       -- explicit server runtime
  gradle_jdk = "/path/to/jdk-17",     -- explicit Gradle runtime
  jdk = { server_major = 21, auto_install = true },
})
```

## Neovim

Add the plugin directory to your runtime path and run setup from your Neovim config.

```lua
vim.opt.runtimepath:prepend("/absolute/path/to/netbeans-lsp.nvim")
require("netbeans_lsp").setup({
  launcher = vim.fn.expand("~/.local/share/netbeans-lsp/extension/nbcode/bin/nbcode"),
  -- jdk_home = "/absolute/path/to/jdk-21", -- server JDK
  -- gradle_jdk = "/absolute/path/to/jdk-17", -- optional Gradle runtime JDK
})
```

With no `launcher` option, setup checks `NETBEANS_LSP` and then looks for `nbcode` on your `PATH`. Set `jdk_home` to choose the server JDK explicitly. Otherwise, setup passes `JAVA_HOME` if it is set and lets the launcher find Java if it is unset. The server JDK, the Gradle runtime JDK, and the project's Java target are independent settings.

## Project-specific Gradle JDK

NetBeans runs the Gradle Tooling API with the project's active Gradle runtime. To select it without editing the project, pass `gradle_jdk` to setup:

```lua
require("netbeans_lsp").setup({
  launcher = "...",
  jdk_home = "/path/to/jdk-21",
  gradle_jdk = "/path/to/jdk-17",
  -- or choose per project root:
  -- gradle_jdk = function(root) return root:match("legacy") and "/path/to/jdk-17" or nil end,
})
```

The plugin seeds the session's NetBeans user directory with a Java platform definition and the `javaRuntimeId` Gradle preference before launching the server; this is the mechanism verified against the NetBeans 32.0.1 bundle. If the project's root `gradle.properties` already contains `netbeans.hint.jdkPlatform`, that platform id is used for the registered JDK, so the project's NetBeans configuration stays in agreement. `netbeans.hint.jdkPlatform=default_platform` keeps the server JDK as the Gradle runtime. A project hint with no matching `gradle_jdk`, or a failure to configure the runtime, is reported by `:checkhealth nb-lsp` and at launch instead of silently falling back to the server JDK.

## Installation profiles

`setup()` supports two profiles:

- `full` (default, recommended): the NetBeans LSP plus Maven and Gradle integration, default build shortcuts, and which-key integration when the optional plugins are present.
- `core`: the NetBeans LSP, installer, JDK management, project activation, and health checks only. Optional integrations can be enabled individually, for example `maven = { enabled = true }`.

```lua
require("netbeans_lsp").setup({ profile = "full" })
require("netbeans_lsp").setup({ profile = "core" })
require("netbeans_lsp").setup({ profile = "full", shortcuts = false })
```

Options are merged over the profile defaults without modifying the table passed to `setup()`. List options such as `activation.markers` replace their defaults. Invalid option shapes are reported as setup errors instead of failing during startup.

## Configuration reference

`require("netbeans_lsp").setup(opts)` accepts a table merged over the
profile defaults without mutating the caller's table. Invalid option shapes are
reported as setup errors. The main options are:

| Option | Default | Description |
|---|---|---|
| `profile` | `"full"` | `"full"` or `"core"` feature profile. |
| `launcher` | auto-detected | Explicit `nbcode` executable; `NETBEANS_LSP` and `PATH` lookup are used when unset. |
| `jdk_home` | auto-detected | Explicit server JDK 21+ home. |
| `gradle_jdk` | `nil` | Explicit Gradle runtime JDK path or `function(root)` returning a path. |
| `maven_jdk` | `nil` | Explicit Maven runtime JDK path or `function(root)` returning a path. |
| `progress` | `true` | Show import/indexing/download progress and notifications. |
| `wizard` | `nil` | Show the first-run checklist automatically with empty options. Set to `true` to prompt with custom options or `false` to bypass preferences. |
| `auto_install` | `true` | Allow automatic runtime installation. Use `netbeans.auto_install` and `jdk.auto_install` to control individual downloads. |
| `lsp` | `{}` | Native Neovim LSP overrides such as `root_dir`, `root_markers`, `workspace_folders`, `settings`, `handlers`, `on_attach`. |
| `netbeans` | `{ version = "32.0.1", url = nil, sha512 = nil }` | Pinned managed bundle version and optional custom artifact/checksum overrides. |
| `jdk` | `{ server_major = 21, auto_install = true, vendor = "eclipse", image_type = "jdk", scan_system = true }` | Server JDK selection/download; `jdk.toolchains = false` can disable Maven toolchains scanning. |
| `activation` | `{ enabled = true, markers = {...}, gradle_projects = true, nested = true, nested_depth = 1, trust = true }` | Background project discovery, nested discovery depth, and trust prompts/gating. |
| `index` | `{ enabled = true }` | Persistent per-project NetBeans index cache. |
| `maven` | `{ enabled = nil, executable = nil, jdk_home = nil, auto_install = nil, keymaps = {...} }` | Optional `maven.nvim` integration; default shortcuts are listed below and can be set to `false`. |
| `gradle` | `{ enabled = nil, keymaps = {...} }` | Optional Overseer Gradle integration; default shortcuts are listed below and can be set to `false`. |
| `shortcuts` | profile default | Boolean toggle or `{ enabled = true|false }` for default build shortcuts. |
| `which_key` | profile default | Boolean toggle or `{ enabled = true|false }` for which-key group registration when available. |
| `conflict_warning` | `true` | Warn when another Java language server (such as JDT LS) attaches to a NetBeans Java buffer. |
| `reload` | `{ enabled = true, prompt = true }` | Build-file reload detection; `prompt = false` reloads automatically, `markers = {...}` replaces the watched marker list. |
| `archive` | `{ enabled = true, jdk_homes = nil }` | Open `jar:`/`nbjrt:` definition locations (JDK `lib/src.zip`, dependency source jars, including the `nbjrt:file:<jdk>!/modules/<module>/<path>` syntax) in read-only buffers at the encoding-correct cursor position; works through both the definition handler and native `vim.lsp.buf.definition()` (buffer hooks). `jdk_homes` adds JDKs searched for `nbjrt:` sources. Requires `unzip` on `PATH`; class-only entries without a source jar produce an actionable warning (no decompilation). Override `lsp.handlers['textDocument/definition']` to replace the handler path. |
| `dap` | `{ enabled = nil, preset = false, ui = false, stop_on_entry = false, java_path = nil }` | nvim-dap run/debug support via the NetBeans bundle's embedded `java+` debug adapter. When enabled (full profile default) and nvim-dap is installed, the server runs over sockets with the debug adapter in the same process and always uses an isolated (non-persistent) index cache, since socket jobs have no detached-writer guarantee; otherwise stdio transport is used unchanged. `:NbRun` (noDebug), `:NbDebug`, `:NbTest` (build-tool test run), and `:NbDebugTest` (attach) always run the incremental compile lifecycle and resolve the Maven/Gradle classpath through the shared gated invocations. JUnit debug requires junit-platform-console on the test classpath. Set `dap.preset = true` for Java debug shortcuts and `dap.ui = true` for the optional UI toggle. |

The `full` profile enables the Maven, Gradle, shortcut, and which-key features;
`core` disables optional integrations so only NetBeans, installation, JDK
management, activation/trust, status, reload detection, and health checks are
active. Optional integrations can still be enabled individually.

## LazyVim

If LazyVim's Java extra is enabled, disable it in `:LazyExtras` or remove its explicit import from your config. This keeps Eclipse JDT LS from attaching to the same Java buffers.

For a clean first install, save this in `lua/plugins/netbeans.lua`:

```lua
return dofile(vim.fn.expand("~/path/to/nb-lsp/lazyvim.lua"))({
  profile = "full",
  wizard = true,
  -- Optional setup overrides, for example:
  -- jdk_home = "/path/to/jdk-21",
})
```

For a core-only install, pass the profile to the same builder:

```lua
return dofile(vim.fn.expand("~/path/to/nb-lsp/lazyvim.lua"))({
  profile = "core",
})
```

`lazyvim.lua` uses `dofile()`, so it works before nb-lsp is on `runtimepath`, and it resolves the profile/feature options before declaring dependencies: `core` declares no Maven or Overseer dependencies, while `full` declares the ones enabled by its options. Once the plugin is already installed, `require("netbeans_lsp.integrations.lazyvim").spec(opts)` provides the same filtered specification programmatically.

A minimal lazy.nvim spec without the helper is also valid:

```lua
return {
  dir = "/absolute/path/to/netbeans-lsp.nvim",
  name = "netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = {
    profile = "full",
    launcher = vim.fn.expand("~/.local/share/netbeans-lsp/extension/nbcode/bin/nbcode"),
  },
}
```

### Plain Neovim packages

Plain Neovim can load the plugin and optional integrations from a package directory without a plugin manager. Clone or symlink the repositories under `site/pack/core/start/`:

```sh
mkdir -p "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/core/start"
git clone https://github.com/mohsenetc/nb-lsp.git \
  "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/core/start/netbeans-lsp.nvim"
# Optional integrations for the full profile:
git clone https://github.com/oclay1st/maven.nvim.git \
  "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/core/start/maven.nvim"
git clone https://github.com/MunifTanjim/nui.nvim.git \
  "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/core/start/nui.nvim"
git clone https://github.com/stevearc/overseer.nvim.git \
  "${XDG_DATA_HOME:-$HOME/.local/share}/nvim/site/pack/core/start/overseer.nvim"
```

Then call setup from `init.lua`:

```lua
require("netbeans_lsp").setup({ profile = "full" })
```

If you start a full-profile Maven UI through `:Maven` directly without a plugin manager, also call `require("maven").setup({})` when your configuration has not already configured maven.nvim; the nb-lsp keymaps initialize it automatically and preserve existing options. For Overseer, call `require("overseer").setup({})` only if you want the plugin's default task-list behavior configured explicitly; nb-lsp preserves any existing Overseer setup and initializes commands/templates on its own.

Or prepend an existing checkout at runtime with `require("netbeans_lsp.integrations.lazyvim").plain(opts).setup()`. The plugin never rewrites `init.lua` or your existing configuration.

Open a Java file inside a project and run `:checkhealth nb-lsp` to see the resolved launcher, Apache NetBeans bundle version, server JDK, effective Gradle runtime, project root, session state, and log locations. Pass standard Neovim LSP overrides under `opts.lsp`, including `root_markers`, `root_dir`, `settings`, and `handlers`.

## Project roots and diagnostics

Without an explicit `root_dir` or `root_markers`, the plugin resolves the build root before starting NetBeans: Maven modules resolve to the outermost aggregator that builds them (including nested aggregators), Gradle subprojects resolve to the directory with `settings.gradle`, and nested independent builds keep their own root. `.git` is used only as a last-resort root when no build file is found inside the checkout. Set `lsp.root_markers` or `lsp.root_dir` to take over root selection; calling `setup()` again replaces the previous root selection.

Import, download, and indexing progress is shown as an in-place progress line in the message area; set `progress = false` to suppress it. NetBeans import warnings and errors are wrapped into readable notifications and deduplicated. Maven priming output is captured to the session log directory, and failed imports report the actionable error lines with the log path. Run `:messages` for notification history. Configuration from an earlier `vim.lsp.config("netbeans", { ... })` call (settings, `on_attach`, explicit `root_dir`, lifecycle hooks, and handlers) is preserved; `opts.lsp` overrides it.

Each server process gets an isolated NetBeans user directory and log directory under Neovim's cache:

```
stdpath("cache")/nb-lsp/sessions/<project>-<hash>-<pid>-<n>/
  userdir/var/log/messages.log   NetBeans server log
  logs/server-stderr.log         launcher/JVM stderr
  logs/server-output.log         captured Maven/import console output
```

`:checkhealth nb-lsp` prints the exact paths for the running client, including whether its persistent index cache was reused or rebuilt (or why the session is isolated).

## Lombok and generated members

Lombok annotation processing depends on compatibility between the Lombok version
in the project's processor path and the compiler bundled with NetBeans. The
NetBeans 32.0.1 bundle uses a Java 27-based `nb-javac`; in verification on that
bundle, Lombok 1.18.48 resolved `@Data` accessors, the `@Slf4j` fields, and
completion/diagnostics for generated members, while older Lombok 1.18.28 missed
some generated members. Configure Lombok on Maven's `annotationProcessorPaths`
or Gradle's annotation processor configuration, and keep the Lombok version
compatible with your NetBeans bundle (see
`tests/fixtures/lombok-app` for a tested Maven fixture).

## Scope

Milestone 2 implements standard Java LSP features plus managed installation,
separate server/Maven/Gradle runtimes, automatic trust-gated activation,
persistent indexing, Maven/Gradle integrations, status/conflict diagnostics,
and build-file reload detection. Archive source navigation opens
`jar:`/`nbjrt:` definition locations (JDK `lib/src.zip` entries and
dependency source jars, including sibling `-sources.jar` fallback for
class entries) in read-only buffers at the requested line/column, with
an actionable warning when no source is available. Optional nvim-dap
integration (Milestone 4) runs and debugs one main class or JUnit test
through the NetBeans bundle's embedded `java+` debug adapter over a
socket transport (stdio remains the default when dap is disabled or
nvim-dap is absent). Interactive refactoring prompts (Milestone 5)
cover Extract Superclass/Interface via NetBeans' quick-pick/input-box
requests; HTML-page refactorings (Move, Change Method Parameters)
are not supported yet because they need a webview host. Each server process gets
its own session user directory for logs and configuration under Neovim's cache
directory so parallel Neovim sessions can open the same project independently,
while sequential launches reuse a per-project persistent NetBeans index cache (a
concurrent second session falls back to an isolated cache).

Smoke-tested on macOS ARM64 with NetBeans 32.0.1, Temurin 21, and Neovim 0.12.6. Both plain Neovim and an isolated LazyVim setup passed completion, hover, cross-file go-to-definition, live diagnostics, and clean server exit on a small Maven project.

Phase 2.10 real integration verification used Neovim 0.13.0, Apache NetBeans
32.0.1, Corretto 21.0.9 as the server JDK, Corretto 17.0.16 as the Gradle JDK,
Gradle 8.8, and Lombok 1.18.48 on macOS ARM64: the public Maven, Gradle, nested
Maven-in-Git, warm-cache, and Lombok fixtures were copied to disposable temp
directories and imported by a real headless server. Identity, completion, hover,
cross-file definition, live diagnostics, no IDE metadata in the checkout,
unrelated-git-repository non-activation, warm-cache reuse (cache hit, sentinel
preserved, metadata ready/clean exit), Lombok-generated accessor diagnostics and
completion, and clean client shutdown with no leftover processes all passed.

The setup/diagnostics milestone was verified with NetBeans 32.0.1, Temurin 21 as the server JDK, Temurin 17 as the Gradle JDK, and Neovim 0.12.6 on macOS ARM64: Gradle 8.3 with the server on JDK 21 and Gradle on JDK 17, Maven and Gradle multi-module roots, nested Maven/Gradle builds, completion/hover/cross-file definition/live diagnostics, import failure reporting, and `:checkhealth nb-lsp`. Real-bundle verification of persistent indexing used NetBeans 32.0.1 and Corretto 21.0.9 on macOS ARM64 for a cold Maven import and a warm sequential reopen reusing `var/cache/index`; concurrent session isolation, invalidation, failed-launch recovery, and cache commands are covered by the isolated regression suite. Maven integration verification covered nested/multi-module projects, `mvnw`/existing/managed Maven resolution (including a real managed Apache Maven 3.9.11 download/install), trust gating of build roots and inherited wrappers, separate Maven runtime and toolchain resolution (including version ranges/vendors), generated per-invocation launchers with preserved child-wrapper context and plain-directory cwd, managed backup recovery, the real `maven.nvim` console hook, and keymap preservation. Gradle integration verification covered Groovy Gradle 8.3 and Kotlin DSL Gradle 8.8 projects using cached Gradle distributions through `gradlew` wrapper scripts, shared JDK 17/21 selection (Gradle 8.3 running on JDK 17 while the server and global `JAVA_HOME` stayed on JDK 21), real `tasks --all` discovery, task execution and cancellation, task output viewing, guard trust revalidation, denied user-home init-script blocking (including separated `-D` spelling), denied composite-build descriptor symlink owners, enclosing settings-root validation for selectors/launch cwd (including unequal base/launch cwd guard checks), attached/separated `-D` and `--system-prop` user homes, trust-before-resolver/probe checks for denied discovery/cache/cancel/guard paths, concurrent module/reactor wrapper discovery and cancellation context, overlapping and same-generation dynamic discovery across JDK configuration changes, distinct per-request JDK options with post-trust coalescing, module/reactor wrapper mismatch guard and discovery, and real `overseer.nvim` configuration/keymap preservation. Status and conflict verification covered Gradle/Maven project status fields, wrapper/JDK/target resolution, incompatible-runtime errors, untrusted-project resolver/probe suppression, active-session versus next-launch server/Gradle runtime metadata (including live server-effective, error, and partial read-only snapshot states under revoked trust), panel subject preservation across panel refreshes, native-root overrides, initializing clients, project-scoped log selection for stopped/simultaneous projects with transitive nanosecond/PID/launch-sequence ordering across permutations, indexing/diagnostic counts, unstubbed two-project status log/reimport command-path targeting, log viewer/command behavior, JDT LS-style conflict warning deduplication across repeated setup and unrelated detaches with autocmd wiring, `conflict_warning = false`, and non-interference with the other Java server. Reload detection verification covered all reload markers (including nested wrapper/catalog and Maven config paths), custom marker overrides and config validation, active/stopped/pending/unowned project selection, native and nested active roots, reactor modules versus inactive independent nested Maven/Gradle builds, explicit native-root ownership, UI accept/decline/cancel prompts, in-flight prompt deduplication, stale prompt callbacks across setup changes, trust revocation while prompts are open and before automatic reloads (including secondary workspace folders), delayed prompts discarded after nested-client ownership changes, executing emitted headless `:NbReload` hints against both ancestor and native-root clients, headless notifications, `reload.prompt = false` auto reload, `FileChangedShellPost`, and teardown/setup integration; a real NetBeans 32.0.1 probe confirmed external `pom.xml` writes do not trigger automatic project reimport, and a real headless save verified prompt notification plus automatic reload restarting the client.

## Tests

Run the self-contained module checks with:

```sh
nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/unit.lua
```

`tests/unit.lua` runs the focused suites in fresh Neovim processes with isolated
state, including `tests/native_config.lua`, `tests/installer.lua`,
`tests/jdk.lua`, `tests/activation.lua`, `tests/index.lua`, `tests/maven.lua`,
`tests/gradle.lua`, `tests/status.lua`, and `tests/reload.lua`. It also checks
the public fixtures under `tests/fixtures/` (`maven-app/`, `gradle-app/`, and
`lombok-app/`); always copy a fixture to a disposable directory before running
an import or build.

An optional first-install smoke test exercises the repository-level `lazyvim.lua`
spec with actual lazy.nvim, the plain Neovim `pack/start` layout, and the real
`maven.nvim`/`overseer.nvim` integrations in isolated state (including the real
Overseer task path and console-unload cancellation). It needs network access
(or an existing lazy.nvim checkout in `NB_LSP_LAZY_NVIM`):

```sh
./tests/package_smoke.sh
```

Real headless NetBeans integration checks use the public fixtures and live
NetBeans bundle before running Maven, Gradle, nested Git, warm-cache reopen, and
Lombok scenarios:

```sh
NB_LSP_LAUNCHER=/path/to/nbcode/bin/nbcode \
NB_LSP_JDK_HOME=/path/to/jdk-21 \
NB_LSP_GRADLE_JDK_HOME=/path/to/jdk-17 \
./tests/real_integration.sh
```

`real_integration.sh` copies every fixture to a temp directory and uses an
`env -i` scenario environment with isolated HOME, XDG config/data/cache/state,
`NVIM_LOG_FILE`, and `GRADLE_USER_HOME` (cached Gradle distributions are copied
into isolated state rather than writing the caller's cache), checks that process
inspection succeeded before asserting no NetBeans processes remain, and prints
`SKIP` if the required real launcher/JDK environment variables are not set. The
Gradle scenario verifies the selected launcher matches the fixture's Gradle 8.8
version and checks the effective Gradle/Java runtime recorded by the real
import. Set `NB_LSP_SKIP_LOMBOK=1` to skip the network-dependent Lombok
dependency resolution, or `NB_LSP_GRADLE_BIN` to select a matching Gradle 8.8
launcher explicitly. No plugin state, indexes, logs, downloaded runtimes, or
IDE metadata are written into the repository or caller cache.

### Known limits and unverified areas

- Platform verification is macOS ARM64; Linux is supported by the launcher and
  installer paths but was not run in this phase, and Windows is not verified.
- Reload detection listens to Neovim `BufWritePost` and
  `FileChangedShellPost` events; a continuous background filesystem watcher is
  not implemented.
- Interactive `vim.ui.select` prompts (trust, reload, status) are covered
  headlessly with stub/real float commands, not a visual terminal session.
- Lombok compatibility depends on the NetBeans compiler bundle; recheck the
  resolved Lombok version when changing NetBeans or Lombok (the tested
  combination is NetBeans 32.0.1 with Lombok 1.18.48).
- Performance comparisons against JDT LS/IntelliJ LSP remain pending:
  the benchmark harness (`tests/benchmark.sh`, see `doc/BENCHMARKS.md`)
  has one recorded NetBeans-only smoke run (maven-app fixture,
  2 repeats); memory/CPU are not collected yet, and the ≥5-repeat
  multi-fixture comparison has not been run.
- Archive navigation needs `unzip` on `PATH`; class-only entries
  without a source jar get an actionable warning (no decompilation),
  and `nbjrt:` URIs are unit-verified only (the 32.0.1 bundle emits
  `jar:...src.zip` locations instead).
- Debugging requires the dap feature plus nvim-dap installed (socket
  transport; stdio otherwise). JUnit debug needs
  junit-platform-console on the test classpath; Gradle debug
  classpath resolution is unit-tested but not live-run.
- Refactoring prompts cover Extract Superclass/Interface only;
  HTML-page refactorings (Move, Change Method Parameters) and
  multi-step generator flows are not wired yet.

[Apache License 2.0](LICENSE)
