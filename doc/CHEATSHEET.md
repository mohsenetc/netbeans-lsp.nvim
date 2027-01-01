# netbeans-lsp.nvim Cheat Sheet

Quick reference for using NetBeans Java LSP in Neovim/LazyVim: commands, default
keymaps, running/debugging Java, tests, refactoring, caches, and troubleshooting.

> `<leader>` below is whatever your Neovim `mapleader` is (often `\` or space).
> Maven/Gradle shortcuts are registered only when the matching integration and
> `shortcuts` feature are enabled (both are on in the default `full` profile),
> and existing user mappings are never overwritten.

---

## 1. Setup (one-time)

Run **`:NbSetup`** to edit the checklist. Use **j/k** or arrows to move, **Space** to toggle, **Enter** to apply and **q** to cancel. Restart after changing plugin dependencies. With empty `setup()` the checklist opens on first interactive use. Add `wizard = true` for the same behavior with custom options.

**Plain Neovim**

```lua
vim.opt.runtimepath:prepend("/absolute/path/to/netbeans-lsp.nvim")
require("netbeans_lsp").setup({
  launcher = vim.fn.expand("~/.local/share/netbeans-lsp/extension/nbcode/bin/nbcode"),
  -- jdk_home = "/path/to/jdk-21",    -- server runtime JDK (21+)
  -- gradle_jdk = "/path/to/jdk-17",  -- Gradle runtime JDK (optional)
  -- maven_jdk = "/path/to/jdk-17",   -- Maven runtime JDK (optional)
})
```

**LazyVim** (`lua/plugins/netbeans.lua`, disable LazyVim's Java extra first)

```lua
return dofile(vim.fn.expand("~/path/to/netbeans-lsp.nvim/lazyvim.lua"))({
  profile = "full", -- or "core"
})
```

**Minimal lazy.nvim spec**

```lua
return {
  dir = "/absolute/path/to/netbeans-lsp.nvim",
  name = "netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = { profile = "full" },
}
```

No manual NetBeans download needed: `setup()` finds `launcher`, `NETBEANS_LSP`,
or `nbcode` on `PATH`, and otherwise downloads the pinned NetBeans bundle, a
server JDK 21+, and (full profile) managed Apache Maven into
`stdpath("data")/netbeans-lsp.nvim/`. Set `auto_install = false` to disable downloads.

**Upgrading from earlier releases:** saved preferences (`setup-<profile>.json`), trust
(`trust.json`), and `manifest.json` under `stdpath("data")/nb-lsp` are migrated
once, file by file, into `stdpath("data")/netbeans-lsp.nvim` without
overwriting newer files or deleting legacy files; completed/pre-existing files
are not re-imported after deletion/reset, and failed files retry later. Trust
migration fails closed: an unreadable legacy trust file or failed trust
destination publication leaves trust unset and prompts for a fresh decision
rather than re-importing old trust. Session logs and index caches under
`stdpath("cache")/nb-lsp` are not migrated; the new cache path starts fresh and
indexes rebuild. Keep the legacy data directory while managed components
remain referenced by the migrated manifest; `:NbInstall` reuses valid
recorded installations and does not relocate them. `require("netbeans_lsp").setup(opts)`,
`NETBEANS_LSP`, and `NB_LSP_*` environment names are unchanged.

---

## 2. Commands

### Install / update / repair

| Command | What it does |
|---|---|
| `:NbInstall` | Install missing managed components (NetBeans, server JDK, Maven) synchronously |
| `:NbUpdate [version]` | Install/update to the pinned or requested NetBeans version |
| `:NbUpdate rollback` / `:NbRollback` | Switch back to the previous NetBeans version |
| `:NbRepair[!]` | Verify/repair the managed installation using backups or cached archive |
| `:NbCancel` | Cancel a background installation/download (keeps `.part` for resume) |
| `:checkhealth netbeans-lsp.nvim` | Show launcher, NetBeans version, JDK, Gradle runtime, logs, cache state |

### Server lifecycle / caches

| Command | What it does |
|---|---|
| `:NbRestart` | Restart active NetBeans clients (keeps warm index cache) |
| `:NbReload [path\|all]` | Clear project index cache and restart client(s), reimporting |
| `:NbClearCache [path\|all]` | Delete persistent index cache (stops client if it holds it) |
| `:NbStatus` | Interactive status window (restart/logs/reimport) |
| `:NbLogs [messages\|output\|stderr]` | Open last 2000 lines of the session log in a scratch split |

### Trust

| Command | What it does |
|---|---|
| `:NbTrust [path]` | Trust a Java project for auto-import and build execution |
| `:NbUntrust [path]` | Mark a project as untrusted |

Trust is prompted once per unfamiliar project; decisions are stored in
`stdpath("data")/netbeans-lsp.nvim/trust.json` outside the repository. Headless sessions
never auto-trust, so use `:NbTrust` there.

### Run / debug / test (requires `nvim-dap` + `dap` feature; full profile default)

| Command | What it does |
|---|---|
| `:NbRun [MainClass] [args...]` | Incremental compile, resolve runtime classpath, stream into Run panel, run main class (no debug; direct Java on dual Maven+Gradle roots) |
| `:NbDebug [MainClass] [args...]` | Compile and launch main class under the debugger with live Run panel output |
| `:NbRunLog` | Reopen hidden Run panel or restore it from the one-line minimized state (reuses window/run, keeps focus) |
| `:NbRunStop [run id]` / `:NbStop [run id]` | Stop the selected netbeans-lsp.nvim main launch (direct Java or ordinary `java+` DAP main), or that explicit numeric panel run id; same scoped action as `[■ Stop]` and `Shift+F5`; unrelated sessions untouched |
| `:NbTest [Class[#method]]` | Run one JUnit test class/method via Maven Surefire / Gradle Test |
| `:NbDebugTest [Class[#method]]` | Debug one JUnit test (needs `junit-platform-console` on test classpath) |

- Without `MainClass` / test target, the plugin infers it from the current
  buffer (top-level class with `main(...)`, or the JUnit class / `@Test` method
  at the cursor).
- Examples:

```vim
:NbRun                                   " infer main class from current buffer
:NbRun com.example.App --port 8080
:NbDebug com.example.App arg1 arg2
:NbTest                                  " infer class + method at cursor
:NbTest com.example.AppTest
:NbTest com.example.AppTest#greets
:NbDebugTest com.example.AppTest#greets
```

Main-class run/debug/Test-debug require a live server session with the debug
adapter: open a Java file in the project first (dap enabled). Plain `:NbTest`
does not need a DAP session. Build execution is trust-gated and uses the same
per-invocation Maven/Gradle launcher and JDK resolution as the integrations.

### Refactoring

| Command | What it does |
|---|---|
| `:NbExtractSuperclass` | Interactive Extract Superclass at the class under the cursor |
| `:NbExtractInterface` | Interactive Extract Interface at the class under the cursor |

The flow prompts with NetBeans quick-pick (pick members, then enter the new
type name) and applies the result as LSP workspace edits. HTML-page
refactorings (Move, Change Method Parameters) are not supported yet.

---

## 3. Default keymaps (registered by netbeans-lsp.nvim)

### Maven (`full` profile, needs `maven.nvim` + `nui.nvim`)

| Keys | Action |
|---|---|
| `<leader>mm` | Maven projects and goals (`:Maven`) |
| `<leader>me` | Execute Maven command (`:MavenExec`) |
| `<leader>mc` | Maven clean |
| `<leader>mt` | Maven test |
| `<leader>mp` | Maven package |
| `<leader>mi` | Maven install |
| `<leader>mv` | Maven verify |

Goal shortcuts run at the effective project root (outermost aggregator for
multi-module builds), so they recurse across modules.

### Gradle (`full` profile, needs `overseer.nvim`)

| Keys | Action |
|---|---|
| `<leader>Gg` | Gradle task picker (runs on-demand `tasks --all` discovery) |
| `<leader>Ge` | Execute Gradle command |
| `<leader>Gb` | Gradle build |
| `<leader>Gt` | Gradle test |
| `<leader>Gr` | Gradle run |
| `<leader>Gc` | Gradle clean |
| `<leader>Gw` | View running Gradle tasks (Overseer task list) |

Tasks run as Overseer tasks: stop/cancel and output viewing use your Overseer
keymaps in the task list.

### Status window & log viewer (buffer-local)

| Window | Key | Action |
|---|---|---|
| `:NbStatus` | `r` | Restart active NetBeans clients |
| | `l` | Open session log viewer |
| | `i` | Reimport project (`:NbReload`) |
| | `q` / `<Esc>` | Close |
| `:NbLogs` viewer | `q` | Close log split |

### Customizing/removing build shortcuts

```lua
require("netbeans_lsp").setup({
  maven = {
    keymaps = {
      projects = "<leader>jm",
      execute = "<leader>je",
      package = false, -- omit a shortcut
      -- clean/test/install/verify also configurable
    },
  },
  gradle = {
    keymaps = {
      picker = "<leader>gg",
      build = false,
      -- execute/test/run/clean/tasks also configurable
    },
  },
})
```

Or disable all default build shortcuts with `shortcuts = false` (or
`{ enabled = false }`).

---

## 4. Debugging Java (nvim-dap)

netbeans-lsp.nvim uses the NetBeans bundle's embedded `java+` debug adapter (same process
as the language server, socket transport). Select **Preset debug shortcuts** in `:NbSetup` or set
`dap = { enabled = true, preset = true }`. Existing mappings are preserved and
conflicts are reported. The preset applies in normal mode in Java buffers and
includes `Shift+F5` for stopping the selected main run.

| Key | Action |
|---|---|
| `F5` | Launch `:NbDebug` or continue an active session |
| `Shift+F5` | Stop the selected main launch (same as panel `[■ Stop]` and `:NbStop`/`:NbRunStop`) |
| `F1` / `F2` / `F3` | Step into / over / out |
| `F9` | Toggle breakpoint |
| `<leader>db` | Set a conditional breakpoint |
| `<leader>dr` | Open the debug REPL |
| `<leader>dl` | Run the last debug configuration |
| `<leader>dj` | Debug the current main class |
| `<leader>dt` | Debug the current test class |
| `<leader>du` | Toggle nvim-dap-ui when Debug UI (`dap.ui`) is enabled |

Workflow:

1. Open a Java file in a trusted project and wait for the NetBeans client to
   start (indexing complete; check `:NbStatus`). Trust is still required before
   `<F5>`/`:NbDebug`/`:NbRun` opens the panel or executes a build.
2. Set breakpoints with `dap.toggle_breakpoint` (e.g. `<F9>`).
3. Press `<F5>` (or run `:NbDebug`) — the single bottom Run panel opens
   immediately once trusted, streams Maven/Gradle compile output, shows
   classpath resolution as a status phase with failure details (raw classpath
   command output is intentionally hidden), and launches under the adapter.
4. Use your `nvim-dap` step/continue/repl mappings (`<F5>` continues an active
   session). Debugging a JUnit test with `:NbDebugTest` spawns the JUnit
   Console Launcher suspended on JDWP and attaches the NetBeans adapter.
5. Quick run without debugger: `:NbRun` (or `:NbRun com.example.App args`).
6. Stop the selected main launch with `Shift+F5` (panel or Java buffer),
   `[■ Stop]`, or `:NbStop`/`:NbRunStop`; see Stop action below. Hidden or
   minimized panel state, source focus, and retained logs are preserved.

Useful options:

```lua
require("netbeans_lsp").setup({
  dap = {
    enabled = true,           -- default in full profile; needs nvim-dap installed
    stop_on_entry = true,     -- break at main() instead of running to first breakpoint
    java_path = "/path/to/jdk/bin/java", -- JVM used for the JUnit debuggee (default: server JDK)
  },
})
```

Notes:
- DAP mode switches the server to socket transport and always uses an
  isolated (non-persistent) index cache for the session.
- `:NbDebugTest` requires `org.junit.platform:junit-platform-console` on the
  test classpath (Gradle debug classpath resolution is unit-tested, not
  live-verified yet).
- Disable with `dap = { enabled = false }` (server stays on stdio transport).

### Run panel controls, focus, and retention

| Surface | Control |
|---|---|
| Bottom split, 10 rows expanded | Pinned clickable winbar + 9 log rows; focus is preserved on open/status updates/stop/restore/close |
| Winbar controls | Click `[■ Stop]` stop selected main run; click `[-]`/`[+]` minimize/restore; click `[x]` close (does not stop app/build) |
| Panel normal keys | `Shift+F5` stop selected main run; `m` minimize/restore; `Enter` restore when minimized; `q` close; `G` follow tail; `gg` top |
| Scrolling | `j`/`k`, arrows, `Ctrl-E`/`Ctrl-Y`, `Ctrl-D`/`Ctrl-U`, mouse wheel; reaching tail resumes follow |
| Minimized | One clickable status row only (winbar) with `[■ Stop]`, `[+]`, `[x]`; `:NbRunLog` or `Enter`/click `[+]` restores; stopping keeps it minimized |
| Hidden panel | `q`/`[x]` hides without stopping; output/status/exit are still captured and never auto-reopen the panel; Java `Shift+F5` or `:NbStop`/`:NbRunStop` can stop the selected run without reopening; `:NbRunLog` opens it with retained logs |
| Reopen | `:NbRunLog` reuses the same panel/run (no duplicate window or run) and restores retained compile/app output and status |
| Log bounds | 2,000 lines per run, 8 retained runs, bounded diagnostic tails; partial lines/CRLF handled |
| External close | Window/buffer wipe cleans owned state without leaking global options |

Status reports the Java process exit code/signal, not application readiness.
A real invalid `--server.port=INVALID` run printed `APPLICATION FAILED` in the
panel even though Spring's JVM returned exit code 0, so status reported
`exit 0`; read the panel output for application-level startup failures.

`<F5>` / `Shift+F5` rules: preset mappings in Java buffers (including
`<S-F5>` stop) are registered only when `dap.enabled` and `dap.preset = true`;
existing user mappings win, including an existing `<S-F5>`. The panel buffer
also has its own local `<S-F5>` stop mapping while the panel exists. No active
session → `<F5>` runs `:NbDebug`; panel opens synchronously once trust is
recorded/accepted. Any active session (including an unrelated project) →
`<F5>` calls `dap.continue()` only, with no new panel/run. With
`preset = false`, preset keys are removed while `:NbRun`/`:NbDebug` still work
if `dap.enabled` is true; with `dap.enabled = false`, preset keys are removed
and `:NbRun`/`:NbDebug` refuse without opening a panel. Breakpoints (`<F9>`
etc.) stay mapped and work for normal NetBeans DAP launches and dual-build
direct-debug attaches. `Shift+F5` works with the panel expanded, minimized, or
hidden without stealing source focus or changing panel visibility; when the
terminal intercepts it or a user mapping owns `<S-F5>`, use `:NbStop` /
`:NbRunStop` or click `[■ Stop]` as the terminal fallback command.

### Stop action, scope, and failure semantics

- All stop controls use the same scoped selected-run stop action: click
  `[■ Stop]` (expanded or minimized winbar), press `Shift+F5` in the panel or a
  Java preset buffer (including with a hidden/minimized panel), or run
  `:NbRunStop [run id]` / `:NbStop [run id]` (terminal fallback command; the
  optional numeric run id stops that panel run). The action does not reopen or
  restore the panel, steal source focus, or clear retained logs.
- Scope is the selected netbeans-lsp.nvim main launch only: direct Java from dual
  Maven+Gradle roots and ordinary `java+` DAP main launches on single-build
  Maven/Gradle roots. Other panel runs, other direct launches, and unrelated
  nvim-dap sessions are untouched; selection never defaults through global
  `dap.session()`. Direct `:NbRun` has no nvim-dap session or breakpoints;
  direct `:NbDebug` attaches for breakpoints/continue/step and cleans its
  process when the session terminates or closes; `VimLeavePre` stops active
  direct processes. Closing/minimizing/hiding the panel never stops either
  kind.
- Direct launch stops mark `terminated`, clean process/listeners/timers, and
  retain logs. Ordinary `java+` DAP main stops are asynchronous
  (`disconnect { terminateDebuggee = true }`): dispatch reports `Stop
  requested ... awaiting confirmation`, and only the confirmed callback marks
  `terminated` with `[application terminated]`. Adapter rejection/timeout or a
  session close before confirmation reports `stop failed` / `stop unconfirmed`
  with `[stop failed: ...]` / `[stop unconfirmed: ...]` log diagnostics and an
  error notification that the application may still be running—never a false
  termination claim. If a fallback request fails while the session remains
  alive, the run stays active and can be retried; repeated stops while pending
  or after exit are no-ops. JUnit test/debug flows are outside selected
  main-run stop and still use nvim-dap terminate/close.
- Programmatic: `require("netbeans_lsp.integrations.dap").stop_selected()` or
  `stop({ run_id = ..., launch_id = ..., root = ... })` (selector required;
  returns stopped and direct-launch counts).

### Dual-build Maven+Gradle runtime (e.g. Spring PetClinic `3be767b`)

When the resolved build root has both `pom.xml` and Gradle markers
(`build.gradle[.kts]`/`settings.gradle[.kts]`), main `:NbRun`/`:NbDebug`
compile with Maven and run Java directly instead of asking the NetBeans
debug adapter to launch (which could pick Gradle and fail in `processAot`/
`aotClasses`):

- Main classpath command includes `-DincludeScope=runtime`, so test-only
  dependencies (Spring Boot test Docker Compose/Testcontainers starters) are
  excluded from the launched app. Test workflows still use
  `-DincludeScope=test`.
- Java executable: `dap.java_path` if set, otherwise the resolved Maven
  runtime JDK (`maven_jdk`/`maven.jdk_home`/project target/fallback) with
  child-scoped `JAVA_HOME`/`PATH`; main class, `-cp`, and quoted program args
  are preserved.
- `:NbRun` adds no JDWP agent and does not suspend. `:NbDebug` spawns with
  `-agentlib:jdwp=transport=dt_socket,server=y,suspend=y,address=127.0.0.1:<port>`
  and attaches the existing NetBeans `java+` adapter over loopback
  (`hostName`/`port`), preserving breakpoints, continue, exception stops, and
  cleanup. A 15s bounded attach startup timeout canceled on successful
  attach/configurationDone/initialized cleans the process/listeners on failure.
- Stdout/stderr, exceptions, exit codes/signals, and termination are captured
  live in the panel run; configurations match across nvim-dap copies by unique
  per-launch name (standard) or port/host/root (attach) with session close
  hooks.
- Limitations: only main run/debug on dual Maven+Gradle roots (tests and
  single-build projects keep existing paths); no Maven `spring-boot:run`/AOT/
  package goals or build-plugin JVM args; only selected Java executable/JDK,
  classpath, main class, and args apply; direct `:NbRun` has no debugger
  session; shared stop controls target selected main launches for both direct
  dual-build and ordinary `java+` main runs (JUnit test sessions remain under
  nvim-dap controls); the dual path is Maven compile/runtime classpath + direct
  Java/JDWP attach (not a Gradle attach). Live-verified on macOS Neovim
  0.13/NetBeans 32.0.1/PetClinic `3be767b`.

---

## 5. Standard Java LSP features (native Neovim)

netbeans-lsp.nvim attaches NetBeans as a normal Neovim LSP client named `netbeans`, so
completion, hover, diagnostics, workspace symbols, code actions, rename, etc.
use Neovim's built-in LSP behavior. The plugin does **not** claim these
mappings; add them in `LspAttach` (LazyVim already provides equivalents):

```lua
vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("netbeans-lsp.nvim-user-keys", { clear = true }),
  callback = function(event)
    local map = function(mode, lhs, rhs, desc)
      vim.keymap.set(mode, lhs, rhs, { buffer = event.buf, desc = desc })
    end
    map("n", "gd", vim.lsp.buf.definition, "Go to definition")
    map("n", "gD", vim.lsp.buf.declaration, "Go to declaration")
    map("n", "gr", vim.lsp.buf.references, "References")
    map("n", "gi", vim.lsp.buf.implementation, "Implementation")
    map("n", "K", vim.lsp.buf.hover, "Hover docs")
    map("n", "<leader>rn", vim.lsp.buf.rename, "Rename symbol")
    map("n", "<leader>ca", vim.lsp.buf.code_action, "Code action")
    map("n", "<leader>f", function() vim.lsp.buf.format({ async = true }) end, "Format")
    map("n", "[d", vim.diagnostic.goto_prev, "Previous diagnostic")
    map("n", "]d", vim.diagnostic.goto_next, "Next diagnostic")
    map("n", "<leader>ds", vim.diagnostic.open_float, "Line diagnostics")
    map("n", "<leader>os", vim.lsp.buf.workspace_symbol, "Workspace symbols")
    map("n", "gR", vim.lsp.buf.type_definition, "Type definition")
  end,
})
```

### Archive source navigation (`gd` into dependencies/JDK)

- Go-to-definition on library/JDK symbols opens `jar:` / `nbjrt:` locations
  from dependency source JARs, sibling `-sources.jar` files, and JDK
  `lib/src.zip` in read-only buffers at the requested line/column.
- Works through both the plugin's definition handler and native
  `vim.lsp.buf.definition()`.
- Requires `unzip` on `PATH`. Class-only entries without sources show a
  warning (no decompilation). Add extra JDKs with `archive.jdk_homes = { ... }`.

### Lombok / generated members

- Configure Lombok as an annotation processor (Maven `annotationProcessorPaths`
  or Gradle annotation processor configuration).
- Keep Lombok recent/compatible with the NetBeans bundle's `nb-javac`
  (tested: NetBeans 32.0.1 + Lombok 1.18.48).

---

## 6. Project activation, trust, and reload detection

- **Auto-start**: opening a project directory or Java file discovers
  `pom.xml`, `build.gradle(.kts)`, `settings.gradle(.kts)` (including one
  nested level), resolves the outer Maven/Gradle build root, and starts the
  server in the background once trusted. Multiple independent builds show a
  picker.
- **Trust prompt**: first open of an unfamiliar project asks once; choose trust
  to import/run wrappers. `:NbTrust [path]` / `:NbUntrust [path]` manage it.
  Set `activation.trust = false` to disable gating (not recommended).
- **Build-file reload detection**: saving/writing `pom.xml`,
  `build.gradle(.kts)`, `settings.gradle(.kts)`, `gradle.properties`,
  `gradle-wrapper.properties`, `libs.versions.toml`, `.mvn/maven.config`, or
  `.mvn/jvm.config` prompts to reload the owning project with a fresh index.
  - `reload = { prompt = false }` reloads automatically.
  - `reload = { enabled = false }` disables detection.
  - `reload = { markers = { ... } }` replaces the watched marker list.

---

## 7. JDK and build-tool resolution at a glance

Independent settings (never changes global `JAVA_HOME` or project files):

| Setting | Option | Notes |
|---|---|---|
| Server runtime | `jdk_home`, `jdk.server_major` | NetBeans 32.0.1 needs Java 21+; auto-installs Temurin if missing |
| Gradle daemon runtime | `gradle_jdk` (string or `function(root)`) | Picks JDK compatible with Gradle wrapper version and project Java target |
| Maven runtime | `maven_jdk` / `maven.jdk_home` | Toolchain requirements resolved separately |
| Maven executable | `maven.executable` | Precedence: explicit → `mvnw` → `MAVEN_HOME`/`M2_HOME` → `mvn` on PATH → managed Maven 3.9.11 |
| Gradle executable | (automatic) | Precedence: project `gradlew` → `GRADLE_HOME` → `gradle` on PATH |

Inspect resolved values with `:NbStatus` or `:checkhealth netbeans-lsp.nvim`.

---

## 8. Logs, caches, and files on disk

- Session logs: `stdpath("cache")/netbeans-lsp.nvim/sessions/<project>-<hash>-<pid>-<n>/`
  - `userdir/var/log/messages.log` — NetBeans server log
  - `logs/server-stderr.log` — launcher/JVM stderr
  - `logs/server-output.log` — Maven/import console output
- Persistent index caches:
  `stdpath("cache")/netbeans-lsp.nvim/projects/<project>-<hash>/` (per-project lock,
  metadata, `cache-<generation>/`). Reused on sequential launches; a concurrent
  second session gets an isolated per-session cache.
- Managed installs: `stdpath("data")/netbeans-lsp.nvim/` (`netbeans/`, `jdks/`,
  `maven/`, `downloads/`, `locks/`, `manifest.json`, `setup-<profile>.json`,
  `trust.json`). Legacy `stdpath("data")/nb-lsp` files stay untouched after
  one-time migration; legacy `stdpath("cache")/nb-lsp` sessions/caches are not
  migrated and the new cache starts fresh.
- Cache auto-invalidates when build/dependency files or NetBeans version change,
  or after unclean exits; use `:NbReload` to force a rebuild.

---

## 9. Configuration quick reference

```lua
require("netbeans_lsp").setup({
  profile = "full",              -- "full" (Maven+Gradle+DAP+shortcuts) or "core"
  launcher = "...",              -- explicit nbcode path
  jdk_home = "/path/jdk-21",     -- server JDK
  gradle_jdk = "/path/jdk-17",   -- or function(root) return path end
  maven_jdk = "/path/jdk-17",
  progress = true,               -- import/index/download progress line
  auto_install = true,           -- download missing NetBeans/JDK/Maven
  conflict_warning = true,       -- warn if JDT LS etc. also attaches
  shortcuts = true,              -- default Maven/Gradle keymaps
  which_key = true,              -- which-key groups when available
  activation = {
    enabled = true,
    nested = true,
    nested_depth = 1,
    trust = true,
    -- markers = { "pom.xml", "build.gradle" },
  },
  index = { enabled = true },
  reload = { enabled = true, prompt = true },
  archive = { enabled = true, jdk_homes = nil },
  dap = { enabled = true, stop_on_entry = false, java_path = nil },
  lsp = {
    -- native Neovim LSP overrides: root_dir, root_markers,
    -- workspace_folders, settings, handlers, on_attach
  },
})
```

Other options: `netbeans = { version, url, sha512 }`,
`jdk = { server_major, auto_install, vendor, image_type, scan_system, toolchains }`,
`maven = { enabled, executable, jdk_home, auto_install, keymaps }`,
`gradle = { enabled, keymaps }`.

---

## 10. Troubleshooting

| Symptom | Fix |
|---|---|
| Nothing starts / "not trusted" | `:NbTrust`, or pick trust in the prompt; check `:NbStatus` |
| Trust prompt returns after upgrade | Expected fail-closed migration if legacy trust was unreadable or its destination could not be published; review the project and make a fresh `:NbTrust` decision |
| Server/import errors | `:NbLogs messages`, `:NbLogs stderr`, `:NbLogs output` |
| Stale classes/symbols after build-file change | Save build file → accept reload prompt, or `:NbReload` |
| Index looks corrupt/stuck | `:NbReload` (rebuild) or `:NbClearCache [all]` |
| Duplicate diagnostics/completions | Another Java LS (JDT LS) attached; disable LazyVim Java extra |
| Download stuck | `:NbCancel` (resumes later), retry `:NbInstall` |
| Broken managed install | `:NbRepair`, or `:NbRollback` |
| `:NbRun`/`:NbDebug` says no debug session | Wait for client startup; ensure `nvim-dap` is installed and `dap` feature enabled |
| F5/Shift+F5 does nothing / panel never appears | Trust the project (`:NbTrust`); ensure `dap.enabled` and `dap.preset = true`; existing mappings are preserved (see `:map <F5>` / `:map <S-F5>`) |
| Shift+F5 not delivered / mapping conflict | Use the terminal fallback `:NbRunStop` / `:NbStop` or click `[■ Stop]`; existing `<S-F5>` mappings are preserved and reported as skipped |
| Closed Run panel is not visible after logs/exit | Expected; panels stay hidden until a new launch or `:NbRunLog` |
| Need to stop a running app | Click `[■ Stop]` (expanded/minimized panel), press `Shift+F5` in the panel or Java preset buffer (works with hidden/minimized panel, keeps focus/logs/state), or run `:NbRunStop [run id]` / `:NbStop [run id]`. Scoped to the selected netbeans-lsp.nvim main run (direct dual-build or ordinary `java+` main); other runs/unrelated sessions untouched; closing/minimizing never stops the app |
| Stop reports `stop failed` / `stop unconfirmed` | Adapter rejected/timed out the disconnect or the session closed before confirmation; the app may still be running and no termination is claimed. If the run remains active after a fallback failure, retry; otherwise inspect the panel log/error notification |
| Dual-build project picks Gradle/`processAot` fails | Main F5/NbRun/NbDebug on a root with `pom.xml` + Gradle markers uses Maven compile/runtime classpath + direct Java/JDWP; tests/single-build projects stay on standard paths |
| `:NbDebugTest` complains about Console Launcher | Add `org.junit.platform:junit-platform-console` test dependency |
| Go-to-definition into library does nothing | Install `unzip`; ensure source jar/`src.zip` exists (no decompiler) |
| Wrong JDK for Gradle/Maven | Set `gradle_jdk`/`maven_jdk`; verify with `:checkhealth netbeans-lsp.nvim` |

Programmatic/status helpers:
`require("netbeans_lsp.status").collect()` / `.render()`,
`require("netbeans_lsp.conflicts").conflict_names(bufnr)`,
`require("netbeans_lsp.integrations.maven").discover_projects(dir)`,
`require("netbeans_lsp.integrations.gradle").cancel_task(task)` /
`.open_output(task, direction)`.
