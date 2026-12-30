# nb-lsp Cheat Sheet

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
vim.opt.runtimepath:prepend("/absolute/path/to/nb-lsp")
require("netbeans_lsp").setup({
  launcher = vim.fn.expand("~/.local/share/netbeans-lsp/extension/nbcode/bin/nbcode"),
  -- jdk_home = "/path/to/jdk-21",    -- server runtime JDK (21+)
  -- gradle_jdk = "/path/to/jdk-17",  -- Gradle runtime JDK (optional)
  -- maven_jdk = "/path/to/jdk-17",   -- Maven runtime JDK (optional)
})
```

**LazyVim** (`lua/plugins/netbeans.lua`, disable LazyVim's Java extra first)

```lua
return dofile(vim.fn.expand("~/path/to/nb-lsp/lazyvim.lua"))({
  profile = "full", -- or "core"
})
```

**Minimal lazy.nvim spec**

```lua
return {
  dir = "/absolute/path/to/nb-lsp",
  name = "netbeans-lsp.nvim",
  lazy = false,
  main = "netbeans_lsp",
  opts = { profile = "full" },
}
```

No manual NetBeans download needed: `setup()` finds `launcher`, `NETBEANS_LSP`,
or `nbcode` on `PATH`, and otherwise downloads the pinned NetBeans bundle, a
server JDK 21+, and (full profile) managed Apache Maven into
`stdpath("data")/nb-lsp/`. Set `auto_install = false` to disable downloads.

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
| `:checkhealth nb-lsp` | Show launcher, NetBeans version, JDK, Gradle runtime, logs, cache state |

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
`stdpath("data")/nb-lsp/trust.json` outside the repository. Headless sessions
never auto-trust, so use `:NbTrust` there.

### Run / debug / test (requires `nvim-dap` + `dap` feature; full profile default)

| Command | What it does |
|---|---|
| `:NbRun [MainClass] [args...]` | Incremental compile, resolve classpath, run main class (no debug) |
| `:NbDebug [MainClass] [args...]` | Compile and launch main class under the debugger |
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

## 3. Default keymaps (registered by nb-lsp)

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

nb-lsp uses the NetBeans bundle's embedded `java+` debug adapter (same process
as the language server, socket transport). Select **Preset debug shortcuts** in `:NbSetup` or set
`dap = { enabled = true, preset = true }`. Existing mappings are preserved and
conflicts are reported. The preset applies in normal mode in Java buffers.

| Key | Action |
|---|---|
| `F5` | Launch `:NbDebug` or continue an active session |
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
   start (indexing complete; check `:NbStatus`).
2. Set breakpoints with `dap.toggle_breakpoint` (e.g. `<F9>`).
3. Run `:NbDebug` (or `:NbDebug com.example.App`) — compiles incrementally,
   resolves the Maven/Gradle classpath, and launches under the adapter.
4. Use your `nvim-dap` step/continue/repl mappings. Debugging a JUnit test with
   `:NbDebugTest` spawns the JUnit Console Launcher suspended on JDWP and
   attaches the NetBeans adapter.
5. Quick run without debugger: `:NbRun` (or `:NbRun com.example.App args`).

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

---

## 5. Standard Java LSP features (native Neovim)

nb-lsp attaches NetBeans as a normal Neovim LSP client named `netbeans`, so
completion, hover, diagnostics, workspace symbols, code actions, rename, etc.
use Neovim's built-in LSP behavior. The plugin does **not** claim these
mappings; add them in `LspAttach` (LazyVim already provides equivalents):

```lua
vim.api.nvim_create_autocmd("LspAttach", {
  group = vim.api.nvim_create_augroup("nb-lsp-user-keys", { clear = true }),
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

Inspect resolved values with `:NbStatus` or `:checkhealth nb-lsp`.

---

## 8. Logs, caches, and files on disk

- Session logs: `stdpath("cache")/nb-lsp/sessions/<project>-<hash>-<pid>-<n>/`
  - `userdir/var/log/messages.log` — NetBeans server log
  - `logs/server-stderr.log` — launcher/JVM stderr
  - `logs/server-output.log` — Maven/import console output
- Persistent index caches:
  `stdpath("cache")/nb-lsp/projects/<project>-<hash>/` (per-project lock,
  metadata, `cache-<generation>/`). Reused on sequential launches; a concurrent
  second session gets an isolated per-session cache.
- Managed installs: `stdpath("data")/nb-lsp/` (`netbeans/`, `jdks/`,
  `maven/`, `downloads/`, `locks/`, `manifest.json`, `trust.json`).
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
| Server/import errors | `:NbLogs messages`, `:NbLogs stderr`, `:NbLogs output` |
| Stale classes/symbols after build-file change | Save build file → accept reload prompt, or `:NbReload` |
| Index looks corrupt/stuck | `:NbReload` (rebuild) or `:NbClearCache [all]` |
| Duplicate diagnostics/completions | Another Java LS (JDT LS) attached; disable LazyVim Java extra |
| Download stuck | `:NbCancel` (resumes later), retry `:NbInstall` |
| Broken managed install | `:NbRepair`, or `:NbRollback` |
| `:NbRun`/`:NbDebug` says no debug session | Wait for client startup; ensure `nvim-dap` is installed and `dap` feature enabled |
| `:NbDebugTest` complains about Console Launcher | Add `org.junit.platform:junit-platform-console` test dependency |
| Go-to-definition into library does nothing | Install `unzip`; ensure source jar/`src.zip` exists (no decompiler) |
| Wrong JDK for Gradle/Maven | Set `gradle_jdk`/`maven_jdk`; verify with `:checkhealth nb-lsp` |

Programmatic/status helpers:
`require("netbeans_lsp.status").collect()` / `.render()`,
`require("netbeans_lsp.conflicts").conflict_names(bufnr)`,
`require("netbeans_lsp.integrations.maven").discover_projects(dir)`,
`require("netbeans_lsp.integrations.gradle").cancel_task(task)` /
`.open_output(task, direction)`.
