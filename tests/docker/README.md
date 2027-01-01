# Manual Docker test: fresh LazyVim user installing netbeans-lsp.nvim

This environment reproduces a brand-new LazyVim user's first Java setup,
interactively, in a disposable container:

- **In the image:** Neovim (current stable) and a fully synced
  [LazyVim starter](https://github.com/LazyVim/starter) — nothing Java.
  No JDK, no NetBeans bundle, no Maven/Gradle, no netbeans-lsp.nvim, and the LazyVim
  `lang.java` extra is **not** enabled.
- **Bind-mounted at run time:** this repository at `/workspace/netbeans-lsp.nvim`
  (read-only — netbeans-lsp.nvim keeps all state under `stdpath`, so it never needs
  to write there), and your Java project at `/workspace/project`.
- **Discarded on exit (`--rm`):** everything netbeans-lsp.nvim downloads and indexes
  (managed NetBeans/JDK/Maven, caches, trust decisions). The next run is
  a genuinely fresh first install again. Only the mounted project
  persists, including build outputs (`target/`, `.gradle/`, …).

## Run it

Prerequisites: Docker with a running daemon, network access for the
first build/install, and a real terminal (interactive Neovim needs a TTY;
run it from Terminal/iTerm, not a headless shell).

The daemon must also be able to **see** the bind-mounted paths. With
Colima on macOS, directories outside `$HOME` are invisible to the daemon
(mounts silently appear as empty root-owned directories), and a virtiofs
mount needs the explicit host:vm:writable form. From the repository root:

```sh
colima start --mount "$PWD:$PWD:w"
```

On Docker Desktop this is not needed. If `/workspace/netbeans-lsp.nvim/lazyvim.lua`
is missing inside the container, this is almost certainly why.

```sh
# Optional but recommended: use a throwaway copy of the bundled fixture,
# because the default mount is read-write and builds write target/ on the host.
cp -R tests/fixtures/maven-app /tmp/netbeans-lsp.nvim-demo

docker compose -f tests/docker/compose.yaml build
JAVA_PROJECT=/tmp/netbeans-lsp.nvim-demo docker compose -f tests/docker/compose.yaml run --rm netbeans-lsp.nvim-manual-test
```

To test your own project instead of the fixture, point `JAVA_PROJECT` at
its absolute host path. Several containers can run side by side; each is
fully isolated.

## Test script

### 1. Baseline — a LazyVim user with no Java support yet

- Neovim opens on the project directory, LazyVim dashboard, no errors.
- `:LazyExtras` shows no Java extra enabled. **Note:** enabling LazyVim's
  `lang.java` here would install Eclipse JDT LS, *not* netbeans-lsp.nvim — there is
  currently no switch that installs netbeans-lsp.nvim from `:LazyExtras`. Record
  whether you would have guessed the next step.
- In `:terminal`: `command -v java` finds nothing.
- Open a `.java` file: no Java LSP attaches, no completion/hover/diagnostics.

### 2. Install netbeans-lsp.nvim the way the README tells a user to

A script can write the spec for you. Its **default is spec-only** — it
writes `lua/plugins/netbeans.lua` and stops, so plugin sync and the
managed downloads happen inside Neovim on next launch, exactly as a real
user experiences them. Pass `--install` to have the script also run
`:Lazy sync` and `:NbInstall` from the terminal instead. It is idempotent
and supports `--profile core|full`:

```sh
bash /workspace/netbeans-lsp.nvim/tests/docker/install-netbeans-lsp.nvim.sh           # spec only (default)
bash /workspace/netbeans-lsp.nvim/tests/docker/install-netbeans-lsp.nvim.sh --install # script downloads too
```

Or do it fully by hand where the script would. Create
`~/.config/nvim/lua/plugins/netbeans.lua` with:

```lua
return dofile("/workspace/netbeans-lsp.nvim/lazyvim.lua")({
  profile = "full",
})
```

(`/workspace/netbeans-lsp.nvim` is where the repository is mounted; a real user
clones the repo somewhere and uses that path.) Restart Neovim, then
`:Lazy sync` if prompted. Watch what happens next and note every moment
you are unsure whether something is working:

- netbeans-lsp.nvim auto-installs the managed NetBeans bundle, server JDK 21, and
  Maven under `~/.local/share/nvim/netbeans-lsp.nvim/` — is progress visible where
  you expect (`:NbStatus`, `:messages`, the progress line)?
- When you open the Java project, does the trust prompt appear, is its
  wording clear, and does answering it start the import?
- How long until indexing completes, and is that ever made obvious?

### 3. Exercise the result

- `:checkhealth netbeans-lsp.nvim` — launcher, JDKs, project root, logs all sane?
- Open `App.java`; wait for indexing, then check `K` (hover),
  `gd` onto `Greeter`, and completion.
- Introduce a type error: does a diagnostic appear, and does it clear
  when you fix it?
- `:NbStatus`, `:NbLogs`, `:NbRestart` behave as documented?
- With a project that has dependencies (not the bare fixture), also try
  `gd` into a dependency source and a JDK class.
- Quit Neovim, then in the container's shell check for leftovers:
  `ps aux | grep -i nbcode` should show nothing.

### 4. Log findings as you go

Copy this per issue — the point of this setup is exactly these gaps:

```text
step:            1/2/3 + what you were doing
expected:        what you assumed would happen
actual:          what happened instead (exact message, if any)
severity:        blocked / confusing / cosmetic
```

### 5. Clean up

Quit Neovim (`:qa!`); `--rm` removes the container and every download
with it. Rebuild the image (`docker compose ... build`) to refresh the
baked-in LazyVim. If a run ever needs to survive — e.g. to avoid
re-downloading on every attempt — add a named volume for
`/home/tester/.local/share/nvim`, accepting that state then persists
between runs.

## Headless smoke checks (maintainers)

```sh
docker compose -f tests/docker/compose.yaml run --rm -T netbeans-lsp.nvim-manual-test nvim --version
docker compose -f tests/docker/compose.yaml run --rm -T netbeans-lsp.nvim-manual-test sh -c 'command -v java || echo "no java (expected)"; ls ~/.local/share/nvim/lazy | head'
```

The image build itself asserts there is no `java` on `PATH` and no
netbeans-lsp.nvim/JDT LS in `lazy-lock.json`.
