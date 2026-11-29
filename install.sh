#!/bin/sh
# tkr installer — downloads the latest release binary from GitHub.
# Supports three modes (PUBLIC-009 core/advanced split):
#   --cli              CLI-only: installs the tkr binary to PATH + shell hook (default)
#   --plugin           Core plugin: binary + hooks + 9 core skills
#                      (compression + search + brevity + status surfaces)
#   --plugin-advanced  Everything: core plus the 13 advanced skills
#                      (delegation, OpenRouter toggles, audits), the
#                      deprecated shell delegation cascade
#                      (scripts/delegate.sh, ADR-0023) and adapters/
#
# Auto-detection: if no flag is given, checks whether Claude Code is
# installed. If found, offers core plugin mode; otherwise installs CLI-only.
#
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/bpeers01/tkr-releases/main/install.sh | sh
#   curl -fsSL ... | sh -s -- --plugin
#   curl -fsSL ... | sh -s -- --plugin-advanced
#   ./install.sh --plugin
#   ./install.sh --cli
#
# Environment variables:
#   TKR_INSTALL_DIR     — override binary install directory (default: ~/.local/bin)
#   TKR_PLUGIN_DIR      — override plugin install directory (default: ~/.local/share/tkr)
#   TKR_VERSION         — pin a specific version (default: latest)
#   TKR_REQUIRE_COSIGN  — set to 1 to fail closed if cosign is unavailable
#                         or signature verification fails. By default the
#                         installer warns and falls back to SHA256-only
#                         verification when cosign is missing.
#   TKR_SKIP_COSIGN     — set to 1 to skip cosign verification entirely
#                         (NOT RECOMMENDED — defeats the supply-chain
#                         protection in SEC-ACT-0003).

set -e

REPO="bpeers01/tkr-releases"
SOURCE_REPO="(bpeers01|bp-hq)/tkr"  # cosign identity regex: the repo moved to bp-hq; older releases were signed as bpeers01

# --- Parse arguments ---

MODE=""
TIER="core"
for arg in "$@"; do
  case "$arg" in
    --cli)             MODE="cli" ;;
    --plugin)          MODE="plugin"; TIER="core" ;;
    --plugin-advanced) MODE="plugin"; TIER="advanced" ;;
  esac
done

# --- Detect platform ---

OS="$(uname -s)"
ARCH="$(uname -m)"

case "$OS" in
  Linux)  GOOS="linux" ;;
  Darwin) GOOS="darwin" ;;
  MINGW*|MSYS*|CYGWIN*) GOOS="windows" ;;
  *) echo "Error: unsupported OS: $OS" >&2; exit 1 ;;
esac

case "$ARCH" in
  x86_64|amd64)  GOARCH="amd64" ;;
  aarch64|arm64) GOARCH="arm64" ;;
  *) echo "Error: unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

# Windows only ships amd64; darwin ships both; linux ships amd64
if [ "$GOOS" = "windows" ] && [ "$GOARCH" != "amd64" ]; then
  echo "Error: Windows builds are only available for amd64" >&2
  exit 1
fi
if [ "$GOOS" = "linux" ] && [ "$GOARCH" != "amd64" ]; then
  echo "Error: Linux builds are only available for amd64 (arm64 coming soon)" >&2
  exit 1
fi

EXT=""
if [ "$GOOS" = "windows" ]; then
  EXT=".exe"
fi

ARTIFACT="tkr-${GOOS}-${GOARCH}${EXT}"

# --- Auto-detect mode if not specified ---

if [ -z "$MODE" ]; then
  if command -v claude >/dev/null 2>&1; then
    echo "Claude Code detected. Installing core plugin (--cli to skip, --plugin-advanced for everything)."
    MODE="plugin"
  else
    MODE="cli"
  fi
fi

if [ "$MODE" = "plugin" ]; then
  echo "Install mode: plugin (${TIER} tier)"
else
  echo "Install mode: ${MODE}"
fi

# --- Resolve version ---

# Deliberately NOT /releases/latest. $REPO is a shared distribution repo
# that also carries the Workbench's "workbench-v*" releases, and that
# endpoint returns the newest release across EVERY tag namespace — so
# whenever a workbench release is the most recent publish it hands back
# e.g. "workbench-v0.7.0", and the download below 404s asking a workbench
# release for a CLI artifact name. Resolve within the "v*" namespace
# instead. Same rule as scripts/install-workbench.ps1, which filters on
# "workbench-v*"; see docs/RELEASING.md.
#
# Parsing note: the response is split into one line per release by turning
# "{" into newlines. GitHub emits tag_name, draft and prerelease after the
# nested "author" object and before the nested "assets" array, so all three
# land in the same chunk — which is what lets a draft/prerelease be
# excluded per release without a JSON parser. /releases/latest already
# excluded both; dropping them here keeps that contract.
resolve_latest_cli_tag() {
  curl -fsSL "https://api.github.com/repos/${REPO}/releases?per_page=30" \
    | tr -d ' \t\r\n' \
    | tr '{' '\n' \
    | grep '"tag_name":"v[0-9]' \
    | grep -v '"draft":true' \
    | grep -v '"prerelease":true' \
    | sed 's/.*"tag_name":"\([^"]*\)".*/\1/' \
    | head -n 1
}

if [ -n "${TKR_VERSION:-}" ]; then
  TAG="$TKR_VERSION"
else
  TAG=$(resolve_latest_cli_tag)
  if [ -z "$TAG" ]; then
    echo "Error: could not determine the latest tkr CLI release" >&2
    echo "  No published v* release was found in the 30 most recent releases of" >&2
    echo "  ${REPO}, and the installer will not fall back to a co-hosted" >&2
    echo "  product's release (e.g. workbench-v*) or to an unknown older version." >&2
    echo "  Pin one explicitly:  TKR_VERSION=v5.31.0 sh install.sh" >&2
    exit 1
  fi
fi

echo "Installing tkr ${TAG} (${GOOS}/${GOARCH})..."

# --- Download ---

URL="https://github.com/${REPO}/releases/download/${TAG}/${ARTIFACT}"
CHECKSUM_URL="https://github.com/${REPO}/releases/download/${TAG}/checksums.sha256"
SIGNATURE_URL="https://github.com/${REPO}/releases/download/${TAG}/checksums.sha256.bundle"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

curl -fsSL -o "${WORK_DIR}/${ARTIFACT}" "$URL"
curl -fsSL -o "${WORK_DIR}/checksums.sha256" "$CHECKSUM_URL"

# --- Verify cosign signature on checksums.sha256 (SEC-ACT-0003 / 0010) ---
#
# The release workflow signs checksums.sha256 with cosign keyless. By
# verifying the signature first, we anchor trust in GitHub Actions OIDC
# instead of trusting whatever bytes the CDN happens to return.
# Once the checksums file is trusted, the per-binary SHA256 check below
# transitively trusts the binary. Override flags:
#   TKR_REQUIRE_COSIGN=1 → fail closed if cosign is missing or verify fails
#   TKR_SKIP_COSIGN=1    → skip entirely (not recommended)

if [ "${TKR_SKIP_COSIGN:-}" = "1" ]; then
  echo "Warning: TKR_SKIP_COSIGN=1 — supply-chain signature check disabled" >&2
elif command -v cosign >/dev/null 2>&1; then
  echo "Fetching cosign bundle..."
  if ! curl -fsSL -o "${WORK_DIR}/checksums.sha256.bundle" "$SIGNATURE_URL"; then
    if [ "${TKR_REQUIRE_COSIGN:-}" = "1" ]; then
      echo "Error: cosign bundle missing for ${TAG} and TKR_REQUIRE_COSIGN=1" >&2
      echo "  bundle URL: $SIGNATURE_URL" >&2
      exit 1
    fi
    echo "Warning: cosign bundle not found for ${TAG} (older releases were unsigned); falling back to SHA256-only verification" >&2
  else
    # Pin the trusted identity to the tkr release workflow on a v* tag.
    # This is what makes cosign verification meaningful — without these
    # flags, cosign would accept any sigstore-signed blob.
    if cosign verify-blob \
      --bundle "${WORK_DIR}/checksums.sha256.bundle" \
      --certificate-identity-regexp "^https://github.com/${SOURCE_REPO}/\.github/workflows/release\.yml@refs/tags/v.*" \
      --certificate-oidc-issuer "https://token.actions.githubusercontent.com" \
      "${WORK_DIR}/checksums.sha256" >/dev/null 2>&1; then
      echo "Cosign signature verified (issuer: github actions OIDC, identity: tkr release workflow)."
    else
      echo "Error: cosign signature verification failed for checksums.sha256" >&2
      echo "  This may indicate the release was tampered with." >&2
      echo "  To debug, re-run with: cosign verify-blob --bundle checksums.sha256.bundle ... checksums.sha256" >&2
      exit 1
    fi
  fi
elif [ "${TKR_REQUIRE_COSIGN:-}" = "1" ]; then
  echo "Error: cosign not installed and TKR_REQUIRE_COSIGN=1" >&2
  echo "  Install: https://github.com/sigstore/cosign#installation" >&2
  exit 1
else
  echo "Note: cosign not installed — skipping signature check (SHA256 still verified)." >&2
  echo "  For supply-chain protection, install cosign and re-run." >&2
  echo "  See https://github.com/sigstore/cosign#installation" >&2
fi

# --- Verify SHA256 checksum ---

EXPECTED=$(grep -F "$ARTIFACT" "${WORK_DIR}/checksums.sha256" | awk '{print $1}')
if [ -z "$EXPECTED" ]; then
  echo "Error: no checksum found for ${ARTIFACT} in checksums.sha256" >&2
  exit 1
else
  if command -v sha256sum >/dev/null 2>&1; then
    ACTUAL=$(sha256sum "${WORK_DIR}/${ARTIFACT}" | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    ACTUAL=$(shasum -a 256 "${WORK_DIR}/${ARTIFACT}" | awk '{print $1}')
  else
    echo "Error: no sha256 checksum tool found (sha256sum or shasum required)" >&2
    exit 1
  fi

  if [ "$ACTUAL" != "$EXPECTED" ]; then
    echo "Error: checksum mismatch" >&2
    echo "  expected: $EXPECTED" >&2
    echo "  got:      $ACTUAL" >&2
    exit 1
  fi
  echo "Checksum verified."
fi

# --- Install binary ---

INSTALL_DIR="${TKR_INSTALL_DIR:-$HOME/.local/bin}"
mkdir -p "$INSTALL_DIR"

DEST="${INSTALL_DIR}/tkr${EXT}"
mv "${WORK_DIR}/${ARTIFACT}" "$DEST"
chmod +x "$DEST"

echo "Installed tkr to ${DEST}"

# --- Remove competing tkr binaries that would shadow the production install ---
# Covers ~/bin (common dev location) and GOPATH/bin (go install / make install).
cleanup_competing_binaries() {
  local installed="$1"
  local gopath_bin="${GOPATH:-$HOME/go}/bin"
  for candidate in "$HOME/bin/tkr$EXT" "$gopath_bin/tkr$EXT"; do
    [ -f "$candidate" ] || continue
    # Skip if it IS the installed location (shouldn't happen, but be safe)
    [ "$candidate" = "$installed" ] && continue
    rm "$candidate"
    echo "  Removed competing tkr binary: ${candidate}"
  done
}
cleanup_competing_binaries "$DEST"

# --- PATH check ---

case ":$PATH:" in
  *":${INSTALL_DIR}:"*)
    ;;
  *)
    echo ""
    echo "Add ${INSTALL_DIR} to your PATH:"
    echo "  export PATH=\"${INSTALL_DIR}:\$PATH\""
    ;;
esac

# Warn if another tkr in PATH would shadow the installed binary
ACTIVE_TKR="$(command -v tkr 2>/dev/null || true)"
if [ -n "$ACTIVE_TKR" ] && [ "$ACTIVE_TKR" != "$DEST" ] && [ "$ACTIVE_TKR" != "${DEST%$EXT}" ]; then
  echo ""
  echo "Warning: 'tkr' still resolves to ${ACTIVE_TKR}, not ${DEST}"
  echo "  That binary will shadow this install. Remove it or fix your PATH ordering."
fi

# --- Register tkr mcp server with Claude Code ---
#
# `tkr mcp` exposes the `delegate` tool over stdio. Registering it here
# means a fresh install can immediately call delegate(...) from a Claude
# Code session — no manual `claude mcp add` step needed.
#
# Idempotent: `claude mcp remove tkr` is best-effort (no-op when absent),
# then `claude mcp add tkr -- $DEST mcp` registers fresh. We never fail
# the install on MCP wiring errors — the binary itself is the load-bearing
# artifact; MCP is opt-in.

register_tkr_mcp_server() {
  if ! command -v claude >/dev/null 2>&1; then
    return 0
  fi
  echo ""
  echo "Registering tkr mcp server with Claude Code..."
  claude mcp remove tkr >/dev/null 2>&1 || true
  if claude mcp add tkr -- "$DEST" mcp >/dev/null 2>&1; then
    echo "  tkr mcp server registered (calls delegate(...) from any session)."
  else
    echo "  Note: 'claude mcp add tkr' failed — register manually with:" >&2
    echo "    claude mcp add tkr -- \"$DEST\" mcp" >&2
  fi
}
register_tkr_mcp_server

# --- CLI-only: done ---

if [ "$MODE" = "cli" ]; then
  echo ""
  echo "Set up Claude Code integration:"
  echo "  tkr init -g"
  echo ""
  echo "Verifying install..."
  "$DEST" doctor || true
  echo ""
  echo "Re-run anytime with: tkr doctor"
  exit 0
fi

# ==========================================================================
# Plugin mode: install hooks + skills for Claude Code (core tier), plus
# scripts/adapters/advanced skills when --plugin-advanced (PUBLIC-009)
# ==========================================================================

# Manual hook wiring — copies hooks and updates Claude Code settings.json
# Used when `claude plugin install` is unavailable or fails.
install_hooks_manually() {
  local plugin_root="$1"
  local claude_hooks_dir="$HOME/.claude/hooks"

  mkdir -p "$claude_hooks_dir"

  # Copy hook scripts
  for hook_file in "$plugin_root"/hooks/*; do
    [ -f "$hook_file" ] || continue
    cp "$hook_file" "$claude_hooks_dir/"
    chmod +x "$claude_hooks_dir/$(basename "$hook_file")"
  done

  echo "Hooks copied to ${claude_hooks_dir}"

  # Wire hooks into settings.json
  local settings_file="$HOME/.claude/settings.json"
  if [ -f "$settings_file" ]; then
    # Check if tkr hooks are already registered
    if grep -q "tkr-rewrite" "$settings_file" 2>/dev/null; then
      echo "Hooks already registered in settings.json"
      return
    fi
  fi

  echo ""
  echo "To complete manual setup, add these hooks to ${settings_file}:"
  echo '  "hooks": {'
  echo '    "PreToolUse": [{ "type": "command", "command": "tkr hook rewrite", "timeout": 10 }],'
  echo '    "SessionStart": [{ "type": "command", "command": "tkr hook session-start" }],'
  echo '    "UserPromptSubmit": [{ "type": "command", "command": "node '"${claude_hooks_dir}"'/user-prompt-submit.js" }]'
  echo '  }'
}

# Clean up legacy hook files and settings.json entries left by pre-plugin installs
# (tkr init -g, install_hooks_manually). Only called after successful marketplace
# registration so the plugin's own hooks are already wired.
cleanup_legacy_hooks() {
  local claude_hooks_dir="$HOME/.claude/hooks"
  local settings_file="$HOME/.claude/settings.json"
  local cleaned=false

  # 1. Remove legacy hook files copied by install_hooks_manually or tkr init -g.
  #    Ownership check before rm: these names are generic (session-start.js,
  #    statusline.sh) and ~/.claude/hooks is a shared directory — a user's own
  #    hook that merely shares the name must survive. Every file tkr ever
  #    shipped here contains the string "tkr"; a same-named file without it is
  #    not ours, so skip it and say so instead of deleting it.
  for f in tkr-rewrite.sh session-start.js user-prompt-submit.js statusline.sh statusline.ps1; do
    if [ -f "$claude_hooks_dir/$f" ]; then
      if grep -qi "tkr" "$claude_hooks_dir/$f" 2>/dev/null; then
        rm "$claude_hooks_dir/$f"
        echo "  Removed legacy hook file: ${f}"
        cleaned=true
      else
        echo "  Skipped ${claude_hooks_dir}/${f} — no tkr marker; looks user-owned, leaving in place."
      fi
    fi
  done

  # 2 & 3. Patch settings.json (requires jq)
  if [ ! -f "$settings_file" ]; then
    [ "$cleaned" = "true" ] && echo "Legacy hook cleanup complete."
    return 0
  fi

  if ! command -v jq >/dev/null 2>&1; then
    echo "  Note: jq not installed — skipping settings.json cleanup."
    echo "    Remove tkr-rewrite entries from ${settings_file} manually if needed."
    [ "$cleaned" = "true" ] && echo "Legacy hook cleanup complete."
    return 0
  fi

  # 2 & 3. Strip tkr-rewrite PreToolUse hooks + set the plugin statusLine.
  #    Applied as a single atomic jq write to avoid partial-update risk.
  #    Two hook formats exist in the wild:
  #      flat:    {"type":"command","command":"bash .../tkr-rewrite.sh"}
  #      matcher: {"matcher":"Bash","hooks":[{"type":"command","command":"bash .../tkr-rewrite.sh"}]}
  # Prefer the fork-free native verb when the installed binary supports it
  # (INV-085); fall back to the bash script for a binary that predates it.
  local statusline_cmd="bash ${PLUGIN_DIR}/hooks/statusline.sh"
  # Values this installer is allowed to overwrite. Never widen this to match a
  # statusLine the user chose themselves — an unrecognized value is left alone.
  local legacy_statusline_re="shadowlane"
  if [ -x "$DEST" ] && "$DEST" statusline render --help >/dev/null 2>&1; then
    statusline_cmd="\"${DEST}\" statusline render"
    # INST-007: an existing install already points at tkr's own forking bash
    # renderer, which matches neither the null nor the shadowlane clause — so
    # every pre-v5.18.0 install stayed on the bash script no matter how often
    # the installer re-ran. Adopt it only when the binary can serve the native
    # verb, so a downgrade never rewrites a working native statusLine to bash.
    legacy_statusline_re="shadowlane|hooks[/\\\\]statusline\\.(sh|ps1)"
  fi
  local needs_rewrite=false needs_statusline=false

  has_tkr_rewrite='(.hooks.PreToolUse // []) | any(
    ((.command // "") | test("tkr-rewrite")) or
    ((.hooks // []) | any((.command // "") | test("tkr-rewrite")))
  )'
  # Bug fix (INST-004): type-safe guard — .statusLine may be an object, not a string.
  # Bare test("shadowlane") crashes jq when the value is an object.
  needs_statusline_update='
    .statusLine as $s |
    ($s == null) or ($s == "") or
    ($s | type == "string" and (test($re) or . == $cmd)) or
    ($s | type == "object" and ((.command // "") | test($re)))
  '

  jq -e "$has_tkr_rewrite" "$settings_file" >/dev/null 2>&1 && needs_rewrite=true
  jq -e --arg re "$legacy_statusline_re" --arg cmd "$statusline_cmd" "$needs_statusline_update" "$settings_file" >/dev/null 2>&1 && needs_statusline=true

  if [ "$needs_rewrite" = "true" ] || [ "$needs_statusline" = "true" ]; then
    if jq --arg cmd "$statusline_cmd" --arg re "$legacy_statusline_re" '
      (if .hooks.PreToolUse then
        .hooks.PreToolUse |= map(select(
          (((.command // "") | test("tkr-rewrite")) or
           ((.hooks // []) | any((.command // "") | test("tkr-rewrite")))) | not
        ))
      else . end)
      |
      (if (.statusLine | (. == null or . == "" or
           (type == "string" and (test($re) or . == $cmd)) or
           (type == "object" and ((.command // "") | test($re))))) then
        .statusLine = {type: "command", command: $cmd}
      else . end)
    ' "$settings_file" > "${settings_file}.tmp" && mv "${settings_file}.tmp" "$settings_file"; then
      if [ "$needs_rewrite" = "true" ]; then
        echo "  Removed legacy tkr-rewrite PreToolUse hook from settings.json"
      fi
      if [ "$needs_statusline" = "true" ]; then
        echo "  Set tkr statusLine in settings.json"
      fi
      cleaned=true
    else
      echo "  Warning: failed to update settings.json — check jq is installed and file is valid JSON."
    fi
  fi

  # An `&&` list as the last command returns 1 when nothing was cleaned, and
  # under `set -e` that aborts the installer at the call site.
  if [ "$cleaned" = "true" ]; then
    echo "Legacy hook cleanup complete."
  fi
}

echo ""
echo "Installing plugin components..."

PLUGIN_DIR="${TKR_PLUGIN_DIR:-$HOME/.local/share/tkr}"

# If running from a local repo clone (./install.sh), use it directly.
# When piped via curl, $0 is "sh"/"bash"/"/dev/stdin" — skip detection.
SCRIPT_SOURCE=""
case "$0" in
  sh|bash|zsh|dash|*/sh|*/bash|*/zsh|*/dash|/dev/stdin|-)
    # Piped execution — no local clone possible
    ;;
  *)
    if [ -f "$(dirname "$0")/.claude-plugin/plugin.json" ] 2>/dev/null; then
      SCRIPT_SOURCE="$(cd "$(dirname "$0")" && pwd)"
    fi
    ;;
esac

if [ -n "$SCRIPT_SOURCE" ]; then
  # Running from repo clone — use it directly as plugin root
  echo "Source: local clone at ${SCRIPT_SOURCE}"
  PLUGIN_DIR="$SCRIPT_SOURCE"
  if [ "$TIER" = "advanced" ]; then
    # Enable the advanced skills by copying them into the registered
    # skills/ dir (Claude Code only loads skills/ — skills-advanced/ is
    # inert by design, PUBLIC-008). Note: this adds untracked copies to
    # the clone's skills/ dir; `git clean -fd skills/` reverts.
    if [ -d "$PLUGIN_DIR/skills-advanced" ]; then
      cp -R "$PLUGIN_DIR"/skills-advanced/. "$PLUGIN_DIR"/skills/
      echo "Advanced skills enabled (copied skills-advanced/* into skills/ — untracked in the clone)."
    fi
  else
    # Core tier on a dev clone: nothing is deleted from the working tree.
    # scripts/delegate.sh + adapters/ stay present but are unreferenced by
    # any core surface (ADR-0023 quarantine); skills-advanced/ never
    # registers. Warn if a previous advanced enable left copies behind.
    LEFTOVER=""
    for d in "$PLUGIN_DIR"/skills-advanced/*/; do
      [ -d "$d" ] || continue
      name=$(basename "$d")
      [ -d "$PLUGIN_DIR/skills/$name" ] && LEFTOVER="$LEFTOVER $name"
    done
    if [ -n "$LEFTOVER" ]; then
      echo "Warning: advanced skills from a previous --plugin-advanced install remain registered:${LEFTOVER}" >&2
      echo "  Remove them from skills/ (git clean -fd skills/) to run a pure core tier." >&2
    fi
  fi
else
  # Running from curl-pipe — download the tier's plugin bundle from the
  # release. Core: tkr-plugin.tar.gz (.claude-plugin + agents + hooks +
  # core skills only — scripts/delegate.sh and adapters/ are excluded per
  # ADR-0023). Advanced: tkr-plugin-advanced.tar.gz (everything, with
  # advanced skills pre-merged into skills/).
  BUNDLE_FILE="tkr-plugin.tar.gz"
  if [ "$TIER" = "advanced" ]; then
    BUNDLE_FILE="tkr-plugin-advanced.tar.gz"
  fi
  BUNDLE_URL="https://github.com/${REPO}/releases/download/${TAG}/${BUNDLE_FILE}"
  echo "Downloading plugin bundle (${TIER})..."
  if ! curl -fsSL -o "${WORK_DIR}/${BUNDLE_FILE}" "$BUNDLE_URL"; then
    echo "Error: failed to download plugin bundle from ${BUNDLE_URL}" >&2
    echo "  The plugin bundle may not be available for this release." >&2
    if [ "$TIER" = "advanced" ]; then
      echo "  (Releases before the core/advanced split only ship tkr-plugin.tar.gz.)" >&2
    fi
    echo "  Use --cli for binary-only install, or clone the repo and run ./install.sh --plugin" >&2
    exit 1
  fi

  # Verify plugin bundle checksum (already in checksums.sha256). Hard-fail on
  # a missing checksum entry OR a missing sha256 tool — mirror the binary path
  # so an unverified bundle (session-executing hooks/scripts) is never
  # extracted (REV-S3).
  BUNDLE_EXPECTED=$(grep -F "$BUNDLE_FILE" "${WORK_DIR}/checksums.sha256" | head -1 | awk '{print $1}')
  if [ -z "$BUNDLE_EXPECTED" ]; then
    echo "Error: no checksum found for ${BUNDLE_FILE} in checksums.sha256" >&2
    exit 1
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    BUNDLE_ACTUAL=$(sha256sum "${WORK_DIR}/${BUNDLE_FILE}" | awk '{print $1}')
  elif command -v shasum >/dev/null 2>&1; then
    BUNDLE_ACTUAL=$(shasum -a 256 "${WORK_DIR}/${BUNDLE_FILE}" | awk '{print $1}')
  else
    echo "Error: no sha256 checksum tool found (sha256sum or shasum required)" >&2
    exit 1
  fi
  if [ "$BUNDLE_ACTUAL" != "$BUNDLE_EXPECTED" ]; then
    echo "Error: plugin bundle checksum mismatch" >&2
    echo "  expected: $BUNDLE_EXPECTED" >&2
    echo "  got:      $BUNDLE_ACTUAL" >&2
    exit 1
  fi
  echo "Plugin bundle checksum verified."

  # Extract to plugin dir. Remove the bundle-owned payload dirs first so
  # a reinstall (or a tier switch, e.g. advanced → core) is authoritative
  # — stale advanced skills/scripts/adapters from a previous install must
  # not survive into a core install.
  mkdir -p "$PLUGIN_DIR"
  for d in .claude-plugin agents hooks skills skills-advanced scripts adapters; do
    rm -rf "${PLUGIN_DIR:?}/$d"
  done
  tar xzf "${WORK_DIR}/${BUNDLE_FILE}" -C "$PLUGIN_DIR"
  # Restore exec bits stripped by tar. Every .sh in the repo is tracked
  # 100644 under core.fileMode=false, so this is the only thing that makes
  # a shipped script executable.
  #
  # Deliberately not silent (#402). The old form ended in
  # `2>/dev/null || true`, which made a glob that matched NOTHING
  # indistinguishable from one that matched — the line could not fail, so
  # it could not report having missed anything. That is why nobody noticed
  # it reaches exactly one directory level.
  #
  # Tier-aware, because loud must not mean broken: the core bundle ships
  # neither scripts/ nor adapters/ (see .github/workflows/release.yml
  # "Create plugin bundles"), and install.sh runs under `set -e`, so a
  # bare chmod over an absent dir would abort every core-tier install. An
  # absent dir is normal and skipped; a dir that is PRESENT but holds no
  # .sh is a bundle-layout change worth saying out loud; and a chmod that
  # actually fails now aborts instead of being swallowed.
  #
  # maxdepth 1 is intentional and matches the old reach. Nested scripts are
  # invoked as `bash <script>` and do not need the bit —
  # hooks/keepalive/*.sh per cmd/tkr/cmd_doctor_hook_exec.go, and
  # skills/*/scripts/*.sh per skills/handoff/SKILL.md. The distinction that
  # matters is invocation form, not location.
  for _d in scripts adapters hooks; do
    [ -d "$PLUGIN_DIR/$_d" ] || continue
    if [ -z "$(find "$PLUGIN_DIR/$_d" -maxdepth 1 -name '*.sh' -print -quit)" ]; then
      echo "Warning: ${PLUGIN_DIR}/${_d} contains no *.sh to make executable" >&2
      continue
    fi
    chmod +x "$PLUGIN_DIR/$_d"/*.sh
  done
  echo "Plugin files extracted to ${PLUGIN_DIR}"
fi

# --- Register with Claude Code ---

echo "Registering plugin with Claude Code..."

if command -v claude >/dev/null 2>&1; then
  # Register as a marketplace, then install the plugin from it.
  # Claude Code uses marketplaces (plugin directories), not direct path installs.
  #
  # Upgrade path: `marketplace add` and `plugin install` are no-ops when the
  # marketplace/plugin is already registered — they do NOT refresh from a
  # bumped plugin.json. On an existing install we fall through to the
  # `marketplace update` + `plugin update` pair, which re-reads PLUGIN_DIR's
  # plugin.json and refreshes the registration (bumping installed_plugins.json
  # and the CC marketplace cache under ~/.claude/plugins/cache/tkr/tkr/<ver>/).
  #
  # PLUGIN_DIR itself is the tree that gets SERVED: `marketplace add
  # "$PLUGIN_DIR"` creates a directory-type marketplace, so
  # ${CLAUDE_PLUGIN_ROOT} resolves to PLUGIN_DIR, not to the cache copy.
  # The cache is bookkeeping here and may lag without breaking anything —
  # do not treat it as the install target when verifying (INST-006).
  REGISTERED=false
  if claude plugin marketplace add "$PLUGIN_DIR" 2>/dev/null \
     || claude plugin marketplace update tkr 2>/dev/null; then
    if claude plugin install tkr 2>/dev/null \
       || claude plugin update tkr 2>/dev/null; then
      echo "Plugin registered: tkr@tkr (marketplace + install/update)."
      REGISTERED=true
      echo "Cleaning up legacy hooks..."
      cleanup_legacy_hooks
    fi
  fi
  if [ "$REGISTERED" = "false" ]; then
    echo "Note: marketplace registration failed — falling back to manual hook wiring." >&2
    install_hooks_manually "$PLUGIN_DIR"
  fi
else
  echo "Claude Code CLI not found — wiring hooks manually."
  install_hooks_manually "$PLUGIN_DIR"
fi

# --- Create runtime state directory ---

TKR_STATE_DIR="${HOME}/.tkr"
mkdir -p "${TKR_STATE_DIR}/contracts" "${TKR_STATE_DIR}/delegations" "${TKR_STATE_DIR}/validation"
echo "Runtime state directory: ${TKR_STATE_DIR}"

# Record the installed tier so `tkr status` can report it (PUBLIC-009).
printf '%s\n' "$TIER" > "${TKR_STATE_DIR}/plugin-tier"
echo "Plugin tier recorded: ${TIER} (shown by 'tkr status')"

# --- Done ---

echo ""
echo "tkr plugin installed successfully (${TIER} tier)."
echo "  Binary:  ${DEST}"
echo "  Plugin:  ${PLUGIN_DIR}"
echo "  State:   ${TKR_STATE_DIR}"
echo ""
echo "Available skills: /tkr-search, /brevity, /tkr-compress, /tkr-status, /tkr-usage, /tkr-config, /continue, /handoff"
if [ "$TIER" = "advanced" ]; then
  echo "Advanced skills:  enabled (/delegate, /openrouter-on|off, audits, /memory-compact, ...)"
  echo "Note:             scripts/delegate.sh (shell cascade) is DEPRECATED — ADR-0023; the delegate MCP tool is the supported path"
else
  echo "Advanced tier:    re-run the installer with --plugin-advanced to add delegation, OpenRouter toggles, and the audit skills"
fi
echo "MCP tool:         delegate (from any Claude Code session — see docs/delegate-usage.md)"
echo "                  tkr_graph (structural code intel — who calls X, what breaks if I change Y)"
echo ""
echo "Set up shell hook (optional, for terminal use):"
echo "  tkr init -g"
echo ""
echo "Verifying install..."
"$DEST" doctor || true
echo ""
echo "Re-run anytime with: tkr doctor"
