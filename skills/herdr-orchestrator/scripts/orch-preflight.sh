#!/usr/bin/env bash
set -euo pipefail

# Pre-flight check for herdr-orchestrator.
# Verifies Herdr, git, jq, and readiness + model availability for both `claude` and `agy`.
# Missing one CLI does NOT fail pre-flight: it selects `cross-model`, `claude-only`, or `agy-only`.
#
# Usage:
#   orch-preflight.sh [orch-dir] [--probe-claude]
#
# If [orch-dir] is provided, writes <orch-dir>/preflight.json in addition to stdout.

orch_dir=""
probe_claude=0
while (( $# )); do
  case "$1" in
    --probe-claude) probe_claude=1; shift ;;
    -h|--help)
      echo "usage: orch-preflight.sh [orch-dir] [--probe-claude]"
      exit 0
      ;;
    *) orch_dir="$1"; shift ;;
  esac
done

has_cmd() { command -v "$1" >/dev/null 2>&1; }

herdr_installed=false; has_cmd herdr && herdr_installed=true
jq_installed=false; has_cmd jq && jq_installed=true
git_installed=false; has_cmd git && git_installed=true
in_herdr_pane=false; [[ -n "${HERDR_PANE_ID:-}" && -n "${HERDR_WORKSPACE_ID:-}" ]] && in_herdr_pane=true

if [[ "$jq_installed" != true ]]; then
  echo '{"error":"jq is required for herdr-orchestrator"}' >&2
  exit 1
fi

# Inspect Herdr integrations (best-effort; never abort if herdr isn't running).
integration_out=""
if [[ "$herdr_installed" == true ]]; then
  integration_out="$(herdr integration status 2>/dev/null || true)"
fi

parse_integration() {
  local key="$1"
  local line
  line="$(printf '%s\n' "$integration_out" | grep -E "^${key}:" | head -n 1 || true)"
  if [[ -z "$line" ]]; then
    echo "unknown"
  elif [[ "$line" == *"current"* ]]; then
    echo "current"
  elif [[ "$line" == *"not installed"* ]]; then
    echo "not_installed"
  else
    echo "outdated"
  fi
}

claude_installed=false; has_cmd claude && claude_installed=true
agy_installed=false; has_cmd agy && agy_installed=true

claude_integration="$(parse_integration "claude")"
agy_integration="$(parse_integration "antigravity-cli")"

# Fetch available agy models (fast metadata query, zero tokens).
agy_models_raw=""
if [[ "$agy_installed" == true ]]; then
  # Strip ANSI escape sequences and spinner carriage returns.
  agy_models_raw="$(agy models 2>/dev/null | tr '\r' '\n' | sed -E 's/\x1b\[[0-9;]*[a-zA-Z]//g' | awk '/^[a-z0-9][a-z0-9._-]+[[:space:]]+/ {print $1}' | sort -u || true)"
fi

pick_agy_model() {
  local candidate
  for candidate in "$@"; do
    if printf '%s\n' "$agy_models_raw" | grep -qxF "$candidate"; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  # Fallback to first available gemini model, or first model overall.
  local fallback
  fallback="$(printf '%s\n' "$agy_models_raw" | grep -E '^gemini-' | head -n 1 || true)"
  [[ -n "$fallback" ]] || fallback="$(printf '%s\n' "$agy_models_raw" | head -n 1 || true)"
  printf '%s' "$fallback"
}

agy_adv_limited=""
agy_adv_decent=""
agy_ord_clear=""
agy_none_full=""
if [[ "$agy_installed" == true ]]; then
  agy_adv_limited="$(pick_agy_model gemini-4-neon-xhigh gemini-4-neon-high gemini-4-carbon-high gemini-4-hydrogen-xhigh)"
  agy_adv_decent="$(pick_agy_model gemini-4-neon-high gemini-4-carbon-high gemini-4-argon-high gemini-4-neon-medium)"
  agy_ord_clear="$(pick_agy_model gemini-4-neon-medium gemini-4-carbon-medium gemini-4-argon-medium gemini-3.8-flash-medium)"
  agy_none_full="$(pick_agy_model gemini-3.8-flash-low gemini-4-argon-low gemini-4-carbon-low gemini-4-neon-low)"
fi

# Claude models: default to standard aliases unless --probe-claude is explicitly requested.
claude_models_json='["fable","opus","sonnet","haiku"]'
claude_probed=false
claude_adv_limited="fable"
claude_adv_decent="opus"
claude_ord_clear="sonnet"
claude_none_full="haiku"

if [[ "$claude_installed" == true && "$probe_claude" == 1 ]]; then
  claude_probed=true
  avail=()
  for m in fable opus sonnet haiku; do
    if claude -p --model "$m" "Reply ok" >/dev/null 2>&1; then
      avail+=("$m")
    fi
  done
  if (( ${#avail[@]} > 0 )); then
    claude_models_json="$(printf '%s\n' "${avail[@]}" | jq -R . | jq -s .)"
    has_c() { printf '%s\n' "${avail[@]}" | grep -qxF "$1"; }
    has_c fable || claude_adv_limited="$(has_c opus && echo opus || echo "${avail[0]}")"
    has_c opus  || claude_adv_decent="$(has_c sonnet && echo sonnet || echo "${avail[0]}")"
    has_c sonnet || claude_ord_clear="${avail[0]}"
    has_c haiku || claude_none_full="$(has_c sonnet && echo sonnet || echo "${avail[0]}")"
  else
    claude_models_json='[]'
  fi
fi

# Determine harness readiness and operating mode.
claude_ready=false
[[ "$claude_installed" == true ]] && claude_ready=true

agy_ready=false
if [[ "$agy_installed" == true ]]; then
  # Ready if installed; if agy models returned a list, ensure at least one model is available.
  agy_ready=true
fi

mode="unavailable"
default_builder=""
default_reviewer=""
default_designer=""
if [[ "$claude_ready" == true && "$agy_ready" == true ]]; then
  mode="cross-model"
  default_builder="claude"
  default_reviewer="agy"
  default_designer="agy"
elif [[ "$claude_ready" == true ]]; then
  mode="claude-only"
  default_builder="claude"
  default_reviewer="claude"
  default_designer="claude"
elif [[ "$agy_ready" == true ]]; then
  mode="agy-only"
  default_builder="agy"
  default_reviewer="agy"
  default_designer="agy"
fi

# Build warnings array.
warnings=()
[[ "$herdr_installed" != true ]] && warnings+=("herdr binary not found in PATH")
[[ "$in_herdr_pane" != true ]] && warnings+=("Not running inside a Herdr pane (HERDR_PANE_ID / HERDR_WORKSPACE_ID unset)")
[[ "$claude_ready" == true && "$claude_integration" != "current" ]] && warnings+=("Herdr claude integration is ${claude_integration}; run: herdr integration install claude")
[[ "$agy_ready" == true && "$agy_integration" != "current" ]] && warnings+=("Herdr antigravity-cli integration is ${agy_integration}; run: herdr integration install antigravity-cli")
[[ "$mode" == "claude-only" ]] && warnings+=("agy not found: running in claude-only mode (independent reviews will use fresh claude panes; install agy for cross-model verification)")
[[ "$mode" == "agy-only" ]] && warnings+=("claude not found: running in agy-only mode (builds & reviews will use agy panes; install claude for cross-model verification)")
[[ "$agy_ready" == true && -z "$agy_models_raw" ]] && warnings+=("agy models returned no models (offline/unauthenticated?); using default model table")

if (( ${#warnings[@]} > 0 )); then
  warnings_json="$(printf '%s\n' "${warnings[@]}" | jq -R . | jq -s .)"
else
  warnings_json='[]'
fi

if [[ -n "$agy_models_raw" ]]; then
  agy_models_json="$(printf '%s\n' "$agy_models_raw" | jq -R . | jq -s .)"
else
  agy_models_json='[]'
fi

result="$(jq -n \
  --arg mode "$mode" \
  --arg default_builder "$default_builder" \
  --arg default_reviewer "$default_reviewer" \
  --arg default_designer "$default_designer" \
  --argjson herdr_installed "$herdr_installed" \
  --argjson git_installed "$git_installed" \
  --argjson in_herdr_pane "$in_herdr_pane" \
  --argjson claude_installed "$claude_installed" \
  --argjson claude_ready "$claude_ready" \
  --arg claude_integration "$claude_integration" \
  --argjson claude_probed "$claude_probed" \
  --argjson claude_models "$claude_models_json" \
  --arg c_al "$claude_adv_limited" \
  --arg c_ad "$claude_adv_decent" \
  --arg c_oc "$claude_ord_clear" \
  --arg c_nf "$claude_none_full" \
  --argjson agy_installed "$agy_installed" \
  --argjson agy_ready "$agy_ready" \
  --arg agy_integration "$agy_integration" \
  --argjson agy_models "$agy_models_json" \
  --arg a_al "$agy_adv_limited" \
  --arg a_ad "$agy_adv_decent" \
  --arg a_oc "$agy_ord_clear" \
  --arg a_nf "$agy_none_full" \
  --argjson warnings "$warnings_json" \
  '{
    mode: $mode,
    defaults: {
      builder: $default_builder,
      reviewer: $default_reviewer,
      designer: $default_designer
    },
    environment: {
      herdr_installed: $herdr_installed,
      git_installed: $git_installed,
      in_herdr_pane: $in_herdr_pane
    },
    harnesses: {
      claude: {
        installed: $claude_installed,
        ready: $claude_ready,
        herdr_integration: $claude_integration,
        models_probed: $claude_probed,
        available_models: $claude_models,
        recommended: {
          "advanced/limited": $c_al,
          "advanced/decent": $c_ad,
          "ordinary/clear": $c_oc,
          "none/full": $c_nf
        }
      },
      agy: {
        installed: $agy_installed,
        ready: $agy_ready,
        herdr_integration: $agy_integration,
        available_models: $agy_models,
        recommended: {
          "advanced/limited": $a_al,
          "advanced/decent": $a_ad,
          "ordinary/clear": $a_oc,
          "none/full": $a_nf
        }
      }
    },
    warnings: $warnings
  }')"

if [[ -n "$orch_dir" && -d "$orch_dir" ]]; then
  printf '%s\n' "$result" > "$orch_dir/preflight.json"
fi

printf '%s\n' "$result"

if [[ "$mode" == "unavailable" || "$herdr_installed" != true || "$git_installed" != true ]]; then
  exit 1
fi
