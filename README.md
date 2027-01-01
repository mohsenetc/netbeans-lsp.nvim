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

## Quick start

For LazyVim, disable the `lang.java` extra in `:LazyExtras` (or remove its explicit import) so Eclipse JDT LS does not attach, then add this GitHub core spec in `lua/plugins/netbeans.lua`:

```lua
return {
  "mohsenetc/netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = { profile = "core", wizard = true },
}
```

For the bundled full profile with Maven, Gradle, and debug helpers, use the [`lazyvim.lua` spec builder](#lazyvim). Plain Neovim can install from the [package layout](#plain-neovim-packages) or prepend a checkout to `runtimepath` as shown under [Neovim](#neovim). Then open a Java project, answer the trust prompt, and run `:checkhealth netbeans-lsp.nvim`; see [Automatic project activation and trust](#automatic-project-activation-and-trust) for trust gating and headless use.

## Requirements

- Neovim 0.12 or newer
- JDK 21 or newer (or let `setup()` provision a managed Temurin JDK when downloads are enabled)
- `curl`, `tar`, and `unzip` on `PATH` for managed downloads/extraction and archive source navigation
- The headless Apache NetBeans server bundle if not using managed installation

Download the [Apache NetBeans VS Code extension](https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/) and extract the `extension/nbcode` directory from the VSIX. The rest of the extension is unnecessary for this setup.

```sh
(
  set -eu
  TMP="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-install.XXXXXX")"
  trap 'rm -rf "$TMP"' 0
  cd "$TMP"
  curl -fsSLO https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/apache-netbeans-java-32.0.1.vsix
  curl -fsSLO https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/apache-netbeans-java-32.0.1.vsix.sha512
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 512 -c apache-netbeans-java-32.0.1.vsix.sha512
  else
    sha512sum -c apache-netbeans-java-32.0.1.vsix.sha512
  fi
  mkdir -p "$HOME/.local/share/netbeans-lsp"
  unzip -q apache-netbeans-java-32.0.1.vsix 'extension/nbcode/*' -d "$HOME/.local/share/netbeans-lsp"
)
```

Use the extracted `extension/nbcode/bin/nbcode` as your launcher on macOS and Linux. Keep the whole `nbcode` directory together. Apache publishes a [SHA-512 checksum](https://downloads.apache.org/netbeans/netbeans-vscode-ext/32.0.1/apache-netbeans-java-32.0.1.vsix.sha512) alongside the archive; verify it before extracting.

### Interactive setup

Call `require("netbeans_lsp").setup()` to open a first-run checklist in Neovim. If you already pass options, add `wizard = true` to show it on first use, or run **`:NbSetup`** whenever you want to change your choices. Headless startup skips the prompt.

Use **j/k** or the arrow keys to move, **Space** to toggle, **Enter** to save and apply, and **q** or **Esc** to cancel. Cancelling first-run setup leaves initialization paused until you run `:NbSetup` or restart. Cancelling a later edit keeps the current settings.

- Select Maven and Gradle independently. These switches control the optional build integrations. NetBeans still recognizes both project types.
- Allow automatic downloads of missing NetBeans and JDK runtimes separately. Existing launchers and compatible JDKs are reused. `auto_install = false` disables both downloads.
- Enable nvim-dap, the [Java debug shortcuts](doc/CHEATSHEET.md#4-debugging-java-nvim-dap), and optionally nvim-dap-ui. The full wizard preselects the shortcuts. They only apply to Java buffers and skip existing mappings.

Preferences live in `stdpath("data")/netbeans-lsp.nvim/setup-<profile>.json`. Explicit Lua settings take priority and appear as locked rows. Use `wizard = false` to ignore saved preferences and disable the wizard. Existing preferences from the previous data directory are migrated once as described under [Upgrading from earlier releases](#upgrading-from-earlier-releases). Your Neovim config and project files stay unchanged.

The included LazyVim builder reads preferences when it builds the dependency list, before the wizard opens. Restart Neovim after changing plugin selections so Lazy can resolve the new dependencies and running servers can pick up transport changes. Plain Neovim users install optional plugins separately and configure `require("dapui").setup()` if using the debug UI.

### Managed installation

You do not need to install NetBeans manually. When no `launcher`, `NETBEANS_LSP`, or `nbcode` on `PATH` is found, `setup()` downloads the pinned Apache NetBeans 32.0.1 bundle on macOS and Linux (ARM64 and x86_64), verifies its pinned SHA-512 checksum, extracts it in a staging directory, and installs it under Neovim's data directory:

```text
stdpath("data")/netbeans-lsp.nvim/
  netbeans/<version>/bin/nbcode
  jdks/<major>/               managed Temurin JDKs (for example jdks/21)
  maven/<version>/bin/mvn     managed Apache Maven (3.9.11)
  downloads/                  verified archives and resumable .part files
  locks/                      cross-process installation locks
  manifest.json               current/previous versions and installed components
  setup-<profile>.json        saved wizard preferences
  trust.json                  trusted project decisions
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
| `:NbRun [MainClass] [program args...]` | Compile incrementally, resolve the runtime classpath, stream build/application output into the run panel, and launch a main class without debugging (direct Java on dual Maven+Gradle roots; `noDebug` otherwise) |
| `:NbDebug [MainClass] [program args...]` | Compile and launch a main class under the debugger, streaming output into the run panel (breakpoints/continue use nvim-dap; dual Maven+Gradle roots use loopback JDWP attach) |
| `:NbRunLog` | Reopen a hidden run panel or restore its one-line minimized state without starting or restarting anything |
| `:NbRunStop [run id]` / `:NbStop [run id]` | Stop the selected netbeans-lsp.nvim main launch (direct Java or ordinary `java+` DAP main), or an explicit panel run id; scoped to netbeans-lsp.nvim launches and leaves unrelated sessions untouched. Also available via the panel `[■ Stop]` button and `Shift+F5` |
| `:NbTest [Class[#method]]` | Run one JUnit test class/method through the build tool's test runner (Maven Surefire / Gradle Test) under the same gated invocations |
| `:NbDebugTest [Class[#method]]` | Debug one JUnit test: spawn the JUnit Platform Console Launcher suspended on JDWP and attach the NetBeans adapter (requires junit-platform-console on the test classpath) |
| `:NbExtractSuperclass` / `:NbExtractInterface` | Interactive Extract Superclass/Interface refactoring at the cursor (member quick-pick, then class-name prompt; applied via LSP workspace edits) |
| `:checkhealth netbeans-lsp.nvim` | Report launcher/bundle version, server JDK, project/Gradle runtime, session logs, and cache reuse state |

Set `auto_install = false` to disable automatic download in `setup()`. Managed archives live outside project checkouts; `:NbRepair` removes leftover staging directories after recovering backups.

### Upgrading from earlier releases

Earlier releases used `stdpath("data")/nb-lsp` and `stdpath("cache")/nb-lsp`. This release uses `stdpath("data")/netbeans-lsp.nvim` and `stdpath("cache")/netbeans-lsp.nvim` while keeping `require("netbeans_lsp").setup(opts)`, the `launcher`/`NETBEANS_LSP` overrides, and the `NB_LSP_*` test/benchmark environment variable names. Fresh installs use only the new paths.

On first access after an upgrade, the legacy data directory's saved preferences (`setup-<profile>.json`), trust decisions (`trust.json`), and managed-installation manifest (`manifest.json`) are copied once into the new data directory when the corresponding destination file does not exist. Existing newer files in the new directory always win, legacy files and managed component directories are left untouched, and each file is marked complete durably and independently. Completed or pre-existing files are never re-imported after deletion or reset, including across Neovim restarts. An unreadable or failed legacy file is retried on later lookups/restarts without blocking unrelated completed files; after recovery only that failed file is retried.

Trust migration fails closed. If legacy `trust.json` is unreadable or its durable completion marker cannot be written, trust stays unset (`get_decision` returns `nil`) and the next interactive use prompts again. The trust completion marker is published before the trust destination; if publishing the final trust destination fails after that marker exists, trust remains unset across restarts and requires fresh decisions (`:NbTrust` or the interactive trust prompt), and the legacy trust file is not re-imported. Rollback never deletes a shared destination file; only private temporary files are removed.

Session logs and persistent index caches are intentionally fresh: they are not migrated from `stdpath("cache")/nb-lsp`; the new cache directory is populated on first launch and indexes rebuild. The legacy cache directory is left untouched and can be removed manually after verifying the upgrade. The migrated manifest is copied as-is; keep the legacy data directory while its managed components remain referenced by manifest paths. `:NbInstall` reuses valid installations recorded in the manifest and does not relocate them to the new directory; new installs and updates use the new directory. See [Persistent indexing and cache commands](#persistent-indexing-and-cache-commands) for the current cache layout.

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
- Trust: automatic import may execute project-controlled build logic. A one-time prompt asks whether to trust an unfamiliar project before importing or running wrappers; the decision is stored atomically under an installer lock at `stdpath("data")/netbeans-lsp.nvim/trust.json` outside the repository. Trust is validated for the project root, every explicit `workspace_folders` entry, and each Java buffer's owning build root before either foreground or background launch, including when the root resolver returns nil and when an already-running client would be reused; standalone Java buffers without a build stay allowed. The actual launch configuration is rechecked at client creation and attachment so later native config changes are honored (valid explicit lists are preserved). Untrusted projects are skipped with an actionable message (headless sessions never auto-trust), and current trust/enablement is revalidated after prompts and runtime provisioning before any client starts. Use `:NbTrust [path]` and `:NbUntrust [path]`; module/child paths and explicit workspace folder arguments resolve to the same converged effective trust root used at startup (exact or deepest matching workspace folder), while no-argument commands use the current root selection. Existing trust files are migrated fail-closed as described under [Upgrading from earlier releases](#upgrading-from-earlier-releases).

### Persistent indexing and cache commands

Persistent per-project NetBeans caches live outside project checkouts under Neovim's cache directory:

```text
stdpath("cache")/netbeans-lsp.nvim/projects/<project>-<hash>/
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
- Executable precedence: explicit `maven.executable`, project `mvnw` (including an ancestor wrapper in the same checkout), `MAVEN_HOME`/`M2_HOME`, existing `mvn` on `PATH`, then managed Apache Maven 3.9.11 under `stdpath("data")/netbeans-lsp.nvim/maven/<version>`. If none is available, `:NbInstall` (when the Maven feature is enabled) or the first Maven invocation installs the pinned Maven archive after SHA-512 verification (disable with `maven.auto_install = false` or top-level `auto_install = false`). Custom `maven.nvim` `mvn_executable` settings are preserved and used instead of this resolution. Managed replacements keep the previous installation as a `.old-*` backup until validation and manifest commit; a validated backup is recovered under the per-version lock on the next ensure/install even offline.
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

- Server runtime: explicit `jdk_home`, then a compatible `JAVA_HOME`, then a managed JDK under `stdpath("data")/netbeans-lsp.nvim/jdks/<major>`, then existing installed JDKs (system directories, SDKMAN, Homebrew, `~/.jdks`, Maven `toolchains.xml`). Java 21 or newer is required for NetBeans 32.0.1. If no compatible JDK exists, `setup()` downloads Eclipse Temurin from the Adoptium API in the background, verifies its SHA-256 checksum, extracts it into a staging directory, and activates it after installation.
- Project/Gradle runtime: explicit `gradle_jdk`, then project signals in priority order: `.java-version`, `.sdkmanrc`, Gradle toolchains/`sourceCompatibility`, Maven compiler properties/toolchain configuration. Gradle wrapper compatibility is read from `gradle/wrapper/gradle-wrapper.properties` and constrains the daemon runtime interval (for example Gradle 8.3 supports up to Java 20, so a Java 17 target selects JDK 17; Gradle 9.0 requires Java 17+, so a Java 8 compile target still uses a JDK 17+ daemon). Compilation/toolchain targets are kept separate from the daemon runtime, and an automatically downloaded JDK is accepted only if it falls inside the wrapper's supported interval. The resolver only runs for Gradle build roots (Maven-only roots never trigger Gradle JDK work) and offers a compatible explicit server JDK (`jdk_home`) as a candidate within the wrapper interval. During native LSP startup, a project whose Gradle JDK is missing is provisioned in the background before its first NetBeans client starts; this preflight applies to the default root resolver as well as `root_markers` and `root_dir` overrides while preserving their precedence and deferred callback semantics. Provisioning requests are queued and joined by Java major (for example a Gradle 8.3 root needing Java 17 and a Gradle 7.2 root needing Java 11), every waiting root resumes when its runtime is ready, continuations are skipped if NetBeans was disabled, the setup was superseded, or the buffer/root became stale, and cancellation/errors are reported explicitly without starting a client with an unready runtime. `:NbCancel` also clears queued Gradle requests and pending retries even when another component's installation is active. Explicit `gradle_jdk` overrides keep working. The NetBeans importer and the Gradle integration share this resolver.
- Managed JDKs live at `stdpath("data")/netbeans-lsp.nvim/jdks/<major>` with entries in `manifest.json`; checksums use the Adoptium SHA-256 metadata, installs use staging/backup transactions, and interrupted installs recover backups on the next ensure/repair.
- `:checkhealth netbeans-lsp.nvim` reports the resolved server JDK source, missing-JDK warnings, and managed JDK validity.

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

With no `launcher` option, setup checks `NETBEANS_LSP` and then looks for `nbcode` on your `PATH`. The server JDK follows the resolution order described under [Automatic JDK management](#automatic-jdk-management): explicit `jdk_home`, then a compatible `JAVA_HOME`, then a managed JDK, then installed JDKs; when no compatible JDK is found and downloads are enabled, setup provisions a managed JDK. The server JDK, the Gradle runtime JDK, and the project's Java target are independent settings.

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

The plugin seeds the session's NetBeans user directory with a Java platform definition and the `javaRuntimeId` Gradle preference before launching the server; this is the mechanism verified against the NetBeans 32.0.1 bundle. If the project's root `gradle.properties` already contains `netbeans.hint.jdkPlatform`, that platform id is used for the registered JDK, so the project's NetBeans configuration stays in agreement. `netbeans.hint.jdkPlatform=default_platform` keeps the server JDK as the Gradle runtime. A project hint with no matching `gradle_jdk`, or a failure to configure the runtime, is reported by `:checkhealth netbeans-lsp.nvim` and at launch instead of silently falling back to the server JDK.

## Run panel, F5/Shift+F5, and main launches

`:NbRun`, `:NbDebug`, and `<F5>` (when `dap.enabled` and `dap.preset = true`) create one run panel at the bottom and stream compile and application output live. Classpath resolution appears as a status phase with failure details in the panel; raw classpath command output is intentionally hidden. Open/restore/update operations preserve focus. `Shift+F5` stops the selected main launch from the panel or a Java preset buffer, with `:NbRunStop`/`:NbStop` and the `[■ Stop]` button as equivalent controls.

### Panel controls, focus, and retention

- The panel is a real bottom split, 10 rows high when expanded: a pinned clickable winbar plus 9 log rows. The winbar shows the selected run and status (`compiling`, `resolving classpath`, `launching`, `running`, `paused`, `exception`, `exit 0`, `failed (...)`, `terminated`, `stop failed`, `stop unconfirmed`, or a launch/attach failure) with `[-]`/`[+]` minimize/restore, `[x]` close, and `[■ Stop]` selected-run stop controls.
- While the panel has focus: `Shift+F5` (`<S-F5>`) stops the selected main run without closing, minimizing, or restoring the panel; `m` minimizes/restores, `Enter` restores a minimized panel, `q` closes it, `G` follows the tail, `gg` jumps to the top, and `j`/`k`/arrows/`Ctrl-E`/`Ctrl-Y`/`Ctrl-D`/`Ctrl-U`/mouse wheel scroll. Clicking `[-]`/`[+]` toggles minimize, clicking `[x]` closes, and clicking `[■ Stop]` stops the selected run; non-left clicks are ignored.
- Minimize collapses to its single status row (the clickable winbar, including `[■ Stop]`); restore returns to 10 rows without stealing window focus. Closing hides the panel without stopping a build or application. Hidden panels do not reopen automatically on new output, status updates, or process exit—use `:NbRunLog` (or start a new launch) to show the retained output. `:NbRunLog` reopens a hidden panel, restores a minimized one, reuses the same window/run, and does not create another run or panel. Stopping a run preserves the panel's expanded/minimized/hidden state, source focus, and retained logs.
- Logs are retained in memory and bounded (2,000 lines per run, 8 retained runs, output tails for diagnostics). Stopping or closing the panel never clears retained logs; closing/minimizing also never stops a run. External window/buffer closure is cleaned up without leaking global options, and direct launches are stopped on `VimLeavePre`.
- Panel status reports the Java process exit code/signal, not application readiness. A real invalid `--server.port=INVALID` run printed `APPLICATION FAILED` in the panel even though Spring's JVM returned exit code 0, so the panel status was `exit 0`; read the streamed log for application-level startup failures.

### F5, Shift+F5, breakpoints, and feature gating

- `<F5>` and the other preset keys, including `<S-F5>` (`Shift+F5` stop), are registered only in Java buffers when the `dap` feature is enabled and `dap.preset = true`; existing user mappings are preserved, including an existing `<S-F5>` mapping. With `preset = false`, preset shortcuts are removed while `:NbRun`/`:NbDebug` still work when `dap.enabled` is true. With `dap.enabled = false`, no preset mappings are installed and `:NbRun`/`:NbDebug` refuse without opening a panel or creating a run. The panel buffer also has its own local `<S-F5>` stop mapping while the panel exists.
- `Shift+F5` stops the selected main launch through the same shared action as `[■ Stop]` and `:NbRunStop`/`:NbStop`. From a Java buffer it works with the panel expanded, minimized, or hidden: it does not open, restore, or focus the panel, preserves source focus and panel state, retains logs, and leaves other runs and unrelated nvim-dap sessions untouched. If the terminal intercepts `Shift+F5` or an existing user mapping owns `<S-F5>`, use `:NbStop` / `:NbRunStop` (or click `[■ Stop]`) as the terminal fallback command.
- With no active nvim-dap session, `<F5>` runs `:NbDebug`. Launch stays behind the project trust gate: untrusted/denied projects do not open the panel, create a run, execute a wrapper, or start a process. Once trust is already recorded (or accepted in the prompt), the panel and its single run open immediately before async compilation completes; compile, classpath-resolution status, and launch phases reuse that run rather than creating duplicates.
- With any active nvim-dap session, `<F5>` calls `dap.continue()` only: it preserves continue for that session (including unrelated projects), does not launch a new debug session, and does not open/close the panel. Breakpoint mappings (`<F9>`, conditions) and breakpoints remain intact for both ordinary NetBeans DAP launches and dual-build direct-debug attaches.
- Application capture is scoped per launch: standard `java+` launches capture DAP stdout/stderr, exception details, nonzero exits/signals, launch errors, and termination into the panel run; direct launches capture process stdout/stderr and exit status. Configuration copies made by nvim-dap match by unique per-launch name or attach port/host/root, with `on_close` hooks on the bound session.

### Stop action, scope, and failure semantics

- The `[■ Stop]` button (expanded or minimized winbar), `Shift+F5` (panel or Java preset buffers, including with a hidden/minimized panel), and `:NbRunStop [run id]` / its `:NbStop [run id]` alias all route through the same scoped selected-run stop action (`require("netbeans_lsp.integrations.dap").stop_selected()`, backed by `stop` with a required selector: `run_id`, `launch_id`, or `root`). Programmatic `stop(...)` returns stopped and direct-launch counts.
- Scope is the selected netbeans-lsp.nvim main launch only: **direct Java** launches from dual Maven+Gradle roots and **ordinary `java+` DAP main launches** from single-build Maven/Gradle roots. Other panel runs, other direct launches, and unrelated nvim-dap sessions are never targeted, and selection never defaults through global `dap.session()`. Direct `:NbRun` launches have no nvim-dap session or breakpoints; direct `:NbDebug` attaches through nvim-dap for breakpoints/continue/step and cleans up its process when the session terminates or closes. `VimLeavePre` still stops active direct processes.
- Direct launch stops terminate the selected owned process, mark the run `terminated`, clean listeners/timers, and keep logs. Ordinary `java+` DAP main stops are asynchronous: dispatch sends `disconnect { terminateDebuggee = true }` and reports `Stop requested ... awaiting confirmation`; the run is marked `terminated` with `[application terminated]` only after the adapter confirms disconnect. If the adapter rejects or times out, or the session closes before confirmation, the run reports `stop failed` or `stop unconfirmed`, logs `[stop failed: ...]` / `[stop unconfirmed: ...]`, and shows an error notification that the application may still be running instead of claiming termination. A fallback request error while the session is still alive leaves the run active for retry; repeated stops while pending or after exit are no-ops.
- Closing or minimizing/hiding the panel never stops either kind of launch. JUnit test/debug flows (`:NbDebugTest` and test sessions) are not run-panel main launches; continue using nvim-dap controls (`dap.terminate()` / `dap.close()`) for those and for any unrelated session.

### Dual-build Maven+Gradle behavior and limits

- **When it applies:** only main-class `:NbRun`/`:NbDebug` (including `<F5>`) when the resolved build root has both `pom.xml` and Gradle build markers (`build.gradle[.kts]` or `settings.gradle[.kts]`, as in Spring PetClinic commit `3be767b`). Maven remains selected. Test workflows (`:NbTest`, `:NbDebugTest`) and single-build Maven/Gradle projects keep their existing paths.
- **Maven runtime classpath:** main classpath resolution passes `-DincludeScope=runtime`, excluding test-only dependencies (for example Spring Boot's test-scoped Docker Compose/Testcontainers starters) from the launched app. Test workflows keep `-DincludeScope=test`.
- **Direct launch:** the plugin compiles with Maven, resolves the runtime classpath, and starts the selected Java executable directly (no NetBeans `java+` launch request, so NetBeans cannot pick the Gradle build or run `processAot`/`aotClasses`). The executable is `dap.java_path` when set, otherwise the resolved Maven runtime JDK (`maven_jdk` / `maven.jdk_home` / project target / compatible fallback) with `JAVA_HOME`/`PATH` scoped to the child. Program arguments are preserved (including quoted arguments).
- **Debugging:** `:NbDebug` starts Java with `-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:<port>` and attaches the existing NetBeans `java+` adapter over loopback (`hostName`/`port`), preserving breakpoints, continue, stepping, exception stops, and cleanup. `:NbRun` adds no JDWP agent and does not suspend. A debug attach that never reports success fails after a bounded 15-second startup timeout, kills the owned process, and cleans listeners; successful attach/configurationDone cancels the timeout.
- **Limits:** this narrow path does not run Maven lifecycle goals beyond `compile` + `dependency:build-classpath` (no `spring-boot:run`, AOT, package/repackage, or build-plugin JVM arguments); only the selected Java executable, JDK environment, `-cp`, main class, and program args are applied. `dap.java_path` overrides the Maven runtime JDK for this direct launch. The shared stop controls (`[■ Stop]`, `Shift+F5`, `:NbRunStop`/`:NbStop`) target selected main launches for both direct dual-build and ordinary `java+` main runs; JUnit test sessions remain under nvim-dap controls. Direct `:NbRun` intentionally has no debugger controls; use `:NbDebug` for breakpoints. Live verification targets macOS with Neovim 0.13, NetBeans 32.0.1, and Spring PetClinic `3be767b` (dual-build Maven compile/classpath + direct Java/JDWP attach).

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
| `dap` | `{ enabled = nil, preset = false, ui = false, stop_on_entry = false, java_path = nil }` | nvim-dap run/debug support via the NetBeans bundle's embedded `java+` debug adapter. When enabled (full profile default) and nvim-dap is installed, the server runs over sockets with the debug adapter in the same process and always uses an isolated (non-persistent) index cache, since socket jobs have no detached-writer guarantee; otherwise stdio transport is used unchanged. `:NbRun` (noDebug), `:NbDebug`, `:NbTest` (build-tool test run), and `:NbDebugTest` (attach) always run the incremental compile lifecycle and resolve the Maven/Gradle classpath through the shared gated invocations. Main launches stream into the Run panel; dual Maven+Gradle roots use direct Java/loopback JDWP attach (see Run panel above). JUnit debug requires junit-platform-console on the test classpath. Set `dap.preset = true` for Java debug shortcuts and `dap.ui = true` for the optional UI toggle. |

The `full` profile enables the Maven, Gradle, shortcut, and which-key features;
`core` disables optional integrations so only NetBeans, installation, JDK
management, activation/trust, status, reload detection, and health checks are
active. Optional integrations can still be enabled individually.

## LazyVim

If LazyVim's Java extra is enabled, disable it in `:LazyExtras` or remove its explicit import from your config. This keeps Eclipse JDT LS from attaching to the same Java buffers.

For a clean first install from GitHub, save this in `lua/plugins/netbeans.lua`:

```lua
return {
  "mohsenetc/netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = { profile = "core", wizard = true },
}
```

For the full profile with its optional integrations, clone the repository locally and use the bundled spec builder:

```lua
return dofile(vim.fn.expand("~/path/to/netbeans-lsp.nvim/lazyvim.lua"))({
  profile = "full",
  wizard = true,
  -- Optional setup overrides, for example:
  -- jdk_home = "/path/to/jdk-21",
})
```

For a core-only install, pass the profile to the same builder:

```lua
return dofile(vim.fn.expand("~/path/to/netbeans-lsp.nvim/lazyvim.lua"))({
  profile = "core",
})
```

`lazyvim.lua` uses `dofile()`, so it works before netbeans-lsp.nvim is on `runtimepath`, and it resolves the profile/feature options before declaring dependencies: `core` declares no Maven or Overseer dependencies, while `full` declares the ones enabled by its options. Once the plugin is already installed, `require("netbeans_lsp.integrations.lazyvim").spec(opts)` provides the same filtered specification programmatically.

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
git clone https://github.com/mohsenetc/netbeans-lsp.nvim.git \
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

If you start a full-profile Maven UI through `:Maven` directly without a plugin manager, also call `require("maven").setup({})` when your configuration has not already configured maven.nvim; the netbeans-lsp.nvim keymaps initialize it automatically and preserve existing options. For Overseer, call `require("overseer").setup({})` only if you want the plugin's default task-list behavior configured explicitly; netbeans-lsp.nvim preserves any existing Overseer setup and initializes commands/templates on its own.

Or prepend an existing checkout at runtime with `require("netbeans_lsp.integrations.lazyvim").plain(opts).setup()`. The plugin never rewrites `init.lua` or your existing configuration.

Open a Java file inside a project and run `:checkhealth netbeans-lsp.nvim` to see the resolved launcher, Apache NetBeans bundle version, server JDK, effective Gradle runtime, project root, session state, and log locations. Pass standard Neovim LSP overrides under `opts.lsp`, including `root_markers`, `root_dir`, `settings`, and `handlers`.

## Project roots and diagnostics

Without an explicit `root_dir` or `root_markers`, the plugin resolves the build root before starting NetBeans: Maven modules resolve to the outermost aggregator that builds them (including nested aggregators), Gradle subprojects resolve to the directory with `settings.gradle`, and nested independent builds keep their own root. `.git` is used only as a last-resort root when no build file is found inside the checkout. Set `lsp.root_markers` or `lsp.root_dir` to take over root selection; calling `setup()` again replaces the previous root selection.

Import, download, and indexing progress is shown as an in-place progress line in the message area; set `progress = false` to suppress it. NetBeans import warnings and errors are wrapped into readable notifications and deduplicated. Maven priming output is captured to the session log directory, and failed imports report the actionable error lines with the log path. Run `:messages` for notification history. Configuration from an earlier `vim.lsp.config("netbeans", { ... })` call (settings, `on_attach`, explicit `root_dir`, lifecycle hooks, and handlers) is preserved; `opts.lsp` overrides it.

Each server process gets an isolated NetBeans user directory and log directory under Neovim's cache:

```
stdpath("cache")/netbeans-lsp.nvim/sessions/<project>-<hash>-<pid>-<n>/
  userdir/var/log/messages.log   NetBeans server log
  logs/server-stderr.log         launcher/JVM stderr
  logs/server-output.log         captured Maven/import console output
```

`:checkhealth netbeans-lsp.nvim` prints the exact paths for the running client, including whether its persistent index cache was reused or rebuilt (or why the session is isolated).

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

The setup/diagnostics milestone was verified with NetBeans 32.0.1, Temurin 21 as the server JDK, Temurin 17 as the Gradle JDK, and Neovim 0.12.6 on macOS ARM64: Gradle 8.3 with the server on JDK 21 and Gradle on JDK 17, Maven and Gradle multi-module roots, nested Maven/Gradle builds, completion/hover/cross-file definition/live diagnostics, import failure reporting, and `:checkhealth netbeans-lsp.nvim`. Real-bundle verification of persistent indexing used NetBeans 32.0.1 and Corretto 21.0.9 on macOS ARM64 for a cold Maven import and a warm sequential reopen reusing `var/cache/index`; concurrent session isolation, invalidation, failed-launch recovery, and cache commands are covered by the isolated regression suite. Maven integration verification covered nested/multi-module projects, `mvnw`/existing/managed Maven resolution (including a real managed Apache Maven 3.9.11 download/install), trust gating of build roots and inherited wrappers, separate Maven runtime and toolchain resolution (including version ranges/vendors), generated per-invocation launchers with preserved child-wrapper context and plain-directory cwd, managed backup recovery, the real `maven.nvim` console hook, and keymap preservation. Gradle integration verification covered Groovy Gradle 8.3 and Kotlin DSL Gradle 8.8 projects using cached Gradle distributions through `gradlew` wrapper scripts, shared JDK 17/21 selection (Gradle 8.3 running on JDK 17 while the server and global `JAVA_HOME` stayed on JDK 21), real `tasks --all` discovery, task execution and cancellation, task output viewing, guard trust revalidation, denied user-home init-script blocking (including separated `-D` spelling), denied composite-build descriptor symlink owners, enclosing settings-root validation for selectors/launch cwd (including unequal base/launch cwd guard checks), attached/separated `-D` and `--system-prop` user homes, trust-before-resolver/probe checks for denied discovery/cache/cancel/guard paths, concurrent module/reactor wrapper discovery and cancellation context, overlapping and same-generation dynamic discovery across JDK configuration changes, distinct per-request JDK options with post-trust coalescing, module/reactor wrapper mismatch guard and discovery, and real `overseer.nvim` configuration/keymap preservation. Status and conflict verification covered Gradle/Maven project status fields, wrapper/JDK/target resolution, incompatible-runtime errors, untrusted-project resolver/probe suppression, active-session versus next-launch server/Gradle runtime metadata (including live server-effective, error, and partial read-only snapshot states under revoked trust), panel subject preservation across panel refreshes, native-root overrides, initializing clients, project-scoped log selection for stopped/simultaneous projects with transitive nanosecond/PID/launch-sequence ordering across permutations, indexing/diagnostic counts, unstubbed two-project status log/reimport command-path targeting, log viewer/command behavior, JDT LS-style conflict warning deduplication across repeated setup and unrelated detaches with autocmd wiring, `conflict_warning = false`, and non-interference with the other Java server. Reload detection verification covered all reload markers (including nested wrapper/catalog and Maven config paths), custom marker overrides and config validation, active/stopped/pending/unowned project selection, native and nested active roots, reactor modules versus inactive independent nested Maven/Gradle builds, explicit native-root ownership, UI accept/decline/cancel prompts, in-flight prompt deduplication, stale prompt callbacks across setup changes, trust revocation while prompts are open and before automatic reloads (including secondary workspace folders), delayed prompts discarded after nested-client ownership changes, executing emitted headless `:NbReload` hints against both ancestor and native-root clients, headless notifications, `reload.prompt = false` auto reload, `FileChangedShellPost`, and teardown/setup integration; a real NetBeans 32.0.1 probe confirmed external `pom.xml` writes do not trigger automatic project reimport, and a real headless save verified prompt notification plus automatic reload restarting the client.

## Tests

Run the self-contained module checks with:

```sh
nvim --headless -u NONE --cmd 'set rtp^=.' -l tests/unit.lua
```

`tests/unit.lua` runs the focused suites in fresh Neovim processes with isolated
state, including `tests/native_config.lua`, `tests/installer.lua`,
`tests/jdk.lua`, `tests/activation.lua`, `tests/index.lua`, `tests/maven.lua`,
`tests/gradle.lua`, `tests/status.lua`, `tests/reload.lua`, `tests/dap.lua`,
`tests/run_panel.lua`, `tests/dap_stream.lua`, `tests/dap_app.lua`,
`tests/run_stop.lua`, `tests/run_ui.lua`, and `tests/rename_compat.lua` (runtime
paths, legacy settings migration, and dotted `:checkhealth netbeans-lsp.nvim`
discovery). It also checks the public fixtures under `tests/fixtures/` (see
`tests/fixtures/README.md` for Maven, Gradle, Lombok, archive, and JUnit
fixtures); always copy a fixture to a disposable directory before running an
import or build.

The run/debug suites cover bounded panel rendering/focus/minimize/restore/
external-close cleanup, live Maven/Gradle compile streaming and failure/signal
diagnostics, runtime-scope classpath arguments, application output/exception/
exit capture, copied nvim-dap configs and session close hooks, dual-build
direct Java launch/JDWP attach/stop/timeout cleanup, shared selected-run stop
for direct Java and ordinary `java+` DAP main launches (confirmed, failed,
unconfirmed, rejected/retried fallback, cleanup, and unrelated-session
isolation), `<F5>` trust/continue/breakpoint behavior, clickable
`[■ Stop]`/panel/Java `Shift+F5` mappings and cleanup, `:NbRunLog`, and scoped
stop commands.

To run the focused run/debug suites in isolated state (temporary `HOME`, XDG
directories, and `NVIM_LOG_FILE` outside the repository):

```sh
TMP="$(mktemp -d "${TMPDIR:-/tmp}/netbeans-lsp.nvim-tests.XXXXXX")"
mkdir -p "$TMP"/{home,config,data,state,cache}
for suite in run_panel dap_stream dap_app run_stop run_ui; do
  HOME="$TMP/home" \
  XDG_CONFIG_HOME="$TMP/config" XDG_DATA_HOME="$TMP/data" \
  XDG_STATE_HOME="$TMP/state" XDG_CACHE_HOME="$TMP/cache" \
  NVIM_LOG_FILE="$TMP/$suite.log" \
  nvim --headless -u NONE --cmd 'set rtp^=.' -l "tests/$suite.lua"
done
```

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

### Reproducible isolated PetClinic acceptance (no Docker)

This is a reproducible manual/F5 acceptance check for the dual-build path at the
Spring PetClinic commit that has both Maven and Gradle files. It needs network
access for the temporary clone and first Maven wrapper/dependency cache, and an
installed Neovim 0.12+, compatible JDK 21+, NetBeans 32.0.1 `nbcode`, and
`nvim-dap`. PetClinic's default profile uses embedded H2; do not run its
Testcontainers/Docker Compose tests or invoke Docker.

```sh
set -eu
ROOT="$(mktemp -d "${TMPDIR:-/tmp}/nb-petclinic.XXXXXX")"
mkdir -p "$ROOT"/{home,config/nvim,data,state,cache}
git clone https://github.com/spring-projects/spring-petclinic.git "$ROOT/petclinic"
git -C "$ROOT/petclinic" checkout 3be767b
cat > "$ROOT/config/nvim/init.lua" <<'LUA'
vim.opt.runtimepath:prepend("/path/to/netbeans-lsp.nvim")
vim.opt.runtimepath:prepend("/path/to/nvim-dap")
require("netbeans_lsp").setup({
  profile = "full",
  launcher = "/path/to/nbcode/bin/nbcode",
  jdk_home = "/path/to/jdk-21",
  -- maven_jdk = "/path/to/jdk-17", -- optional Maven/direct-launch runtime
  dap = { enabled = true, preset = true },
  wizard = false,
})
LUA
cd "$ROOT/petclinic"
SERVER_ADDRESS=127.0.0.1 SPRING_DOCKER_COMPOSE_ENABLED=false \
HOME="$ROOT/home" \
XDG_CONFIG_HOME="$ROOT/config" XDG_DATA_HOME="$ROOT/data" \
XDG_STATE_HOME="$ROOT/state" XDG_CACHE_HOME="$ROOT/cache" \
NVIM_LOG_FILE="$ROOT/nvim.log" \
nvim src/main/java/org/springframework/samples/petclinic/PetClinicApplication.java
```

In the Neovim session:

1. Run `:NbTrust` (or accept the trust prompt). Wait until the NetBeans client
   is ready (`:NbStatus` shows indexing complete).
2. Set a breakpoint with `<F9>` on the `SpringApplication.run(...)` line in
   `PetClinicApplication.main` (line 33 at `3be767b`), then press `<F5>`.
   Expect the 10-row bottom Run panel to open immediately with `compiling`
   status, Maven compile output streaming live (classpath resolution appears as
   a status phase; raw classpath command output is intentionally hidden, with
   failures reported in the panel), no Gradle `processAot`/`aotClasses` output,
   and debugger status `launching` → stopped at the breakpoint.
3. Press `<F5>` again to continue. Expect panel status `running` and
   application logs in the panel. In a separate terminal:
   `curl -fsS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/` must
   print `200` (if port 8080 is occupied, set `SERVER_PORT=8081` in the launch
   environment and curl that port).
4. With the panel focused, verify `[■ Stop]` is visible beside `[-]`/`[+]`
   and `[x]`, then test `m` (or click `[-]`) → one status row still showing
   `[■ Stop]`, `<Enter>`/click `[+]`/`:NbRunLog` → restored 10 rows, `q`/click
   `[x]` → hidden without stopping the app. `curl` must still return `200`
   while the panel is hidden. Run `:NbRunLog` again to see retained compile/app
   logs; it must reuse the same panel and run, not start another process. Run
   `:NbRunLog` twice to verify no duplicate panel/run.
5. Stop the app with `Shift+F5` from the Java source buffer (also try from the
   panel and with the panel minimized or hidden), by clicking `[■ Stop]` in the
   expanded or minimized winbar, or with the terminal fallback command
   `:NbRunStop` (or `:NbStop`; optional numeric run id stops that panel run).
   Expect panel status `terminated`, the Java process gone, and `curl` failing
   to connect. Stopping must preserve source focus, the panel's
   expanded/minimized/hidden state, and retained logs; if the panel was hidden,
   `:NbRunLog` must still show the logs. If the terminal intercepts `Shift+F5`
   or an existing user mapping occupies `<S-F5>`, use `:NbStop`/`:NbRunStop` or
   click `[■ Stop]`. Closing the panel itself must never stop the app.

Standard `java+` DAP acceptance check: on a single-build Maven/Gradle main
class (one without the dual Maven+Gradle markers), repeat with `:NbRun` or
`:NbDebug`. `Shift+F5`, `[■ Stop]`, and `:NbStop`/`:NbRunStop` should report
`Stop requested ... awaiting confirmation`, then confirm `terminated` with
`[application terminated]`; an adapter rejection/timeout or close without
confirmation should show `stop failed`/`stop unconfirmed` without claiming
termination and leave unrelated sessions untouched.

Error-path checks in the same disposable environment:

- **Trust gate:** with a fresh isolated data directory (or run `:NbUntrust`
  from the project root), press `<F5>` and reject the trust prompt (or run
  without a UI). Expect a `not trusted` notification, no Run panel/run, no
  Maven/Gradle wrapper execution, and no HTTP listener. `:NbTrust` then `<F5>`
  must open exactly one panel/run.
- **Compile failure:** in the disposable clone, append an invalid Java line:
  `printf '\nthis is not java\n' >> "$ROOT/petclinic/src/main/java/org/springframework/samples/petclinic/PetClinicApplication.java"`,
  then press `<F5>`. Expect streamed compile output, failure diagnostics/summary
  in the panel and status `compile failed`, and no debugger launch or HTTP
  server. Restore with `git -C "$ROOT/petclinic" checkout -- src/main/java/org/springframework/samples/petclinic/PetClinicApplication.java`
  and retry.
- **Hidden panel / stop scope:** close the panel while the app is running;
  panel output/exit must not reopen it. `:NbRunLog` restores retained logs.
  `Shift+F5` from Java source, `[■ Stop]`, and `:NbRunStop`/`:NbStop` stop only
  the selected netbeans-lsp.nvim main run (direct dual-build or ordinary `java+` main) and
  leave other runs and unrelated nvim-dap sessions untouched. Ordinary `java+`
  main stops confirm asynchronously or report `stop failed`/`stop unconfirmed`
  with an error diagnostic if the adapter rejects or times out or the session
  closes first; JUnit test/debug flows still use nvim-dap terminate/close.
- **Attach timeout:** if the debug adapter never completes a dual-build direct
  attach within 15 seconds, the panel reports `launch failed` with
  `timed out waiting for debug adapter to attach`, stops the owned Java process,
  and cleans up listeners. Fix/retry the session rather than leaving a suspended
  JVM behind.

### Known limits and unverified areas

- Platform verification is macOS ARM64; Linux is supported by the launcher and
  installer paths and has a GitHub Actions unit workflow, but hosted Linux
  verification is still pending on the release candidate, and Windows is not
  verified.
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
