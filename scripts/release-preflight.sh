#!/usr/bin/env bash
set -euo pipefail

# scripts/release-preflight.sh — 封版快照预检、SemVer 分层增量基线、四维「一图一测」硬门禁与独立无状态多模态验图引擎 (v3.4)
# 退出码契约:
#   0  当前子阶段校验/验图通过
#   1  确定性门禁或完备性校验未通过（缺项/孤儿改动文件/白屏重图/缺少重载持久化/遥测报错/验图打回）
#   2  未找到可用多模态验图 CLI（或 cross 模式下无合规异构 CLI）
#   3  验图 CLI 限流或异常中断（不扣减 3 轮发版自愈计数，可直接重试）
#   42 发版实机验收连续满 3 轮自愈仍未全绿（或验图子进程违反只读红线擅自修改工作区/.wt-meta），触发硬熔断保留现场交人类裁决

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  REPO_ROOT="$(git rev-parse --show-toplevel)"
else
  REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)"
fi
cd "$REPO_ROOT"

SUBCMD="${1:-help}"
case "$SUBCMD" in
  publish-plan|verify-artifacts|verify-dmg|verify-evidence|judge|record-build|init-matrix|sync-version|reset)
    _early_skip_val=""
    _early_end_opts=0
    for _early_arg in "${@:2}"; do
      if [[ -n "$_early_skip_val" ]]; then
        _early_skip_val=""
        continue
      fi
      if (( _early_end_opts == 0 )); then
        case "$_early_arg" in
          --) _early_end_opts=1; continue ;;
          --remote-release-json|--remote-run-status|--base-tag) _early_skip_val="$_early_arg"; continue ;;
          -*) continue ;;
        esac
      fi
      if [[ "$_early_arg" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(rc|alpha|beta)\.(0|[1-9][0-9]*))?$ ]]; then
        _early_qa="${REPO_ROOT}/.wt-meta/release-qa/${_early_arg}"
        if [[ ! -L "${REPO_ROOT}/.wt-meta" && ! -L "${REPO_ROOT}/.wt-meta/release-qa" && ! -L "$_early_qa" && ! -L "${_early_qa}/publish-plan.json" ]]; then
          rm -f "${_early_qa}/publish-plan.json" 2>/dev/null || true
        fi
        break
      fi
    done
    ;;
esac

if [[ "${LPR_STRICT_PATH:-0}" != "1" ]]; then
  for extra_bin in \
    "$HOME/.local/bin" \
    "/opt/homebrew/bin" \
    "/usr/local/bin" \
    "$HOME/.bun/bin" \
    "$HOME/.npm-global/bin" \
    "$HOME/Library/pnpm" \
    "$HOME/.local/share/pnpm" \
    "$HOME/.cargo/bin"; do
    if [[ -d "$extra_bin" ]] && [[ ":${PATH}:" != *":${extra_bin}:"* ]]; then
      PATH="${PATH}:${extra_bin}"
    fi
  done
  if [[ -d "$HOME/.nvm/versions/node" ]]; then
    NVM_LATEST_BIN="$(ls -1d "$HOME/.nvm/versions/node/"*/bin 2>/dev/null | tail -n 1 || true)"
    if [[ -n "$NVM_LATEST_BIN" ]] && [[ ":${PATH}:" != *":${NVM_LATEST_BIN}:"* ]]; then
      PATH="${PATH}:${NVM_LATEST_BIN}"
    fi
  fi
  export PATH
fi

if [[ -L ".wt-meta" ]] || [[ -L ".wt-meta/env.sh" ]]; then
  echo "WARNING: 跳过符号链接环境文件 .wt-meta/env.sh（安全防逃逸策略禁止软链接）。" >&2
elif [[ -f ".wt-meta/env.sh" ]]; then
  # shellcheck disable=SC1091
  source ".wt-meta/env.sh"
fi

ensure_safe_state_path() {
  local sp="$1"
  local base_stop="${2:-$REPO_ROOT}"
  local cur="$sp"
  [[ "$cur" != /* ]] && cur="${base_stop}/${cur#./}"
  while [[ -n "$cur" && "$cur" != "/" && "$cur" != "." ]]; do
    if [[ -L "$cur" ]]; then
      echo "ERROR: 拒绝访问包含符号链接的状态路径: ${sp} (发现软链接组件: ${cur})" >&2
      exit 1
    fi
    [[ "$cur" == "$base_stop" ]] && break
    cur="$(dirname "$cur")"
  done
}

safe_source_state_file() {
  local sf="$1"
  ensure_safe_state_path "$sf"
  # shellcheck disable=SC1090
  source "$sf"
}

# Initializer Agent 在阶段 1 填入全量测试 + 生产级打包命令
DEFAULT_RELEASE_BUILD_CMD="go vet ./internal/... ./cmd/... && go test -race -p 1 ./internal/... ./cmd/... && make build"
# 发版二进制资产发布方策略（热升级时由 yh-wf.py 无损保留）：
# 可选值: external-deploy（独立部署仓签发分发）| ci-workflow（本仓 Tag CI 分发）| source-only（纯源码无附件）| local-explicit（显式授权本机上传）| ""（安全默认禁用本机上传）
DEFAULT_RELEASE_ASSET_PUBLISHER=""
DEFAULT_PEER_CMD=""

validate_release_asset_publisher() {
  local raw="$1"
  case "$raw" in
    ""|external-deploy|ci-workflow|local-explicit|source-only) return 0 ;;
    *)
      echo "ERROR: 无效的发版资产发布方策略 '${raw}'（仅允许 external-deploy | ci-workflow | local-explicit | source-only，留空为安全默认禁用本地上传）！" >&2
      return 1
      ;;
  esac
}

detect_trunk_ref() {
  local sym trunk
  sym="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [[ -n "$sym" ]] && git show-ref --verify --quiet "refs/remotes/${sym}"; then
    echo "$sym"
    return 0
  fi
  for trunk in main master; do
    if git show-ref --verify --quiet "refs/remotes/origin/${trunk}"; then
      echo "origin/${trunk}"
      return 0
    elif git show-ref --verify --quiet "refs/heads/${trunk}"; then
      echo "$trunk"
      return 0
    fi
  done
  echo "HEAD"
}

detect_host_generator() {
  if [[ -n "${GENERATOR_FAMILY:-}" ]]; then
    local gf_norm
    gf_norm="$(printf '%s' "$GENERATOR_FAMILY" | tr '[:upper:]' '[:lower:]')"
    case "$gf_norm" in
      agy|antigravity)                echo "agy"; return 0 ;;
      claude|claude-code|claude_code) echo "claude"; return 0 ;;
      codex)                          echo "codex"; return 0 ;;
      opencode)                       echo "opencode"; return 0 ;;
      gemin[i])                       echo "agy"; return 0 ;;
      *)
        echo "WARNING: 未识别的 GENERATOR_FAMILY='${GENERATOR_FAMILY}'，继续检测宿主环境变量..." >&2
        ;;
    esac
  fi
  if [[ -n "${CODEX_SANDBOX:-}${CODEX_THREAD_ID:-}${CODEX_CI:-}" ]]; then
    echo "codex"
  elif [[ -n "${CLAUDECODE:-}${CLAUDE_CODE_ENTRYPOINT:-}" ]]; then
    echo "claude"
  elif [[ -n "${ANTIGRAVITY_CLI:-}${ANTIGRAVITY_AGENT:-}" ]]; then
    echo "agy"
  elif [[ -n "${OPENCODE_PID:-}${OPENCODE:-}" ]]; then
    echo "opencode"
  else
    echo "unknown"
  fi
}

is_supported_peer_cli() {
  case "$1" in
    agy|claude|codex|opencode) return 0 ;;
    *) return 1 ;;
  esac
}

is_supported_peer_effort() {
  case "$1" in
    minimal|low|medium|high|xhigh|max) return 0 ;;
    *) return 1 ;;
  esac
}

PEER_ALL_KEYS=(
  PEER_REVIEW_MODE PEER_AGENT PEER_FOR_AGY PEER_FOR_CLAUDE PEER_FOR_CODEX PEER_FOR_OPENCODE
  PEER_FALLBACK_ORDER PEER_STRICT PEER_EFFORT PEER_EFFORT_FAST PEER_EFFORT_STANDARD PEER_EFFORT_DEEP
  PEER_MODEL PEER_AGY_MODEL PEER_AGY_FAST_MODEL PEER_AGY_DEEP_MODEL
  PEER_CLAUDE_MODEL PEER_CLAUDE_FAST_MODEL PEER_CLAUDE_DEEP_MODEL
  PEER_CODEX_MODEL PEER_CODEX_FAST_MODEL PEER_CODEX_DEEP_MODEL
  PEER_OPENCODE_MODEL PEER_OPENCODE_FAST_MODEL PEER_OPENCODE_DEEP_MODEL PEER_OPENCODE_EFFORT_VARIANT
)

record_initial_env_peer_sources() {
  local k is_nonempty
  for k in "${PEER_ALL_KEYS[@]}"; do
    is_nonempty=""
    eval "is_nonempty=\${${k}:+x}"
    if [[ -n "$is_nonempty" ]]; then
      printf -v "PEER_SRC_${k}" '%s' "1"
    fi
  done
}

load_reviewer_config_from() {
  local conf_path="$1"
  local layer_id="$2"
  local conf_dir
  conf_dir="$(dirname "$conf_path")"
  if [[ -L "$conf_path" ]] || [[ -L "$conf_dir" ]]; then
    echo "WARNING: 跳过符号链接评审配置路径 ${conf_path}（安全防逃逸策略要求常规目录与常规文件，请勿使用软链接）。" >&2
    return 0
  fi
  [[ -f "$conf_path" ]] || return 0
  local parsed_lines line cfg_key cfg_val cur_src
  parsed_lines="$(awk '
    function trim(s) {
      sub(/^[ \t\r]+/, "", s)
      sub(/[ \t\r]+$/, "", s)
      return s
    }
    {
      raw = $0
      sub(/\r$/, "", raw)
      s = trim(raw)
      if (s == "" || substr(s, 1, 1) == "#") next
      if (substr(s, 1, 7) == "export " || substr(s, 1, 7) == "export\t") {
        s = trim(substr(s, 8))
      }
      eq = index(s, "=")
      if (eq <= 1) next
      k = trim(substr(s, 1, eq - 1))
      if (k !~ /^PEER_(REVIEW_MODE|AGENT|STRICT|FALLBACK_ORDER|FOR_(AGY|CLAUDE|CODEX|OPENCODE)|MODEL|EFFORT|EFFORT_(FAST|STANDARD|DEEP)|(AGY|CLAUDE|CODEX|OPENCODE)_(MODEL|FAST_MODEL|DEEP_MODEL)|OPENCODE_EFFORT_VARIANT)$/) {
        next
      }
      v = trim(substr(s, eq + 1))
      q1 = substr(v, 1, 1)
      if (q1 == "\"" || q1 == "\047") {
        endq = 0
        for (i = 2; i <= length(v); i++) {
          ch = substr(v, i, 1)
          if (ch == "\\" && q1 == "\"" && i < length(v)) {
            i++
            continue
          }
          if (ch == q1) {
            endq = i
            break
          }
        }
        if (endq == 0) next
        rest = trim(substr(v, endq + 1))
        if (rest != "" && substr(rest, 1, 1) != "#") next
        v = substr(v, 2, endq - 2)
      } else {
        if (substr(v, 1, 1) == "#") {
          v = ""
        } else {
          sub(/[ \t]+#.*$/, "", v)
          v = trim(v)
        }
      }
      if (k == "PEER_FALLBACK_ORDER") gsub(/[ \t]+/, "", v)
      if (v ~ /[\$\140;|&<>()\\]/ || v ~ /[[:cntrl:]]/) next
      if (v !~ /^[A-Za-z0-9_.\/:@#+,=-]*$/) next
      print k "=" v
    }
  ' "$conf_path")"
  while IFS= read -r line; do
    [[ -n "$line" ]] || continue
    cfg_key="${line%%=*}"
    cfg_val="${line#*=}"
    cur_src=""
    eval "cur_src=\${PEER_SRC_${cfg_key}:-}"
    if [[ -z "$cur_src" ]] || [[ "$cur_src" == "$layer_id" ]]; then
      if [[ -n "$cfg_val" ]]; then
        printf -v "$cfg_key" '%s' "$cfg_val"
        printf -v "PEER_SRC_${cfg_key}" '%s' "$layer_id"
      elif [[ "$cur_src" == "$layer_id" ]]; then
        printf -v "$cfg_key" '%s' ""
        printf -v "PEER_SRC_${cfg_key}" '%s' ""
      fi
    fi
  done <<< "$parsed_lines"
}

resolve_primary_worktree_root() {
  { GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.quotepath=false worktree list --porcelain 2>/dev/null || true; } | awk '
    /^worktree / && !seen { wt = substr($0, 10); seen = 1; next }
    seen && /^bare$/ { wt = ""; exit }
    seen && /^$/ { exit }
    END { if (wt != "") print wt }
  '
}

load_reviewer_config() {
  local global_cfg_root="${XDG_CONFIG_HOME:-$HOME/.config}"
  local primary_wt_root=""
  load_reviewer_config_from "${REPO_ROOT}/.wt-meta/reviewer.env" "2"
  primary_wt_root="$(resolve_primary_worktree_root || true)"
  if [[ -n "$primary_wt_root" ]] && [[ ! -L "$primary_wt_root" ]] && [[ -d "$primary_wt_root" ]] && ! [[ "$primary_wt_root" -ef "$REPO_ROOT" ]]; then
    load_reviewer_config_from "${primary_wt_root}/.wt-meta/reviewer.env" "3"
  fi
  load_reviewer_config_from "${global_cfg_root}/yh-workflow/reviewer.env" "4"
}

if [[ -z "${PEER_REVIEW_MODE:-}" ]] && [[ "${ALLOW_SELF_REVIEW:-0}" == "1" ]]; then
  PEER_REVIEW_MODE="self"
fi
record_initial_env_peer_sources
load_reviewer_config

resolve_layered_nonempty_key() {
  local layer k src val
  for layer in 1 2 3 4; do
    for k in "$@"; do
      [[ -n "$k" ]] || continue
      src=""
      val=""
      eval "src=\${PEER_SRC_${k}:-}"
      if [[ "$src" == "$layer" ]]; then
        eval "val=\${${k}:-}"
        if [[ -n "$val" ]]; then
          echo "$val"
          return 0
        fi
      fi
    done
  done
  echo ""
  return 0
}

resolve_peer_review_mode() {
  local raw_mode="${PEER_REVIEW_MODE:-}"
  if [[ -z "$raw_mode" ]]; then
    echo "self"
    return 0
  fi
  case "$raw_mode" in
    self|cross)
      echo "$raw_mode"
      return 0
      ;;
    off|none|disable|disabled|false|0)
      echo "ERROR: PEER_REVIEW_MODE='${raw_mode}' 已明确禁用！发版多模态裁判不支持关闭（off），仅支持 'self'（默认，同端无状态独立验图）与 'cross'（跨家族异构验图）。" >&2
      return 1
      ;;
    *)
      echo "ERROR: 无效的 PEER_REVIEW_MODE='${raw_mode}'！仅支持 'self'（默认）或 'cross'。" >&2
      return 1
      ;;
  esac
}

validate_reviewer_settings() {
  resolve_peer_review_mode >/dev/null || return 1
  local var_name var_val tok valid_fb_cnt=0
  for var_name in PEER_AGENT PEER_FOR_AGY PEER_FOR_CLAUDE PEER_FOR_CODEX PEER_FOR_OPENCODE; do
    var_val=""
    eval "var_val=\${${var_name}:-}"
    if [[ -n "$var_val" ]] && ! is_supported_peer_cli "$var_val"; then
      echo "ERROR: ${var_name}='${var_val}' 不受支持！可用验图 CLI 仅限: agy / claude / codex / opencode。" >&2
      return 1
    fi
  done
  for var_name in PEER_EFFORT PEER_EFFORT_FAST PEER_EFFORT_STANDARD PEER_EFFORT_DEEP; do
    var_val=""
    eval "var_val=\${${var_name}:-}"
    if [[ -n "$var_val" ]] && ! is_supported_peer_effort "$var_val"; then
      echo "ERROR: ${var_name}='${var_val}' 不受支持！可用推理强度 (effort) 仅限: minimal / low / medium / high / xhigh / max。" >&2
      return 1
    fi
  done
  if [[ -n "${PEER_FALLBACK_ORDER:-}" ]]; then
    local -a fb_check=()
    IFS=',' read -r -a fb_check <<< "$PEER_FALLBACK_ORDER"
    for tok in "${fb_check[@]+"${fb_check[@]}"}"; do
      tok="${tok// /}"
      [[ -z "$tok" ]] && continue
      if ! is_supported_peer_cli "$tok"; then
        echo "ERROR: PEER_FALLBACK_ORDER 包含不支持的 CLI '${tok}'（仅限 agy,claude,codex,opencode）。" >&2
        return 1
      fi
      valid_fb_cnt=$(( valid_fb_cnt + 1 ))
    done
    if (( valid_fb_cnt == 0 )); then
      echo "ERROR: PEER_FALLBACK_ORDER 不能为空列表（示例: claude,codex,agy,opencode）。" >&2
      return 1
    fi
  fi
  return 0
}

resolve_profile_raw_effort() {
  local profile="${1:-STANDARD}"
  local prof_key="PEER_EFFORT_STANDARD" def_eff="high" picked=""
  case "$profile" in
    FAST) prof_key="PEER_EFFORT_FAST"; def_eff="medium" ;;
    DEEP) prof_key="PEER_EFFORT_DEEP"; def_eff="xhigh" ;;
  esac
  picked="$(resolve_layered_nonempty_key "$prof_key" "PEER_EFFORT")"
  echo "${picked:-$def_eff}"
}

map_effort_for_cli() {
  local cli="$1"
  local raw_eff="$2"
  case "$cli" in
    agy|claude)
      [[ "$raw_eff" == "minimal" ]] && echo "low" || echo "$raw_eff"
      ;;
    codex)
      [[ "$raw_eff" == "max" ]] && echo "xhigh" || echo "$raw_eff"
      ;;
    opencode)
      case "$raw_eff" in
        minimal) echo "low" ;;
        xhigh)   echo "high" ;;
        *)       echo "$raw_eff" ;;
      esac
      ;;
    *)
      echo "$raw_eff"
      ;;
  esac
}

resolve_model_for_cli() {
  local cli="$1"
  local profile="${2:-STANDARD}"
  local cli_upper="" prof_key=""
  case "$cli" in
    agy)      cli_upper="AGY" ;;
    claude)   cli_upper="CLAUDE" ;;
    codex)    cli_upper="CODEX" ;;
    opencode) cli_upper="OPENCODE" ;;
    *)        echo ""; return 0 ;;
  esac
  if [[ "$profile" == "FAST" ]]; then
    prof_key="PEER_${cli_upper}_FAST_MODEL"
  elif [[ "$profile" == "DEEP" ]]; then
    prof_key="PEER_${cli_upper}_DEEP_MODEL"
  fi
  if [[ -n "$prof_key" ]]; then
    resolve_layered_nonempty_key "$prof_key" "PEER_${cli_upper}_MODEL" "PEER_MODEL"
  else
    resolve_layered_nonempty_key "PEER_${cli_upper}_MODEL" "PEER_MODEL"
  fi
}

format_effective_effort_for_banner() {
  local cli="$1"
  local mdl="$2"
  local eff="$3"
  case "$cli" in
    agy)
      if [[ -n "$mdl" ]] && ! agy_supports_effort_flag "$mdl"; then
        echo "model-baked"
      else
        echo "$eff"
      fi
      ;;
    opencode)
      if [[ -z "$mdl" || "$mdl" == *"#"* || "${PEER_OPENCODE_EFFORT_VARIANT:-1}" == "0" ]]; then
        echo "cli-default"
      else
        echo "$eff"
      fi
      ;;
    *)
      echo "$eff"
      ;;
  esac
}

infer_model_vendor_family() {
  local m
  m="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
  case "$m" in
    "") echo "unknown" ;;
    *anthropic*|*claude*|*opus*|*sonnet*|*haiku*|*fable*) echo "anthropic" ;;
    *openai*|*gpt*|*codex*|*chatgpt*|o[1-9]*|*[/.:]o[1-9]*) echo "openai" ;;
    *gemin[i]*|*gemma*|google/*|*/google/*) echo "google" ;;
    *deepseek*) echo "deepseek" ;;
    *qwen*|*qwq*) echo "qwen" ;;
    *zhipu*|*chatglm*|glm*|*[/.:-]glm*) echo "glm" ;;
    *moonshot*|*kimi*) echo "moonshot" ;;
    *xai*|*grok*) echo "xai" ;;
    *llama*|meta/*|*/meta/*|*meta.llama*) echo "meta" ;;
    *mistral*|*codestral*|*pixtral*|*ministral*) echo "mistral" ;;
    *) echo "unknown" ;;
  esac
}

detect_host_vendor_family() {
  local host_cli="$1"
  if [[ -n "${GENERATOR_MODEL:-}" ]]; then
    infer_model_vendor_family "$GENERATOR_MODEL"
    return 0
  fi
  local gf_lc
  gf_lc="$(printf '%s' "${GENERATOR_FAMILY:-}" | tr '[:upper:]' '[:lower:]')"
  case "$gf_lc" in
    gemin[i]|google) echo "google"; return 0 ;;
  esac
  case "$host_cli" in
    claude) echo "anthropic" ;;
    codex)  echo "openai" ;;
    *)      echo "unknown" ;;
  esac
}

resolve_cli_vendor_family() {
  local cli="$1"
  local profile="${2:-STANDARD}"
  local mdl
  mdl="$(resolve_model_for_cli "$cli" "$profile")"
  if [[ -n "$mdl" ]]; then
    infer_model_vendor_family "$mdl"
    return 0
  fi
  case "$cli" in
    claude) echo "anthropic" ;;
    codex)  echo "openai" ;;
    *)      echo "unknown" ;;
  esac
}

extract_inline_cmd_model() {
  local raw_cmd="$1"
  local prev_flag="" tok
  for tok in $raw_cmd; do
    tok="${tok#\"}"
    tok="${tok%\"}"
    tok="${tok#\'}"
    tok="${tok%\'}"
    if [[ -n "$prev_flag" ]]; then
      echo "$tok"
      return 0
    fi
    case "$tok" in
      --model|-m) prev_flag="1" ;;
      --model=*)  tok="${tok#--model=}"; tok="${tok#\"}"; tok="${tok%\"}"; tok="${tok#\'}"; tok="${tok%\'}"; echo "$tok"; return 0 ;;
      -m=*)       tok="${tok#-m=}"; tok="${tok#\"}"; tok="${tok%\"}"; tok="${tok#\'}"; tok="${tok%\'}"; echo "$tok"; return 0 ;;
    esac
  done
  echo ""
}

snapshot_worktree_fingerprint() {
  local allowed_out="${1:-}"
  local -a safe_git=(git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false)
  local -a raw_git=(git -c core.fsmonitor=false -c core.quotepath=false)
  local grel gp gcommon gcommon_hooks ghooks ghooks_cfg hslot htag hdir hmode cfg_entry cfg_key cfg_esc wti_line wti_p rcfg_primary rcfg_global_root rcfg_dir rcfg_path
  {
    GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" rev-parse HEAD 2>/dev/null || echo "NO_HEAD"
    { GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" status --porcelain --untracked-files=normal 2>/dev/null || true; } | awk 'substr($0, 4) !~ /^\.wt-meta(\/|$)/ {print}'
    { GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" diff --binary --no-ext-diff --no-textconv 2>/dev/null || true; } | cksum
    { GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" diff --cached --binary --no-ext-diff --no-textconv 2>/dev/null || true; } | cksum
    gp="$(GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" rev-parse --git-path config 2>/dev/null || true)"
    if [[ -n "$gp" ]]; then
      if [[ -L "$gp" ]]; then
        printf 'GL:config->%s\n' "$(readlink "$gp" 2>/dev/null || true)"
      elif [[ -f "$gp" ]]; then
        if GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" config --file "$gp" --null --list >/dev/null 2>&1; then
          printf 'GCFG:'
          {
            { GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" config --file "$gp" --null --list 2>/dev/null || true; } | while IFS= read -r -d '' cfg_entry; do
              cfg_key="${cfg_entry%%$'\n'*}"
              case "$cfg_key" in
                branch.*|remote.*.gh-resolved|worktrunk.*) continue ;;
              esac
              cfg_esc="${cfg_entry//\\/\\\\}"
              cfg_esc="${cfg_esc//$'\n'/\\n}"
              cfg_esc="${cfg_esc//$'\r'/\\r}"
              printf 'GC:%s\n' "$cfg_esc"
            done || true
          } | cksum
        else
          printf 'GCFG_ERR:'
          cksum "$gp" 2>/dev/null || printf 'GUNREADABLE:config\n'
        fi
      fi
    fi
    for grel in config.worktree HEAD info/attributes info/exclude; do
      gp="$(GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" rev-parse --git-path "$grel" 2>/dev/null || true)"
      [[ -n "$gp" ]] || continue
      if [[ -L "$gp" ]]; then
        printf 'GL:%s->%s\n' "$grel" "$(readlink "$gp" 2>/dev/null || true)"
      elif [[ -f "$gp" ]]; then
        cksum "$gp" 2>/dev/null || printf 'GUNREADABLE:%s\n' "$grel"
      fi
    done
    gcommon="$(GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" rev-parse --git-common-dir 2>/dev/null || true)"
    if [[ -n "$gcommon" && "$gcommon" != /* ]]; then
      gcommon="${REPO_ROOT}/${gcommon}"
    fi
    gcommon_hooks="${gcommon:+${gcommon%/}/hooks}"
    ghooks_cfg="$(GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" config --get core.hooksPath 2>/dev/null || true)"
    ghooks=""
    if [[ -n "$ghooks_cfg" ]]; then
      ghooks="$(GIT_CONFIG_NOSYSTEM=1 "${raw_git[@]}" config --path --get core.hooksPath 2>/dev/null || printf '%s' "$ghooks_cfg")"
      if [[ -n "$ghooks" && "$ghooks" != /* ]]; then
        ghooks="${REPO_ROOT}/${ghooks}"
      fi
    fi
    printf 'GHCFG:%s\n' "$ghooks_cfg"
    for hslot in "DEFAULT:${gcommon_hooks}" "ACTIVE:${ghooks}"; do
      htag="${hslot%%:*}"
      hdir="${hslot#*:}"
      [[ -n "$hdir" ]] || continue
      if [[ "$htag" == "ACTIVE" && -n "$gcommon_hooks" ]]; then
        if [[ "$hdir" == "$gcommon_hooks" ]] || { [[ ! -L "$hdir" && ! -L "$gcommon_hooks" && -e "$hdir" && -e "$gcommon_hooks" && "$hdir" -ef "$gcommon_hooks" ]]; }; then
          continue
        fi
      fi
      if [[ -L "$hdir" ]]; then
        printf 'GHL:%s->%s\n' "$htag" "$(readlink "$hdir" 2>/dev/null || true)"
      elif [[ -d "$hdir" ]]; then
        {
          { find "$hdir" -maxdepth 3 \( -type f -o -type l -o -type d \) -print0 2>/dev/null || true; } | while IFS= read -r -d '' hf; do
            if [[ -L "$hf" ]]; then
              printf 'HL:%s:%s->%s\n' "$htag" "${hf#"$hdir"}" "$(readlink "$hf" 2>/dev/null || true)"
            elif [[ -d "$hf" ]]; then
              printf 'HD:%s:%s\n' "$htag" "${hf#"$hdir"}"
            else
              [[ -x "$hf" ]] && hmode="x" || hmode="-"
              printf 'HF:%s:%s:%s:' "$htag" "$hmode" "${hf#"$hdir"}"
              cksum "$hf" 2>/dev/null || printf 'HUNREADABLE\n'
            fi
          done || true
        } | LC_ALL=C sort
      elif [[ -e "$hdir" ]]; then
        printf 'GHE:%s\n' "$htag"
      fi
    done
    {
      { GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" ls-files -o --exclude-standard -z 2>/dev/null || true; } | while IFS= read -r -d '' uf; do
        if [[ -L "$uf" ]]; then
          printf 'L:%s->%s\n' "$uf" "$(readlink "$uf" 2>/dev/null || true)"
          continue
        fi
        [[ -n "$allowed_out" && "$uf" -ef "$allowed_out" ]] && continue
        if [[ -f "$uf" ]]; then
          cksum "$uf" 2>/dev/null || printf 'UNREADABLE:%s\n' "$uf"
        fi
      done || true
    } | LC_ALL=C sort
    {
      { GIT_CONFIG_NOSYSTEM=1 "${safe_git[@]}" ls-files -o -i --exclude-standard --directory -z 2>/dev/null || true; } | while IFS= read -r -d '' igf; do
        case "$igf" in
          .wt-meta|.wt-meta/*) continue ;;
        esac
        if [[ -L "${igf%/}" ]]; then
          printf 'IL:%s->%s\n' "$igf" "$(readlink "${igf%/}" 2>/dev/null || true)"
        elif [[ -f "$igf" ]]; then
          [[ -n "$allowed_out" && "$igf" -ef "$allowed_out" ]] && continue
          cksum "$igf" 2>/dev/null || printf 'IUNREADABLE:%s\n' "$igf"
        else
          printf 'ID:%s\n' "$igf"
        fi
      done || true
    } | LC_ALL=C sort
    if [[ -f "${REPO_ROOT}/.worktreeinclude" && ! -L "${REPO_ROOT}/.worktreeinclude" ]]; then
      while IFS= read -r wti_line || [[ -n "$wti_line" ]]; do
        wti_line="${wti_line%$'\r'}"
        [[ -z "$wti_line" || "$wti_line" == "#"* || "$wti_line" == *".."* ]] && continue
        wti_p="${REPO_ROOT}/${wti_line}"
        if [[ -L "$wti_p" ]]; then
          printf 'WL:%s->%s\n' "$wti_line" "$(readlink "$wti_p" 2>/dev/null || true)"
        elif [[ -f "$wti_p" ]]; then
          [[ -n "$allowed_out" && "$wti_p" -ef "$allowed_out" ]] && continue
          cksum "$wti_p" 2>/dev/null || printf 'WUNREADABLE:%s\n' "$wti_line"
        fi
      done < "${REPO_ROOT}/.worktreeinclude"
    fi
    if [[ -L "${REPO_ROOT}/.wt-meta" ]]; then
      printf 'L:.wt-meta->%s\n' "$(readlink "${REPO_ROOT}/.wt-meta" 2>/dev/null || true)"
    elif [[ -d "${REPO_ROOT}/.wt-meta" ]]; then
      {
        { find "${REPO_ROOT}/.wt-meta" \( -path '*/.wt-meta/release-qa/*/isolated-home' -o -path '*/.wt-meta/release-qa/*/staged-app' \) -prune -o \( -type f -o -type l -o -type d \) -print0 2>/dev/null || true; } | while IFS= read -r -d '' mf; do
          if [[ -L "$mf" ]]; then
            printf 'L:%s->%s\n' "$mf" "$(readlink "$mf" 2>/dev/null || true)"
            continue
          fi
          if [[ -d "$mf" ]]; then
            printf 'D:%s\n' "$mf"
            continue
          fi
          [[ -n "$allowed_out" && "$mf" -ef "$allowed_out" ]] && continue
          cksum "$mf" 2>/dev/null || printf 'UNREADABLE:%s\n' "$mf"
        done || true
      } | LC_ALL=C sort
    fi
    rcfg_primary="$(resolve_primary_worktree_root || true)"
    if [[ -n "$rcfg_primary" ]]; then
      if [[ -L "$rcfg_primary" ]]; then
        printf 'RCFG_PROOTL:%s\n' "$(readlink "$rcfg_primary" 2>/dev/null || true)"
      elif [[ -d "$rcfg_primary" ]] && ! [[ "$rcfg_primary" -ef "$REPO_ROOT" ]]; then
        rcfg_dir="${rcfg_primary}/.wt-meta"
        rcfg_path="${rcfg_dir}/reviewer.env"
        if [[ -L "$rcfg_dir" ]]; then
          printf 'RCFG_DIRL:L3->%s\n' "$(readlink "$rcfg_dir" 2>/dev/null || true)"
        elif [[ -L "$rcfg_path" ]]; then
          printf 'RCFG_FILEL:L3->%s\n' "$(readlink "$rcfg_path" 2>/dev/null || true)"
        elif [[ -f "$rcfg_path" ]]; then
          printf 'RCFG_F:L3:'
          cksum "$rcfg_path" 2>/dev/null || printf 'RCFG_UNREADABLE\n'
        elif [[ -e "$rcfg_path" ]]; then
          printf 'RCFG_OTHER:L3\n'
        else
          printf 'RCFG_ABSENT:L3\n'
        fi
      fi
    fi
    rcfg_global_root="${XDG_CONFIG_HOME:-$HOME/.config}"
    rcfg_dir="${rcfg_global_root}/yh-workflow"
    rcfg_path="${rcfg_dir}/reviewer.env"
    if [[ -L "$rcfg_global_root" ]]; then
      printf 'RCFG_GROOTL:%s\n' "$(readlink "$rcfg_global_root" 2>/dev/null || true)"
    fi
    if [[ -L "$rcfg_dir" ]]; then
      printf 'RCFG_DIRL:L4->%s\n' "$(readlink "$rcfg_dir" 2>/dev/null || true)"
    elif [[ -L "$rcfg_path" ]]; then
      printf 'RCFG_FILEL:L4->%s\n' "$(readlink "$rcfg_path" 2>/dev/null || true)"
    elif [[ -f "$rcfg_path" ]]; then
      printf 'RCFG_F:L4:'
      cksum "$rcfg_path" 2>/dev/null || printf 'RCFG_UNREADABLE\n'
    elif [[ -e "$rcfg_path" ]]; then
      printf 'RCFG_OTHER:L4\n'
    else
      printf 'RCFG_ABSENT:L4\n'
    fi
  } | cksum | awk '{print $1 ":" $2}'
}

select_peer_cli_candidate() {
  local mode="$1"
  local host_gen="$2"
  local non_fatal="${3:-0}"
  local profile="${4:-STANDARD}"
  local strict="${PEER_STRICT:-0}"
  local order_csv="${PEER_FALLBACK_ORDER:-claude,codex,agy,opencode}"
  local pref="" host_upper="" cand host_vendor cand_vendor cand_mdl
  local -a fb_arr=()
  IFS=',' read -r -a fb_arr <<< "$order_csv"

  if [[ "$mode" == "self" ]]; then
    if [[ -n "${PEER_AGENT:-}" ]]; then
      if command -v "$PEER_AGENT" >/dev/null 2>&1; then
        echo "$PEER_AGENT"
        return 0
      elif [[ "$strict" == "1" ]]; then
        [[ "$non_fatal" == "1" ]] && { echo "none-in-PATH"; return 0; }
        echo "ERROR: PEER_STRICT=1 且显式指定的 PEER_AGENT='${PEER_AGENT}' 未在 PATH 中安装！" >&2
        return 2
      else
        [[ "$non_fatal" != "1" ]] && echo "WARNING: 指定的 PEER_AGENT='${PEER_AGENT}' 未安装，按 PEER_FALLBACK_ORDER 自动回退..." >&2
      fi
    elif is_supported_peer_cli "$host_gen" && command -v "$host_gen" >/dev/null 2>&1; then
      echo "$host_gen"
      return 0
    fi

    for cand in "${fb_arr[@]+"${fb_arr[@]}"}"; do
      cand="${cand// /}"
      [[ -z "$cand" ]] && continue
      if command -v "$cand" >/dev/null 2>&1; then
        echo "$cand"
        return 0
      fi
    done

    [[ "$non_fatal" == "1" ]] && { echo "none-in-PATH"; return 0; }
    echo "ERROR: 未在 PATH 中找到任何可用验图 CLI（支持: agy / claude / codex / opencode）！请至少安装其中一个客户端或显式设置 PEER_REVIEW_CMD。" >&2
    return 2
  fi

  # mode == "cross"（严格跨模型家族异构交叉验图: Generator != Judge）
  host_vendor="$(detect_host_vendor_family "$host_gen")"
  local layered_agent=""
  layered_agent="$(resolve_layered_nonempty_key "PEER_AGENT")"
  if [[ "$host_gen" == "unknown" ]] && [[ -z "$layered_agent" ]]; then
    [[ "$non_fatal" == "1" ]] && { echo "unknown-host-require-PEER_AGENT"; return 0; }
    echo "ERROR: PEER_REVIEW_MODE=cross 要求异构交叉验图 (Generator != Judge)，但当前终端未暴露宿主环境变量 (host=unknown)，无法自动证明异构性！请显式设置异构的 PEER_AGENT / PEER_REVIEW_CMD（或 GENERATOR_FAMILY），或切换为 PEER_REVIEW_MODE=self。" >&2
    return 2
  fi

  case "$host_gen" in
    agy)      host_upper="AGY" ;;
    claude)   host_upper="CLAUDE" ;;
    codex)    host_upper="CODEX" ;;
    opencode) host_upper="OPENCODE" ;;
  esac
  if [[ -n "$host_upper" ]]; then
    pref="$(resolve_layered_nonempty_key "PEER_FOR_${host_upper}" "PEER_AGENT")"
  else
    pref="$layered_agent"
  fi
  if [[ -n "$pref" ]] && [[ "$host_gen" != "unknown" ]] && [[ "$pref" == "$host_gen" ]]; then
    [[ "$non_fatal" == "1" ]] && { echo "conflict-same-as-host(${pref})"; return 0; }
    echo "ERROR: PEER_REVIEW_MODE=cross 要求异构交叉验图 (Generator != Judge)，但首选 CLI '${pref}' 与当前编码宿主 (${host_gen}) 同源！请改配异构 CLI 或切换为 PEER_REVIEW_MODE=self。" >&2
    return 2
  fi

  if [[ -n "$pref" ]]; then
    cand_vendor="$(resolve_cli_vendor_family "$pref" "$profile")"
    cand_mdl="$(resolve_model_for_cli "$pref" "$profile")"
    if [[ "$host_vendor" != "unknown" ]] && [[ "$cand_vendor" != "unknown" ]] && [[ "$host_vendor" == "$cand_vendor" ]]; then
      [[ "$non_fatal" == "1" ]] && { echo "conflict-same-vendor-family(${pref}:${cand_vendor})"; return 0; }
      echo "ERROR: PEER_REVIEW_MODE=cross 要求跨模型家族异构验图，但 ${pref} 当前模型 (${cand_mdl:-cli-default}, family=${cand_vendor}) 与宿主 (${host_gen}, family=${host_vendor}) 同属一个模型家族！" >&2
      return 2
    fi
    if command -v "$pref" >/dev/null 2>&1; then
      echo "$pref"
      return 0
    elif [[ "$strict" == "1" ]] || [[ "$host_gen" == "unknown" ]] || [[ "$host_vendor" == "unknown" ]]; then
      [[ "$non_fatal" == "1" ]] && { echo "none-in-PATH"; return 0; }
      echo "ERROR: 指定的异构验图 CLI '${pref}' 未在 PATH 中安装（PEER_STRICT=${strict}, host=${host_gen}），禁止回退至未经异构证明的 CLI！" >&2
      return 2
    else
      [[ "$non_fatal" != "1" ]] && echo "WARNING: 首选异构验图 CLI '${pref}' 未安装，按 PEER_FALLBACK_ORDER 继续寻找异构引擎..." >&2
    fi
  fi

  if [[ "$host_gen" == "unknown" ]] || [[ "$host_vendor" == "unknown" ]]; then
    [[ "$non_fatal" == "1" ]] && { echo "unknown-host-vendor-require-PEER_FOR"; return 0; }
    echo "ERROR: PEER_REVIEW_MODE=cross 下当前宿主 (${host_gen}, vendor=${host_vendor}) 为多模型客户端或未知宿主，无法在自动回退列表中证明跨模型家族异构性！请显式设置 PEER_FOR_AGY / PEER_FOR_OPENCODE / PEER_AGENT（或 GENERATOR_MODEL），或切换为 PEER_REVIEW_MODE=self。" >&2
    return 2
  fi

  for cand in "${fb_arr[@]+"${fb_arr[@]}"}"; do
    cand="${cand// /}"
    [[ -z "$cand" ]] && continue
    [[ "$cand" == "$host_gen" ]] && continue
    cand_vendor="$(resolve_cli_vendor_family "$cand" "$profile")"
    [[ "$cand_vendor" == "unknown" ]] && continue
    [[ "$cand_vendor" == "$host_vendor" ]] && continue
    if command -v "$cand" >/dev/null 2>&1; then
      echo "$cand"
      return 0
    fi
  done

  [[ "$non_fatal" == "1" ]] && { echo "none-heterogeneous-in-PATH"; return 0; }
  echo "ERROR: PEER_REVIEW_MODE=cross 下未找到与当前宿主 (${host_gen}, family=${host_vendor}) 跨模型家族异构的已安装验图 CLI！请安装/配置另一家族模型或切换为 PEER_REVIEW_MODE=self。" >&2
  return 2
}

require_clean_tracked_tree() {
  local dirty
  dirty="$(git -c core.quotepath=false status --porcelain --untracked-files=normal | awk 'substr($0, 4) !~ /^\.wt-meta(\/|$)/ {print}')"
  if [[ -n "$dirty" ]]; then
    echo "ERROR: 当前发版 Worktree 存在未提交改动，请先提交后再执行发版门禁（确保候选快照 SHA 精确可追溯）：" >&2
    echo "$dirty" >&2
    exit 1
  fi
}

require_release_branch() {
  local expected_tag="$1"
  local cur_branch
  cur_branch="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)"
  if [[ "$cur_branch" != "release/${expected_tag}" ]]; then
    echo "ERROR: 严禁在主干或普通分支 (${cur_branch}) 直接执行发版硬化！必须先基于封版快照切入外部瞬态 Worktree: release/${expected_tag}" >&2
    exit 1
  fi
}

ensure_safe_qa_dir() {
  local qdir="$1"
  ensure_safe_state_path "${qdir}/evidence"
  if [[ -d "$qdir" ]]; then
    local qsym
    qsym="$(find "$qdir" -mindepth 1 -maxdepth 1 -type l -print -quit 2>/dev/null || true)"
    if [[ -n "$qsym" ]]; then
      echo "ERROR: 拒绝访问包含符号链接的发版状态目录: ${qdir} (发现软链接条目: ${qsym})" >&2
      exit 1
    fi
  fi
  if [[ -d "${qdir}/evidence" ]]; then
    local esym
    esym="$(find "${qdir}/evidence" -type l -print -quit 2>/dev/null || true)"
    if [[ -n "$esym" ]]; then
      echo "ERROR: 拒绝访问包含符号链接的实机证据目录: ${qdir}/evidence (发现软链接条目: ${esym})" >&2
      exit 1
    fi
  fi
}

validate_tag_and_qa_dir() {
  local raw_tag="$1"
  if [[ ! "$raw_tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(rc|alpha|beta)\.(0|[1-9][0-9]*))?$ ]]; then
    echo "ERROR: 版本标签 '${raw_tag}' 不符合严格 SemVer 规范（示例: v0.1.2 或 v1.2.0-rc.1）！" >&2
    exit 1
  fi
  QA_DIR="${REPO_ROOT}/.wt-meta/release-qa/${raw_tag}"
  ensure_safe_qa_dir "$QA_DIR"
  mkdir -p "${QA_DIR}/evidence"
}

agy_supports_effort_flag() {
  local mdl="${1:-}"
  case "$mdl" in
    *-none|*-minimal|*-low|*-medium|*-high|*-xhigh|*-max|*orchestrator*)
      return 1
      ;;
    *)
      return 0
      ;;
  esac
}

run_agy_with_effort_guard() {
  local mdl="$1"
  local eff="$2"
  local print_body="$3"
  shift 3
  local -a base_args=("$@")
  if ! agy_supports_effort_flag "$mdl" || [[ -z "$eff" ]]; then
    agy "${base_args[@]}" --print="$print_body" </dev/null
    return $?
  fi
  local err_tmp rc=0
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-agy-judge-err.XXXXXX")"
  agy "${base_args[@]}" --effort "$eff" --print="$print_body" </dev/null 2>"$err_tmp" || rc=$?
  if (( rc != 0 )) && grep -Eiq -e 'invalid model selection|--effort.*(not supported|invalid|unknown|allowed choices)|(unknown|invalid|unsupported).*--effort' "$err_tmp" 2>/dev/null; then
    if [[ "$eff" == "xhigh" || "$eff" == "max" ]]; then
      rc=0
      : > "$err_tmp"
      agy "${base_args[@]}" --effort "high" --print="$print_body" </dev/null 2>"$err_tmp" || rc=$?
    fi
    if (( rc != 0 )) && grep -Eiq -e 'invalid model selection|--effort.*(not supported|invalid|unknown|allowed choices)|(unknown|invalid|unsupported).*--effort' "$err_tmp" 2>/dev/null; then
      rm -f "$err_tmp"
      agy "${base_args[@]}" --print="$print_body" </dev/null
      return $?
    fi
  fi
  [[ -s "$err_tmp" ]] && cat "$err_tmp" >&2
  rm -f "$err_tmp"
  return "$rc"
}

run_claude_with_effort_guard() {
  local eff="$1"
  local prompt_file="$2"
  local instruction="$3"
  shift 3
  local -a base_args=("$@")
  if [[ -z "$eff" ]]; then
    env -u CLAUDECODE -u CLAUDE_CODE_EFFORT_LEVEL claude "${base_args[@]}" -- "$instruction" < "$prompt_file"
    return $?
  fi
  local err_tmp rc=0
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-claude-judge-err.XXXXXX")"
  env -u CLAUDECODE -u CLAUDE_CODE_EFFORT_LEVEL claude "${base_args[@]}" --effort "$eff" -- "$instruction" < "$prompt_file" 2>"$err_tmp" || rc=$?
  if (( rc != 0 )) && grep -Eiq -e '--effort.*(not supported|invalid|unknown|allowed choices)|(unknown|invalid|unsupported).*--effort' "$err_tmp" 2>/dev/null; then
    if [[ "$eff" == "xhigh" || "$eff" == "max" ]]; then
      rc=0
      : > "$err_tmp"
      env -u CLAUDECODE -u CLAUDE_CODE_EFFORT_LEVEL claude "${base_args[@]}" --effort "high" -- "$instruction" < "$prompt_file" 2>"$err_tmp" || rc=$?
    fi
    if (( rc != 0 )) && grep -Eiq -e '--effort.*(not supported|invalid|unknown|allowed choices)|(unknown|invalid|unsupported).*--effort' "$err_tmp" 2>/dev/null; then
      rm -f "$err_tmp"
      env -u CLAUDECODE -u CLAUDE_CODE_EFFORT_LEVEL claude "${base_args[@]}" -- "$instruction" < "$prompt_file"
      return $?
    fi
  fi
  [[ -s "$err_tmp" ]] && cat "$err_tmp" >&2
  rm -f "$err_tmp"
  return "$rc"
}

run_codex_with_effort_guard() {
  local eff="$1"
  local prompt_file="$2"
  shift 2
  local -a base_args=("$@")
  if [[ -z "$eff" ]]; then
    codex exec "${base_args[@]}" -- - < "$prompt_file"
    return $?
  fi
  local err_tmp rc=0
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-codex-judge-err.XXXXXX")"
  codex exec "${base_args[@]}" -c "model_reasoning_effort=\"${eff}\"" -- - < "$prompt_file" 2>"$err_tmp" || rc=$?
  if (( rc != 0 )) && grep -Eiq -e 'model_reasoning_effort|reasoning[._-]effort|(unsupported|invalid|unknown)[[:space:]]+(value|variant|effort)|unknown variant' "$err_tmp" 2>/dev/null; then
    if [[ "$eff" == "xhigh" || "$eff" == "max" ]]; then
      rc=0
      : > "$err_tmp"
      codex exec "${base_args[@]}" -c 'model_reasoning_effort="high"' -- - < "$prompt_file" 2>"$err_tmp" || rc=$?
    fi
    if (( rc != 0 )) && grep -Eiq -e 'model_reasoning_effort|reasoning[._-]effort|(unsupported|invalid|unknown)[[:space:]]+(value|variant|effort)|unknown variant' "$err_tmp" 2>/dev/null; then
      rm -f "$err_tmp"
      codex exec "${base_args[@]}" -- - < "$prompt_file"
      return $?
    fi
  fi
  [[ -s "$err_tmp" ]] && cat "$err_tmp" >&2
  rm -f "$err_tmp"
  return "$rc"
}

invoke_qa_judge_family() {
  local family="$1"
  local prompt_file="$2"
  local img_list="$3"
  local resolved_model="${4:-}"
  local mapped_effort="${5:-high}"
  local help_out img_line
  case "$family" in
    agy)
      local prompt_dir prompt_bytes agy_print_arg
      prompt_dir="$(cd "$(dirname "$prompt_file")" && pwd)"
      local -a agy_args=(--sandbox --disable-slash-commands --add-dir "$REPO_ROOT")
      if [[ "$prompt_dir" != "$REPO_ROOT" && "$prompt_dir" != "$REPO_ROOT/"* ]]; then
        agy_args+=(--add-dir "$prompt_dir")
      fi
      [[ -n "$resolved_model" ]] && agy_args+=(--model "$resolved_model")
      prompt_bytes="$(wc -c < "$prompt_file" | tr -d '[:space:]')"
      if [[ "${prompt_bytes:-0}" =~ ^[0-9]+$ ]] && (( prompt_bytes <= 100000 )); then
        agy_print_arg="$(printf '%s

请务必使用只读文件查看工具逐一读取核验上方验收矩阵中列出的本地实机截图（PNG）与遥测证据文件，严禁跳过看图；核验完毕后在最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED。' "$(cat "$prompt_file")")"
      else
        agy_print_arg="你是独立无状态只读多模态发版质量终审官（严禁修改任何文件）。请完整读取本地验收矩阵输入文件 ${prompt_file}，并逐一查看核验其中列出的全部本地实机截图（PNG）与遥测证据文件，最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED。"
      fi
      run_agy_with_effort_guard "$resolved_model" "$mapped_effort" "$agy_print_arg" "${agy_args[@]}"
      ;;
    claude)
      local -a claude_args=(-p)
      [[ -n "$resolved_model" ]] && claude_args+=(--model "$resolved_model")
      help_out="$(env -u CLAUDECODE -u CLAUDE_CODE_EFFORT_LEVEL claude --help 2>&1 || true)"
      [[ "$help_out" == *"--no-session-persistence"* ]] && claude_args+=(--no-session-persistence)
      [[ "$help_out" == *"--disable-slash-commands"* ]] && claude_args+=(--disable-slash-commands)
      [[ "$help_out" == *"--permission-mode"* ]] && claude_args+=(--permission-mode plan)
      [[ "$help_out" == *"--tools"* ]] && claude_args+=(--tools "Read,Glob,Grep")
      [[ "$help_out" == *"--disallowedTools"* ]] && claude_args+=(--disallowedTools "Bash,Edit,Write,NotebookEdit,WebFetch")
      local claude_eff=""
      [[ -n "$mapped_effort" && "$help_out" == *"--effort"* ]] && claude_eff="$mapped_effort"
      if [[ "$help_out" == *"--allowedTools"* ]]; then
        claude_args+=(--allowedTools "Read,Glob,Grep")
        run_claude_with_effort_guard "$claude_eff" "$prompt_file" "请严格审阅标准输入中的发版验收矩阵并读取列出的本地实机截图与回执文件，最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED" "${claude_args[@]}"
      else
        run_claude_with_effort_guard "$claude_eff" "$prompt_file" "请严格审阅标准输入中的发版验收矩阵与证据摘要，最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED" "${claude_args[@]}"
      fi
      ;;
    codex)
      local -a codex_args=(--ephemeral --sandbox read-only)
      [[ -n "$resolved_model" ]] && codex_args+=(-m "$resolved_model")
      help_out="$(codex exec --help 2>&1 || true)"
      if [[ -n "$img_list" ]] && [[ "$help_out" == *"--image"* ]]; then
        while IFS= read -r img_line; do
          [[ -n "$img_line" ]] && codex_args+=(--image "$img_line")
        done <<< "$img_list"
      fi
      run_codex_with_effort_guard "$mapped_effort" "$prompt_file" "${codex_args[@]}"
      ;;
    opencode)
      local -a oc_args=(--archived)
      help_out="$(opencode run --help 2>&1 || true)"
      [[ "$help_out" == *"--agent"* ]] && oc_args+=(--agent plan)
      if [[ -n "$resolved_model" ]]; then
        local oc_model_arg="$resolved_model"
        if [[ "$oc_model_arg" != *"#"* ]] && [[ "${PEER_OPENCODE_EFFORT_VARIANT:-1}" != "0" ]] && [[ -n "$mapped_effort" ]]; then
          oc_model_arg="${oc_model_arg}#${mapped_effort}"
        fi
        oc_args+=(--model "$oc_model_arg")
      fi
      local -a oc_file_args=(--file "$prompt_file")
      if [[ -n "$img_list" ]]; then
        local oc_cnt=0
        while IFS= read -r img_line; do
          if [[ -n "$img_line" ]] && (( oc_cnt < 10 )); then
            oc_file_args+=(--file "$img_line")
            oc_cnt=$(( oc_cnt + 1 ))
          fi
        done <<< "$img_list"
      fi
      opencode run "${oc_args[@]}" "请严格核查附件中的发版实机一图一测验收账本与截图，最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED" "${oc_file_args[@]}" </dev/null
      ;;
    *)
      return 1
      ;;
  esac
}

is_unreplaced_initializer_placeholder() {
  local v="$1"
  [[ "$v" == "<Initializer Agent "* ]] && [[ "$v" == *">" ]] && [[ "${v:1:${#v}-2}" != *"<"* ]] && [[ "${v:1:${#v}-2}" != *">"* ]] && [[ "$v" != *$'\n'* ]]
}

cmd_has_executable_tokens() {
  python3 -c "
import re, sys
dlr, bt = chr(36), chr(96)
redir_re = re.compile(r'^(?:&>>|&>|(?:[0-9]+|\{[A-Za-z_][A-Za-z0-9_]*\})?(?:<<-|<<<|<<|<>|<&|>>|>&|>\||<|>))')
assign_re = re.compile(r'^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\n\r\]]+\])?\+?=')

def fold_cmd(cmd):
    out, q, i, n = [], '', 0, len(cmd)
    while i < n:
        ch = cmd[i]
        if q == \"'\":
            out.append(ch)
            if ch == \"'\":
                q = ''
            i += 1
            continue
        if q == '\"':
            if ch == '\\\\':
                if i + 1 < n and cmd[i + 1] == '\\n':
                    i += 2
                    continue
                if i + 2 < n and cmd[i + 1] == '\\r' and cmd[i + 2] == '\\n':
                    i += 3
                    continue
                if i + 1 < n:
                    out.extend((ch, cmd[i + 1]))
                    i += 2
                    continue
            out.append(ch)
            if ch == '\"':
                q = ''
            i += 1
            continue
        if ch == '\\\\':
            if i + 1 < n and cmd[i + 1] == '\\n':
                i += 2
                continue
            if i + 2 < n and cmd[i + 1] == '\\r' and cmd[i + 2] == '\\n':
                i += 3
                continue
            if i + 1 < n:
                out.extend((ch, cmd[i + 1]))
                i += 2
                continue
        if ch in (\"'\", '\"'):
            q = ch
            out.append(ch)
            i += 1
            continue
        if ch == '#' and (not out or out[-1] in ' \\t\\n\\r;&|()'):
            while i < n and cmd[i] != '\\n':
                i += 1
            continue
        out.append(ch)
        i += 1
    return ''.join(out)

def skip_cmd_subst(s, start_i):
    i, n, depth, q = start_i + 2, len(s), 1, ''
    cs_op, ar_op = dlr + '(', dlr + '(('
    while i < n and depth > 0:
        ch = s[i]
        if q == \"'\":
            if ch == \"'\":
                q = ''
            i += 1
            continue
        if q == '\"':
            if ch == '\\\\' and i + 1 < n:
                i += 2
                continue
            if s.startswith(cs_op, i) and not s.startswith(ar_op, i):
                i = skip_cmd_subst(s, i)
                continue
            if ch == '\"':
                q = ''
            i += 1
            continue
        if ch == '\\\\' and i + 1 < n:
            i += 2
            continue
        if ch in (\"'\", '\"'):
            q = ch
            i += 1
            continue
        if ch == '#' and (i == 0 or s[i - 1] in ' \\t\\n;&|('):
            while i < n and s[i] != '\\n':
                i += 1
            continue
        if s.startswith(cs_op, i) and not s.startswith(ar_op, i):
            i = skip_cmd_subst(s, i)
            continue
        if ch == '(':
            depth += 1
        elif ch == ')':
            depth -= 1
        i += 1
    return i

def find_hds(ln):
    hds, q, ad, i, n = [], '', 0, 0, len(ln)
    while i < n:
        ch = ln[i]
        if q == \"'\":
            if ch == \"'\":
                q = ''
            i += 1
            continue
        if q == '\"':
            if ch == '\\\\' and i + 1 < n:
                i += 2
                continue
            if ch == '\"':
                q = ''
            i += 1
            continue
        if ch == '\\\\' and i + 1 < n:
            i += 2
            continue
        if ch in (\"'\", '\"'):
            q = ch
            i += 1
            continue
        if ch == '#' and (i == 0 or ln[i - 1] in ' \\t;&|()'):
            break
        if ln[i : i + 2] == '((':
            ad += 1
            i += 2
            continue
        if ad > 0 and ln[i : i + 2] == '))':
            ad -= 1
            i += 2
            continue
        if ad == 0 and ln[i : i + 2] == '<<':
            if (i > 0 and ln[i - 1] == '<') or (i + 2 < n and ln[i + 2] == '<'):
                while i < n and ln[i] == '<':
                    i += 1
                continue
            j = i + 2
            st = False
            if j < n and ln[j] == '-':
                st = True
                j += 1
            while j < n and ln[j] in ' \\t':
                j += 1
            dc, dq = [], ''
            while j < n:
                c = ln[j]
                if dq == \"'\":
                    if c == \"'\":
                        dq = ''
                    else:
                        dc.append(c)
                    j += 1
                    continue
                if dq == '\"':
                    if c == '\"':
                        dq = ''
                        j += 1
                        continue
                    if c == '\\\\' and j + 1 < n and ln[j + 1] in ('\"', '\\\\', dlr, bt):
                        dc.append(ln[j + 1])
                        j += 2
                        continue
                    dc.append(c)
                    j += 1
                    continue
                if c in ' \\t\\r;&|()<>':
                    break
                if c in (\"'\", '\"'):
                    dq = c
                    j += 1
                    continue
                if c == '\\\\' and j + 1 < n:
                    dc.append(ln[j + 1])
                    j += 2
                    continue
                dc.append(c)
                j += 1
            if dc and dq == '':
                hds.append((st, ''.join(dc)))
            i = j
            continue
        i += 1
    return hds

def strip_hds(sc):
    kept, q, hq = [], '', []
    for ln in sc.split('\\n'):
        if hq:
            st, hd = hq[0]
            chk = ln.lstrip('\\t') if st else ln
            if chk.rstrip('\\r') == hd:
                hq.pop(0)
            continue
        wq, i, n = bool(q), 0, len(ln)
        while i < n:
            c = ln[i]
            if q == \"'\":
                if c == \"'\":
                    q = ''
                i += 1
                continue
            if q == '\"':
                if c == '\\\\' and i + 1 < n:
                    i += 2
                    continue
                if c == '\"':
                    q = ''
                i += 1
                continue
            if c == '\\\\' and i + 1 < n:
                i += 2
                continue
            if c in (\"'\", '\"'):
                q = c
                i += 1
                continue
            if c == '#' and (i == 0 or ln[i - 1] in ' \\t;&|()'):
                break
            i += 1
        kept.append(ln)
        if not wq and q == '':
            hq.extend(find_hds(ln))
    return '\\n'.join(kept)

def consume_word(s, start_i):
    n, i, chars, had_q = len(s), start_i, [], False
    cs_open, arith_open, param_open, ansi_q = dlr + '(', dlr + '((', dlr + '{', dlr + \"'\"
    while i < n:
        ch = s[i]
        if ch in ' \\t\\r\\n;&|()<>':
            break
        if ch == \"'\":
            had_q = True
            i += 1
            while i < n and s[i] != \"'\":
                chars.append(s[i])
                i += 1
            if i < n:
                i += 1
            continue
        if ch == '\"':
            had_q = True
            i += 1
            while i < n and s[i] != '\"':
                if s[i] == '\\\\' and i + 1 < n:
                    if s[i + 1] in ('\"', '\\\\', dlr, bt):
                        chars.append(s[i + 1])
                    else:
                        chars.extend((s[i], s[i + 1]))
                    i += 2
                    continue
                if s.startswith(cs_open, i) and not s.startswith(arith_open, i):
                    i = skip_cmd_subst(s, i)
                    chars.append('__SUBST__')
                    continue
                chars.append(s[i])
                i += 1
            if i < n:
                i += 1
            continue
        if s.startswith(ansi_q, i):
            had_q = True
            i += 2
            while i < n and s[i] != \"'\":
                if s[i] == '\\\\' and i + 1 < n:
                    chars.append(s[i + 1])
                    i += 2
                    continue
                chars.append(s[i])
                i += 1
            if i < n:
                i += 1
            continue
        if s.startswith(cs_open, i) and not s.startswith(arith_open, i):
            i = skip_cmd_subst(s, i)
            chars.append('__SUBST__')
            continue
        if s.startswith(param_open, i):
            db, j, bq = 1, i + 2, ''
            while j < n and db > 0:
                bc = s[j]
                if bq == \"'\":
                    if bc == \"'\":
                        bq = ''
                    j += 1
                    continue
                if bq == '\"':
                    if bc == '\\\\' and j + 1 < n:
                        j += 2
                        continue
                    if bc == '\"':
                        bq = ''
                    j += 1
                    continue
                if bc == '\\\\' and j + 1 < n:
                    j += 2
                    continue
                if bc in (\"'\", '\"'):
                    bq = bc
                elif bc == '{':
                    db += 1
                elif bc == '}':
                    db -= 1
                j += 1
            chars.append(s[i:j])
            i = j
            continue
        if ch == bt:
            j = i + 1
            while j < n and s[j] != bt:
                if s[j] == '\\\\' and j + 1 < n:
                    j += 2
                    continue
                j += 1
            chars.append('__SUBST__')
            i = j + 1 if j < n else n
            continue
        if ch == '\\\\' and i + 1 < n:
            had_q = True
            chars.append(s[i + 1])
            i += 2
            continue
        chars.append(ch)
        i += 1
    return i, ''.join(chars), had_q

def skip_parens(s, oi):
    i, n, dp, q = oi + 1, len(s), 1, ''
    cs_op, ar_op, aq = dlr + '(', dlr + '((', dlr + \"'\"
    while i < n and dp > 0:
        c = s[i]
        if q == \"'\":
            if c == \"'\":
                q = ''
            i += 1
            continue
        if q == '\"':
            if c == '\\\\' and i + 1 < n:
                i += 2
                continue
            if s.startswith(cs_op, i) and not s.startswith(ar_op, i):
                i = skip_cmd_subst(s, i)
                continue
            if c == '\"':
                q = ''
            i += 1
            continue
        if s.startswith(aq, i):
            i += 2
            while i < n and s[i] != \"'\":
                i += 2 if (s[i] == '\\\\' and i + 1 < n) else 1
            if i < n:
                i += 1
            continue
        if c == '\\\\' and i + 1 < n:
            i += 2
            continue
        if c in (\"'\", '\"'):
            q = c
            i += 1
            continue
        if c == '#' and (i == 0 or s[i - 1] in ' \\t\\r\\n;&|()'):
            while i < n and s[i] != '\\n':
                i += 1
            continue
        if c == '(':
            dp += 1
        elif c == ')':
            dp -= 1
        i += 1
    return i

def skip_func_body(s, pos):
    n, i = len(s), pos
    while i < n:
        while i < n and s[i] in ' \\t\\r\\n':
            i += 1
        if i < n and s[i] == '#':
            while i < n and s[i] != '\\n':
                i += 1
            continue
        break
    if i >= n:
        return None
    if s[i] == '(':
        ei = skip_parens(s, i)
    elif s[i] == '{' and (i + 1 >= n or s[i + 1] in ' \\t\\r\\n;'):
        dp, j = 1, i + 1
        while j < n and dp > 0:
            c = s[j]
            if c in ' \\t\\r\\n;&|':
                j += 1
                continue
            if c == '(':
                j = skip_parens(s, j)
                continue
            if c == ')':
                j += 1
                continue
            if c == '#':
                while j < n and s[j] != '\\n':
                    j += 1
                continue
            mr = redir_re.match(s[j:])
            if mr:
                j += mr.end()
                while j < n and s[j] in ' \\t':
                    j += 1
                if j < n and s[j] not in '\\r\\n;&|()':
                    j, _, _ = consume_word(s, j)
                continue
            nj, wt, hq = consume_word(s, j)
            if nj <= j:
                j += 1
                continue
            if not hq and wt == '{':
                dp += 1
            elif not hq and wt == '}':
                dp -= 1
            j = nj
        ei = j
    elif s.startswith('[[', i) and (i + 2 >= n or s[i + 2] in ' \\t\\r\\n'):
        j = i + 2
        while j < n:
            if s[j] in ' \\t\\r\\n':
                j += 1
                continue
            nj, wt, hq = consume_word(s, j)
            if nj <= j:
                j += 1
                continue
            j = nj
            if not hq and wt == ']]':
                break
        ei = j
    else:
        return None
    while ei < n:
        while ei < n and s[ei] in ' \\t':
            ei += 1
        mtr = redir_re.match(s[ei:])
        if not mtr:
            break
        ei += mtr.end()
        while ei < n and s[ei] in ' \\t':
            ei += 1
        if ei < n and s[ei] not in '\\r\\n;&|()':
            ei, _, _ = consume_word(s, ei)
    return ei

def try_skip_assign(s, pos):
    n = len(s)
    mid = re.match(r'^[A-Za-z_][A-Za-z0-9_]*', s[pos:])
    if not mid:
        return None
    j = pos + mid.end()
    if j < n and s[j] == '[':
        db, q = 1, ''
        j += 1
        while j < n and db > 0:
            c = s[j]
            if q == \"'\":
                if c == \"'\":
                    q = ''
                j += 1
                continue
            if q == '\"':
                if c == '\\\\' and j + 1 < n:
                    j += 2
                    continue
                if c == '\"':
                    q = ''
                j += 1
                continue
            if c == '\\\\' and j + 1 < n:
                j += 2
                continue
            if c in (\"'\", '\"'):
                q = c
                j += 1
                continue
            if c in '\\r\\n':
                return None
            if c == '[':
                db += 1
            elif c == ']':
                db -= 1
            j += 1
        if db != 0:
            return None
    if j < n and s[j] == '+':
        j += 1
    if j >= n or s[j] != '=':
        return None
    j += 1
    if j < n and s[j] == '(':
        return skip_parens(s, j)
    if j < n and s[j] not in ' \\t\\r\\n;&|()<>':
        ew, _, _ = consume_word(s, j)
        return ew
    return j

folded = fold_cmd(sys.argv[1])
if not folded.strip():
    sys.exit(1)
s = strip_hds(folded)
i, n, found, at_cs, in_tp = 0, len(s), False, True, False
while i < n:
    ch = s[i]
    if ch in ' \\t\\r':
        i += 1
        continue
    if ch in '\\n;()':
        at_cs, in_tp = True, False
        i += 1
        continue
    if ch == '|':
        at_cs, in_tp = True, False
        i += 2 if (i + 1 < n and s[i + 1] in '|&') else 1
        continue
    if ch == '&' and not (i + 1 < n and s[i + 1] == '>'):
        at_cs, in_tp = True, False
        i += 2 if (i + 1 < n and s[i + 1] == '&') else 1
        continue
    if ch == '#':
        while i < n and s[i] != '\\n':
            i += 1
        continue
    if s.startswith('((', i):
        found = True
        break
    mr = redir_re.match(s[i:])
    if mr:
        i += mr.end()
        while i < n and s[i] in ' \\t':
            i += 1
        if i < n and s[i] not in '\\r\\n;&|()':
            i, _, _ = consume_word(s, i)
        continue
    if at_cs:
        ae = try_skip_assign(s, i)
        if ae is not None:
            i = ae
            continue
    ni, wt, hq = consume_word(s, i)
    if ni <= i:
        i += 1
        continue
    raw_sp = s[i:ni]
    i = ni
    if not hq and wt in ('{', '}', '!'):
        at_cs, in_tp = True, False
        continue
    if not hq and at_cs and wt == 'time':
        in_tp = True
        continue
    if in_tp and not hq and wt in ('-p', '--'):
        if wt == '--':
            in_tp = False
        continue
    in_tp = False
    if not hq and at_cs and wt == 'function':
        k = i
        while k < n and s[k] in ' \\t':
            k += 1
        fe, fn, fq = consume_word(s, k)
        if fe > k and not fq and fn not in ('{', '}', '(', ')', ';'):
            k = fe
            while k < n and s[k] in ' \\t':
                k += 1
            if s.startswith('()', k):
                k += 2
            elif k < n and s[k] == '(':
                pk = k + 1
                while pk < n and s[pk] in ' \\t':
                    pk += 1
                if pk < n and s[pk] == ')':
                    k = pk + 1
            fbe = skip_func_body(s, k)
            if fbe is not None:
                i, at_cs = fbe, True
                continue
        break
    if not hq and at_cs and re.fullmatch(r'[A-Za-z_][A-Za-z0-9_.-]*', wt):
        k = i
        while k < n and s[k] in ' \\t':
            k += 1
        if k < n and s[k] == '(':
            pk = k + 1
            while pk < n and s[pk] in ' \\t':
                pk += 1
            if pk < n and s[pk] == ')':
                fbe = skip_func_body(s, pk + 1)
                if fbe is not None:
                    i, at_cs = fbe, True
                    continue
    if at_cs and assign_re.match(raw_sp):
        continue
    found = True
    break
sys.exit(0 if found else 1)
" "$1"
}

run_heterogeneous_judge() {
  local prompt_file="$1"
  local output_file="$2"
  local img_csv="$3"
  local profile="${4:-STANDARD}"
  validate_reviewer_settings || exit 1
  local mode host_gen raw_effort res_model res_effort eff_banner chosen_cli pre_fp post_fp
  local active_cmd="${PEER_REVIEW_CMD:-$DEFAULT_PEER_CMD}"
  local cli_rc=0 sel_rc=0
  mode="$(resolve_peer_review_mode)"
  host_gen="$(detect_host_generator)"
  raw_effort="$(resolve_profile_raw_effort "$profile")"
  rm -f "$output_file"

  if [[ -n "$active_cmd" ]] && ! is_unreplaced_initializer_placeholder "$active_cmd"; then
    if ! cmd_has_executable_tokens "$active_cmd"; then
      echo "ERROR: PEER_REVIEW_CMD / DEFAULT_PEER_CMD 不能仅包含空白字符或纯注释！" >&2
      exit 1
    fi
    local cmd_head="${active_cmd%% *}"
    cmd_head="${cmd_head##*/}"
    case "$cmd_head" in
      gemin[i])
        echo "ERROR: 旧版 ${cmd_head} CLI 已退役！请改用 agy（Antigravity CLI），或清空 PEER_REVIEW_CMD / DEFAULT_PEER_CMD 交由 v3.4 自动路由。" >&2
        exit 1
        ;;
    esac
    local host_vendor cmd_vendor="" inline_mdl=""
    host_vendor="$(detect_host_vendor_family "$host_gen")"
    if is_supported_peer_cli "$active_cmd"; then
      cmd_vendor="$(resolve_cli_vendor_family "$active_cmd" "$profile")"
    elif is_supported_peer_cli "$cmd_head"; then
      inline_mdl="$(extract_inline_cmd_model "$active_cmd")"
      if [[ -n "$inline_mdl" ]]; then
        cmd_vendor="$(infer_model_vendor_family "$inline_mdl")"
      else
        cmd_vendor="$(resolve_cli_vendor_family "$cmd_head" "$profile")"
      fi
    fi
    if [[ "$mode" == "cross" ]] && { { [[ "$host_gen" != "unknown" ]] && [[ "$cmd_head" == "$host_gen" ]]; } || { [[ "$host_vendor" != "unknown" ]] && [[ -n "$cmd_vendor" ]] && [[ "$cmd_vendor" != "unknown" ]] && [[ "$cmd_vendor" == "$host_vendor" ]]; }; }; then
      if [[ -n "${PEER_REVIEW_CMD:-}" ]]; then
        echo "ERROR: PEER_REVIEW_MODE=cross 要求跨模型家族异构多模态验图，但 PEER_REVIEW_CMD (${active_cmd}) 与当前宿主 (${host_gen}, family=${host_vendor}) 同源！" >&2
        exit 2
      fi
      echo "[Peer Review] DEFAULT_PEER_CMD (${cmd_head}) 与当前宿主 (${host_gen}) 同源，自动切换至 cross 异构路由..." >&2
    elif [[ "$mode" == "cross" ]] && [[ -z "${PEER_REVIEW_CMD:-}" ]] && { [[ "$host_gen" == "unknown" ]] || [[ "$host_vendor" == "unknown" ]] || [[ -z "$cmd_vendor" ]] || [[ "$cmd_vendor" == "unknown" ]]; }; then
      echo "[Peer Review] 跳过未经跨家族异构证明的 DEFAULT_PEER_CMD (${cmd_head})，转交 cross 严格校验..." >&2
    else
      pre_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
      if is_supported_peer_cli "$active_cmd"; then
        if ! command -v "$active_cmd" >/dev/null 2>&1; then
          echo "ERROR: 指定的验图 CLI (${active_cmd}) 未在 PATH 中安装！" >&2
          exit 2
        fi
        res_model="$(resolve_model_for_cli "$active_cmd" "$profile")"
        res_effort="$(map_effort_for_cli "$active_cmd" "$raw_effort")"
        eff_banner="$(format_effective_effort_for_banner "$active_cmd" "$res_model" "$res_effort")"
        echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=${active_cmd} | profile=${profile} | model=${res_model:-cli-default} | effort=${eff_banner}" >&2
        invoke_qa_judge_family "$active_cmd" "$prompt_file" "$img_csv" "$res_model" "$res_effort" | tee "$output_file" || cli_rc=$?
      else
        echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=custom-cmd | profile=${profile} | model=${PEER_MODEL:-custom} | effort=${raw_effort}" >&2
        ( eval "$active_cmd" ) < "$prompt_file" | tee "$output_file" || cli_rc=$?
      fi
      post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
      if [[ "$pre_fp" != "$post_fp" ]]; then
        rm -f "$output_file"
        echo "ERROR [硬熔断 exit=42]: 只读验图红线违规！验图子进程擅自修改了工作区文件、未跟踪文件或发版印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
        GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
        exit 42
      fi
      if (( cli_rc != 0 )); then
        echo "ERROR: 多模态验图 CLI 异常退出 (exit=${cli_rc})，本轮不扣减自愈轮次，可直接重跑！" >&2
        exit 3
      fi
      return 0
    fi
  fi

  chosen_cli="$(select_peer_cli_candidate "$mode" "$host_gen" "0" "$profile")" || sel_rc=$?
  if (( sel_rc != 0 )); then
    exit "$sel_rc"
  fi
  res_model="$(resolve_model_for_cli "$chosen_cli" "$profile")"
  res_effort="$(map_effort_for_cli "$chosen_cli" "$raw_effort")"
  eff_banner="$(format_effective_effort_for_banner "$chosen_cli" "$res_model" "$res_effort")"
  echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=${chosen_cli} | profile=${profile} | model=${res_model:-cli-default} | effort=${eff_banner}" >&2
  pre_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
  invoke_qa_judge_family "$chosen_cli" "$prompt_file" "$img_csv" "$res_model" "$res_effort" | tee "$output_file" || cli_rc=$?
  post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
  if [[ "$pre_fp" != "$post_fp" ]]; then
    rm -f "$output_file"
    echo "ERROR [硬熔断 exit=42]: 只读验图红线违规！验图子进程 (${chosen_cli}) 擅自修改了工作区文件、未跟踪文件或发版印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
    GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
    exit 42
  fi
  if (( cli_rc != 0 )); then
    echo "ERROR: 多模态验图 CLI (${chosen_cli}) 异常退出 (exit=${cli_rc})，本轮不扣减自愈轮次！" >&2
    exit 3
  fi
  return 0
}

if [[ "$SUBCMD" != "help" && "$SUBCMD" != "-h" && "$SUBCMD" != "--help" ]]; then
  validate_reviewer_settings || exit 1
fi

compute_qa_matrix_seal() {
  local qa_d="$1"
  python3 -c '
import hashlib, json, os, stat, sys
qd = sys.argv[1]
h = hashlib.sha256()
for fn in ("scope.json", "build.json", "matrix.json"):
    p = os.path.join(qd, fn)
    if os.path.lexists(p):
        st = os.lstat(p).st_mode
        if not stat.S_ISREG(st):
            sys.exit(1)
        with open(p, "rb") as fh:
            h.update(fn.encode("utf-8") + b"\0" + fh.read() + b"\0")
ev_d = os.path.join(qd, "evidence")
if os.path.lexists(ev_d):
    if os.path.islink(ev_d) or not os.path.isdir(ev_d):
        sys.exit(1)
    for wroot, wdirs, wfiles in os.walk(ev_d, topdown=True, followlinks=False):
        wdirs.sort()
        for d in wdirs:
            if os.path.islink(os.path.join(wroot, d)):
                sys.exit(1)
        rel_d = os.path.relpath(wroot, ev_d).replace("\\", "/")
        if rel_d != ".":
            h.update(b"evdir:" + rel_d.encode("utf-8") + b"\0")
        for fn in sorted(wfiles):
            ep = os.path.join(wroot, fn)
            if not stat.S_ISREG(os.lstat(ep).st_mode):
                sys.exit(1)
            rel_ep = os.path.relpath(ep, ev_d).replace("\\", "/")
            with open(ep, "rb") as ef:
                h.update(b"ev:" + rel_ep.encode("utf-8") + b"\0" + ef.read() + b"\0")
dmg_p = os.path.join(qd, "dmg-verified.json")
if os.path.lexists(dmg_p):
    if not stat.S_ISREG(os.lstat(dmg_p).st_mode):
        sys.exit(1)
    try:
        d_obj = json.load(open(dmg_p, "r", encoding="utf-8"))
        if not isinstance(d_obj, dict):
            sys.exit(1)
        if isinstance(d_obj.get("local_qa_artifacts"), list):
            lqa = d_obj["local_qa_artifacts"]
        elif isinstance(d_obj.get("artifacts"), list):
            lqa = d_obj["artifacts"]
        elif d_obj.get("artifact_role", "local_qa") == "local_qa" and d_obj.get("dmg_filename"):
            lqa = [d_obj]
        else:
            lqa = []
        pairs = sorted((str(x.get("dmg_filename", "")), str(x.get("sha256", "")).lower()) for x in lqa if isinstance(x, dict) and x.get("dmg_filename"))
        for dfn, dsh in pairs:
            h.update(b"dmg_qa:" + dfn.encode("utf-8") + b"\0" + dsh.encode("utf-8") + b"\0")
    except Exception:
        sys.exit(1)
nd_p = os.path.join(qd, "LOCAL_DIST_ARTIFACTS.json")
if os.path.lexists(nd_p):
    if not stat.S_ISREG(os.lstat(nd_p).st_mode):
        sys.exit(1)
    try:
        n_obj = json.load(open(nd_p, "r", encoding="utf-8"))
        if not isinstance(n_obj, dict) or not isinstance(n_obj.get("artifacts"), list):
            sys.exit(1)
        npairs = sorted((str(x.get("filename", "")), str(x.get("sha256", "")).lower()) for x in n_obj["artifacts"] if isinstance(x, dict) and x.get("filename"))
        for nfn, nsh in npairs:
            h.update(b"nd_qa:" + nfn.encode("utf-8") + b"\0" + nsh.encode("utf-8") + b"\0")
    except Exception:
        sys.exit(1)
print(h.hexdigest())
' "$qa_d"
}

exact_token_file_matches() {
  local fp="$1"
  local expected_val="$2"
  [[ -n "$expected_val" && -f "$fp" && ! -L "$fp" ]] || return 1
  python3 -c '
import os, stat, sys
p, exp = sys.argv[1], sys.argv[2].encode("utf-8")
try:
    st = os.lstat(p)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        sys.exit(1)
    raw = open(p, "rb").read()
except OSError:
    sys.exit(1)
sys.exit(0 if raw in (exp, exp + b"\n") else 1)
' "$fp" "$expected_val"
}

qa_approved_is_fresh() {
  local qa_d="$1"
  local expected_sha="$2"
  local cur_seal=""
  exact_token_file_matches "${qa_d}/EVIDENCE_VERIFIED" "$expected_sha" || return 1
  exact_token_file_matches "${qa_d}/QA_APPROVED" "$expected_sha" || return 1
  cur_seal="$(compute_qa_matrix_seal "$qa_d")" || return 1
  [[ -n "$cur_seal" ]] || return 1
  exact_token_file_matches "${qa_d}/EVIDENCE_SEAL" "$cur_seal" || return 1
  exact_token_file_matches "${qa_d}/QA_APPROVED_SEAL" "$cur_seal" || return 1
  return 0
}

case "$SUBCMD" in
  init-matrix)
    TAG="${2:?用法: scripts/release-preflight.sh init-matrix <vX.Y.Z> [--base-tag <vA.B.C>] [--full-since-stable] [--default-base] [--allow-historical-sha]}"
    shift 2
    OVERRIDE_BASE_TAG="${RELEASE_BASE_TAG:-}"
    FORCE_FULL_STABLE="${RELEASE_FULL_STABLE_DIFF:-0}"
    RESET_DEFAULT_BASE="0"
    ALLOW_HIST_SHA="${ALLOW_HISTORICAL_RELEASE_SHA:-0}"
    while (( $# > 0 )); do
      case "$1" in
        --base-tag)
          OVERRIDE_BASE_TAG="${2:?--base-tag 需要传入基准标签名}"
          FORCE_FULL_STABLE="0"
          RESET_DEFAULT_BASE="0"
          shift 2
          ;;
        --full-since-stable)
          FORCE_FULL_STABLE="1"
          OVERRIDE_BASE_TAG=""
          RESET_DEFAULT_BASE="0"
          shift
          ;;
        --default-base)
          RESET_DEFAULT_BASE="1"
          OVERRIDE_BASE_TAG=""
          FORCE_FULL_STABLE="0"
          shift
          ;;
        --allow-historical-sha)
          ALLOW_HIST_SHA="1"
          shift
          ;;
        *)
          echo "ERROR: init-matrix 未知参数 '$1'（支持: --base-tag <vA.B.C> | --full-since-stable | --default-base | --allow-historical-sha）" >&2
          exit 1
          ;;
      esac
    done
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    if [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && git remote get-url origin >/dev/null 2>&1; then
      git fetch origin --prune --tags --quiet 2>/dev/null || git fetch origin --tags --quiet 2>/dev/null || true
    fi

    if git rev-parse -q --verify "refs/tags/${TAG}" >/dev/null 2>&1; then
      echo "ERROR: 本地或远端已存在同名标签 '${TAG}'！严禁覆盖或复用已发标签，请递增版本号。" >&2
      exit 1
    fi

    TRUNK_REF="$(detect_trunk_ref)"
    if [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && [[ "$TRUNK_REF" == origin/* ]] && git remote get-url origin >/dev/null 2>&1; then
      git fetch origin "${TRUNK_REF#origin/}" --quiet 2>/dev/null || true
    fi
    FREEZE_SHA="$(git merge-base HEAD "$TRUNK_REF" 2>/dev/null || git rev-parse HEAD)"
    HEAD_SHA="$(git rev-parse HEAD)"
    validate_release_asset_publisher "${RELEASE_ASSET_PUBLISHER:-$DEFAULT_RELEASE_ASSET_PUBLISHER}" || exit 1

    python3 - "$REPO_ROOT" "$QA_DIR" "$TAG" "$TRUNK_REF" "$FREEZE_SHA" "$HEAD_SHA" "$OVERRIDE_BASE_TAG" "$FORCE_FULL_STABLE" "$RESET_DEFAULT_BASE" "$ALLOW_HIST_SHA" "${RELEASE_ASSET_PUBLISHER:-}" "${DEFAULT_RELEASE_ASSET_PUBLISHER:-}" <<'PY'
import fnmatch
import glob
import json
import os
import re
import subprocess
import sys

repo_root, qa_dir, tag, trunk_ref, freeze_sha, head_sha, override_base_tag, force_full_stable, reset_default_base, allow_hist_sha, env_asset_pub, cfg_asset_pub = sys.argv[1:13]

scope_file = os.path.join(qa_dir, "scope.json")
existing_freeze = None
prev_scope = {}
if os.path.isfile(scope_file):
    try:
        with open(scope_file, "r", encoding="utf-8") as _sf:
            prev_scope = json.load(_sf) or {}
            existing_freeze = prev_scope.get("freeze_sha")
    except Exception:
        prev_scope = {}
if reset_default_base != "1" and not override_base_tag and force_full_stable != "1":
    if prev_scope.get("baseline_mode") == "custom_base_delta" and prev_scope.get("diff_base_tag"):
        override_base_tag = str(prev_scope["diff_base_tag"])
    elif prev_scope.get("sticky_full_since_stable") is True:
        force_full_stable = "1"

if existing_freeze is None and allow_hist_sha != "1" and trunk_ref not in ("HEAD", "HEAD~1"):
    try:
        trunk_sha = subprocess.check_output(
            ["git", "-C", repo_root, "rev-parse", "--verify", "%s^{commit}" % trunk_ref],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except Exception:
        trunk_sha = ""
    if trunk_sha and trunk_sha != freeze_sha:
        behind_cnt = int(
            subprocess.check_output(
                ["git", "-C", repo_root, "rev-list", "--count", "%s..%s" % (freeze_sha, trunk_sha)],
                text=True,
            ).strip()
        )
        if behind_cnt > 0:
            sys.stderr.write(
                "ERROR [发版基线过期阻断]: 当前发版分支基线 (%s) 落后于最新主干 %s (%s，相差 %d 个提交)！很可能从过期的本地主干切出了发版分支。请先 git fetch origin 并基于最新 %s 重建或变基 release/%s（若确需锁定历史旧提交发维护补丁版，请传 --allow-historical-sha 或设置 ALLOW_HISTORICAL_RELEASE_SHA=1）。\n"
                % (freeze_sha[:8], trunk_ref, trunk_sha[:8], behind_cnt, trunk_ref, tag)
            )
            sys.exit(1)

effective_freeze = existing_freeze or freeze_sha

SEMVER_RE = re.compile(r"^v(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-(rc|alpha|beta)\.(0|[1-9]\d*))?$")
STAGE_RANK = {"alpha": 1, "beta": 2, "rc": 3, None: 4}

def parse_sv(t):
    m = SEMVER_RE.match(t)
    if not m:
        return None
    maj, min_, pat, pre_kind, pre_num = m.groups()
    return (int(maj), int(min_), int(pat), STAGE_RANK[pre_kind], int(pre_num or 0))

def tag_commit_ref(t):
    return ("refs/tags/%s^{commit}" % t) if t and not t.startswith("refs/") else t

def tag_tree_ref(t):
    return ("refs/tags/%s" % t) if t and not t.startswith("refs/") else t

target_key = parse_sv(tag)
if not target_key:
    sys.stderr.write("ERROR: Invalid SemVer tag: %s\n" % tag)
    sys.exit(1)

raw_tags = subprocess.check_output(["git", "-C", repo_root, "tag", "-l", "v*"], text=True).splitlines()
stable_tags = []
all_valid = []
valid_tag_map = {}
for rt in raw_tags:
    rt = rt.strip()
    k = parse_sv(rt)
    if k:
        all_valid.append((k, rt))
        valid_tag_map[rt] = k
        if k[3] == 4:
            stable_tags.append((k, rt))

all_valid.sort()
stable_tags.sort()

allow_maint = os.environ.get("ALLOW_MAINTENANCE_PATCH", "0") == "1"
if all_valid and not allow_maint and target_key <= all_valid[-1][0]:
    sys.stderr.write(
        "ERROR: 版本号非单调递增！目标 %s <= 现存最高版本 %s\n" % (tag, all_valid[-1][1])
    )
    sys.exit(1)
elif all_valid and allow_maint:
    same_minor = [x for x in all_valid if x[0][:2] == target_key[:2]]
    if same_minor and target_key <= same_minor[-1][0]:
        sys.stderr.write(
            "ERROR: 维护分支版本号非单调递增！目标 %s <= 同序列最高版本 %s\n" % (tag, same_minor[-1][1])
        )
        sys.exit(1)

def is_ancestor_tag(t):
    return subprocess.run(
        ["git", "-C", repo_root, "merge-base", "--is-ancestor", tag_commit_ref(t), head_sha],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    ).returncode == 0

raw_prior_valid = [x for x in all_valid if x[0] < target_key]
raw_prior_stable = [x for x in stable_tags if x[0] < target_key]
anc_stables = [x for x in raw_prior_stable if is_ancestor_tag(x[1])]
floor_stable_tag = anc_stables[-1][1] if anc_stables else ""

def rc_is_valid_lineage(rc_t):
    if is_ancestor_tag(rc_t):
        return True
    rc_mb = subprocess.run(
        ["git", "-C", repo_root, "merge-base", tag_commit_ref(rc_t), head_sha],
        capture_output=True,
        text=True,
    )
    if rc_mb.returncode != 0 or not rc_mb.stdout.strip():
        return False
    mb_sha = rc_mb.stdout.strip()
    rc_only = int(
        subprocess.check_output(
            ["git", "-C", repo_root, "rev-list", "--count", "%s..%s" % (head_sha, tag_commit_ref(rc_t))],
            text=True,
        ).strip()
    )
    if rc_only > 10:
        return False
    # Fast check 1: Path-B side tag cherry-picked back to trunk has zero unmerged '+' commits in git cherry
    cherry_out = subprocess.run(
        ["git", "-C", repo_root, "cherry", head_sha, tag_commit_ref(rc_t)],
        capture_output=True,
        text=True,
    )
    if cherry_out.returncode == 0:
        unmerged_lines = [ln for ln in cherry_out.stdout.splitlines() if ln.startswith("+ ")]
        if not unmerged_lines:
            return True
    # Fast check 2: Path-B side tag squash-merged back to trunk (mb_sha after floor_stable_tag, and all side files present on trunk since mb_sha)
    st_sha = ""
    if floor_stable_tag:
        st_anc = subprocess.run(
            ["git", "-C", repo_root, "merge-base", "--is-ancestor", tag_commit_ref(floor_stable_tag), mb_sha],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if st_anc.returncode != 0:
            return False
        st_sha = subprocess.check_output(
            ["git", "-C", repo_root, "rev-parse", tag_commit_ref(floor_stable_tag)],
            text=True,
        ).strip()
    side_files = set(
        subprocess.check_output(
            ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--name-only", mb_sha, tag_commit_ref(rc_t)],
            text=True,
        ).splitlines()
    )
    head_files = set(
        subprocess.check_output(
            ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--name-only", mb_sha, head_sha],
            text=True,
        ).splitlines()
    )
    if not side_files or not side_files.issubset(head_files):
        return False
    if st_sha and mb_sha == st_sha and head_sha != st_sha:
        same_blob_any = False
        for sf in side_files:
            d_rc = subprocess.run(
                ["git", "-C", repo_root, "diff", "--quiet", tag_commit_ref(rc_t), head_sha, "--", sf],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            ).returncode
            if d_rc == 0:
                same_blob_any = True
                break
        if not same_blob_any:
            return False
    return True

prior_stable = [x for x in raw_prior_stable if rc_is_valid_lineage(x[1])] or raw_prior_stable
last_stable_tag = prior_stable[-1][1] if prior_stable else ""
prior_valid = [x for x in raw_prior_valid if rc_is_valid_lineage(x[1])] or raw_prior_valid
prev_any_pair = prior_valid[-1] if prior_valid else None
prev_any_tag = prev_any_pair[1] if prev_any_pair else ""

if override_base_tag:
    ov_key = valid_tag_map.get(override_base_tag)
    if not ov_key:
        sys.stderr.write("ERROR: --base-tag 指定的基准标签 '%s' 不存在或非合法 SemVer 标签！\n" % override_base_tag)
        sys.exit(1)
    if ov_key >= target_key:
        sys.stderr.write("ERROR: --base-tag 基准标签 '%s' 必须严格小于目标版本 '%s'！\n" % (override_base_tag, tag))
        sys.exit(1)
    ov_mb = subprocess.run(
        ["git", "-C", repo_root, "merge-base", tag_commit_ref(override_base_tag), head_sha],
        capture_output=True,
        text=True,
    )
    if ov_mb.returncode != 0 or not ov_mb.stdout.strip():
        sys.stderr.write("ERROR: --base-tag 基准标签 '%s' 与当前 HEAD 无共同历史祖先！\n" % override_base_tag)
        sys.exit(1)
    diff_base_tag = override_base_tag
    notes_start_tag = prev_any_tag if target_key[3] < 4 else (last_stable_tag or override_base_tag)
    baseline_mode = "custom_base_delta"
elif target_key[3] < 4:
    diff_base_tag = prev_any_tag
    notes_start_tag = prev_any_tag
    baseline_mode = "prerelease_delta" if diff_base_tag else "initial_release"
else:
    notes_start_tag = last_stable_tag
    same_xyz_rc = [x for x in prior_valid if x[0][:3] == target_key[:3] and x[0][3] == 3]
    if same_xyz_rc and force_full_stable != "1" and rc_is_valid_lineage(same_xyz_rc[-1][1]):
        diff_base_tag = same_xyz_rc[-1][1]
        baseline_mode = "rc_promoted_delta"
    else:
        diff_base_tag = last_stable_tag
        baseline_mode = "strict_delta" if diff_base_tag else "initial_release"

last_tag = diff_base_tag

if diff_base_tag:
    # Diff refs/tags/<diff_base_tag>^{commit}..head_sha on release/vX.Y.Z: immune to same-named branch ambiguity while excluding concurrent commits on origin/main
    diff_files = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRDT", "--name-only", tag_commit_ref(diff_base_tag), head_sha],
        text=True,
    ).splitlines()
else:
    diff_files = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "ls-files"],
        text=True,
    ).splitlines()

if last_stable_tag and last_stable_tag != diff_base_tag:
    stable_cycle_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRDT", "--name-only", tag_commit_ref(last_stable_tag), head_sha],
        text=True,
    ).splitlines()
else:
    stable_cycle_diff = list(diff_files)

PURE_MANIFEST_AND_GOV_FILES = {
    "AGENTS.md",
    "CLAUDE.md",
    "REVIEW.md",
    "CONCEPTS.md",
    "CHANGELOG.md",
    ".config/wt.toml", ".gitignore",
    ".worktreeinclude",
    ".mcp.json",
    "scripts/local-peer-review.sh",
    "scripts/release-preflight.sh",
    "package.json",
    "Cargo.toml",
    "src-tauri/Cargo.toml",
    "pyproject.toml",
    "go.mod",
}

_TAURI_CONF_RE = re.compile(r"(^|/)(?:src-tauri/)?tauri(?:\.[A-Za-z0-9_.-]+)?\.conf\.json$")
_tauri_conf_cache = {}

def _strip_tauri_ver(obj):
    if not isinstance(obj, dict):
        return obj
    cp = dict(obj)
    cp.pop("version", None)
    if isinstance(cp.get("package"), dict):
        pcp = dict(cp["package"])
        pcp.pop("version", None)
        cp["package"] = pcp
    return cp

def is_version_only_tauri_conf(p, base_ref=None):
    ref = diff_base_tag if base_ref is None else base_ref
    ck = (ref, p)
    if ck in _tauri_conf_cache:
        return _tauri_conf_cache[ck]
    if not ref:
        res = True
    else:
        try:
            old_raw = subprocess.check_output(
                ["git", "-C", repo_root, "show", "%s:%s" % (tag_tree_ref(ref), p)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            new_raw = subprocess.check_output(
                ["git", "-C", repo_root, "show", "%s:%s" % (head_sha, p)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            res = _strip_tauri_ver(json.loads(old_raw)) == _strip_tauri_ver(json.loads(new_raw))
        except Exception:
            res = False
    _tauri_conf_cache[ck] = res
    return res

def is_non_prod(p, base_ref=None):
    if p.startswith((".github/", ".agents/", ".claude/", ".config/", "docs/", ".wt-meta/")):
        return True
    if p in PURE_MANIFEST_AND_GOV_FILES:
        return True
    if p == "scripts/verify-playbooks.py" and os.path.isfile(os.path.join(repo_root, "MULTI_AGENT_BOOTSTRAP_PLAYBOOK.md")) and os.path.isfile(os.path.join(repo_root, "ORCA_FLEET_GOVERNANCE_PLAYBOOK.md")) and os.path.isfile(os.path.join(repo_root, "scripts", "yh-wf.py")):
        return True
    if _TAURI_CONF_RE.search(p) and is_version_only_tauri_conf(p, base_ref=base_ref):
        return True
    if re.search(r"(\.md$|\.lockb?$|(^|/)(package-lock\.json|npm-shrinkwrap\.json|pnpm-lock\.yaml|shrinkwrap\.yaml|go\.sum|Cargo\.lock|Package\.resolved)$|\.snap$)", p):
        return True
    if re.search(r"((^|/)(tests?|__tests__|e2e|fixtures)/|(^|/)(playwright|vitest|jest|cypress)\.config\.[A-Za-z0-9]+$|(^|/)test_[^/]+\.py$|_test\.(go|py|rs)$|\.(test|spec)\.[A-Za-z0-9]+$|Tests?\.(java|kt|cs)$)", p):
        return True
    return False

changed_prod = sorted([f for f in diff_files if f and not is_non_prod(f, base_ref=diff_base_tag)])
full_cycle_source = stable_cycle_diff if (target_key[3] == 4 and last_stable_tag) else diff_files
full_cycle_base = last_stable_tag if (target_key[3] == 4 and last_stable_tag) else diff_base_tag
full_cycle_prod = sorted({f for f in full_cycle_source if f and not is_non_prod(f, base_ref=full_cycle_base)} | set(changed_prod))
migration_files = sorted({f for f in full_cycle_source if re.search(r"(migrations?/|schema\.prisma$|\.sql$|alembic/)", f, re.I)})
env_templates = sorted({f for f in full_cycle_source if re.search(r"^\.env\.(example|sample|template)", os.path.basename(f))})

is_stage_promotion = bool(prev_any_pair and target_key[:3] == prev_any_pair[0][:3] and target_key[3] > prev_any_pair[0][3])

if target_key[3] < 4 and prev_any_tag and not is_stage_promotion:
    rc_head_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRDT", "--name-only", tag_commit_ref(prev_any_tag), head_sha],
        text=True,
    ).splitlines()
    rc_real_changes = [
        f for f in rc_head_diff
        if f and (not is_non_prod(f, base_ref=prev_any_tag) or re.search(r"(migrations?/|schema\.prisma$|\.sql$|alembic/)", f, re.I) or re.search(r"^\.env\.(example|sample|template)", os.path.basename(f)))
    ]
    if not rc_real_changes:
        sys.stderr.write("ERROR: 自上个标签 %s 以来无任何新增实质代码提交（快照 %s），禁止空发重复预发布标签！\n" % (prev_any_tag, effective_freeze[:7]))
        sys.exit(1)

if target_key[3] == 4 and last_stable_tag and not is_stage_promotion:
    if not full_cycle_prod and not migration_files and not env_templates:
        del_diff = subprocess.check_output(
            ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=D", "--name-only", tag_commit_ref(last_stable_tag), head_sha],
            text=True,
        ).splitlines()
        del_prod = [f for f in del_diff if f and not is_non_prod(f, base_ref=last_stable_tag)]
        if not del_prod:
            sys.stderr.write("ERROR: 自上个正式标签 %s 以来无任何新增实质代码提交（快照 %s），禁止空发重复版本！\n" % (last_stable_tag, effective_freeze[:7]))
            sys.exit(1)

stub_pattern = re.compile(r"(TODO\(stub\)|FIXME\(stub\)|NOT_IMPLEMENTED_STUB|\bunimplemented!\s*\()")
exposed_stubs = []
for rel in full_cycle_prod:
    ab = os.path.join(repo_root, rel)
    if not os.path.islink(ab) and os.path.isfile(ab):
        try:
            with open(ab, "r", encoding="utf-8", errors="ignore") as fh:
                for idx, line in enumerate(fh, 1):
                    if stub_pattern.search(line):
                        exposed_stubs.append("%s:%d" % (rel, idx))
        except OSError:
            pass

if exposed_stubs:
    sys.stderr.write("ERROR [R2 半截工程拦截]: 生产代码中检测到未拔除的 Wave-1 临时桩标记: %s\n" % ", ".join(exposed_stubs[:10]))
    sys.exit(1)

def _select_entrypoint_files(prod_list):
    ep_rx = re.compile(
        r"((^|/)(main|index|app|server|cli|mod|lib|routes?|router|page|layout)\.[A-Za-z0-9]+$|^src/[^/]+\.[A-Za-z0-9]+$|^src-tauri/src/[^/]+\.rs$|^cmd/[^/]+/[^/]+\.go$|^bin/[^/]+$)",
        re.I,
    )
    matched = [f for f in prod_list if ep_rx.search(f)]
    if matched:
        return sorted(matched)
    if not prod_list:
        return []
    min_d = min(f.count("/") for f in prod_list)
    return sorted([f for f in prod_list if f.count("/") == min_d])[:10]

entrypoint_files = []
if baseline_mode == "initial_release" and len(changed_prod) > 25:
    baseline_mode = "initial_golden_plus_entrypoints"
    entrypoint_files = _select_entrypoint_files(changed_prod)

golden_path = os.path.join(repo_root, "docs", "GOLDEN_JOURNEYS.md")
golden_ids = []
if not os.path.islink(golden_path) and os.path.isfile(golden_path):
    with open(golden_path, "r", encoding="utf-8") as gf:
        for line in gf:
            m = re.match(r"^(?:###\s+|[-*]\s+\*\*)(S\d{2,})\b", line.strip())
            if m and m.group(1) not in golden_ids:
                golden_ids.append(m.group(1))

def discover_tauri_version_confs():
    found = []
    esc_root = glob.escape(repo_root)
    for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
        for ab in sorted(glob.glob(os.path.join(esc_root, pat))):
            if os.path.islink(ab) or not os.path.isfile(ab):
                continue
            rel = os.path.relpath(ab, repo_root).replace("\\", "/")
            if rel in found:
                continue
            try:
                with open(ab, "r", encoding="utf-8") as tf:
                    td = json.load(tf)
                if isinstance(td, dict) and ("version" in td or (isinstance(td.get("package"), dict) and "version" in td["package"])):
                    found.append(rel)
            except Exception:
                found.append(rel)
    return found

def _step_toml_ml_im(raw_line, state_str):
    if "|" in state_str:
        ml_delim, arr_s = state_str.split("|", 1)
        arr_depth = int(arr_s[4:] if arr_s.startswith("ARR:") else arr_s)
    elif state_str.startswith("ARR:"):
        ml_delim, arr_depth = "", int(state_str[4:])
    else:
        ml_delim, arr_depth = state_str, 0
    i, n, in_sq, in_dq = 0, len(raw_line), False, False
    while i < n:
        if ml_delim:
            if ml_delim == '"""' and raw_line[i] == "\\":
                i += 2
                continue
            if raw_line.startswith(ml_delim, i):
                ml_delim = ""
                i += 3
                continue
            i += 1
        else:
            ch = raw_line[i]
            if not in_sq and not in_dq and ch == "#":
                break
            if not in_sq and not in_dq and raw_line.startswith('"""', i):
                ml_delim = '"""'
                i += 3
                continue
            if not in_dq and not in_sq and raw_line.startswith("'" * 3, i):
                ml_delim = "'" * 3
                i += 3
                continue
            if ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == "\\" and in_dq:
                i += 2
                continue
            elif not in_sq and not in_dq:
                if ch == "[":
                    arr_depth += 1
                elif ch == "]":
                    arr_depth = max(0, arr_depth - 1)
            i += 1
    if ml_delim and arr_depth > 0:
        return "%s|ARR:%d" % (ml_delim, arr_depth)
    if ml_delim:
        return ml_delim
    if arr_depth > 0:
        return "ARR:%d" % arr_depth
    return ""

def _parse_toml_sec_im(raw_line):
    s = raw_line.strip()
    if not s.startswith("["):
        return None
    is_aot = s.startswith("[[")
    i = 2 if is_aot else 1
    n = len(s)
    segs = []
    while True:
        while i < n and s[i] in (" ", "\t"):
            i += 1
        if i >= n:
            return "[invalid]"
        if s[i] == '"':
            i += 1
            buf = []
            closed = False
            while i < n:
                ch = s[i]
                if ch == "\\":
                    if i + 1 >= n:
                        return "[invalid]"
                    nx = s[i + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        buf.append(esc_map[nx])
                        i += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = s[i + 2 : i + 2 + hl]
                        if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            return "[invalid]"
                        buf.append(chr(int(hs, 16)))
                        i += 2 + hl
                        continue
                    return "[invalid]"
                if ch == '"':
                    closed = True
                    i += 1
                    break
                buf.append(ch)
                i += 1
            if not closed:
                return "[invalid]"
            segs.append("".join(buf))
        elif s[i] == "'":
            end_q = s.find("'", i + 1)
            if end_q == -1:
                return "[invalid]"
            segs.append(s[i + 1 : end_q])
            i = end_q + 1
        else:
            m_bk = re.match(r"[A-Za-z0-9_-]+", s[i:])
            if not m_bk:
                return "[invalid]"
            segs.append(m_bk.group(0))
            i += len(m_bk.group(0))
        while i < n and s[i] in (" ", "\t"):
            i += 1
        if i < n and s[i] == ".":
            i += 1
            continue
        break
    if not segs:
        return "[invalid]"
    if is_aot:
        if not s.startswith("]]", i):
            return "[invalid]"
        i += 2
    else:
        if i >= n or s[i] != "]" or s.startswith("]]", i):
            return "[invalid]"
        i += 1
    tail = s[i:].strip()
    if tail and not tail.startswith("#"):
        return None if tail.startswith(",") else "[invalid]"
    norm_segs = [sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in segs]
    norm = ".".join(norm_segs)
    return ("[[" + norm + "]]") if is_aot else norm

def _split_toml_norm_sec(sec_s):
    if sec_s.startswith("["):
        return None
    if not sec_s:
        return []
    out, i, n = [], 0, len(sec_s)
    while i < n:
        if sec_s[i] == '"':
            j = i + 1
            buf = []
            while j < n:
                if sec_s[j] == "\\" and j + 1 < n:
                    buf.append(sec_s[j : j + 2])
                    j += 2
                    continue
                if sec_s[j] == '"':
                    break
                buf.append(sec_s[j])
                j += 1
            out.append(json.loads('"' + "".join(buf) + '"'))
            i = j + 1
        else:
            j = sec_s.find(".", i)
            if j == -1:
                out.append(sec_s[i:])
                break
            out.append(sec_s[i:j])
            i = j
        if i < n and sec_s[i] == ".":
            i += 1
    return out

def _parse_toml_kv_assignment(raw_line, cur_sec):
    sec_segs = _split_toml_norm_sec(cur_sec)
    if sec_segs is None:
        return None
    ln = raw_line.rstrip("\r\n")
    n = len(ln)
    i = 0
    while i < n and ln[i] in (" ", "\t"):
        i += 1
    if i >= n or ln[i] in ("#", "["):
        return None
    ksegs = []
    while True:
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        if i >= n:
            return None
        if ln[i] == '"':
            i += 1
            buf = []
            closed = False
            while i < n:
                ch = ln[i]
                if ch == "\\":
                    if i + 1 >= n:
                        return None
                    nx = ln[i + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        buf.append(esc_map[nx])
                        i += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = ln[i + 2 : i + 2 + hl]
                        if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            return None
                        buf.append(chr(int(hs, 16)))
                        i += 2 + hl
                        continue
                    return None
                if ch == '"':
                    closed = True
                    i += 1
                    break
                buf.append(ch)
                i += 1
            if not closed:
                return None
            ksegs.append("".join(buf))
        elif ln[i] == "'":
            eq_q = ln.find("'", i + 1)
            if eq_q == -1:
                return None
            ksegs.append(ln[i + 1 : eq_q])
            i = eq_q + 1
        else:
            m_bk = re.match(r"[A-Za-z0-9_-]+", ln[i:])
            if not m_bk:
                return None
            ksegs.append(m_bk.group(0))
            i += len(m_bk.group(0))
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        if i < n and ln[i] == ".":
            i += 1
            continue
        break
    if not ksegs or i >= n or ln[i] != "=":
        return None
    full_segs = sec_segs + ksegs
    norm_parent = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in full_segs[:-1])
    leaf = full_segs[-1]
    vi = i + 1
    while vi < n and ln[vi] in (" ", "\t"):
        vi += 1
    rhs = ln[vi:]
    dq3, sq3 = '"' * 3, "'" * 3
    str_val, pre_s, suf_s = None, "", ""
    if rhs.startswith(dq3):
        ci = vi + 3
        vbuf = []
        closed_s = False
        while ci < n:
            if ln.startswith(dq3, ci):
                closed_s = True
                break
            if ln[ci] == "\\":
                if ci + 1 >= n:
                    break
                nx = ln[ci + 1]
                esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                if nx in esc_map:
                    vbuf.append(esc_map[nx])
                    ci += 2
                    continue
                if nx in ("u", "U"):
                    hl = 4 if nx == "u" else 8
                    hs = ln[ci + 2 : ci + 2 + hl]
                    if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                        vbuf.append(chr(int(hs, 16)))
                        ci += 2 + hl
                        continue
                closed_s = False
                break
            vbuf.append(ln[ci])
            ci += 1
        if closed_s:
            tail_s = ln[ci + 3 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = "".join(vbuf)
                pre_s = ln[: vi + 3]
                suf_s = ln[ci:]
    elif rhs.startswith(sq3):
        end_i = ln.find(sq3, vi + 3)
        if end_i != -1:
            tail_s = ln[end_i + 3 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = ln[vi + 3 : end_i]
                pre_s = ln[: vi + 3]
                suf_s = ln[end_i:]
    elif rhs.startswith('"'):
        ci = vi + 1
        vbuf = []
        closed_s = False
        while ci < n:
            if ln[ci] == '"':
                closed_s = True
                break
            if ln[ci] == "\\":
                if ci + 1 >= n:
                    break
                nx = ln[ci + 1]
                esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                if nx in esc_map:
                    vbuf.append(esc_map[nx])
                    ci += 2
                    continue
                if nx in ("u", "U"):
                    hl = 4 if nx == "u" else 8
                    hs = ln[ci + 2 : ci + 2 + hl]
                    if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                        vbuf.append(chr(int(hs, 16)))
                        ci += 2 + hl
                        continue
                closed_s = False
                break
            vbuf.append(ln[ci])
            ci += 1
        if closed_s:
            tail_s = ln[ci + 1 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = "".join(vbuf)
                pre_s = ln[: vi + 1]
                suf_s = ln[ci:]
    elif rhs.startswith("'"):
        end_i = ln.find("'", vi + 1)
        if end_i != -1:
            tail_s = ln[end_i + 1 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = ln[vi + 1 : end_i]
                pre_s = ln[: vi + 1]
                suf_s = ln[end_i:]
    is_ws_inherit = False
    if full_segs == ["package", "version", "workspace"]:
        if re.match(r"^true(?:\s*(?:#.*)?)$", rhs):
            is_ws_inherit = True
    elif full_segs == ["package", "version"] and rhs.startswith("{"):
        if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}(?:\s*(?:#.*)?)$""", rhs):
            is_ws_inherit = True
    return norm_parent, leaf, str_val, pre_s, suf_s, is_ws_inherit

def _parse_toml_line_kvs(raw_line, cur_sec):
    base_kv = _parse_toml_kv_assignment(raw_line, cur_sec)
    if base_kv is None:
        return []
    eff_sec, leaf, sval, pre_s, suf_s, is_ws_inh = base_kv
    if is_ws_inh or sval is not None:
        return [base_kv]
    ln = raw_line.rstrip("\r\n")
    sec_segs = _split_toml_norm_sec(cur_sec)
    if sec_segs is None:
        return [base_kv]
    p_segs = _split_toml_norm_sec(eff_sec)
    if p_segs is None:
        return [base_kv]
    table_segs = p_segs + [leaf]
    norm_tbl = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in table_segs)
    # Locate top-level '=' after key to inspect RHS
    i, n = 0, len(ln)
    while i < n and ln[i] in (" ", "\t"):
        i += 1
    while i < n:
        if ln[i] == '"':
            i += 1
            while i < n and ln[i] != '"':
                i += 2 if ln[i] == "\\" else 1
            i += 1
        elif ln[i] == "'":
            eq_i = ln.find("'", i + 1)
            i = (eq_i + 1) if eq_i != -1 else n
        elif ln[i] == "=":
            break
        else:
            i += 1
    if i >= n or ln[i] != "=":
        return [base_kv]
    vi = i + 1
    while vi < n and ln[vi] in (" ", "\t"):
        vi += 1
    if vi >= n or ln[vi] != "{":
        return [base_kv]

    def _scan_inline_tbl(open_b, parent_s):
        idx_c = open_b + 1
        depth_b = 1
        depth_a = 0
        q_c = ""
        entries_sp = []
        ent_start = idx_c
        while idx_c < n and depth_b > 0:
            ch = ln[idx_c]
            dq3 = '"' * 3
            sq3 = "'" * 3
            if q_c:
                if q_c in ('"', dq3) and ch == "\\":
                    idx_c += 2
                    continue
                if ln.startswith(q_c, idx_c):
                    idx_c += len(q_c)
                    q_c = ""
                    continue
                idx_c += 1
                continue
            if ch == "#":
                break
            if ln.startswith(dq3, idx_c) or ln.startswith(sq3, idx_c):
                q_c = ln[idx_c : idx_c + 3]
                idx_c += 3
                continue
            if ch in ('"', "'"):
                q_c = ch
                idx_c += 1
                continue
            if ch == "[":
                depth_a += 1
            elif ch == "]":
                depth_a = max(0, depth_a - 1)
            elif ch == "{":
                depth_b += 1
            elif ch == "}":
                depth_b -= 1
                if depth_b == 0:
                    entries_sp.append((ent_start, idx_c))
                    break
            elif ch == "," and depth_b == 1 and depth_a == 0:
                entries_sp.append((ent_start, idx_c))
                ent_start = idx_c + 1
            idx_c += 1
        if depth_b != 0:
            t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
            return [(t_norm, "version", None, "", "", False)], idx_c
        tail_after = ln[idx_c + 1 :].strip() if open_b == vi else ""
        if open_b == vi and tail_after and not tail_after.startswith("#"):
            t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
            return [(t_norm, "version", None, "", "", False)], idx_c + 1
        res_kvs = []
        for es, ee in entries_sp:
            sub_raw = ln[es:ee]
            if not sub_raw.strip():
                continue
            # Parse key path inside ln[es:ee]
            ki = es
            while ki < ee and ln[ki] in (" ", "\t"):
                ki += 1
            ks = []
            ok_k = True
            while True:
                while ki < ee and ln[ki] in (" ", "\t"):
                    ki += 1
                if ki >= ee:
                    ok_k = False
                    break
                if ln[ki] == '"':
                    ki += 1
                    kb = []
                    cl_k = False
                    while ki < ee:
                        if ln[ki] == "\\" and ki + 1 < ee:
                            nx = ln[ki + 1]
                            em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                            if nx in em:
                                kb.append(em[nx])
                                ki += 2
                                continue
                            if nx in ("u", "U"):
                                hl = 4 if nx == "u" else 8
                                hs = ln[ki + 2 : ki + 2 + hl]
                                if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                    kb.append(chr(int(hs, 16)))
                                    ki += 2 + hl
                                    continue
                            ok_k = False
                            break
                        if ln[ki] == '"':
                            cl_k = True
                            ki += 1
                            break
                        kb.append(ln[ki])
                        ki += 1
                    if not cl_k or not ok_k:
                        ok_k = False
                        break
                    ks.append("".join(kb))
                elif ln[ki] == "'":
                    eqp = ln.find("'", ki + 1, ee)
                    if eqp == -1:
                        ok_k = False
                        break
                    ks.append(ln[ki + 1 : eqp])
                    ki = eqp + 1
                else:
                    mb = re.match(r"[A-Za-z0-9_-]+", ln[ki:ee])
                    if not mb:
                        ok_k = False
                        break
                    ks.append(mb.group(0))
                    ki += len(mb.group(0))
                while ki < ee and ln[ki] in (" ", "\t"):
                    ki += 1
                if ki < ee and ln[ki] == ".":
                    ki += 1
                    continue
                break
            if not ok_k or not ks or ki >= ee or ln[ki] != "=":
                t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
                res_kvs.append((t_norm, "version", None, "", "", False))
                continue
            f_segs = parent_s + ks
            np_s = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in f_segs[:-1])
            lf_s = f_segs[-1]
            rvi = ki + 1
            while rvi < ee and ln[rvi] in (" ", "\t"):
                rvi += 1
            sub_rhs = ln[rvi:ee].strip()
            if f_segs == ["package", "version", "workspace"] and sub_rhs == "true":
                res_kvs.append((np_s, lf_s, None, "", "", True))
                continue
            if f_segs == ["package", "version"] and sub_rhs.startswith("{"):
                if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}$""", sub_rhs):
                    res_kvs.append((np_s, lf_s, None, "", "", True))
                    continue
            if rvi < ee and ln[rvi] == "{":
                sub_items, _ = _scan_inline_tbl(rvi, f_segs)
                res_kvs.extend(sub_items)
                continue
            # Parse scalar string literal inside ln[rvi:ee]
            dq3, sq3 = '"' * 3, "'" * 3
            sv_out, pr_out, sf_out = None, "", ""
            if ln.startswith(dq3, rvi) and rvi + 3 <= ee:
                ci = rvi + 3
                vb = []
                cls = False
                while ci < ee:
                    if ln.startswith(dq3, ci) and ci + 3 <= ee:
                        cls = True
                        break
                    if ln[ci] == "\\":
                        if ci + 1 >= ee:
                            break
                        nx = ln[ci + 1]
                        em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in em:
                            vb.append(em[nx])
                            ci += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = ln[ci + 2 : ci + 2 + hl]
                            if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                vb.append(chr(int(hs, 16)))
                                ci += 2 + hl
                                continue
                        cls = False
                        break
                    vb.append(ln[ci])
                    ci += 1
                if cls and not ln[ci + 3 : ee].strip():
                    sv_out = "".join(vb)
                    pr_out = ln[: rvi + 3]
                    sf_out = ln[ci:]
            elif ln.startswith(sq3, rvi) and rvi + 3 <= ee:
                endi = ln.find(sq3, rvi + 3, ee)
                if endi != -1 and not ln[endi + 3 : ee].strip():
                    sv_out = ln[rvi + 3 : endi]
                    pr_out = ln[: rvi + 3]
                    sf_out = ln[endi:]
            elif rvi < ee and ln[rvi] == '"':
                ci = rvi + 1
                vb = []
                cls = False
                while ci < ee:
                    if ln[ci] == '"':
                        cls = True
                        break
                    if ln[ci] == "\\":
                        if ci + 1 >= ee:
                            break
                        nx = ln[ci + 1]
                        em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in em:
                            vb.append(em[nx])
                            ci += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = ln[ci + 2 : ci + 2 + hl]
                            if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                vb.append(chr(int(hs, 16)))
                                ci += 2 + hl
                                continue
                        cls = False
                        break
                    vb.append(ln[ci])
                    ci += 1
                if cls and not ln[ci + 1 : ee].strip():
                    sv_out = "".join(vb)
                    pr_out = ln[: rvi + 1]
                    sf_out = ln[ci:]
            elif rvi < ee and ln[rvi] == "'":
                endi = ln.find("'", rvi + 1, ee)
                if endi != -1 and not ln[endi + 1 : ee].strip():
                    sv_out = ln[rvi + 1 : endi]
                    pr_out = ln[: rvi + 1]
                    sf_out = ln[endi:]
            res_kvs.append((np_s, lf_s, sv_out, pr_out, sf_out, False))
        return res_kvs, idx_c + 1

    scanned, _ = _scan_inline_tbl(vi, table_segs)
    return scanned if scanned else [base_kv]

def _parse_cargo_raw_im(raw_txt):
    if not raw_txt:
        return False, "", None, None
    has_p, p_nm, p_v, w_v, cs, mls = False, "", None, None, "", ""
    for ln in raw_txt.splitlines():
        if mls:
            mls = _step_toml_ml_im(ln, mls)
            continue
        sh = _parse_toml_sec_im(ln)
        if sh is not None:
            cs = sh
            if cs == "package" or cs.startswith("package."):
                has_p = True
            continue
        for eff_sec, leaf, sval, _, _, _ in _parse_toml_line_kvs(ln, cs):
            if eff_sec == "package" or eff_sec.startswith("package."):
                has_p = True
            if eff_sec == "package" and leaf == "name" and sval is not None and not p_nm:
                p_nm = sval
            elif eff_sec == "package" and leaf == "version" and sval is not None and p_v is None:
                p_v = sval
            elif eff_sec == "workspace.package" and leaf == "version" and sval is not None and w_v is None:
                w_v = sval
        mls = _step_toml_ml_im(ln, mls)
    return has_p, p_nm, p_v, w_v

def _quick_cargo_info(rel_p):
    ab = os.path.join(repo_root, rel_p)
    if not os.path.isfile(ab):
        return False, "", None, None
    with open(ab, "r", encoding="utf-8", errors="ignore") as _cf:
        return _parse_cargo_raw_im(_cf.read())

def _git_cargo_info_im(gref, rel_p):
    try:
        out_s = subprocess.check_output(
            ["git", "-C", repo_root, "show", "%s:%s" % (gref, rel_p)],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        return _parse_cargo_raw_im(out_s)
    except Exception:
        return False, "", None, None

def _lock_has_local_pkg(lock_rel, pkg_nm):
    lp = os.path.join(repo_root, lock_rel)
    if not pkg_nm or not os.path.isfile(lp):
        return False
    in_pkg, cur_nm, has_src = False, "", False
    for ln in open(lp, "r", encoding="utf-8", errors="ignore"):
        sh = _parse_toml_sec_im(ln)
        if sh is not None:
            if in_pkg and cur_nm == pkg_nm and not has_src:
                return True
            in_pkg = (sh == "[[package]]")
            cur_nm, has_src = "", False
            continue
        if in_pkg:
            if re.match(r"""^\s*(?:source|"source"|'source')\s*=""", ln):
                has_src = True
            mn = re.match(r"""^\s*(?:name|"name"|'name')\s*=\s*["']([^"']+)["']""", ln)
            if mn and not cur_nm:
                cur_nm = mn.group(1)
    return in_pkg and cur_nm == pkg_nm and not has_src

_r_hp, _, _, _r_wv = _quick_cargo_info("Cargo.toml")
_, _t_nm, _t_pv, _ = _quick_cargo_info("src-tauri/Cargo.toml")
_indep_root_ws = (not _r_hp) and bool(_r_wv) and bool(_t_pv) and (_r_wv != _t_pv) and (_r_wv != tag[1:])
if _indep_root_ws:
    _im_refs = []
    for _bt in (diff_base_tag, last_tag, last_stable_tag):
        if _bt:
            _tr = tag_tree_ref(_bt)
            if _tr not in _im_refs:
                _im_refs.append(_tr)
    for _hr in ("HEAD", "HEAD~1", "HEAD~2", "HEAD~3"):
        _im_refs.append(_hr)
    for _gr in _im_refs:
        _, _, _, _sr_w = _git_cargo_info_im(_gr, "Cargo.toml")
        _, _, _st_p, _ = _git_cargo_info_im(_gr, "src-tauri/Cargo.toml")
        if _sr_w and _st_p and _sr_w == _st_p:
            _indep_root_ws = False
            break

manifests = []
if os.path.isfile(os.path.join(repo_root, "package.json")):
    manifests.append("package.json")
    if os.path.isfile(os.path.join(repo_root, "package-lock.json")):
        manifests.append("package-lock.json")
if os.path.isfile(os.path.join(repo_root, "Cargo.toml")) and not _indep_root_ws:
    manifests.append("Cargo.toml")
if os.path.isfile(os.path.join(repo_root, "src-tauri/Cargo.toml")):
    manifests.append("src-tauri/Cargo.toml")
if ("Cargo.toml" in manifests or "src-tauri/Cargo.toml" in manifests) and os.path.isfile(os.path.join(repo_root, "Cargo.lock")):
    if "Cargo.toml" in manifests or _lock_has_local_pkg("Cargo.lock", _t_nm):
        manifests.append("Cargo.lock")
if "src-tauri/Cargo.toml" in manifests and os.path.isfile(os.path.join(repo_root, "src-tauri/Cargo.lock")):
    if _lock_has_local_pkg("src-tauri/Cargo.lock", _t_nm):
        manifests.append("src-tauri/Cargo.lock")
def _im_is_safe_rel_path(rel_p, want_dir=False):
    import stat as _im_pstat
    rr_real = os.path.realpath(repo_root)
    cur_p = repo_root
    parts = [pt for pt in rel_p.replace("\\", "/").split("/") if pt and pt != "."]
    if not parts or any(pt == ".." for pt in parts):
        return False
    for idx_p, pt in enumerate(parts):
        cur_p = os.path.join(cur_p, pt)
        if not os.path.lexists(cur_p) or os.path.islink(cur_p):
            return False
        st_m = os.lstat(cur_p).st_mode
        is_last = (idx_p == len(parts) - 1)
        if not is_last:
            if not _im_pstat.S_ISDIR(st_m):
                return False
        else:
            if want_dir and not _im_pstat.S_ISDIR(st_m):
                return False
            if (not want_dir) and not _im_pstat.S_ISREG(st_m):
                return False
    rp = os.path.realpath(cur_p)
    return rp == rr_real or rp.startswith(rr_real + os.sep)

for t_cand in discover_tauri_version_confs():
    if t_cand not in manifests:
        manifests.append(t_cand)
    t_abs = os.path.join(repo_root, t_cand)
    if _im_is_safe_rel_path(t_cand, want_dir=False):
        try:
            td_o = json.load(open(t_abs, "r", encoding="utf-8"))
            tv_r = td_o.get("version") if isinstance(td_o, dict) and "version" in td_o else (td_o.get("package", {}).get("version") if isinstance(td_o, dict) and isinstance(td_o.get("package"), dict) else None)
            if isinstance(tv_r, str) and tv_r.strip().lower().endswith(".json"):
                ref_abs = os.path.normpath(os.path.join(os.path.dirname(t_abs), tv_r.strip()))
                ref_rel = os.path.relpath(ref_abs, repo_root).replace("\\", "/")
                if _im_is_safe_rel_path(ref_rel, want_dir=False) and ref_rel not in manifests:
                    manifests.append(ref_rel)
        except Exception:
            pass
if os.path.isfile(os.path.join(repo_root, "pyproject.toml")):
    manifests.append("pyproject.toml")

tag_policy = os.environ.get("RELEASE_TAG_POLICY", "").strip()
ci_creates_release = False
wf_dir_p = os.path.join(repo_root, ".github", "workflows")
wf_files = []
if _im_is_safe_rel_path(".github/workflows", want_dir=True):
    try:
        for _wfn in sorted(os.listdir(wf_dir_p)):
            if not _wfn.startswith(".") and (_wfn.endswith(".yml") or _wfn.endswith(".yaml")):
                _wf_rel = ".github/workflows/" + _wfn
                if _im_is_safe_rel_path(_wf_rel, want_dir=False):
                    wf_files.append(os.path.join(repo_root, _wf_rel))
    except OSError:
        wf_files = []
has_controlled_tag_gate = any(
    _im_is_safe_rel_path(sp, want_dir=False)
    for sp in ("scripts/verify-release-ci.mjs", "scripts/verify-release-ci.js", "scripts/verify-release-ci.sh", "scripts/verify-release-ci.py")
)
import pathlib, shlex
from typing import Dict, List, Optional, Tuple

_YAML_DBL_ESCAPE_MAP: Dict[str, str] = {
    "0": "\x00",
    "a": "\x07",
    "b": "\x08",
    "t": "\t",
    "\t": "\t",
    "n": "\n",
    "v": "\x0b",
    "f": "\x0c",
    "r": "\r",
    "e": "\x1b",
    " ": " ",
    '"': '"',
    "/": "/",
    "\\": "\\",
    "N": "\x85",
    "_": "\xa0",
    "L": "\u2028",
    "P": "\u2029",
}


def _unescape_yaml_double_quoted_inner(inner: str) -> Optional[str]:
    out: List[str] = []
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        if ch == "\\":
            if i + 1 >= n:
                return None
            nxt = inner[i + 1]
            if nxt == "\n":
                i += 2
                while i < n and inner[i] in (" ", "\t"):
                    i += 1
                continue
            if nxt == "\r":
                i += 3 if (i + 2 < n and inner[i + 2] == "\n") else 2
                while i < n and inner[i] in (" ", "\t"):
                    i += 1
                continue
            if nxt in _YAML_DBL_ESCAPE_MAP:
                out.append(_YAML_DBL_ESCAPE_MAP[nxt])
                i += 2
                continue
            if nxt in ("x", "u", "U"):
                hlen = 2 if nxt == "x" else (4 if nxt == "u" else 8)
                hstr = inner[i + 2 : i + 2 + hlen]
                if len(hstr) != hlen or not re.fullmatch(r"[0-9A-Fa-f]+", hstr):
                    return None
                cp = int(hstr, 16)
                if cp > 0x10FFFF or 0xD800 <= cp <= 0xDFFF:
                    return None
                out.append(chr(cp))
                i += 2 + hlen
                continue
            return None
        if ch == "\n":
            j = i + 1
            empty_breaks = 0
            while j < n:
                while j < n and inner[j] in (" ", "\t"):
                    j += 1
                if j < n and inner[j] == "\n":
                    empty_breaks += 1
                    j += 1
                else:
                    break
            while out and out[-1] in (" ", "\t"):
                out.pop()
            out.append("\n" * empty_breaks if empty_breaks > 0 else " ")
            i = j
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _fold_yaml_multiline_flow_text(lines_seg: List[str]) -> str:
    if not lines_seg:
        return ""
    out: List[str] = [lines_seg[0].rstrip(" \t")]
    empty_run = 0
    for seg in lines_seg[1:]:
        st = seg.strip(" \t")
        if st == "":
            empty_run += 1
        else:
            out.append(("\n" * empty_run if empty_run > 0 else " ") + st)
            empty_run = 0
    return "".join(out)


def _strip_yaml_line_comment(raw_line: str) -> str:
    q = ""
    in_plain = False
    i = 0
    n = len(raw_line)
    while i < n:
        ch = raw_line[i]
        if q:
            if q == '"' and ch == "\\" and i + 1 < n:
                i += 2
                continue
            if q == "'" and ch == "'" and i + 1 < n and raw_line[i + 1] == "'":
                i += 2
                continue
            if ch == q:
                q = ""
                in_plain = False
            i += 1
            continue
        if ch == "#" and (i == 0 or raw_line[i - 1] in (" ", "\t")):
            return raw_line[:i].rstrip()
        if ch in (" ", "\t", "\r", "\n"):
            i += 1
            continue
        if ch in ('"', "'") and not in_plain:
            q = ch
            i += 1
            continue
        if ch in (",", "[", "]", "{", "}"):
            in_plain = False
            i += 1
            continue
        if ch in ("-", "?") and not in_plain and (i + 1 >= n or raw_line[i + 1] in (" ", "\t", "\r", "\n")):
            i += 1
            continue
        if ch == ":" and (not in_plain or i + 1 >= n or raw_line[i + 1] in (" ", "\t", "\r", "\n", ",", "[", "]", "{", "}")):
            in_plain = False
            i += 1
            continue
        in_plain = True
        i += 1
    return raw_line.rstrip()


def _strip_yaml_inline_comment_and_quotes(raw_val: str) -> str:
    s = raw_val.strip()
    if not s:
        return ""
    if s[0] in ('"', "'"):
        q = s[0]
        i = 1
        inner_chars: List[str] = []
        while i < len(s):
            if q == '"' and s[i] == "\\" and i + 1 < len(s):
                inner_chars.append(s[i])
                inner_chars.append(s[i + 1])
                i += 2
                continue
            if s[i] == q:
                if q == "'" and i + 1 < len(s) and s[i + 1] == "'":
                    inner_chars.append("'")
                    i += 2
                    continue
                tail = s[i + 1 :].strip()
                if tail and not tail.startswith("#"):
                    return ""
                raw_inner = "".join(inner_chars)
                if q == '"':
                    dec = _unescape_yaml_double_quoted_inner(raw_inner)
                    return dec.strip() if dec is not None else ""
                lines_sq = raw_inner.split("\n")
                return _fold_yaml_multiline_flow_text(lines_sq).strip()
            inner_chars.append(s[i])
            i += 1
        return ""
    s = _fold_yaml_multiline_flow_text([_strip_yaml_line_comment(ln_s) for ln_s in s.split("\n")]).strip()
    return s


def _yaml_line_indent(raw_ln: str) -> int:
    return len(raw_ln[: len(raw_ln) - len(raw_ln.lstrip())].expandtabs(2))


def _consume_yaml_scalar(
    raw_lines: List[str],
    start_idx: int,
    parent_ind: int,
    first_rest_raw: str,
) -> Tuple[str, int]:
    """Consume a YAML scalar (block |/>, quoted '...' / \"...\" single or multiline, wrapped next-line, or multiline plain)."""
    n = len(raw_lines)
    first_no_cmt = _strip_yaml_line_comment(first_rest_raw).strip()

    if first_no_cmt == "":
        j = start_idx + 1
        while j < n:
            rln = raw_lines[j]
            if not rln.strip() or rln.lstrip().startswith("#"):
                j += 1
                continue
            j_ind = _yaml_line_indent(rln)
            if j_ind <= parent_ind:
                return "", j
            j_str = rln.strip()
            if j_str.startswith(("[", "{")) or j_str == "-" or j_str.startswith(("- ", "-\t")):
                return "", j
            if re.match(r"""^(?:'[^']+'|"[^"]+"|[A-Za-z0-9_.-]+)\s*:(?:\s|$)""", _strip_yaml_line_comment(j_str)):
                return "", j
            return _consume_yaml_scalar(raw_lines, j, parent_ind, j_str)
        return "", n

    m_blk = re.match(r"^([|>])([+-]?|[1-9][+-]?|[+-][1-9])(?:\s+#.*)?$", first_rest_raw.strip())
    if m_blk:
        style = m_blk.group(1)
        mods = m_blk.group(2)
        chomp = "+" if "+" in mods else ("-" if "-" in mods else "")
        exp_digits = [c for c in mods if c.isdigit()]
        explicit_ind = (parent_ind + int(exp_digits[0])) if exp_digits else None
        blk_lines: List[str] = []
        j = start_idx + 1
        content_ind: Optional[int] = explicit_ind
        while j < n:
            rln = raw_lines[j]
            exp_rln = rln.expandtabs(2)
            if exp_rln.strip() == "":
                blk_lines.append(exp_rln)
                j += 1
                continue
            l_ind = len(exp_rln) - len(exp_rln.lstrip(" "))
            if l_ind <= parent_ind:
                break
            if content_ind is None:
                content_ind = l_ind
            if l_ind < content_ind:
                break
            blk_lines.append(exp_rln)
            j += 1
        if content_ind is None:
            return "", j
        stripped_blk = [ln[content_ind:] if len(ln) >= content_ind else "" for ln in blk_lines]
        trail_empty = 0
        while stripped_blk and stripped_blk[-1] == "":
            stripped_blk.pop()
            trail_empty += 1
        if style == "|":
            body = "\n".join(stripped_blk)
        else:
            folded_parts: List[str] = []
            idx_b = 0
            while idx_b < len(stripped_blk):
                cur_b = stripped_blk[idx_b]
                if cur_b == "" or cur_b.startswith((" ", "\t")):
                    folded_parts.append(cur_b)
                    idx_b += 1
                    continue
                para = [cur_b]
                idx_b += 1
                while idx_b < len(stripped_blk) and stripped_blk[idx_b] != "" and not stripped_blk[idx_b].startswith((" ", "\t")):
                    para.append(stripped_blk[idx_b])
                    idx_b += 1
                folded_parts.append(" ".join(para))
            body = "\n".join(folded_parts)
        if not body and trail_empty == 0:
            return "", j
        if chomp == "-":
            return body, j
        if chomp == "+":
            return body + ("\n" * (1 + trail_empty)), j
        return (body + "\n") if body else "", j

    s_lead = first_rest_raw.lstrip()
    if s_lead and s_lead[0] in ('"', "'"):
        q = s_lead[0]
        acc = s_lead[1:]
        j = start_idx
        while True:
            i = 0
            while i < len(acc):
                if q == '"' and acc[i] == "\\" and i + 1 < len(acc):
                    i += 2
                    continue
                if acc[i] == q:
                    if q == "'" and i + 1 < len(acc) and acc[i + 1] == "'":
                        i += 2
                        continue
                    tail = acc[i + 1 :].strip()
                    if tail and not tail.startswith("#"):
                        return "", j + 1
                    raw_inner = acc[:i]
                    if q == '"':
                        dec = _unescape_yaml_double_quoted_inner(raw_inner)
                        return (dec if dec is not None else ""), j + 1
                    raw_sq = raw_inner.replace("''", "'")
                    return _fold_yaml_multiline_flow_text(raw_sq.split("\n")), j + 1
                i += 1
            if q == '"' and acc.endswith("\\"):
                pass
            j += 1
            if j >= n:
                return "", n
            nxt_raw = raw_lines[j]
            if nxt_raw.strip() != "" and _yaml_line_indent(nxt_raw) <= parent_ind:
                return "", j
            acc += "\n" + nxt_raw

    if first_no_cmt in ("~", "null"):
        return "", start_idx + 1

    plain_parts: List[str] = [first_no_cmt]
    j = start_idx + 1
    while j < n:
        rln = raw_lines[j]
        if rln.lstrip().startswith("#"):
            j += 1
            continue
        if rln.strip() == "":
            peek = j + 1
            while peek < n and (raw_lines[peek].strip() == "" or raw_lines[peek].lstrip().startswith("#")):
                peek += 1
            if peek >= n or _yaml_line_indent(raw_lines[peek]) <= parent_ind:
                break
            pk_clean = _strip_yaml_line_comment(raw_lines[peek]).strip()
            if pk_clean == "-" or pk_clean.startswith(("- ", "-\t")) or re.match(
                r"""^(?:'[^']+'|"[^"]+"|[A-Za-z0-9_.-]+)\s*:(?:\s|$)""", pk_clean
            ):
                break
            plain_parts.append("")
            j += 1
            continue
        if _yaml_line_indent(rln) <= parent_ind:
            break
        cln = _strip_yaml_line_comment(rln).strip()
        if not cln:
            j += 1
            continue
        if cln == "-" or cln.startswith(("- ", "-\t")) or re.match(
            r"""^(?:'[^']+'|"[^"]+"|[A-Za-z0-9_.-]+)\s*:(?:\s|$)""", cln
        ):
            break
        plain_parts.append(cln)
        j += 1
    return _fold_yaml_multiline_flow_text(plain_parts).strip(), j


def _split_yaml_top_level(inner: str, sep: str = ",") -> List[str]:
    parts: List[str] = []
    cur: List[str] = []
    q = ""
    in_plain = False
    b_depth = 0
    c_depth = 0
    i = 0
    n = len(inner)
    while i < n:
        ch = inner[i]
        if q:
            if q == '"' and ch == "\\" and i + 1 < n:
                cur.append(ch)
                cur.append(inner[i + 1])
                i += 2
                continue
            if q == "'" and ch == "'" and i + 1 < n and inner[i + 1] == "'":
                cur.append("''")
                i += 2
                continue
            if ch == q:
                q = ""
                in_plain = False
            cur.append(ch)
            i += 1
            continue
        if ch == sep and b_depth == 0 and c_depth == 0 and (
            sep != ":" or not in_plain or i + 1 >= n or inner[i + 1] in (" ", "\t", "\r", "\n", ",", "[", "]", "{", "}")
        ):
            parts.append("".join(cur))
            cur = []
            in_plain = False
            i += 1
            continue
        if ch in ('"', "'") and not in_plain:
            q = ch
            cur.append(ch)
        elif ch == "[":
            b_depth += 1
            in_plain = False
            cur.append(ch)
        elif ch == "]":
            b_depth -= 1
            in_plain = False
            cur.append(ch)
        elif ch == "{":
            c_depth += 1
            in_plain = False
            cur.append(ch)
        elif ch == "}":
            c_depth -= 1
            in_plain = False
            cur.append(ch)
        elif ch == ",":
            in_plain = False
            cur.append(ch)
        elif ch == ":" and (not in_plain or i + 1 >= n or inner[i + 1] in (" ", "\t", "\r", "\n", ",", "[", "]", "{", "}")):
            in_plain = False
            cur.append(ch)
        else:
            if ch not in (" ", "\t", "\r", "\n"):
                in_plain = True
            cur.append(ch)
        i += 1
    parts.append("".join(cur))
    return parts


def _strip_yaml_node_props(raw_val: str) -> Tuple[Optional[str], str]:
    """Strip leading YAML 1.2 node properties (`&anchor` and `!<tag>`) from a value expression."""
    s = raw_val.lstrip()
    anchor_name: Optional[str] = None
    for _ in range(2):
        if s.startswith("&"):
            m_a = re.match(r"^&([^\s,\[\]\{\}]+)(?:[ \t]+(.*))?$", s, flags=re.S)
            if not m_a:
                break
            anchor_name = m_a.group(1)
            s = (m_a.group(2) or "").lstrip()
        elif s.startswith("!") and not s.startswith("!="):
            m_t = re.match(r"^!(?:![A-Za-z0-9_-]+|<[^>]+>|[A-Za-z0-9_.-]*)(?:[ \t]+(.*))?$", s, flags=re.S)
            if not m_t:
                break
            s = (m_t.group(1) or "").lstrip()
        else:
            break
    return anchor_name, s


def _extract_yaml_alias_name(raw_val: str) -> Optional[str]:
    s = _strip_yaml_line_comment(raw_val).strip()
    if s.startswith("*"):
        m_al = re.match(r"^\*([^\s,\[\]\{\}#]+)$", s)
        if m_al:
            return m_al.group(1)
    return None


def _split_yaml_flow_seq(inner: str, anchors: Optional[Dict[str, object]] = None) -> List[str]:
    items: List[str] = []
    for raw_part in _split_yaml_top_level(inner, ","):
        p_strip = raw_part.strip()
        if not p_strip:
            continue
        al_nm = _extract_yaml_alias_name(p_strip)
        if al_nm and anchors is not None and al_nm in anchors:
            av = anchors[al_nm]
            if isinstance(av, list):
                items.extend(str(x) for x in av if str(x))
                continue
            if isinstance(av, str) and av:
                items.append(av)
                continue
        anch_nm, rest_part = _strip_yaml_node_props(p_strip)
        tok = _strip_yaml_inline_comment_and_quotes(rest_part)
        if anch_nm and anchors is not None and tok:
            anchors[anch_nm] = tok
        if tok:
            items.append(tok)
    return items


def _consume_balanced_yaml_flow(
    lines: List[str],
    start_idx: int,
    first_rest: str,
    open_ch: str,
    close_ch: str,
) -> Tuple[Optional[str], int]:
    buf: List[str] = []
    q = ""
    in_plain = False
    depth = 0
    started = False
    idx = start_idx
    n = len(lines)
    while idx < n:
        seg = first_rest if idx == start_idx else lines[idx]
        i = 0
        while i < len(seg):
            ch = seg[i]
            if q:
                if q == '"' and ch == "\\" and i + 1 < len(seg):
                    buf.append(ch)
                    buf.append(seg[i + 1])
                    i += 2
                    continue
                if q == "'" and ch == "'" and i + 1 < len(seg) and seg[i + 1] == "'":
                    buf.append("''")
                    i += 2
                    continue
                if ch == q:
                    q = ""
                    in_plain = False
                buf.append(ch)
                i += 1
                continue
            if ch == "#" and (i == 0 or seg[i - 1] in (" ", "\t")):
                break
            if ch in ('"', "'") and not in_plain:
                q = ch
                if started:
                    buf.append(ch)
            elif ch == open_ch:
                depth += 1
                started = True
                in_plain = False
                if depth > 1:
                    buf.append(ch)
            elif ch == close_ch:
                depth -= 1
                in_plain = False
                if depth < 0:
                    return None, n
                if depth == 0 and started:
                    trailing = _strip_yaml_line_comment(seg[i + 1 :]).strip()
                    if trailing:
                        return None, n
                    return "".join(buf), idx + 1
                buf.append(ch)
            elif ch in (",", "[", "]", "{", "}"):
                in_plain = False
                if started:
                    buf.append(ch)
            elif ch == ":" and (not in_plain or i + 1 >= len(seg) or seg[i + 1] in (" ", "\t", "\r", "\n", ",", "[", "]", "{", "}")):
                in_plain = False
                if started:
                    buf.append(ch)
            else:
                if ch not in (" ", "\t", "\r", "\n"):
                    in_plain = True
                if started:
                    buf.append(ch)
            i += 1
        if started:
            buf.append("\n")
        idx += 1
    return None, n


def _parse_yaml_flow_map_entries(flow_inner: str) -> Optional[List[Tuple[str, str]]]:
    entries: List[Tuple[str, str]] = []
    for entry in _split_yaml_top_level(flow_inner, ","):
        s = _strip_yaml_line_comment(entry).strip()
        if not s:
            continue
        parts = _split_yaml_top_level(s, ":")
        if len(parts) < 2:
            _, s_clean = _strip_yaml_node_props(s)
            key = _strip_yaml_inline_comment_and_quotes(s_clean)
            if not key or any(c in key for c in ("{", "}", "[", "]")):
                return None
            entries.append((key, "~"))
            continue
        raw_k = parts[0].strip()
        val_raw = ":".join(parts[1:]).strip()
        _, raw_k_clean = _strip_yaml_node_props(raw_k)
        key = _strip_yaml_inline_comment_and_quotes(raw_k_clean)
        if not key:
            return None
        entries.append((key, val_raw))
    return entries


def _parse_flow_map_push_filters(
    flow_inner: str,
    anchors: Optional[Dict[str, object]] = None,
) -> Tuple[bool, bool, bool, bool, List[str], List[str]]:
    saw_tags = False
    saw_ignore = False
    saw_branches = False
    tag_pats: List[str] = []
    ignore_pats: List[str] = []
    parsed_entries = _parse_yaml_flow_map_entries(flow_inner)
    if parsed_entries is None:
        return False, False, False, False, [], []
    for key, val_raw_orig in parsed_entries:
        if key == "<<":
            al_m = _extract_yaml_alias_name(val_raw_orig)
            if al_m and anchors and isinstance(anchors.get(al_m), dict):
                for mk, mv in anchors[al_m].items():  # type: ignore[union-attr]
                    if mk in ("branches", "branches-ignore"):
                        saw_branches = True
                    elif mk == "tags" and isinstance(mv, list):
                        saw_tags = True
                        tag_pats.extend(str(x) for x in mv)
                    elif mk == "tags-ignore" and isinstance(mv, list):
                        saw_ignore = True
                        ignore_pats.extend(str(x) for x in mv)
            continue
        if key in ("branches", "branches-ignore"):
            saw_branches = True
            continue
        if key not in ("tags", "tags-ignore"):
            continue
        if key == "tags":
            saw_tags = True
            dest = tag_pats
        else:
            saw_ignore = True
            dest = ignore_pats
        al_nm = _extract_yaml_alias_name(val_raw_orig)
        if al_nm and anchors is not None and al_nm in anchors:
            av = anchors[al_nm]
            if isinstance(av, list):
                dest.extend(str(x) for x in av if str(x))
                continue
            if isinstance(av, str) and av:
                dest.append(av)
                continue
        anch_nm, val_raw = _strip_yaml_node_props(val_raw_orig)
        if val_raw.startswith("["):
            inner_seq, _ = _consume_balanced_yaml_flow([val_raw], 0, val_raw, "[", "]")
            if inner_seq is None:
                return False, False, False, False, [], []
            seq_vals = _split_yaml_flow_seq(inner_seq, anchors)
            if anch_nm and anchors is not None:
                anchors[anch_nm] = list(seq_vals)
            dest.extend(seq_vals)
        elif val_raw and val_raw not in ("~", "null"):
            tok = _strip_yaml_inline_comment_and_quotes(val_raw)
            if anch_nm and anchors is not None and tok:
                anchors[anch_nm] = tok
            if tok:
                dest.append(tok)
    if saw_tags and saw_ignore:
        return False, False, False, False, [], []
    if saw_tags or saw_ignore:
        return True, False, saw_tags, saw_ignore, tag_pats, ignore_pats
    if saw_branches:
        return False, False, False, False, [], []
    return True, True, False, False, [], []


def _parse_on_flow_map(
    on_inner: str,
    anchors: Optional[Dict[str, object]] = None,
) -> Tuple[bool, bool, bool, bool, List[str], List[str]]:
    parsed_entries = _parse_yaml_flow_map_entries(on_inner)
    if parsed_entries is None:
        return False, False, False, False, [], []
    for key, p_val_orig in parsed_entries:
        if key == "push":
            al_nm = _extract_yaml_alias_name(p_val_orig)
            if al_nm and anchors is not None and al_nm in anchors:
                av = anchors[al_nm]
                if av in ("", "~", "null"):
                    return True, True, False, False, [], []
                if isinstance(av, str) and av.startswith("{"):
                    p_inner, _ = _consume_balanced_yaml_flow([av], 0, av, "{", "}")
                    return _parse_flow_map_push_filters(p_inner, anchors) if p_inner is not None else (False, False, False, False, [], [])
            _, p_val = _strip_yaml_node_props(p_val_orig)
            if p_val in ("", "~", "null"):
                return True, True, False, False, [], []
            if p_val.startswith("{"):
                p_inner, _ = _consume_balanced_yaml_flow([p_val], 0, p_val, "{", "}")
                if p_inner is None:
                    return False, False, False, False, [], []
                return _parse_flow_map_push_filters(p_inner, anchors)
            return False, False, False, False, [], []
    return False, False, False, False, [], []


def _match_yaml_key_line(clean_str: str) -> Optional[Tuple[str, str]]:
    s = clean_str.strip()
    if not s or s == "-" or s.startswith(("- ", "-\t", "{", "[")):
        return None
    if s[0] in ('"', "'"):
        q = s[0]
        i = 1
        while i < len(s):
            if q == '"' and s[i] == "\\" and i + 1 < len(s):
                i += 2
                continue
            if s[i] == q:
                if q == "'" and i + 1 < len(s) and s[i + 1] == "'":
                    i += 2
                    continue
                after_q = s[i + 1 :].lstrip()
                if not after_q.startswith(":"):
                    return None
                rest = after_q[1:]
                if rest and not rest[0].isspace():
                    return None
                key = _strip_yaml_inline_comment_and_quotes(s[: i + 1])
                return (key, rest.strip()) if key else None
            i += 1
        return None
    m = re.match(r"^([A-Za-z0-9_.-]+)\s*:(?:\s+(.*))?$", s)
    if not m:
        return None
    return m.group(1), (m.group(2) or "").strip()


def _raw_after_colon_without_props(raw_line: str, fallback_clean: str) -> str:
    if ":" not in raw_line:
        _, s = _strip_yaml_node_props(fallback_clean)
        return s
    q = ""
    for ci, ch in enumerate(raw_line):
        if q:
            if q == '"' and ch == "\\":
                continue
            if ch == q:
                q = ""
            continue
        if ch in ('"', "'"):
            q = ch
            continue
        if ch == ":" and (ci + 1 >= len(raw_line) or raw_line[ci + 1].isspace()):
            after_c = raw_line[ci + 1 :].strip()
            _, stripped_p = _strip_yaml_node_props(after_c)
            return stripped_p
    _, s = _strip_yaml_node_props(fallback_clean)
    return s


def _collect_yaml_anchors(raw_lines: List[str]) -> Dict[str, object]:
    """Collect YAML anchors (`&name`) for scalars, flow sequences/mappings, and block sequences/mappings outside block scalars."""
    anchors: Dict[str, object] = {}
    n = len(raw_lines)
    idx = 0
    while idx < n:
        rln = raw_lines[idx]
        if not rln.strip() or rln.lstrip().startswith("#"):
            idx += 1
            continue
        ind = _yaml_line_indent(rln)
        cln = _strip_yaml_line_comment(rln).strip()
        if not cln:
            idx += 1
            continue
        val_part = ""
        raw_val_part = ""
        kv = _match_yaml_key_line(cln)
        if kv:
            val_part = kv[1]
            if ":" in rln:
                raw_val_part = rln.split(":", 1)[1].strip()
        elif cln == "-" or cln.startswith(("- ", "-\t")):
            val_part = cln[1:].strip()
            raw_val_part = rln.lstrip()[1:].strip()
        else:
            val_part = cln
            raw_val_part = rln.strip()

        if val_part and (val_part.startswith(("|", ">")) or re.match(r"^[&!][^\s]+[ \t]+[|>]", val_part)):
            anch_b, after_p = _strip_yaml_node_props(val_part)
            if after_p.startswith(("|", ">")):
                _, raw_after_p = _strip_yaml_node_props(raw_val_part)
                sc_val, next_i = _consume_yaml_scalar(raw_lines, idx, ind, raw_after_p)
                if anch_b:
                    anchors[anch_b] = sc_val
                idx = max(idx + 1, next_i)
                continue

        anch_nm, rest_clean = _strip_yaml_node_props(val_part)
        if not anch_nm:
            idx += 1
            continue
        if rest_clean.startswith("["):
            seq_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, rest_clean, "[", "]")
            if seq_in is not None:
                anchors[anch_nm] = _split_yaml_flow_seq(seq_in, anchors)
                idx = max(idx + 1, next_i)
                continue
        elif rest_clean.startswith("{"):
            fl_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, rest_clean, "{", "}")
            if fl_in is not None:
                mp: Dict[str, object] = {}
                for ek, ev in _parse_yaml_flow_map_entries(fl_in) or []:
                    _, ev_c = _strip_yaml_node_props(ev)
                    if ev_c.startswith("["):
                        si, _ = _consume_balanced_yaml_flow([ev_c], 0, ev_c, "[", "]")
                        mp[ek] = _split_yaml_flow_seq(si, anchors) if si is not None else []
                    else:
                        mp[ek] = "" if ev_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(ev_c)
                anchors[anch_nm] = mp
                idx = max(idx + 1, next_i)
                continue
        elif rest_clean:
            _, raw_after_p = _strip_yaml_node_props(raw_val_part)
            sc_v, next_i = _consume_yaml_scalar(raw_lines, idx, ind, raw_after_p)
            anchors[anch_nm] = sc_v.strip()
            idx = max(idx + 1, next_i)
            continue
        else:
            pk = idx + 1
            while pk < n and (not raw_lines[pk].strip() or raw_lines[pk].lstrip().startswith("#")):
                pk += 1
            if pk < n:
                pk_raw = raw_lines[pk]
                pk_ind = _yaml_line_indent(pk_raw)
                pk_clean = _strip_yaml_line_comment(pk_raw).strip()
                if pk_ind > ind or (pk_ind == ind and (pk_clean == "-" or pk_clean.startswith(("- ", "-\t"))) and kv is not None):
                    if pk_clean.startswith("["):
                        seq_in, next_i = _consume_balanced_yaml_flow(raw_lines, pk, pk_clean, "[", "]")
                        if seq_in is not None:
                            anchors[anch_nm] = _split_yaml_flow_seq(seq_in, anchors)
                            idx = max(pk + 1, next_i)
                            continue
                    if pk_clean.startswith("{"):
                        fl_in, next_i = _consume_balanced_yaml_flow(raw_lines, pk, pk_clean, "{", "}")
                        if fl_in is not None:
                            anchors[anch_nm] = "{" + fl_in + "}"
                            idx = max(pk + 1, next_i)
                            continue
                    if pk_clean == "-" or pk_clean.startswith(("- ", "-\t")):
                        seq_items: List[str] = []
                        si_idx = pk
                        seq_base = pk_ind
                        while si_idx < n:
                            sl_r = raw_lines[si_idx]
                            if not sl_r.strip() or sl_r.lstrip().startswith("#"):
                                si_idx += 1
                                continue
                            sl_i = _yaml_line_indent(sl_r)
                            sl_c = _strip_yaml_line_comment(sl_r).strip()
                            sl_dash = sl_c == "-" or sl_c.startswith(("- ", "-\t"))
                            if sl_i < seq_base or (sl_i == seq_base and not sl_dash):
                                break
                            if sl_dash and sl_i == seq_base:
                                raw_it = sl_r.lstrip()[1:].strip()
                                it_al = _extract_yaml_alias_name(raw_it)
                                if it_al and it_al in anchors:
                                    av = anchors[it_al]
                                    if isinstance(av, list):
                                        seq_items.extend(str(x) for x in av)
                                    elif isinstance(av, str) and av:
                                        seq_items.append(av)
                                    si_idx += 1
                                else:
                                    it_anch, raw_it_np = _strip_yaml_node_props(raw_it)
                                    v_it, nx_si = _consume_yaml_scalar(raw_lines, si_idx, sl_i, raw_it_np)
                                    if v_it.strip():
                                        if it_anch:
                                            anchors[it_anch] = v_it.strip()
                                        seq_items.append(v_it.strip())
                                    si_idx = max(si_idx + 1, nx_si)
                            else:
                                si_idx += 1
                        anchors[anch_nm] = seq_items
                        idx = pk
                        continue
                    if _match_yaml_key_line(pk_clean) is not None:
                        blk_map: Dict[str, object] = {}
                        mi = pk
                        map_ind = pk_ind
                        while mi < n:
                            ml_r = raw_lines[mi]
                            if not ml_r.strip() or ml_r.lstrip().startswith("#"):
                                mi += 1
                                continue
                            ml_i = _yaml_line_indent(ml_r)
                            if ml_i < map_ind:
                                break
                            if ml_i > map_ind:
                                mi += 1
                                continue
                            ml_c = _strip_yaml_line_comment(ml_r).strip()
                            mkv = _match_yaml_key_line(ml_c)
                            if not mkv:
                                break
                            mk_k, mk_rest_orig = mkv
                            _, mk_rest = _strip_yaml_node_props(mk_rest_orig)
                            if mk_rest.startswith("["):
                                si, nx_m = _consume_balanced_yaml_flow(raw_lines, mi, mk_rest, "[", "]")
                                blk_map[mk_k] = _split_yaml_flow_seq(si, anchors) if si is not None else []
                                mi = max(mi + 1, nx_m)
                            elif mk_rest.startswith("{"):
                                fi, nx_m = _consume_balanced_yaml_flow(raw_lines, mi, mk_rest, "{", "}")
                                if fi is not None:
                                    sub_d: Dict[str, str] = {}
                                    for wk, wv in _parse_yaml_flow_map_entries(fi) or []:
                                        _, wv_c = _strip_yaml_node_props(wv)
                                        sub_d[wk] = "" if wv_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(wv_c)
                                    blk_map[mk_k] = sub_d
                                mi = max(mi + 1, nx_m)
                            else:
                                raw_m_after = _raw_after_colon_without_props(ml_r, mk_rest_orig)
                                if raw_m_after:
                                    mv_s, nx_m = _consume_yaml_scalar(raw_lines, mi, ml_i, raw_m_after)
                                    blk_map[mk_k] = mv_s
                                    mi = max(mi + 1, nx_m)
                                else:
                                    mi += 1
                        anchors[anch_nm] = blk_map
                        idx = pk
                        continue
        idx += 1
    return anchors


def _extract_on_push_tag_filters(
    raw_lines: List[str],
    anchors: Optional[Dict[str, object]] = None,
) -> Tuple[bool, bool, bool, bool, List[str], List[str]]:
    if anchors is None:
        anchors = _collect_yaml_anchors(raw_lines)
    no_match: Tuple[bool, bool, bool, bool, List[str], List[str]] = (False, False, False, False, [], [])
    unrestricted: Tuple[bool, bool, bool, bool, List[str], List[str]] = (True, True, False, False, [], [])
    n = len(raw_lines)
    idx = 0
    while idx < n:
        rln = raw_lines[idx]
        if not rln.strip() or rln.lstrip().startswith("#"):
            idx += 1
            continue
        if _yaml_line_indent(rln) == 0:
            cln = _strip_yaml_line_comment(rln)
            kv = _match_yaml_key_line(cln)
            if kv and kv[0] == "on":
                rest_orig = kv[1]
                on_al = _extract_yaml_alias_name(rest_orig)
                if on_al and on_al in anchors:
                    av_on = anchors[on_al]
                    if av_on == "push":
                        return unrestricted
                    if isinstance(av_on, list):
                        return unrestricted if "push" in av_on else no_match
                _, rest = _strip_yaml_node_props(rest_orig)
                if rest == "push":
                    return unrestricted
                if rest.startswith("["):
                    seq_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, rest, "[", "]")
                    if seq_inner is None:
                        return no_match
                    events = _split_yaml_flow_seq(seq_inner, anchors)
                    return unrestricted if "push" in events else no_match
                if rest.startswith("{"):
                    on_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, rest, "{", "}")
                    return _parse_on_flow_map(on_inner, anchors) if on_inner is not None else no_match
                if rest:
                    raw_on_after = _raw_after_colon_without_props(rln, rest_orig)
                    ev_sc, _ = _consume_yaml_scalar(raw_lines, idx, 0, raw_on_after)
                    return unrestricted if ev_sc.strip() == "push" else no_match
                idx += 1
                on_child_ind: Optional[int] = None
                on_is_seq = False
                while idx < n:
                    sub_raw = raw_lines[idx]
                    if not sub_raw.strip() or sub_raw.lstrip().startswith("#"):
                        idx += 1
                        continue
                    sub_ind = _yaml_line_indent(sub_raw)
                    sub_clean = _strip_yaml_line_comment(sub_raw).strip()
                    if not sub_clean:
                        idx += 1
                        continue
                    sub_is_dash = sub_clean == "-" or sub_clean.startswith(("- ", "-\t"))
                    if sub_ind == 0 and not sub_is_dash:
                        break
                    if on_child_ind is None:
                        _, sub_np = _strip_yaml_node_props(sub_clean)
                        if sub_np.startswith("{"):
                            on_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, sub_np, "{", "}")
                            return _parse_on_flow_map(on_inner, anchors) if on_inner is not None else no_match
                        if sub_np.startswith("["):
                            seq_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, sub_np, "[", "]")
                            if seq_inner is None:
                                return no_match
                            return unrestricted if "push" in _split_yaml_flow_seq(seq_inner, anchors) else no_match
                        if not sub_is_dash and _match_yaml_key_line(sub_clean) is None:
                            _, raw_sub_np = _strip_yaml_node_props(sub_raw.strip())
                            scalar_on, _ = _consume_yaml_scalar(raw_lines, idx, 0, raw_sub_np)
                            return unrestricted if scalar_on.strip() == "push" else no_match
                        on_child_ind = sub_ind
                        on_is_seq = sub_is_dash
                    if sub_ind < on_child_ind:
                        break
                    if on_is_seq and sub_ind == on_child_ind and not sub_is_dash:
                        break
                    if sub_ind > on_child_ind:
                        idx += 1
                        continue
                    if sub_is_dash:
                        raw_dash_rest = sub_raw.lstrip()[1:]
                        _, raw_dash_np = _strip_yaml_node_props(raw_dash_rest)
                        ev_tok, next_i = _consume_yaml_scalar(raw_lines, idx, sub_ind, raw_dash_np)
                        if ev_tok.strip() == "push":
                            return unrestricted
                        idx = max(idx + 1, next_i)
                        continue
                    p_kv = _match_yaml_key_line(sub_clean)
                    if p_kv and p_kv[0] == "push":
                        push_ind = sub_ind
                        push_rest_orig = p_kv[1]
                        push_al = _extract_yaml_alias_name(push_rest_orig)
                        if push_al and push_al in anchors:
                            av_p = anchors[push_al]
                            if av_p in ("", "~", "null"):
                                return unrestricted
                            if isinstance(av_p, dict):
                                s_t = "tags" in av_p
                                s_i = "tags-ignore" in av_p
                                s_b = "branches" in av_p or "branches-ignore" in av_p
                                if s_t and s_i:
                                    return no_match
                                t_p = [str(x) for x in av_p.get("tags", [])] if isinstance(av_p.get("tags"), list) else ([str(av_p["tags"])] if s_t else [])
                                i_p = [str(x) for x in av_p.get("tags-ignore", [])] if isinstance(av_p.get("tags-ignore"), list) else ([str(av_p["tags-ignore"])] if s_i else [])
                                if s_t or s_i:
                                    return True, False, s_t, s_i, t_p, i_p
                                return no_match if s_b else unrestricted
                        _, push_rest = _strip_yaml_node_props(push_rest_orig)
                        if push_rest in ("~", "null"):
                            return unrestricted
                        if push_rest.startswith("{"):
                            p_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, push_rest, "{", "}")
                            return _parse_flow_map_push_filters(p_inner, anchors) if p_inner is not None else no_match
                        if push_rest:
                            return no_match
                        saw_tags = False
                        saw_ignore = False
                        saw_branches = False
                        tag_pats: List[str] = []
                        ignore_pats: List[str] = []
                        push_child_ind: Optional[int] = None
                        idx += 1
                        while idx < n:
                            pln_raw = raw_lines[idx]
                            if not pln_raw.strip() or pln_raw.lstrip().startswith("#"):
                                idx += 1
                                continue
                            p_ind = _yaml_line_indent(pln_raw)
                            if p_ind <= push_ind:
                                break
                            p_clean = _strip_yaml_line_comment(pln_raw).strip()
                            if not p_clean:
                                idx += 1
                                continue
                            if push_child_ind is None:
                                _, p_np = _strip_yaml_node_props(p_clean)
                                if p_np.startswith("{"):
                                    p_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, p_np, "{", "}")
                                    return _parse_flow_map_push_filters(p_inner, anchors) if p_inner is not None else no_match
                                push_child_ind = p_ind
                            if p_ind != push_child_ind:
                                idx += 1
                                continue
                            f_kv = _match_yaml_key_line(p_clean)
                            if not f_kv:
                                idx += 1
                                continue
                            key, k_rest_orig = f_kv
                            if key == "<<":
                                al_m = _extract_yaml_alias_name(k_rest_orig)
                                if al_m and isinstance(anchors.get(al_m), dict):
                                    for mk, mv in anchors[al_m].items():  # type: ignore[union-attr]
                                        if mk in ("branches", "branches-ignore"):
                                            saw_branches = True
                                        elif mk == "tags":
                                            saw_tags = True
                                            tag_pats.extend([str(x) for x in mv] if isinstance(mv, list) else [str(mv)])
                                        elif mk == "tags-ignore":
                                            saw_ignore = True
                                            ignore_pats.extend([str(x) for x in mv] if isinstance(mv, list) else [str(mv)])
                                idx += 1
                                continue
                            if key in ("branches", "branches-ignore"):
                                saw_branches = True
                                idx += 1
                                continue
                            if key not in ("tags", "tags-ignore"):
                                idx += 1
                                continue
                            if key == "tags":
                                saw_tags = True
                                dest = tag_pats
                            else:
                                saw_ignore = True
                                dest = ignore_pats
                            k_al = _extract_yaml_alias_name(k_rest_orig)
                            if k_al and k_al in anchors:
                                av_k = anchors[k_al]
                                if isinstance(av_k, list):
                                    dest.extend(str(x) for x in av_k if str(x))
                                elif isinstance(av_k, str) and av_k:
                                    dest.append(av_k)
                                idx += 1
                                continue
                            _, k_rest = _strip_yaml_node_props(k_rest_orig)
                            if k_rest.startswith("["):
                                seq_inner, next_i = _consume_balanced_yaml_flow(raw_lines, idx, k_rest, "[", "]")
                                if seq_inner is None:
                                    return no_match
                                dest.extend(_split_yaml_flow_seq(seq_inner, anchors))
                                idx = next_i
                            elif k_rest:
                                raw_k_after = _raw_after_colon_without_props(pln_raw, k_rest_orig)
                                v, next_i = _consume_yaml_scalar(raw_lines, idx, p_ind, raw_k_after)
                                if v.strip():
                                    dest.append(v.strip())
                                idx = max(idx + 1, next_i)
                            else:
                                idx += 1
                                peek_i = idx
                                while peek_i < n and (not raw_lines[peek_i].strip() or raw_lines[peek_i].lstrip().startswith("#")):
                                    peek_i += 1
                                if peek_i < n:
                                    pk_raw = raw_lines[peek_i]
                                    pk_ind = _yaml_line_indent(pk_raw)
                                    pk_clean = _strip_yaml_line_comment(pk_raw).strip()
                                    pk_al = _extract_yaml_alias_name(pk_clean)
                                    if pk_ind > p_ind and pk_al and pk_al in anchors:
                                        av_pk = anchors[pk_al]
                                        if isinstance(av_pk, list):
                                            dest.extend(str(x) for x in av_pk if str(x))
                                        elif isinstance(av_pk, str) and av_pk:
                                            dest.append(av_pk)
                                        idx = peek_i + 1
                                        continue
                                    _, pk_np = _strip_yaml_node_props(pk_clean)
                                    if pk_ind > p_ind and pk_np.startswith("["):
                                        seq_inner, next_i = _consume_balanced_yaml_flow(raw_lines, peek_i, pk_np, "[", "]")
                                        if seq_inner is None:
                                            return no_match
                                        dest.extend(_split_yaml_flow_seq(seq_inner, anchors))
                                        idx = next_i
                                        continue
                                    pk_is_dash = pk_clean == "-" or pk_clean.startswith(("- ", "-\t"))
                                    if pk_ind > p_ind and not pk_is_dash and _match_yaml_key_line(pk_clean) is None:
                                        _, pk_raw_np = _strip_yaml_node_props(pk_raw.strip())
                                        v_sc, next_i = _consume_yaml_scalar(raw_lines, peek_i, p_ind, pk_raw_np)
                                        if v_sc.strip():
                                            dest.append(v_sc.strip())
                                        idx = max(peek_i + 1, next_i)
                                        continue
                                while idx < n:
                                    sln_raw = raw_lines[idx]
                                    if not sln_raw.strip() or sln_raw.lstrip().startswith("#"):
                                        idx += 1
                                        continue
                                    s_ind = _yaml_line_indent(sln_raw)
                                    s_clean = _strip_yaml_line_comment(sln_raw).strip()
                                    s_is_dash = s_clean == "-" or s_clean.startswith(("- ", "-\t"))
                                    if s_ind < p_ind or (s_ind == p_ind and not s_is_dash):
                                        break
                                    if s_is_dash:
                                        raw_item_rest = sln_raw.lstrip()[1:]
                                        it_al = _extract_yaml_alias_name(raw_item_rest)
                                        if it_al and it_al in anchors:
                                            av_it = anchors[it_al]
                                            if isinstance(av_it, list):
                                                dest.extend(str(x) for x in av_it if str(x))
                                            elif isinstance(av_it, str) and av_it:
                                                dest.append(av_it)
                                            idx += 1
                                            continue
                                        _, raw_item_np = _strip_yaml_node_props(raw_item_rest)
                                        v, next_i = _consume_yaml_scalar(raw_lines, idx, s_ind, raw_item_np)
                                        if v.strip():
                                            dest.append(v.strip())
                                        idx = max(idx + 1, next_i)
                                    else:
                                        break
                        if saw_tags and saw_ignore:
                            return no_match
                        if saw_tags or saw_ignore:
                            return True, False, saw_tags, saw_ignore, tag_pats, ignore_pats
                        if saw_branches:
                            return no_match
                        return unrestricted
                    idx += 1
                return no_match
        idx += 1
    return no_match


def _gh_ref_pattern_match(tag: str, pat: str) -> bool:
    atoms: List[str] = []
    quantifiable: List[bool] = []
    i = 0
    n = len(pat)
    while i < n:
        if i == 0 and pat.startswith("**/"):
            atoms.append("(?:.*/)?")
            quantifiable.append(False)
            i += 3
        elif pat.startswith("/**/", i):
            atoms.append("/(?:.*/)?")
            quantifiable.append(False)
            i += 4
        elif pat.startswith("**", i):
            atoms.append(".*")
            quantifiable.append(False)
            i += 2
        elif pat[i] == "*":
            atoms.append("[^/]*")
            quantifiable.append(False)
            i += 1
        elif pat[i] in ("?", "+"):
            if atoms and quantifiable[-1]:
                atoms[-1] = atoms[-1] + pat[i]
                quantifiable[-1] = False
            else:
                atoms.append("[^/]?" if pat[i] == "?" else re.escape("+"))
                quantifiable.append(False)
            i += 1
        elif pat[i] == "[":
            j = i + 1
            if j < n and pat[j] in ("!", "^"):
                j += 1
            if j < n and pat[j] == "]":
                j += 1
            while j < n and pat[j] != "]":
                j += 1
            if j < n:
                inner = pat[i + 1 : j]
                if inner.startswith("!"):
                    inner = "^" + inner[1:]
                inner_safe = inner.replace("\\", "\\\\")
                cls_expr = f"[{inner_safe}]"
                try:
                    re.compile(cls_expr)
                    atoms.append(cls_expr)
                    quantifiable.append(True)
                    i = j + 1
                    continue
                except re.error:
                    pass
            atoms.append(re.escape("["))
            quantifiable.append(True)
            i += 1
        elif pat[i] == "\\" and i + 1 < n:
            atoms.append(re.escape(pat[i + 1]))
            quantifiable.append(True)
            i += 2
        else:
            atoms.append(re.escape(pat[i]))
            quantifiable.append(True)
            i += 1
    rx = "^" + "".join(atoms) + "$"
    return re.match(rx, tag) is not None


def _split_gh_expr_top(expr: str, op: str) -> List[str]:
    parts: List[str] = []
    cur: List[str] = []
    q = ""
    p_depth = 0
    i = 0
    n = len(expr)
    op_len = len(op)
    while i < n:
        ch = expr[i]
        if q:
            cur.append(ch)
            if q == "'" and ch == "'" and i + 1 < n and expr[i + 1] == "'":
                cur.append("'")
                i += 2
                continue
            if q == '"' and ch == "\\" and i + 1 < n:
                cur.append(expr[i + 1])
                i += 2
                continue
            if ch == q:
                q = ""
            i += 1
            continue
        if ch in ("'", '"'):
            q = ch
            cur.append(ch)
            i += 1
        elif ch == "(":
            p_depth += 1
            cur.append(ch)
            i += 1
        elif ch == ")":
            p_depth = max(0, p_depth - 1)
            cur.append(ch)
            i += 1
        elif p_depth == 0 and expr.startswith(op, i):
            parts.append("".join(cur))
            cur = []
            i += op_len
        else:
            cur.append(ch)
            i += 1
    parts.append("".join(cur))
    return parts


def _unwrap_gh_expr(raw_expr: str) -> str:
    s = raw_expr.strip()
    if s.startswith("${{") and s.endswith("}}"):
        mid = s[3:-2]
        if "${{" not in mid and "}}" not in mid:
            s = mid.strip()
    while s.startswith("(") and s.endswith(")"):
        depth = 0
        q = ""
        matched_outer = True
        for idx, ch in enumerate(s):
            if q:
                if ch == q:
                    q = ""
                continue
            if ch in ("'", '"'):
                q = ch
            elif ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and idx < len(s) - 1:
                    matched_outer = False
                    break
        if matched_outer and depth == 0:
            s = s[1:-1].strip()
        else:
            break
    return s


def _parse_gh_expr_str_lit(tok: str) -> Optional[str]:
    s = tok.strip()
    if len(s) >= 2 and s[0] == "'" and s[-1] == "'":
        inner = s[1:-1]
        if "'" not in inner.replace("''", ""):
            return inner.replace("''", "'")
    if len(s) >= 2 and s[0] == '"' and s[-1] == '"':
        dec = _unescape_yaml_double_quoted_inner(s[1:-1])
        if dec is not None:
            return dec
    return None


def _norm_gh_ctx_ref(raw_tok: str) -> str:
    s = _unwrap_gh_expr(raw_tok)
    s = re.sub(
        r"""\[\s*(?:'([^']*(?:''[^']*)*)'|"([^"\\]*(?:\\.[^"\\]*)*)")\s*\]""",
        lambda m: "." + (
            m.group(1).replace("''", "'")
            if m.group(1) is not None
            else (_unescape_yaml_double_quoted_inner(m.group(2)) or m.group(2))
        ),
        s,
    )
    s = re.sub(r"\s*\.\s*", ".", s)
    return s.strip().lower()


def _resolve_gha_template_str(
    raw_s: str,
    norm_tag: str,
    allow_repo_placeholder: bool = False,
    repo_slug: str = "",
) -> Tuple[str, bool]:
    """Expand deterministic `${{ ... }}` tag-push expressions; replace unknown ones with `__GHA_EXPR__`."""
    if "${{" not in raw_s:
        return raw_s, False
    ctx_always = {
        "github.event_name": "push",
        "github.ref_type": "tag",
        "github.base_ref": "",
        "github.head_ref": "",
    }
    ctx_tag = {
        "github.ref": f"refs/tags/{norm_tag}",
        "github.event.ref": f"refs/tags/{norm_tag}",
        "github.ref_name": norm_tag,
    }
    slug_clean = repo_slug.strip().strip("/")
    if "/" in slug_clean:
        cur_owner, cur_repo_nm = slug_clean.split("/", 1)
        cur_full_repo = f"{cur_owner}/{cur_repo_nm}"
    else:
        cur_owner = "__CURRENT_OWNER__"
        cur_repo_nm = "__CURRENT_REPO_NAME__"
        cur_full_repo = "__CURRENT_REPO__"
    out: List[str] = []
    has_unknown = False
    i = 0
    n = len(raw_s)
    while i < n:
        pos = raw_s.find("${{", i)
        if pos == -1:
            out.append(raw_s[i:])
            break
        out.append(raw_s[i:pos])
        j = pos + 3
        eq = ""
        found_close = False
        while j < n:
            ec = raw_s[j]
            if eq:
                if eq == "'" and ec == "'" and j + 1 < n and raw_s[j + 1] == "'":
                    j += 2
                    continue
                if eq == '"' and ec == "\\" and j + 1 < n:
                    j += 2
                    continue
                if ec == eq:
                    eq = ""
                j += 1
                continue
            if ec in ("'", '"'):
                eq = ec
                j += 1
                continue
            if raw_s.startswith("}}", j):
                inner_expr = raw_s[pos + 3 : j]
                unwrapped_in = _unwrap_gh_expr(inner_expr)
                norm_k = _norm_gh_ctx_ref(inner_expr)
                lit_v = _parse_gh_expr_str_lit(unwrapped_in)
                if norm_k in ctx_always:
                    out.append(ctx_always[norm_k])
                elif norm_k in ctx_tag and norm_tag:
                    out.append(ctx_tag[norm_k])
                elif lit_v is not None:
                    out.append(lit_v)
                elif re.fullmatch(r"[+-]?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?", unwrapped_in):
                    out.append(unwrapped_in)
                elif unwrapped_in.lower() in ("null", "true", "false"):
                    out.append("" if unwrapped_in.lower() == "null" else unwrapped_in.lower())
                elif allow_repo_placeholder and norm_k in ("github.repository", "github.event.repository.full_name"):
                    out.append(cur_full_repo)
                elif allow_repo_placeholder and norm_k in ("github.repository_owner", "github.event.repository.owner.login", "github.event.repository.owner.name", "github.actor"):
                    out.append(cur_owner if norm_k != "github.actor" else "octocat")
                elif allow_repo_placeholder and norm_k == "github.event.repository.name":
                    out.append(cur_repo_nm)
                else:
                    out.append("__GHA_EXPR__")
                    has_unknown = True
                i = j + 2
                found_close = True
                break
            j += 1
        if not found_close:
            out.append("__GHA_EXPR__")
            has_unknown = True
            break
    return "".join(out), has_unknown


def _eval_gh_if_tri_on_tag_push(raw_expr: str, tag: str) -> Optional[bool]:
    """Return True/False when GitHub Actions `if:` statically evaluates to truthy/falsy on a push of `tag`, else None."""
    s = _unwrap_gh_expr(raw_expr)
    if not s:
        return None
    if "${{" in s:
        if s.count("${{") == 1 and s.startswith("${{") and s.endswith("}}"):
            s = _unwrap_gh_expr(s)
        else:
            s_clean = re.sub(r"\$\{\{\s*(.*?)\s*\}\}", r"(\1)", s)
            if "${{" not in s_clean and "}}" not in s_clean:
                s = _unwrap_gh_expr(s_clean)

    or_parts = _split_gh_expr_top(s, "||")
    if len(or_parts) > 1:
        vals = [_eval_gh_if_tri_on_tag_push(p, tag) for p in or_parts]
        if any(v is True for v in vals):
            return True
        if all(v is False for v in vals):
            return False
        return None

    and_parts = _split_gh_expr_top(s, "&&")
    if len(and_parts) > 1:
        vals = [_eval_gh_if_tri_on_tag_push(p, tag) for p in and_parts]
        if any(v is False for v in vals):
            return False
        if all(v is True for v in vals):
            return True
        return None

    if s.startswith("!") and not s.startswith("!="):
        sub_v = _eval_gh_if_tri_on_tag_push(s[1:], tag)
        return (not sub_v) if sub_v is not None else None

    low = s.lower()
    if low in ("false", "0", "null"):
        return False
    if low in ("true", "always()", "success()"):
        return True
    lit_self = _parse_gh_expr_str_lit(s)
    if lit_self is not None:
        return bool(lit_self)

    ctx = {
        "github.event_name": "push",
        "github.ref_type": "tag",
        "github.ref": f"refs/tags/{tag}",
        "github.event.ref": f"refs/tags/{tag}",
        "github.ref_name": tag,
        "github.base_ref": "",
        "github.head_ref": "",
    }
    s_ctx_norm = _norm_gh_ctx_ref(s)
    if s_ctx_norm in ctx:
        return bool(ctx[s_ctx_norm])

    for fn_name in ("startswith", "endswith", "contains"):
        if low.startswith(fn_name + "(") and s.endswith(")"):
            arg_inner = s[len(fn_name) + 1 : -1]
            args = _split_gh_expr_top(arg_inner, ",")
            if len(args) == 2:
                a0 = _norm_gh_ctx_ref(args[0])
                a1 = _parse_gh_expr_str_lit(_unwrap_gh_expr(args[1]))
                if a0 in ctx and a1 is not None:
                    hay = ctx[a0].lower()
                    ndl = a1.lower()
                    if fn_name == "startswith":
                        return hay.startswith(ndl)
                    if fn_name == "endswith":
                        return hay.endswith(ndl)
                    return ndl in hay

    for op in ("==", "!="):
        cmp_parts = _split_gh_expr_top(s, op)
        if len(cmp_parts) == 2:
            lhs = _unwrap_gh_expr(cmp_parts[0])
            rhs = _unwrap_gh_expr(cmp_parts[1])
            lhs_l = _norm_gh_ctx_ref(lhs)
            rhs_l = _norm_gh_ctx_ref(rhs)
            lhs_lit = _parse_gh_expr_str_lit(lhs)
            rhs_lit = _parse_gh_expr_str_lit(rhs)
            if lhs_l in ctx and rhs_lit is not None:
                eq = ctx[lhs_l].lower() == rhs_lit.lower()
                return eq if op == "==" else (not eq)
            if rhs_l in ctx and lhs_lit is not None:
                eq = ctx[rhs_l].lower() == lhs_lit.lower()
                return eq if op == "==" else (not eq)
    return None


def _gh_if_excludes_tag_push(if_expr: str, tag: str) -> bool:
    if not if_expr or not if_expr.strip():
        return False
    return _eval_gh_if_tri_on_tag_push(if_expr, tag) is False


def _fold_shell_line_continuations(script: str) -> str:
    out: List[str] = []
    q = ""
    i = 0
    n = len(script)
    while i < n:
        ch = script[i]
        if q == "'":
            out.append(ch)
            if ch == "'":
                q = ""
            i += 1
            continue
        if not q and ch == "#" and (not out or out[-1] in (" ", "\t", "\n", "\r", ";", "&", "|", "(", ")")):
            while i < n and script[i] != "\n":
                out.append(script[i])
                i += 1
            continue
        if ch == "\\":
            if i + 1 < n and script[i + 1] == "\n":
                i += 2
                continue
            if i + 2 < n and script[i + 1] == "\r" and script[i + 2] == "\n":
                i += 3
                continue
            if i + 1 < n:
                out.append(ch)
                out.append(script[i + 1])
                i += 2
                continue
        if ch in ("'", '"') and not q:
            q = ch
        elif ch == '"' and q == '"':
            q = ""
        out.append(ch)
        i += 1
    return "".join(out)


def _extract_balanced_cmd_subst(s: str, open_idx: int) -> Tuple[str, int]:
    """Given `s` with `$(` at `open_idx`, return `(inner_script, next_idx_after_close_paren)`."""
    depth = 1
    q = ""
    i = open_idx + 2
    n = len(s)
    buf: List[str] = []
    while i < n:
        ch = s[i]
        if q == "'":
            buf.append(ch)
            if ch == "'":
                q = ""
            i += 1
            continue
        if q == '"':
            if ch == "\\" and i + 1 < n:
                buf.append(ch)
                buf.append(s[i + 1])
                i += 2
                continue
            if ch == '"':
                q = ""
            elif s.startswith("$(", i) and not s.startswith("$((", i):
                _, next_i = _extract_balanced_cmd_subst(s, i)
                buf.append(s[i:next_i])
                i = next_i
                continue
            buf.append(ch)
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            buf.append(ch)
            buf.append(s[i + 1])
            i += 2
            continue
        if ch in ("'", '"'):
            q = ch
            buf.append(ch)
            i += 1
            continue
        if ch == "#" and (i == 0 or s[i - 1] in (" ", "\t", "\n", ";", "&", "|", "(")):
            while i < n and s[i] != "\n":
                i += 1
            continue
        if s.startswith("$(", i):
            depth += 1
            buf.append("$(")
            i += 2
            continue
        if ch == "(":
            depth += 1
            buf.append(ch)
            i += 1
            continue
        if ch == ")":
            depth -= 1
            if depth == 0:
                return "".join(buf), i + 1
            buf.append(ch)
            i += 1
            continue
        buf.append(ch)
        i += 1
    return "".join(buf), n


def _find_unquoted_bash_heredocs_ex(ln: str) -> List[Tuple[bool, str, bool]]:
    """Extract ordered (strip_tabs, delimiter, delimiter_was_quoted) triples for real unquoted Bash heredocs on one line."""
    heredocs: List[Tuple[bool, str, bool]] = []
    q = ""
    arith_depth = 0
    i = 0
    n = len(ln)
    while i < n:
        ch = ln[i]
        if q == "'":
            if ch == "'":
                q = ""
            i += 1
            continue
        if q == '"':
            if ch == "\\" and i + 1 < n:
                i += 2
                continue
            if ch == '"':
                q = ""
            i += 1
            continue
        if ch == "\\" and i + 1 < n:
            i += 2
            continue
        if ch in ("'", '"'):
            q = ch
            i += 1
            continue
        if ch == "#" and (i == 0 or ln[i - 1] in (" ", "\t", ";", "&", "|", "(", ")")):
            break
        if ln[i : i + 2] == "((":
            arith_depth += 1
            i += 2
            continue
        if arith_depth > 0 and ln[i : i + 2] == "))":
            arith_depth -= 1
            i += 2
            continue
        if arith_depth == 0 and ln[i : i + 2] == "<<":
            if (i > 0 and ln[i - 1] == "<") or (i + 2 < n and ln[i + 2] == "<"):
                while i < n and ln[i] == "<":
                    i += 1
                continue
            j = i + 2
            strip_tabs = False
            if j < n and ln[j] == "-":
                strip_tabs = True
                j += 1
            while j < n and ln[j] in (" ", "\t"):
                j += 1
            delim_chars: List[str] = []
            dq = ""
            was_quoted = False
            while j < n:
                c = ln[j]
                if dq == "'":
                    if c == "'":
                        dq = ""
                    else:
                        delim_chars.append(c)
                    j += 1
                    continue
                if dq == '"':
                    if c == '"':
                        dq = ""
                        j += 1
                        continue
                    if c == "\\" and j + 1 < n and ln[j + 1] in ('"', "\\", "$", "`"):
                        delim_chars.append(ln[j + 1])
                        j += 2
                        continue
                    delim_chars.append(c)
                    j += 1
                    continue
                if c in (" ", "\t", "\r", ";", "&", "|", "(", ")", "<", ">"):
                    break
                if c in ("'", '"'):
                    was_quoted = True
                    dq = c
                    j += 1
                    continue
                if c == "\\" and j + 1 < n:
                    was_quoted = True
                    delim_chars.append(ln[j + 1])
                    j += 2
                    continue
                delim_chars.append(c)
                j += 1
            if delim_chars and dq == "":
                heredocs.append((strip_tabs, "".join(delim_chars), was_quoted))
            i = j
            continue
        i += 1
    return heredocs


def _strip_bash_heredoc_bodies_with_subscripts(script: str) -> Tuple[str, List[str]]:
    """Remove heredoc body lines from a folded Bash script while extracting command substitutions from unquoted heredocs."""
    kept_lines: List[str] = []
    extra_subs: List[str] = []
    q = ""
    heredoc_queue: List[Tuple[bool, str, bool]] = []
    for ln in script.split("\n"):
        if heredoc_queue:
            strip_t, h_delim, quoted_delim = heredoc_queue[0]
            chk = ln.lstrip("\t") if strip_t else ln
            if chk.rstrip("\r") == h_delim:
                heredoc_queue.pop(0)
                continue
            if not quoted_delim:
                si = 0
                sn = len(ln)
                while si < sn:
                    if ln[si] == "\\" and si + 1 < sn:
                        si += 2
                        continue
                    if ln.startswith("$(", si) and not ln.startswith("$((", si):
                        sub_s, next_si = _extract_balanced_cmd_subst(ln, si)
                        extra_subs.append(sub_s)
                        si = next_si
                        continue
                    if ln[si] == "`":
                        sj = si + 1
                        bt_b: List[str] = []
                        while sj < sn and ln[sj] != "`":
                            if ln[sj] == "\\" and sj + 1 < sn:
                                bt_b.append(ln[sj + 1])
                                sj += 2
                                continue
                            bt_b.append(ln[sj])
                            sj += 1
                        extra_subs.append("".join(bt_b))
                        si = sj + 1 if sj < sn else sn
                        continue
                    si += 1
            continue
        was_q = bool(q)
        i = 0
        n = len(ln)
        while i < n:
            c = ln[i]
            if q == "'":
                if c == "'":
                    q = ""
                i += 1
                continue
            if q == '"':
                if c == "\\" and i + 1 < n:
                    i += 2
                    continue
                if c == '"':
                    q = ""
                i += 1
                continue
            if c == "\\" and i + 1 < n:
                i += 2
                continue
            if c in ("'", '"'):
                q = c
                i += 1
                continue
            if c == "#" and (i == 0 or ln[i - 1] in (" ", "\t", ";", "&", "|", "(", ")")):
                break
            i += 1
        kept_lines.append(ln)
        if not was_q and q == "":
            heredoc_queue.extend(_find_unquoted_bash_heredocs_ex(ln))
    return "\n".join(kept_lines), extra_subs


_LIT_DOLLAR = "\ue010"
_LIT_BACKTICK = "\ue011"
_LIT_STAR = "\ue012"
_LIT_QMARK = "\ue013"


def _encode_shell_lit_char(ch: str) -> str:
    if ch == "$":
        return _LIT_DOLLAR
    if ch == "`":
        return _LIT_BACKTICK
    if ch == "*":
        return _LIT_STAR
    if ch == "?":
        return _LIT_QMARK
    return ch


def _restore_shell_lit_chars(s: str) -> str:
    return (
        s.replace(_LIT_DOLLAR, "$")
        .replace(_LIT_BACKTICK, "`")
        .replace(_LIT_STAR, "*")
        .replace(_LIT_QMARK, "?")
    )


def _parse_git_remote_repo_slug(remote_url: str) -> str:
    """Extract `owner/repo` from a remote git URL (HTTPS, SSH, SCP-like), ignoring local filesystem paths."""
    u = remote_url.strip()
    if not u or u.startswith(("/", "./", "../", "~", "file://")) or re.match(r"^[A-Za-z]:[\\/]", u):
        return ""
    path_part = ""
    if "://" in u:
        after_scheme = u.split("://", 1)[1]
        if "/" not in after_scheme:
            return ""
        path_part = after_scheme.split("/", 1)[1]
    elif ":" in u:
        host_p, rhs_p = u.split(":", 1)
        if "/" in host_p or not host_p:
            return ""
        path_part = rhs_p
    else:
        return ""
    path_part = path_part.strip().strip("/")
    if path_part.endswith(".git"):
        path_part = path_part[:-4]
    segs = [sg for sg in path_part.split("/") if sg]
    if len(segs) < 2:
        return ""
    return f"{segs[-2]}/{segs[-1]}"


def _expand_shell_known_vars(tok: str, norm_tag: str, repo_slug: str, env_map: Optional[Dict[str, str]] = None) -> str:
    res = tok
    if norm_tag:
        res = re.sub(r"\$\{GITHUB_REF_NAME\}|\$GITHUB_REF_NAME(?![A-Za-z0-9_])", lambda _: norm_tag, res)
        res = re.sub(r"\$\{GITHUB_REF\}|\$GITHUB_REF(?![A-Za-z0-9_])", lambda _: f"refs/tags/{norm_tag}", res)
    rep_full = repo_slug.strip().strip("/") if "/" in repo_slug.strip().strip("/") else "__CURRENT_REPO__"
    rep_owner = rep_full.split("/", 1)[0] if "/" in rep_full else "__CURRENT_OWNER__"
    res = re.sub(r"\$\{GITHUB_REPOSITORY\}|\$GITHUB_REPOSITORY(?![A-Za-z0-9_])", lambda _: rep_full, res)
    res = re.sub(r"\$\{GITHUB_REPOSITORY_OWNER\}|\$GITHUB_REPOSITORY_OWNER(?![A-Za-z0-9_])", lambda _: rep_owner, res)
    if env_map:
        for ek, ev in env_map.items():
            if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", ek) and ek not in ("GITHUB_REF_NAME", "GITHUB_REF"):
                ev_clean = _restore_shell_lit_chars(ev)
                res = re.sub(
                    r"\$\{" + re.escape(ek) + r"\}|\$" + re.escape(ek) + r"(?![A-Za-z0-9_])",
                    lambda _, v=ev_clean: v,
                    res,
                )
    return res


def _repo_target_matches_current(
    raw_target: str,
    norm_tag: str,
    repo_slug: str,
    env_map: Optional[Dict[str, str]] = None,
) -> bool:
    if not raw_target:
        return True
    t_res, has_unk = _resolve_gha_template_str(raw_target, norm_tag, allow_repo_placeholder=True, repo_slug=repo_slug)
    if has_unk or "__GHA_EXPR__" in t_res or "__SUBST__" in t_res:
        return True
    t_exp = _expand_shell_known_vars(t_res, norm_tag, repo_slug, env_map)
    if any(mc in t_exp for mc in ("$", "`", "*", "?")):
        return True
    t_lit = _restore_shell_lit_chars(t_exp).strip()
    if not t_lit or t_lit in ("~", "null", "__CURRENT_REPO__", "__CURRENT_OWNER__/__CURRENT_REPO__", "__CURRENT_OWNER__/__CURRENT_REPO_NAME__"):
        return True
    if t_lit.endswith(".git"):
        t_lit = t_lit[:-4]
    t_segs = [sg for sg in t_lit.strip("/").split("/") if sg]
    if len(t_segs) >= 2:
        cand_owner, cand_repo = t_segs[-2], t_segs[-1]
    else:
        return True
    slug_clean = repo_slug.strip().strip("/")
    if not slug_clean or "/" not in slug_clean:
        return True
    cur_owner, cur_repo = slug_clean.split("/", 1)
    owner_ok = cand_owner == "__CURRENT_OWNER__" or cand_owner.lower() == cur_owner.lower()
    repo_ok = cand_repo in ("__CURRENT_REPO__", "__CURRENT_REPO_NAME__") or cand_repo.lower() == cur_repo.lower()
    return owner_ok and repo_ok


def _simple_command_is_gh_release_create(
    words: List[str],
    norm_tag: str = "",
    _depth: int = 0,
    repo_slug: str = "",
    step_env: Optional[Dict[str, str]] = None,
) -> bool:
    idx = 0
    n = len(words)
    eff_env: Dict[str, str] = dict(step_env or {})
    shell_kw_prefix = {"if", "then", "elif", "else", "do", "while", "until", "!", "{"}
    while idx < n:
        w = words[idx]
        w_plain = _restore_shell_lit_chars(w)
        if w_plain in shell_kw_prefix:
            idx += 1
            continue
        m_asg = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$", w, flags=re.S)
        if m_asg:
            ak, ap, av = m_asg.group(1), m_asg.group(2), m_asg.group(3)
            av_exp = _restore_shell_lit_chars(_expand_shell_known_vars(av, norm_tag, repo_slug, eff_env))
            eff_env[ak] = (eff_env.get(ak, "") + av_exp) if ap == "+" else av_exp
            idx += 1
            continue
        bname = pathlib.Path(w_plain).name
        if bname == "env":
            idx += 1
            while idx < n:
                ew = words[idx]
                ew_plain = _restore_shell_lit_chars(ew)
                if ew_plain == "--":
                    idx += 1
                    break
                if ew_plain in ("-i", "-", "--ignore-environment"):
                    eff_env.clear()
                    idx += 1
                    continue
                if ew_plain in ("-S", "--split-string"):
                    if idx + 1 >= n:
                        return False
                    sp_src = _restore_shell_lit_chars(_expand_shell_known_vars(words[idx + 1], norm_tag, repo_slug, eff_env))
                    try:
                        sp_toks = shlex.split(sp_src)
                    except ValueError:
                        sp_toks = sp_src.split()
                    return _simple_command_is_gh_release_create(sp_toks + words[idx + 2 :], norm_tag, _depth + 1, repo_slug, eff_env)
                if ew_plain.startswith("-S") and len(ew_plain) > 2:
                    sp_src = _restore_shell_lit_chars(_expand_shell_known_vars(ew[2:], norm_tag, repo_slug, eff_env))
                    try:
                        sp_toks = shlex.split(sp_src)
                    except ValueError:
                        sp_toks = sp_src.split()
                    return _simple_command_is_gh_release_create(sp_toks + words[idx + 1 :], norm_tag, _depth + 1, repo_slug, eff_env)
                if ew_plain.startswith("--split-string="):
                    raw_sp = _restore_shell_lit_chars(_expand_shell_known_vars(ew.split("=", 1)[1], norm_tag, repo_slug, eff_env))
                    try:
                        sp_toks = shlex.split(raw_sp)
                    except ValueError:
                        sp_toks = raw_sp.split()
                    return _simple_command_is_gh_release_create(sp_toks + words[idx + 1 :], norm_tag, _depth + 1, repo_slug, eff_env)
                if ew_plain in ("-u", "--unset"):
                    if idx + 1 < n:
                        eff_env.pop(_restore_shell_lit_chars(words[idx + 1]), None)
                    idx += 2
                elif ew_plain in ("-C", "--chdir"):
                    idx += 2
                elif re.match(r"^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$", ew, flags=re.S):
                    m_e = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)(\+?)=(.*)$", ew, flags=re.S)
                    if m_e:
                        ek, ep, ev = m_e.group(1), m_e.group(2), m_e.group(3)
                        ev_x = _restore_shell_lit_chars(_expand_shell_known_vars(ev, norm_tag, repo_slug, eff_env))
                        eff_env[ek] = (eff_env.get(ek, "") + ev_x) if ep == "+" else ev_x
                    idx += 1
                elif ew_plain.startswith("-"):
                    idx += 1
                else:
                    break
            continue
        if bname == "command":
            idx += 1
            saw_query_only = False
            while idx < n and _restore_shell_lit_chars(words[idx]).startswith("-"):
                cw = _restore_shell_lit_chars(words[idx])
                if cw == "--":
                    idx += 1
                    break
                if "v" in cw[1:] or "V" in cw[1:]:
                    saw_query_only = True
                idx += 1
            if saw_query_only:
                return False
            continue
        if bname in ("time", "nohup", "exec", "builtin"):
            idx += 1
            while idx < n and _restore_shell_lit_chars(words[idx]).startswith("-"):
                if _restore_shell_lit_chars(words[idx]) == "--":
                    idx += 1
                    break
                idx += 1
            continue
        if bname == "nice":
            idx += 1
            while idx < n and _restore_shell_lit_chars(words[idx]).startswith("-"):
                nw = _restore_shell_lit_chars(words[idx])
                if nw == "--":
                    idx += 1
                    break
                if nw in ("-n", "--adjustment"):
                    idx += 2
                else:
                    idx += 1
            continue
        if bname == "sudo":
            idx += 1
            sudo_two_arg = {"-u", "-g", "-C", "-D", "-R", "-T", "-h", "-p", "-r", "-t"}
            while idx < n and _restore_shell_lit_chars(words[idx]).startswith("-"):
                sw = _restore_shell_lit_chars(words[idx])
                if sw == "--":
                    idx += 1
                    break
                if sw in sudo_two_arg:
                    idx += 2
                else:
                    idx += 1
            continue
        break

    if idx >= n:
        return False
    cmd_bname = pathlib.Path(_restore_shell_lit_chars(words[idx])).name
    if cmd_bname in ("sh", "bash", "dash", "zsh", "ksh", "ash") and _depth <= 8:
        k = idx + 1
        saw_c = False
        while k < n:
            opt_s = _restore_shell_lit_chars(words[k])
            if opt_s == "--":
                k += 1
                break
            if opt_s in ("-o", "+o", "-O", "+O", "--rcfile", "--init-file"):
                k += 2
                continue
            if opt_s.startswith("--"):
                k += 1
                continue
            if len(opt_s) > 1 and opt_s[0] in ("-", "+"):
                if opt_s[0] == "-" and "c" in opt_s[1:]:
                    saw_c = True
                if ("o" in opt_s[1:] or "O" in opt_s[1:]) and opt_s[-1] in ("o", "O"):
                    k += 2
                else:
                    k += 1
                continue
            break
        if saw_c and k < n:
            raw_c_arg = words[k]
            if "__GHA_EXPR__" in raw_c_arg or "__SUBST__" in raw_c_arg:
                return False
            c_expanded = _expand_shell_known_vars(raw_c_arg, norm_tag, repo_slug, eff_env)
            inner_sc = _restore_shell_lit_chars(c_expanded)
            pos_rest = [_restore_shell_lit_chars(_expand_shell_known_vars(x, norm_tag, repo_slug, eff_env)) for x in words[k + 1 :]]
            sub_env = dict(eff_env)
            for p_idx, p_val in enumerate(pos_rest[:10]):
                sub_env[str(p_idx)] = p_val
            return _shell_script_runs_gh_release_create(inner_sc, norm_tag, _depth + 1, repo_slug=repo_slug, step_env=sub_env)
        return False

    if cmd_bname != "gh":
        return False
    explicit_repo: Optional[str] = None
    sub_tokens: List[str] = []
    j = idx + 1
    while j < n and len(sub_tokens) < 2:
        arg_raw = words[j]
        arg = _restore_shell_lit_chars(arg_raw)
        if arg in ("-h", "--help", "--version"):
            return False
        if arg == "--":
            j += 1
            while j < n and len(sub_tokens) < 2:
                sub_tokens.append(_restore_shell_lit_chars(words[j]))
                j += 1
            break
        if arg in ("-R", "--repo"):
            if j + 1 >= n:
                return False
            explicit_repo = words[j + 1]
            j += 2
            continue
        if arg.startswith("--repo="):
            explicit_repo = arg_raw.split("=", 1)[1]
            j += 1
            continue
        if arg in ("-H", "--hostname"):
            j += 2
            continue
        if arg.startswith("--"):
            j += 1
            continue
        if arg.startswith("-") and len(arg) > 1:
            consumed_g = False
            for fi, fc in enumerate(arg[1:]):
                if fc in ("R", "H"):
                    if fc == "R":
                        if fi == len(arg) - 2:
                            if j + 1 >= n:
                                return False
                            explicit_repo = words[j + 1]
                        else:
                            explicit_repo = arg_raw[fi + 2 :]
                    j += 2 if (fi == len(arg) - 2) else 1
                    consumed_g = True
                    break
            if not consumed_g:
                j += 1
            continue
        sub_tokens.append(arg)
        j += 1
    if sub_tokens != ["release", "create"]:
        return False

    create_val_flags = {
        "-R",
        "--repo",
        "-H",
        "--hostname",
        "-F",
        "--notes-file",
        "-n",
        "--notes",
        "-t",
        "--title",
        "--target",
        "--discussion-category",
        "--notes-start-tag",
    }
    create_pos: List[str] = []
    while j < n:
        arg_raw = words[j]
        arg = _restore_shell_lit_chars(arg_raw)
        if arg in ("-h", "--help"):
            return False
        if arg == "--":
            create_pos.extend(words[j + 1 :])
            break
        if arg in ("-R", "--repo"):
            if j + 1 >= n:
                return False
            explicit_repo = words[j + 1]
            j += 2
            continue
        if arg.startswith("--repo="):
            explicit_repo = arg_raw.split("=", 1)[1]
            j += 1
            continue
        if arg in create_val_flags:
            j += 2
            continue
        if arg.startswith("--"):
            j += 1
            continue
        if arg.startswith("-") and len(arg) > 1:
            consumed_short = False
            for fi, fc in enumerate(arg[1:]):
                if fc in ("R", "H", "F", "n", "t"):
                    if fc == "R":
                        if fi == len(arg) - 2:
                            if j + 1 >= n:
                                return False
                            explicit_repo = words[j + 1]
                        else:
                            explicit_repo = arg_raw[fi + 2 :]
                    j += 2 if (fi == len(arg) - 2) else 1
                    consumed_short = True
                    break
            if not consumed_short:
                j += 1
            continue
        create_pos.append(arg_raw)
        j += 1

    eff_repo_target = explicit_repo if explicit_repo is not None else eff_env.get("GH_REPO", "")
    if eff_repo_target and not _repo_target_matches_current(eff_repo_target, norm_tag, repo_slug, eff_env):
        return False

    if not create_pos:
        return False
    if not norm_tag:
        return True
    cand_tag = create_pos[0]
    if "__GHA_EXPR__" in cand_tag or "__SUBST__" in cand_tag:
        return True
    cand_exp = _expand_shell_known_vars(cand_tag, norm_tag, repo_slug, eff_env)
    if any(mc in cand_exp for mc in ("$", "`", "*", "?")):
        return True
    cand_exp = _restore_shell_lit_chars(cand_exp)
    if cand_exp.startswith("refs/tags/"):
        cand_exp = cand_exp[10:]
    return cand_exp == norm_tag


def _shell_script_runs_gh_release_create(
    raw_script: str,
    norm_tag: str = "",
    _depth: int = 0,
    repo_slug: str = "",
    step_env: Optional[Dict[str, str]] = None,
) -> bool:
    if _depth > 8 or not raw_script:
        return False
    pre_s, _ = _resolve_gha_template_str(raw_script, norm_tag, allow_repo_placeholder=True, repo_slug=repo_slug)
    folded = _fold_shell_line_continuations(pre_s)
    if "gh" not in folded or "release" not in folded or "create" not in folded:
        return False
    s, heredoc_subs = _strip_bash_heredoc_bodies_with_subscripts(folded)
    commands: List[List[str]] = []
    cur_cmd: List[str] = []
    cur_word: List[str] = []
    in_word = False
    word_has_quotes = False
    subscripts: List[str] = list(heredoc_subs)
    i = 0
    n = len(s)

    def flush_word() -> None:
        nonlocal cur_word, in_word, word_has_quotes
        if in_word:
            cur_cmd.append("".join(cur_word))
            cur_word = []
            in_word = False
            word_has_quotes = False

    def flush_cmd() -> None:
        nonlocal cur_cmd
        flush_word()
        if cur_cmd:
            commands.append(cur_cmd)
            cur_cmd = []

    def consume_redir_target(pos: int) -> int:
        while pos < n and s[pos] in (" ", "\t"):
            pos += 1
        rq = ""
        while pos < n:
            rch = s[pos]
            if rq == "'":
                if rch == "'":
                    rq = ""
                pos += 1
                continue
            if rq == '"':
                if rch == "\\" and pos + 1 < n:
                    pos += 2
                    continue
                if s.startswith("$(", pos) and not s.startswith("$((", pos):
                    sub_s, next_p = _extract_balanced_cmd_subst(s, pos)
                    subscripts.append(sub_s)
                    pos = next_p
                    continue
                if rch == '"':
                    rq = ""
                pos += 1
                continue
            if rch in ("'", '"'):
                rq = rch
                pos += 1
                continue
            if rch == "\\" and pos + 1 < n:
                pos += 2
                continue
            if rch in (" ", "\t", "\r", "\n", ";", "&", "|", "(", ")", "<", ">"):
                break
            pos += 1
        return pos

    while i < n:
        ch = s[i]
        if ch in (" ", "\t", "\r"):
            flush_word()
            i += 1
            continue
        if ch == "&" and not in_word and i + 1 < n and s[i + 1] == ">":
            i += 3 if (i + 2 < n and s[i + 2] == ">") else 2
            i = consume_redir_target(i)
            continue
        if ch == "\n" or ch in (";", "&", "|", "(", ")"):
            flush_cmd()
            i += 1
            continue
        if ch == "#" and not in_word:
            while i < n and s[i] != "\n":
                i += 1
            continue
        if ch in ("<", ">"):
            if in_word and not word_has_quotes and "".join(cur_word).isdigit():
                cur_word = []
                in_word = False
            else:
                flush_word()
            m_rop = re.match(r"^(?:<<-|<<<|<<|<>|<&|>>|>&|>\||<|>)", s[i:])
            i += m_rop.end() if m_rop else 1
            i = consume_redir_target(i)
            continue
        if ch == "'":
            in_word = True
            word_has_quotes = True
            i += 1
            while i < n and s[i] != "'":
                cur_word.append(_encode_shell_lit_char(s[i]))
                i += 1
            if i < n:
                i += 1
            continue
        if ch == '"':
            in_word = True
            word_has_quotes = True
            i += 1
            while i < n and s[i] != '"':
                if s[i] == "\\" and i + 1 < n:
                    nxt_c = s[i + 1]
                    if nxt_c in ('"', "\\", "$", "`"):
                        cur_word.append(_encode_shell_lit_char(nxt_c))
                    else:
                        cur_word.append("\\")
                        cur_word.append(_encode_shell_lit_char(nxt_c))
                    i += 2
                    continue
                if s.startswith("$(", i) and not s.startswith("$((", i):
                    sub_s, next_i = _extract_balanced_cmd_subst(s, i)
                    subscripts.append(sub_s)
                    cur_word.append("__SUBST__")
                    i = next_i
                    continue
                if s[i] == "`":
                    j = i + 1
                    bt_buf: List[str] = []
                    while j < n and s[j] != "`":
                        if s[j] == "\\" and j + 1 < n:
                            bt_buf.append(s[j + 1])
                            j += 2
                            continue
                        bt_buf.append(s[j])
                        j += 1
                    subscripts.append("".join(bt_buf))
                    cur_word.append("__SUBST__")
                    i = j + 1 if j < n else n
                    continue
                if s[i] in ("*", "?"):
                    cur_word.append(_encode_shell_lit_char(s[i]))
                else:
                    cur_word.append(s[i])
                i += 1
            if i < n:
                i += 1
            continue
        if s.startswith("$(", i) and not s.startswith("$((", i):
            in_word = True
            sub_s, next_i = _extract_balanced_cmd_subst(s, i)
            subscripts.append(sub_s)
            cur_word.append("__SUBST__")
            i = next_i
            continue
        if ch == "`":
            in_word = True
            j = i + 1
            bt_buf2: List[str] = []
            while j < n and s[j] != "`":
                if s[j] == "\\" and j + 1 < n:
                    bt_buf2.append(s[j + 1])
                    j += 2
                    continue
                bt_buf2.append(s[j])
                j += 1
            subscripts.append("".join(bt_buf2))
            cur_word.append("__SUBST__")
            i = j + 1 if j < n else n
            continue
        if ch == "\\" and i + 1 < n:
            in_word = True
            word_has_quotes = True
            cur_word.append(_encode_shell_lit_char(s[i + 1]))
            i += 2
            continue
        in_word = True
        cur_word.append(ch)
        i += 1
    flush_cmd()

    for cmd_words in commands:
        if _simple_command_is_gh_release_create(cmd_words, norm_tag, _depth, repo_slug=repo_slug, step_env=step_env):
            return True
    for sub_sc in subscripts:
        if _shell_script_runs_gh_release_create(sub_sc, norm_tag, _depth + 1, repo_slug=repo_slug, step_env=step_env):
            return True
    return False


def _parse_step_flow_map(
    step_inner: str,
    anchors: Optional[Dict[str, object]] = None,
    inherited_env: Optional[Dict[str, str]] = None,
) -> Dict[str, object]:
    step_env: Dict[str, str] = dict(inherited_env or {})
    step_d: Dict[str, object] = {"if": "", "uses": "", "run": "", "with": {}, "env": step_env}
    entries = _parse_yaml_flow_map_entries(step_inner)
    if not entries:
        return step_d
    for k, v_raw_orig in entries:
        if k == "<<":
            al_m = _extract_yaml_alias_name(v_raw_orig)
            if al_m and anchors and isinstance(anchors.get(al_m), dict):
                for mk, mv in anchors[al_m].items():  # type: ignore[union-attr]
                    if mk in ("if", "uses", "run") and isinstance(mv, str):
                        step_d[mk] = mv
                    elif mk == "with" and isinstance(mv, dict):
                        cur_w = dict(step_d.get("with") or {})  # type: ignore[arg-type]
                        for wk, wv in mv.items():
                            cur_w[str(wk)] = str(wv)
                        step_d["with"] = cur_w
            continue
        _, v_raw = _strip_yaml_node_props(v_raw_orig)
        if k in ("if", "uses", "run"):
            al_v = _extract_yaml_alias_name(v_raw_orig)
            if al_v and anchors and isinstance(anchors.get(al_v), str):
                step_d[k] = str(anchors[al_v])
            else:
                step_d[k] = _strip_yaml_inline_comment_and_quotes(v_raw) if v_raw not in ("~", "null") else ""
        elif k in ("with", "env") and v_raw.startswith("{"):
            w_inner, _ = _consume_balanced_yaml_flow([v_raw], 0, v_raw, "{", "}")
            if w_inner is not None:
                w_entries = _parse_yaml_flow_map_entries(w_inner) or []
                w_dict: Dict[str, str] = {} if k == "with" else step_env
                for wk, wv in w_entries:
                    _, wv_c = _strip_yaml_node_props(wv)
                    w_dict[wk] = "" if wv_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(wv_c)
                step_d[k] = w_dict
    return step_d


def _parse_steps_flow_seq(
    seq_inner: str,
    anchors: Optional[Dict[str, object]] = None,
    inherited_env: Optional[Dict[str, str]] = None,
) -> List[Dict[str, object]]:
    steps: List[Dict[str, object]] = []
    for item in _split_yaml_top_level(seq_inner, ","):
        s_orig = item.strip()
        al_nm = _extract_yaml_alias_name(s_orig)
        if al_nm and anchors and isinstance(anchors.get(al_nm), dict):
            am = anchors[al_nm]  # type: ignore[assignment]
            st_copy: Dict[str, object] = {
                "if": str(am.get("if") or ""),  # type: ignore[union-attr]
                "uses": str(am.get("uses") or ""),  # type: ignore[union-attr]
                "run": str(am.get("run") or ""),  # type: ignore[union-attr]
                "with": dict(am.get("with") or {}) if isinstance(am.get("with"), dict) else {},  # type: ignore[union-attr]
                "env": dict(inherited_env or {}),
            }
            steps.append(st_copy)
            continue
        _, s = _strip_yaml_node_props(s_orig)
        if s.startswith("{"):
            st_inner, _ = _consume_balanced_yaml_flow([s], 0, s, "{", "}")
            if st_inner is not None:
                steps.append(_parse_step_flow_map(st_inner, anchors, inherited_env))
    return steps


def _extract_top_level_wf_env(raw_lines: List[str], anchors: Dict[str, object]) -> Dict[str, str]:
    wf_env: Dict[str, str] = {}
    n = len(raw_lines)
    idx = 0
    while idx < n:
        rln = raw_lines[idx]
        if not rln.strip() or rln.lstrip().startswith("#"):
            idx += 1
            continue
        if _yaml_line_indent(rln) == 0:
            cln = _strip_yaml_line_comment(rln)
            kv = _match_yaml_key_line(cln)
            if kv and kv[0] == "env":
                e_orig = kv[1]
                e_al = _extract_yaml_alias_name(e_orig)
                if e_al and isinstance(anchors.get(e_al), dict):
                    for ek, ev in anchors[e_al].items():  # type: ignore[union-attr]
                        wf_env[str(ek)] = str(ev)
                    return wf_env
                _, e_rest = _strip_yaml_node_props(e_orig)
                if e_rest.startswith("{"):
                    e_in, _ = _consume_balanced_yaml_flow(raw_lines, idx, e_rest, "{", "}")
                    if e_in is not None:
                        for ek, ev in _parse_yaml_flow_map_entries(e_in) or []:
                            _, ev_c = _strip_yaml_node_props(ev)
                            wf_env[ek] = "" if ev_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(ev_c)
                    return wf_env
                idx += 1
                e_child: Optional[int] = None
                while idx < n:
                    er = raw_lines[idx]
                    if not er.strip() or er.lstrip().startswith("#"):
                        idx += 1
                        continue
                    ei = _yaml_line_indent(er)
                    if ei == 0:
                        break
                    if e_child is None:
                        e_child = ei
                    if ei != e_child:
                        idx += 1
                        continue
                    ec = _strip_yaml_line_comment(er).strip()
                    ekv = _match_yaml_key_line(ec)
                    if ekv:
                        ek_n, ek_r = ekv
                        raw_ea = _raw_after_colon_without_props(er, ek_r)
                        ev_s, nxi = _consume_yaml_scalar(raw_lines, idx, ei, raw_ea)
                        wf_env[ek_n] = ev_s
                        idx = max(idx + 1, nxi)
                        continue
                    idx += 1
                return wf_env
        idx += 1
    return wf_env


def _extract_workflow_jobs_steps(
    raw_lines: List[str],
    anchors: Optional[Dict[str, object]] = None,
) -> List[Tuple[str, List[Dict[str, object]]]]:
    if anchors is None:
        anchors = _collect_yaml_anchors(raw_lines)
    wf_env = _extract_top_level_wf_env(raw_lines, anchors)
    jobs_out: List[Tuple[str, List[Dict[str, object]]]] = []
    n = len(raw_lines)
    idx = 0
    while idx < n:
        rln = raw_lines[idx]
        if not rln.strip() or rln.lstrip().startswith("#"):
            idx += 1
            continue
        if _yaml_line_indent(rln) == 0:
            cln = _strip_yaml_line_comment(rln)
            kv = _match_yaml_key_line(cln)
            if kv and kv[0] == "jobs":
                j_rest = kv[1]
                if j_rest.startswith("{"):
                    j_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, j_rest, "{", "}")
                    if j_inner is not None:
                        for _, job_v in _parse_yaml_flow_map_entries(j_inner) or []:
                            if job_v.startswith("{"):
                                jb_in, _ = _consume_balanced_yaml_flow([job_v], 0, job_v, "{", "}")
                                if jb_in is not None:
                                    job_if = ""
                                    job_steps: List[Dict[str, object]] = []
                                    for jk, jv in _parse_yaml_flow_map_entries(jb_in) or []:
                                        if jk == "if" and jv not in ("~", "null"):
                                            job_if = _strip_yaml_inline_comment_and_quotes(jv)
                                        elif jk == "steps" and jv.startswith("["):
                                            st_seq, _ = _consume_balanced_yaml_flow([jv], 0, jv, "[", "]")
                                            if st_seq is not None:
                                                job_steps = _parse_steps_flow_seq(st_seq)
                                    jobs_out.append((job_if, job_steps))
                    return jobs_out

                idx += 1
                jobs_child_ind: Optional[int] = None
                while idx < n:
                    j_raw = raw_lines[idx]
                    if not j_raw.strip() or j_raw.lstrip().startswith("#"):
                        idx += 1
                        continue
                    j_ind = _yaml_line_indent(j_raw)
                    if j_ind == 0:
                        break
                    j_clean = _strip_yaml_line_comment(j_raw).strip()
                    if not j_clean:
                        idx += 1
                        continue
                    if jobs_child_ind is None:
                        if j_clean.startswith("{"):
                            j_inner, _ = _consume_balanced_yaml_flow(raw_lines, idx, j_clean, "{", "}")
                            if j_inner is not None:
                                for _, job_v in _parse_yaml_flow_map_entries(j_inner) or []:
                                    if job_v.startswith("{"):
                                        jb_in, _ = _consume_balanced_yaml_flow([job_v], 0, job_v, "{", "}")
                                        if jb_in is not None:
                                            job_if = ""
                                            job_steps = []
                                            for jk, jv in _parse_yaml_flow_map_entries(jb_in) or []:
                                                if jk == "if" and jv not in ("~", "null"):
                                                    job_if = _strip_yaml_inline_comment_and_quotes(jv)
                                                elif jk == "steps" and jv.startswith("["):
                                                    st_seq, _ = _consume_balanced_yaml_flow([jv], 0, jv, "[", "]")
                                                    if st_seq is not None:
                                                        job_steps = _parse_steps_flow_seq(st_seq)
                                            jobs_out.append((job_if, job_steps))
                            return jobs_out
                        jobs_child_ind = j_ind
                    if j_ind < jobs_child_ind:
                        break
                    if j_ind > jobs_child_ind:
                        idx += 1
                        continue
                    job_kv = _match_yaml_key_line(j_clean)
                    if not job_kv:
                        idx += 1
                        continue
                    job_rest = job_kv[1]
                    if job_rest.startswith("{"):
                        jb_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, job_rest, "{", "}")
                        if jb_in is not None:
                            job_if = ""
                            job_steps = []
                            for jk, jv in _parse_yaml_flow_map_entries(jb_in) or []:
                                if jk == "if" and jv not in ("~", "null"):
                                    job_if = _strip_yaml_inline_comment_and_quotes(jv)
                                elif jk == "steps" and jv.startswith("["):
                                    st_seq, _ = _consume_balanced_yaml_flow([jv], 0, jv, "[", "]")
                                    if st_seq is not None:
                                        job_steps = _parse_steps_flow_seq(st_seq)
                            jobs_out.append((job_if, job_steps))
                        idx = max(idx + 1, next_i)
                        continue

                    job_ind = j_ind
                    job_prop_ind: Optional[int] = None
                    job_if = ""
                    job_env: Dict[str, str] = {}
                    job_steps = []
                    idx += 1
                    while idx < n:
                        jp_raw = raw_lines[idx]
                        if not jp_raw.strip() or jp_raw.lstrip().startswith("#"):
                            idx += 1
                            continue
                        jp_ind = _yaml_line_indent(jp_raw)
                        if jp_ind <= job_ind:
                            break
                        jp_clean = _strip_yaml_line_comment(jp_raw).strip()
                        if not jp_clean:
                            idx += 1
                            continue
                        if job_prop_ind is None:
                            job_prop_ind = jp_ind
                        if jp_ind != job_prop_ind:
                            idx += 1
                            continue
                        jp_kv = _match_yaml_key_line(jp_clean)
                        if not jp_kv:
                            idx += 1
                            continue
                        pkey, prest_orig = jp_kv
                        _, prest = _strip_yaml_node_props(prest_orig)
                        if pkey == "if":
                            if_al = _extract_yaml_alias_name(prest_orig)
                            if if_al and isinstance(anchors.get(if_al), str):
                                job_if = str(anchors[if_al])
                                idx += 1
                                continue
                            raw_if_after = _raw_after_colon_without_props(jp_raw, prest_orig)
                            job_if, next_i = _consume_yaml_scalar(raw_lines, idx, jp_ind, raw_if_after)
                            idx = max(idx + 1, next_i)
                            continue
                        if pkey == "env":
                            env_al = _extract_yaml_alias_name(prest_orig)
                            if env_al and isinstance(anchors.get(env_al), dict):
                                for ek, ev in anchors[env_al].items():  # type: ignore[union-attr]
                                    job_env[str(ek)] = str(ev)
                                idx += 1
                                continue
                            if prest.startswith("{"):
                                je_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, prest, "{", "}")
                                if je_in is not None:
                                    for ek, ev in _parse_yaml_flow_map_entries(je_in) or []:
                                        _, ev_c = _strip_yaml_node_props(ev)
                                        job_env[ek] = "" if ev_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(ev_c)
                                idx = max(idx + 1, next_i)
                                continue
                            idx += 1
                            je_child: Optional[int] = None
                            while idx < n:
                                jer = raw_lines[idx]
                                if not jer.strip() or jer.lstrip().startswith("#"):
                                    idx += 1
                                    continue
                                jei = _yaml_line_indent(jer)
                                if jei <= jp_ind:
                                    break
                                if je_child is None:
                                    je_child = jei
                                if jei != je_child:
                                    idx += 1
                                    continue
                                jec = _strip_yaml_line_comment(jer).strip()
                                jekv = _match_yaml_key_line(jec)
                                if jekv:
                                    jek_n, jek_r = jekv
                                    raw_jea = _raw_after_colon_without_props(jer, jek_r)
                                    jev_s, nxi = _consume_yaml_scalar(raw_lines, idx, jei, raw_jea)
                                    job_env[jek_n] = jev_s
                                    idx = max(idx + 1, nxi)
                                    continue
                                idx += 1
                            continue
                        if pkey == "steps":
                            if prest.startswith("["):
                                st_seq, next_i = _consume_balanced_yaml_flow(raw_lines, idx, prest, "[", "]")
                                if st_seq is not None:
                                    job_steps.extend(_parse_steps_flow_seq(st_seq, anchors, {**wf_env, **job_env}))
                                idx = max(idx + 1, next_i)
                                continue
                            idx += 1
                            peek_s = idx
                            while peek_s < n and (not raw_lines[peek_s].strip() or raw_lines[peek_s].lstrip().startswith("#")):
                                peek_s += 1
                            if peek_s < n and _yaml_line_indent(raw_lines[peek_s]) > jp_ind:
                                pk_s_clean = _strip_yaml_line_comment(raw_lines[peek_s]).strip()
                                _, pk_s_np = _strip_yaml_node_props(pk_s_clean)
                                if pk_s_np.startswith("["):
                                    st_seq, next_i = _consume_balanced_yaml_flow(raw_lines, peek_s, pk_s_np, "[", "]")
                                    if st_seq is not None:
                                        job_steps.extend(_parse_steps_flow_seq(st_seq, anchors, {**wf_env, **job_env}))
                                    idx = max(peek_s + 1, next_i)
                                    continue
                            while idx < n:
                                st_raw = raw_lines[idx]
                                if not st_raw.strip() or st_raw.lstrip().startswith("#"):
                                    idx += 1
                                    continue
                                st_ind = _yaml_line_indent(st_raw)
                                st_clean = _strip_yaml_line_comment(st_raw).strip()
                                st_is_dash = st_clean == "-" or st_clean.startswith(("- ", "-\t"))
                                if st_ind < jp_ind or (st_ind == jp_ind and not st_is_dash):
                                    break
                                if not st_is_dash:
                                    break
                                after_dash_clean = st_clean[1:].strip()
                                if after_dash_clean.startswith("{"):
                                    fl_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, after_dash_clean, "{", "}")
                                    if fl_in is not None:
                                        job_steps.append(_parse_step_flow_map(fl_in))
                                    idx = max(idx + 1, next_i)
                                    continue
                                if after_dash_clean == "":
                                    pk_f = idx + 1
                                    while pk_f < n and (not raw_lines[pk_f].strip() or raw_lines[pk_f].lstrip().startswith("#")):
                                        pk_f += 1
                                    if pk_f < n and _yaml_line_indent(raw_lines[pk_f]) > st_ind:
                                        pk_f_clean = _strip_yaml_line_comment(raw_lines[pk_f]).strip()
                                        if pk_f_clean.startswith("{"):
                                            fl_in, next_i = _consume_balanced_yaml_flow(raw_lines, pk_f, pk_f_clean, "{", "}")
                                            if fl_in is not None:
                                                job_steps.append(_parse_step_flow_map(fl_in))
                                            idx = max(pk_f + 1, next_i)
                                            continue

                                step_d: Dict[str, object] = {"if": "", "uses": "", "run": "", "with": {}, "env": {}}
                                step_with: Dict[str, str] = {}
                                step_env_d: Dict[str, str] = {}
                                step_key_ind: Optional[int] = None
                                raw_stripped = st_raw.lstrip()
                                raw_after_dash = raw_stripped[1:]
                                st_al = _extract_yaml_alias_name(after_dash_clean)
                                if st_al and anchors and isinstance(anchors.get(st_al), dict):
                                    am = anchors[st_al]  # type: ignore[assignment]
                                    job_steps.append({
                                        "if": str(am.get("if") or ""),  # type: ignore[union-attr]
                                        "uses": str(am.get("uses") or ""),  # type: ignore[union-attr]
                                        "run": str(am.get("run") or ""),  # type: ignore[union-attr]
                                        "with": dict(am.get("with") or {}) if isinstance(am.get("with"), dict) else {},  # type: ignore[union-attr]
                                        "env": {},
                                    })
                                    idx += 1
                                    continue
                                _, after_dash_np = _strip_yaml_node_props(after_dash_clean)
                                if after_dash_np.startswith("{"):
                                    fl_in, next_i = _consume_balanced_yaml_flow(raw_lines, idx, after_dash_np, "{", "}")
                                    if fl_in is not None:
                                        job_steps.append(_parse_step_flow_map(fl_in, anchors))
                                    idx = max(idx + 1, next_i)
                                    continue
                                pad_len = len(raw_after_dash) - len(raw_after_dash.lstrip())
                                first_prop_raw = raw_after_dash.lstrip()
                                _, first_prop_np = _strip_yaml_node_props(first_prop_raw)
                                if after_dash_np:
                                    inline_ind = st_ind + 1 + len(raw_after_dash[:pad_len].expandtabs(2))
                                    synth_line = (" " * inline_ind) + first_prop_np
                                    step_key_ind = inline_ind
                                    cur_lines = raw_lines[:idx] + [synth_line] + raw_lines[idx + 1 :]
                                    sk_idx = idx
                                else:
                                    cur_lines = raw_lines
                                    sk_idx = idx + 1

                                while sk_idx < len(cur_lines):
                                    sk_raw = cur_lines[sk_idx]
                                    if not sk_raw.strip() or sk_raw.lstrip().startswith("#"):
                                        sk_idx += 1
                                        continue
                                    sk_ind = _yaml_line_indent(sk_raw)
                                    if sk_idx > idx and sk_ind <= st_ind:
                                        break
                                    sk_clean = _strip_yaml_line_comment(sk_raw).strip()
                                    if not sk_clean:
                                        sk_idx += 1
                                        continue
                                    if step_key_ind is None:
                                        step_key_ind = sk_ind
                                    if sk_ind != step_key_ind:
                                        sk_idx += 1
                                        continue
                                    sk_kv = _match_yaml_key_line(sk_clean)
                                    if not sk_kv:
                                        sk_idx += 1
                                        continue
                                    s_key, s_rest_orig = sk_kv
                                    if s_key == "<<":
                                        al_m = _extract_yaml_alias_name(s_rest_orig)
                                        if al_m and anchors and isinstance(anchors.get(al_m), dict):
                                            for mk, mv in anchors[al_m].items():  # type: ignore[union-attr]
                                                if mk in ("if", "uses", "run") and not step_d.get(mk) and isinstance(mv, str):
                                                    step_d[mk] = mv
                                                elif mk == "with" and isinstance(mv, dict):
                                                    for wk, wv in mv.items():
                                                        step_with.setdefault(str(wk), str(wv))
                                        sk_idx += 1
                                        continue
                                    s_al = _extract_yaml_alias_name(s_rest_orig)
                                    if s_key in ("if", "uses", "run"):
                                        if s_al and anchors and isinstance(anchors.get(s_al), str):
                                            step_d[s_key] = str(anchors[s_al])
                                            sk_idx += 1
                                            continue
                                        raw_s_after = _raw_after_colon_without_props(sk_raw, s_rest_orig)
                                        val_s, next_si = _consume_yaml_scalar(cur_lines, sk_idx, sk_ind, raw_s_after)
                                        step_d[s_key] = val_s
                                        sk_idx = max(sk_idx + 1, next_si)
                                        continue
                                    if s_key in ("with", "env"):
                                        target_map = step_with if s_key == "with" else step_env_d
                                        if s_al and anchors and isinstance(anchors.get(s_al), dict):
                                            for wk, wv in anchors[s_al].items():  # type: ignore[union-attr]
                                                target_map[str(wk)] = str(wv)
                                            sk_idx += 1
                                            continue
                                        _, s_rest = _strip_yaml_node_props(s_rest_orig)
                                        if s_rest.startswith("{"):
                                            w_in, next_si = _consume_balanced_yaml_flow(cur_lines, sk_idx, s_rest, "{", "}")
                                            if w_in is not None:
                                                for wk, wv in _parse_yaml_flow_map_entries(w_in) or []:
                                                    _, wv_c = _strip_yaml_node_props(wv)
                                                    target_map[wk] = "" if wv_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(wv_c)
                                            sk_idx = max(sk_idx + 1, next_si)
                                            continue
                                        sk_idx += 1
                                        w_child_ind: Optional[int] = None
                                        while sk_idx < len(cur_lines):
                                            w_raw = cur_lines[sk_idx]
                                            if not w_raw.strip() or w_raw.lstrip().startswith("#"):
                                                sk_idx += 1
                                                continue
                                            w_ind = _yaml_line_indent(w_raw)
                                            if w_ind <= sk_ind:
                                                break
                                            w_clean = _strip_yaml_line_comment(w_raw).strip()
                                            if not w_clean:
                                                sk_idx += 1
                                                continue
                                            if w_child_ind is None:
                                                _, w_np = _strip_yaml_node_props(w_clean)
                                                if w_np.startswith("{"):
                                                    w_in, next_wi = _consume_balanced_yaml_flow(cur_lines, sk_idx, w_np, "{", "}")
                                                    if w_in is not None:
                                                        for wk, wv in _parse_yaml_flow_map_entries(w_in) or []:
                                                            _, wv_c = _strip_yaml_node_props(wv)
                                                            target_map[wk] = "" if wv_c in ("~", "null") else _strip_yaml_inline_comment_and_quotes(wv_c)
                                                    sk_idx = max(sk_idx + 1, next_wi)
                                                    break
                                                w_child_ind = w_ind
                                            if w_ind != w_child_ind:
                                                sk_idx += 1
                                                continue
                                            w_kv = _match_yaml_key_line(w_clean)
                                            if not w_kv:
                                                sk_idx += 1
                                                continue
                                            wk_name, wk_rest_orig = w_kv
                                            wk_al = _extract_yaml_alias_name(wk_rest_orig)
                                            if wk_al and anchors and isinstance(anchors.get(wk_al), str):
                                                target_map[wk_name] = str(anchors[wk_al])
                                                sk_idx += 1
                                                continue
                                            raw_wk_after = _raw_after_colon_without_props(w_raw, wk_rest_orig)
                                            wv_val, next_wi = _consume_yaml_scalar(cur_lines, sk_idx, w_ind, raw_wk_after)
                                            target_map[wk_name] = wv_val
                                            sk_idx = max(sk_idx + 1, next_wi)
                                        continue
                                    sk_idx += 1
                                step_d["with"] = step_with
                                step_d["env"] = step_env_d
                                job_steps.append(step_d)
                                idx = max(idx + 1, sk_idx)
                            continue
                        idx += 1
                    for st_item in job_steps:
                        merged_e = dict(wf_env)
                        merged_e.update(job_env)
                        st_e = st_item.get("env")
                        if isinstance(st_e, dict):
                            merged_e.update({str(k): str(v) for k, v in st_e.items()})
                        st_item["env"] = merged_e
                    jobs_out.append((job_if, job_steps))
                return jobs_out
        idx += 1
    return jobs_out


def _action_tag_input_matches(raw_tn: str, norm_tag: str, expand_tauri_ver: bool = False, repo_slug: str = "") -> bool:
    if not raw_tn or raw_tn in ("~", "null") or not norm_tag:
        return True
    res_tn, has_unk = _resolve_gha_template_str(raw_tn, norm_tag, allow_repo_placeholder=False, repo_slug=repo_slug)
    if has_unk or "__GHA_EXPR__" in res_tn:
        return True
    if expand_tauri_ver:
        ver_no_v = norm_tag[1:] if norm_tag.startswith("v") else norm_tag
        res_tn = res_tn.replace("__VERSION__", ver_no_v)
    if any(mc in res_tn for mc in ("$", "`", "*", "?")):
        return True
    if res_tn.startswith("refs/tags/"):
        res_tn = res_tn[10:]
    return res_tn.strip() == norm_tag


def _step_creates_release_for_tag(step_d: Dict[str, object], norm_tag: str, repo_slug: str = "") -> bool:
    step_if = str(step_d.get("if") or "")
    if _gh_if_excludes_tag_push(step_if, norm_tag):
        return False
    env_raw = step_d.get("env")
    step_env: Dict[str, str] = {str(k): str(v) for k, v in env_raw.items()} if isinstance(env_raw, dict) else {}
    uses_val = str(step_d.get("uses") or "").strip()
    if uses_val:
        w_raw = step_d.get("with")
        w_map = w_raw if isinstance(w_raw, dict) else {}
        if re.search(r"(?:^|/)softprops/action-gh-release(?:@|$)", uses_val):
            rep_soft = str(w_map.get("repository") or "").strip()
            if rep_soft and rep_soft not in ("~", "null") and not _repo_target_matches_current(rep_soft, norm_tag, repo_slug, step_env):
                return False
            tn_soft = str(w_map.get("tag_name") or "").strip()
            return _action_tag_input_matches(tn_soft, norm_tag, expand_tauri_ver=False, repo_slug=repo_slug)
        if re.search(r"(?:^|/)ncipollo/release-action(?:@|$)", uses_val):
            rep_nc = str(w_map.get("repository") or "").strip()
            own_nc = str(w_map.get("owner") or "").strip()
            rnm_nc = str(w_map.get("repo") or "").strip()
            if rep_nc and rep_nc not in ("~", "null") and not _repo_target_matches_current(rep_nc, norm_tag, repo_slug, step_env):
                return False
            if (own_nc and own_nc not in ("~", "null")) or (rnm_nc and rnm_nc not in ("~", "null")):
                comb_nc = f"{own_nc or '__CURRENT_OWNER__'}/{rnm_nc or '__CURRENT_REPO_NAME__'}"
                if not _repo_target_matches_current(comb_nc, norm_tag, repo_slug, step_env):
                    return False
            tn_nc = str(w_map.get("tag") or w_map.get("tag_name") or "").strip()
            return _action_tag_input_matches(tn_nc, norm_tag, expand_tauri_ver=False, repo_slug=repo_slug)
        if re.search(r"(?:^|/)tauri-apps/tauri-action(?:@|$)", uses_val):
            t_owner = str(w_map.get("owner") or "").strip()
            t_repo = str(w_map.get("repo") or "").strip()
            if (t_owner and t_owner not in ("~", "null")) or (t_repo and t_repo not in ("~", "null")):
                comb_t = f"{t_owner or '__CURRENT_OWNER__'}/{t_repo or '__CURRENT_REPO_NAME__'}"
                if not _repo_target_matches_current(comb_t, norm_tag, repo_slug, step_env):
                    return False
            rn = str(w_map.get("releaseName") or "").strip()
            tn = str(w_map.get("tagName") or "").strip()
            rid = str(w_map.get("releaseId") or "").strip()
            if not rn or rn in ("~", "null") or not tn or tn in ("~", "null"):
                return False
            rn_res, rn_unk = _resolve_gha_template_str(rn, norm_tag, allow_repo_placeholder=True, repo_slug=repo_slug)
            if not rn_unk and not rn_res.strip():
                return False
            tn_res, tn_unk = _resolve_gha_template_str(tn, norm_tag, allow_repo_placeholder=True, repo_slug=repo_slug)
            if not tn_unk and not tn_res.strip():
                return False
            if rid and rid not in ("~", "null"):
                rid_res, rid_unk = _resolve_gha_template_str(rid, norm_tag, allow_repo_placeholder=True, repo_slug=repo_slug)
                if rid_unk:
                    return False
                rid_s = rid_res.strip()
                if rid_s:
                    try:
                        rid_num = float(int(rid_s, 0)) if rid_s.lower().startswith(("0x", "0b", "0o")) else float(rid_s)
                        rid_truthy = False if rid_s.lower() in ("nan", "+nan", "-nan") else (rid_num != 0.0)
                    except ValueError:
                        rid_truthy = False
                    if rid_truthy:
                        return False
            return _action_tag_input_matches(tn, norm_tag, expand_tauri_ver=True, repo_slug=repo_slug)
    run_val = str(step_d.get("run") or "")
    if run_val and _shell_script_runs_gh_release_create(run_val, norm_tag, repo_slug=repo_slug, step_env=step_env):
        return True
    return False


def _wf_jobs_create_release_for_tag(
    jobs_steps: List[Tuple[str, List[Dict[str, object]]]],
    norm_tag: str,
    repo_slug: str = "",
) -> bool:
    for job_if, steps in jobs_steps:
        if _gh_if_excludes_tag_push(job_if, norm_tag):
            continue
        for st in steps:
            if _step_creates_release_for_tag(st, norm_tag, repo_slug=repo_slug):
                return True
    return False


def _synthesize_semver_comp_samples(seg_pat: str) -> List[str]:
    p = seg_pat.strip()
    if not p or p in ("*", "**"):
        return ["0", "1"]
    if re.fullmatch(r"0|[1-9][0-9]*", p):
        return [p]
    for cand_i in range(0, 100):
        cs = str(cand_i)
        if _gh_ref_pattern_match(cs, p):
            return [cs]
    out_chars: List[str] = []
    i = 0
    n = len(p)
    while i < n:
        ch = p[i]
        if ch == "*":
            if not out_chars:
                out_chars.append("1")
            i += 1
        elif ch == "?":
            out_chars.append("1")
            i += 1
        elif ch == "[":
            end_b = p.find("]", i + 1)
            if end_b != -1:
                cls_p = p[i : end_b + 1]
                picked = "1"
                for d_ch in "1234567890":
                    if _gh_ref_pattern_match(d_ch, cls_p):
                        picked = d_ch
                        break
                out_chars.append(picked)
                i = end_b + 1
            else:
                out_chars.append("1")
                i += 1
        elif ch.isdigit():
            out_chars.append(ch)
            i += 1
        else:
            i += 1
    cand_s = "".join(out_chars).lstrip("0") or "0"
    return [cand_s]


def workflow_creates_semver_release(
    wtxt: str,
    target_tags: Optional[Tuple[str, ...]] = None,
    repo_slug: str = "",
) -> bool:
    if wtxt.startswith("\ufeff"):
        wtxt = wtxt[1:]
    raw_lines = wtxt.splitlines()
    anchors = _collect_yaml_anchors(raw_lines)
    jobs_steps = _extract_workflow_jobs_steps(raw_lines, anchors=anchors)
    if not jobs_steps:
        return False

    can_run_on_tags, unrestricted_push, saw_tags, saw_ignore, tag_pats, ignore_pats = _extract_on_push_tag_filters(
        raw_lines,
        anchors=anchors,
    )
    if not can_run_on_tags:
        return False
    if not unrestricted_push and not saw_tags and not saw_ignore:
        return False

    def _norm_caller_tag(t: str) -> str:
        return t[10:] if t.startswith("refs/tags/") else t

    if target_tags is None:
        probe_list = [
            "v0.1.0",
            "v0.1.1",
            "v0.1.0-alpha.1",
            "v0.1.0-beta.1",
            "v0.1.0-rc.1",
            "v1.0.0",
            "v1.0.1",
            "v1.2.3",
            "v1.0.0-alpha.1",
            "v1.0.0-beta.1",
            "v1.0.0-beta.1",
            "v1.0.0-rc.1",
            "v2.0.0",
            "v2.0.1",
            "v2.0.0-alpha.1",
            "v2.0.0-beta.1",
            "v2.0.0-rc.1",
            "v3.0.0",
        ]
        probe_list = list(dict.fromkeys(probe_list))
        seen_nums: List[int] = []
        seen_maj_min: List[Tuple[int, int]] = []
        cond_sources: List[str] = []
        for j_if, sts in jobs_steps:
            if j_if:
                cond_sources.append(j_if)
            for st_d in sts:
                st_if_s = str(st_d.get("if") or "")
                if st_if_s:
                    cond_sources.append(st_if_s)
                st_run_s = str(st_d.get("run") or "")
                if st_run_s:
                    cond_sources.append(st_run_s)
                w_d = st_d.get("with")
                if isinstance(w_d, dict):
                    for wv_s in w_d.values():
                        if wv_s:
                            cond_sources.append(str(wv_s))
        for raw_pat in tag_pats + ignore_pats + cond_sources:
            for sv in re.findall(
                r"v?(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)(?:-(?:alpha|beta|rc)\.(?:0|[1-9][0-9]*))?",
                raw_pat,
            ):
                norm_sv = sv if sv.startswith("v") else f"v{sv}"
                if norm_sv not in probe_list:
                    probe_list.append(norm_sv)
                base_sv = norm_sv.split("-", 1)[0]
                for pre_sfx in ("", "-alpha.1", "-beta.1", "-rc.1"):
                    cand_sv = f"{base_sv}{pre_sfx}"
                    if cand_sv not in probe_list:
                        probe_list.append(cand_sv)
        for raw_pat in tag_pats + ignore_pats:
            clean_p = raw_pat[1:] if raw_pat.startswith("!") else raw_pat
            if clean_p.startswith("refs/tags/"):
                clean_p = clean_p[10:]
            p_core = clean_p[1:] if clean_p.startswith(("v", "V")) else clean_p
            dot_segs = p_core.split(".")
            if len(dot_segs) >= 3:
                s_maj = _synthesize_semver_comp_samples(dot_segs[0])
                s_min = _synthesize_semver_comp_samples(dot_segs[1])
                patch_head = dot_segs[2].split("-", 1)[0]
                s_pat = _synthesize_semver_comp_samples(patch_head)
                for ma in s_maj[:2]:
                    for mi in s_min[:2]:
                        for pa in s_pat[:2]:
                            for pre_sfx in ("", "-alpha.1", "-beta.1", "-rc.1"):
                                syn_t = f"v{ma}.{mi}.{pa}{pre_sfx}"
                                if syn_t not in probe_list:
                                    probe_list.append(syn_t)
            for maj_s, min_s in re.findall(r"v?(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)", raw_pat):
                try:
                    mm = (int(maj_s), int(min_s))
                except ValueError:
                    continue
                if 0 <= mm[0] <= 9999 and 0 <= mm[1] <= 9999 and mm not in seen_maj_min:
                    seen_maj_min.append(mm)
                    if len(seen_maj_min) >= 24:
                        break
            for d_str in re.findall(r"\d+", raw_pat):
                try:
                    num = int(d_str)
                except ValueError:
                    continue
                if 0 <= num <= 9999 and num not in seen_nums:
                    seen_nums.append(num)
                    if len(seen_nums) >= 16:
                        break
        for maj_i, min_i in seen_maj_min:
            for cand in (
                f"v{maj_i}.{min_i}.0",
                f"v{maj_i}.{min_i}.1",
                f"v{maj_i}.{min_i}.0-alpha.1",
                f"v{maj_i}.{min_i}.0-beta.1",
                f"v{maj_i}.{min_i}.0-rc.1",
                f"v{maj_i}.{min_i + 1}.0",
                f"v1.{maj_i}.{min_i}",
                f"v0.{maj_i}.{min_i}",
            ):
                if cand not in probe_list:
                    probe_list.append(cand)
        for num in seen_nums:
            for cand in (
                f"v{num}.0.0",
                f"v{num}.0.1",
                f"v{num}.0.0-alpha.1",
                f"v{num}.0.0-beta.1",
                f"v{num}.0.0-rc.1",
                f"v{num + 1}.0.0",
                f"v1.{num}.0",
                f"v0.{num}.0",
                f"v1.0.{num}",
                f"v0.1.{num}",
                f"v1.2.{num}",
                f"v1.0.{num}-rc.1",
                f"v1.0.{num + 1}",
            ):
                if cand not in probe_list:
                    probe_list.append(cand)
        effective_tags: Tuple[str, ...] = tuple(probe_list)
    else:
        effective_tags = tuple(_norm_caller_tag(t) for t in target_tags if t)

    for t in effective_tags:
        if unrestricted_push:
            matched = True
        elif saw_tags:
            if not tag_pats:
                matched = False
            else:
                matched = False
                for raw_p in tag_pats:
                    neg = raw_p.startswith("!")
                    pat = raw_p[1:] if neg else raw_p
                    if not pat:
                        continue
                    if _gh_ref_pattern_match(t, pat):
                        matched = not neg
        else:
            matched = True
        if matched and not unrestricted_push and any(_gh_ref_pattern_match(t, ig) for ig in ignore_pats if ig):
            matched = False
        if matched and _wf_jobs_create_release_for_tag(jobs_steps, t, repo_slug=repo_slug):
            return True
    return False

def _wf_creates_release_for_tag(wtxt: str, t: str, repo_slug: str = "") -> bool:
    return workflow_creates_semver_release(wtxt, target_tags=(t,), repo_slug=repo_slug)

_im_repo_slug = ""
try:
    _ro_u = subprocess.check_output(["git", "-C", repo_root, "config", "--get", "remote.origin.url"], stderr=subprocess.DEVNULL, text=True).strip()
    if _ro_u:
        _im_repo_slug = _parse_git_remote_repo_slug(_ro_u)
except Exception:
    _im_repo_slug = ""
if not _im_repo_slug:
    try:
        for _rnm in subprocess.check_output(["git", "-C", repo_root, "remote"], stderr=subprocess.DEVNULL, text=True).splitlines():
            _rnm = _rnm.strip()
            if _rnm and _rnm != "origin":
                _ru_u = subprocess.check_output(["git", "-C", repo_root, "config", "--get", "remote.%s.url" % _rnm], stderr=subprocess.DEVNULL, text=True).strip()
                _im_repo_slug = _parse_git_remote_repo_slug(_ru_u)
                if _im_repo_slug:
                    break
    except Exception:
        pass

for wf in wf_files:
    if os.path.basename(wf) == "agent-pr-gate.yml" or os.path.islink(wf) or not os.path.isfile(wf):
        continue
    try:
        wtxt = open(wf, "r", encoding="utf-8", errors="ignore").read()
    except OSError:
        continue
    if wtxt.startswith("\ufeff"):
        wtxt = wtxt[1:]
    clean_lns = [_strip_yaml_line_comment(ln) for ln in wtxt.splitlines() if not ln.lstrip().startswith("#")]
    wclean = "\n".join(clean_lns)
    if "verify-release-ci" in wclean or "verify-master-ci" in wclean:
        has_controlled_tag_gate = True
    if _wf_creates_release_for_tag(wtxt, tag, _im_repo_slug):
        ci_creates_release = True
if tag_policy not in ("trunk-first", "adaptive"):
    tag_policy = "trunk-first" if has_controlled_tag_gate else "adaptive"

allowed_asset_pubs = ("external-deploy", "ci-workflow", "local-explicit", "source-only")
ep_clean = env_asset_pub.strip()
cp_clean = cfg_asset_pub.strip()
if ep_clean:
    if ep_clean not in allowed_asset_pubs:
        sys.stderr.write("ERROR: 无效的 RELEASE_ASSET_PUBLISHER='%s'\n" % ep_clean)
        sys.exit(1)
    asset_publisher = ep_clean
    asset_publisher_source = "env"
elif cp_clean:
    if cp_clean not in allowed_asset_pubs:
        sys.stderr.write("ERROR: 无效的 DEFAULT_RELEASE_ASSET_PUBLISHER='%s'\n" % cp_clean)
        sys.exit(1)
    asset_publisher = cp_clean
    asset_publisher_source = "repo_config"
elif ci_creates_release:
    asset_publisher = "ci-workflow"
    asset_publisher_source = "ci_workflow_detected"
else:
    asset_publisher = "unspecified"
    asset_publisher_source = "default_fail_closed"
local_asset_upload_allowed = (asset_publisher == "local-explicit")

doc_coverage_script = ""
for dc_cand in ("scripts/release-doc-coverage.mjs", "scripts/release-doc-coverage.js", "scripts/release-doc-coverage.ts", "scripts/release-doc-coverage.py"):
    dc_ab = os.path.join(repo_root, dc_cand)
    if not os.path.islink(dc_ab) and os.path.isfile(dc_ab):
        doc_coverage_script = dc_cand
        break

scope_data = {
    "tag": tag,
    "last_tag": last_tag,
    "diff_base_tag": diff_base_tag,
    "last_stable_tag": last_stable_tag,
    "notes_start_tag": notes_start_tag,
    "trunk_ref": trunk_ref,
    "freeze_sha": effective_freeze,
    "init_head_sha": head_sha,
    "baseline_mode": baseline_mode,
    "entrypoint_files": entrypoint_files,
    "sticky_full_since_stable": (force_full_stable == "1"),
    "tag_policy": tag_policy,
    "ci_creates_release": ci_creates_release,
    "asset_publisher": asset_publisher,
    "asset_publisher_source": asset_publisher_source,
    "local_asset_upload_allowed": local_asset_upload_allowed,
    "doc_coverage_script": doc_coverage_script,
    "changed_prod_files": changed_prod,
    "full_cycle_prod_count": len(full_cycle_prod),
    "migration_files": migration_files,
    "env_templates_changed": env_templates,
    "golden_ids": golden_ids,
    "detected_manifests": manifests,
}
import hashlib, time as _im_time
_im_tx = "%d.%d.%s" % (os.getpid(), _im_time.time_ns(), os.urandom(4).hex())
scope_tmp = "%s.tmp.%s" % (scope_file, _im_tx)
with open(scope_tmp, "w", encoding="utf-8") as sf:
    json.dump(scope_data, sf, indent=2, ensure_ascii=False)
os.replace(scope_tmp, scope_file)
stale_plan_p = os.path.join(qa_dir, "publish-plan.json")
if os.path.lexists(stale_plan_p):
    os.unlink(stale_plan_p)

def _im_compute_qa_seal(qd):
    import stat as _seal_stat
    h = hashlib.sha256()
    for fn in ("scope.json", "build.json", "matrix.json"):
        p = os.path.join(qd, fn)
        if os.path.lexists(p):
            if not _seal_stat.S_ISREG(os.lstat(p).st_mode):
                return None
            with open(p, "rb") as fh:
                h.update(fn.encode("utf-8") + b"\0" + fh.read() + b"\0")
    ev_d = os.path.join(qd, "evidence")
    if os.path.lexists(ev_d):
        if os.path.islink(ev_d) or not os.path.isdir(ev_d):
            return None
        for wroot, wdirs, wfiles in os.walk(ev_d, topdown=True, followlinks=False):
            wdirs.sort()
            for d in wdirs:
                if os.path.islink(os.path.join(wroot, d)):
                    return None
            rel_d = os.path.relpath(wroot, ev_d).replace("\\", "/")
            if rel_d != ".":
                h.update(b"evdir:" + rel_d.encode("utf-8") + b"\0")
            for fn in sorted(wfiles):
                ep = os.path.join(wroot, fn)
                if not _seal_stat.S_ISREG(os.lstat(ep).st_mode):
                    return None
                rel_ep = os.path.relpath(ep, ev_d).replace("\\", "/")
                with open(ep, "rb") as ef:
                    h.update(b"ev:" + rel_ep.encode("utf-8") + b"\0" + ef.read() + b"\0")
    dmg_p = os.path.join(qd, "dmg-verified.json")
    if os.path.lexists(dmg_p):
        if not _seal_stat.S_ISREG(os.lstat(dmg_p).st_mode):
            return None
        try:
            d_obj = json.load(open(dmg_p, "r", encoding="utf-8"))
            if not isinstance(d_obj, dict):
                return None
            if isinstance(d_obj.get("local_qa_artifacts"), list):
                lqa = d_obj["local_qa_artifacts"]
            elif isinstance(d_obj.get("artifacts"), list):
                lqa = d_obj["artifacts"]
            elif d_obj.get("artifact_role", "local_qa") == "local_qa" and d_obj.get("dmg_filename"):
                lqa = [d_obj]
            else:
                lqa = []
            pairs = sorted((str(x.get("dmg_filename", "")), str(x.get("sha256", "")).lower()) for x in lqa if isinstance(x, dict) and x.get("dmg_filename"))
            for dfn, dsh in pairs:
                h.update(b"dmg_qa:" + dfn.encode("utf-8") + b"\0" + dsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    nd_p = os.path.join(qd, "LOCAL_DIST_ARTIFACTS.json")
    if os.path.lexists(nd_p):
        if not _seal_stat.S_ISREG(os.lstat(nd_p).st_mode):
            return None
        try:
            n_obj = json.load(open(nd_p, "r", encoding="utf-8"))
            if not isinstance(n_obj, dict) or not isinstance(n_obj.get("artifacts"), list):
                return None
            npairs = sorted((str(x.get("filename", "")), str(x.get("sha256", "")).lower()) for x in n_obj["artifacts"] if isinstance(x, dict) and x.get("filename"))
            for nfn, nsh in npairs:
                h.update(b"nd_qa:" + nfn.encode("utf-8") + b"\0" + nsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    return h.hexdigest()

def _im_sync_existing_ledgers():
    dmg_lp = os.path.join(qa_dir, "dmg-verified.json")
    nd_lp = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
    dist_sp = os.path.join(qa_dir, "SHA256SUMS.txt")
    dmg_qa_items = []
    dmg_rem_items = []
    nd_items = []
    ledgers_valid = True
    import stat as _im_lstat
    for lp_chk in (dmg_lp, nd_lp):
        if os.path.lexists(lp_chk) and (os.path.islink(lp_chk) or not _im_lstat.S_ISREG(os.lstat(lp_chk).st_mode)):
            ledgers_valid = False
    if ledgers_valid and os.path.isfile(dmg_lp):
        try:
            d_obj = json.load(open(dmg_lp, "r", encoding="utf-8"))
            if isinstance(d_obj, dict) and d_obj.get("verified_sha") == head_sha:
                d_dirty = (d_obj.get("asset_publisher") != asset_publisher)
                d_obj["asset_publisher"] = asset_publisher
                if isinstance(d_obj.get("local_qa_artifacts"), list):
                    raw_dl = d_obj["local_qa_artifacts"]
                elif isinstance(d_obj.get("artifacts"), list):
                    raw_dl = d_obj["artifacts"]
                elif d_obj.get("dmg_filename") and d_obj.get("sha256") and d_obj.get("artifact_role", "local_qa") == "local_qa":
                    raw_dl = [dict(d_obj)]
                else:
                    raw_dl = []
                if isinstance(d_obj.get("remote_official_artifacts"), list):
                    dmg_rem_items = [rx for rx in d_obj["remote_official_artifacts"] if isinstance(rx, dict) and rx.get("dmg_filename")]
                for dx in raw_dl:
                    if isinstance(dx, dict) and dx.get("dmg_filename") and dx.get("sha256"):
                        nd_flag = bool(asset_publisher == "local-explicit" and dx.get("mounted_ok") is True and dx.get("codesign") == "verified_strict")
                        if dx.get("distributable") is not nd_flag:
                            dx["distributable"] = nd_flag
                            d_dirty = True
                        dmg_qa_items.append(dx)
                if d_obj.get("local_qa_artifacts") != dmg_qa_items:
                    d_obj["local_qa_artifacts"] = dmg_qa_items
                    d_dirty = True
                if d_obj.get("artifacts") != dmg_qa_items:
                    d_obj["artifacts"] = dmg_qa_items
                    d_dirty = True
                new_dd = [x for x in dmg_qa_items if x.get("distributable") is True]
                if d_obj.get("distributable_artifacts") != new_dd:
                    d_obj["distributable_artifacts"] = new_dd
                    d_dirty = True
                if d_obj.get("artifact_role", "local_qa") == "local_qa" and d_obj.get("dmg_filename"):
                    td_flag = bool(asset_publisher == "local-explicit" and d_obj.get("mounted_ok") is True and d_obj.get("codesign") == "verified_strict")
                    if d_obj.get("distributable") is not td_flag:
                        d_obj["distributable"] = td_flag
                        d_dirty = True
                if d_dirty:
                    dtmp = "%s.tmp.%s" % (dmg_lp, _im_tx)
                    with open(dtmp, "w", encoding="utf-8") as dfh:
                        json.dump(d_obj, dfh, indent=2)
                    os.replace(dtmp, dmg_lp)
            else:
                ledgers_valid = False
        except Exception:
            ledgers_valid = False
    if ledgers_valid and os.path.isfile(nd_lp):
        try:
            n_obj = json.load(open(nd_lp, "r", encoding="utf-8"))
            if isinstance(n_obj, dict) and n_obj.get("verified_sha") == head_sha and isinstance(n_obj.get("artifacts"), list):
                n_dirty = (n_obj.get("asset_publisher") != asset_publisher)
                n_obj["asset_publisher"] = asset_publisher
                for nx in n_obj["artifacts"]:
                    if isinstance(nx, dict) and nx.get("filename") and nx.get("sha256"):
                        nn_flag = bool(asset_publisher == "local-explicit")
                        if nx.get("distributable") is not nn_flag:
                            nx["distributable"] = nn_flag
                            n_dirty = True
                        nd_items.append(nx)
                if n_dirty:
                    ntmp = "%s.tmp.%s" % (nd_lp, _im_tx)
                    with open(ntmp, "w", encoding="utf-8") as nfh:
                        json.dump(n_obj, nfh, indent=2)
                    os.replace(ntmp, nd_lp)
            else:
                ledgers_valid = False
        except Exception:
            ledgers_valid = False
    has_uns_dmg = any(not (x.get("mounted_ok") is True and x.get("codesign") == "verified_strict") for x in dmg_qa_items)
    if ledgers_valid and asset_publisher == "local-explicit" and not has_uns_dmg and (dmg_qa_items or nd_items):
        pairs = []
        disk_ok = True
        for dx in dmg_qa_items:
            dp = str(dx.get("dmg_path", ""))
            if not dp or os.path.islink(dp) or not os.path.isfile(dp):
                disk_ok = False
                break
            hh = hashlib.sha256(open(dp, "rb").read()).hexdigest()
            if hh.lower() != str(dx.get("sha256", "")).lower():
                disk_ok = False
                break
            pairs.append((dx["sha256"], dx["dmg_filename"]))
        if disk_ok:
            for nx in nd_items:
                np = str(nx.get("path", ""))
                if not np or os.path.islink(np) or not os.path.isfile(np):
                    disk_ok = False
                    break
                hh = hashlib.sha256(open(np, "rb").read()).hexdigest()
                if hh.lower() != str(nx.get("sha256", "")).lower():
                    disk_ok = False
                    break
                pairs.append((nx["sha256"], nx["filename"]))
        if disk_ok and pairs:
            dist_tmp = "%s.tmp.%s" % (dist_sp, _im_tx)
            with open(dist_tmp, "w", encoding="utf-8") as sfh:
                for sh_v, fn_v in pairs:
                    sfh.write("%s  %s\n" % (sh_v, fn_v))
            os.replace(dist_tmp, dist_sp)
        elif os.path.lexists(dist_sp):
            os.unlink(dist_sp)
    elif os.path.lexists(dist_sp):
        os.unlink(dist_sp)

    qa_app_p = os.path.join(qa_dir, "QA_APPROVED")
    qa_seal_p = os.path.join(qa_dir, "QA_APPROVED_SEAL")
    ev_ver_p = os.path.join(qa_dir, "EVIDENCE_VERIFIED")
    ev_seal_p = os.path.join(qa_dir, "EVIDENCE_SEAL")
    rep_md_p = os.path.join(qa_dir, "RELEASE_VERIFICATION.md")
    mat_p = os.path.join(qa_dir, "matrix.json")
    def _im_exact_tok(fp, exp_s):
        if not exp_s or not os.path.lexists(fp) or os.path.islink(fp) or not _im_lstat.S_ISREG(os.lstat(fp).st_mode):
            return False
        eb = exp_s.encode("utf-8")
        return open(fp, "rb").read() in (eb, eb + b"\n")

    cur_seal = _im_compute_qa_seal(qa_dir)
    if (
        cur_seal is not None
        and _im_exact_tok(ev_ver_p, head_sha)
        and os.path.lexists(ev_seal_p)
        and not os.path.islink(ev_seal_p)
        and _im_lstat.S_ISREG(os.lstat(ev_seal_p).st_mode)
        and not _im_exact_tok(ev_seal_p, cur_seal)
    ):
        for stale_f in (ev_ver_p, ev_seal_p):
            if os.path.lexists(stale_f) and not os.path.islink(stale_f):
                os.unlink(stale_f)
    qa_fresh = (
        cur_seal is not None
        and _im_exact_tok(ev_ver_p, head_sha)
        and _im_exact_tok(ev_seal_p, cur_seal)
        and _im_exact_tok(qa_app_p, head_sha)
        and _im_exact_tok(qa_seal_p, cur_seal)
    )
    if qa_fresh and os.path.lexists(mat_p) and not os.path.islink(mat_p) and _im_lstat.S_ISREG(os.lstat(mat_p).st_mode):
        try:
            mat_d = json.load(open(mat_p, "r", encoding="utf-8"))
            m_items = mat_d.get("items", []) if isinstance(mat_d, dict) else []
            pass_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "PASS")
            skip_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "SKIP_EXTERNAL")
            summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
            b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
                scope_data.get("baseline_mode", "strict_delta"),
                scope_data.get("diff_base_tag") or scope_data.get("last_tag") or "INITIAL",
                scope_data.get("notes_start_tag") or scope_data.get("last_stable_tag") or "INITIAL",
            )
            rep_lines = [
                "### Internal QA Verification Report (%s) — Do Not Paste Into Public Release Body" % tag,
                "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (head_sha[:7], str(scope_data.get("freeze_sha", ""))[:7], b_label),
                "- Asset Publisher Policy: `%s` (CI creates Release: `%s`)" % (asset_publisher, str(bool(ci_creates_release)).lower()),
                "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
            ]
            for art in dmg_qa_items:
                rep_lines.append("- Local QA Build (non-distributable=%s): `%s` (`SHA256: %s`, codesign: `%s`)" % (str(not bool(art.get("distributable", False))).lower(), art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
            for rart in dmg_rem_items:
                rep_lines.append("- Remote Official Audited Artifact (read-only): `%s` (`SHA256: %s`, codesign: `%s`)" % (rart.get("dmg_filename"), rart.get("sha256"), rart.get("codesign")))
            for nart in nd_items:
                rep_lines.append("- Local Non-DMG Verified Artifact (distributable=%s): `%s` (`SHA256: %s`)" % (str(bool(nart.get("distributable", False))).lower(), nart.get("filename"), nart.get("sha256")))
            if scope_data.get("migration_files") or scope_data.get("env_templates_changed"):
                rep_lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope_data.get("migration_files", []) + scope_data.get("env_templates_changed", [])))
            rep_tmp = "%s.tmp.%s" % (rep_md_p, _im_tx)
            with open(rep_tmp, "w", encoding="utf-8") as rfh:
                rfh.write("\n".join(rep_lines) + "\n")
            os.replace(rep_tmp, rep_md_p)
        except Exception:
            pass
    else:
        for stale_q in (qa_app_p, qa_seal_p, rep_md_p):
            if os.path.lexists(stale_q) and not os.path.islink(stale_q):
                os.unlink(stale_q)

_im_sync_existing_ledgers()

matrix_file = os.path.join(qa_dir, "matrix.json")
if not os.path.isfile(matrix_file):
    skeleton = {
        "tag": tag,
        "tested_sha": "",
        "items": [],
    }
    with open(matrix_file, "w", encoding="utf-8") as mf:
        json.dump(skeleton, mf, indent=2, ensure_ascii=False)

print("FREEZE_SHA=%s" % scope_data["freeze_sha"])
print("LAST_TAG=%s" % (last_tag or "NONE_FIRST_RELEASE"))
print("DIFF_BASE_TAG=%s" % (diff_base_tag or "NONE_FIRST_RELEASE"))
print("LAST_STABLE_TAG=%s" % (last_stable_tag or "NONE_FIRST_STABLE"))
print("NOTES_START_TAG=%s" % (notes_start_tag or "NONE_FIRST_RELEASE"))
print("BASELINE_MODE=%s" % baseline_mode)
print("TAG_POLICY=%s" % tag_policy)
print("CI_CREATES_RELEASE=%s" % ("true" if ci_creates_release else "false"))
print("ASSET_PUBLISHER=%s" % asset_publisher)
print("ASSET_PUBLISHER_SOURCE=%s" % asset_publisher_source)
print("LOCAL_ASSET_UPLOAD_ALLOWED=%s" % ("true" if local_asset_upload_allowed else "false"))
if doc_coverage_script:
    print("DOC_COVERAGE_SCRIPT=%s" % doc_coverage_script)
print("CHANGED_PROD_COUNT=%d" % len(changed_prod))
print("GOLDEN_JOURNEYS_COUNT=%d" % len(golden_ids))
print("MANIFESTS=%s" % (",".join(manifests) if manifests else "NONE_TAG_ONLY"))
if not golden_ids:
    print("GOLDEN_STATUS=MISSING_NEEDS_INIT (请先初始化 docs/GOLDEN_JOURNEYS.md 定义至少 S01..S03 核心黄金主干)")
if migration_files or env_templates:
    print("MIGRATION_OR_ENV_ALERT=%s" % ",".join(migration_files + env_templates))
PY
    ;;

  sync-version)
    TAG="${2:?用法: scripts/release-preflight.sh sync-version <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    RAW_VER="${TAG#v}"

    python3 - "$REPO_ROOT" "$RAW_VER" "$QA_DIR" <<'PY'
import glob
import json
import os
import re
import stat
import subprocess
import sys
import time

repo_root, ver, qa_dir = sys.argv[1:4]
real_repo_root = os.path.realpath(repo_root)
updated = []
staged_writes = {}

def _check_manifest_path_safe(rel_p):
    norm_rel = rel_p.replace("\\", "/").strip("/")
    parts = [pt for pt in norm_rel.split("/") if pt and pt != "."]
    if not parts:
        raise ValueError("Empty manifest path: %s" % rel_p)
    cur = repo_root
    for idx_p, part in enumerate(parts):
        if part == "..":
            raise ValueError("Refusing parent traversal in manifest path: %s" % rel_p)
        cur = os.path.join(cur, part)
        if os.path.lexists(cur):
            st_m = os.lstat(cur).st_mode
            if stat.S_ISLNK(st_m):
                raise ValueError("Refusing to traverse or modify symlinked manifest path: %s" % rel_p)
            if idx_p < len(parts) - 1:
                if not stat.S_ISDIR(st_m):
                    raise ValueError("Parent component is not a directory in manifest path: %s" % rel_p)
            else:
                if not stat.S_ISREG(st_m):
                    raise ValueError("Refusing to read or overwrite non-regular manifest file: %s" % rel_p)
    rp = os.path.realpath(cur)
    if os.path.commonpath([real_repo_root, rp]) != real_repo_root:
        raise ValueError("Manifest path escapes repository root: %s" % rel_p)
    return cur

def _is_safe_manifest_file(rel_p):
    p = os.path.join(repo_root, rel_p)
    if not os.path.lexists(p):
        return False
    _check_manifest_path_safe(rel_p)
    return stat.S_ISREG(os.lstat(p).st_mode)

def _read_manifest_text(rel_p, newline=None):
    if rel_p in staged_writes:
        return staged_writes[rel_p]
    p = _check_manifest_path_safe(rel_p)
    with open(p, "r", encoding="utf-8", newline=newline) as fh:
        return fh.read()

for pkg_rel in ("package.json",):
    if _is_safe_manifest_file(pkg_rel):
        raw = _read_manifest_text(pkg_rel)
        data = json.loads(raw)
        if isinstance(data, dict) and "version" in data:
            old_ver = str(data["version"])
            if old_ver != ver:
                pat = re.compile(r'^([ \t]{0,4}"version"\s*:\s*")' + re.escape(old_ver) + r'(")', re.M)
                new_raw, n = pat.subn(r"\g<1>" + ver + r"\2", raw, count=1)
                ok = False
                if n == 1:
                    try:
                        ok = str(json.loads(new_raw).get("version")) == ver
                    except Exception:
                        ok = False
                if not ok:
                    data["version"] = ver
                    new_raw = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
                staged_writes[pkg_rel] = new_raw
            updated.append(pkg_rel)

lock_rel = "package-lock.json"
if "package.json" in updated and _is_safe_manifest_file(lock_rel):
    ldata = json.loads(_read_manifest_text(lock_rel))
    lchanged = False
    has_lver = False
    if isinstance(ldata, dict):
        if "version" in ldata:
            has_lver = True
            if str(ldata["version"]) != ver:
                ldata["version"] = ver
                lchanged = True
        pkgs = ldata.get("packages")
        if isinstance(pkgs, dict) and isinstance(pkgs.get(""), dict) and "version" in pkgs[""]:
            has_lver = True
            if str(pkgs[""]["version"]) != ver:
                pkgs[""]["version"] = ver
                lchanged = True
    if has_lver:
        if lchanged:
            staged_writes[lock_rel] = json.dumps(ldata, indent=2, ensure_ascii=False) + "\n"
        updated.append(lock_rel)

tauri_cands = []
esc_root = glob.escape(repo_root)
for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
    for ab in sorted(glob.glob(os.path.join(esc_root, pat))):
        rel = os.path.relpath(ab, repo_root).replace("\\", "/")
        if _is_safe_manifest_file(rel) and rel not in tauri_cands:
            tauri_cands.append(rel)

def _sync_json_pkg_version_file(pkg_rel_p):
    raw_j = staged_writes[pkg_rel_p] if pkg_rel_p in staged_writes else _read_manifest_text(pkg_rel_p)
    jdata = json.loads(raw_j)
    if not isinstance(jdata, dict) or "version" not in jdata or not isinstance(jdata["version"], str):
        sys.stderr.write("ERROR: Tauri 版本引用目标 %s 缺少有效的字符串 version 字段！\n" % pkg_rel_p)
        sys.exit(1)
    old_jv = str(jdata["version"])
    if old_jv != ver:
        jpat = re.compile(r'^([ \t]{0,4}"version"\s*:\s*")' + re.escape(old_jv) + r'(")', re.M)
        new_jraw, jn = jpat.subn(r"\g<1>" + ver + r"\2", raw_j, count=1)
        jok = False
        if jn == 1:
            try:
                jok = str(json.loads(new_jraw).get("version")) == ver
            except Exception:
                jok = False
        if not jok:
            jdata["version"] = ver
            new_jraw = json.dumps(jdata, indent=2, ensure_ascii=False) + "\n"
        staged_writes[pkg_rel_p] = new_jraw
    if pkg_rel_p not in updated:
        updated.append(pkg_rel_p)

for tauri_rel in tauri_cands:
    if _is_safe_manifest_file(tauri_rel):
        data = json.loads(_read_manifest_text(tauri_rel))
        if not isinstance(data, dict):
            continue
        changed = False
        t_has_top = "version" in data
        t_has_pkg = (not t_has_top) and isinstance(data.get("package"), dict) and "version" in data["package"]
        if t_has_top or t_has_pkg:
            cur_tv = data["version"] if t_has_top else data["package"]["version"]
            if isinstance(cur_tv, str) and cur_tv.strip().lower().endswith(".json"):
                t_abs_dir = os.path.dirname(_check_manifest_path_safe(tauri_rel))
                ref_abs_p = os.path.normpath(os.path.join(t_abs_dir, cur_tv.strip()))
                ref_rel_p = os.path.relpath(ref_abs_p, repo_root).replace("\\", "/")
                if ref_rel_p.startswith("..") or not os.path.lexists(ref_abs_p):
                    sys.stderr.write("ERROR: %s version 引用路径越界或目标文件不存在: %r\n" % (tauri_rel, cur_tv))
                    sys.exit(1)
                _check_manifest_path_safe(ref_rel_p)
                _sync_json_pkg_version_file(ref_rel_p)
                if tauri_rel not in updated:
                    updated.append(tauri_rel)
            else:
                if cur_tv != ver:
                    if t_has_top:
                        data["version"] = ver
                    else:
                        data["package"]["version"] = ver
                    changed = True
                if tauri_rel not in updated:
                    updated.append(tauri_rel)
        if changed:
            staged_writes[tauri_rel] = json.dumps(data, indent=2, ensure_ascii=False) + "\n"

def _step_toml_ml(raw_line, state_str):
    if "|" in state_str:
        ml_delim, arr_s = state_str.split("|", 1)
        arr_depth = int(arr_s[4:] if arr_s.startswith("ARR:") else arr_s)
    elif state_str.startswith("ARR:"):
        ml_delim, arr_depth = "", int(state_str[4:])
    else:
        ml_delim, arr_depth = state_str, 0
    i, n, in_sq, in_dq = 0, len(raw_line), False, False
    while i < n:
        if ml_delim:
            if ml_delim == '"""' and raw_line[i] == "\\":
                i += 2
                continue
            if raw_line.startswith(ml_delim, i):
                ml_delim = ""
                i += 3
                continue
            i += 1
        else:
            ch = raw_line[i]
            if not in_sq and not in_dq and ch == "#":
                break
            if not in_sq and not in_dq and raw_line.startswith('"""', i):
                ml_delim = '"""'
                i += 3
                continue
            if not in_dq and not in_sq and raw_line.startswith("'" * 3, i):
                ml_delim = "'" * 3
                i += 3
                continue
            if ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == "\\" and in_dq:
                i += 2
                continue
            elif not in_sq and not in_dq:
                if ch == "[":
                    arr_depth += 1
                elif ch == "]":
                    arr_depth = max(0, arr_depth - 1)
            i += 1
    if ml_delim and arr_depth > 0:
        return "%s|ARR:%d" % (ml_delim, arr_depth)
    if ml_delim:
        return ml_delim
    if arr_depth > 0:
        return "ARR:%d" % arr_depth
    return ""

def _parse_toml_sec(raw_line):
    s = raw_line.strip()
    if not s.startswith("["):
        return None
    is_aot = s.startswith("[[")
    i = 2 if is_aot else 1
    n = len(s)
    segs = []
    while True:
        while i < n and s[i] in (" ", "\t"):
            i += 1
        if i >= n:
            return "[invalid]"
        if s[i] == '"':
            i += 1
            buf = []
            closed = False
            while i < n:
                ch = s[i]
                if ch == "\\":
                    if i + 1 >= n:
                        return "[invalid]"
                    nx = s[i + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        buf.append(esc_map[nx])
                        i += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = s[i + 2 : i + 2 + hl]
                        if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            return "[invalid]"
                        buf.append(chr(int(hs, 16)))
                        i += 2 + hl
                        continue
                    return "[invalid]"
                if ch == '"':
                    closed = True
                    i += 1
                    break
                buf.append(ch)
                i += 1
            if not closed:
                return "[invalid]"
            segs.append("".join(buf))
        elif s[i] == "'":
            end_q = s.find("'", i + 1)
            if end_q == -1:
                return "[invalid]"
            segs.append(s[i + 1 : end_q])
            i = end_q + 1
        else:
            m_bk = re.match(r"[A-Za-z0-9_-]+", s[i:])
            if not m_bk:
                return "[invalid]"
            segs.append(m_bk.group(0))
            i += len(m_bk.group(0))
        while i < n and s[i] in (" ", "\t"):
            i += 1
        if i < n and s[i] == ".":
            i += 1
            continue
        break
    if not segs:
        return "[invalid]"
    if is_aot:
        if not s.startswith("]]", i):
            return "[invalid]"
        i += 2
    else:
        if i >= n or s[i] != "]" or s.startswith("]]", i):
            return "[invalid]"
        i += 1
    tail = s[i:].strip()
    if tail and not tail.startswith("#"):
        return None if tail.startswith(",") else "[invalid]"
    norm_segs = [sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in segs]
    norm = ".".join(norm_segs)
    return ("[[" + norm + "]]") if is_aot else norm

def _split_toml_norm_sec(sec_s):
    if sec_s.startswith("["):
        return None
    if not sec_s:
        return []
    out, i, n = [], 0, len(sec_s)
    while i < n:
        if sec_s[i] == '"':
            j = i + 1
            buf = []
            while j < n:
                if sec_s[j] == "\\" and j + 1 < n:
                    buf.append(sec_s[j : j + 2])
                    j += 2
                    continue
                if sec_s[j] == '"':
                    break
                buf.append(sec_s[j])
                j += 1
            out.append(json.loads('"' + "".join(buf) + '"'))
            i = j + 1
        else:
            j = sec_s.find(".", i)
            if j == -1:
                out.append(sec_s[i:])
                break
            out.append(sec_s[i:j])
            i = j
        if i < n and sec_s[i] == ".":
            i += 1
    return out

def _parse_toml_kv_assignment(raw_line, cur_sec):
    sec_segs = _split_toml_norm_sec(cur_sec)
    if sec_segs is None:
        return None
    ln = raw_line.rstrip("\r\n")
    n = len(ln)
    i = 0
    while i < n and ln[i] in (" ", "\t"):
        i += 1
    if i >= n or ln[i] in ("#", "["):
        return None
    ksegs = []
    while True:
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        if i >= n:
            return None
        if ln[i] == '"':
            i += 1
            buf = []
            closed = False
            while i < n:
                ch = ln[i]
                if ch == "\\":
                    if i + 1 >= n:
                        return None
                    nx = ln[i + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        buf.append(esc_map[nx])
                        i += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = ln[i + 2 : i + 2 + hl]
                        if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            return None
                        buf.append(chr(int(hs, 16)))
                        i += 2 + hl
                        continue
                    return None
                if ch == '"':
                    closed = True
                    i += 1
                    break
                buf.append(ch)
                i += 1
            if not closed:
                return None
            ksegs.append("".join(buf))
        elif ln[i] == "'":
            eq_q = ln.find("'", i + 1)
            if eq_q == -1:
                return None
            ksegs.append(ln[i + 1 : eq_q])
            i = eq_q + 1
        else:
            m_bk = re.match(r"[A-Za-z0-9_-]+", ln[i:])
            if not m_bk:
                return None
            ksegs.append(m_bk.group(0))
            i += len(m_bk.group(0))
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        if i < n and ln[i] == ".":
            i += 1
            continue
        break
    if not ksegs or i >= n or ln[i] != "=":
        return None
    full_segs = sec_segs + ksegs
    norm_parent = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in full_segs[:-1])
    leaf = full_segs[-1]
    vi = i + 1
    while vi < n and ln[vi] in (" ", "\t"):
        vi += 1
    rhs = ln[vi:]
    dq3, sq3 = '"' * 3, "'" * 3
    str_val, pre_s, suf_s = None, "", ""
    if rhs.startswith(dq3):
        ci = vi + 3
        vbuf = []
        closed_s = False
        while ci < n:
            if ln.startswith(dq3, ci):
                closed_s = True
                break
            if ln[ci] == "\\":
                if ci + 1 >= n:
                    break
                nx = ln[ci + 1]
                esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                if nx in esc_map:
                    vbuf.append(esc_map[nx])
                    ci += 2
                    continue
                if nx in ("u", "U"):
                    hl = 4 if nx == "u" else 8
                    hs = ln[ci + 2 : ci + 2 + hl]
                    if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                        vbuf.append(chr(int(hs, 16)))
                        ci += 2 + hl
                        continue
                closed_s = False
                break
            vbuf.append(ln[ci])
            ci += 1
        if closed_s:
            tail_s = ln[ci + 3 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = "".join(vbuf)
                pre_s = ln[: vi + 3]
                suf_s = ln[ci:]
    elif rhs.startswith(sq3):
        end_i = ln.find(sq3, vi + 3)
        if end_i != -1:
            tail_s = ln[end_i + 3 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = ln[vi + 3 : end_i]
                pre_s = ln[: vi + 3]
                suf_s = ln[end_i:]
    elif rhs.startswith('"'):
        ci = vi + 1
        vbuf = []
        closed_s = False
        while ci < n:
            if ln[ci] == '"':
                closed_s = True
                break
            if ln[ci] == "\\":
                if ci + 1 >= n:
                    break
                nx = ln[ci + 1]
                esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                if nx in esc_map:
                    vbuf.append(esc_map[nx])
                    ci += 2
                    continue
                if nx in ("u", "U"):
                    hl = 4 if nx == "u" else 8
                    hs = ln[ci + 2 : ci + 2 + hl]
                    if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                        vbuf.append(chr(int(hs, 16)))
                        ci += 2 + hl
                        continue
                closed_s = False
                break
            vbuf.append(ln[ci])
            ci += 1
        if closed_s:
            tail_s = ln[ci + 1 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = "".join(vbuf)
                pre_s = ln[: vi + 1]
                suf_s = ln[ci:]
    elif rhs.startswith("'"):
        end_i = ln.find("'", vi + 1)
        if end_i != -1:
            tail_s = ln[end_i + 1 :].strip()
            if not tail_s or tail_s.startswith("#"):
                str_val = ln[vi + 1 : end_i]
                pre_s = ln[: vi + 1]
                suf_s = ln[end_i:]
    is_ws_inherit = False
    if full_segs == ["package", "version", "workspace"]:
        if re.match(r"^true(?:\s*(?:#.*)?)$", rhs):
            is_ws_inherit = True
    elif full_segs == ["package", "version"] and rhs.startswith("{"):
        if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}(?:\s*(?:#.*)?)$""", rhs):
            is_ws_inherit = True
    return norm_parent, leaf, str_val, pre_s, suf_s, is_ws_inherit

def _parse_toml_line_kvs(raw_line, cur_sec):
    base_kv = _parse_toml_kv_assignment(raw_line, cur_sec)
    if base_kv is None:
        return []
    eff_sec, leaf, sval, pre_s, suf_s, is_ws_inh = base_kv
    if is_ws_inh or sval is not None:
        return [base_kv]
    ln = raw_line.rstrip("\r\n")
    sec_segs = _split_toml_norm_sec(cur_sec)
    if sec_segs is None:
        return [base_kv]
    p_segs = _split_toml_norm_sec(eff_sec)
    if p_segs is None:
        return [base_kv]
    table_segs = p_segs + [leaf]
    norm_tbl = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in table_segs)
    # Locate top-level '=' after key to inspect RHS
    i, n = 0, len(ln)
    while i < n and ln[i] in (" ", "\t"):
        i += 1
    while i < n:
        if ln[i] == '"':
            i += 1
            while i < n and ln[i] != '"':
                i += 2 if ln[i] == "\\" else 1
            i += 1
        elif ln[i] == "'":
            eq_i = ln.find("'", i + 1)
            i = (eq_i + 1) if eq_i != -1 else n
        elif ln[i] == "=":
            break
        else:
            i += 1
    if i >= n or ln[i] != "=":
        return [base_kv]
    vi = i + 1
    while vi < n and ln[vi] in (" ", "\t"):
        vi += 1
    if vi >= n or ln[vi] != "{":
        return [base_kv]

    def _scan_inline_tbl(open_b, parent_s):
        idx_c = open_b + 1
        depth_b = 1
        depth_a = 0
        q_c = ""
        entries_sp = []
        ent_start = idx_c
        while idx_c < n and depth_b > 0:
            ch = ln[idx_c]
            dq3 = '"' * 3
            sq3 = "'" * 3
            if q_c:
                if q_c in ('"', dq3) and ch == "\\":
                    idx_c += 2
                    continue
                if ln.startswith(q_c, idx_c):
                    idx_c += len(q_c)
                    q_c = ""
                    continue
                idx_c += 1
                continue
            if ch == "#":
                break
            if ln.startswith(dq3, idx_c) or ln.startswith(sq3, idx_c):
                q_c = ln[idx_c : idx_c + 3]
                idx_c += 3
                continue
            if ch in ('"', "'"):
                q_c = ch
                idx_c += 1
                continue
            if ch == "[":
                depth_a += 1
            elif ch == "]":
                depth_a = max(0, depth_a - 1)
            elif ch == "{":
                depth_b += 1
            elif ch == "}":
                depth_b -= 1
                if depth_b == 0:
                    entries_sp.append((ent_start, idx_c))
                    break
            elif ch == "," and depth_b == 1 and depth_a == 0:
                entries_sp.append((ent_start, idx_c))
                ent_start = idx_c + 1
            idx_c += 1
        if depth_b != 0:
            t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
            return [(t_norm, "version", None, "", "", False)], idx_c
        tail_after = ln[idx_c + 1 :].strip() if open_b == vi else ""
        if open_b == vi and tail_after and not tail_after.startswith("#"):
            t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
            return [(t_norm, "version", None, "", "", False)], idx_c + 1
        res_kvs = []
        for es, ee in entries_sp:
            sub_raw = ln[es:ee]
            if not sub_raw.strip():
                continue
            # Parse key path inside ln[es:ee]
            ki = es
            while ki < ee and ln[ki] in (" ", "\t"):
                ki += 1
            ks = []
            ok_k = True
            while True:
                while ki < ee and ln[ki] in (" ", "\t"):
                    ki += 1
                if ki >= ee:
                    ok_k = False
                    break
                if ln[ki] == '"':
                    ki += 1
                    kb = []
                    cl_k = False
                    while ki < ee:
                        if ln[ki] == "\\" and ki + 1 < ee:
                            nx = ln[ki + 1]
                            em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                            if nx in em:
                                kb.append(em[nx])
                                ki += 2
                                continue
                            if nx in ("u", "U"):
                                hl = 4 if nx == "u" else 8
                                hs = ln[ki + 2 : ki + 2 + hl]
                                if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                    kb.append(chr(int(hs, 16)))
                                    ki += 2 + hl
                                    continue
                            ok_k = False
                            break
                        if ln[ki] == '"':
                            cl_k = True
                            ki += 1
                            break
                        kb.append(ln[ki])
                        ki += 1
                    if not cl_k or not ok_k:
                        ok_k = False
                        break
                    ks.append("".join(kb))
                elif ln[ki] == "'":
                    eqp = ln.find("'", ki + 1, ee)
                    if eqp == -1:
                        ok_k = False
                        break
                    ks.append(ln[ki + 1 : eqp])
                    ki = eqp + 1
                else:
                    mb = re.match(r"[A-Za-z0-9_-]+", ln[ki:ee])
                    if not mb:
                        ok_k = False
                        break
                    ks.append(mb.group(0))
                    ki += len(mb.group(0))
                while ki < ee and ln[ki] in (" ", "\t"):
                    ki += 1
                if ki < ee and ln[ki] == ".":
                    ki += 1
                    continue
                break
            if not ok_k or not ks or ki >= ee or ln[ki] != "=":
                t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
                res_kvs.append((t_norm, "version", None, "", "", False))
                continue
            f_segs = parent_s + ks
            np_s = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in f_segs[:-1])
            lf_s = f_segs[-1]
            rvi = ki + 1
            while rvi < ee and ln[rvi] in (" ", "\t"):
                rvi += 1
            sub_rhs = ln[rvi:ee].strip()
            if f_segs == ["package", "version", "workspace"] and sub_rhs == "true":
                res_kvs.append((np_s, lf_s, None, "", "", True))
                continue
            if f_segs == ["package", "version"] and sub_rhs.startswith("{"):
                if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}$""", sub_rhs):
                    res_kvs.append((np_s, lf_s, None, "", "", True))
                    continue
            if rvi < ee and ln[rvi] == "{":
                sub_items, _ = _scan_inline_tbl(rvi, f_segs)
                res_kvs.extend(sub_items)
                continue
            # Parse scalar string literal inside ln[rvi:ee]
            dq3, sq3 = '"' * 3, "'" * 3
            sv_out, pr_out, sf_out = None, "", ""
            if ln.startswith(dq3, rvi) and rvi + 3 <= ee:
                ci = rvi + 3
                vb = []
                cls = False
                while ci < ee:
                    if ln.startswith(dq3, ci) and ci + 3 <= ee:
                        cls = True
                        break
                    if ln[ci] == "\\":
                        if ci + 1 >= ee:
                            break
                        nx = ln[ci + 1]
                        em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in em:
                            vb.append(em[nx])
                            ci += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = ln[ci + 2 : ci + 2 + hl]
                            if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                vb.append(chr(int(hs, 16)))
                                ci += 2 + hl
                                continue
                        cls = False
                        break
                    vb.append(ln[ci])
                    ci += 1
                if cls and not ln[ci + 3 : ee].strip():
                    sv_out = "".join(vb)
                    pr_out = ln[: rvi + 3]
                    sf_out = ln[ci:]
            elif ln.startswith(sq3, rvi) and rvi + 3 <= ee:
                endi = ln.find(sq3, rvi + 3, ee)
                if endi != -1 and not ln[endi + 3 : ee].strip():
                    sv_out = ln[rvi + 3 : endi]
                    pr_out = ln[: rvi + 3]
                    sf_out = ln[endi:]
            elif rvi < ee and ln[rvi] == '"':
                ci = rvi + 1
                vb = []
                cls = False
                while ci < ee:
                    if ln[ci] == '"':
                        cls = True
                        break
                    if ln[ci] == "\\":
                        if ci + 1 >= ee:
                            break
                        nx = ln[ci + 1]
                        em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in em:
                            vb.append(em[nx])
                            ci += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = ln[ci + 2 : ci + 2 + hl]
                            if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                vb.append(chr(int(hs, 16)))
                                ci += 2 + hl
                                continue
                        cls = False
                        break
                    vb.append(ln[ci])
                    ci += 1
                if cls and not ln[ci + 1 : ee].strip():
                    sv_out = "".join(vb)
                    pr_out = ln[: rvi + 1]
                    sf_out = ln[ci:]
            elif rvi < ee and ln[rvi] == "'":
                endi = ln.find("'", rvi + 1, ee)
                if endi != -1 and not ln[endi + 1 : ee].strip():
                    sv_out = ln[rvi + 1 : endi]
                    pr_out = ln[: rvi + 1]
                    sf_out = ln[endi:]
            res_kvs.append((np_s, lf_s, sv_out, pr_out, sf_out, False))
        return res_kvs, idx_c + 1

    scanned, _ = _scan_inline_tbl(vi, table_segs)
    return scanned if scanned else [base_kv]

def bump_toml_section(path_rel, target_sections):
    if not _is_safe_manifest_file(path_rel):
        return
    lines = _read_manifest_text(path_rel, newline="").splitlines(True)
    cur_sec = ""
    ml_state = ""
    seen_in_sec = set()
    found = False
    changed = False
    out = []
    for line in lines:
        if ml_state:
            ml_state = _step_toml_ml(line, ml_state)
            out.append(line)
            continue
        sec_hdr = _parse_toml_sec(line)
        if sec_hdr is not None:
            cur_sec = sec_hdr
            out.append(line)
            continue
        orig_line = line
        for eff_sec, leaf, sval, pre_s, suf_s, is_ws_inh in _parse_toml_line_kvs(orig_line, cur_sec):
            if eff_sec in target_sections and leaf == "version" and eff_sec not in seen_in_sec and not is_ws_inh:
                if sval is None:
                    sys.stderr.write("ERROR: %s [%s] version 字段必须为单行字符串字面量，禁止跨行或非字符串复杂表达式！\n" % (path_rel, eff_sec))
                    sys.exit(1)
                seen_in_sec.add(eff_sec)
                found = True
                if sval != ver:
                    eol = "\r\n" if line.endswith("\r\n") else ("\n" if line.endswith("\n") else "")
                    line = "%s%s%s%s" % (pre_s, ver, suf_s, eol)
                    changed = True
                break
        ml_state = _step_toml_ml(orig_line, ml_state)
        out.append(line)
    if found:
        if changed:
            staged_writes[path_rel] = "".join(out)
        updated.append(path_rel)

_SKIP_CARGO_DIRS = {".git", "target", "node_modules", ".wt-meta", ".wt-target"}

def _extract_toml_ws_excludes(raw_txt, base_dir):
    m_ex = re.search(r"(?ms)^\s*\[workspace\b[^\]]*\].*?^\s*exclude\s*=\s*\[(.*?)\]", raw_txt)
    out_ex = []
    if m_ex:
        for em in re.finditer(r"""["']([^"']+)["']""", m_ex.group(1)):
            raw_ep = em.group(1).strip().strip("/")
            if raw_ep:
                out_ex.append(os.path.normpath(os.path.join(base_dir, raw_ep)))
    return out_ex

def _path_is_ws_excluded(abs_cand, ex_list):
    import fnmatch
    nc = os.path.normpath(abs_cand)
    for ex_p in ex_list:
        if "*" in ex_p or "?" in ex_p or "[" in ex_p:
            if fnmatch.fnmatch(nc, ex_p) or fnmatch.fnmatch(os.path.dirname(nc), ex_p):
                return True
        elif nc == ex_p or nc.startswith(ex_p + os.sep):
            return True
    return False

def _parse_cargo_pkg_meta(raw_txt):
    cur_s, ml_s = "", ""
    p_name, p_ver, ws_ver, uses_ws, has_ws_tbl = "", None, None, False, False
    for ln in raw_txt.splitlines():
        if ml_s:
            ml_s = _step_toml_ml(ln, ml_s)
            continue
        sh = _parse_toml_sec(ln)
        if sh is not None:
            cur_s = sh
            if sh == "workspace" or sh.startswith("workspace."):
                has_ws_tbl = True
            continue
        for eff_sec, leaf, sval, _, _, is_ws_inh in _parse_toml_line_kvs(ln, cur_s):
            if eff_sec == "workspace" or eff_sec.startswith("workspace."):
                has_ws_tbl = True
            if eff_sec == "package" and leaf == "name" and sval and not p_name:
                p_name = sval
            elif eff_sec == "package" and leaf == "version" and sval is not None and p_ver is None:
                p_ver = sval
            elif eff_sec == "workspace.package" and leaf == "version" and sval is not None and ws_ver is None:
                ws_ver = sval
            if is_ws_inh:
                uses_ws = True
        ml_s = _step_toml_ml(ln, ml_s)
    return p_name, p_ver, ws_ver, uses_ws, has_ws_tbl

def collect_cargo_sync_identities(cargo_rel):
    """Inspect on-disk (pre-bump) Cargo tree to return `(bumped_pairs, unbumped_local_pairs)` as `Set[(name, old_ver)]`."""
    if not _is_safe_manifest_file(cargo_rel):
        return set(), set()
    p = os.path.join(repo_root, cargo_rel)
    raw_root = _read_manifest_text(cargo_rel)
    p_name, p_ver, ws_ver, root_uses_ws, _ = _parse_cargo_pkg_meta(raw_root)
    base_d = os.path.dirname(p) or repo_root
    ws_excludes = _extract_toml_ws_excludes(raw_root, base_d)
    bumped_pairs = set()
    bumped_manifest_abspaths = {os.path.abspath(p)}
    if p_name:
        eff_rv = ws_ver if (root_uses_ws and ws_ver) else p_ver
        if eff_rv:
            bumped_pairs.add((p_name, eff_rv))
    if ws_ver:
        for wroot, wdirs, wfiles in os.walk(base_d, followlinks=False):
            wdirs[:] = sorted(d for d in wdirs if d not in _SKIP_CARGO_DIRS and not os.path.islink(os.path.join(wroot, d)))
            if "Cargo.toml" not in wfiles:
                continue
            mp = os.path.join(wroot, "Cargo.toml")
            if os.path.islink(mp) or os.path.abspath(mp) == os.path.abspath(p):
                continue
            mp_rel = os.path.relpath(mp, repo_root).replace("\\", "/")
            if not _is_safe_manifest_file(mp_rel) or _path_is_ws_excluded(os.path.dirname(mp), ws_excludes):
                continue
            mn_val, m_pver, _, m_uses_ws, m_has_ws = _parse_cargo_pkg_meta(_read_manifest_text(mp_rel))
            if mn_val and m_uses_ws and not m_has_ws:
                bumped_pairs.add((mn_val, ws_ver))
                bumped_manifest_abspaths.add(os.path.abspath(mp))
    return bumped_pairs, bumped_manifest_abspaths

def collect_all_local_cargo_identities():
    all_local = {}
    for wroot, wdirs, wfiles in os.walk(repo_root, followlinks=False):
        wdirs[:] = sorted(d for d in wdirs if d not in _SKIP_CARGO_DIRS and not os.path.islink(os.path.join(wroot, d)))
        if "Cargo.toml" not in wfiles:
            continue
        mp = os.path.join(wroot, "Cargo.toml")
        if os.path.islink(mp):
            continue
        mp_rel = os.path.relpath(mp, repo_root).replace("\\", "/")
        if not _is_safe_manifest_file(mp_rel):
            continue
        mn_val, m_pver, _, _, _ = _parse_cargo_pkg_meta(_read_manifest_text(mp_rel))
        if mn_val and m_pver:
            all_local[os.path.abspath(mp)] = (mn_val, m_pver)
    return all_local

def sync_cargo_lock(lock_rel, bumped_pairs, unbumped_pairs):
    if not bumped_pairs or not _is_safe_manifest_file(lock_rel):
        return
    src_txt = staged_writes[lock_rel] if lock_rel in staged_writes else _read_manifest_text(lock_rel, newline="")
    raw_lines = src_txt.splitlines(True)
    blocks = []
    cur = []
    for ln in raw_lines:
        if _parse_toml_sec(ln) is not None and cur:
            blocks.append(cur)
            cur = [ln]
        else:
            cur.append(ln)
    if cur:
        blocks.append(cur)
    bumped_names = {nm for nm, _ in bumped_pairs}
    sourceless_by_name = {}
    for b_idx, blk in enumerate(blocks):
        if _parse_toml_sec(blk[0]) != "[[package]]":
            continue
        if any(re.match(r"""^\s*(?:source|"source"|'source')\s*=""", bln) for bln in blk[1:]):
            continue
        bn, bv = "", None
        for bln in blk[1:]:
            mn = re.match(r"""^\s*(?:name|"name"|'name')\s*=\s*["']([^"']+)["']""", bln)
            if mn and not bn:
                bn = mn.group(1)
            mv = re.match(r"""^\s*(?:version|"version"|'version')\s*=\s*["']([^"']+)["']""", bln)
            if mv and bv is None:
                bv = mv.group(1)
        if bn and bv is not None:
            sourceless_by_name.setdefault(bn, []).append((b_idx, bv))

    changed = False
    matched_any = False
    rewritten_old_pairs = set()
    for bn in bumped_names:
        cands = sourceless_by_name.get(bn, [])
        if not cands:
            continue
        exact_hits = [(bi, bv) for bi, bv in cands if (bn, bv) in bumped_pairs or bv == ver]
        if not exact_hits:
            non_excl = [(bi, bv) for bi, bv in cands if (bn, bv) not in unbumped_pairs]
            if len(non_excl) == 1:
                exact_hits = non_excl
        for bi, old_bv in exact_hits:
            blk = blocks[bi]
            for i in range(1, len(blk)):
                mv = re.match(r"""^(\s*(?:version|"version"|'version')\s*=\s*["'])([^"']+)(["'].*)$""", blk[i].rstrip("\r\n"))
                if mv:
                    matched_any = True
                    if mv.group(2) != ver:
                        eol = "\r\n" if blk[i].endswith("\r\n") else ("\n" if blk[i].endswith("\n") else "")
                        blk[i] = "%s%s%s%s" % (mv.group(1), ver, mv.group(3), eol)
                        rewritten_old_pairs.add((bn, old_bv))
                        changed = True
                    break

    if rewritten_old_pairs:
        for blk in blocks:
            if _parse_toml_sec(blk[0]) != "[[package]]":
                continue
            in_deps = False
            for i in range(1, len(blk)):
                ln_i = blk[i]
                if not in_deps:
                    if re.match(r"""^\s*(?:dependencies|"dependencies"|'dependencies')\s*=\s*\[""", ln_i):
                        in_deps = True
                if in_deps:
                    new_ln = ln_i
                    for r_nm, r_old_v in rewritten_old_pairs:
                        dep_pat = re.compile('(["\'])' + re.escape(r_nm + " " + r_old_v) + r'(\1)')
                        new_ln = dep_pat.sub(lambda m, nn=r_nm, nv=ver: "%s%s %s%s" % (m.group(1), nn, nv, m.group(2)), new_ln)
                    if new_ln != ln_i:
                        blk[i] = new_ln
                        changed = True
                    # Check if ']' closes dependencies array outside quotes
                    q_d = ""
                    for ch_d in new_ln:
                        if q_d:
                            if ch_d == q_d:
                                q_d = ""
                            continue
                        if ch_d in ('"', "'"):
                            q_d = ch_d
                        elif ch_d == "#":
                            break
                        elif ch_d == "]":
                            in_deps = False
                            break

    if matched_any:
        if changed:
            staged_writes[lock_rel] = "".join("".join(blk) for blk in blocks)
        if lock_rel not in updated:
            updated.append(lock_rel)

def _inspect_cargo_text(raw_text):
    if not raw_text:
        return False, None, None
    has_pkg = False
    pkg_explicit_ver = None
    ws_ver = None
    cs = ""
    ml_st = ""
    for ln in raw_text.splitlines():
        if ml_st:
            ml_st = _step_toml_ml(ln, ml_st)
            continue
        sec_hdr = _parse_toml_sec(ln)
        if sec_hdr is not None:
            cs = sec_hdr
            if cs == "package" or cs.startswith("package."):
                has_pkg = True
            continue
        for eff_sec, leaf, sval, _, _, _ in _parse_toml_line_kvs(ln, cs):
            if eff_sec == "package" or eff_sec.startswith("package."):
                has_pkg = True
            if eff_sec == "package" and leaf == "version" and sval is not None and pkg_explicit_ver is None:
                pkg_explicit_ver = sval
            elif eff_sec == "workspace.package" and leaf == "version" and sval is not None and ws_ver is None:
                ws_ver = sval
        ml_st = _step_toml_ml(ln, ml_st)
    return has_pkg, pkg_explicit_ver, ws_ver

def _inspect_cargo_manifest(rel_p):
    if not _is_safe_manifest_file(rel_p):
        return False, None, None
    return _inspect_cargo_text(_read_manifest_text(rel_p))

def _git_show_cargo(gref, rel_p):
    try:
        out_txt = subprocess.check_output(
            ["git", "-C", repo_root, "show", "%s:%s" % (gref, rel_p)],
            stderr=subprocess.DEVNULL,
            text=True,
        )
        return _inspect_cargo_text(out_txt)
    except Exception:
        return False, None, None

def _is_indep_virtual_root_ws(target_v):
    r_has_pkg, _, r_ws_v = _inspect_cargo_manifest("Cargo.toml")
    _, t_pkg_v, _ = _inspect_cargo_manifest("src-tauri/Cargo.toml")
    if r_has_pkg or not r_ws_v or not t_pkg_v:
        return False
    if r_ws_v == t_pkg_v or r_ws_v == target_v:
        return False
    cand_refs = []
    scope_p = os.path.join(qa_dir, "scope.json")
    if os.path.isfile(scope_p):
        try:
            _sc = json.load(open(scope_p, "r", encoding="utf-8"))
            for _tk in ("diff_base_tag", "last_tag", "last_stable_tag"):
                _tv = _sc.get(_tk)
                if isinstance(_tv, str) and _tv:
                    _tr = "refs/tags/%s^{tree}" % (_tv[10:] if _tv.startswith("refs/tags/") else _tv)
                    if _tr not in cand_refs:
                        cand_refs.append(_tr)
        except Exception:
            pass
    if not cand_refs:
        try:
            _recent_tags = subprocess.check_output(
                ["git", "-C", repo_root, "for-each-ref", "--sort=-v:refname", "--format=%(refname:strip=2)", "refs/tags/v*"],
                stderr=subprocess.DEVNULL,
                text=True,
            ).splitlines()
            for _rt in _recent_tags[:3]:
                if _rt:
                    cand_refs.append("refs/tags/%s^{tree}" % _rt)
        except Exception:
            pass
    for _hr in ("HEAD", "HEAD~1", "HEAD~2", "HEAD~3"):
        cand_refs.append(_hr)
    for _gref in cand_refs:
        _, _, sr_ws = _git_show_cargo(_gref, "Cargo.toml")
        _, st_pkg, _ = _git_show_cargo(_gref, "src-tauri/Cargo.toml")
        if sr_ws and st_pkg and sr_ws == st_pkg:
            return False
    return True

_skip_independent_root_ws = _is_indep_virtual_root_ws(ver)

_all_pre_local_cargo = collect_all_local_cargo_identities()
_pre_cargo_ident_map = {}
_all_bumped_cargo_abspaths = set()
for _crel in ("Cargo.toml", "src-tauri/Cargo.toml"):
    if _crel == "Cargo.toml" and _skip_independent_root_ws:
        continue
    _bpairs, _babsp = collect_cargo_sync_identities(_crel)
    _pre_cargo_ident_map[_crel] = _bpairs
    _all_bumped_cargo_abspaths.update(_babsp)
_unbumped_cargo_pairs = {pair for ap, pair in _all_pre_local_cargo.items() if ap not in _all_bumped_cargo_abspaths}

for cargo_rel, lock_cands in (("Cargo.toml", ("Cargo.lock",)), ("src-tauri/Cargo.toml", ("src-tauri/Cargo.lock", "Cargo.lock"))):
    if cargo_rel == "Cargo.toml" and _skip_independent_root_ws:
        continue
    bump_toml_section(cargo_rel, {"package", "workspace.package"})
    if cargo_rel in updated:
        c_pairs = _pre_cargo_ident_map.get(cargo_rel, set())
        for lc in lock_cands:
            sync_cargo_lock(lc, c_pairs, _unbumped_cargo_pairs)

bump_toml_section("pyproject.toml", {"project", "tool.poetry"})

if staged_writes:
    tx_id = "%d-%d-%s" % (os.getpid(), time.time_ns(), os.urandom(4).hex())
    tmp_paths = []
    tmp_pairs = []
    swapped_baks = []
    owned_baks = []
    try:
        for idx, (rel_p, new_txt) in enumerate(staged_writes.items()):
            abs_p = _check_manifest_path_safe(rel_p)
            orig_mode = stat.S_IMODE(os.lstat(abs_p).st_mode)
            tmp_p = os.path.join(os.path.dirname(abs_p), ".sync-ver-new-%s-%d-%s" % (tx_id, idx, os.path.basename(abs_p)))
            tmp_paths.append(tmp_p)
            new_bytes = new_txt.encode("utf-8")
            tfd = os.open(tmp_p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, orig_mode)
            try:
                os.fchmod(tfd, orig_mode)
                mv = memoryview(new_bytes)
                w_off = 0
                while w_off < len(mv):
                    w_off += os.write(tfd, mv[w_off:])
            finally:
                os.close(tfd)
            tmp_pairs.append((rel_p, abs_p, tmp_p, idx, orig_mode))
        for rel_p, abs_p, tmp_p, idx, orig_mode in tmp_pairs:
            _check_manifest_path_safe(rel_p)
            bak_p = os.path.join(os.path.dirname(abs_p), ".sync-ver-bak-%s-%d-%s" % (tx_id, idx, os.path.basename(abs_p)))
            owned_baks.append(bak_p)
            try:
                os.link(abs_p, bak_p)
            except OSError:
                old_b = open(abs_p, "rb").read()
                bfd = os.open(bak_p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, orig_mode)
                bak_ok = False
                try:
                    os.fchmod(bfd, orig_mode)
                    bmv = memoryview(old_b)
                    boff = 0
                    while boff < len(bmv):
                        boff += os.write(bfd, bmv[boff:])
                    bak_ok = True
                finally:
                    os.close(bfd)
                    if not bak_ok:
                        try:
                            os.unlink(bak_p)
                        except OSError:
                            pass
            swapped_baks.append((abs_p, bak_p))
            os.replace(tmp_p, abs_p)
            if tmp_p in tmp_paths:
                tmp_paths.remove(tmp_p)
    except BaseException as exc:
        rb_errs = []
        retained_baks = set()
        for abs_p, bak_p in reversed(swapped_baks):
            try:
                if os.path.lexists(bak_p):
                    os.replace(bak_p, abs_p)
                    if os.path.lexists(bak_p):
                        os.unlink(bak_p)
            except OSError as rb_e:
                if os.path.lexists(bak_p):
                    retained_baks.add(bak_p)
                    rb_errs.append("%s (%s; backup retained at %s)" % (abs_p, rb_e, bak_p))
                else:
                    rb_errs.append("%s (%s)" % (abs_p, rb_e))
        for tp in tmp_paths:
            try:
                if os.path.lexists(tp):
                    os.unlink(tp)
            except OSError:
                pass
        for bp in owned_baks:
            if bp in retained_baks:
                continue
            try:
                if os.path.lexists(bp):
                    os.unlink(bp)
            except OSError:
                pass
        if rb_errs:
            raise RuntimeError("sync-version failed (%s) and rollback encountered errors: %s" % (exc, "; ".join(rb_errs)))
        raise
    else:
        for bp in owned_baks:
            try:
                if os.path.lexists(bp):
                    os.unlink(bp)
            except OSError:
                pass

if updated:
    print("MANIFEST_MODE=synced (%s -> %s)" % (", ".join(updated), ver))
else:
    print("MANIFEST_MODE=tag_only (未检测到版本清单文件，采用纯 Git Annotated Tag 直发模式)")
PY
    ;;

  record-build)
    TAG="${2:?用法: scripts/release-preflight.sh record-build <vX.Y.Z> [build-cmd]}"
    BUILD_CMD="${3:-${RELEASE_BUILD_CMD:-$DEFAULT_RELEASE_BUILD_CMD}}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    # R5: Secret file tracking guard
    LEAKED_FILES="$(git -c core.quotepath=false ls-files | awk '/(^|\/)(\.env(\.production|\.local)?|id_rsa|.*\.(pem|p12|pfx|key|mobileprovision))$/ && !/\.(example|sample|template|pub)$/ {print}')"
    if [[ -n "$LEAKED_FILES" ]]; then
      echo "ERROR [R5 密钥泄露阻断]: Git 已跟踪文件中发现疑似私钥或生产环境凭据文件：" >&2
      echo "$LEAKED_FILES" >&2
      exit 1
    fi

    if ! cmd_has_executable_tokens "$BUILD_CMD" || is_unreplaced_initializer_placeholder "$BUILD_CMD"; then
      echo "ERROR: 未配置有效的全量生产构建命令 (RELEASE_BUILD_CMD 不能为空、纯空白、纯注释或未替换占位符)！发版前严禁仅依赖差量检查，必须传入全量测试与生产构建命令。" >&2
      exit 1
    fi

    rm -f "${QA_DIR}/build.json" "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/EVIDENCE_SEAL" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/dmg-verified.json" "${QA_DIR}/LOCAL_DIST_ARTIFACTS.json" "${QA_DIR}/SHA256SUMS.txt" "${QA_DIR}/LOCAL_QA_SHA256SUMS.txt" "${QA_DIR}/REMOTE_VERIFIED_SHA256SUMS.txt" "${QA_DIR}/publish-plan.json"
    rm -rf "${QA_DIR}/staged-app"

    BUILD_EPOCH="$(python3 -c 'import os, sys; p = sys.argv[1]; open(p, "wb").close(); ep = os.path.getmtime(p); os.unlink(p); print(repr(ep))' "${QA_DIR}/.build-epoch-probe.$$")"
    echo "=== [Gate R4 · 全量测试与生产级打包预演] 执行: ${BUILD_CMD} ==="
    BUILD_RC=0
    if CI="${CI:-true}" bash -e -o pipefail -c "$BUILD_CMD" < /dev/null; then
      BUILD_RC=0
    else
      BUILD_RC=$?
    fi
    if (( BUILD_RC != 0 )); then
      echo "ERROR: 全量生产构建或回归测试失败 (exit=${BUILD_RC})！请修复后再继续发版验收。" >&2
      exit 1
    fi

    BUILT_SHA="$(git rev-parse HEAD)"
    python3 - "${QA_DIR}/build.json" "$TAG" "$BUILT_SHA" "$BUILD_EPOCH" "$BUILD_CMD" <<'PY'
import json, sys
out_p, tag, sha, ep, cmd = sys.argv[1:6]
with open(out_p, "w", encoding="utf-8") as fh:
    json.dump({"tag": tag, "built_sha": sha, "build_epoch": float(ep), "build_cmd": cmd}, fh, indent=2)
PY
    rm -f "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/EVIDENCE_SEAL" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/dmg-verified.json" "${QA_DIR}/LOCAL_DIST_ARTIFACTS.json" "${QA_DIR}/SHA256SUMS.txt" "${QA_DIR}/LOCAL_QA_SHA256SUMS.txt" "${QA_DIR}/REMOTE_VERIFIED_SHA256SUMS.txt" "${QA_DIR}/publish-plan.json"
    rm -rf "${QA_DIR}/staged-app"
    echo "[Gate R4/R5 通过] 已签发生产构建基线印章 (SHA=${BUILT_SHA:0:7}, epoch=${BUILD_EPOCH})。"
    ;;

  verify-dmg)
    VERIFY_DMG_ROLE="local_qa"
    SEEN_DMG_ROLE_FLAG=""
    END_DMG_OPTS=0
    TAG=""
    DMG_PATH=""
    FALLBACK_APP=""
    shift
    while (( $# > 0 )); do
      if (( END_DMG_OPTS == 0 )); then
        case "$1" in
          --remote-official)
            if [[ -n "$SEEN_DMG_ROLE_FLAG" && "$SEEN_DMG_ROLE_FLAG" != "remote_official" ]]; then
              echo "ERROR: verify-dmg 参数 --local-qa 与 --remote-official 互斥，不能同时传入！" >&2
              exit 1
            fi
            SEEN_DMG_ROLE_FLAG="remote_official"
            VERIFY_DMG_ROLE="remote_official"
            shift
            continue
            ;;
          --local-qa)
            if [[ -n "$SEEN_DMG_ROLE_FLAG" && "$SEEN_DMG_ROLE_FLAG" != "local_qa" ]]; then
              echo "ERROR: verify-dmg 参数 --local-qa 与 --remote-official 互斥，不能同时传入！" >&2
              exit 1
            fi
            SEEN_DMG_ROLE_FLAG="local_qa"
            VERIFY_DMG_ROLE="local_qa"
            shift
            continue
            ;;
          --)
            END_DMG_OPTS=1
            shift
            continue
            ;;
          -*)
            echo "ERROR: verify-dmg 未知参数 '$1'（支持: --local-qa | --remote-official | --）" >&2
            exit 1
            ;;
        esac
      fi
      if [[ -z "$TAG" ]]; then
        TAG="$1"
      elif [[ -z "$DMG_PATH" ]]; then
        DMG_PATH="$1"
      elif [[ -z "$FALLBACK_APP" ]]; then
        FALLBACK_APP="$1"
      else
        echo "ERROR: verify-dmg 多余参数 '$1'" >&2
        exit 1
      fi
      shift
    done
    if [[ "$VERIFY_DMG_ROLE" == "remote_official" ]]; then
      REQUIRE_STRICT_CODESIGN=1
    fi
    if [[ -z "$TAG" ]] || [[ -z "$DMG_PATH" ]]; then
      echo "用法: scripts/release-preflight.sh verify-dmg <vX.Y.Z> <path/to/app.dmg> [fallback.app] [--remote-official]" >&2
      exit 1
    fi
    if [[ -L "$DMG_PATH" ]]; then
      echo "ERROR: verify-dmg 拒绝符号链接 .dmg 路径（请直接传入真实 .dmg 产物文件）: $DMG_PATH" >&2
      exit 1
    fi
    validate_release_asset_publisher "${RELEASE_ASSET_PUBLISHER:-$DEFAULT_RELEASE_ASSET_PUBLISHER}" || exit 1
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    RAW_VER="${TAG#v}"

    if [[ ! -f "$DMG_PATH" ]] || [[ ! -s "$DMG_PATH" ]]; then
      echo "ERROR: 找不到有效的 .dmg 产物文件: $DMG_PATH" >&2
      exit 1
    fi
    HEAD_SHA="$(git rev-parse HEAD)"
    if [[ "$VERIFY_DMG_ROLE" == "local_qa" ]]; then
      if [[ ! -f "${QA_DIR}/build.json" || -L "${QA_DIR}/build.json" ]]; then
        echo "ERROR: 请先执行 record-build 生成当前提交的生产构建基线印章，再校验本地 .dmg 产物！" >&2
        exit 1
      fi
      python3 - "${QA_DIR}/build.json" "$HEAD_SHA" "$DMG_PATH" <<'PY'
import json, os, sys
bp, head_sha, dmg_p = sys.argv[1:4]
b = json.load(open(bp, "r", encoding="utf-8"))
if b.get("built_sha") != head_sha:
    sys.stderr.write("ERROR: build.json 记录 SHA (%s) != 当前 HEAD (%s)，请先重跑 record-build 重打最新 .dmg！\n" % (str(b.get("built_sha"))[:7], head_sha[:7]))
    sys.exit(1)
if os.path.getmtime(dmg_p) < float(b.get("build_epoch", 0.0)):
    sys.stderr.write("ERROR: .dmg 文件修改时间早于本次 record-build 构建时间（严禁挂载旧构建残留的陈旧 .dmg）: %s\n" % dmg_p)
    sys.exit(1)
PY
    fi

    DMG_SHA256="$(python3 - "$DMG_PATH" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
PY
)"
    APP_BUNDLE_NAME=""
    CODESIGN_STATE="skipped_non_darwin"
    FOUND_APP=""
    MOUNTED_OK=0
    if [[ "$(uname -s)" == "Darwin" ]]; then
      MNT_DIR="$(mktemp -d /tmp/rc-dmg.XXXXXX)"
      cleanup_dmg() {
        if (( MOUNTED_OK == 1 )); then
          hdiutil detach "$MNT_DIR" -force >/dev/null 2>&1 || true
        fi
        rmdir "$MNT_DIR" >/dev/null 2>&1 || true
      }
      trap cleanup_dmg EXIT
      if [[ "$VERIFY_DMG_ROLE" == "remote_official" ]] || [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]]; then
        if command -v hdiutil >/dev/null 2>&1 && hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MNT_DIR" >/dev/null 2>&1; then
          MOUNTED_OK=1
          FOUND_APP="$(find "$MNT_DIR" -maxdepth 2 -name "*.app" -type d | head -n 1 || true)"
        else
          echo "ERROR: 严格验签 / --remote-official 模式下必须通过 hdiutil 实际挂载并校验 ${DMG_PATH}，禁止回退读取外部 .app 目录！" >&2
          exit 1
        fi
      elif command -v hdiutil >/dev/null 2>&1 && hdiutil attach "$DMG_PATH" -nobrowse -readonly -mountpoint "$MNT_DIR" >/dev/null 2>&1; then
        MOUNTED_OK=1
        FOUND_APP="$(find "$MNT_DIR" -maxdepth 2 -name "*.app" -type d | head -n 1 || true)"
      else
        DMG_DIR="$(cd "$(dirname "$DMG_PATH")" && pwd)"
        for cand_app in "$FALLBACK_APP" "$DMG_DIR"/*.app "$DMG_DIR"/../macos/*.app "$DMG_DIR"/../mac*/*.app; do
          if [[ -n "$cand_app" ]] && [[ -d "$cand_app" ]]; then
            FOUND_APP="$cand_app"
            break
          fi
        done
        if [[ -z "$FOUND_APP" ]]; then
          echo "ERROR: 当前终端处于受限沙箱无法调用 hdiutil 挂载 ${DMG_PATH}，且未在同级构建目录找到配套 .app 包（可在第 4 参数传入 .app 路径或在非沙箱终端执行 verify-dmg）！" >&2
          exit 1
        fi
      fi
      if [[ -z "$FOUND_APP" ]]; then
        echo "ERROR: 挂载 ${DMG_PATH} 后未在镜像内找到任何 .app 应用包！" >&2
        exit 1
      fi
      APP_BUNDLE_NAME="$(basename "$FOUND_APP")"
      # Gate R3b + R6: Info.plist 版本强核验（缺失/软链/空版本/不匹配一律阻断）与生产包零测试后门污染阻断
      python3 - "$FOUND_APP" "$RAW_VER" "${ALLOW_WEBDRIVER_IN_DMG:-0}" <<'PY'
import os, plistlib, sys
app_root, raw_ver, allow_wd = sys.argv[1:4]
plist_p = os.path.join(app_root, "Contents", "Info.plist")
if os.path.islink(plist_p) or not os.path.isfile(plist_p):
    sys.stderr.write("ERROR: 应用包缺少有效的 Contents/Info.plist（或为非法符号链接）: %s\n" % plist_p)
    sys.exit(1)
try:
    with open(plist_p, "rb") as pfh:
        pl_data = plistlib.load(pfh)
except Exception as exc:
    sys.stderr.write("ERROR: 解析 Contents/Info.plist 失败 (%s): %s\n" % (plist_p, exc))
    sys.exit(1)
b_ver = str(pl_data.get("CFBundleShortVersionString", "")).strip() if isinstance(pl_data, dict) else ""
base_ver = raw_ver.split("-", 1)[0]
if not b_ver or (b_ver != raw_ver and b_ver != base_ver):
    sys.stderr.write("ERROR: 应用包 Info.plist CFBundleShortVersionString (%r) 与目标发版号 (%s) 不一致或缺失！请先运行 sync-version 再重新打包。\n" % (b_ver, raw_ver))
    sys.exit(1)
NEEDLES = (b"TAURI_WEBDRIVER_PORT", b"tauri_plugin_wdio_webdriver")
max_n = max(len(n) for n in NEEDLES)

def scan_file(fp, rel_label):
    tail = b""
    with open(fp, "rb") as fh:
        while True:
            chunk = fh.read(4194304)
            if not chunk:
                break
            buf = tail + chunk
            for nd in NEEDLES:
                if nd in buf:
                    sys.stderr.write("ERROR [Gate R6 生产包测试后门污染阻断]: 正式 .dmg 应用二进制 (%s) 内检出测试插件符号 %s！正式生产包严禁开启 --features isolated-test，请分离纯净生产构建与实机测试构建！\n" % (rel_label, nd.decode("ascii")))
                    sys.exit(1)
            tail = buf[-max_n:]

macos_dir = os.path.join(app_root, "Contents", "MacOS")
if allow_wd != "1" and os.path.isdir(macos_dir):
    for name in sorted(os.listdir(macos_dir)):
        fp = os.path.join(macos_dir, name)
        if os.path.isfile(fp) and not os.path.islink(fp):
            scan_file(fp, "Contents/MacOS/" + name)

fw_dir = os.path.join(app_root, "Contents", "Frameworks")
if allow_wd != "1":
    if os.path.isdir(fw_dir):
        for root, _, files in os.walk(fw_dir):
            for name in sorted(files):
                fp = os.path.join(root, name)
                if (name.endswith(".dylib") or ".framework/" in fp.replace("\\", "/")) and os.path.isfile(fp) and not os.path.islink(fp):
                    scan_file(fp, os.path.relpath(fp, app_root))
PY
      DEV_ID_REQ='anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] and certificate leaf[field.1.2.840.113635.100.6.1.13]'
      if (( MOUNTED_OK == 1 )) && codesign --verify --deep --strict -R="$DEV_ID_REQ" "$FOUND_APP" >/dev/null 2>&1; then
        CODESIGN_STATE="verified_strict"
      elif [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]]; then
        echo "ERROR: 应用未通过 Apple Developer ID Application 严格签名校验（拒绝未签名、ad-hoc、开发证书或自签名证书）！" >&2
        exit 1
      else
        CODESIGN_STATE="unsigned_or_adhoc_warning"
      fi
      if [[ "$VERIFY_DMG_ROLE" == "local_qa" ]]; then
        STAGED_DIR="${QA_DIR}/staged-app"
        rm -rf "$STAGED_DIR" && mkdir -p "$STAGED_DIR"
        ditto "$FOUND_APP" "${STAGED_DIR}/${APP_BUNDLE_NAME}"
      fi
      cleanup_dmg
      trap - EXIT
    elif [[ -n "$FALLBACK_APP" ]] && [[ -d "$FALLBACK_APP" ]]; then
      FOUND_APP="$FALLBACK_APP"
      APP_BUNDLE_NAME="$(basename "$FOUND_APP")"
      python3 - "$FOUND_APP" "$RAW_VER" "${ALLOW_WEBDRIVER_IN_DMG:-0}" <<'PY'
import os, plistlib, sys
app_root, raw_ver, allow_wd = sys.argv[1:4]
plist_p = os.path.join(app_root, "Contents", "Info.plist")
if os.path.islink(plist_p) or not os.path.isfile(plist_p):
    sys.stderr.write("ERROR: 应用包缺少有效的 Contents/Info.plist（或为非法符号链接）: %s\n" % plist_p)
    sys.exit(1)
try:
    with open(plist_p, "rb") as pfh:
        pl_data = plistlib.load(pfh)
except Exception as exc:
    sys.stderr.write("ERROR: 解析 Contents/Info.plist 失败 (%s): %s\n" % (plist_p, exc))
    sys.exit(1)
b_ver = str(pl_data.get("CFBundleShortVersionString", "")).strip() if isinstance(pl_data, dict) else ""
base_ver = raw_ver.split("-", 1)[0]
if not b_ver or (b_ver != raw_ver and b_ver != base_ver):
    sys.stderr.write("ERROR: 应用包 Info.plist CFBundleShortVersionString (%r) 与目标发版号 (%s) 不一致或缺失！请先运行 sync-version 再重新打包。\n" % (b_ver, raw_ver))
    sys.exit(1)
NEEDLES = (b"TAURI_WEBDRIVER_PORT", b"tauri_plugin_wdio_webdriver")
max_n = max(len(n) for n in NEEDLES)

def scan_file(fp, rel_label):
    tail = b""
    with open(fp, "rb") as fh:
        while True:
            chunk = fh.read(4194304)
            if not chunk:
                break
            buf = tail + chunk
            for nd in NEEDLES:
                if nd in buf:
                    sys.stderr.write("ERROR [Gate R6 生产包测试后门污染阻断]: 正式 .dmg 应用二进制 (%s) 内检出测试插件符号 %s！正式生产包严禁开启 --features isolated-test，请分离纯净生产构建与实机测试构建！\n" % (rel_label, nd.decode("ascii")))
                    sys.exit(1)
            tail = buf[-max_n:]

macos_dir = os.path.join(app_root, "Contents", "MacOS")
if allow_wd != "1" and os.path.isdir(macos_dir):
    for name in sorted(os.listdir(macos_dir)):
        fp = os.path.join(macos_dir, name)
        if os.path.isfile(fp) and not os.path.islink(fp):
            scan_file(fp, "Contents/MacOS/" + name)

fw_dir = os.path.join(app_root, "Contents", "Frameworks")
if allow_wd != "1":
    if os.path.isdir(fw_dir):
        for root, _, files in os.walk(fw_dir):
            for name in sorted(files):
                fp = os.path.join(root, name)
                if (name.endswith(".dylib") or ".framework/" in fp.replace("\\", "/")) and os.path.isfile(fp) and not os.path.islink(fp):
                    scan_file(fp, os.path.relpath(fp, app_root))
PY
      if [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]]; then
        echo "ERROR: 非 macOS 宿主机无法执行 codesign 严格签名核验 (REQUIRE_STRICT_CODESIGN=1)，请切回本地 macOS 主机执行 verify-dmg！" >&2
        exit 1
      fi
    elif [[ "${ALLOW_NON_DARWIN_DMG_HASH_ONLY:-0}" != "1" ]]; then
      echo "ERROR: macOS .dmg 真包挂载、Info.plist 版本核验、codesign 签名校验与 Gate R6 二进制验毒必须在 macOS (Darwin) 宿主机执行！" >&2
      exit 1
    fi
    if [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]] && [[ "$CODESIGN_STATE" != "verified_strict" ]]; then
      echo "ERROR: 严格签名校验未通过 (codesign=${CODESIGN_STATE})，拒绝放行 --remote-official / REQUIRE_STRICT_CODESIGN=1！" >&2
      exit 1
    fi

    python3 - "$QA_DIR" "$DMG_PATH" "$DMG_SHA256" "$APP_BUNDLE_NAME" "$CODESIGN_STATE" "$HEAD_SHA" "$VERIFY_DMG_ROLE" "${RELEASE_ASSET_PUBLISHER:-}" "${DEFAULT_RELEASE_ASSET_PUBLISHER:-}" "$MOUNTED_OK" <<'PY'
import json, os, sys
qa_dir, dmg_p, sha, app_name, cs, v_sha, role, env_pub, cfg_pub, mounted_ok_raw = sys.argv[1:11]
out_p = os.path.join(qa_dir, "dmg-verified.json")
local_sums_p = os.path.join(qa_dir, "LOCAL_QA_SHA256SUMS.txt")
remote_sums_p = os.path.join(qa_dir, "REMOTE_VERIFIED_SHA256SUMS.txt")
dist_sums_p = os.path.join(qa_dir, "SHA256SUMS.txt")
scope_p = os.path.join(qa_dir, "scope.json")
ci_creates = False
if os.path.isfile(scope_p):
    try:
        sc = json.load(open(scope_p, "r", encoding="utf-8"))
        ci_creates = bool(sc.get("ci_creates_release"))
    except Exception:
        ci_creates = False
eff_pub = env_pub.strip() or cfg_pub.strip() or ("ci-workflow" if ci_creates else "unspecified")
mounted_ok = (mounted_ok_raw == "1")
is_distributable = bool(role == "local_qa" and eff_pub == "local-explicit" and mounted_ok and cs == "verified_strict")

import hashlib, re as _vd_re, time as _vd_time
_vd_tx = "%d.%d.%s" % (os.getpid(), _vd_time.time_ns(), os.urandom(4).hex())
_SAFE_GH_ASSET_NAME_RE = _vd_re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9._+-]*[A-Za-z0-9])?$")
abs_dmg_p = os.path.abspath(dmg_p)
fname = os.path.basename(abs_dmg_p)
_reserved_manifests = {"sha256sums.txt", "sha256sums", "local_qa_sha256sums.txt", "remote_verified_sha256sums.txt"}
if (
    not fname
    or fname != fname.strip()
    or not _SAFE_GH_ASSET_NAME_RE.fullmatch(fname)
    or "#" in fname
    or "#" in abs_dmg_p
    or "/" in fname
    or "\\" in fname
    or ".." in fname
    or fname.lower() in _reserved_manifests
    or any(ord(c) < 32 or ord(c) == 127 for c in fname)
):
    sys.stderr.write("ERROR: .dmg 产物文件名或路径非法（需匹配 GitHub 安全资产文件名 ^[A-Za-z0-9][A-Za-z0-9._+-]*[A-Za-z0-9]$，禁止首尾句点、空格、'#'、前导连字符、'..' 或保留校验清单名）: %r\n" % dmg_p)
    sys.exit(1)
entry = {
    "dmg_path": os.path.abspath(dmg_p),
    "dmg_filename": fname,
    "sha256": sha,
    "app_bundle": app_name,
    "codesign": cs,
    "mounted_ok": mounted_ok,
    "artifact_role": role,
    "distributable": is_distributable,
}

local_qa = []
remote_off = []
prev_top = None
import stat as _vd_stat
if os.path.lexists(out_p):
    if os.path.islink(out_p) or not _vd_stat.S_ISREG(os.lstat(out_p).st_mode):
        sys.stderr.write("ERROR: dmg-verified.json 不是常规文件或为非法符号链接！\n")
        sys.exit(1)
    try:
        prev = json.load(open(out_p, "r", encoding="utf-8"))
        if not isinstance(prev, dict):
            raise ValueError("root must be object")
        if prev.get("verified_sha") == v_sha:
            prev_top = prev
            if isinstance(prev.get("local_qa_artifacts"), list):
                local_qa = [x for x in prev["local_qa_artifacts"] if isinstance(x, dict)]
            elif isinstance(prev.get("artifacts"), list):
                local_qa = [x for x in prev["artifacts"] if isinstance(x, dict)]
            if isinstance(prev.get("remote_official_artifacts"), list):
                remote_off = [x for x in prev["remote_official_artifacts"] if isinstance(x, dict)]
    except Exception as exc:
        sys.stderr.write("ERROR: 现有 dmg-verified.json 已损坏 (%s)，请先重跑 record-build 重置构建台账！\n" % exc)
        sys.exit(1)

if role == "remote_official":
    remote_off = [x for x in remote_off if x.get("dmg_filename") != fname]
    remote_off.append(entry)
else:
    local_qa = [x for x in local_qa if x.get("dmg_filename") != fname]
    local_qa.append(entry)

if role == "local_qa":
    for item in local_qa:
        item["distributable"] = bool(
            eff_pub == "local-explicit"
            and item.get("mounted_ok") is True
            and item.get("codesign") == "verified_strict"
        )
else:
    for item in local_qa:
        item["distributable"] = bool(
            eff_pub == "local-explicit"
            and item.get("distributable") is True
            and item.get("mounted_ok") is True
            and item.get("codesign") == "verified_strict"
        )
dist_list = [x for x in local_qa if x.get("distributable") is True]
top_entry = entry if (role == "local_qa" or not prev_top or prev_top.get("artifact_role") != "local_qa") else {
    "dmg_path": prev_top.get("dmg_path", entry["dmg_path"]),
    "dmg_filename": prev_top.get("dmg_filename", entry["dmg_filename"]),
    "sha256": prev_top.get("sha256", entry["sha256"]),
    "app_bundle": prev_top.get("app_bundle", entry["app_bundle"]),
    "codesign": prev_top.get("codesign", entry["codesign"]),
    "mounted_ok": bool(prev_top.get("mounted_ok", False)),
    "artifact_role": prev_top.get("artifact_role", "local_qa"),
    "distributable": bool(
        eff_pub == "local-explicit"
        and prev_top.get("distributable") is True
        and prev_top.get("mounted_ok") is True
        and prev_top.get("codesign") == "verified_strict"
    ),
}
payload = dict(top_entry)
payload["verified_sha"] = v_sha
payload["asset_publisher"] = eff_pub
payload["local_qa_artifacts"] = local_qa
payload["remote_official_artifacts"] = remote_off
payload["distributable_artifacts"] = dist_list
payload["artifacts"] = local_qa

non_dmg_qa = []
non_dmg_dist = []
non_dmg_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
ndm_to_sync = None
if os.path.lexists(non_dmg_p):
    if os.path.islink(non_dmg_p) or not _vd_stat.S_ISREG(os.lstat(non_dmg_p).st_mode):
        sys.stderr.write("ERROR: LOCAL_DIST_ARTIFACTS.json 不是常规文件或为非法符号链接！\n")
        sys.exit(1)
    try:
        ndm = json.load(open(non_dmg_p, "r", encoding="utf-8"))
        if not isinstance(ndm, dict) or not isinstance(ndm.get("artifacts"), list):
            raise ValueError("invalid LOCAL_DIST_ARTIFACTS.json schema")
        if ndm.get("verified_sha") == v_sha:
            ndm_dirty = (ndm.get("asset_publisher") != eff_pub)
            ndm["asset_publisher"] = eff_pub
            for it in ndm["artifacts"]:
                if not isinstance(it, dict) or not it.get("sha256") or not it.get("filename") or not it.get("path"):
                    raise ValueError("corrupt artifact entry in LOCAL_DIST_ARTIFACTS.json")
                it_p = str(it["path"])
                if os.path.islink(it_p) or not os.path.isfile(it_p) or hashlib.sha256(open(it_p, "rb").read()).hexdigest().lower() != str(it["sha256"]).lower():
                    sys.stderr.write("ERROR: LOCAL_DIST_ARTIFACTS.json 中记录的伴生产物已缺失或磁盘摘要发生篡改 (%s)，请重新执行 verify-artifacts！\n" % it_p)
                    sys.exit(1)
                new_it_dist = bool(eff_pub == "local-explicit" and (role == "local_qa" or it.get("distributable") is True))
                if it.get("distributable") is not new_it_dist:
                    it["distributable"] = new_it_dist
                    ndm_dirty = True
                non_dmg_qa.append(it)
                if new_it_dist:
                    non_dmg_dist.append(it)
            if ndm_dirty:
                ndm_to_sync = ndm
    except SystemExit:
        raise
    except Exception as exc:
        sys.stderr.write("ERROR: 读取伴生 LOCAL_DIST_ARTIFACTS.json 失败 (%s)，请重跑 record-build 或 verify-artifacts！\n" % exc)
        sys.exit(1)

for prev_d in local_qa:
    if not (role == "local_qa" and prev_d.get("dmg_filename") == fname):
        p_dp = str(prev_d.get("dmg_path", ""))
        if not p_dp or os.path.islink(p_dp) or not os.path.isfile(p_dp) or hashlib.sha256(open(p_dp, "rb").read()).hexdigest().lower() != str(prev_d.get("sha256", "")).lower():
            sys.stderr.write("ERROR: dmg-verified.json 中记录的既有 DMG 产物已缺失或磁盘摘要变化 (%s)，请重跑 record-build 后重新验包！\n" % p_dp)
            sys.exit(1)

if role == "local_qa":
    dmg_names = set(item["dmg_filename"] for item in local_qa if item.get("dmg_filename"))
    non_dmg_names = set(item["filename"] for item in non_dmg_qa if item.get("filename"))
    overlap = sorted(dmg_names & non_dmg_names)
    if overlap:
        sys.stderr.write("ERROR: verify-dmg 与 LOCAL_DIST_ARTIFACTS.json 存在重名产物: %s\n" % ", ".join(overlap))
        sys.exit(1)

if ndm_to_sync is not None:
    ndm_tmp = "%s.tmp.%s" % (non_dmg_p, _vd_tx)
    with open(ndm_tmp, "w", encoding="utf-8") as nfh:
        json.dump(ndm_to_sync, nfh, indent=2)
    os.replace(ndm_tmp, non_dmg_p)

out_tmp = "%s.tmp.%s" % (out_p, _vd_tx)
with open(out_tmp, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
os.replace(out_tmp, out_p)

local_qa_pairs = [(item["sha256"], item["dmg_filename"]) for item in local_qa] + [(item["sha256"], item["filename"]) for item in non_dmg_qa]
if local_qa_pairs:
    with open(local_sums_p, "w", encoding="utf-8") as sf:
        for h_hex, name_str in local_qa_pairs:
            sf.write("%s  %s\n" % (h_hex, name_str))
elif os.path.isfile(local_sums_p):
    os.unlink(local_sums_p)
if remote_off:
    with open(remote_sums_p, "w", encoding="utf-8") as rf:
        for item in remote_off:
            rf.write("%s  %s\n" % (item["sha256"], item["dmg_filename"]))
elif os.path.isfile(remote_sums_p):
    os.unlink(remote_sums_p)

has_unsigned_local_dmg = any(not (x.get("mounted_ok") is True and x.get("codesign") == "verified_strict") for x in local_qa)
combined_dist_pairs = (
    [(item["sha256"], item["dmg_filename"]) for item in dist_list]
    + [(item["sha256"], item["filename"]) for item in non_dmg_dist]
) if (eff_pub == "local-explicit" and not has_unsigned_local_dmg) else []

if role == "local_qa":
    if combined_dist_pairs:
        with open(dist_sums_p, "w", encoding="utf-8") as df:
            for h_hex, name_str in combined_dist_pairs:
                df.write("%s  %s\n" % (h_hex, name_str))
    elif os.path.isfile(dist_sums_p):
        os.unlink(dist_sums_p)
elif (eff_pub != "local-explicit" or has_unsigned_local_dmg or not combined_dist_pairs) and os.path.isfile(dist_sums_p):
    os.unlink(dist_sums_p)
plan_p = os.path.join(qa_dir, "publish-plan.json")
if os.path.isfile(plan_p):
    os.unlink(plan_p)
PY
    # 若当前 HEAD 已获 judge 签发 QA_APPROVED，同步刷新内部 QA 报告 RELEASE_VERIFICATION.md（严格区分本地验收包与远端只读复验包，禁止混写且严禁贴入外部部署模式公开正文）
    if qa_approved_is_fresh "$QA_DIR" "$HEAD_SHA" && [[ -f "${QA_DIR}/matrix.json" ]] && [[ -f "${QA_DIR}/scope.json" ]]; then
      python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
import json, os, sys
qa_dir, tag, sha = sys.argv[1:4]
matrix = json.load(open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8"))
scope = json.load(open(os.path.join(qa_dir, "scope.json"), "r", encoding="utf-8"))
d = json.load(open(os.path.join(qa_dir, "dmg-verified.json"), "r", encoding="utf-8"))
rep_pub = d.get("asset_publisher") or scope.get("asset_publisher", "unspecified")
m_items = matrix.get("items", [])
pass_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "PASS")
skip_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "SKIP_EXTERNAL")
summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
    scope.get("baseline_mode", "strict_delta"),
    scope.get("diff_base_tag") or scope.get("last_tag") or "INITIAL",
    scope.get("notes_start_tag") or scope.get("last_stable_tag") or "INITIAL",
)
lines = [
    "### Internal QA Verification Report (%s) — Do Not Paste Into Public Release Body" % tag,
    "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (sha[:7], str(scope.get("freeze_sha", ""))[:7], b_label),
    "- Asset Publisher Policy: `%s` (CI creates Release: `%s`)" % (rep_pub, str(bool(scope.get("ci_creates_release", False))).lower()),
    "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
]
local_list = d.get("local_qa_artifacts") if isinstance(d.get("local_qa_artifacts"), list) else ([d] if d.get("dmg_filename") else [])
remote_list = d.get("remote_official_artifacts") if isinstance(d.get("remote_official_artifacts"), list) else []
for art in local_list:
    lines.append("- Local QA Build (non-distributable=%s): `%s` (`SHA256: %s`, codesign: `%s`)" % (str(not bool(art.get("distributable", False))).lower(), art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
for rart in remote_list:
    lines.append("- Remote Official Audited Artifact (read-only): `%s` (`SHA256: %s`, codesign: `%s`)" % (rart.get("dmg_filename"), rart.get("sha256"), rart.get("codesign")))
import stat as _rep_stat
nd_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
if os.path.lexists(nd_p) and not os.path.islink(nd_p) and _rep_stat.S_ISREG(os.lstat(nd_p).st_mode):
    nd = json.load(open(nd_p, "r", encoding="utf-8"))
    if isinstance(nd, dict) and nd.get("verified_sha") == sha and isinstance(nd.get("artifacts"), list):
        for nart in nd["artifacts"]:
            if isinstance(nart, dict) and nart.get("filename"):
                lines.append("- Local Non-DMG Verified Artifact (distributable=%s): `%s` (`SHA256: %s`)" % (str(bool(nart.get("distributable", False))).lower(), nart.get("filename"), nart.get("sha256")))
if scope.get("migration_files") or scope.get("env_templates_changed"):
    lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope.get("migration_files", []) + scope.get("env_templates_changed", [])))
with open(os.path.join(qa_dir, "RELEASE_VERIFICATION.md"), "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
    else
      rm -f "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"
    fi
    if [[ "$VERIFY_DMG_ROLE" == "remote_official" ]]; then
      echo "[远端正式 DMG 只读复验通过] ${DMG_PATH} (SHA256=${DMG_SHA256:0:16}..., codesign=${CODESIGN_STATE})，已记录至 ${QA_DIR}/REMOTE_VERIFIED_SHA256SUMS.txt（仅本地审计，严禁回传覆盖远端 Release 资产）。"
    else
      echo "[DMG 本地验收通过] ${DMG_PATH} (SHA256=${DMG_SHA256:0:16}..., codesign=${CODESIGN_STATE})，已提取至 ${QA_DIR}/staged-app 供实机一图一测（本地验收通过不代表已获 Developer ID 签名、Apple 公证、系统扩展或双架构分发资格）。"
    fi
    ;;

  verify-artifacts)
    TAG=""
    END_VA_OPTS=0
    declare -a VA_FILES=()
    shift
    while (( $# > 0 )); do
      if (( END_VA_OPTS == 0 )); then
        case "$1" in
          --)
            END_VA_OPTS=1
            shift
            continue
            ;;
          -*)
            echo "ERROR: verify-artifacts 未知选项 '$1'（用法: scripts/release-preflight.sh verify-artifacts <vX.Y.Z> [--] <file1> [file2 ...]）" >&2
            exit 1
            ;;
        esac
      fi
      if [[ -z "$TAG" ]]; then
        TAG="$1"
      else
        VA_FILES+=("$1")
      fi
      shift
    done
    if [[ -z "$TAG" ]] || (( ${#VA_FILES[@]} == 0 )); then
      echo "用法: scripts/release-preflight.sh verify-artifacts <vX.Y.Z> [--] <file1> [file2 ...]" >&2
      exit 1
    fi
    validate_release_asset_publisher "${RELEASE_ASSET_PUBLISHER:-$DEFAULT_RELEASE_ASSET_PUBLISHER}" || exit 1
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    if [[ ! -f "${QA_DIR}/build.json" ]]; then
      echo "ERROR: 请先执行 record-build 生成当前提交的生产构建基线印章，再校验非 DMG 本地产物！" >&2
      exit 1
    fi
    HEAD_SHA="$(git rev-parse HEAD)"
    python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" "${RELEASE_ASSET_PUBLISHER:-}" "${DEFAULT_RELEASE_ASSET_PUBLISHER:-}" "${VA_FILES[@]}" <<'PY'
import hashlib, json, os, pathlib, re, sys, time as _va_time
_va_tx = "%d.%d.%s" % (os.getpid(), _va_time.time_ns(), os.urandom(4).hex())
_SAFE_GH_ASSET_NAME_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9._+-]*[A-Za-z0-9])?$")
qa_dir, tag, head_sha, env_pub, cfg_pub = sys.argv[1:6]
file_args = sys.argv[6:]
bp = os.path.join(qa_dir, "build.json")
b = json.load(open(bp, "r", encoding="utf-8"))
if b.get("built_sha") != head_sha:
    sys.stderr.write("ERROR: build.json 记录 SHA (%s) != 当前 HEAD (%s)，请先重跑 record-build 再执行 verify-artifacts！\n" % (str(b.get("built_sha"))[:7], head_sha[:7]))
    sys.exit(1)
build_epoch = float(b.get("build_epoch", 0.0))

scope_p = os.path.join(qa_dir, "scope.json")
ci_creates = False
if os.path.isfile(scope_p):
    try:
        sc = json.load(open(scope_p, "r", encoding="utf-8"))
        ci_creates = bool(sc.get("ci_creates_release"))
    except Exception:
        ci_creates = False
eff_pub = env_pub.strip() or cfg_pub.strip() or ("ci-workflow" if ci_creates else "unspecified")

BLOCKED_EXTS = (".dmg", ".app", ".pkg", ".mpkg")
RESERVED_NAMES = {"sha256sums.txt", "sha256sums", "local_qa_sha256sums.txt", "remote_verified_sha256sums.txt"}
seen_names = set()
entries = []
for raw_p in file_args:
    raw_norm = raw_p.rstrip("/\\") or raw_p
    abs_p = os.path.abspath(raw_norm)
    if os.path.islink(raw_norm) or os.path.islink(abs_p):
        sys.stderr.write("ERROR: verify-artifacts 拒绝符号链接产物路径（请传入真实构建产物文件）: %s\n" % raw_p)
        sys.exit(1)
    real_p = os.path.realpath(abs_p)
    fn = os.path.basename(abs_p)
    if any(part.lower().endswith(BLOCKED_EXTS) for p_chk in (abs_p, real_p) for part in pathlib.PurePath(p_chk).parts):
        sys.stderr.write("ERROR: verify-artifacts 仅适用于非 Apple 安装包产物（如 CLI/tarball/wheel/Linux/Windows 包）；不支持直接传入独立 .app/.pkg/.mpkg，macOS 桌面产物须封装为 .dmg 走 verify-dmg 严格签名核验（或由 CI / external-deploy 签名分发），拒绝: %s\n" % raw_p)
        sys.exit(1)
    if not os.path.isfile(abs_p) or os.path.getsize(abs_p) <= 0:
        sys.stderr.write("ERROR: 找不到有效的非空产物文件: %s\n" % raw_p)
        sys.exit(1)
    if os.path.getmtime(abs_p) < build_epoch:
        sys.stderr.write("ERROR: 产物文件修改时间早于本次 record-build 构建时间（严禁复用旧构建产物）: %s\n" % raw_p)
        sys.exit(1)
    if fn.lower() in RESERVED_NAMES:
        sys.stderr.write("ERROR: 产物文件名与发版校验清单保留名冲突（禁止将 %s 本身作为构建产物传入）\n" % fn)
        sys.exit(1)
    if (
        not fn
        or fn != fn.strip()
        or not _SAFE_GH_ASSET_NAME_RE.fullmatch(fn)
        or "#" in fn
        or "#" in abs_p
        or "/" in fn
        or "\\" in fn
        or ".." in fn
        or any(ord(c) < 32 or ord(c) == 127 for c in fn)
    ):
        sys.stderr.write("ERROR: 产物文件名或路径非法（需匹配 GitHub 安全资产文件名 ^[A-Za-z0-9][A-Za-z0-9._+-]*[A-Za-z0-9]$，禁止首尾句点、空格、'#'、前导连字符、'..'、控制字符或路径分隔符）: %r\n" % raw_p)
        sys.exit(1)
    if fn in seen_names:
        sys.stderr.write("ERROR: 产物文件名重复: %s\n" % fn)
        sys.exit(1)
    seen_names.add(fn)
    h = hashlib.sha256()
    with open(abs_p, "rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    entries.append({
        "path": abs_p,
        "filename": fn,
        "sha256": h.hexdigest(),
        "distributable": bool(eff_pub == "local-explicit"),
    })

def _va_is_meta_only(aname):
    low = aname.strip().lower()
    if not low:
        return True
    if low in (
        "sha256sums.txt",
        "sha256sums",
        "sha512sums.txt",
        "sha512sums",
        "sha384sums.txt",
        "sha384sums",
        "sha224sums.txt",
        "sha224sums",
        "sha1sums.txt",
        "sha1sums",
        "md5sums.txt",
        "md5sums",
        "b2sums.txt",
        "b2sums",
        "sha256.txt",
        "sha512.txt",
        "sha384.txt",
        "sha224.txt",
        "sha1.txt",
        "md5.txt",
        "b2.txt",
        "sha256",
        "sha512",
        "sha384",
        "sha224",
        "sha1",
        "md5",
        "b2",
        "checksums.txt",
        "checksums",
        "checksum.txt",
        "checksum",
        "shasums.txt",
        "shasums",
        "shasums256.txt",
        "shasums512.txt",
        "local_qa_sha256sums.txt",
        "remote_verified_sha256sums.txt",
        "latest.json",
        "releases.json",
        "update.json",
        "sbom.json",
        "spdx.json",
        "cyclonedx.json",
        "provenance.json",
        "releases",
    ):
        return True
    if re.match(r"^(?:latest|alpha|beta|rc)(?:-[a-z0-9_]+)*\.(?:yml|yaml|json)$", low):
        return True
    if low.endswith((
        ".blockmap",
        ".asc",
        ".sig",
        ".minisig",
        ".gpg",
        ".pem",
        ".crt",
        ".cer",
        ".intoto.jsonl",
        ".spdx.json",
        ".sbom.json",
        ".cyclonedx.json",
        ".provenance.json",
    )):
        return True
    if re.search(
        r"\.(?:sha[-_]?(?:1|224|256|384|512)|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5|b2|blake2[bs])(?:[-_]?sums?)?(?:\.(?:txt|sum|sums|bsd))?$",
        low,
    ):
        return True
    if low.endswith((
        ".tar.gz",
        ".tgz",
        ".tar.xz",
        ".txz",
        ".tar.bz2",
        ".tbz2",
        ".tar.zst",
        ".tzst",
        ".zip",
        ".7z",
        ".rar",
        ".dmg",
        ".pkg",
        ".mpkg",
        ".msi",
        ".msix",
        ".appx",
        ".exe",
        ".deb",
        ".rpm",
        ".apk",
        ".aab",
        ".ipa",
        ".whl",
        ".jar",
        ".war",
        ".appimage",
        ".flatpak",
        ".snap",
        ".bin",
        ".elf",
        ".so",
        ".dylib",
        ".dll",
        ".wasm",
    )):
        return False
    if re.search(
        r"(?:^|[_.-])(?:sha[-_]?(?:1|224|256|384|512)[-_]?sums?|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5[-_]?sums?|b2[-_]?sums?|blake2[bs][-_]?sums?|checksums)(?:[_.-]v?[0-9][a-z0-9._-]*)?(?:\.(?:txt|sum|sums|bsd))?$",
        low,
    ):
        return True
    if re.search(
        r"(?:^|[_.-])(?:sha[-_]?(?:1|224|256|384|512)(?:[-_]?sums?)?|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5(?:[-_]?sums?)?|b2(?:[-_]?sums?)?|blake2[bs](?:[-_]?sums?)?|checksums?)(?:[_.-][a-z0-9._-]+)?\.(?:txt|sum|sums|bsd)$",
        low,
    ):
        return True
    return False

if not any(not _va_is_meta_only(e["filename"]) for e in entries):
    sys.stderr.write("ERROR: verify-artifacts 至少需要传入 1 个真实可交付构建产物（禁止仅传入校验和、签名或自动更新元数据文件）！\n")
    sys.exit(1)

dmg_local_qa = []
dmg_remote_off = []
dmeta_to_sync = None
dmg_p = os.path.join(qa_dir, "dmg-verified.json")
import stat as _va_lstat
if os.path.lexists(dmg_p):
    if os.path.islink(dmg_p) or not _va_lstat.S_ISREG(os.lstat(dmg_p).st_mode):
        sys.stderr.write("ERROR: dmg-verified.json 不是常规文件或为非法符号链接！\n")
        sys.exit(1)
    try:
        dmeta = json.load(open(dmg_p, "r", encoding="utf-8"))
        if not isinstance(dmeta, dict):
            raise ValueError("dmg-verified.json root must be object")
        if dmeta.get("verified_sha") == head_sha:
            if isinstance(dmeta.get("local_qa_artifacts"), list):
                dmg_local_qa = [x for x in dmeta["local_qa_artifacts"] if isinstance(x, dict) and x.get("sha256") and x.get("dmg_filename")]
            elif isinstance(dmeta.get("artifacts"), list):
                dmg_local_qa = [x for x in dmeta["artifacts"] if isinstance(x, dict) and x.get("sha256") and x.get("dmg_filename")]
            elif dmeta.get("dmg_filename") and dmeta.get("sha256") and dmeta.get("artifact_role", "local_qa") == "local_qa":
                dmg_local_qa = [dict(dmeta)]
            for dx in dmg_local_qa:
                dp_chk = str(dx.get("dmg_path", ""))
                if not dp_chk or os.path.islink(dp_chk) or not os.path.isfile(dp_chk) or hashlib.sha256(open(dp_chk, "rb").read()).hexdigest().lower() != str(dx.get("sha256", "")).lower():
                    sys.stderr.write("ERROR: dmg-verified.json 中记录的伴生 DMG 产物已缺失或磁盘摘要发生篡改 (%s)，请重新执行 verify-dmg！\n" % dp_chk)
                    sys.exit(1)
            if isinstance(dmeta.get("remote_official_artifacts"), list):
                dmg_remote_off = [x for x in dmeta["remote_official_artifacts"] if isinstance(x, dict) and x.get("dmg_filename")]
            dmeta_dirty = (dmeta.get("asset_publisher") != eff_pub)
            dmeta["asset_publisher"] = eff_pub
            for dx in dmg_local_qa:
                new_dx_dist = bool(eff_pub == "local-explicit" and dx.get("mounted_ok") is True and dx.get("codesign") == "verified_strict")
                if dx.get("distributable") is not new_dx_dist:
                    dx["distributable"] = new_dx_dist
                    dmeta_dirty = True
            new_dmg_dist = [x for x in dmg_local_qa if x.get("distributable") is True]
            if dmeta.get("distributable_artifacts") != new_dmg_dist:
                dmeta["distributable_artifacts"] = new_dmg_dist
                dmeta_dirty = True
            dmeta["local_qa_artifacts"] = dmg_local_qa
            dmeta["artifacts"] = dmg_local_qa
            if dmeta.get("artifact_role", "local_qa") == "local_qa" and dmeta.get("dmg_filename"):
                top_dist = bool(eff_pub == "local-explicit" and dmeta.get("mounted_ok") is True and dmeta.get("codesign") == "verified_strict")
                if dmeta.get("distributable") is not top_dist:
                    dmeta["distributable"] = top_dist
                    dmeta_dirty = True
            if dmeta_dirty:
                dmeta_to_sync = dmeta
    except SystemExit:
        raise
    except Exception as exc:
        sys.stderr.write("ERROR: 读取伴生 dmg-verified.json 失败 (%s)，请重跑 record-build 或 verify-dmg！\n" % exc)
        sys.exit(1)

dmg_names = set(x["dmg_filename"] for x in dmg_local_qa)
overlap = sorted(seen_names & dmg_names)
if overlap:
    sys.stderr.write("ERROR: verify-artifacts 与 dmg-verified.json 存在重名产物: %s\n" % ", ".join(overlap))
    sys.exit(1)

if dmeta_to_sync is not None:
    dmg_tmp = "%s.tmp.%s" % (dmg_p, _va_tx)
    with open(dmg_tmp, "w", encoding="utf-8") as dfh:
        json.dump(dmeta_to_sync, dfh, indent=2)
    os.replace(dmg_tmp, dmg_p)

dmg_has_unsigned = any(not (x.get("mounted_ok") is True and x.get("codesign") == "verified_strict") for x in dmg_local_qa)
dmg_dist = [x for x in dmg_local_qa if eff_pub == "local-explicit" and x.get("mounted_ok") is True and x.get("codesign") == "verified_strict"]

out_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
out_tmp = "%s.tmp.%s" % (out_p, _va_tx)
with open(out_tmp, "w", encoding="utf-8") as out:
    json.dump({"verified_sha": head_sha, "asset_publisher": eff_pub, "artifacts": entries}, out, indent=2)
os.replace(out_tmp, out_p)

local_sums_p = os.path.join(qa_dir, "LOCAL_QA_SHA256SUMS.txt")
with open(local_sums_p, "w", encoding="utf-8") as sf:
    for item in dmg_local_qa:
        sf.write("%s  %s\n" % (item["sha256"], item["dmg_filename"]))
    for item in entries:
        sf.write("%s  %s\n" % (item["sha256"], item["filename"]))

dist_sums_p = os.path.join(qa_dir, "SHA256SUMS.txt")
if eff_pub == "local-explicit" and not dmg_has_unsigned:
    with open(dist_sums_p, "w", encoding="utf-8") as df:
        for item in dmg_dist:
            df.write("%s  %s\n" % (item["sha256"], item["dmg_filename"]))
        for item in entries:
            df.write("%s  %s\n" % (item["sha256"], item["filename"]))
elif os.path.isfile(dist_sums_p):
    os.unlink(dist_sums_p)
plan_p = os.path.join(qa_dir, "publish-plan.json")
if os.path.isfile(plan_p):
    os.unlink(plan_p)

ev_ver_p = os.path.join(qa_dir, "EVIDENCE_VERIFIED")
ev_seal_p = os.path.join(qa_dir, "EVIDENCE_SEAL")
qa_app_p = os.path.join(qa_dir, "QA_APPROVED")
qa_seal_p = os.path.join(qa_dir, "QA_APPROVED_SEAL")
matrix_p = os.path.join(qa_dir, "matrix.json")
def _va_compute_qa_seal(qd):
    import stat as _seal_stat
    h = hashlib.sha256()
    for fn in ("scope.json", "build.json", "matrix.json"):
        p = os.path.join(qd, fn)
        if os.path.lexists(p):
            if not _seal_stat.S_ISREG(os.lstat(p).st_mode):
                return None
            with open(p, "rb") as fh:
                h.update(fn.encode("utf-8") + b"\0" + fh.read() + b"\0")
    ev_d = os.path.join(qd, "evidence")
    if os.path.lexists(ev_d):
        if os.path.islink(ev_d) or not os.path.isdir(ev_d):
            return None
        for wroot, wdirs, wfiles in os.walk(ev_d, topdown=True, followlinks=False):
            wdirs.sort()
            for d in wdirs:
                if os.path.islink(os.path.join(wroot, d)):
                    return None
            rel_d = os.path.relpath(wroot, ev_d).replace("\\", "/")
            if rel_d != ".":
                h.update(b"evdir:" + rel_d.encode("utf-8") + b"\0")
            for fn in sorted(wfiles):
                ep = os.path.join(wroot, fn)
                if not _seal_stat.S_ISREG(os.lstat(ep).st_mode):
                    return None
                rel_ep = os.path.relpath(ep, ev_d).replace("\\", "/")
                with open(ep, "rb") as ef:
                    h.update(b"ev:" + rel_ep.encode("utf-8") + b"\0" + ef.read() + b"\0")
    dmg_p = os.path.join(qd, "dmg-verified.json")
    if os.path.lexists(dmg_p):
        if not _seal_stat.S_ISREG(os.lstat(dmg_p).st_mode):
            return None
        try:
            d_obj = json.load(open(dmg_p, "r", encoding="utf-8"))
            if not isinstance(d_obj, dict):
                return None
            if isinstance(d_obj.get("local_qa_artifacts"), list):
                lqa = d_obj["local_qa_artifacts"]
            elif isinstance(d_obj.get("artifacts"), list):
                lqa = d_obj["artifacts"]
            elif d_obj.get("artifact_role", "local_qa") == "local_qa" and d_obj.get("dmg_filename"):
                lqa = [d_obj]
            else:
                lqa = []
            pairs = sorted((str(x.get("dmg_filename", "")), str(x.get("sha256", "")).lower()) for x in lqa if isinstance(x, dict) and x.get("dmg_filename"))
            for dfn, dsh in pairs:
                h.update(b"dmg_qa:" + dfn.encode("utf-8") + b"\0" + dsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    nd_p = os.path.join(qd, "LOCAL_DIST_ARTIFACTS.json")
    if os.path.lexists(nd_p):
        if not _seal_stat.S_ISREG(os.lstat(nd_p).st_mode):
            return None
        try:
            n_obj = json.load(open(nd_p, "r", encoding="utf-8"))
            if not isinstance(n_obj, dict) or not isinstance(n_obj.get("artifacts"), list):
                return None
            npairs = sorted((str(x.get("filename", "")), str(x.get("sha256", "")).lower()) for x in n_obj["artifacts"] if isinstance(x, dict) and x.get("filename"))
            for nfn, nsh in npairs:
                h.update(b"nd_qa:" + nfn.encode("utf-8") + b"\0" + nsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    return h.hexdigest()
def _va_exact_tok(fp, exp_s):
    import stat as _va_stat
    if not exp_s or not os.path.lexists(fp) or os.path.islink(fp) or not _va_stat.S_ISREG(os.lstat(fp).st_mode):
        return False
    eb = exp_s.encode("utf-8")
    return open(fp, "rb").read() in (eb, eb + b"\n")

def _va_seal_ok():
    exp_s = _va_compute_qa_seal(qa_dir)
    return (
        exp_s is not None
        and _va_exact_tok(ev_ver_p, head_sha)
        and _va_exact_tok(qa_app_p, head_sha)
        and _va_exact_tok(ev_seal_p, exp_s)
        and _va_exact_tok(qa_seal_p, exp_s)
    )
if (
    _va_seal_ok()
    and os.path.lexists(matrix_p) and not os.path.islink(matrix_p) and _va_lstat.S_ISREG(os.lstat(matrix_p).st_mode)
    and os.path.lexists(scope_p) and not os.path.islink(scope_p) and _va_lstat.S_ISREG(os.lstat(scope_p).st_mode)
):
    matrix_d = json.load(open(matrix_p, "r", encoding="utf-8"))
    scope_d = json.load(open(scope_p, "r", encoding="utf-8"))
    m_items = matrix_d.get("items", [])
    pass_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "PASS")
    skip_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "SKIP_EXTERNAL")
    summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
    b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
        scope_d.get("baseline_mode", "strict_delta"),
        scope_d.get("diff_base_tag") or scope_d.get("last_tag") or "INITIAL",
        scope_d.get("notes_start_tag") or scope_d.get("last_stable_tag") or "INITIAL",
    )
    rep_lines = [
        "### Internal QA Verification Report (%s) — Do Not Paste Into Public Release Body" % tag,
        "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (head_sha[:7], str(scope_d.get("freeze_sha", ""))[:7], b_label),
        "- Asset Publisher Policy: `%s` (CI creates Release: `%s`)" % (eff_pub, str(bool(scope_d.get("ci_creates_release", False))).lower()),
        "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
    ]
    for art in dmg_local_qa:
        rep_lines.append("- Local QA Build (non-distributable=%s): `%s` (`SHA256: %s`, codesign: `%s`)" % (str(not bool(art.get("distributable", False))).lower(), art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
    for rart in dmg_remote_off:
        rep_lines.append("- Remote Official Audited Artifact (read-only): `%s` (`SHA256: %s`, codesign: `%s`)" % (rart.get("dmg_filename"), rart.get("sha256"), rart.get("codesign")))
    for nart in entries:
        rep_lines.append("- Local Non-DMG Verified Artifact (distributable=%s): `%s` (`SHA256: %s`)" % (str(bool(nart.get("distributable", False))).lower(), nart.get("filename"), nart.get("sha256")))
    if scope_d.get("migration_files") or scope_d.get("env_templates_changed"):
        rep_lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope_d.get("migration_files", []) + scope_d.get("env_templates_changed", [])))
    with open(os.path.join(qa_dir, "RELEASE_VERIFICATION.md"), "w", encoding="utf-8") as rep_out:
        rep_out.write("\n".join(rep_lines) + "\n")
else:
    for _stale_va_f in (qa_app_p, qa_seal_p, os.path.join(qa_dir, "RELEASE_VERIFICATION.md")):
        if os.path.lexists(_stale_va_f) and not os.path.islink(_stale_va_f):
            os.unlink(_stale_va_f)

print("[非 DMG 产物校验通过] 已校验 %d 份产物并写入 %s (asset_publisher=%s)。" % (len(entries), out_p, eff_pub))
PY
    ;;

  verify-evidence)
    TAG="${2:?用法: scripts/release-preflight.sh verify-evidence <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    HEAD_SHA="$(git rev-parse HEAD)"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_VERIFIED"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_SEAL"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED_SEAL"
    rm -f "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/EVIDENCE_SEAL" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"

    QA_STATE="${QA_DIR}/qa-state.env"
    QA_ROUND=0
    PRE_EV_ROUND=0
    LAST_VERDICT=""
    LAST_SHA=""
    if [[ -f "$QA_STATE" || -L "$QA_STATE" ]]; then
      safe_source_state_file "$QA_STATE"
    fi
    if (( QA_ROUND >= 3 )); then
      echo "ERROR [发版 3 轮自愈硬熔断已触发]: ${TAG} 实机验收已连续自愈满 3 轮仍未收敛！严禁带病强发 Tag，请人类检视验收台账与截图证据裁决。" >&2
      exit 42
    fi

    VE_RC=0
    if python3 - "$REPO_ROOT" "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
import hashlib
import json
import os
import re
import struct
import subprocess
import sys
import zlib

repo_root, qa_dir, tag, head_sha = sys.argv[1:5]
expected_ver = tag[1:] if tag.startswith("v") else tag
errors = []

scope_p = os.path.join(qa_dir, "scope.json")
build_p = os.path.join(qa_dir, "build.json")
matrix_p = os.path.join(qa_dir, "matrix.json")

import stat as _ve_top_stat
for req_p, label in ((scope_p, "init-matrix"), (build_p, "record-build"), (matrix_p, "matrix.json")):
    if not os.path.lexists(req_p) or os.path.islink(req_p) or not _ve_top_stat.S_ISREG(os.lstat(req_p).st_mode):
        sys.stderr.write("ERROR: 缺少或存在非法非普通文件 %s 阶段产物 (%s)，请按顺序执行发版预检流程！\n" % (label, req_p))
        sys.exit(1)

with open(scope_p, "r", encoding="utf-8") as _f:
    scope = json.load(_f)
with open(build_p, "r", encoding="utf-8") as _f:
    build = json.load(_f)
with open(matrix_p, "r", encoding="utf-8") as _f:
    matrix = json.load(_f)

if build.get("built_sha") != head_sha:
    errors.append("构建印章过期: build.json 记录 SHA (%s) != 当前 HEAD (%s)，修代码后必须重跑 record-build！" % (str(build.get("built_sha"))[:7], head_sha[:7]))

if matrix.get("tested_sha") != head_sha:
    errors.append("验收账本过期: matrix.json tested_sha (%s) != 当前 HEAD (%s)！" % (str(matrix.get("tested_sha"))[:7], head_sha[:7]))

build_epoch = float(build.get("build_epoch", 0.0))

def _ve_sha256(fp):
    hh = hashlib.sha256()
    with open(fp, "rb") as _fh:
        for _ch in iter(lambda: _fh.read(1048576), b""):
            hh.update(_ch)
    return hh.hexdigest()

if scope.get("tag") != tag or scope.get("init_head_sha") != head_sha:
    errors.append("预检范围账本过期: scope.json 记录 (tag=%s, sha=%s) != 当前 (%s, %s)，请先在当前 HEAD 重跑 init-matrix！" % (scope.get("tag"), str(scope.get("init_head_sha", ""))[:7], tag, head_sha[:7]))

dmg_meta_p = os.path.join(qa_dir, "dmg-verified.json")
if os.path.lexists(dmg_meta_p):
    if os.path.islink(dmg_meta_p) or not _ve_top_stat.S_ISREG(os.lstat(dmg_meta_p).st_mode):
        errors.append("DMG 验签记录安全阻断: dmg-verified.json 不是常规文件或为非法符号链接！")
    else:
        try:
            with open(dmg_meta_p, "r", encoding="utf-8") as _df:
                dmg_meta = json.load(_df)
            if not isinstance(dmg_meta, dict) or dmg_meta.get("verified_sha") != head_sha:
                errors.append("DMG 验签记录过期: dmg-verified.json SHA (%s) != 当前 HEAD (%s)，重打包后必须重新执行 verify-dmg！" % (str(dmg_meta.get("verified_sha") if isinstance(dmg_meta, dict) else "")[:7], head_sha[:7]))
            else:
                raw_d_list = dmg_meta.get("local_qa_artifacts") if "local_qa_artifacts" in dmg_meta else dmg_meta.get("artifacts", [])
                if not isinstance(raw_d_list, list):
                    errors.append("dmg-verified.json 结构损坏: local_qa_artifacts 必须为数组！")
                else:
                    for _dx in raw_d_list:
                        if not isinstance(_dx, dict):
                            errors.append("dmg-verified.json 包含非对象条目！")
                            continue
                        _dp = str(_dx.get("dmg_path", ""))
                        _dsha = str(_dx.get("sha256", "")).lower()
                        if not _dp or os.path.islink(_dp) or not os.path.isfile(_dp):
                            errors.append("DMG 产物文件缺失或为非法软链 (%s)，请重新执行 verify-dmg！" % _dp)
                        elif _ve_sha256(_dp).lower() != _dsha:
                            errors.append("DMG 产物磁盘 SHA-256 与 dmg-verified.json 不一致 (%s)，禁止验后替换产物！" % os.path.basename(_dp))
        except Exception as exc:
            errors.append("读取 dmg-verified.json 失败: %s" % exc)

non_dmg_meta_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
if os.path.lexists(non_dmg_meta_p):
    if os.path.islink(non_dmg_meta_p) or not _ve_top_stat.S_ISREG(os.lstat(non_dmg_meta_p).st_mode):
        errors.append("非 DMG 产物记录安全阻断: LOCAL_DIST_ARTIFACTS.json 不是常规文件或为非法符号链接！")
    else:
        try:
            with open(non_dmg_meta_p, "r", encoding="utf-8") as _nf:
                non_dmg_meta = json.load(_nf)
            if not isinstance(non_dmg_meta, dict) or non_dmg_meta.get("verified_sha") != head_sha or not isinstance(non_dmg_meta.get("artifacts"), list):
                errors.append("非 DMG 产物校验记录过期或损坏: LOCAL_DIST_ARTIFACTS.json SHA (%s) != 当前 HEAD (%s)，重打包后必须重新执行 verify-artifacts！" % (str(non_dmg_meta.get("verified_sha") if isinstance(non_dmg_meta, dict) else "")[:7], head_sha[:7]))
            else:
                for _nx in non_dmg_meta["artifacts"]:
                    if not isinstance(_nx, dict):
                        errors.append("LOCAL_DIST_ARTIFACTS.json 包含非对象条目！")
                        continue
                    _np = str(_nx.get("path", ""))
                    _nsha = str(_nx.get("sha256", "")).lower()
                    if not _np or os.path.islink(_np) or not os.path.isfile(_np):
                        errors.append("非 DMG 产物文件缺失或为非法软链 (%s)，请重新执行 verify-artifacts！" % _np)
                    elif _ve_sha256(_np).lower() != _nsha:
                        errors.append("非 DMG 产物磁盘 SHA-256 与 LOCAL_DIST_ARTIFACTS.json 不一致 (%s)，禁止验后替换产物！" % os.path.basename(_np))
        except Exception as exc:
            errors.append("读取 LOCAL_DIST_ARTIFACTS.json 失败: %s" % exc)

# Gate R3: Multi-manifest version consistency verification (including package-lock.json & regional tauri.*.conf.json)
def check_manifests():
    import glob
    pkg_has_ver = False
    pkg_p = os.path.join(repo_root, "package.json")
    if os.path.lexists(pkg_p) and (os.path.islink(pkg_p) or not _ve_top_stat.S_ISREG(os.lstat(pkg_p).st_mode)):
        errors.append("清单路径安全阻断: package.json 不是常规文件")
    elif os.path.isfile(pkg_p):
        try:
            with open(pkg_p, "r", encoding="utf-8") as fh:
                d = json.load(fh)
            if "version" in d:
                pkg_has_ver = True
                if str(d["version"]) != expected_ver:
                    errors.append("清单版本不一致 (package.json): 当前 '%s' != 目标 '%s'（请先执行 sync-version 并重新 record-build）" % (d["version"], expected_ver))
        except Exception as exc:
            errors.append("解析 package.json 失败: %s" % exc)

    lock_p = os.path.join(repo_root, "package-lock.json")
    if pkg_has_ver and os.path.lexists(lock_p) and (os.path.islink(lock_p) or not _ve_top_stat.S_ISREG(os.lstat(lock_p).st_mode)):
        errors.append("清单路径安全阻断: package-lock.json 不是常规文件")
    elif pkg_has_ver and os.path.isfile(lock_p):
        try:
            with open(lock_p, "r", encoding="utf-8") as fh:
                ld = json.load(fh)
            if isinstance(ld, dict):
                if "version" in ld and str(ld["version"]) != expected_ver:
                    errors.append("清单版本不一致 (package-lock.json root): 当前 '%s' != 目标 '%s'（请执行 sync-version 同步锁文件根版本号）" % (ld["version"], expected_ver))
                root_pkg = ld.get("packages", {}).get("") if isinstance(ld.get("packages"), dict) else None
                if isinstance(root_pkg, dict) and "version" in root_pkg and str(root_pkg["version"]) != expected_ver:
                    errors.append("清单版本不一致 (package-lock.json packages['']): 当前 '%s' != 目标 '%s'" % (root_pkg["version"], expected_ver))
        except Exception as exc:
            errors.append("解析 package-lock.json 失败: %s" % exc)

    tauri_cands = []
    esc_root = glob.escape(repo_root)
    for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
        for ab in sorted(glob.glob(os.path.join(esc_root, pat))):
            if not os.path.islink(ab) and os.path.isfile(ab):
                rel = os.path.relpath(ab, repo_root).replace("\\", "/")
                if rel not in tauri_cands:
                    tauri_cands.append(rel)

    def _ve_is_safe_repo_rel(rel_p):
        import stat as _ve_rstat
        rr_real = os.path.realpath(repo_root)
        cur_p = repo_root
        parts = [pt for pt in rel_p.replace("\\", "/").split("/") if pt and pt != "."]
        if not parts or any(pt == ".." for pt in parts):
            return False
        for idx_p, pt in enumerate(parts):
            cur_p = os.path.join(cur_p, pt)
            if not os.path.lexists(cur_p) or os.path.islink(cur_p):
                return False
            st_m = os.lstat(cur_p).st_mode
            if idx_p < len(parts) - 1:
                if not _ve_rstat.S_ISDIR(st_m):
                    return False
            elif not _ve_rstat.S_ISREG(st_m):
                return False
        rp = os.path.realpath(cur_p)
        return rp == rr_real or rp.startswith(rr_real + os.sep)

    for tauri_rel in tauri_cands:
        tp = os.path.join(repo_root, tauri_rel)
        if os.path.isfile(tp):
            try:
                with open(tp, "r", encoding="utf-8") as fh:
                    d = json.load(fh)
                if not isinstance(d, dict):
                    continue
                tv = d.get("version") if "version" in d else (d.get("package", {}).get("version") if isinstance(d.get("package"), dict) else None)
                if isinstance(tv, str) and tv.strip().lower().endswith(".json"):
                    ref_abs = os.path.normpath(os.path.join(os.path.dirname(tp), tv.strip()))
                    ref_rel = os.path.relpath(ref_abs, repo_root).replace("\\", "/")
                    if not _ve_is_safe_repo_rel(ref_rel):
                        errors.append("Tauri 版本引用路径非法、越界或目标文件不存在 (%s -> %r)" % (tauri_rel, tv))
                    else:
                        with open(ref_abs, "r", encoding="utf-8") as rfh:
                            rd = json.load(rfh)
                        rtv = rd.get("version") if isinstance(rd, dict) else None
                        if not isinstance(rtv, str) or not rtv.strip():
                            errors.append("Tauri 版本引用目标缺少有效 version 字段 (%s -> %s)" % (tauri_rel, ref_rel))
                        elif rtv != expected_ver:
                            errors.append("清单版本不一致 (%s -> %s): 当前 '%s' != 目标 '%s'" % (tauri_rel, ref_rel, rtv, expected_ver))
                elif tv is not None and str(tv) != expected_ver:
                    errors.append("清单版本不一致 (%s): 当前 '%s' != 目标 '%s'" % (tauri_rel, tv, expected_ver))
            except Exception as exc:
                errors.append("解析 %s 失败: %s" % (tauri_rel, exc))

    def _step_toml_ml(raw_line, state_str):
        if "|" in state_str:
            ml_delim, arr_s = state_str.split("|", 1)
            arr_depth = int(arr_s[4:] if arr_s.startswith("ARR:") else arr_s)
        elif state_str.startswith("ARR:"):
            ml_delim, arr_depth = "", int(state_str[4:])
        else:
            ml_delim, arr_depth = state_str, 0
        i, n, in_sq, in_dq = 0, len(raw_line), False, False
        while i < n:
            if ml_delim:
                if ml_delim == '"""' and raw_line[i] == "\\":
                    i += 2
                    continue
                if raw_line.startswith(ml_delim, i):
                    ml_delim = ""
                    i += 3
                    continue
                i += 1
            else:
                ch = raw_line[i]
                if not in_sq and not in_dq and ch == "#":
                    break
                if not in_sq and not in_dq and raw_line.startswith('"""', i):
                    ml_delim = '"""'
                    i += 3
                    continue
                if not in_dq and not in_sq and raw_line.startswith("'" * 3, i):
                    ml_delim = "'" * 3
                    i += 3
                    continue
                if ch == '"' and not in_sq:
                    in_dq = not in_dq
                elif ch == "'" and not in_dq:
                    in_sq = not in_sq
                elif ch == "\\" and in_dq:
                    i += 2
                    continue
                elif not in_sq and not in_dq:
                    if ch == "[":
                        arr_depth += 1
                    elif ch == "]":
                        arr_depth = max(0, arr_depth - 1)
                i += 1
        if ml_delim and arr_depth > 0:
            return "%s|ARR:%d" % (ml_delim, arr_depth)
        if ml_delim:
            return ml_delim
        if arr_depth > 0:
            return "ARR:%d" % arr_depth
        return ""

    def _parse_toml_sec(raw_line):
        s = raw_line.strip()
        if not s.startswith("["):
            return None
        is_aot = s.startswith("[[")
        i = 2 if is_aot else 1
        n = len(s)
        segs = []
        while True:
            while i < n and s[i] in (" ", "\t"):
                i += 1
            if i >= n:
                return "[invalid]"
            if s[i] == '"':
                i += 1
                buf = []
                closed = False
                while i < n:
                    ch = s[i]
                    if ch == "\\":
                        if i + 1 >= n:
                            return "[invalid]"
                        nx = s[i + 1]
                        esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in esc_map:
                            buf.append(esc_map[nx])
                            i += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = s[i + 2 : i + 2 + hl]
                            if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                return "[invalid]"
                            buf.append(chr(int(hs, 16)))
                            i += 2 + hl
                            continue
                        return "[invalid]"
                    if ch == '"':
                        closed = True
                        i += 1
                        break
                    buf.append(ch)
                    i += 1
                if not closed:
                    return "[invalid]"
                segs.append("".join(buf))
            elif s[i] == "'":
                end_q = s.find("'", i + 1)
                if end_q == -1:
                    return "[invalid]"
                segs.append(s[i + 1 : end_q])
                i = end_q + 1
            else:
                m_bk = re.match(r"[A-Za-z0-9_-]+", s[i:])
                if not m_bk:
                    return "[invalid]"
                segs.append(m_bk.group(0))
                i += len(m_bk.group(0))
            while i < n and s[i] in (" ", "\t"):
                i += 1
            if i < n and s[i] == ".":
                i += 1
                continue
            break
        if not segs:
            return "[invalid]"
        if is_aot:
            if not s.startswith("]]", i):
                return "[invalid]"
            i += 2
        else:
            if i >= n or s[i] != "]" or s.startswith("]]", i):
                return "[invalid]"
            i += 1
        tail = s[i:].strip()
        if tail and not tail.startswith("#"):
            return None if tail.startswith(",") else "[invalid]"
        norm_segs = [sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in segs]
        norm = ".".join(norm_segs)
        return ("[[" + norm + "]]") if is_aot else norm

    def _split_toml_norm_sec(sec_s):
        if sec_s.startswith("["):
            return None
        if not sec_s:
            return []
        out, i, n = [], 0, len(sec_s)
        while i < n:
            if sec_s[i] == '"':
                j = i + 1
                buf = []
                while j < n:
                    if sec_s[j] == "\\" and j + 1 < n:
                        buf.append(sec_s[j : j + 2])
                        j += 2
                        continue
                    if sec_s[j] == '"':
                        break
                    buf.append(sec_s[j])
                    j += 1
                out.append(json.loads('"' + "".join(buf) + '"'))
                i = j + 1
            else:
                j = sec_s.find(".", i)
                if j == -1:
                    out.append(sec_s[i:])
                    break
                out.append(sec_s[i:j])
                i = j
            if i < n and sec_s[i] == ".":
                i += 1
        return out

    def _parse_toml_kv_assignment(raw_line, cur_sec):
        sec_segs = _split_toml_norm_sec(cur_sec)
        if sec_segs is None:
            return None
        ln = raw_line.rstrip("\r\n")
        n = len(ln)
        i = 0
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        if i >= n or ln[i] in ("#", "["):
            return None
        ksegs = []
        while True:
            while i < n and ln[i] in (" ", "\t"):
                i += 1
            if i >= n:
                return None
            if ln[i] == '"':
                i += 1
                buf = []
                closed = False
                while i < n:
                    ch = ln[i]
                    if ch == "\\":
                        if i + 1 >= n:
                            return None
                        nx = ln[i + 1]
                        esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                        if nx in esc_map:
                            buf.append(esc_map[nx])
                            i += 2
                            continue
                        if nx in ("u", "U"):
                            hl = 4 if nx == "u" else 8
                            hs = ln[i + 2 : i + 2 + hl]
                            if len(hs) != hl or not re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                return None
                            buf.append(chr(int(hs, 16)))
                            i += 2 + hl
                            continue
                        return None
                    if ch == '"':
                        closed = True
                        i += 1
                        break
                    buf.append(ch)
                    i += 1
                if not closed:
                    return None
                ksegs.append("".join(buf))
            elif ln[i] == "'":
                eq_q = ln.find("'", i + 1)
                if eq_q == -1:
                    return None
                ksegs.append(ln[i + 1 : eq_q])
                i = eq_q + 1
            else:
                m_bk = re.match(r"[A-Za-z0-9_-]+", ln[i:])
                if not m_bk:
                    return None
                ksegs.append(m_bk.group(0))
                i += len(m_bk.group(0))
            while i < n and ln[i] in (" ", "\t"):
                i += 1
            if i < n and ln[i] == ".":
                i += 1
                continue
            break
        if not ksegs or i >= n or ln[i] != "=":
            return None
        full_segs = sec_segs + ksegs
        norm_parent = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in full_segs[:-1])
        leaf = full_segs[-1]
        vi = i + 1
        while vi < n and ln[vi] in (" ", "\t"):
            vi += 1
        rhs = ln[vi:]
        dq3, sq3 = '"' * 3, "'" * 3
        str_val, pre_s, suf_s = None, "", ""
        if rhs.startswith(dq3):
            ci = vi + 3
            vbuf = []
            closed_s = False
            while ci < n:
                if ln.startswith(dq3, ci):
                    closed_s = True
                    break
                if ln[ci] == "\\":
                    if ci + 1 >= n:
                        break
                    nx = ln[ci + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        vbuf.append(esc_map[nx])
                        ci += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = ln[ci + 2 : ci + 2 + hl]
                        if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            vbuf.append(chr(int(hs, 16)))
                            ci += 2 + hl
                            continue
                    closed_s = False
                    break
                vbuf.append(ln[ci])
                ci += 1
            if closed_s:
                tail_s = ln[ci + 3 :].strip()
                if not tail_s or tail_s.startswith("#"):
                    str_val = "".join(vbuf)
                    pre_s = ln[: vi + 3]
                    suf_s = ln[ci:]
        elif rhs.startswith(sq3):
            end_i = ln.find(sq3, vi + 3)
            if end_i != -1:
                tail_s = ln[end_i + 3 :].strip()
                if not tail_s or tail_s.startswith("#"):
                    str_val = ln[vi + 3 : end_i]
                    pre_s = ln[: vi + 3]
                    suf_s = ln[end_i:]
        elif rhs.startswith('"'):
            ci = vi + 1
            vbuf = []
            closed_s = False
            while ci < n:
                if ln[ci] == '"':
                    closed_s = True
                    break
                if ln[ci] == "\\":
                    if ci + 1 >= n:
                        break
                    nx = ln[ci + 1]
                    esc_map = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                    if nx in esc_map:
                        vbuf.append(esc_map[nx])
                        ci += 2
                        continue
                    if nx in ("u", "U"):
                        hl = 4 if nx == "u" else 8
                        hs = ln[ci + 2 : ci + 2 + hl]
                        if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                            vbuf.append(chr(int(hs, 16)))
                            ci += 2 + hl
                            continue
                    closed_s = False
                    break
                vbuf.append(ln[ci])
                ci += 1
            if closed_s:
                tail_s = ln[ci + 1 :].strip()
                if not tail_s or tail_s.startswith("#"):
                    str_val = "".join(vbuf)
                    pre_s = ln[: vi + 1]
                    suf_s = ln[ci:]
        elif rhs.startswith("'"):
            end_i = ln.find("'", vi + 1)
            if end_i != -1:
                tail_s = ln[end_i + 1 :].strip()
                if not tail_s or tail_s.startswith("#"):
                    str_val = ln[vi + 1 : end_i]
                    pre_s = ln[: vi + 1]
                    suf_s = ln[end_i:]
        is_ws_inherit = False
        if full_segs == ["package", "version", "workspace"]:
            if re.match(r"^true(?:\s*(?:#.*)?)$", rhs):
                is_ws_inherit = True
        elif full_segs == ["package", "version"] and rhs.startswith("{"):
            if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}(?:\s*(?:#.*)?)$""", rhs):
                is_ws_inherit = True
        return norm_parent, leaf, str_val, pre_s, suf_s, is_ws_inherit

    def _parse_toml_line_kvs(raw_line, cur_sec):
        base_kv = _parse_toml_kv_assignment(raw_line, cur_sec)
        if base_kv is None:
            return []
        eff_sec, leaf, sval, pre_s, suf_s, is_ws_inh = base_kv
        if is_ws_inh or sval is not None:
            return [base_kv]
        ln = raw_line.rstrip("\r\n")
        sec_segs = _split_toml_norm_sec(cur_sec)
        if sec_segs is None:
            return [base_kv]
        p_segs = _split_toml_norm_sec(eff_sec)
        if p_segs is None:
            return [base_kv]
        table_segs = p_segs + [leaf]
        norm_tbl = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in table_segs)
        # Locate top-level '=' after key to inspect RHS
        i, n = 0, len(ln)
        while i < n and ln[i] in (" ", "\t"):
            i += 1
        while i < n:
            if ln[i] == '"':
                i += 1
                while i < n and ln[i] != '"':
                    i += 2 if ln[i] == "\\" else 1
                i += 1
            elif ln[i] == "'":
                eq_i = ln.find("'", i + 1)
                i = (eq_i + 1) if eq_i != -1 else n
            elif ln[i] == "=":
                break
            else:
                i += 1
        if i >= n or ln[i] != "=":
            return [base_kv]
        vi = i + 1
        while vi < n and ln[vi] in (" ", "\t"):
            vi += 1
        if vi >= n or ln[vi] != "{":
            return [base_kv]

        def _scan_inline_tbl(open_b, parent_s):
            idx_c = open_b + 1
            depth_b = 1
            depth_a = 0
            q_c = ""
            entries_sp = []
            ent_start = idx_c
            while idx_c < n and depth_b > 0:
                ch = ln[idx_c]
                dq3 = '"' * 3
                sq3 = "'" * 3
                if q_c:
                    if q_c in ('"', dq3) and ch == "\\":
                        idx_c += 2
                        continue
                    if ln.startswith(q_c, idx_c):
                        idx_c += len(q_c)
                        q_c = ""
                        continue
                    idx_c += 1
                    continue
                if ch == "#":
                    break
                if ln.startswith(dq3, idx_c) or ln.startswith(sq3, idx_c):
                    q_c = ln[idx_c : idx_c + 3]
                    idx_c += 3
                    continue
                if ch in ('"', "'"):
                    q_c = ch
                    idx_c += 1
                    continue
                if ch == "[":
                    depth_a += 1
                elif ch == "]":
                    depth_a = max(0, depth_a - 1)
                elif ch == "{":
                    depth_b += 1
                elif ch == "}":
                    depth_b -= 1
                    if depth_b == 0:
                        entries_sp.append((ent_start, idx_c))
                        break
                elif ch == "," and depth_b == 1 and depth_a == 0:
                    entries_sp.append((ent_start, idx_c))
                    ent_start = idx_c + 1
                idx_c += 1
            if depth_b != 0:
                t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
                return [(t_norm, "version", None, "", "", False)], idx_c
            tail_after = ln[idx_c + 1 :].strip() if open_b == vi else ""
            if open_b == vi and tail_after and not tail_after.startswith("#"):
                t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
                return [(t_norm, "version", None, "", "", False)], idx_c + 1
            res_kvs = []
            for es, ee in entries_sp:
                sub_raw = ln[es:ee]
                if not sub_raw.strip():
                    continue
                # Parse key path inside ln[es:ee]
                ki = es
                while ki < ee and ln[ki] in (" ", "\t"):
                    ki += 1
                ks = []
                ok_k = True
                while True:
                    while ki < ee and ln[ki] in (" ", "\t"):
                        ki += 1
                    if ki >= ee:
                        ok_k = False
                        break
                    if ln[ki] == '"':
                        ki += 1
                        kb = []
                        cl_k = False
                        while ki < ee:
                            if ln[ki] == "\\" and ki + 1 < ee:
                                nx = ln[ki + 1]
                                em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                                if nx in em:
                                    kb.append(em[nx])
                                    ki += 2
                                    continue
                                if nx in ("u", "U"):
                                    hl = 4 if nx == "u" else 8
                                    hs = ln[ki + 2 : ki + 2 + hl]
                                    if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                        kb.append(chr(int(hs, 16)))
                                        ki += 2 + hl
                                        continue
                                ok_k = False
                                break
                            if ln[ki] == '"':
                                cl_k = True
                                ki += 1
                                break
                            kb.append(ln[ki])
                            ki += 1
                        if not cl_k or not ok_k:
                            ok_k = False
                            break
                        ks.append("".join(kb))
                    elif ln[ki] == "'":
                        eqp = ln.find("'", ki + 1, ee)
                        if eqp == -1:
                            ok_k = False
                            break
                        ks.append(ln[ki + 1 : eqp])
                        ki = eqp + 1
                    else:
                        mb = re.match(r"[A-Za-z0-9_-]+", ln[ki:ee])
                        if not mb:
                            ok_k = False
                            break
                        ks.append(mb.group(0))
                        ki += len(mb.group(0))
                    while ki < ee and ln[ki] in (" ", "\t"):
                        ki += 1
                    if ki < ee and ln[ki] == ".":
                        ki += 1
                        continue
                    break
                if not ok_k or not ks or ki >= ee or ln[ki] != "=":
                    t_norm = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in parent_s)
                    res_kvs.append((t_norm, "version", None, "", "", False))
                    continue
                f_segs = parent_s + ks
                np_s = ".".join(sg if re.fullmatch(r"[A-Za-z0-9_-]+", sg) else json.dumps(sg) for sg in f_segs[:-1])
                lf_s = f_segs[-1]
                rvi = ki + 1
                while rvi < ee and ln[rvi] in (" ", "\t"):
                    rvi += 1
                sub_rhs = ln[rvi:ee].strip()
                if f_segs == ["package", "version", "workspace"] and sub_rhs == "true":
                    res_kvs.append((np_s, lf_s, None, "", "", True))
                    continue
                if f_segs == ["package", "version"] and sub_rhs.startswith("{"):
                    if re.match(r"""^\{\s*(?:workspace|"workspace"|'workspace')\s*=\s*true\s*,?\s*\}$""", sub_rhs):
                        res_kvs.append((np_s, lf_s, None, "", "", True))
                        continue
                if rvi < ee and ln[rvi] == "{":
                    sub_items, _ = _scan_inline_tbl(rvi, f_segs)
                    res_kvs.extend(sub_items)
                    continue
                # Parse scalar string literal inside ln[rvi:ee]
                dq3, sq3 = '"' * 3, "'" * 3
                sv_out, pr_out, sf_out = None, "", ""
                if ln.startswith(dq3, rvi) and rvi + 3 <= ee:
                    ci = rvi + 3
                    vb = []
                    cls = False
                    while ci < ee:
                        if ln.startswith(dq3, ci) and ci + 3 <= ee:
                            cls = True
                            break
                        if ln[ci] == "\\":
                            if ci + 1 >= ee:
                                break
                            nx = ln[ci + 1]
                            em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                            if nx in em:
                                vb.append(em[nx])
                                ci += 2
                                continue
                            if nx in ("u", "U"):
                                hl = 4 if nx == "u" else 8
                                hs = ln[ci + 2 : ci + 2 + hl]
                                if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                    vb.append(chr(int(hs, 16)))
                                    ci += 2 + hl
                                    continue
                            cls = False
                            break
                        vb.append(ln[ci])
                        ci += 1
                    if cls and not ln[ci + 3 : ee].strip():
                        sv_out = "".join(vb)
                        pr_out = ln[: rvi + 3]
                        sf_out = ln[ci:]
                elif ln.startswith(sq3, rvi) and rvi + 3 <= ee:
                    endi = ln.find(sq3, rvi + 3, ee)
                    if endi != -1 and not ln[endi + 3 : ee].strip():
                        sv_out = ln[rvi + 3 : endi]
                        pr_out = ln[: rvi + 3]
                        sf_out = ln[endi:]
                elif rvi < ee and ln[rvi] == '"':
                    ci = rvi + 1
                    vb = []
                    cls = False
                    while ci < ee:
                        if ln[ci] == '"':
                            cls = True
                            break
                        if ln[ci] == "\\":
                            if ci + 1 >= ee:
                                break
                            nx = ln[ci + 1]
                            em = {'"': '"', "\\": "\\", "b": "\b", "f": "\f", "n": "\n", "r": "\r", "t": "\t"}
                            if nx in em:
                                vb.append(em[nx])
                                ci += 2
                                continue
                            if nx in ("u", "U"):
                                hl = 4 if nx == "u" else 8
                                hs = ln[ci + 2 : ci + 2 + hl]
                                if len(hs) == hl and re.fullmatch(r"[0-9A-Fa-f]+", hs):
                                    vb.append(chr(int(hs, 16)))
                                    ci += 2 + hl
                                    continue
                            cls = False
                            break
                        vb.append(ln[ci])
                        ci += 1
                    if cls and not ln[ci + 1 : ee].strip():
                        sv_out = "".join(vb)
                        pr_out = ln[: rvi + 1]
                        sf_out = ln[ci:]
                elif rvi < ee and ln[rvi] == "'":
                    endi = ln.find("'", rvi + 1, ee)
                    if endi != -1 and not ln[endi + 1 : ee].strip():
                        sv_out = ln[rvi + 1 : endi]
                        pr_out = ln[: rvi + 1]
                        sf_out = ln[endi:]
                res_kvs.append((np_s, lf_s, sv_out, pr_out, sf_out, False))
            return res_kvs, idx_c + 1

        scanned, _ = _scan_inline_tbl(vi, table_segs)
        return scanned if scanned else [base_kv]
    def _ve_is_reg_file(abs_p):
        import stat as _ve_st
        try:
            return (not os.path.islink(abs_p)) and _ve_st.S_ISREG(os.lstat(abs_p).st_mode)
        except OSError:
            return False

    def check_toml_ver(rel_p, sections):
        ab = os.path.join(repo_root, rel_p)
        if not os.path.lexists(ab):
            return
        if not _ve_is_reg_file(ab):
            errors.append("清单路径安全阻断: %s 不是常规文件" % rel_p)
            return
        cur_sec = ""
        ml_st = ""
        seen_sec = set()
        with open(ab, "r", encoding="utf-8") as fh:
            for line in fh:
                if ml_st:
                    ml_st = _step_toml_ml(line, ml_st)
                    continue
                sec_hdr = _parse_toml_sec(line)
                if sec_hdr is not None:
                    cur_sec = sec_hdr
                    continue
                for eff_sec, leaf, sval, _, _, is_ws_inh in _parse_toml_line_kvs(line, cur_sec):
                    if eff_sec in sections and leaf == "version" and eff_sec not in seen_sec and not is_ws_inh:
                        seen_sec.add(eff_sec)
                        if sval is None:
                            errors.append("清单版本字段必须为单行字符串字面量 (%s [%s])" % (rel_p, eff_sec))
                        elif sval != expected_ver:
                            errors.append("清单版本不一致 (%s [%s]): 当前 '%s' != 目标 '%s'" % (rel_p, eff_sec, sval, expected_ver))
                ml_st = _step_toml_ml(line, ml_st)

    _skip_cargo_dirs = {".git", "target", "node_modules", ".wt-meta", ".wt-target"}
    checked_lock_files = set()

    def _ve_extract_ws_excludes(raw_txt, base_dir):
        m_ex = re.search(r"(?ms)^\s*\[workspace\b[^\]]*\].*?^\s*exclude\s*=\s*\[(.*?)\]", raw_txt)
        out_ex = []
        if m_ex:
            for em in re.finditer(r"""["']([^"']+)["']""", m_ex.group(1)):
                raw_ep = em.group(1).strip().strip("/")
                if raw_ep:
                    out_ex.append(os.path.normpath(os.path.join(base_dir, raw_ep)))
        return out_ex

    def _ve_is_ws_excluded(abs_cand, ex_list):
        import fnmatch
        nc = os.path.normpath(abs_cand)
        for ex_p in ex_list:
            if "*" in ex_p or "?" in ex_p or "[" in ex_p:
                if fnmatch.fnmatch(nc, ex_p) or fnmatch.fnmatch(os.path.dirname(nc), ex_p):
                    return True
            elif nc == ex_p or nc.startswith(ex_p + os.sep):
                return True
        return False

    def extract_local_cargo_names(cargo_rel):
        ab = os.path.join(repo_root, cargo_rel)
        if not _ve_is_reg_file(ab):
            return set(), set()
        raw_ab = open(ab, "r", encoding="utf-8", errors="ignore").read()
        names = set()
        synced_abspaths = {os.path.abspath(ab)}
        has_ws_ver = False
        cs = ""
        ml_s = ""
        p_name = ""
        p_ver = False
        for ln in raw_ab.splitlines():
            if ml_s:
                ml_s = _step_toml_ml(ln, ml_s)
                continue
            sec_hdr = _parse_toml_sec(ln)
            if sec_hdr is not None:
                cs = sec_hdr
                continue
            for eff_sec, leaf, sval, _, _, is_ws_inh in _parse_toml_line_kvs(ln, cs):
                if eff_sec == "package" and leaf == "name" and sval and not p_name:
                    p_name = sval
                elif (eff_sec == "package" and leaf == "version" and sval) or is_ws_inh:
                    p_ver = True
                elif eff_sec == "workspace.package" and leaf == "version" and sval:
                    has_ws_ver = True
            ml_s = _step_toml_ml(ln, ml_s)
        if p_name and p_ver:
            names.add(p_name)
        base_d = os.path.dirname(ab) or repo_root
        ws_excludes = _ve_extract_ws_excludes(raw_ab, base_d)
        # Always walk subtrees to validate member regular-file safety AND discover workspace-inherited members
        if has_ws_ver or os.path.abspath(base_d) == os.path.abspath(repo_root):
            for wroot, wdirs, wfiles in os.walk(base_d, followlinks=False):
                picked_d = []
                for d in sorted(wdirs):
                    if d in _skip_cargo_dirs:
                        continue
                    dp = os.path.join(wroot, d)
                    if os.path.islink(dp):
                        errors.append("清单路径安全阻断: Cargo member 目录为非法符号链接 (%s)" % os.path.relpath(dp, repo_root))
                        continue
                    picked_d.append(d)
                wdirs[:] = picked_d
                if "Cargo.toml" not in wfiles:
                    continue
                mp = os.path.join(wroot, "Cargo.toml")
                if os.path.abspath(mp) == os.path.abspath(ab):
                    continue
                if not _ve_is_reg_file(mp):
                    errors.append("清单路径安全阻断: Cargo member 清单不是常规文件或为符号链接 (%s)" % os.path.relpath(mp, repo_root))
                    continue
                if not has_ws_ver or _ve_is_ws_excluded(os.path.dirname(mp), ws_excludes):
                    continue
                mcs = ""
                mml = ""
                mn_v = ""
                u_ws = False
                m_has_ws = False
                for mln in open(mp, "r", encoding="utf-8", errors="ignore"):
                    if mml:
                        mml = _step_toml_ml(mln, mml)
                        continue
                    msec = _parse_toml_sec(mln)
                    if msec is not None:
                        mcs = msec
                        if msec == "workspace" or msec.startswith("workspace."):
                            m_has_ws = True
                        continue
                    for meff, mleaf, msval, _, _, m_ws_inh in _parse_toml_line_kvs(mln, mcs):
                        if meff == "workspace" or meff.startswith("workspace."):
                            m_has_ws = True
                        if meff == "package" and mleaf == "name" and msval and not mn_v:
                            mn_v = msval
                        if m_ws_inh:
                            u_ws = True
                    mml = _step_toml_ml(mln, mml)
                if mn_v and u_ws and not m_has_ws:
                    names.add(mn_v)
                    synced_abspaths.add(os.path.abspath(mp))
        return names, synced_abspaths

    def collect_excluded_local_cargo_pairs(synced_abspaths):
        excl_pairs = set()
        for wroot, wdirs, wfiles in os.walk(repo_root, followlinks=False):
            wdirs[:] = sorted(d for d in wdirs if d not in _skip_cargo_dirs and not os.path.islink(os.path.join(wroot, d)))
            if "Cargo.toml" not in wfiles:
                continue
            mp = os.path.join(wroot, "Cargo.toml")
            if os.path.abspath(mp) in synced_abspaths or not _ve_is_reg_file(mp):
                continue
            mcs, mml, mn_v, mp_v = "", "", "", None
            for mln in open(mp, "r", encoding="utf-8", errors="ignore"):
                if mml:
                    mml = _step_toml_ml(mln, mml)
                    continue
                msec = _parse_toml_sec(mln)
                if msec is not None:
                    mcs = msec
                    continue
                for meff, mleaf, msval, _, _, _ in _parse_toml_line_kvs(mln, mcs):
                    if meff == "package" and mleaf == "name" and msval and not mn_v:
                        mn_v = msval
                    elif meff == "package" and mleaf == "version" and msval is not None and mp_v is None:
                        mp_v = msval
                mml = _step_toml_ml(mln, mml)
            if mn_v and mp_v:
                excl_pairs.add((mn_v, mp_v))
        return excl_pairs

    def check_cargo_lock_ver(lock_rel, pkg_names, excl_pairs):
        lp = os.path.join(repo_root, lock_rel)
        if not pkg_names or not os.path.lexists(lp):
            return
        if not _ve_is_reg_file(lp):
            errors.append("清单路径安全阻断: %s 不是常规文件" % lock_rel)
            return
        blocks = []
        cur = []
        for ln in open(lp, "r", encoding="utf-8", errors="ignore"):
            if _parse_toml_sec(ln) is not None and cur:
                blocks.append(cur)
                cur = [ln]
            else:
                cur.append(ln)
        if cur:
            blocks.append(cur)
        sourceless_vers = {}
        all_pkg_pairs = set()
        sourceless_dep_refs = []
        for blk in blocks:
            if _parse_toml_sec(blk[0]) != "[[package]]":
                continue
            has_src = any(re.match(r"""^\s*(?:source|"source"|'source')\s*=""", bln) for bln in blk[1:])
            b_name = ""
            b_ver = None
            in_deps = False
            for bln in blk[1:]:
                mn = re.match(r"""^\s*(?:name|"name"|'name')\s*=\s*["']([^"']+)["']""", bln)
                if mn and not b_name:
                    b_name = mn.group(1)
                mv = re.match(r"""^\s*(?:version|"version"|'version')\s*=\s*["']([^"']+)["']""", bln)
                if mv and b_ver is None:
                    b_ver = mv.group(1)
                if not in_deps and re.match(r"""^\s*(?:dependencies|"dependencies"|'dependencies')\s*=\s*\[""", bln):
                    in_deps = True
                if in_deps:
                    for dm in re.finditer(r"""["']([A-Za-z0-9_-]+)\s+([^\s"']+)["']""", bln):
                        sourceless_dep_refs.append((dm.group(1), dm.group(2)))
                    q_d = ""
                    for ch_d in bln:
                        if q_d:
                            if ch_d == q_d:
                                q_d = ""
                            continue
                        if ch_d in ('"', "'"):
                            q_d = ch_d
                        elif ch_d == "#":
                            break
                        elif ch_d == "]":
                            in_deps = False
                            break
            if b_name and b_ver is not None:
                all_pkg_pairs.add((b_name, b_ver))
                if not has_src:
                    sourceless_vers.setdefault(b_name, []).append(b_ver)

        for p_nm in sorted(pkg_names):
            if (lock_rel, p_nm) in checked_lock_files:
                continue
            v_list = sourceless_vers.get(p_nm)
            if not v_list:
                continue
            checked_lock_files.add((lock_rel, p_nm))
            if len(v_list) != len(set(v_list)):
                errors.append("Cargo.lock 存在重复的同版本本地 [[package]] 条目 (%s [[package]] %s: %s)" % (lock_rel, p_nm, v_list))
            if expected_ver not in v_list:
                errors.append("清单版本不一致 (%s [[package]] %s): 当前 '%s' != 目标 '%s'（请执行 sync-version 同步 Cargo.lock 本地包版本）" % (lock_rel, p_nm, v_list[0], expected_ver))
            for vf in v_list:
                if vf != expected_ver and (p_nm, vf) not in excl_pairs:
                    errors.append("清单版本不一致 (%s [[package]] %s): 残留未同步版本 '%s' != 目标 '%s'" % (lock_rel, p_nm, vf, expected_ver))

        for dep_nm, dep_v in sourceless_dep_refs:
            if dep_nm in pkg_names and (dep_nm, dep_v) not in all_pkg_pairs:
                errors.append("Cargo.lock 依赖引用未同步 (%s dependencies): '%s %s' 未匹配任何有效 [[package]] 条目" % (lock_rel, dep_nm, dep_v))

    def _inspect_cargo_raw(raw_txt):
        if not raw_txt:
            return False, None, None
        has_pkg = False
        pkg_v = None
        ws_v = None
        cs = ""
        ml_st = ""
        for ln in raw_txt.splitlines():
            if ml_st:
                ml_st = _step_toml_ml(ln, ml_st)
                continue
            sec_hdr = _parse_toml_sec(ln)
            if sec_hdr is not None:
                cs = sec_hdr
                if cs == "package" or cs.startswith("package."):
                    has_pkg = True
                continue
            for eff_sec, leaf, sval, _, _, _ in _parse_toml_line_kvs(ln, cs):
                if eff_sec == "package" or eff_sec.startswith("package."):
                    has_pkg = True
                if eff_sec == "package" and leaf == "version" and sval is not None and pkg_v is None:
                    pkg_v = sval
                elif eff_sec == "workspace.package" and leaf == "version" and sval is not None and ws_v is None:
                    ws_v = sval
            ml_st = _step_toml_ml(ln, ml_st)
        return has_pkg, pkg_v, ws_v

    def _inspect_cargo_ver(rel_p):
        ab = os.path.join(repo_root, rel_p)
        if not os.path.isfile(ab):
            return False, None, None
        with open(ab, "r", encoding="utf-8", errors="ignore") as _cf:
            return _inspect_cargo_raw(_cf.read())

    def _git_cargo_ver(gref, rel_p):
        try:
            raw_out = subprocess.check_output(
                ["git", "-C", repo_root, "show", "%s:%s" % (gref, rel_p)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            return _inspect_cargo_raw(raw_out)
        except Exception:
            return False, None, None

    def _check_indep_virtual_root_ws():
        r_has_pkg, _, r_ws_v = _inspect_cargo_ver("Cargo.toml")
        _, t_pkg_v, _ = _inspect_cargo_ver("src-tauri/Cargo.toml")
        if r_has_pkg or not r_ws_v or not t_pkg_v:
            return False
        if r_ws_v == t_pkg_v or r_ws_v == expected_ver:
            return False
        cand_refs = []
        for _tk in ("diff_base_tag", "last_tag", "last_stable_tag"):
            _tv = scope.get(_tk)
            if isinstance(_tv, str) and _tv:
                _tr = "refs/tags/%s^{tree}" % (_tv[10:] if _tv.startswith("refs/tags/") else _tv)
                if _tr not in cand_refs:
                    cand_refs.append(_tr)
        for _hr in ("HEAD", "HEAD~1", "HEAD~2", "HEAD~3"):
            cand_refs.append(_hr)
        for _gref in cand_refs:
            _, _, sr_ws = _git_cargo_ver(_gref, "Cargo.toml")
            _, st_pkg, _ = _git_cargo_ver(_gref, "src-tauri/Cargo.toml")
            if sr_ws and st_pkg and sr_ws == st_pkg:
                return False
        return True

    _skip_indep_root_ws = _check_indep_virtual_root_ws()

    _ve_synced_absp = set()
    _ve_cargo_names_map = {}
    for cargo_rel in ("Cargo.toml", "src-tauri/Cargo.toml"):
        if cargo_rel == "Cargo.toml" and _skip_indep_root_ws:
            continue
        check_toml_ver(cargo_rel, {"package", "workspace.package"})
        c_names, c_absp = extract_local_cargo_names(cargo_rel)
        _ve_cargo_names_map[cargo_rel] = c_names
        _ve_synced_absp.update(c_absp)
    _ve_excl_pairs = collect_excluded_local_cargo_pairs(_ve_synced_absp)
    for cargo_rel, lock_cands in (("Cargo.toml", ("Cargo.lock",)), ("src-tauri/Cargo.toml", ("src-tauri/Cargo.lock", "Cargo.lock"))):
        if cargo_rel == "Cargo.toml" and _skip_indep_root_ws:
            continue
        c_names = _ve_cargo_names_map.get(cargo_rel, set())
        for lc in lock_cands:
            check_cargo_lock_ver(lc, c_names, _ve_excl_pairs)
    # Even when root Cargo.toml has no [package]/[workspace.package] (e.g. virtual workspace without workspace.package), scan member safety once
    if not os.path.lexists(os.path.join(repo_root, "Cargo.toml")):
        for _wroot, _wdirs, _wfiles in os.walk(repo_root, followlinks=False):
            _wdirs[:] = sorted(d for d in _wdirs if d not in _skip_cargo_dirs and not os.path.islink(os.path.join(_wroot, d)))
            if "Cargo.toml" in _wfiles and not _ve_is_reg_file(os.path.join(_wroot, "Cargo.toml")):
                errors.append("清单路径安全阻断: Cargo member 清单不是常规文件或为符号链接 (%s)" % os.path.relpath(os.path.join(_wroot, "Cargo.toml"), repo_root))
    check_toml_ver("pyproject.toml", {"project", "tool.poetry"})

check_manifests()

# Dim 1A: Golden Journeys mandatory check
golden_path = os.path.join(repo_root, "docs", "GOLDEN_JOURNEYS.md")
golden_ids = []
if os.path.isfile(golden_path):
    with open(golden_path, "r", encoding="utf-8") as gf:
        for line in gf:
            m = re.match(r"^(?:###\s+|[-*]\s+\*\*)(S\d{2,})\b", line.strip())
            if m and m.group(1) not in golden_ids:
                golden_ids.append(m.group(1))
if not golden_ids:
    errors.append("横向完备性缺失: docs/GOLDEN_JOURNEYS.md 不存在或未定义任何 S01.. 黄金冒烟主干！")

items = matrix.get("items")
if not isinstance(items, list) or len(items) == 0:
    errors.append("验收账本为空: matrix.json items 不能为空！")
    items = []

item_ids = set()
covered_files = set()
cross_item_png_hashes = {}

ALLOWED_KINDS = {"web_ui", "desktop_gui", "api_stateful", "cli_script", "internal_module"}
ALLOWED_SKIP_CATS = {"oauth_3p", "payment_qr", "sms_mfa", "hardware_usb"}

def inspect_png(abs_path):
    with open(abs_path, "rb") as fh:
        data = fh.read()
    if len(data) < 64 or data[:8] != b"\x89PNG\r\n\x1a\n":
        return "非合法 PNG 文件头"
    pos = 8
    width = height = 0
    saw_iend = False
    idat_parts = []
    while pos + 8 <= len(data):
        length, ctype = struct.unpack(">I4s", data[pos:pos + 8])
        if pos + 12 + length > len(data):
            return "PNG 数据块截断损坏 (chunk=%r)" % ctype
        chunk_body = data[pos + 8:pos + 8 + length]
        pos += 12 + length
        if ctype == b"IHDR" and len(chunk_body) >= 13:
            width, height = struct.unpack(">II", chunk_body[:8])
        elif ctype == b"IDAT":
            idat_parts.append(chunk_body)
        elif ctype == b"IEND":
            saw_iend = True
            break
    if not saw_iend:
        return "PNG 缺少尾部结束块 (IEND)，疑似截图未写完即中断"
    if width < 200 or height < 150:
        return "截图尺寸过小 (%dx%d，要求 >= 200x150)" % (width, height)
    if not idat_parts:
        return "PNG 缺少像素数据块 (IDAT)"
    try:
        raw_scan = zlib.decompress(b"".join(idat_parts))
    except zlib.error as exc:
        return "PNG IDAT 解压损坏 (%s)" % exc
    distinct_vals = len(set(raw_scan))
    recomp_len = len(zlib.compress(raw_scan, 6))
    if distinct_vals < 12 or recomp_len < 350:
        return "疑似纯白屏/纯黑屏或未渲染空白残图 (distinct_bytes=%d, compressed_entropy=%dB)" % (distinct_vals, recomp_len)
    return None

def register_item_png_hash(iid, label, abs_path):
    with open(abs_path, "rb") as _pf:
        sh = hashlib.sha256(_pf.read()).hexdigest()
    prev = cross_item_png_hashes.get(sh)
    if prev:
        if prev[0] == iid:
            errors.append("[%s] 检测到同用例内复制重命名假图 (%s 与 %s 的 PNG SHA-256 完全雷同: %s)，必须刷新/回读后独立采集！" % (iid, label, prev[1], sh[:12]))
        else:
            errors.append("[%s] 检测到跨用例复制重命名假图 (%s)！与 [%s] (%s) 的 PNG SHA-256 完全雷同 (%s)" % (iid, label, prev[0], prev[1], sh[:12]))
    else:
        cross_item_png_hashes[sh] = (iid, label)

real_qa_dir = os.path.realpath(os.path.join(qa_dir, "evidence"))

def _nonempty_str(v):
    return v.strip() if isinstance(v, str) and v.strip() else ""

def resolve_ev(rel_or_abs):
    if not isinstance(rel_or_abs, str) or not rel_or_abs.strip():
        return None
    cands = [rel_or_abs] if os.path.isabs(rel_or_abs) else [os.path.join(qa_dir, rel_or_abs), os.path.join(repo_root, rel_or_abs)]
    for cand in cands:
        if os.path.lexists(cand):
            if os.path.islink(cand):
                errors.append("证据路径安全阻断: 严禁使用软链接伪造实机证据 (%s)" % rel_or_abs)
                return None
            if os.path.isfile(cand):
                rp = os.path.realpath(cand)
                try:
                    in_qa = os.path.commonpath([real_qa_dir, rp]) == real_qa_dir
                except ValueError:
                    in_qa = False
                if not in_qa:
                    errors.append("证据路径越界阻断: 实机证据必须真实落盘于当前版本专属证据目录 %s/evidence/ 内 (%s)" % (qa_dir, rel_or_abs))
                    return None
                return rp
    return None

for idx, it in enumerate(items):
    if not isinstance(it, dict):
        errors.append("[ITEM_%d] matrix.json 条目必须为 JSON 对象" % idx)
        continue
    raw_iid = it.get("id")
    iid = _nonempty_str(raw_iid) or ("ITEM_%d" % idx)
    if not _nonempty_str(raw_iid):
        errors.append("[%s] matrix.json 条目缺少非空字符串 id" % iid)
    if iid in item_ids:
        errors.append("[%s] matrix.json 中存在重复用例 ID！" % iid)
    item_ids.add(iid)
    raw_kind_v = it.get("kind")
    raw_status_v = it.get("status")
    kind = _nonempty_str(raw_kind_v)
    status = _nonempty_str(raw_status_v)
    if isinstance(raw_kind_v, str) and raw_kind_v != raw_kind_v.strip():
        errors.append("[%s] kind=%r 含非法首尾空白字符，必须为规范枚举值" % (iid, raw_kind_v))
        continue
    if not isinstance(raw_status_v, str) or raw_status_v != raw_status_v.strip():
        errors.append("[%s] status=%r 含非法首尾空白字符或非字符串（必须精确为 PASS 或 SKIP_EXTERNAL）" % (iid, raw_status_v))
        continue

    if kind not in ALLOWED_KINDS:
        errors.append("[%s] 非法 kind='%s'（可选: %s）" % (iid, kind, ",".join(sorted(ALLOWED_KINDS))))
        continue
    if status in ("PASS", "SKIP_EXTERNAL"):
        raw_cfs = it.get("covered_files")
        if raw_cfs is not None and not isinstance(raw_cfs, list):
            errors.append("[%s] covered_files 必须为字符串数组" % iid)
        else:
            for cf in raw_cfs or []:
                if not isinstance(cf, str):
                    errors.append("[%s] covered_files 包含非字符串路径: %r" % (iid, cf))
                    continue
                norm_cf = re.sub(r"^\./+", "", cf.strip().replace("\\", "/")).lstrip("/")
                if norm_cf:
                    covered_files.add(norm_cf)

    if status == "PASS":
        if not _nonempty_str(it.get("user_journey")):
            errors.append("[%s] 缺少真实用户操作路径非空字符串描述 (user_journey)" % iid)
        if not _nonempty_str(it.get("boundary_check")):
            errors.append("[%s] 纵向完备性缺失: 未记录负向/空值/异常边界防御校验非空字符串结果 (boundary_check)" % iid)

        prim = resolve_ev(it.get("primary_evidence"))
        if not prim:
            errors.append("[%s] 找不到主实机证据文件 (primary_evidence=%s)" % (iid, it.get("primary_evidence")))
        else:
            if os.path.getmtime(prim) < build_epoch:
                errors.append("[%s] 主证据时间戳早于本次生产打包时间（陈旧截图/回执严禁复用）: %s" % (iid, prim))
            if kind in ("web_ui", "desktop_gui") and not prim.lower().endswith(".png"):
                errors.append("[%s] UI 功能 (%s) 主证据必须为真实 .png 截图: %s" % (iid, kind, prim))
            elif prim.lower().endswith(".png"):
                png_err = inspect_png(prim)
                if png_err:
                    errors.append("[%s] 主截图无效: %s (%s)" % (iid, png_err, os.path.basename(prim)))
                else:
                    register_item_png_hash(iid, "primary_evidence", prim)
            elif os.path.getsize(prim) < 16:
                errors.append("[%s] 回执证据文件过小或为空: %s" % (iid, prim))

        if kind in ("web_ui", "desktop_gui", "api_stateful"):
            pers = resolve_ev(it.get("persistence_evidence"))
            if not pers:
                errors.append("[%s] 纵向持久化缺失 (%s): 必须提供页面硬刷新/应用重启/数据库回读后的持久化证据 (persistence_evidence)！" % (iid, kind))
            else:
                if os.path.getmtime(pers) < build_epoch:
                    errors.append("[%s] 持久化证据时间戳早于本次打包时间: %s" % (iid, pers))
                if prim and os.path.samefile(pers, prim):
                    errors.append("[%s] 持久化证据不能与主截图指向同一个文件，必须刷新/回读后独立采集！" % iid)
                elif prim and _ve_sha256(pers) == _ve_sha256(prim):
                    errors.append("[%s] 持久化证据内容与主证据字节完全雷同 (SHA-256=%s)，严禁直接复制主证据伪造持久化回读！" % (iid, _ve_sha256(pers)[:12]))
                if kind in ("web_ui", "desktop_gui") and not pers.lower().endswith(".png"):
                    errors.append("[%s] UI 功能 (%s) 持久化证据必须为硬刷新/应用重启后的真实 .png 截图: %s" % (iid, kind, pers))
                elif pers.lower().endswith(".png"):
                    p_err = inspect_png(pers)
                    if p_err:
                        errors.append("[%s] 持久化截图无效: %s" % (iid, p_err))
                    else:
                        register_item_png_hash(iid, "persistence_evidence", pers)
                elif os.path.getsize(pers) < 16:
                    errors.append("[%s] 持久化回执证据过小或为空: %s" % (iid, pers))

        tel = it.get("telemetry")
        if not isinstance(tel, dict):
            errors.append("[%s] 缺少伴生遥测对象 telemetry（需记录 console_errors/uncaught_exceptions/unexpected_5xx/process_panics）" % iid)
        else:
            for tk in ("console_errors", "uncaught_exceptions", "unexpected_5xx", "process_panics"):
                val = tel.get(tk)
                if isinstance(val, bool) or not isinstance(val, int) or val != 0:
                    errors.append("[%s] 遥测零报错门禁拦截: telemetry.%s = %r (必须严格为整数 0)" % (iid, tk, val))

    elif status == "SKIP_EXTERNAL":
        cat = _nonempty_str(it.get("skip_category"))
        if cat not in ALLOWED_SKIP_CATS:
            errors.append("[%s] 非法 SKIP_EXTERNAL 豁免类别 '%s'（严禁跳过内部功能；仅限外部物理阻断: %s）" % (iid, cat, ",".join(sorted(ALLOWED_SKIP_CATS))))
        pre_ev = resolve_ev(it.get("pre_block_evidence"))
        if not pre_ev:
            errors.append("[%s] SKIP_EXTERNAL 必须提供抵达外部拦截界面前一刻的实机截图/回执 (pre_block_evidence)" % iid)
        else:
            if os.path.getmtime(pre_ev) < build_epoch:
                errors.append("[%s] SKIP_EXTERNAL 拦截前证据时间戳早于本次打包时间: %s" % (iid, pre_ev))
            if pre_ev.lower().endswith(".png"):
                pre_err = inspect_png(pre_ev)
                if pre_err:
                    errors.append("[%s] SKIP_EXTERNAL 拦截前截图无效: %s" % (iid, pre_err))
                else:
                    register_item_png_hash(iid, "pre_block_evidence", pre_ev)
            elif os.path.getsize(pre_ev) < 16:
                errors.append("[%s] SKIP_EXTERNAL 拦截前回执文件过小或为空: %s" % (iid, pre_ev))
        if not _nonempty_str(it.get("fallback_automated_test")):
            errors.append("[%s] SKIP_EXTERNAL 必须提供覆盖内部逻辑的自动化测试通过非空字符串记录 (fallback_automated_test)" % iid)
    else:
        errors.append("[%s] 状态未收敛: status='%s'（发版前所有项必须为 PASS 或合规 SKIP_EXTERNAL）" % (iid, status))

for gid in golden_ids:
    if gid not in item_ids:
        errors.append("黄金主干漏测: docs/GOLDEN_JOURNEYS.md 中的核心链路 [%s] 未出现在 matrix.json 验收结果中！" % gid)

# Live re-compute changed_prod_files across refs/tags/<diff_base_tag>..head_sha so RC self-healing commits cannot introduce untraced files or exposed TODO(stub)s
diff_base_tag = scope.get("diff_base_tag") or scope.get("last_tag", "")
last_stable_tag = scope.get("last_stable_tag", "")
b_mode = scope.get("baseline_mode", "strict_delta")
DELTA_MODES = ("strict_delta", "prerelease_delta", "rc_promoted_delta", "custom_base_delta")

def tag_commit_ref(t):
    return ("refs/tags/%s^{commit}" % t) if t and not t.startswith("refs/") else t

def tag_tree_ref(t):
    return ("refs/tags/%s" % t) if t and not t.startswith("refs/") else t

PURE_MANIFEST_AND_GOV_FILES = {
    "AGENTS.md",
    "CLAUDE.md",
    "REVIEW.md",
    "CONCEPTS.md",
    "CHANGELOG.md",
    ".config/wt.toml", ".gitignore",
    ".worktreeinclude",
    ".mcp.json",
    "scripts/local-peer-review.sh",
    "scripts/release-preflight.sh",
    "package.json",
    "Cargo.toml",
    "src-tauri/Cargo.toml",
    "pyproject.toml",
    "go.mod",
}

_TAURI_CONF_RE = re.compile(r"(^|/)(?:src-tauri/)?tauri(?:\.[A-Za-z0-9_.-]+)?\.conf\.json$")
_tauri_conf_cache = {}

def _strip_tauri_ver(obj):
    if not isinstance(obj, dict):
        return obj
    cp = dict(obj)
    cp.pop("version", None)
    if isinstance(cp.get("package"), dict):
        pcp = dict(cp["package"])
        pcp.pop("version", None)
        cp["package"] = pcp
    return cp

def is_version_only_tauri_conf(p, base_ref=None):
    ref = diff_base_tag if base_ref is None else base_ref
    ck = (ref, p)
    if ck in _tauri_conf_cache:
        return _tauri_conf_cache[ck]
    if not ref:
        res = True
    else:
        try:
            old_raw = subprocess.check_output(
                ["git", "-C", repo_root, "show", "%s:%s" % (tag_tree_ref(ref), p)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            new_raw = subprocess.check_output(
                ["git", "-C", repo_root, "show", "%s:%s" % (head_sha, p)],
                stderr=subprocess.DEVNULL,
                text=True,
            )
            res = _strip_tauri_ver(json.loads(old_raw)) == _strip_tauri_ver(json.loads(new_raw))
        except Exception:
            res = False
    _tauri_conf_cache[ck] = res
    return res

def is_non_prod(p, base_ref=None):
    if p.startswith((".github/", ".agents/", ".claude/", ".config/", "docs/", ".wt-meta/")):
        return True
    if p in PURE_MANIFEST_AND_GOV_FILES:
        return True
    if p == "scripts/verify-playbooks.py" and os.path.isfile(os.path.join(repo_root, "MULTI_AGENT_BOOTSTRAP_PLAYBOOK.md")) and os.path.isfile(os.path.join(repo_root, "ORCA_FLEET_GOVERNANCE_PLAYBOOK.md")) and os.path.isfile(os.path.join(repo_root, "scripts", "yh-wf.py")):
        return True
    if _TAURI_CONF_RE.search(p) and is_version_only_tauri_conf(p, base_ref=base_ref):
        return True
    if re.search(r"(\.md$|\.lockb?$|(^|/)(package-lock\.json|npm-shrinkwrap\.json|pnpm-lock\.yaml|shrinkwrap\.yaml|go\.sum|Cargo\.lock|Package\.resolved)$|\.snap$)", p):
        return True
    if re.search(r"((^|/)(tests?|__tests__|e2e|fixtures)/|(^|/)(playwright|vitest|jest|cypress)\.config\.[A-Za-z0-9]+$|(^|/)test_[^/]+\.py$|_test\.(go|py|rs)$|\.(test|spec)\.[A-Za-z0-9]+$|Tests?\.(java|kt|cs)$)", p):
        return True
    return False

if diff_base_tag and b_mode in DELTA_MODES:
    live_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRDT", "--name-only", tag_commit_ref(diff_base_tag), head_sha],
        text=True,
    ).splitlines()
    live_prod_files = sorted({f for f in live_diff if f and not is_non_prod(f, base_ref=diff_base_tag)})
else:
    tracked_all = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "ls-files"],
        text=True,
    ).splitlines()
    live_prod_files = sorted({f for f in tracked_all if f and not is_non_prod(f, base_ref=diff_base_tag)})

stub_scan_files = set(live_prod_files)
if b_mode == "rc_promoted_delta" and last_stable_tag and last_stable_tag != diff_base_tag:
    cycle_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRDT", "--name-only", tag_commit_ref(last_stable_tag), head_sha],
        text=True,
    ).splitlines()
    stub_scan_files.update(f for f in cycle_diff if f and not is_non_prod(f, base_ref=last_stable_tag))

stub_pattern = re.compile(r"(TODO\(stub\)|FIXME\(stub\)|NOT_IMPLEMENTED_STUB|\bunimplemented!\s*\()")
live_stubs = []
for rel in sorted(stub_scan_files):
    ab = os.path.join(repo_root, rel)
    if not os.path.islink(ab) and os.path.isfile(ab):
        try:
            with open(ab, "r", encoding="utf-8", errors="ignore") as fh:
                for lno, line in enumerate(fh, 1):
                    if stub_pattern.search(line):
                        live_stubs.append("%s:%d" % (rel, lno))
        except OSError:
            pass
if live_stubs:
    errors.append("R2 半截工程拦截: 生产代码中存在未拔除的临时桩标记: %s" % ", ".join(live_stubs[:10]))

if b_mode in DELTA_MODES + ("initial_release",):
    orphans = [f for f in live_prod_files if f not in covered_files]
    if orphans:
        errors.append("横向双向追溯失败 — 发现 %d 个未映射到任何一图一测用例的孤儿生产改动文件: %s" % (len(orphans), ", ".join(orphans[:15])))
elif b_mode == "initial_golden_plus_entrypoints":
    ep_rx = re.compile(
        r"((^|/)(main|index|app|server|cli|mod|lib|routes?|router|page|layout)\.[A-Za-z0-9]+$|^src/[^/]+\.[A-Za-z0-9]+$|^src-tauri/src/[^/]+\.rs$|^cmd/[^/]+/[^/]+\.go$|^bin/[^/]+$)",
        re.I,
    )
    req_eps = sorted([f for f in live_prod_files if ep_rx.search(f)])
    if not req_eps and live_prod_files:
        min_d = min(f.count("/") for f in live_prod_files)
        req_eps = sorted([f for f in live_prod_files if f.count("/") == min_d])[:10]
    scope_eps = [f for f in (scope.get("entrypoint_files") or []) if isinstance(f, str) and f in live_prod_files]
    for se in scope_eps:
        if se not in req_eps:
            req_eps.append(se)
    missing_eps = [f for f in req_eps if f not in covered_files]
    if missing_eps:
        errors.append("横向核心入口覆盖失败 (initial_golden_plus_entrypoints) — 发现 %d 个核心入口文件未映射到任何一图一测用例: %s" % (len(missing_eps), ", ".join(missing_eps[:15])))
    orphans_init = [f for f in live_prod_files if f not in covered_files]
    if orphans_init:
        errors.append("横向双向追溯失败 (initial_golden_plus_entrypoints) — 发现 %d 个未映射到任何一图一测用例的孤儿生产文件: %s" % (len(orphans_init), ", ".join(orphans_init[:15])))

if errors:
    sys.stderr.write("=== [一图一测四维完备性门禁未通过 (%d 项阻断)] ===\n" % len(errors))
    for e in errors:
        sys.stderr.write("  - %s\n" % e)
    sys.exit(1)

with open(os.path.join(qa_dir, "EVIDENCE_VERIFIED"), "w", encoding="utf-8") as vf:
    vf.write(head_sha + "\n")
print("[四维完备性硬校验通过] 共核验 %d 项功能/黄金链路（清单版本一致、零孤儿改动文件、持久化齐全、PNG 像素熵合规、遥测零报错）。" % len(items))
PY
    then
      VE_RC=0
    else
      VE_RC=$?
    fi
    if (( VE_RC != 0 )); then
      if [[ "${LAST_SHA:-}" != "$HEAD_SHA" ]] || { [[ "${LAST_VERDICT:-}" != "EVIDENCE_FAILED" ]] && [[ "${LAST_VERDICT:-}" != "CHANGES_REQUESTED" ]]; }; then
        PRE_EV_VAL="$QA_ROUND"
        NEXT_EV_ROUND=$(( QA_ROUND + 1 ))
        printf 'QA_ROUND=%d\nLAST_VERDICT=%q\nLAST_SHA=%q\nPRE_EV_ROUND=%d\n' "$NEXT_EV_ROUND" "EVIDENCE_FAILED" "$HEAD_SHA" "$PRE_EV_VAL" > "$QA_STATE"
        if (( NEXT_EV_ROUND >= 3 )); then
          echo "ERROR [发版 3 轮自愈硬熔断触发]: 连续 3 轮候选修复提交均未通过 verify-evidence 四维完备性硬门禁！立即停止打 Tag 并交人类裁决。" >&2
          exit 42
        fi
      fi
      exit "$VE_RC"
    fi
    NEW_EV_SEAL="$(compute_qa_matrix_seal "$QA_DIR")" || { echo "ERROR: 生成 EVIDENCE_SEAL 失败（检测到非法符号链接或损坏台账）！" >&2; exit 1; }
    printf '%s\n' "$NEW_EV_SEAL" > "${QA_DIR}/EVIDENCE_SEAL"
    if [[ "${LAST_VERDICT:-}" == "EVIDENCE_FAILED" ]] && [[ "${LAST_SHA:-}" == "$HEAD_SHA" ]]; then
      printf 'QA_ROUND=%d\nLAST_VERDICT=%q\nLAST_SHA=%q\nPRE_EV_ROUND=%d\n' "${PRE_EV_ROUND:-0}" "EVIDENCE_VERIFIED" "$HEAD_SHA" "${PRE_EV_ROUND:-0}" > "$QA_STATE"
    fi
    ;;

  judge)
    TAG="${2:?用法: scripts/release-preflight.sh judge <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    HEAD_SHA="$(git rev-parse HEAD)"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_VERIFIED"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_SEAL"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED_SEAL"
    ensure_safe_state_path "${QA_DIR}/publish-plan.json"
    if [[ ! -f "${QA_DIR}/EVIDENCE_VERIFIED" || -L "${QA_DIR}/EVIDENCE_VERIFIED" ]] || [[ "$(cat "${QA_DIR}/EVIDENCE_VERIFIED")" != "$HEAD_SHA" ]]; then
      rm -f "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"
      echo "ERROR: 当前 HEAD (${HEAD_SHA:0:7}) 尚未通过确定性完备性校验，请先运行: scripts/release-preflight.sh verify-evidence ${TAG}" >&2
      exit 1
    fi
    if [[ ! -f "${QA_DIR}/EVIDENCE_SEAL" || -L "${QA_DIR}/EVIDENCE_SEAL" ]]; then
      rm -f "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/EVIDENCE_SEAL" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"
      echo "ERROR: 缺少有效的 EVIDENCE_SEAL 完整性印章，请先重新运行: scripts/release-preflight.sh verify-evidence ${TAG}" >&2
      exit 1
    fi
    CUR_MATRIX_SEAL="$(compute_qa_matrix_seal "$QA_DIR")" || CUR_MATRIX_SEAL=""
    if [[ -z "$CUR_MATRIX_SEAL" ]] || ! exact_token_file_matches "${QA_DIR}/EVIDENCE_SEAL" "$CUR_MATRIX_SEAL"; then
      rm -f "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/EVIDENCE_SEAL" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"
      echo "ERROR: matrix.json、scope.json、evidence/ 实机证据或本地构建产物在 verify-evidence 之后已被修改，请先重新运行: scripts/release-preflight.sh verify-evidence ${TAG}" >&2
      exit 1
    fi

    if qa_approved_is_fresh "$QA_DIR" "$HEAD_SHA"; then
      echo "[Info] 当前 HEAD (${HEAD_SHA:0:7}) 已获得独立多模态验图 APPROVED 通行证。"
      exit 0
    fi
    rm -f "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"

    QA_STATE="${QA_DIR}/qa-state.env"
    QA_ROUND=0
    PRE_EV_ROUND=0
    LAST_VERDICT=""
    LAST_SHA=""
    if [[ -f "$QA_STATE" || -L "$QA_STATE" ]]; then
      safe_source_state_file "$QA_STATE"
    fi

    if (( QA_ROUND >= 3 )); then
      echo "ERROR [发版 3 轮自愈硬熔断已触发]: ${TAG} 实机验收已连续自愈满 3 轮仍未收敛！严禁带病强发 Tag，请人类检视 ${QA_DIR}/judge-verdict.md 与截图证据裁决。" >&2
      exit 42
    fi

    if [[ "${LAST_VERDICT:-}" == "CHANGES_REQUESTED" ]] && [[ "${LAST_SHA:-}" == "$HEAD_SHA" ]]; then
      echo "ERROR: 当前提交 (${HEAD_SHA:0:7}) 已在第 ${QA_ROUND}/3 轮验图中被打回，尚未检测到新修复提交！请先提交修复与回归单测，并重跑 local-peer-review.sh、record-build 与 verify-evidence 后再调用 judge（本次未重复扣减自愈轮次）。" >&2
      exit 1
    fi

    IMG_LIST="$(python3 - "$REPO_ROOT" "$QA_DIR" <<'PY'
import json, os, sys
repo_root, qa_dir = sys.argv[1:3]
m = json.load(open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8"))
sc_p = os.path.join(qa_dir, "scope.json")
g_ids = set(json.load(open(sc_p, "r", encoding="utf-8")).get("golden_ids", [])) if os.path.isfile(sc_p) else set()
items = m.get("items", [])
ordered_items = [it for it in items if str(it.get("id", "")).strip() not in g_ids] + [it for it in items if str(it.get("id", "")).strip() in g_ids]
imgs = []
real_qa = os.path.realpath(os.path.join(qa_dir, "evidence"))
def safe_qa_file(v):
    if not isinstance(v, str) or not v:
        return None
    cands = [v] if os.path.isabs(v) else [os.path.join(qa_dir, v), os.path.join(repo_root, v)]
    for c in cands:
        if os.path.isfile(c) and not os.path.islink(c):
            rp = os.path.realpath(c)
            try:
                if os.path.commonpath([real_qa, rp]) == real_qa:
                    return rp
            except ValueError:
                pass
    return None

for k in ("primary_evidence", "persistence_evidence", "pre_block_evidence"):
    for it in ordered_items:
        v = it.get(k)
        if isinstance(v, str) and v.lower().endswith(".png"):
            p = safe_qa_file(v)
            if p and p not in imgs:
                imgs.append(p)
print("\n".join(imgs[:24]))
PY
)"

    JUDGE_PROMPT="${QA_DIR}/judge-prompt.txt"
    JUDGE_OUT="${QA_DIR}/judge-verdict.md"
    {
      cat <<EOF
你是独立无状态只读多模态发版质量终审官（Fresh Stateless Multimodal QA Judge，零构建上下文偏见）。
目标发版标签: ${TAG} | 候选提交 SHA: ${HEAD_SHA}

请独立核查下方发版范围 (scope.json)、常驻黄金冒烟主干 (docs/GOLDEN_JOURNEYS.md) 与实机一图一测验收账本 (matrix.json)，并读取核验其中列出的本地实机截图/回执文件：
1. 每项功能的用户路径 (user_journey)、主证据截图/回执与重载持久化证据 (persistence_evidence) 是否真实证明业务功能闭环可用（而非停留在报错弹窗、404 页面、未登录拦截框或空壳状态）？
2. 负向/异常边界校验 (boundary_check) 是否合理覆盖？
3. 若存在 SKIP_EXTERNAL 项，其外部物理阻断理由与替代自动化测试是否真实合规（严禁借口环境未配好跳过内部功能）？

若全部真实完备可安全对外发布，请在最后一行单独输出：
VERDICT: APPROVED
若发现任何虚假通过、画面错误、漏测核心交互或不当豁免，请按 [Q1]..[Qk] 列出具体缺陷与复现修复指引，并在最后一行单独输出：
VERDICT: CHANGES_REQUESTED

=== 发版范围 (scope.json) ===
EOF
      cat "${QA_DIR}/scope.json"
      cat <<'EOF'

=== 常驻黄金主干 (docs/GOLDEN_JOURNEYS.md) ===
EOF
      [[ -f "${REPO_ROOT}/docs/GOLDEN_JOURNEYS.md" ]] && cat "${REPO_ROOT}/docs/GOLDEN_JOURNEYS.md"
      cat <<'EOF'

=== 实机一图一测验收账本 (matrix.json) ===
EOF
      cat "${QA_DIR}/matrix.json"
      python3 - "$REPO_ROOT" "$QA_DIR" <<'PY'
import json, os, sys
repo_root, qa_dir = sys.argv[1:3]
with open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8") as fh:
    m = json.load(fh)
print("\n=== 已解析实机证据绝对路径与非图片回执摘要 ===")
real_qa = os.path.realpath(os.path.join(qa_dir, "evidence"))
for it in m.get("items", []):
    iid = it.get("id", "?")
    for k in ("primary_evidence", "persistence_evidence", "pre_block_evidence"):
        v = it.get(k)
        if not isinstance(v, str) or not v:
            continue
        p = None
        for c in ([v] if os.path.isabs(v) else [os.path.join(qa_dir, v), os.path.join(repo_root, v)]):
            if os.path.isfile(c) and not os.path.islink(c):
                rp = os.path.realpath(c)
                try:
                    if os.path.commonpath([real_qa, rp]) == real_qa:
                        p = rp
                        break
                except ValueError:
                    pass
        if p:
            print("[%s] %s -> %s" % (iid, k, p))
            if not p.lower().endswith(".png"):
                try:
                    with open(p, "r", encoding="utf-8", errors="replace") as rf:
                        snippet = rf.read(2048).strip()
                    print("--- %s content preview ---\n%s\n---" % (os.path.basename(p), snippet))
                except OSError:
                    pass
PY
    } > "$JUDGE_PROMPT"

    run_heterogeneous_judge "$JUDGE_PROMPT" "$JUDGE_OUT" "$IMG_LIST" "STANDARD"

    VERDICT="$(awk '
      {
        line = $0
        gsub(/\r$/, "", line)
        gsub(/^[ \t*\140]+|[ \t*\140]+$/, "", line)
        if (line == "VERDICT: APPROVED") res = "APPROVED"
        else if (line == "VERDICT: CHANGES_REQUESTED") res = "CHANGES_REQUESTED"
      }
      END { print res }
    ' "$JUDGE_OUT")"

    if [[ "$VERDICT" != "APPROVED" ]] && [[ "$VERDICT" != "CHANGES_REQUESTED" ]]; then
      echo "ERROR: 多模态验图 CLI 未返回有效 VERDICT 标记（详见 ${JUDGE_OUT}），本轮不扣减自愈次数！" >&2
      exit 3
    fi

    if [[ "$VERDICT" == "APPROVED" ]]; then
      printf 'QA_ROUND=0\nLAST_VERDICT=%q\nLAST_SHA=%q\nPRE_EV_ROUND=0\n' "$VERDICT" "$HEAD_SHA" > "$QA_STATE"
      echo "$HEAD_SHA" > "${QA_DIR}/QA_APPROVED"
      NEW_QA_SEAL="$(compute_qa_matrix_seal "$QA_DIR")" || { rm -f "${QA_DIR}/QA_APPROVED"; echo "ERROR: 生成 QA_APPROVED_SEAL 失败！" >&2; exit 1; }
      printf '%s\n' "$NEW_QA_SEAL" > "${QA_DIR}/QA_APPROVED_SEAL"
      python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
import json, os, sys
qa_dir, tag, sha = sys.argv[1:4]
matrix = json.load(open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8"))
scope = json.load(open(os.path.join(qa_dir, "scope.json"), "r", encoding="utf-8"))
dmg_p = os.path.join(qa_dir, "dmg-verified.json")
rep_pub = os.environ.get("RELEASE_ASSET_PUBLISHER", "").strip() or scope.get("asset_publisher", "unspecified")
m_items = matrix.get("items", [])
pass_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "PASS")
skip_cnt = sum(1 for x in m_items if isinstance(x, dict) and str(x.get("status") or "").strip() == "SKIP_EXTERNAL")
summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
    scope.get("baseline_mode", "strict_delta"),
    scope.get("diff_base_tag") or scope.get("last_tag") or "INITIAL",
    scope.get("notes_start_tag") or scope.get("last_stable_tag") or "INITIAL",
)
lines = [
    "### Internal QA Verification Report (%s) — Do Not Paste Into Public Release Body" % tag,
    "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (sha[:7], str(scope.get("freeze_sha", ""))[:7], b_label),
    "- Asset Publisher Policy: `%s` (CI creates Release: `%s`)" % (rep_pub, str(bool(scope.get("ci_creates_release", False))).lower()),
    "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
]
import stat as _jg_stat
if os.path.lexists(dmg_p) and not os.path.islink(dmg_p) and _jg_stat.S_ISREG(os.lstat(dmg_p).st_mode):
    d = json.load(open(dmg_p, "r", encoding="utf-8"))
    if isinstance(d, dict) and d.get("verified_sha") == sha:
        local_list = d.get("local_qa_artifacts") if isinstance(d.get("local_qa_artifacts"), list) else ([d] if d.get("dmg_filename") and d.get("artifact_role", "local_qa") == "local_qa" else [])
        remote_list = d.get("remote_official_artifacts") if isinstance(d.get("remote_official_artifacts"), list) else []
        for art in local_list:
            lines.append("- Local QA Build (non-distributable=%s): `%s` (`SHA256: %s`, codesign: `%s`)" % (str(not bool(art.get("distributable", False))).lower(), art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
        for rart in remote_list:
            lines.append("- Remote Official Audited Artifact (read-only): `%s` (`SHA256: %s`, codesign: `%s`)" % (rart.get("dmg_filename"), rart.get("sha256"), rart.get("codesign")))
import stat as _rep_stat
nd_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
if os.path.lexists(nd_p) and not os.path.islink(nd_p) and _rep_stat.S_ISREG(os.lstat(nd_p).st_mode):
    nd = json.load(open(nd_p, "r", encoding="utf-8"))
    if isinstance(nd, dict) and nd.get("verified_sha") == sha and isinstance(nd.get("artifacts"), list):
        for nart in nd["artifacts"]:
            if isinstance(nart, dict) and nart.get("filename"):
                lines.append("- Local Non-DMG Verified Artifact (distributable=%s): `%s` (`SHA256: %s`)" % (str(bool(nart.get("distributable", False))).lower(), nart.get("filename"), nart.get("sha256")))
if scope.get("migration_files") or scope.get("env_templates_changed"):
    lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope.get("migration_files", []) + scope.get("env_templates_changed", [])))
with open(os.path.join(qa_dir, "RELEASE_VERIFICATION.md"), "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
      echo "[独立多模态验图通过] 已签发发版准出证 (${HEAD_SHA:0:7}) 并生成内部 QA 报告 ${QA_DIR}/RELEASE_VERIFICATION.md！"
      exit 0
    else
      NEXT_ROUND=$(( QA_ROUND + 1 ))
      printf 'QA_ROUND=%d\nLAST_VERDICT=%q\nLAST_SHA=%q\nPRE_EV_ROUND=%d\n' "$NEXT_ROUND" "$VERDICT" "$HEAD_SHA" "$NEXT_ROUND" > "$QA_STATE"
      rm -f "${QA_DIR}/QA_APPROVED" "${QA_DIR}/QA_APPROVED_SEAL" "${QA_DIR}/RELEASE_VERIFICATION.md" "${QA_DIR}/publish-plan.json"
      if (( NEXT_ROUND >= 3 )); then
        echo "ERROR [发版 3 轮自愈硬熔断触发]: 第 3 轮独立多模态验图仍未通过（详见 ${JUDGE_OUT}）！立即停止打 Tag 并交人类裁决。" >&2
        exit 42
      fi
      echo "[多模态验图打回 · 第 ${NEXT_ROUND}/3 轮] 请按 ${JUDGE_OUT} 修复缺陷并补回归测试、跑通 local-peer-review.sh 后重打真包复测！" >&2
      exit 1
    fi
    ;;

  publish-plan)
    TAG=""
    REMOTE_RELEASE_JSON=""
    REMOTE_RUN_STATUS="unknown"
    OFFLINE_PLAN="0"
    shift
    # Pre-invalidate stale publish-plan.json as soon as candidate TAG is identifiable, before any option or env validation can exit early
    _pp_prev_opt=""
    for _pp_arg in "$@"; do
      if [[ -n "$_pp_prev_opt" ]]; then
        _pp_prev_opt=""
        continue
      fi
      case "$_pp_arg" in
        --remote-release-json|--remote-run-status) _pp_prev_opt="$_pp_arg" ;;
        -*) ;;
        *)
          if [[ "$_pp_arg" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-(rc|alpha|beta)\.(0|[1-9][0-9]*))?$ ]]; then
            _cand_qa="${REPO_ROOT}/.wt-meta/release-qa/${_pp_arg}"
            if [[ ! -L "${REPO_ROOT}/.wt-meta" && ! -L "${REPO_ROOT}/.wt-meta/release-qa" && ! -L "$_cand_qa" && ! -L "${_cand_qa}/publish-plan.json" ]]; then
              rm -f "${_cand_qa}/publish-plan.json" 2>/dev/null || true
            fi
          fi
          break
          ;;
      esac
    done
    while (( $# > 0 )); do
      case "$1" in
        --remote-release-json)
          REMOTE_RELEASE_JSON="${2:?--remote-release-json 需要传入 JSON 文件路径}"
          shift 2
          ;;
        --remote-run-status)
          REMOTE_RUN_STATUS="${2:?--remote-run-status 需要传入 unknown|pending|failed|succeeded}"
          shift 2
          ;;
        --offline)
          OFFLINE_PLAN="1"
          shift
          ;;
        -*)
          echo "ERROR: publish-plan 未知参数 '$1'（支持: --remote-release-json <file> | --remote-run-status <status> | --offline）" >&2
          exit 1
          ;;
        *)
          if [[ -z "$TAG" ]]; then
            TAG="$1"
          else
            echo "ERROR: publish-plan 多余参数 '$1'" >&2
            exit 1
          fi
          shift
          ;;
      esac
    done
    if [[ -z "$TAG" ]]; then
      echo "用法: scripts/release-preflight.sh publish-plan <vX.Y.Z> [--remote-release-json <file>] [--remote-run-status <unknown|pending|failed|succeeded>] [--offline]" >&2
      exit 1
    fi
    validate_tag_and_qa_dir "$TAG"
    ensure_safe_state_path "${QA_DIR}/publish-plan.json"
    rm -f "${QA_DIR}/publish-plan.json"
    case "$REMOTE_RUN_STATUS" in
      unknown|pending|failed|succeeded) ;;
      *)
        echo "ERROR: 无效的 --remote-run-status '${REMOTE_RUN_STATUS}'（仅允许 unknown | pending | failed | succeeded）" >&2
        exit 1
        ;;
    esac
    validate_release_asset_publisher "${RELEASE_ASSET_PUBLISHER:-$DEFAULT_RELEASE_ASSET_PUBLISHER}" || exit 1
    if [[ ! -f "${QA_DIR}/scope.json" || -L "${QA_DIR}/scope.json" ]]; then
      echo "ERROR: 缺少有效的 ${QA_DIR}/scope.json，请先执行 init-matrix ${TAG}！" >&2
      exit 1
    fi
    HEAD_SHA="$(git rev-parse HEAD)"
    TMP_REM_JSON=""
    TMP_REM_ERR=""
    TMP_RUN_JSON=""
    REMOTE_PROBE_STATUS="unverified_offline"
    RUN_PROBE_STATE="not_run"
    cleanup_plan_tmp() {
      [[ -n "$TMP_REM_JSON" ]] && rm -f "$TMP_REM_JSON" >/dev/null 2>&1 || true
      [[ -n "$TMP_REM_ERR" ]] && rm -f "$TMP_REM_ERR" >/dev/null 2>&1 || true
      [[ -n "$TMP_RUN_JSON" ]] && rm -f "$TMP_RUN_JSON" >/dev/null 2>&1 || true
    }
    trap cleanup_plan_tmp EXIT
    if [[ -n "$REMOTE_RELEASE_JSON" ]]; then
      if [[ ! -f "$REMOTE_RELEASE_JSON" || -L "$REMOTE_RELEASE_JSON" ]]; then
        echo "ERROR: 找不到有效的 --remote-release-json 文件: ${REMOTE_RELEASE_JSON}" >&2
        exit 1
      fi
      REMOTE_PROBE_STATUS="from_file"
    elif [[ "$OFFLINE_PLAN" != "1" ]] && [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && command -v gh >/dev/null 2>&1; then
      TMP_REM_JSON="$(mktemp /tmp/rel-remote.XXXXXX)"
      TMP_REM_ERR="$(mktemp /tmp/rel-remote-err.XXXXXX)"
      if gh release view "$TAG" --json tagName,isDraft,isPrerelease,assets > "$TMP_REM_JSON" 2> "$TMP_REM_ERR"; then
        REMOTE_PROBE_STATUS="ok"
      elif grep -qi "release not found" "$TMP_REM_ERR"; then
        printf '{"exists": false, "assets": [], "probe_status": "not_found"}\n' > "$TMP_REM_JSON"
        REMOTE_PROBE_STATUS="not_found"
      else
        printf '{"exists": false, "assets": [], "probe_status": "probe_error"}\n' > "$TMP_REM_JSON"
        REMOTE_PROBE_STATUS="probe_error"
      fi
      REMOTE_RELEASE_JSON="$TMP_REM_JSON"
    fi
    if [[ "$OFFLINE_PLAN" != "1" ]] && [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && [[ "$REMOTE_PROBE_STATUS" != "probe_error" ]] && command -v gh >/dev/null 2>&1; then
      TAG_COMMIT_SHA="$(git rev-parse --verify --quiet "refs/tags/${TAG}^{commit}" 2>/dev/null || printf '%s' "$HEAD_SHA")"
      TMP_RUN_JSON="$(mktemp /tmp/rel-runs.XXXXXX)"
      if gh run list --event push --commit "$TAG_COMMIT_SHA" --limit 200 --json status,conclusion,headBranch > "$TMP_RUN_JSON" 2>/dev/null; then
        RUN_PROBE_STATE="ok"
      else
        RUN_PROBE_STATE="probe_error"
        rm -f "$TMP_RUN_JSON" >/dev/null 2>&1 || true
        TMP_RUN_JSON=""
      fi
    fi

    TAG_TREE_STATE="no_tag"
    if git rev-parse --verify --quiet "refs/tags/${TAG}^{commit}" >/dev/null 2>&1; then
      TAG_TREE="$(git rev-parse --verify --quiet "refs/tags/${TAG}^{tree}" 2>/dev/null || true)"
      HEAD_TREE="$(git rev-parse --verify --quiet "${HEAD_SHA}^{tree}" 2>/dev/null || true)"
      if [[ -n "$TAG_TREE" && -n "$HEAD_TREE" && "$TAG_TREE" == "$HEAD_TREE" ]]; then
        TAG_TREE_STATE="match"
      else
        TAG_TREE_STATE="mismatch"
      fi
    fi

    python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" "${REMOTE_RELEASE_JSON:-}" "$REMOTE_RUN_STATUS" "${RELEASE_ASSET_PUBLISHER:-}" "${DEFAULT_RELEASE_ASSET_PUBLISHER:-}" "$REMOTE_PROBE_STATUS" "${ALLOW_LOCAL_ASSET_CLOBBER:-0}" "${TMP_RUN_JSON:-}" "$RUN_PROBE_STATE" "$TAG_TREE_STATE" <<'PY'
import hashlib, json, os, pathlib, re, sys

qa_dir, tag, head_sha, rem_json_path, rem_run_status, env_pub, cfg_pub, probe_status, allow_clobber, rem_runs_json_path, run_probe_state, tag_tree_state = sys.argv[1:13]
import stat as _pp_lstat
_pp_scope_p = os.path.join(qa_dir, "scope.json")
try:
    if not os.path.lexists(_pp_scope_p) or os.path.islink(_pp_scope_p) or not _pp_lstat.S_ISREG(os.lstat(_pp_scope_p).st_mode):
        raise ValueError("scope.json missing or not a regular file")
    scope = json.load(open(_pp_scope_p, "r", encoding="utf-8"))
except Exception as exc:
    sys.stderr.write("ERROR: 读取 scope.json 失败 (%s)，请先执行 init-matrix %s！\n" % (exc, tag))
    sys.exit(1)
if not isinstance(scope, dict) or scope.get("tag") != tag or scope.get("init_head_sha") != head_sha:
    sys.stderr.write(
        "ERROR: scope.json 已过期或与当前候选版本不一致 (scope.tag=%r, scope.init_head_sha=%s != HEAD %s)，请先在当前 HEAD 重新运行 init-matrix %s！\n"
        % (scope.get("tag") if isinstance(scope, dict) else None, str(scope.get("init_head_sha", "") if isinstance(scope, dict) else "")[:7], head_sha[:7], tag)
    )
    sys.exit(1)

if run_probe_state == "probe_error":
    probe_status = "probe_error"
elif run_probe_state == "ok":
    try:
        if not rem_runs_json_path or not os.path.isfile(rem_runs_json_path):
            raise ValueError("missing runs json")
        runs_list = json.load(open(rem_runs_json_path, "r", encoding="utf-8"))
        if not isinstance(runs_list, list) or any(not isinstance(r, dict) for r in runs_list):
            raise ValueError("runs payload must be list of objects")
        if len(runs_list) >= 200:
            raise ValueError("runs list hit --limit 200 truncation ceiling")
        tag_runs = []
        for r in runs_list:
            hb = r.get("headBranch")
            if hb is not None and not isinstance(hb, str):
                raise ValueError("invalid headBranch")
            if hb is None or not hb.strip() or hb.strip() == tag:
                st_raw = r.get("status")
                if not isinstance(st_raw, str) or not st_raw.strip():
                    raise ValueError("missing run status")
                tag_runs.append(r)
        _run_rank = {"unknown": 0, "succeeded": 1, "pending": 2, "failed": 3}
        live_run_status = "unknown"
        if tag_runs:
            run_classes = []
            for r in tag_runs:
                st_norm = str(r["status"]).strip().lower()
                if st_norm != "completed":
                    run_classes.append("pending")
                else:
                    c_raw = r.get("conclusion")
                    if not isinstance(c_raw, str) or not c_raw.strip():
                        raise ValueError("completed run missing conclusion")
                    c_norm = c_raw.strip().lower()
                    if c_norm not in ("success", "neutral", "skipped"):
                        run_classes.append("failed")
                    elif c_norm == "success":
                        run_classes.append("succeeded")
                    else:
                        run_classes.append("unknown")
            live_run_status = max(run_classes, key=lambda s: _run_rank.get(s, 0))
        rem_run_status = max((rem_run_status, live_run_status), key=lambda s: _run_rank.get(s, 0))
    except Exception:
        probe_status = "probe_error"

ci_creates = bool(scope.get("ci_creates_release", False))

allowed_pubs = ("external-deploy", "ci-workflow", "local-explicit", "source-only")
ep = env_pub.strip()
cp = cfg_pub.strip()
if ep:
    if ep not in allowed_pubs:
        sys.stderr.write("ERROR: 无效的 RELEASE_ASSET_PUBLISHER='%s'\n" % ep)
        sys.exit(1)
    asset_publisher = ep
    pub_source = "env"
elif cp:
    if cp not in allowed_pubs:
        sys.stderr.write("ERROR: 无效的 DEFAULT_RELEASE_ASSET_PUBLISHER='%s'\n" % cp)
        sys.exit(1)
    asset_publisher = cp
    pub_source = "repo_config"
elif ci_creates:
    asset_publisher = "ci-workflow"
    pub_source = "ci_workflow_detected"
else:
    asset_publisher = "unspecified"
    pub_source = "default_fail_closed"

local_upload_allowed = (asset_publisher == "local-explicit")
is_prerelease_tag = ("-" in tag)
expected_prerelease = bool(is_prerelease_tag)
rem_exists = False
rem_is_draft = False
rem_is_prerelease = False
rem_assets = []
rem_tag_mismatch = ""
if rem_json_path and os.path.isfile(rem_json_path):
    try:
        rdata = json.load(open(rem_json_path, "r", encoding="utf-8"))
        if not isinstance(rdata, dict):
            probe_status = "probe_error"
        else:
            if "exists" in rdata and not isinstance(rdata.get("exists"), bool):
                probe_status = "probe_error"
            if "probe_status" in rdata:
                if rdata.get("probe_status") not in ("ok", "not_found", "probe_error", "unverified_offline"):
                    probe_status = "probe_error"
                elif probe_status != "probe_error":
                    probe_status = str(rdata["probe_status"])
            if probe_status != "probe_error":
                if rdata.get("exists") is True and probe_status in ("not_found", "probe_error", "unverified_offline"):
                    probe_status = "probe_error"
                elif rdata.get("exists") is False and probe_status == "ok":
                    probe_status = "probe_error"
            if probe_status != "probe_error":
                is_neg_snap = (rdata.get("exists") is False) or (probe_status == "not_found")
                if is_neg_snap:
                    has_contradiction = (
                        ("tagName" in rdata and rdata.get("tagName") not in (None, ""))
                        or ("isDraft" in rdata and rdata.get("isDraft") is not None and rdata.get("isDraft") is not False)
                        or ("isPrerelease" in rdata and rdata.get("isPrerelease") is not None and rdata.get("isPrerelease") is not False)
                        or ("assets" in rdata and (not isinstance(rdata.get("assets"), list) or len(rdata.get("assets")) > 0))
                    )
                    if has_contradiction:
                        probe_status = "probe_error"
                    else:
                        rem_exists = False
                        if probe_status == "from_file":
                            probe_status = "not_found"
                else:
                    if "tagName" in rdata:
                        raw_tn = rdata.get("tagName")
                        if not isinstance(raw_tn, str) or not raw_tn.strip():
                            probe_status = "probe_error"
                        elif raw_tn != tag:
                            rem_tag_mismatch = raw_tn
                    if not rem_tag_mismatch and probe_status != "probe_error":
                        if rdata.get("exists") is True or "tagName" in rdata:
                            rem_exists = True
                            if probe_status == "from_file":
                                probe_status = "ok"
                        elif probe_status in ("from_file", "ok"):
                            probe_status = "probe_error"
                    if not rem_tag_mismatch and probe_status != "probe_error" and rem_exists:
                        raw_assets = rdata.get("assets")
                        schema_ok = (
                            isinstance(rdata.get("tagName"), str)
                            and rdata.get("tagName") == tag
                            and isinstance(rdata.get("isDraft"), bool)
                            and isinstance(rdata.get("isPrerelease"), bool)
                            and isinstance(raw_assets, list)
                            and all(
                                isinstance(a, dict)
                                and isinstance(a.get("name"), str)
                                and bool(a.get("name").strip())
                                and isinstance(a.get("state"), str)
                                and bool(a.get("state").strip())
                                and isinstance(a.get("size"), int)
                                and not isinstance(a.get("size"), bool)
                                and a.get("size") >= 0
                                for a in raw_assets
                            )
                        )
                        if not schema_ok:
                            probe_status = "probe_error"
                            rem_exists = False
                            rem_assets = []
                        else:
                            rem_is_draft = rdata["isDraft"]
                            rem_is_prerelease = rdata["isPrerelease"]
                            rem_assets = list(raw_assets)
    except Exception as exc:
        sys.stderr.write("ERROR: 解析远端 Release JSON 失败: %s\n" % exc)
        sys.exit(1)

if rem_tag_mismatch:
    sys.stderr.write("ERROR: 远端 Release tagName (%s) 与当前请求标签 (%s) 不一致！\n" % (rem_tag_mismatch, tag))
    sys.exit(1)

remote_verified = probe_status in ("ok", "not_found")
has_remote_assets = remote_verified and (len(rem_assets) > 0)

def _is_checksum_meta_asset(aname):
    low = aname.strip().lower()
    if not low:
        return True
    if low in (
        "sha256sums.txt",
        "sha256sums",
        "sha512sums.txt",
        "sha512sums",
        "sha384sums.txt",
        "sha384sums",
        "sha224sums.txt",
        "sha224sums",
        "sha1sums.txt",
        "sha1sums",
        "md5sums.txt",
        "md5sums",
        "b2sums.txt",
        "b2sums",
        "sha256.txt",
        "sha512.txt",
        "sha384.txt",
        "sha224.txt",
        "sha1.txt",
        "md5.txt",
        "b2.txt",
        "sha256",
        "sha512",
        "sha384",
        "sha224",
        "sha1",
        "md5",
        "b2",
        "checksums.txt",
        "checksums",
        "checksum.txt",
        "checksum",
        "shasums.txt",
        "shasums",
        "shasums256.txt",
        "shasums512.txt",
        "local_qa_sha256sums.txt",
        "remote_verified_sha256sums.txt",
        "latest.json",
        "releases.json",
        "update.json",
        "sbom.json",
        "spdx.json",
        "cyclonedx.json",
        "provenance.json",
        "releases",
    ):
        return True
    if re.match(r"^(?:latest|alpha|beta|rc)(?:-[a-z0-9_]+)*\.(?:yml|yaml|json)$", low):
        return True
    if low.endswith((
        ".blockmap",
        ".asc",
        ".sig",
        ".minisig",
        ".gpg",
        ".pem",
        ".crt",
        ".cer",
        ".intoto.jsonl",
        ".spdx.json",
        ".sbom.json",
        ".cyclonedx.json",
        ".provenance.json",
    )):
        return True
    if re.search(
        r"\.(?:sha[-_]?(?:1|224|256|384|512)|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5|b2|blake2[bs])(?:[-_]?sums?)?(?:\.(?:txt|sum|sums|bsd))?$",
        low,
    ):
        return True
    if low.endswith((
        ".tar.gz",
        ".tgz",
        ".tar.xz",
        ".txz",
        ".tar.bz2",
        ".tbz2",
        ".tar.zst",
        ".tzst",
        ".zip",
        ".7z",
        ".rar",
        ".dmg",
        ".pkg",
        ".mpkg",
        ".msi",
        ".msix",
        ".appx",
        ".exe",
        ".deb",
        ".rpm",
        ".apk",
        ".aab",
        ".ipa",
        ".whl",
        ".jar",
        ".war",
        ".appimage",
        ".flatpak",
        ".snap",
        ".bin",
        ".elf",
        ".so",
        ".dylib",
        ".dll",
        ".wasm",
    )):
        return False
    if re.search(
        r"(?:^|[_.-])(?:sha[-_]?(?:1|224|256|384|512)[-_]?sums?|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5[-_]?sums?|b2[-_]?sums?|blake2[bs][-_]?sums?|checksums)(?:[_.-]v?[0-9][a-z0-9._-]*)?(?:\.(?:txt|sum|sums|bsd))?$",
        low,
    ):
        return True
    if re.search(
        r"(?:^|[_.-])(?:sha[-_]?(?:1|224|256|384|512)(?:[-_]?sums?)?|shasums?[-_]?(?:1|224|256|384|512)?|md[-_]?5(?:[-_]?sums?)?|b2(?:[-_]?sums?)?|blake2[bs](?:[-_]?sums?)?|checksums?)(?:[_.-][a-z0-9._-]+)?\.(?:txt|sum|sums|bsd)$",
        low,
    ):
        return True
    return False

def _asset_state_uploaded(a):
    st = a.get("state")
    return isinstance(st, str) and st.strip().lower() == "uploaded"

def _asset_size_valid_nonzero(a):
    sz = a.get("size")
    return isinstance(sz, int) and not isinstance(sz, bool) and sz > 0

all_assets_uploaded = all(
    _asset_state_uploaded(a) and _asset_size_valid_nonzero(a)
    for a in rem_assets
)
has_deliverable_remote_asset = any(
    bool(str(a.get("name", "")).strip())
    and not _is_checksum_meta_asset(str(a.get("name", "")))
    and _asset_state_uploaded(a)
    and _asset_size_valid_nonzero(a)
    for a in rem_assets
)

if not remote_verified:
    rem_asset_state = "unverified"
elif rem_run_status == "failed":
    rem_asset_state = "ci_failed"
elif rem_run_status == "pending":
    rem_asset_state = "workflow_pending"
elif has_remote_assets and rem_is_draft:
    rem_asset_state = "draft_pending"
elif has_remote_assets and (not all_assets_uploaded or not has_deliverable_remote_asset):
    rem_asset_state = "incomplete_assets"
elif has_remote_assets and not rem_is_draft:
    rem_asset_state = "present"
else:
    rem_asset_state = "absent_or_pending"

prerelease_fix_required = bool(remote_verified and tag_tree_state != "mismatch" and rem_asset_state != "ci_failed" and rem_run_status != "failed" and rem_exists and (bool(rem_is_prerelease) != expected_prerelease))
exp_pre_str = "true" if expected_prerelease else "false"

def _sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fh:
        for chunk in iter(lambda: fh.read(1048576), b""):
            h.update(chunk)
    return h.hexdigest()

_SAFE_GH_ASSET_NAME_RE = re.compile(r"^[A-Za-z0-9](?:[A-Za-z0-9._+-]*[A-Za-z0-9])?$")

def _parse_checksum_manifest(path):
    if not os.path.lexists(path) or os.path.islink(path) or not _pp_lstat.S_ISREG(os.lstat(path).st_mode):
        return None
    pairs = []
    try:
        with open(path, "r", encoding="utf-8") as fh:
            for raw_ln in fh:
                ln = raw_ln.rstrip("\r\n")
                if not ln.strip():
                    continue
                m = re.match(r"^([0-9a-fA-F]{64}) [ *](.+)$", ln)
                if not m:
                    return None
                fn_entry = m.group(2)
                if (
                    not fn_entry
                    or fn_entry != fn_entry.strip()
                    or not _SAFE_GH_ASSET_NAME_RE.fullmatch(fn_entry)
                    or "#" in fn_entry
                    or "/" in fn_entry
                    or "\\" in fn_entry
                    or ".." in fn_entry
                    or any(ord(c) < 32 or ord(c) == 127 for c in fn_entry)
                ):
                    return None
                pairs.append((m.group(1).lower(), fn_entry))
    except Exception:
        return None
    return pairs

local_qa = []
local_dmg_stale = False
local_ledger_corrupt = False
dmg_p = os.path.join(qa_dir, "dmg-verified.json")
if os.path.lexists(dmg_p):
    if os.path.islink(dmg_p) or not _pp_lstat.S_ISREG(os.lstat(dmg_p).st_mode):
        local_ledger_corrupt = True
    else:
        try:
            dmeta = json.load(open(dmg_p, "r", encoding="utf-8"))
            if not isinstance(dmeta, dict) or not isinstance(dmeta.get("verified_sha"), str):
                local_ledger_corrupt = True
            elif dmeta.get("verified_sha") == head_sha:
                if "local_qa_artifacts" in dmeta:
                    if not isinstance(dmeta.get("local_qa_artifacts"), list) or any(not isinstance(x, dict) for x in dmeta["local_qa_artifacts"]):
                        local_ledger_corrupt = True
                    else:
                        local_qa = list(dmeta["local_qa_artifacts"])
                elif "artifacts" in dmeta:
                    if not isinstance(dmeta.get("artifacts"), list) or any(not isinstance(x, dict) for x in dmeta["artifacts"]):
                        local_ledger_corrupt = True
                    else:
                        local_qa = list(dmeta["artifacts"])
                elif dmeta.get("dmg_filename") and dmeta.get("sha256") and dmeta.get("artifact_role", "local_qa") == "local_qa":
                    local_qa = [dmeta]
            else:
                local_dmg_stale = True
        except Exception:
            local_ledger_corrupt = True

non_dmg_artifacts = []
non_dmg_stale = False
non_dmg_p = os.path.join(qa_dir, "LOCAL_DIST_ARTIFACTS.json")
if not local_dmg_stale and not local_ledger_corrupt and os.path.lexists(non_dmg_p):
    if os.path.islink(non_dmg_p) or not _pp_lstat.S_ISREG(os.lstat(non_dmg_p).st_mode):
        local_ledger_corrupt = True
    else:
        try:
            ndm = json.load(open(non_dmg_p, "r", encoding="utf-8"))
            if not isinstance(ndm, dict) or not isinstance(ndm.get("verified_sha"), str) or not isinstance(ndm.get("artifacts"), list) or any(not isinstance(x, dict) for x in ndm["artifacts"]):
                local_ledger_corrupt = True
            elif ndm.get("verified_sha") == head_sha:
                non_dmg_artifacts = list(ndm["artifacts"])
            else:
                non_dmg_stale = True
        except Exception:
            local_ledger_corrupt = True

local_dmg_unsigned = any((x.get("codesign") != "verified_strict" or x.get("mounted_ok") is not True) for x in local_qa)
local_integrity_ok = False
local_distributable = []
_reserved_manifests = {"sha256sums.txt", "sha256sums", "local_qa_sha256sums.txt", "remote_verified_sha256sums.txt"}
_blocked_apple_exts = (".dmg", ".app", ".pkg", ".mpkg")
if local_upload_allowed and not local_ledger_corrupt and not local_dmg_stale and not non_dmg_stale and (local_qa or non_dmg_artifacts) and not local_dmg_unsigned:
    sums_pairs = _parse_checksum_manifest(os.path.join(qa_dir, "SHA256SUMS.txt"))
    expected_pairs = []
    seen_fn = set()
    all_match = True
    for x in local_qa:
        ap = str(x.get("dmg_path", ""))
        rec_sha = str(x.get("sha256", "")).lower()
        fn = str(x.get("dmg_filename", ""))
        if (
            not ap
            or "#" in ap
            or os.path.islink(ap)
            or not os.path.isfile(ap)
            or len(rec_sha) != 64
            or any(c not in "0123456789abcdef" for c in rec_sha)
            or not fn
            or fn != fn.strip()
            or not _SAFE_GH_ASSET_NAME_RE.fullmatch(fn)
            or "#" in fn
            or fn.lower() in _reserved_manifests
            or "/" in fn
            or "\\" in fn
            or ".." in fn
            or any(ord(c) < 32 or ord(c) == 127 for c in fn)
            or os.path.basename(ap) != fn
            or fn in seen_fn
            or _sha256_file(ap).lower() != rec_sha
        ):
            all_match = False
            break
        seen_fn.add(fn)
        expected_pairs.append((rec_sha, fn))
    if all_match:
        for x in non_dmg_artifacts:
            ap = str(x.get("path", ""))
            rec_sha = str(x.get("sha256", "")).lower()
            fn = str(x.get("filename", ""))
            real_ap = os.path.realpath(ap) if ap else ""
            if (
                not ap
                or "#" in ap
                or os.path.islink(ap)
                or not os.path.isfile(ap)
                or len(rec_sha) != 64
                or any(c not in "0123456789abcdef" for c in rec_sha)
                or not fn
                or fn != fn.strip()
                or not _SAFE_GH_ASSET_NAME_RE.fullmatch(fn)
                or "#" in fn
                or fn.lower() in _reserved_manifests
                or "/" in fn
                or "\\" in fn
                or ".." in fn
                or any(ord(c) < 32 or ord(c) == 127 for c in fn)
                or os.path.basename(ap) != fn
                or fn in seen_fn
                or any(part.lower().endswith(_blocked_apple_exts) for p_chk in (ap, real_ap) for part in pathlib.PurePath(p_chk).parts)
                or _sha256_file(ap).lower() != rec_sha
            ):
                all_match = False
                break
            seen_fn.add(fn)
            expected_pairs.append((rec_sha, fn))
    has_deliverable_local = any(not _is_checksum_meta_asset(fn_chk) for _, fn_chk in expected_pairs)
    if all_match and expected_pairs and has_deliverable_local and sums_pairs is not None and sorted(sums_pairs) == sorted(expected_pairs):
        local_integrity_ok = True
        local_distributable = list(local_qa) + list(non_dmg_artifacts)

def _pp_compute_qa_seal(qd):
    import stat as _seal_stat
    h = hashlib.sha256()
    for fn in ("scope.json", "build.json", "matrix.json"):
        p = os.path.join(qd, fn)
        if os.path.lexists(p):
            if not _seal_stat.S_ISREG(os.lstat(p).st_mode):
                return None
            with open(p, "rb") as fh:
                h.update(fn.encode("utf-8") + b"\0" + fh.read() + b"\0")
    ev_d = os.path.join(qd, "evidence")
    if os.path.lexists(ev_d):
        if os.path.islink(ev_d) or not os.path.isdir(ev_d):
            return None
        for wroot, wdirs, wfiles in os.walk(ev_d, topdown=True, followlinks=False):
            wdirs.sort()
            for d in wdirs:
                if os.path.islink(os.path.join(wroot, d)):
                    return None
            rel_d = os.path.relpath(wroot, ev_d).replace("\\", "/")
            if rel_d != ".":
                h.update(b"evdir:" + rel_d.encode("utf-8") + b"\0")
            for fn in sorted(wfiles):
                ep = os.path.join(wroot, fn)
                if not _seal_stat.S_ISREG(os.lstat(ep).st_mode):
                    return None
                rel_ep = os.path.relpath(ep, ev_d).replace("\\", "/")
                with open(ep, "rb") as ef:
                    h.update(b"ev:" + rel_ep.encode("utf-8") + b"\0" + ef.read() + b"\0")
    dmg_p = os.path.join(qd, "dmg-verified.json")
    if os.path.lexists(dmg_p):
        if not _seal_stat.S_ISREG(os.lstat(dmg_p).st_mode):
            return None
        try:
            d_obj = json.load(open(dmg_p, "r", encoding="utf-8"))
            if not isinstance(d_obj, dict):
                return None
            if isinstance(d_obj.get("local_qa_artifacts"), list):
                lqa = d_obj["local_qa_artifacts"]
            elif isinstance(d_obj.get("artifacts"), list):
                lqa = d_obj["artifacts"]
            elif d_obj.get("artifact_role", "local_qa") == "local_qa" and d_obj.get("dmg_filename"):
                lqa = [d_obj]
            else:
                lqa = []
            pairs = sorted((str(x.get("dmg_filename", "")), str(x.get("sha256", "")).lower()) for x in lqa if isinstance(x, dict) and x.get("dmg_filename"))
            for dfn, dsh in pairs:
                h.update(b"dmg_qa:" + dfn.encode("utf-8") + b"\0" + dsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    nd_p = os.path.join(qd, "LOCAL_DIST_ARTIFACTS.json")
    if os.path.lexists(nd_p):
        if not _seal_stat.S_ISREG(os.lstat(nd_p).st_mode):
            return None
        try:
            n_obj = json.load(open(nd_p, "r", encoding="utf-8"))
            if not isinstance(n_obj, dict) or not isinstance(n_obj.get("artifacts"), list):
                return None
            npairs = sorted((str(x.get("filename", "")), str(x.get("sha256", "")).lower()) for x in n_obj["artifacts"] if isinstance(x, dict) and x.get("filename"))
            for nfn, nsh in npairs:
                h.update(b"nd_qa:" + nfn.encode("utf-8") + b"\0" + nsh.encode("utf-8") + b"\0")
        except Exception:
            return None
    return h.hexdigest()

import stat as _pp_stat
_ev_ver_f = os.path.join(qa_dir, "EVIDENCE_VERIFIED")
_ev_seal_f = os.path.join(qa_dir, "EVIDENCE_SEAL")
_qa_app_f = os.path.join(qa_dir, "QA_APPROVED")
_qa_seal_f = os.path.join(qa_dir, "QA_APPROVED_SEAL")
_pp_seal_now = _pp_compute_qa_seal(qa_dir)
def _pp_exact_tok(p, exp_s):
    if not exp_s or not os.path.lexists(p) or os.path.islink(p) or not _pp_stat.S_ISREG(os.lstat(p).st_mode):
        return False
    eb = exp_s.encode("utf-8")
    return open(p, "rb").read() in (eb, eb + b"\n")
qa_approved_ok = bool(
    _pp_seal_now is not None
    and _pp_exact_tok(_ev_ver_f, head_sha)
    and _pp_exact_tok(_ev_seal_f, _pp_seal_now)
    and _pp_exact_tok(_qa_app_f, head_sha)
    and _pp_exact_tok(_qa_seal_f, _pp_seal_now)
)

allow_asset_write = False
allow_supp_checksum = False
allow_asset_clobber = False
allow_local_publish = False
allow_qa_body = False
allow_text_or_draft = False

if tag_tree_state == "mismatch":
    dist_status = "blocked_tag_tree_mismatch"
    guidance = "本地标签 refs/tags/%s 指向的源码目录树与当前已验收 HEAD (%s) 不一致，严禁针对非当前候选树执行任何 Release 创建、上传或转正！" % (tag, head_sha[:7])
elif not remote_verified:
    dist_status = "blocked_remote_state_unverified"
    guidance = "无法确认远端 GitHub Release 或工作流状态（离线、gh 查询失败或快照自相矛盾，probe_status=%s），按安全默认禁止任何 Release 写入、草稿创建、上传或转正。" % probe_status
elif asset_publisher == "external-deploy":
    allow_text_or_draft = (not ci_creates) and (not rem_exists) and (rem_run_status not in ("pending", "failed"))
    if rem_asset_state == "present":
        dist_status = "distributed_by_external"
        guidance = "远端正式资产已由独立部署方发布；业务仓禁止上传、补传、覆盖或从本机改写正式资产，可按需只读复验。"
    else:
        dist_status = "pending_external_distribution"
        guidance = "待独立部署方完成签名公证与正式分发（业务仓对附件写操作恒为 0，禁止上传本地验收包、补传校验清单、覆盖资产、从本机转正或将 QA 报告写入公开正文）。"
elif asset_publisher == "ci-workflow":
    if rem_asset_state == "present":
        dist_status = "distributed_by_ci"
        guidance = "本仓 Tag CI 已挂载正式资产；禁止从本机补传本地校验清单或覆盖远端资产，可按需只读复验。"
    elif rem_asset_state == "ci_failed":
        dist_status = "ci_distribution_failed"
        guidance = "远端 Tag CI 构建或发布失败，待修复后重跑远端流水线；严禁回退上传本地未签名验收包。"
    else:
        dist_status = "pending_ci_distribution"
        guidance = "等待本仓 Tag CI 构建并发布正式资产；业务仓本机对附件写操作恒为 0。"
elif asset_publisher == "unspecified":
    allow_text_or_draft = (not ci_creates) and (not rem_exists) and (rem_run_status not in ("pending", "failed"))
    if has_remote_assets:
        dist_status = "remote_assets_present_readonly"
        guidance = "远端已存在资产且项目未显式授权本地分发；保持只读，禁止上传、补传或覆盖。"
    else:
        dist_status = "pending_distribution_policy_unspecified"
        guidance = "项目未显式声明资产发布方（安全默认禁用本地上传）；请通过 DEFAULT_RELEASE_ASSET_PUBLISHER 指定 external-deploy / ci-workflow / source-only / local-explicit。"
elif asset_publisher == "source-only":
    if has_remote_assets:
        dist_status = "blocked_source_only_has_remote_assets"
        guidance = "远端 Release 已挂载二进制或校验附件，禁止以 source-only 模式直接转正公开，请人工核对后处理。"
    elif ci_creates:
        if rem_run_status == "failed":
            dist_status = "ci_distribution_failed"
            guidance = "远端纯源码 Tag CI 发布工作流执行失败，请排查远端流水线后重试（本机不上传任何二进制附件）。"
        elif rem_run_status == "pending" or not rem_exists or rem_is_draft:
            dist_status = "pending_ci_source_only_release"
            guidance = "等待本仓 Tag CI 完成纯源码 Release 创建与公开；完成后重跑 publish-plan 校验预发布标记（本机不上传任何附件）。"
        else:
            dist_status = "ci_source_only_published"
            guidance = "纯源码 Release 已由本仓 Tag CI 正式公开；若 PRERELEASE_FIX_REQUIRED=true 请执行 gh release edit --prerelease=%s。" % exp_pre_str
    elif rem_run_status == "failed":
        dist_status = "blocked_remote_run_failed"
        guidance = "远端标签关联工作流执行失败，禁止自动继续公开 source-only Release；请先排查远端流水线状态。"
    elif rem_run_status == "pending":
        dist_status = "pending_remote_workflow"
        guidance = "远端标签关联工作流仍在运行中，暂缓公开 source-only Release，待流水线完成后重跑 publish-plan。"
    elif rem_exists and not rem_is_draft:
        dist_status = "source_only_already_published"
        guidance = "纯源码无附件 Release 已公开，无需重复创建（若 PRERELEASE_FIX_REQUIRED=true 请执行 gh release edit --prerelease=%s 并重跑 publish-plan 确认清零）。" % exp_pre_str
    else:
        allow_text_or_draft = not rem_exists
        allow_local_publish = True
        dist_status = "ready_for_source_only_release"
        if rem_exists and rem_is_draft:
            guidance = "纯源码/仅文本发布模式（远端已存在无附件草稿）：无需重复 gh release create，核对发布说明与预发布标记（--prerelease=%s）后执行 gh release edit --draft=false 公开（禁止上传二进制或贴 QA 报告）。" % exp_pre_str
        else:
            guidance = "纯源码/仅文本发布模式：允许使用仓库发布说明创建并公开无附件 Release（预发布标签须传 --prerelease，禁止上传二进制或把 QA 报告写入公开正文）。"
else:
    if ci_creates:
        dist_status = "ci_creates_release_no_local_upload"
        guidance = "仓库存在匹配当前版本标签的自动创建 Release Tag CI 工作流；避免本机抢跑建单或覆盖远端资产。"
    elif has_remote_assets and allow_clobber != "1":
        dist_status = "blocked_existing_remote_assets"
        guidance = "远端 Release 已存在正式资产，默认禁止 --clobber 覆盖（仅在人工明确确认并设置 ALLOW_LOCAL_ASSET_CLOBBER=1 时放行）。"
    elif rem_exists and not rem_is_draft and allow_clobber != "1":
        dist_status = "blocked_existing_published_release"
        guidance = "远端 Release 已处于公开非草稿状态，默认禁止向已公开 Release 事后补挂或改写二进制资产（防撞 GitHub Immutable Releases；仅在未开启不可变发布且人工确认设置 ALLOW_LOCAL_ASSET_CLOBBER=1 时放行）。"
    elif rem_run_status == "failed":
        dist_status = "blocked_remote_run_failed"
        guidance = "远端发布工作流执行失败，禁止自动回退至本机上传；请先排查远端构建状态。"
    elif rem_run_status == "pending":
        dist_status = "blocked_remote_run_pending"
        guidance = "远端标签关联工作流仍在执行中，禁止在本机抢跑上传或转正 Release；请待远端流水线结束后重跑 publish-plan。"
    elif local_ledger_corrupt:
        dist_status = "blocked_artifact_integrity_mismatch"
        guidance = "本地产物校验台账损坏或包含非法符号链接，禁止上传；请重跑 record-build 并重新执行 verify-dmg 或 verify-artifacts。"
    elif local_dmg_stale or non_dmg_stale:
        dist_status = "blocked_stale_dmg_verification"
        guidance = "本地产物校验清单对应的提交 SHA 已过期，禁止上传陈旧产物；请针对当前 HEAD 重跑 record-build 与产物校验。"
    elif not local_qa and not non_dmg_artifacts:
        dist_status = "blocked_missing_local_artifact_verification"
        guidance = "缺少当前 HEAD 的本地正式产物校验记录（macOS .dmg 请先跑 verify-dmg；非 DMG 产物请先跑 verify-artifacts），禁止本机上传二进制（无附件发布请改用 source-only）。"
    elif local_qa and local_dmg_unsigned:
        dist_status = "blocked_unsigned_local_artifact"
        guidance = "本地 .dmg 未通过实际挂载的 Apple Developer ID Application 严格签名校验，禁止直接对外分发；请先完成正式商业签名并重跑 verify-dmg，或改由独立部署仓/CI 分发。"
    elif not local_integrity_ok:
        dist_status = "blocked_artifact_integrity_mismatch"
        guidance = "本地产物文件缺失、路径含 '#' / 软链 / 类型违规（如经 LOCAL_DIST_ARTIFACTS.json 夹带 .dmg/.app/.pkg 或仅含校验元数据）、磁盘 SHA-256 与校验记录不一致或缺少匹配的 SHA256SUMS.txt，禁止上传；请重新执行 verify-dmg 或 verify-artifacts 校验当前产物。"
    else:
        allow_asset_write = True
        allow_supp_checksum = True
        allow_asset_clobber = (allow_clobber == "1")
        allow_local_publish = True
        allow_text_or_draft = not rem_exists
        dist_status = "ready_for_local_distribution"
        if not rem_exists:
            guidance = "项目已显式授权本地受控分发且本地产物磁盘摘要与签名核验一致：允许使用仓库发布说明建 --draft（预发布传 --prerelease，严禁贴 QA 报告），上传已验签产物与干净 SHA256SUMS.txt 后执行 gh release edit --draft=false 转正公开。"
        elif rem_is_draft:
            guidance = "项目已显式授权本地受控分发且远端已存在草稿 Release：跳过 gh release create，直接向现有草稿上传已验签产物与干净 SHA256SUMS.txt（若 PRERELEASE_FIX_REQUIRED=true 同步修正 --prerelease=%s），核实后执行 gh release edit --draft=false 转正公开。" % exp_pre_str
        else:
            guidance = "项目已显式授权本地受控分发且已显式开启 ALLOW_LOCAL_ASSET_CLOBBER=1：跳过建单与转正，直接向现有 Release 上传已验签产物与干净 SHA256SUMS.txt（若 PRERELEASE_FIX_REQUIRED=true 同步修正 --prerelease=%s）。" % exp_pre_str

if not qa_approved_ok:
    was_ready_to_act = bool(allow_asset_write or allow_local_publish or dist_status in ("ready_for_source_only_release", "ready_for_local_distribution"))
    allow_asset_write = False
    allow_supp_checksum = False
    allow_asset_clobber = False
    allow_local_publish = False
    allow_qa_body = False
    allow_text_or_draft = False
    if was_ready_to_act:
        dist_status = "blocked_missing_qa_approval"
        guidance = "当前 HEAD 尚未持有有效且未篡改的 QA_APPROVED + QA_APPROVED_SEAL 多模态实机准出印章（或验收后产物/证据已发生变更），禁止创建、上传或公开 GitHub Release；请先跑通 verify-evidence 与 judge。"

import time as _pp_time
_pp_tx = "%d.%d.%s" % (os.getpid(), _pp_time.time_ns(), os.urandom(4).hex())
plan = {
    "tag": tag,
    "verified_sha": head_sha,
    "qa_approved_fresh": qa_approved_ok,
    "ci_creates_release": ci_creates,
    "asset_publisher": asset_publisher,
    "asset_publisher_source": pub_source,
    "local_asset_upload_allowed": local_upload_allowed,
    "is_prerelease_tag": is_prerelease_tag,
    "expected_prerelease": expected_prerelease,
    "remote_probe_status": probe_status,
    "remote_run_status": rem_run_status,
    "remote_release_exists": rem_exists,
    "remote_release_is_draft": rem_is_draft,
    "remote_release_is_prerelease": rem_is_prerelease,
    "prerelease_fix_required": prerelease_fix_required,
    "remote_asset_count": len(rem_assets),
    "remote_asset_state": rem_asset_state,
    "local_dmg_unsigned_or_adhoc": local_dmg_unsigned,
    "local_distributable_count": len(local_distributable),
    "allow_asset_write": allow_asset_write,
    "allow_supplemental_checksum_upload": allow_supp_checksum,
    "allow_asset_clobber": allow_asset_clobber,
    "allow_local_publish_release": allow_local_publish,
    "allow_qa_report_in_release_body": allow_qa_body,
    "allow_text_only_release_or_draft": allow_text_or_draft,
    "distribution_status": dist_status,
    "publish_guidance": guidance,
}
plan_out_p = os.path.join(qa_dir, "publish-plan.json")
plan_tmp_p = "%s.tmp.%s" % (plan_out_p, _pp_tx)
with open(plan_tmp_p, "w", encoding="utf-8") as pfh:
    json.dump(plan, pfh, indent=2, ensure_ascii=False)
os.replace(plan_tmp_p, plan_out_p)

def _b(v):
    return "true" if v else "false"

print("TAG=%s" % tag)
print("QA_APPROVED_FRESH=%s" % _b(qa_approved_ok))
print("CI_CREATES_RELEASE=%s" % _b(ci_creates))
print("ASSET_PUBLISHER=%s" % asset_publisher)
print("ASSET_PUBLISHER_SOURCE=%s" % pub_source)
print("LOCAL_ASSET_UPLOAD_ALLOWED=%s" % _b(local_upload_allowed))
print("IS_PRERELEASE_TAG=%s" % _b(is_prerelease_tag))
print("EXPECTED_PRERELEASE=%s" % _b(expected_prerelease))
print("REMOTE_PROBE_STATUS=%s" % probe_status)
print("REMOTE_RELEASE_EXISTS=%s" % _b(rem_exists))
print("REMOTE_RELEASE_IS_DRAFT=%s" % _b(rem_is_draft))
print("REMOTE_RELEASE_IS_PRERELEASE=%s" % _b(rem_is_prerelease))
print("PRERELEASE_FIX_REQUIRED=%s" % _b(prerelease_fix_required))
print("REMOTE_ASSET_COUNT=%d" % len(rem_assets))
print("REMOTE_ASSET_STATE=%s" % rem_asset_state)
print("LOCAL_DMG_UNSIGNED_OR_ADHOC=%s" % _b(local_dmg_unsigned))
print("LOCAL_DISTRIBUTABLE_COUNT=%d" % len(local_distributable))
print("ALLOW_ASSET_WRITE=%s" % _b(allow_asset_write))
print("ALLOW_SUPPLEMENTAL_CHECKSUM_UPLOAD=%s" % _b(allow_supp_checksum))
print("ALLOW_ASSET_CLOBBER=%s" % _b(allow_asset_clobber))
print("ALLOW_LOCAL_PUBLISH_RELEASE=%s" % _b(allow_local_publish))
print("ALLOW_QA_REPORT_IN_RELEASE_BODY=%s" % _b(allow_qa_body))
print("ALLOW_TEXT_ONLY_RELEASE_OR_DRAFT=%s" % _b(allow_text_or_draft))
print("DISTRIBUTION_STATUS=%s" % dist_status)
print("PUBLISH_GUIDANCE=%s" % guidance)
PY
    cleanup_plan_tmp
    trap - EXIT
    ;;

  status)
    TAG="${2:?用法: scripts/release-preflight.sh status <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    ensure_safe_state_path "${QA_DIR}/qa-state.env"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_VERIFIED"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_SEAL"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED_SEAL"
    HEAD_NOW="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "发版标签: ${TAG} | 当前分支: $(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached) | HEAD: ${HEAD_NOW:0:7} | ASSET_PUBLISHER_CFG: ${RELEASE_ASSET_PUBLISHER:-${DEFAULT_RELEASE_ASSET_PUBLISHER:-default_fail_closed}}"
    [[ -f "${QA_DIR}/qa-state.env" ]] && cat "${QA_DIR}/qa-state.env" || echo "QA_ROUND=0"
    ensure_safe_state_path "${QA_DIR}/publish-plan.json"
    if qa_approved_is_fresh "$QA_DIR" "$HEAD_NOW"; then
      echo "RELEASE_QA_STATUS=APPROVED (${HEAD_NOW:0:7})"
    else
      rm -f "${QA_DIR}/publish-plan.json"
      echo "RELEASE_QA_STATUS=PENDING"
    fi
    ;;

  reset)
    TAG="${2:?用法: scripts/release-preflight.sh reset <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    rm -rf "$QA_DIR"
    if [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && command -v gh >/dev/null 2>&1; then
      FREEZE_ERR_TMP="$(mktemp /tmp/rel-freeze-err.XXXXXX)"
      if CUR_FREEZE_VAR="$(gh variable get RELEASE_FREEZE_TAG 2>"$FREEZE_ERR_TMP")"; then
        rm -f "$FREEZE_ERR_TMP" >/dev/null 2>&1 || true
        if [[ "$CUR_FREEZE_VAR" == "$TAG" ]]; then
          if gh variable delete RELEASE_FREEZE_TAG >/dev/null 2>&1; then
            echo "已同步解除远端主干封版软锁 (RELEASE_FREEZE_TAG=${TAG})。"
          else
            echo "WARNING: 未能自动删除远端主干封版软锁 RELEASE_FREEZE_TAG=${TAG}（请检查网络或 gh 权限后手动执行: gh variable delete RELEASE_FREEZE_TAG）。" >&2
          fi
        fi
      else
        if ! grep -Eqi "not found|HTTP 404|no variable" "$FREEZE_ERR_TMP" 2>/dev/null; then
          echo "WARNING: 查询远端主干封版软锁 RELEASE_FREEZE_TAG 失败（$(sed -n '1p' "$FREEZE_ERR_TMP" | cut -c1-160)）；若曾启用 --freeze-main 请人工核查: gh variable get RELEASE_FREEZE_TAG" >&2
        fi
        rm -f "$FREEZE_ERR_TMP" >/dev/null 2>&1 || true
      fi
    fi
    echo "已重置 ${TAG} 的本地发版预检与实机验收状态。"
    ;;

  *)
    echo "用法: scripts/release-preflight.sh {init-matrix <vX.Y.Z> [--base-tag <vA.B.C>] [--full-since-stable] [--default-base] [--allow-historical-sha] | sync-version <vX.Y.Z> | record-build <vX.Y.Z> [cmd] | verify-dmg <vX.Y.Z> <dmg> [fallback.app] [--remote-official] | verify-artifacts <vX.Y.Z> <file...> | verify-evidence <vX.Y.Z> | judge <vX.Y.Z> | publish-plan <vX.Y.Z> [--remote-release-json <file>] [--remote-run-status <status>] [--offline] | status <vX.Y.Z> | reset <vX.Y.Z>}"
    exit 1
    ;;
esac
