#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
T3_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

BIN_DIR="${SYMPHONY_T3_BIN_DIR:-${HOME}/.local/bin}"
CONFIG_DIR="${SYMPHONY_T3_CONFIG_DIR:-${HOME}/.config/symphony-t3}"
SKIP_BUILD=0

usage() {
  cat <<'EOF'
Usage: ./scripts/install.sh [options]

Build symphony-t3, install a CLI wrapper, symlink agent skills, and copy WORKFLOW.example.md.

Options:
  --bin-dir <dir>      Directory for the symphony-t3 wrapper (default: ~/.local/bin)
  --config-dir <dir>   Directory for sample workflow config (default: ~/.config/symphony-t3)
  --skip-build         Skip mix deps.get and mix escript.build (for existing binary or tests)
  -h, --help           Show this help text
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bin-dir)
      [[ $# -ge 2 ]] || { echo "Error: --bin-dir requires a path" >&2; exit 2; }
      BIN_DIR="$2"
      shift 2
      ;;
    --config-dir)
      [[ $# -ge 2 ]] || { echo "Error: --config-dir requires a path" >&2; exit 2; }
      CONFIG_DIR="$2"
      shift 2
      ;;
    --skip-build)
      SKIP_BUILD=1
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Error: unknown option '$1'" >&2
      usage >&2
      exit 2
      ;;
  esac
done

RUN_PREFIX=()
if command -v mise >/dev/null 2>&1; then
  RUN_PREFIX=(mise exec -C "${T3_DIR}" --)
elif command -v mix >/dev/null 2>&1 && command -v escript >/dev/null 2>&1; then
  RUN_PREFIX=()
elif [[ "${SKIP_BUILD}" -eq 0 ]]; then
  echo "Error: install either 'mise' or Elixir ('mix' and 'escript') before running install.sh." >&2
  exit 1
fi

export MISE_TRUSTED_CONFIG_PATHS="${T3_DIR}${MISE_TRUSTED_CONFIG_PATHS:+:${MISE_TRUSTED_CONFIG_PATHS}}"
export PATH="/opt/homebrew/bin:/usr/local/bin:${HOME}/.local/bin:${PATH}"

if [[ "${SKIP_BUILD}" -eq 0 ]]; then
  echo "Building symphony-t3 escript in ${T3_DIR}..."
  if [[ ${#RUN_PREFIX[@]} -gt 0 ]]; then
    (cd "${T3_DIR}" && "${RUN_PREFIX[@]}" mix deps.get && "${RUN_PREFIX[@]}" mix escript.build)
  else
    (cd "${T3_DIR}" && mix deps.get && mix escript.build)
  fi
fi

mkdir -p "${BIN_DIR}"
WRAPPER_PATH="${BIN_DIR}/symphony-t3"
if command -v mise >/dev/null 2>&1; then
  cat > "${WRAPPER_PATH}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export MISE_TRUSTED_CONFIG_PATHS="${T3_DIR}\${MISE_TRUSTED_CONFIG_PATHS:+:\$MISE_TRUSTED_CONFIG_PATHS}"
export PATH="/opt/homebrew/bin:/usr/local/bin:\${HOME}/.local/bin:\${PATH}"
if [[ -z "\${HTTPS_PROXY:-}" && -z "\${https_proxy:-}" ]] && command -v scutil >/dev/null 2>&1; then
  SCUTIL_PROXY="\$(scutil --proxy 2>/dev/null || true)"
  MAC_PROXY="\$(printf '%s\n' "\${SCUTIL_PROXY}" | awk '
    /HTTPSEnable : 1/ { https_on=1 }
    /HTTPSProxy :/ { https_host=\$3 }
    /HTTPSPort :/ { https_port=\$3 }
    /HTTPEnable : 1/ { http_on=1 }
    /HTTPProxy :/ { http_host=\$3 }
    /HTTPPort :/ { http_port=\$3 }
    END {
      if (https_on && https_host != "" && https_port != "") print "http://" https_host ":" https_port;
      else if (http_on && http_host != "" && http_port != "") print "http://" http_host ":" http_port;
    }
  ')"
  if [[ -n "\${MAC_PROXY}" ]]; then
    export HTTPS_PROXY="\${MAC_PROXY}"
  fi
fi
if [[ -z "\${GITHUB_TOKEN:-}" && -z "\${GH_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  GH_TOKEN_VALUE="\$(gh auth token 2>/dev/null || true)"
  if [[ -n "\${GH_TOKEN_VALUE}" ]]; then
    export GITHUB_TOKEN="\${GH_TOKEN_VALUE}"
  fi
fi
exec mise exec -C "${T3_DIR}" -- "${T3_DIR}/symphony-t3" "\$@"
EOF
else
  cat > "${WRAPPER_PATH}" <<EOF
#!/usr/bin/env bash
set -euo pipefail
export PATH="/opt/homebrew/bin:/usr/local/bin:\${HOME}/.local/bin:\${PATH}"
if [[ -z "\${HTTPS_PROXY:-}" && -z "\${https_proxy:-}" ]] && command -v scutil >/dev/null 2>&1; then
  SCUTIL_PROXY="\$(scutil --proxy 2>/dev/null || true)"
  MAC_PROXY="\$(printf '%s\n' "\${SCUTIL_PROXY}" | awk '
    /HTTPSEnable : 1/ { https_on=1 }
    /HTTPSProxy :/ { https_host=\$3 }
    /HTTPSPort :/ { https_port=\$3 }
    /HTTPEnable : 1/ { http_on=1 }
    /HTTPProxy :/ { http_host=\$3 }
    /HTTPPort :/ { http_port=\$3 }
    END {
      if (https_on && https_host != "" && https_port != "") print "http://" https_host ":" https_port;
      else if (http_on && http_host != "" && http_port != "") print "http://" http_host ":" http_port;
    }
  ')"
  if [[ -n "\${MAC_PROXY}" ]]; then
    export HTTPS_PROXY="\${MAC_PROXY}"
  fi
fi
if [[ -z "\${GITHUB_TOKEN:-}" && -z "\${GH_TOKEN:-}" ]] && command -v gh >/dev/null 2>&1; then
  GH_TOKEN_VALUE="\$(gh auth token 2>/dev/null || true)"
  if [[ -n "\${GH_TOKEN_VALUE}" ]]; then
    export GITHUB_TOKEN="\${GH_TOKEN_VALUE}"
  fi
fi
exec "${T3_DIR}/symphony-t3" "\$@"
EOF
fi
chmod +x "${WRAPPER_PATH}"
echo "Installed CLI wrapper: ${WRAPPER_PATH}"

install_skill_links() {
  local target_dir="$1"
  mkdir -p "${target_dir}"
  for skill in symphony-orchestrator symphony-issue; do
    ln -sfn "${T3_DIR}/priv/agent/skills/${skill}" "${target_dir}/${skill}"
  done
  echo "Linked skills in: ${target_dir}"
}

install_skill_links "${HOME}/.agents/skills"
[[ -d "${HOME}/.claude" ]] && install_skill_links "${HOME}/.claude/skills"
[[ -d "${HOME}/.codex" ]] && install_skill_links "${HOME}/.codex/skills"
[[ -d "${HOME}/.gemini" ]] && install_skill_links "${HOME}/.gemini/config/skills"

if [[ -d "${HOME}/.t3/userdata/providers/antigravity" ]]; then
  for agy_cfg in "${HOME}"/.t3/userdata/providers/antigravity/*/config; do
    if [[ -d "${agy_cfg}" ]]; then
      install_skill_links "${agy_cfg}/skills"
    fi
  done
fi

mkdir -p "${CONFIG_DIR}"
SAMPLE_TARGET="${CONFIG_DIR}/WORKFLOW.example.md"
if [[ ! -f "${SAMPLE_TARGET}" ]]; then
  cp "${T3_DIR}/priv/agent/templates/WORKFLOW.example.md" "${SAMPLE_TARGET}"
  echo "Copied sample workflow: ${SAMPLE_TARGET}"
else
  echo "Kept existing sample workflow: ${SAMPLE_TARGET}"
fi

echo ""
echo "Installation complete."
case ":${PATH}:" in
  *":${BIN_DIR}:"*) ;;
  *)
    echo "Add ${BIN_DIR} to your PATH:"
    echo "  export PATH=\"${BIN_DIR}:\$PATH\""
    ;;
esac
echo "Next steps:"
echo "  1. Copy ${SAMPLE_TARGET} to ${CONFIG_DIR}/<project>/WORKFLOW.md and fill repository, project_id, and assignees."
echo "  2. Export GITHUB_TOKEN (with repo and project scopes)."
echo "  3. Verify setup: ${WRAPPER_PATH} --workflow ${CONFIG_DIR}/<project>/WORKFLOW.md doctor"
