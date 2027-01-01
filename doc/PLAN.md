# netbeans-lsp.nvim roadmap

The v0.1 goal is reliable Java editing in Neovim and LazyVim using Apache NetBeans' headless language server. The prototype already handles completion, hover, local navigation, and diagnostics. A live test on a Micronaut Gradle project exposed three practical gaps: first-import feedback, separate Gradle and server runtimes, and navigation into dependency sources.

## 1. Make import and setup diagnosable

- Add `:checkhealth netbeans-lsp.nvim` with the resolved launcher, NetBeans version, server JDK, effective Gradle runtime when available, project root, and log location.
- Show available download, import, and indexing progress. Surface actionable import errors and display long warnings legibly.
- Verify how NetBeans selects the Gradle runtime. Support a project-specific Gradle JDK through a mechanism verified against the bundled server. Exercise a Gradle 8.3 fixture with Gradle running on JDK 17 and NetBeans on JDK 21.
- Exercise nested and multi-module Maven and Gradle roots. Make sure a build inside a larger Git checkout imports at the relevant build root.

[JetBrains health check](https://github.com/JetBrains/intellij-lsp.nvim/blob/main/lua/intellij-lsp/health.lua) · [JetBrains import feedback](https://github.com/JetBrains/intellij-lsp.nvim/blob/main/lua/intellij-lsp/progress.lua)

## 2. Open dependency and JDK sources

- Handle NetBeans `jar:` and `nbjrt:` locations in read-only buffers. Preserve the requested line and column and show an actionable message when source is unavailable.
- Verify `gd` into a dependency source JAR and a JDK class. Include a dependency path with spaces. Use Micronaut in the existing Gradle project as an additional real-project check when available.

[JetBrains archive navigation](https://github.com/JetBrains/intellij-lsp.nvim/blob/main/lua/intellij-lsp/decompiler.lua) · [NetBeans URI translator](https://github.com/apache/netbeans/blob/master/java/java.lsp.server/src/org/netbeans/modules/java/lsp/server/URITranslator.java)

## 3. Improve repeat launches and installation

- Reuse a project index across sequential launches while keeping concurrent Neovim sessions safe. Verify a warm reopen and two simultaneous sessions against the same project.
- Add an installer for a pinned Apache NetBeans bundle with checksum verification, staged extraction, and clear failure recovery. Preserve the explicit launcher and JDK overrides.
- Keep server state under Neovim's data or cache directories. Start with macOS and Linux and document the platforms exercised by the release tests.

[JetBrains bundle installer](https://github.com/JetBrains/intellij-lsp.nvim/blob/main/lua/intellij-lsp/server_download.lua)

## 4. Validate and release v0.1

- Add public, reproducible Maven, Gradle, and Lombok fixtures. Run focused regression checks as each milestone lands.
- Verify completion, hover, local and dependency navigation, live diagnostics, warm reopen, and clean shutdown. Check that the generated Lombok members resolve once annotation processing and indexing settle.
- Compare fixture trees before and after import, including hidden files. Track tool-owned build caches separately from editor metadata. Cover plain Neovim and LazyVim and document the tested versions.

## 5. Add IDE workflows after v0.1

- Implement NetBeans-specific interactive refactoring prompts, starting with one multi-step refactoring.
- Add optional `nvim-dap` support for running and debugging one Java main class and one JUnit test. Extend coverage after those workflows work end to end.

[JetBrains command handlers](https://github.com/JetBrains/intellij-lsp.nvim/blob/main/lua/intellij-lsp/extensions.lua) · [NetBeans refactoring and debugging](https://github.com/apache/netbeans-vscode/blob/master/vscode/README.md#debugger-and-launch-configurations)
