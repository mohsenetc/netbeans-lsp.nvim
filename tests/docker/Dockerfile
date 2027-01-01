# Fresh-user image for manually testing the netbeans-lsp.nvim first-install experience.
#
# Deliberately contains NO JDK, NO NetBeans bundle, NO Maven/Gradle, and NO
# netbeans-lsp.nvim plugin: those are what a new user installs after starting Neovim.
# It does contain Neovim and a fully synced LazyVim starter, so the manual
# test starts exactly where a real LazyVim user's Java setup would start.
# See tests/docker/README.md for the runbook.

FROM debian:bookworm-slim

ARG NVIM_VERSION=stable
ARG TREE_SITTER_VERSION=v0.25.8
ARG LAZYVIM_STARTER_REPO=https://github.com/LazyVim/starter.git

# Toolchain LazyVim/plugins need at install and run time. No Java packages.
RUN set -eux; \
    apt-get update; \
    apt-get install -y --no-install-recommends \
        bash \
        ca-certificates \
        curl \
        fd-find \
        fzf \
        g++ \
        gcc \
        git \
        libc6-dev \
        make \
        procps \
        ripgrep \
        tar \
        unzip; \
    rm -rf /var/lib/apt/lists/*

# Debian's Neovim is far older than the 0.12+ this plugin requires, so use
# the official release tarball (arm64 on Apple Silicon, x86_64 elsewhere).
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) nvim_arch=arm64 ;; \
      amd64) nvim_arch=x86_64 ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/neovim/neovim/releases/download/${NVIM_VERSION}/nvim-linux-${nvim_arch}.tar.gz" -o /tmp/nvim.tar.gz; \
    mkdir -p /opt/nvim; \
    tar -xzf /tmp/nvim.tar.gz -C /opt/nvim --strip-components=1; \
    rm /tmp/nvim.tar.gz; \
    ln -s /opt/nvim/bin/nvim /usr/local/bin/nvim; \
    nvim --version | head -1

# nvim-treesitter needs the tree-sitter CLI to build parsers. Install it
# directly: Mason's tree-sitter-cli package does not reliably install on
# linux/arm64 (observed during the image build).
RUN set -eux; \
    arch="$(dpkg --print-architecture)"; \
    case "$arch" in \
      arm64) ts_arch=arm64 ;; \
      amd64) ts_arch=x64 ;; \
      *) echo "unsupported architecture: $arch" >&2; exit 1 ;; \
    esac; \
    curl -fsSL "https://github.com/tree-sitter/tree-sitter/releases/download/${TREE_SITTER_VERSION}/tree-sitter-linux-${ts_arch}.gz" -o /tmp/tree-sitter.gz; \
    gunzip -c /tmp/tree-sitter.gz > /usr/local/bin/tree-sitter; \
    chmod +x /usr/local/bin/tree-sitter; \
    rm /tmp/tree-sitter.gz; \
    tree-sitter --version

RUN useradd --create-home --shell /bin/bash tester
USER tester
ENV HOME=/home/tester \
    LANG=C.UTF-8 \
    TERM=xterm-256color
WORKDIR /home/tester

# Standard LazyVim starter, with its .git removed per upstream instructions.
RUN git clone --depth 1 "${LAZYVIM_STARTER_REPO}" "$HOME/.config/nvim" \
 && rm -rf "$HOME/.config/nvim/.git"

# Pre-sync every LazyVim plugin so first launch is exactly an installed
# LazyVim — netbeans-lsp.nvim is NOT among them, and no Java extra is enabled.
RUN nvim --headless "+Lazy! sync" +qa

# Mason installs its tools asynchronously and quitting Neovim aborts them,
# so block until LazyVim's Mason tools are actually present.
RUN nvim --headless "+lua vim.wait(240000, function() local ok, reg = pcall(require, 'mason-registry'); if not ok then return false end; for _, name in ipairs({ 'shfmt', 'stylua' }) do if not reg.is_installed(name) then return false end; if vim.fn.executable(vim.fn.expand('~/.local/share/nvim/mason/bin/') .. name) == 0 then return false end end; return true end, 1000)" +qa \
 && test -x "$HOME/.local/share/nvim/mason/bin/shfmt" \
 && test -x "$HOME/.local/share/nvim/mason/bin/stylua"

# Fail the build loudly if the "fresh user" premise ever stops holding.
RUN ! command -v java >/dev/null 2>&1 \
 && command -v tree-sitter >/dev/null \
 && ! grep -qiE 'netbeans|jdtls' "$HOME/.config/nvim/lazy-lock.json"

CMD ["nvim", "."]
