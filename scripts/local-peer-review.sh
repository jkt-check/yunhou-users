#!/usr/bin/env bash
set -euo pipefail

# scripts/local-peer-review.sh — 左移分层契约深审与本地无状态封账单调收敛评审引擎 (v3.4)
# 退出码契约:
#   0  评审通过 (VERDICT: APPROVED)
#   1  存在可自动收敛的 P0/P1 待修项 (R1->R2 或收敛态 R2->R3，严禁停机请示人类) 或前置参数/预检校验未通过
#   2  未找到可用评审 CLI（或 cross 模式下无合规异构 CLI）
#   3  评审 CLI 调用异常/限流/未输出有效 VERDICT 标记（不扣减封账轮次，可直接重试）
#   42 触发硬熔断（R2 发散/纯申诉驳回/架构契约冲突/R3 收口未过，或评审子进程违反只读红线擅自修改工作区/.wt-meta），立即停机交人类拍板

CALLER_PWD="${LPR_ORIG_CALLER_PWD:-$PWD}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_SELF="${SCRIPT_DIR}/$(basename "${BASH_SOURCE[0]}")"
if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  REPO_ROOT="$(git rev-parse --show-toplevel)"
else
  REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel)"
fi
cd "$REPO_ROOT"

# 补齐 macOS / Linux 桌面端从 GUI 启动时常缺失的用户级 CLI 路径（置于现有 PATH 末尾，不覆盖显式优先级）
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

ensure_safe_state_dir() {
  local sd="$1"
  local allow_leaf="${2:-}"
  ensure_safe_state_path "$sd"
  if [[ -d "$sd" ]]; then
    local sym_hit
    if [[ -n "$allow_leaf" ]]; then
      sym_hit="$(find "$sd" -type l ! -name "$allow_leaf" -print -quit 2>/dev/null || true)"
    else
      sym_hit="$(find "$sd" -type l -print -quit 2>/dev/null || true)"
    fi
    if [[ -n "$sym_hit" ]]; then
      echo "ERROR: 拒绝访问包含符号链接的状态目录: ${sd} (发现软链接条目: ${sym_hit})" >&2
      exit 1
    fi
  fi
}

CURRENT_BRANCH="$(git symbolic-ref --quiet --short HEAD 2>/dev/null || git rev-parse --abbrev-ref HEAD 2>/dev/null || echo detached)"
FMT_STR='%s'
BRANCH_SLUG="$(printf "$FMT_STR" "$CURRENT_BRANCH" | tr '/:@ ' '----')"
STATE_DIR="${REPO_ROOT}/.wt-meta/peer-review/${BRANCH_SLUG}"
SPEC_STATE_ROOT="${REPO_ROOT}/.wt-meta/peer-review/_specs"
if [[ "${1:-help}" == "status" ]]; then
  ensure_safe_state_dir "$STATE_DIR" "plan-state.json"
else
  ensure_safe_state_dir "$STATE_DIR"
fi
ensure_safe_state_dir "$SPEC_STATE_ROOT"
mkdir -p "$STATE_DIR"

# Initializer Agent 在阶段 1 将下方替换为实测命令（DEFAULT_PEER_CMD 留空则走运行时 self/cross 与三档 effort 动态路由）
DEFAULT_VERIFY_CMD="go vet ./internal/... ./cmd/... && go build ./... && go test -run='^\$' ./tests/e2e/... ./tests/integration/... && go test -race -p 1 ./internal/... ./cmd/..."
DEFAULT_PEER_CMD=""
VERIFY_CMD="${LOCAL_VERIFY_CMD:-$DEFAULT_VERIFY_CMD}"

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
  echo "HEAD~1"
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

# 安全加载 4 层评审配置（零 eval 注入风险；优先级: 进程环境变量 > 当前工作树 .wt-meta/reviewer.env > 主工作树 .wt-meta/reviewer.env > ${XDG_CONFIG_HOME:-$HOME/.config}/yh-workflow/reviewer.env）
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
      echo "ERROR: PEER_REVIEW_MODE='${raw_mode}' 已明确禁用！为确保工程闭环质量，不支持关闭评审（off），仅支持 'self'（默认，同端无状态独立自审）与 'cross'（跨家族异构交叉评审）。" >&2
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
      echo "ERROR: ${var_name}='${var_val}' 不受支持！可用评审 CLI 仅限: agy / claude / codex / opencode。" >&2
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
    echo "ERROR: 未在 PATH 中找到任何可用评审 CLI（支持: agy / claude / codex / opencode）！请至少安装其中一个客户端或显式设置 PEER_REVIEW_CMD。" >&2
    return 2
  fi

  # mode == "cross"（严格跨模型家族异构交叉评审: Generator != Reviewer）
  host_vendor="$(detect_host_vendor_family "$host_gen")"
  local layered_agent=""
  layered_agent="$(resolve_layered_nonempty_key "PEER_AGENT")"
  if [[ "$host_gen" == "unknown" ]] && [[ -z "$layered_agent" ]]; then
    [[ "$non_fatal" == "1" ]] && { echo "unknown-host-require-PEER_AGENT"; return 0; }
    echo "ERROR: PEER_REVIEW_MODE=cross 要求异构交叉评审 (Generator != Reviewer)，但当前终端未暴露宿主环境变量 (host=unknown)，无法自动证明异构性！请显式设置异构的 PEER_AGENT / PEER_REVIEW_CMD（或 GENERATOR_FAMILY），或切换为 PEER_REVIEW_MODE=self。" >&2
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
    echo "ERROR: PEER_REVIEW_MODE=cross 要求异构交叉评审 (Generator != Reviewer)，但首选 CLI '${pref}' 与当前编码宿主 (${host_gen}) 同源！请改配异构 CLI 或切换为 PEER_REVIEW_MODE=self。" >&2
    return 2
  fi

  if [[ -n "$pref" ]]; then
    cand_vendor="$(resolve_cli_vendor_family "$pref" "$profile")"
    cand_mdl="$(resolve_model_for_cli "$pref" "$profile")"
    if [[ "$host_vendor" != "unknown" ]] && [[ "$cand_vendor" != "unknown" ]] && [[ "$host_vendor" == "$cand_vendor" ]]; then
      [[ "$non_fatal" == "1" ]] && { echo "conflict-same-vendor-family(${pref}:${cand_vendor})"; return 0; }
      echo "ERROR: PEER_REVIEW_MODE=cross 要求跨模型家族异构评审，但 ${pref} 当前模型 (${cand_mdl:-cli-default}, family=${cand_vendor}) 与宿主 (${host_gen}, family=${host_vendor}) 同属一个模型家族！" >&2
      return 2
    fi
    if command -v "$pref" >/dev/null 2>&1; then
      echo "$pref"
      return 0
    elif [[ "$strict" == "1" ]] || [[ "$host_gen" == "unknown" ]] || [[ "$host_vendor" == "unknown" ]]; then
      [[ "$non_fatal" == "1" ]] && { echo "none-in-PATH"; return 0; }
      echo "ERROR: 指定的异构评审 CLI '${pref}' 未在 PATH 中安装（PEER_STRICT=${strict}, host=${host_gen}），禁止回退至未经异构证明的 CLI！" >&2
      return 2
    else
      [[ "$non_fatal" != "1" ]] && echo "WARNING: 首选异构评审 CLI '${pref}' 未安装，按 PEER_FALLBACK_ORDER 继续寻找异构引擎..." >&2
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
  echo "ERROR: PEER_REVIEW_MODE=cross 下未找到与当前宿主 (${host_gen}, family=${host_vendor}) 跨模型家族异构的已安装评审 CLI！请安装/配置另一家族模型或切换为 PEER_REVIEW_MODE=self。" >&2
  return 2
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
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-agy-err.XXXXXX")"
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
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-claude-err.XXXXXX")"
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
  err_tmp="$(mktemp "${TMPDIR:-/tmp}/yh-codex-err.XXXXXX")"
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

invoke_cli_family() {
  local family="$1"
  local prompt_file="$2"
  local resolved_model="${3:-}"
  local mapped_effort="${4:-high}"
  local help_out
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
        agy_print_arg="$(cat "$prompt_file")"
      else
        agy_print_arg="你是独立无状态只读评审员（严禁修改任何文件）。请使用只读文件工具完整读取本地评审输入文件 ${prompt_file} 的全部内容（含文件末尾格式要求，严禁遗漏），严格按其中的评审红线完成审查，并在最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED。"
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
      [[ "$help_out" == *"--allowedTools"* ]] && claude_args+=(--allowedTools "Read,Glob,Grep")
      [[ "$help_out" == *"--disallowedTools"* ]] && claude_args+=(--disallowedTools "Bash,Edit,Write,NotebookEdit,WebFetch")
      local claude_eff=""
      [[ -n "$mapped_effort" && "$help_out" == *"--effort"* ]] && claude_eff="$mapped_effort"
      run_claude_with_effort_guard "$claude_eff" "$prompt_file" "请严格按标准输入中的评审规范与 Diff 执行独立无状态只读代码审查，最后一行单独输出 VERDICT。" "${claude_args[@]}"
      ;;
    codex)
      local -a codex_args=(--ephemeral --sandbox read-only)
      [[ -n "$resolved_model" ]] && codex_args+=(-m "$resolved_model")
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
      opencode run "${oc_args[@]}" "请严格读取附件中的评审指令与 Diff 执行独立无状态只读审查，最后一行单独输出 VERDICT: APPROVED 或 VERDICT: CHANGES_REQUESTED" --file "$prompt_file" </dev/null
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

run_peer_llm() {
  local prompt_file="$1"
  local output_file="$2"
  local profile="${3:-STANDARD}"
  validate_reviewer_settings || exit 1
  local mode host_gen raw_effort res_model res_effort eff_banner chosen_cli pre_fp post_fp
  local active_cmd="${PEER_REVIEW_CMD:-$DEFAULT_PEER_CMD}"
  local cli_rc=0 sel_rc=0
  local run_out=""
  mode="$(resolve_peer_review_mode)"
  host_gen="$(detect_host_generator)"
  raw_effort="$(resolve_profile_raw_effort "$profile")"
  rm -f "$output_file"
  run_out="$(mktemp "${TMPDIR:-/tmp}/lpr-run-out.XXXXXX")"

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
        echo "ERROR: PEER_REVIEW_MODE=cross 要求跨模型家族异构交叉评审，但 PEER_REVIEW_CMD (${active_cmd}) 与当前编码宿主 (${host_gen}, family=${host_vendor}) 同源！" >&2
        exit 2
      fi
      echo "[Peer Review] DEFAULT_PEER_CMD (${cmd_head}) 与当前编码宿主 (${host_gen}) 同源，自动切换至 cross 异构路由..." >&2
    elif [[ "$mode" == "cross" ]] && [[ -z "${PEER_REVIEW_CMD:-}" ]] && { [[ "$host_gen" == "unknown" ]] || [[ "$host_vendor" == "unknown" ]] || [[ -z "$cmd_vendor" ]] || [[ "$cmd_vendor" == "unknown" ]]; }; then
      echo "[Peer Review] 跳过未经跨家族异构证明的 DEFAULT_PEER_CMD (${cmd_head})，转交 cross 严格校验..." >&2
    else
      pre_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
      if is_supported_peer_cli "$active_cmd"; then
        if ! command -v "$active_cmd" >/dev/null 2>&1; then
          echo "ERROR: 指定的评审 CLI (${active_cmd}) 未在 PATH 中安装！" >&2
          exit 2
        fi
        res_model="$(resolve_model_for_cli "$active_cmd" "$profile")"
        res_effort="$(map_effort_for_cli "$active_cmd" "$raw_effort")"
        eff_banner="$(format_effective_effort_for_banner "$active_cmd" "$res_model" "$res_effort")"
        echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=${active_cmd} | profile=${profile} | model=${res_model:-cli-default} | effort=${eff_banner}" >&2
        (
          exec 9>&-
          invoke_cli_family "$active_cmd" "$prompt_file" "$res_model" "$res_effort"
        ) | (
          exec 9>&-
          tee "$run_out"
        ) || cli_rc=$?
      else
        echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=custom-cmd | profile=${profile} | model=${PEER_MODEL:-custom} | effort=${raw_effort}" >&2
        (
          exec 9>&-
          eval "$active_cmd"
        ) < "$prompt_file" | (
          exec 9>&-
          tee "$run_out"
        ) || cli_rc=$?
      fi
      post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$run_out" "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
      if [[ "$pre_fp" != "$post_fp" ]]; then
        rm -f "$run_out" "$output_file"
        echo "ERROR [硬熔断 exit=42]: 只读评审红线违规！评审子进程擅自修改了工作区文件、未跟踪文件或评审印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
        GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
        exit 42
      fi
      mv -f "$run_out" "$output_file"
      if (( cli_rc != 0 )); then
        echo "ERROR: 评审 CLI 进程异常退出 (exit=${cli_rc}，可能遭遇 API 限流、网络中断或登录态过期，输出见 ${output_file})。本轮不计入封账轮次，修复后可直接重跑！" >&2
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
  (
    exec 9>&-
    invoke_cli_family "$chosen_cli" "$prompt_file" "$res_model" "$res_effort"
  ) | (
    exec 9>&-
    tee "$run_out"
  ) || cli_rc=$?
  post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$run_out" "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
  if [[ "$pre_fp" != "$post_fp" ]]; then
    rm -f "$run_out" "$output_file"
    echo "ERROR [硬熔断 exit=42]: 只读评审红线违规！评审子进程 (${chosen_cli}) 擅自修改了工作区文件、未跟踪文件或评审印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
    GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
    exit 42
  fi
  mv -f "$run_out" "$output_file"
  if (( cli_rc != 0 )); then
    echo "ERROR: 评审 CLI (${chosen_cli}) 进程异常退出 (exit=${cli_rc}，可能遭遇 API 限流、网络中断或登录态过期，输出见 ${output_file})。本轮不计入封账轮次，修复后可直接重跑！" >&2
    exit 3
  fi
  return 0
}

resolve_input_file() {
  local raw="$1"
  if [[ -f "$raw" ]]; then
    echo "$raw"
  elif [[ -f "${CALLER_PWD}/${raw}" ]]; then
    echo "${CALLER_PWD}/${raw}"
  else
    return 1
  fi
}

REPO_ROOT_REAL="$(cd "$REPO_ROOT" && pwd -P)"

file_sha256() {
  local f="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$f" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$f" | awk '{print $1}'
  else
    perl -MDigest::SHA=sha256_hex -e 'open(my $fh,"<:raw",$ARGV[0]) or die; local $/; print sha256_hex(<$fh>), "\n";' "$f"
  fi
}

to_repo_rel_path() {
  local target="$1"
  [[ -e "$target" ]] || return 1
  [[ ! -L "$target" ]] || return 1
  local dir base abs_dir full
  dir="$(dirname "$target")"
  base="$(basename "$target")"
  abs_dir="$(cd "$dir" 2>/dev/null && pwd -P)" || return 1
  full="${abs_dir}/${base}"
  if [[ "$full" == "${REPO_ROOT_REAL}/"* ]]; then
    printf '%s\n' "${full#${REPO_ROOT_REAL}/}"
    return 0
  fi
  return 1
}

spec_state_dir_for() {
  local rel="$1"
  local slug
  slug="$(printf "$FMT_STR" "$rel" | tr '/:@ ' '----')"
  printf '%s\n' "${SPEC_STATE_ROOT}/spec-${slug}"
}

spec_rebuttal_cksum() {
  local sdir="$1"
  if [[ -f "${sdir}/rebuttal.md" ]] && [[ -s "${sdir}/rebuttal.md" ]]; then
    cksum < "${sdir}/rebuttal.md" | awk '{print $1 ":" $2}'
  else
    echo ""
  fi
}

spec_decision_cksum() {
  local sdir="$1"
  local dfile="${sdir}/human-decisions.md"
  if [[ -e "$dfile" || -L "$dfile" ]]; then
    ensure_safe_state_path "$dfile"
  fi
  if [[ -f "$dfile" ]] && [[ -s "$dfile" ]]; then
    file_sha256 "$dfile"
  else
    echo ""
  fi
}

is_secret_or_noisy_path() {
  local rel="$1"
  case "$rel" in
    ""|*..*|.git/*|.wt-meta/*|node_modules/*|target/*|dist/*|build/*|.next/*)
      return 0 ;;
    .env|.env.*|*/.env|*/.env.*|.npmrc|*/.npmrc|.pypirc|*/.pypirc|.netrc|*/.netrc)
      return 0 ;;
    *.pem|*.key|*.p12|*.pfx|*.jks|*.keystore|*.kdbx|*.mobileprovision|id_rsa*|*/id_rsa*|id_ed25519*|*/id_ed25519*|*.lock|*.lockb)
      return 0 ;;
    *secret*|*Secret*|*SECRET*|*credential*|*Credential*|*CREDENTIAL*)
      return 0 ;;
  esac
  return 1
}

append_safe_repo_context_files() {
  local out_file="$1"
  local primary_file="${2:-}"
  shift 2 || true
  local -a candidates=()
  local arg tok rel full
  if [[ -f "${REPO_ROOT}/docs/PROJECT_CONTEXT.md" ]] && [[ ! -L "${REPO_ROOT}/docs/PROJECT_CONTEXT.md" ]]; then
    candidates+=("docs/PROJECT_CONTEXT.md")
  fi
  for arg in "$@"; do
    [[ -z "$arg" ]] && continue
    if full="$(resolve_input_file "$arg" 2>/dev/null)" && rel="$(to_repo_rel_path "$full" 2>/dev/null)"; then
      candidates+=("$rel")
    fi
  done
  if [[ -n "$primary_file" ]] && [[ -f "$primary_file" ]]; then
    while IFS= read -r tok; do
      [[ -z "$tok" ]] && continue
      if [[ -f "${REPO_ROOT}/${tok}" ]] && rel="$(to_repo_rel_path "${REPO_ROOT}/${tok}" 2>/dev/null)"; then
        candidates+=("$rel")
      fi
    done < <(awk '
      {
        line = $0
        while (match(line, /\140[^\140]+\140/)) {
          tok = substr(line, RSTART + 1, RLENGTH - 2)
          line = substr(line, RSTART + RLENGTH)
          sub(/:[0-9]+(-[0-9]+)?$/, "", tok)
          sub(/#L[0-9]+.*$/, "", tok)
          gsub(/^[ \t]+|[ \t]+$/, "", tok)
          sub(/^\.\//, "", tok)
          sub(/^\//, "", tok)
          if (tok ~ /^[A-Za-z0-9_.-]+(\/[A-Za-z0-9_.-]+)+$/ && tok !~ /\.\./) {
            print tok
          }
        }
      }
    ' "$primary_file")
  fi

  local primary_rel=""
  if [[ -n "$primary_file" ]]; then
    primary_rel="$(to_repo_rel_path "$primary_file" 2>/dev/null || true)"
  fi
  local seen_list=""
  local attached_cnt=0
  for rel in "${candidates[@]+"${candidates[@]}"}"; do
    [[ -z "$rel" ]] && continue
    [[ "$rel" == "$primary_rel" ]] && continue
    case $'\n'"$seen_list"$'\n' in
      *$'\n'"$rel"$'\n'*) continue ;;
    esac
    seen_list="${seen_list}"$'\n'"${rel}"
    is_secret_or_noisy_path "$rel" && continue
    full="${REPO_ROOT}/${rel}"
    [[ -f "$full" ]] && [[ ! -L "$full" ]] || continue
    if [[ "$rel" != "docs/PROJECT_CONTEXT.md" ]]; then
      git ls-files --error-unmatch "$rel" >/dev/null 2>&1 || continue
    fi
    perl -ne 'exit 1 if /\x00/' "$full" 2>/dev/null || continue
    local max_lines=300
    [[ "$rel" == "docs/PROJECT_CONTEXT.md" ]] && max_lines=400
    local total_lines
    total_lines="$(wc -l < "$full" | awk '{print $1}')"
    printf '\n--- 存量仓库上下文: %s (共 %s 行，截取前 %s 行) ---\n' "$rel" "$total_lines" "$max_lines" >> "$out_file"
    head -n "$max_lines" "$full" >> "$out_file"
    if (( total_lines > max_lines )); then
      printf '\n... [%s 其余 %d 行已省略] ...\n' "$rel" "$(( total_lines - max_lines ))" >> "$out_file"
    fi
    attached_cnt=$(( attached_cnt + 1 ))
    if (( attached_cnt >= 9 )); then
      break
    fi
  done
  if (( attached_cnt == 0 )); then
    printf '\n（未检出额外的存量架构或接口上下文文件）\n' >> "$out_file"
  fi
}

list_hit_contract_paths() {
  local base_sha="$1"
  local head_sha="$2"
  local custom_bounds=""
  if [[ -f "${REPO_ROOT}/.contract-paths" ]] && [[ ! -L "${REPO_ROOT}/.contract-paths" ]]; then
    custom_bounds="$(awk '
      {
        gsub(/\r$/, "")
        sub(/[ \t]*#.*$/, "")
        gsub(/^[ \t]+|[ \t]+$/, "")
        sub(/^[-*][ \t]+/, "")
        gsub(/^\140|\140$/, "")
        gsub(/^[ \t]+|[ \t]+$/, "")
        gsub(/\\/, "/")
        sub(/^\.\//, "")
        sub(/^\//, "")
        sub(/\/\*\*?$/, "/")
      }
      $0 != "" && $0 != "." && $0 !~ /^\*+\/?$/ { print }
    ' "${REPO_ROOT}/.contract-paths")"
  fi

  while IFS= read -r file; do
    [[ -z "$file" ]] && continue
    if awk -v p="$file" 'BEGIN {
      if (p ~ /(^|\/)docs\// || p ~ /\.md$/) exit 1
      if (p ~ /(^|\/)(tests?|__tests__|e2e|testdata)\// ||
          p ~ /(^|\/)test_[^\/]+\.py$/ ||
          p ~ /_test\.(go|py|rs)$/ ||
          p ~ /\.(test|spec)\.[A-Za-z0-9]+$/ ||
          p ~ /Tests?\.(java|kt|cs)$/) exit 1
      if (p ~ /(^|\/)migrations\// ||
          p ~ /(^|\/)alembic\/versions\// ||
          p ~ /(^|\/)schema\.prisma$/ ||
          p ~ /(^|\/)schema\.sql$/ ||
          p ~ /(^|\/)drizzle\/.*schema\.(ts|js)$/ ||
          p ~ /(^|\/)(db|database|sql)\/schema\.(sql|rb|ts|go|rs)$/ ||
          p ~ /\.proto$/ || p ~ /(^|\/)proto\// ||
          p ~ /\.(graphql|gql)$/ ||
          p ~ /(^|\/)(openapi|swagger)\.(ya?ml|json)$/ || p ~ /(^|\/)openapi\// ||
          p ~ /(^|\/)(contracts|api-contracts|shared-types|ipc-contracts)\// ||
          p ~ /(^|\/)src-tauri\/(capabilities|permissions)\//) exit 0
      exit 1
    }'; then
      printf '%s\n' "$file"
      continue
    fi
    if [[ -n "$custom_bounds" ]]; then
      if awk -v p="$file" 'BEGIN {
        if (p ~ /(^|\/)docs\// || p ~ /\.md$/) exit 1
        if (p ~ /(^|\/)(tests?|__tests__|e2e|testdata)\// ||
            p ~ /(^|\/)test_[^\/]+\.py$/ ||
            p ~ /_test\.(go|py|rs)$/ ||
            p ~ /\.(test|spec)\.[A-Za-z0-9]+$/ ||
            p ~ /Tests?\.(java|kt|cs)$/) exit 1
        exit 0
      }'; then
        while IFS= read -r cbound; do
          [[ -z "$cbound" ]] && continue
          local norm_cdir="${cbound%/}/"
          if [[ "$file" == "$cbound" ]] || [[ "$file" == "$norm_cdir"* ]]; then
            printf '%s\n' "$file"
            break
          fi
        done <<< "$custom_bounds"
      fi
    fi
  done < <(git -c core.quotepath=false diff --no-renames --name-only "$base_sha" "$head_sha")
}

require_approved_specs_before_code_r1() {
  local base_sha="$1"
  local head_sha="$2"
  local senv sdir cur_hash stamp_hash
  ensure_safe_state_dir "$SPEC_STATE_ROOT"
  for senv in "${SPEC_STATE_ROOT}"/spec-*/spec-state.env; do
    [[ -e "$senv" || -L "$senv" ]] || continue
    ensure_safe_state_path "$senv"
    [[ -f "$senv" ]] || continue
    sdir="$(dirname "$senv")"
    (
      safe_source_state_file "$senv"
      if [[ -z "${SPEC_REL_PATH:-}" ]] || [[ ! -f "${REPO_ROOT}/${SPEC_REL_PATH}" ]]; then
        exit 0
      fi
      cur_hash="$(file_sha256 "${REPO_ROOT}/${SPEC_REL_PATH}")"
      spec_relevant=0
      if [[ "$cur_hash" == "${SPEC_LAST_SHA256:-}" ]] || [[ "$cur_hash" == "${SPEC_R1_SHA256:-}" ]]; then
        spec_relevant=1
      elif ! git -c core.quotepath=false diff --quiet "$base_sha" "$head_sha" -- "$SPEC_REL_PATH" 2>/dev/null; then
        spec_relevant=1
      fi
      if (( spec_relevant == 1 )); then
        if [[ "${SPEC_HALTED_42:-0}" == "1" ]]; then
          echo "ERROR [前置契约蓝图处于硬熔断锁定态]: '${SPEC_REL_PATH}' 在契约蓝图深审中触发硬熔断（详见 ${SPEC_LAST_VERDICT_FILE:-${sdir}/spec-r2-verdict.md}）！请立即停机交人类架构师裁决。" >&2
          exit 42
        fi
        if [[ ! -f "${sdir}/SPEC_APPROVED" ]]; then
          echo "ERROR [前置契约蓝图尚未封账获批]: 检测到契约蓝图 '${SPEC_REL_PATH}' 仍在契约深审核销中，尚未拿到 SPEC_APPROVED 印章！" >&2
          echo "地基未稳严禁进入代码 r1 评审！请先完成蓝图封账核销: scripts/local-peer-review.sh ${SPEC_NEXT_CMD:-contract-spec-r2} ${SPEC_REL_PATH}" >&2
          exit 1
        fi
      fi
    ) || exit $?
  done

  while IFS= read -r dfile; do
    [[ -z "$dfile" ]] && continue
    case "$dfile" in
      docs/specs/*/*.md|docs/specs/*.md)
        [[ -f "${REPO_ROOT}/${dfile}" ]] || continue
        sdir="$(spec_state_dir_for "$dfile")"
        ensure_safe_state_dir "$sdir"
        ensure_safe_state_path "${sdir}/SPEC_APPROVED"
        cur_hash="$(file_sha256 "${REPO_ROOT}/${dfile}")"
        stamp_hash=""
        [[ -f "${sdir}/SPEC_APPROVED" ]] && stamp_hash="$(cat "${sdir}/SPEC_APPROVED")"
        if [[ "$stamp_hash" != "$cur_hash" ]]; then
          echo "ERROR [新增/修改的模块架构蓝图尚未通过最新契约深审]: 检测到当前分支修改了 '${dfile}'，但尚未持有匹配最新内容的 SPEC_APPROVED 印章！" >&2
          echo "严禁用 30 秒 plan 微审替代或获批后私改蓝图！请先执行: scripts/local-peer-review.sh contract-spec ${dfile}" >&2
          exit 1
        fi
        ;;
    esac
  done < <(git -c core.quotepath=false diff --diff-filter=ACMRT --no-renames --name-only "$base_sha" "$head_sha")
}

is_head_approved() {
  local head_sha
  head_sha="$(git rev-parse HEAD)"
  ensure_safe_state_path "${STATE_DIR}/APPROVED"
  plan_state_run "check-approval-allowed" "$STATE_DIR" || return 1
  [[ -f "${STATE_DIR}/APPROVED" ]] && [[ "$(cat "${STATE_DIR}/APPROVED")" == "$head_sha" ]]
}

require_clean_tracked_tree() {
  local dirty
  dirty="$(git -c core.quotepath=false status --porcelain --untracked-files=normal | awk 'substr($0, 4) !~ /^\.wt-meta(\/|$)/ {print}')"
  if [[ -n "$dirty" ]]; then
    echo "ERROR: 当前 Worktree 存在未提交的改动，请先 git add && git commit 后再发起本地封账评审（确保评审快照 SHA 可精确锚定）：" >&2
    echo "$dirty" >&2
    exit 1
  fi
}

run_deterministic_preflight() {
  if [[ -z "$VERIFY_CMD" ]] || is_unreplaced_initializer_placeholder "$VERIFY_CMD"; then
    echo "[Preflight] 未配置 LOCAL_VERIFY_CMD，跳过本地预检。"
    return 0
  fi
  if ! cmd_has_executable_tokens "$VERIFY_CMD"; then
    echo "ERROR: LOCAL_VERIFY_CMD / DEFAULT_VERIFY_CMD 不能仅包含空白字符或纯注释！" >&2
    exit 1
  fi
  echo "[Preflight] 先跑本地确定性门禁（零 Token 消耗拦截编译/类型/单测错误）: $VERIFY_CMD"
  local pre_rc=0
  if (
    exec 9>&-
    CI="${CI:-true}" bash -e -o pipefail -c "$VERIFY_CMD"
  ) < /dev/null; then
    pre_rc=0
  else
    pre_rc=$?
  fi
  if (( pre_rc != 0 )); then
    echo "ERROR: 本地确定性预检未通过 (exit=${pre_rc})！请先修复编译/类型/单测错误并提交后再发起本地封账评审（本轮未消耗评审轮次）。" >&2
    exit 1
  fi
}

check_diff_hygiene_and_secrets() {
  local base_sha="$1"
  local head_sha="$2"
  local eff_allow_gov="${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
  if [[ "$eff_allow_gov" != "1" ]] && [[ ! "$CURRENT_BRANCH" =~ ^(chore|docs|build|ci)/.*(governance|harness|bootstrap|upgrade|agents|workflow|gate|playbook|rules) ]]; then
    local hit_gov
    hit_gov="$(git -c core.quotepath=false diff --no-renames --name-only "$base_sha" "$head_sha" | awk '
      index($0, ".github/") == 1 ||
      index($0, ".agents/skills/ship-stack/") == 1 ||
      index($0, ".agents/skills/ship-release/") == 1 ||
      $0 == ".claude/commands/ship-stack.md" ||
      $0 == ".claude/commands/ship-release.md" ||
      $0 == "scripts/local-peer-review.sh" ||
      $0 == "scripts/release-preflight.sh" ||
      $0 == ".config/wt.toml" ||
      $0 == ".worktreeinclude" ||
      $0 == ".contract-paths" ||
      $0 == "CONCEPTS.md" || $0 == "AGENTS.md" || $0 == "CLAUDE.md" || $0 == "REVIEW.md" { print }
    ')"
    if [[ -n "$hit_gov" ]]; then
      echo "ERROR: 检测到常规分支改动了受 Gate 1 保护的治理路径或新建了根 CONCEPTS.md（本轮未消耗评审轮次）：" >&2
      echo "$hit_gov" >&2
      echo "若由 /ce-compound 副作用引起，请还原上述文件并仅保留 docs/solutions/**/*.md；若确属人类授权的治理维护（提 PR 将挂 allow-governance-edit 标签），请以 ALLOW_GOVERNANCE_EDIT=1 重跑。" >&2
      exit 1
    fi
  fi
  local leaked_secrets
  leaked_secrets="$(git -c core.quotepath=false diff --no-ext-diff --src-prefix=a/ --dst-prefix=b/ --unified=0 "$base_sha" "$head_sha" -- 'docs/solutions/' | perl -ne '
    if (/^\+\+\+ b\/(.+)/) { $cur = $1; chomp($cur); next; }
    next unless /^\+[^+]/;
    my $ln = substr($_, 1);
    if ($ln =~ /-----BEGIN (?:RSA |EC |DSA |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY-----/) {
      print "$cur: private-key-header\n";
      next;
    }
    while ($ln =~ /(gh[pousr]_[A-Za-z0-9_]{36,}|github_pat_[A-Za-z0-9_]{40,}|glpat-[A-Za-z0-9_-]{20,}|hf_[A-Za-z0-9]{34,}|npm_[A-Za-z0-9]{36,}|sk-(?:proj|ant-api03|live)-[A-Za-z0-9_-]{24,}|sk-[A-Za-z0-9]{32,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[0-9]{10,}-[0-9A-Za-z-]{16,})/g) {
      my $tok = $1;
      next if $tok =~ /(?:EXAMPLE|REDACTED|PLACEHOLDER|DUMMY|FAKE|MOCK|YOUR_API_KEY)/i;
      next if $tok =~ /(.)\1{6,}/;
      print "$cur: high-confidence-live-token\n";
      last;
    }
  ')"
  if [[ -n "$leaked_secrets" ]]; then
    echo "ERROR: 检测到 docs/solutions/ 经验沉淀文档疑似包含未脱敏的真实私钥或高危凭据（已在外发评审 CLI 前拦截，本轮未消耗评审轮次）：" >&2
    echo "$leaked_secrets" >&2
    echo "请将凭据脱敏为 <REDACTED> 后重新提交再发起评审。" >&2
    exit 1
  fi
}

write_filtered_diff() {
  local base_sha="$1"
  local head_sha="$2"
  local out_file="$3"
  git -c core.quotepath=false diff "${base_sha}..${head_sha}" -- . \
    ':(exclude)*.lock' ':(exclude)*.lockb' \
    ':(exclude)package-lock.json' ':(exclude)*/package-lock.json' \
    ':(exclude)npm-shrinkwrap.json' ':(exclude)*/npm-shrinkwrap.json' \
    ':(exclude)pnpm-lock.yaml' ':(exclude)*/pnpm-lock.yaml' \
    ':(exclude)shrinkwrap.yaml' ':(exclude)*/shrinkwrap.yaml' \
    ':(exclude)Package.resolved' ':(exclude)*/Package.resolved' \
    ':(exclude)go.sum' ':(exclude)*/go.sum' > "$out_file"
}

rebuttal_cksum() {
  if [[ -f "${STATE_DIR}/rebuttal.md" ]] && [[ -s "${STATE_DIR}/rebuttal.md" ]]; then
    cksum < "${STATE_DIR}/rebuttal.md" | awk '{print $1 ":" $2}'
  else
    echo ""
  fi
}

decision_cksum() {
  local dfile="${STATE_DIR}/human-decisions.md"
  if [[ -e "$dfile" || -L "$dfile" ]]; then
    ensure_safe_state_path "$dfile"
  fi
  if [[ -f "$dfile" ]] && [[ -s "$dfile" ]]; then
    file_sha256 "$dfile"
  else
    echo ""
  fi
}

require_valid_verdict() {
  local file="$1"
  local v
  v="$(awk '
    {
      line = $0
      gsub(/\r$/, "", line)
      gsub(/^[ \t*\140]+|[ \t*\140]+$/, "", line)
      if (line == "VERDICT: APPROVED") res = "APPROVED"
      else if (line == "VERDICT: CHANGES_REQUESTED") res = "CHANGES_REQUESTED"
    }
    END { print res }
  ' "$file")"
  if [[ "$v" != "APPROVED" ]] && [[ "$v" != "CHANGES_REQUESTED" ]]; then
    echo "ERROR: 评审 CLI 未返回独立成行的有效判定标记（可能遭遇流式截断、API 限流或格式异常，详见 ${file}）。本轮不计入封账轮次，修复后可直接重跑！" >&2
    exit 3
  fi
  echo "$v"
}

parse_r1_blocker_count() {
  local file="$1"
  awk '
    {
      raw = $0
      gsub(/\r$/, "", raw)
      clean = raw
      gsub(/^[ \t*\140>-]+|[ \t*\140]+$/, "", clean)
      u_clean = toupper(clean)
      if (match(u_clean, /^BLOCKER_COUNT:[ \t]*[0-9]+$/)) {
        val = u_clean
        sub(/^BLOCKER_COUNT:[ \t]*/, "", val)
        explicit_cnt = val + 0
      }
      if (match(clean, /^(###?[ \t]+|[0-9]+\.[ \t]+)?\[[BC][1-9]\]/)) {
        rem = clean
        sub(/^(###?[ \t]+|[0-9]+\.[ \t]+)?/, "", rem)
        head_seen[substr(rem, 1, 4)] = 1
      }
      scan = raw
      while (match(scan, /\[[BC][1-9]\]/)) {
        any_seen[substr(scan, RSTART, RLENGTH)] = 1
        scan = substr(scan, RSTART + RLENGTH)
      }
    }
    END {
      h_cnt = 0
      for (k in head_seen) h_cnt++
      a_cnt = 0
      for (k in any_seen) a_cnt++
      if (explicit_cnt > 0) print explicit_cnt
      else if (h_cnt > 0) print h_cnt
      else if (a_cnt > 0) print a_cnt
      else print 1
    }
  ' "$file"
}

parse_r2_convergence() {
  local file="$1"
  local r1_cnt="$2"
  awk -v r1_cnt="$r1_cnt" '
    BEGIN {
      unres_explicit = -1
      new_reg = 0
      esc = "NONE"
    }
    {
      raw = $0
      gsub(/\r$/, "", raw)
      clean = raw
      gsub(/^[ \t*\140>-]+|[ \t*\140]+$/, "", clean)
      u_clean = toupper(clean)

      if (match(u_clean, /^UNRESOLVED_COUNT:[ \t]*[0-9]+$/)) {
        val = u_clean
        sub(/^UNRESOLVED_COUNT:[ \t]*/, "", val)
        unres_explicit = val + 0
      } else if (match(u_clean, /^NEW_REGRESSIONS:[ \t]*[0-9]+$/)) {
        val = u_clean
        sub(/^NEW_REGRESSIONS:[ \t]*/, "", val)
        new_reg = val + 0
      } else if (match(u_clean, /^ESCALATION_REASON:[ \t]*[A-Z0-9_]+$/)) {
        val = u_clean
        sub(/^ESCALATION_REASON:[ \t]*/, "", val)
        if (val == "ARCH_CONTRACT_CONFLICT" || val == "ISOMORPHIC_STOP_LOSS") esc = val
      }

      if (u_clean ~ /^(===|VERDICT:|UNRESOLVED_COUNT:|NEW_REGRESSIONS:|ESCALATION_REASON:)/) {
        cur_bid = ""
      }
      u_line = toupper(raw)
      has_unres = (u_line ~ /(^|[^A-Z])UNRESOLVED([^A-Z]|$)/ || raw ~ /(未解决|未核销|待修|唯一待修|仍存在|尚未修复)/)
      has_res = (u_line ~ /(^|[^A-Z])RESOLVED([^A-Z]|$)/ || raw ~ /(已核销|已解决|已修复)/)
      pol = ""
      if (has_unres && !has_res) pol = "UNRESOLVED"
      else if (has_res && !has_unres) pol = "RESOLVED"
      else if (has_unres && has_res) pol = "MIXED"

      n_bids = 0
      scan_b = raw
      while (match(scan_b, /\[[BC][1-9]\]/)) {
        n_bids++
        line_bids[n_bids] = substr(scan_b, RSTART, RLENGTH)
        scan_b = substr(scan_b, RSTART + RLENGTH)
      }
      if (n_bids > 0) {
        cur_bid = (n_bids == 1) ? line_bids[1] : ""
        if (pol == "UNRESOLVED" || pol == "RESOLVED") {
          for (bi = 1; bi <= n_bids; bi++) {
            bkey = line_bids[bi]
            if (pol == "UNRESOLVED") item_state[bkey] = "UNRESOLVED"
            else if (item_state[bkey] != "UNRESOLVED") item_state[bkey] = "RESOLVED"
          }
        }
      } else if (cur_bid != "" && (pol == "UNRESOLVED" || pol == "RESOLVED")) {
        if (pol == "UNRESOLVED") item_state[cur_bid] = "UNRESOLVED"
        else if (item_state[cur_bid] != "UNRESOLVED") item_state[cur_bid] = "RESOLVED"
      }
    }
    END {
      unres_tags = 0
      res_tags = 0
      for (k in item_state) {
        if (item_state[k] == "UNRESOLVED") unres_tags++
        else if (item_state[k] == "RESOLVED") res_tags++
      }
      if (unres_explicit >= 0) {
        m = unres_explicit
      } else if (unres_tags > 0) {
        m = unres_tags
      } else if (res_tags > 0 && res_tags < r1_cnt) {
        m = r1_cnt - res_tags
      } else {
        m = r1_cnt
      }
      if (m == 0 && new_reg == 0) {
        m = 1
      }
      printf "%d|%d|%s\n", m, new_reg, esc
    }
  ' "$file"
}

resolve_minor_ledger_base() {
  local gcommon=""
  gcommon="$(GIT_CONFIG_NOSYSTEM=1 git -C "$REPO_ROOT" rev-parse --git-common-dir 2>/dev/null || true)"
  if [[ -n "$gcommon" && "$gcommon" != /* ]]; then
    gcommon="${REPO_ROOT}/${gcommon}"
  fi
  if [[ -n "$gcommon" ]]; then
    local trimmed="${gcommon%/}"
    if [[ -L "$trimmed" ]]; then
      echo "ERROR: 拒绝访问符号链接 Git 公共目录: ${gcommon}" >&2
      return 1
    fi
    if [[ -d "$trimmed" ]]; then
      local canon_common=""
      canon_common="$(cd "$trimmed" 2>/dev/null && pwd -P || true)"
      if [[ -n "$canon_common" ]]; then
        printf '%s\n' "$canon_common"
        return 0
      fi
    fi
  fi
  printf '%s\n' "$REPO_ROOT"
}

minor_ledger_run() {
  local mode="$1"
  local verdict_file="${2:-}"
  local branch_name="${3:-}"
  local head_sha="${4:-}"
  local round_tag="${5:-}"
  local ledger_base=""
  ledger_base="$(resolve_minor_ledger_base)" || return 1
  local ledger_dir=""
  if [[ "$ledger_base" -ef "$REPO_ROOT" ]]; then
    ledger_dir="${ledger_base}/.wt-meta"
  else
    ledger_dir="${ledger_base}/yh-workflow"
  fi
  local ledger_file="${ledger_dir}/minor-ledger.md"
  local lock_file="${ledger_dir}/minor-ledger.lock"
  # Validate only the ledger/lock paths and their ancestors (never recursively scan .wt-meta/release-qa/staged-app symlinks)
  ensure_safe_state_path "$ledger_file" "$ledger_base"
  ensure_safe_state_path "$lock_file" "$ledger_base"
  local primary_wt=""
  primary_wt="$(resolve_primary_worktree_root || true)"
  local short_sha="${head_sha:0:7}"
  python3 - "$mode" "$ledger_base" "$ledger_dir" "$verdict_file" "$branch_name" "$short_sha" "$round_tag" "$REPO_ROOT" "$primary_wt" <<'PY'
import errno
import fcntl
import os
import re
import stat
import sys

mode, ledger_base, ledger_dir, verdict_file, branch_name, short_sha, round_tag, repo_root, primary_root = sys.argv[1:10]
ledger_file = os.path.join(ledger_dir, "minor-ledger.md")
lock_file = os.path.join(ledger_dir, "minor-ledger.lock")
HEADER = (
    "# Minor Review Ledger (Non-Blocking P2 / P3 — Batch Cleanup Backlog)\n"
    "\n"
    "<!-- Persistent Git-common-dir untracked backlog (survives linked worktree removal & isolated from .wt-meta fingerprints). Do NOT fix during PR landing. -->\n"
    "\n"
)
MINOR_LINE_RE = re.compile(r"^- \[P[23]\] \([^)]*\) (.+)$")
RAW_MINOR_RE = re.compile(r"^[ \t]*[-*][ \t]*\[([Pp][23])\][ \t]*(.+)$")
TRAILER_RE = re.compile(r"^(?:BLOCKER_COUNT|UNRESOLVED_COUNT|NEW_REGRESSIONS|ESCALATION_REASON|VERDICT):")


def fail_symlink(path: str, bad: str) -> None:
    sys.stderr.write("ERROR: 拒绝访问包含符号链接的状态路径: %s (发现软链接组件: %s)\n" % (path, bad))
    sys.exit(1)


def check_no_symlink_chain(target: str, stop_dir: str) -> None:
    cur = os.path.normpath(target)
    stop_norm = os.path.normpath(stop_dir)
    while cur and cur != "/" and cur != ".":
        if os.path.islink(cur):
            fail_symlink(target, cur)
        if cur == stop_norm:
            break
        parent = os.path.dirname(cur)
        if parent == cur:
            break
        cur = parent


def norm_body(text: str) -> str:
    return re.sub(r"[ \t]+", " ", text).strip()


def open_nofollow(path: str, flags: int, perm: int = 0o644) -> int:
    of = flags | getattr(os, "O_NOFOLLOW", 0)
    try:
        return os.open(path, of, perm)
    except OSError as exc:
        if exc.errno in (errno.ELOOP, errno.EMLINK):
            fail_symlink(path, path)
        raise


check_no_symlink_chain(ledger_file, ledger_base)
check_no_symlink_chain(lock_file, ledger_base)

legacy_files = []
seen_legacy = set()
for root in (repo_root, primary_root):
    if not root:
        continue
    cand = os.path.normpath(os.path.join(root, ".wt-meta", "minor-ledger.md"))
    if cand in seen_legacy or cand == os.path.normpath(ledger_file):
        continue
    seen_legacy.add(cand)
    if os.path.lexists(cand):
        check_no_symlink_chain(cand, root)
        if os.path.isfile(cand):
            legacy_files.append(cand)

new_entries = []
if mode == "record" and verdict_file and os.path.isfile(verdict_file):
    in_minor = False
    with open(verdict_file, "r", encoding="utf-8", errors="replace") as vf:
        for raw_ln in vf:
            raw = raw_ln.rstrip("\r\n")
            u = raw.upper()
            if re.match(r"^===[ \t]*NON_BLOCKING_MINORS", u):
                in_minor = True
                continue
            if in_minor and (u.startswith("===") or TRAILER_RE.match(u)):
                in_minor = False
                continue
            if not in_minor:
                continue
            m = RAW_MINOR_RE.match(raw)
            if not m:
                continue
            sev = "[" + m.group(1).upper() + "]"
            body = norm_body(m.group(2))
            if body and not re.match(r"^(?:NONE|无)$", body, flags=re.I):
                new_entries.append((sev, body))

if mode == "print" and not legacy_files and not os.path.lexists(ledger_file):
    print("[Minor Ledger] 当前仓库持久台账 (%s) 无未清理的 P2/P3 非阻断项。" % ledger_file)
    sys.exit(0)

if mode == "record" and not new_entries and not legacy_files:
    sys.exit(0)

try:
    os.makedirs(ledger_dir, exist_ok=True)
    check_no_symlink_chain(ledger_file, ledger_base)
    check_no_symlink_chain(lock_file, ledger_base)

    lock_fd = open_nofollow(lock_file, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        check_no_symlink_chain(ledger_file, ledger_base)
        lfd = open_nofollow(ledger_file, os.O_CREAT | os.O_RDWR, 0o644)
        try:
            st = os.fstat(lfd)
            if not stat.S_ISREG(st.st_mode):
                sys.stderr.write("ERROR: Minor 台账路径不是常规文件: %s\n" % ledger_file)
                sys.exit(1)
            with os.fdopen(lfd, "r+", encoding="utf-8", errors="replace") as lf:
                lfd = -1
                existing_txt = lf.read()
                seen_bodies = set()
                for eln in existing_txt.splitlines():
                    em = MINOR_LINE_RE.match(eln)
                    if em:
                        seen_bodies.add(norm_body(em.group(1)))

                chunks = []
                if not existing_txt:
                    chunks.append(HEADER)

                for leg_path in legacy_files:
                    rfd = open_nofollow(leg_path, os.O_RDONLY, 0o644)
                    with os.fdopen(rfd, "r", encoding="utf-8", errors="replace") as rf:
                        for lln in rf:
                            lln_s = lln.rstrip("\r\n")
                            lm = MINOR_LINE_RE.match(lln_s)
                            if not lm:
                                continue
                            lb = norm_body(lm.group(1))
                            if lb and lb not in seen_bodies:
                                seen_bodies.add(lb)
                                chunks.append(lln_s + "\n")

                new_cnt = 0
                for sev, body in new_entries:
                    if body not in seen_bodies:
                        seen_bodies.add(body)
                        chunks.append("- %s (%s@%s %s) %s\n" % (sev, branch_name, short_sha, round_tag, body))
                        new_cnt += 1

                if chunks:
                    lf.seek(0, os.SEEK_END)
                    if existing_txt and not existing_txt.endswith("\n"):
                        lf.write("\n")
                    lf.write("".join(chunks))
                    lf.flush()
                    os.fsync(lf.fileno())
                    final_txt = existing_txt + ("\n" if existing_txt and not existing_txt.endswith("\n") else "") + "".join(chunks)
                else:
                    final_txt = existing_txt

                if mode == "record" and new_cnt > 0:
                    print(
                        "[Minor Ledger] 已自动登记 %d 条非阻断 P2/P3 项至持久台账 %s（存放在 Git 公共目录，跨 Worktree 回收不丢失且与 .wt-meta 只读指纹完全隔离；本 PR 严禁为此修改或重跑 CI，查看命令: scripts/local-peer-review.sh minors）。"
                        % (new_cnt, ledger_file)
                    )
                elif mode == "print":
                    if not any(MINOR_LINE_RE.match(ln) for ln in final_txt.splitlines()):
                        print("[Minor Ledger] 当前仓库持久台账 (%s) 无未清理的 P2/P3 非阻断项。" % ledger_file)
                    else:
                        sys.stdout.write(final_txt)
                        if final_txt and not final_txt.endswith("\n"):
                            sys.stdout.write("\n")
                        print("")
                        print("[提示] 持久台账路径: %s（存放在 Git 公共目录，跨 Worktree 回收自动保留且与 .wt-meta 只读指纹隔离）；攒满 15–20 条或阶段收口时可同步至 GitHub Issue ([Ledger] Minor Review Backlog) 或单开 1 个 chore/minor-cleanup PR 集中清理。" % ledger_file)
        finally:
            if lfd >= 0:
                os.close(lfd)
    finally:
        try:
            fcntl.flock(lock_fd, fcntl.LOCK_UN)
        except OSError:
            pass
        os.close(lock_fd)
except OSError as exc:
    sys.stderr.write("ERROR: Minor 台账读写失败 (%s): %s\n" % (ledger_file, exc))
    sys.exit(1)
PY
}

record_minor_ledger() {
  local verdict_file="$1"
  local branch_name="$2"
  local head_sha="$3"
  local round_tag="$4"
  [[ -f "$verdict_file" ]] || return 0
  minor_ledger_run "record" "$verdict_file" "$branch_name" "$head_sha" "$round_tag"
}

acquire_branch_lock_exec() {
  local lock_file="$1"
  local script_self="$2"
  local orig_pwd="$3"
  shift 3
  exec python3 - "$lock_file" "$script_self" "$orig_pwd" "$@" <<'PY'
import fcntl
import os
import stat
import sys

lock_file, script_self, orig_pwd = sys.argv[1], sys.argv[2], sys.argv[3]
argv = sys.argv[4:]
lock_dir = os.path.dirname(lock_file)
if os.path.islink(lock_file):
    sys.stderr.write("ERROR: 拒绝使用符号链接分支锁文件: %s\n" % lock_file)
    sys.exit(1)
flags = os.O_CREAT | os.O_RDWR | getattr(os, "O_NOFOLLOW", 0)
try:
    fd = os.open(lock_file, flags, 0o600)
except OSError as exc:
    sys.stderr.write("ERROR: 无法打开分支互斥锁 (%s): %s\n" % (lock_file, exc))
    sys.exit(1)
try:
    st = os.fstat(fd)
    if not stat.S_ISREG(st.st_mode):
        sys.stderr.write("ERROR: 分支互斥锁必须为常规文件: %s\n" % lock_file)
        sys.exit(1)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    os.close(fd)
    sys.stderr.write("ERROR: 另一个评审或重置进程正在操作当前分支状态，请等待其完成后重试。\n")
    sys.exit(1)
except OSError as exc:
    os.close(fd)
    sys.stderr.write("ERROR: 分支互斥锁加锁失败 (%s): %s\n" % (lock_file, exc))
    sys.exit(1)
if fd != 9:
    os.dup2(fd, 9)
    os.close(fd)
os.set_inheritable(9, True)
env = dict(os.environ)
env["LPR_BRANCH_LOCK_PID"] = str(os.getpid())
env["LPR_BRANCH_LOCK_DIR"] = lock_dir
env["LPR_ORIG_CALLER_PWD"] = orig_pwd
os.execvpe("/bin/bash", ["/bin/bash", script_self, *argv], env)
PY
}

plan_state_run() {
  python3 - "$@" <<'PY'
import base64
import datetime
import hashlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys

MAX_PLAN_BYTES = 262144
VALID_STATUSES = ("PLAN_NONE", "PLAN_APPROVED", "PLAN_REJECTED")
NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fsync_dir(dpath):
    try:
        dfd = os.open(dpath, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except OSError:
        pass


def safe_unlink(path):
    try:
        st = os.lstat(path)
    except FileNotFoundError:
        return
    if stat.S_ISDIR(st.st_mode):
        return
    try:
        os.unlink(path)
        fsync_dir(os.path.dirname(path))
    except FileNotFoundError:
        pass


def atomic_write_bytes(target_path, raw_bytes):
    try:
        st = os.lstat(target_path)
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise OSError("refusing to overwrite non-regular/symlink target: %s" % target_path)
    except FileNotFoundError:
        pass
    parent = os.path.dirname(target_path)
    tmp_path = os.path.join(parent, ".plan-tmp-%d-%s" % (os.getpid(), secrets.token_hex(6)))
    fd = os.open(tmp_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW, 0o600)
    try:
        mv = memoryview(raw_bytes)
        written = 0
        while written < len(mv):
            written += os.write(fd, mv[written:])
        os.fsync(fd)
    except BaseException:
        os.close(fd)
        safe_unlink(tmp_path)
        raise
    else:
        os.close(fd)
    os.replace(tmp_path, target_path)
    fsync_dir(parent)


def atomic_write_json(target_path, payload):
    raw = (json.dumps(payload, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    atomic_write_bytes(target_path, raw)


def read_regular_nofollow(path, max_bytes=None):
    st = os.lstat(path)
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise ValueError("symlink_or_non_regular")
    if max_bytes is not None and st.st_size > max_bytes:
        raise ValueError("too_large")
    fd = os.open(path, os.O_RDONLY | NOFOLLOW)
    chunks = []
    total = 0
    try:
        while True:
            buf = os.read(fd, 65536)
            if not buf:
                break
            total += len(buf)
            if max_bytes is not None and total > max_bytes:
                raise ValueError("too_large")
            chunks.append(buf)
    finally:
        os.close(fd)
    return b"".join(chunks)


def load_plan_state(plan_path):
    try:
        raw = read_regular_nofollow(plan_path, max_bytes=MAX_PLAN_BYTES * 2 + 8192)
    except FileNotFoundError:
        return False, None, None
    except (OSError, ValueError) as exc:
        return True, None, str(exc)
    try:
        data = json.loads(raw.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        return True, None, "invalid_json"
    if not isinstance(data, dict):
        return True, None, "invalid_schema"
    rev = data.get("revision")
    st_val = data.get("status")
    src = data.get("source")
    sha = data.get("sha256")
    app_at = data.get("approved_at")
    content = data.get("content")
    if isinstance(rev, bool) or not isinstance(rev, int) or rev < 0:
        return True, None, "invalid_revision"
    if st_val not in VALID_STATUSES:
        return True, None, "invalid_status"
    if not all(isinstance(v, str) for v in (src, sha, app_at, content)):
        return True, None, "invalid_fields"
    if st_val == "PLAN_APPROVED":
        if not content:
            return True, None, "empty_approved_content"
        calc = hashlib.sha256(content.encode("utf-8")).hexdigest()
        if calc != sha:
            return True, None, "sha256_mismatch"
    else:
        if content != "" or sha != "" or app_at != "":
            return True, None, "unexpected_nonempty_fields_for_" + st_val
        if st_val == "PLAN_NONE" and src != "":
            return True, None, "unexpected_source_for_PLAN_NONE"
    return True, data, None


action = sys.argv[1]
state_dir = sys.argv[2]
plan_path = os.path.join(state_dir, "plan-state.json")
approved_path = os.path.join(state_dir, "APPROVED")

if action == "stage":
    in_file, cand_file = sys.argv[3], sys.argv[4]
    try:
        raw = read_regular_nofollow(in_file, max_bytes=MAX_PLAN_BYTES)
    except FileNotFoundError:
        sys.stderr.write("ERROR: 找不到计划文档: %s\n" % in_file)
        sys.exit(1)
    except ValueError as exc:
        if str(exc) == "too_large":
            sys.stderr.write("ERROR: 计划文档体积超过 %d 字节上限，请精简后再审: %s\n" % (MAX_PLAN_BYTES, in_file))
        else:
            sys.stderr.write("ERROR: 计划文档必须为常规非符号链接文件: %s\n" % in_file)
        sys.exit(1)
    except OSError as exc:
        sys.stderr.write("ERROR: 无法读取计划文档 (%s): %s\n" % (in_file, exc))
        sys.exit(1)
    if not raw.strip():
        sys.stderr.write("ERROR: 计划文档内容为空: %s\n" % in_file)
        sys.exit(1)
    try:
        raw.decode("utf-8")
    except UnicodeDecodeError:
        sys.stderr.write("ERROR: 计划文档必须为有效 UTF-8 文本: %s\n" % in_file)
        sys.exit(1)
    atomic_write_bytes(cand_file, raw)
    print(hashlib.sha256(raw).hexdigest())

elif action == "publish":
    verdict, source_label, cand_file = sys.argv[3], sys.argv[4], sys.argv[5]
    exists, data, err = load_plan_state(plan_path)
    if exists and err:
        safe_unlink(cand_file)
        sys.stderr.write("ERROR: %s 已损坏或为符号链接 (%s)，拒绝覆盖！请先排查或执行 reset。\n" % (plan_path, err))
        sys.exit(1)
    old_rev = data["revision"] if exists else 0
    old_status = data["status"] if exists else "PLAN_NONE"
    old_sha = data["sha256"] if exists else ""
    try:
        raw = read_regular_nofollow(cand_file, max_bytes=MAX_PLAN_BYTES)
        cand_text = raw.decode("utf-8")
    except (OSError, ValueError, UnicodeDecodeError) as exc:
        safe_unlink(cand_file)
        sys.stderr.write("ERROR: 计划候选快照读取失败 (%s): %s\n" % (cand_file, exc))
        sys.exit(1)
    cand_sha = hashlib.sha256(cand_text.encode("utf-8")).hexdigest()
    utc_now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    if verdict == "APPROVED":
        if old_status == "PLAN_APPROVED" and old_sha == cand_sha:
            safe_unlink(cand_file)
            sys.exit(0)
        safe_unlink(approved_path)
        atomic_write_json(
            plan_path,
            {
                "revision": old_rev + 1,
                "status": "PLAN_APPROVED",
                "source": source_label,
                "sha256": cand_sha,
                "approved_at": utc_now,
                "content": cand_text,
            },
        )
    else:
        atomic_write_json(
            plan_path,
            {
                "revision": old_rev + 1,
                "status": "PLAN_REJECTED",
                "source": source_label,
                "sha256": "",
                "approved_at": "",
                "content": "",
            },
        )
        safe_unlink(approved_path)
    safe_unlink(cand_file)

elif action == "has-approved-plan":
    exists, data, err = load_plan_state(plan_path)
    if exists and err:
        sys.exit(2)
    if exists and data["status"] == "PLAN_REJECTED":
        sys.exit(2)
    if exists and data["status"] == "PLAN_APPROVED":
        sys.exit(0)
    sys.exit(1)

elif action == "verify-and-render":
    prompt_out, review_mode, diff_loc_s, spec_pairs_raw, repo_root, head_sha = (
        sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8]
    )
    diff_loc = int(diff_loc_s)
    spec_pairs = []
    injected_spec_chunks = []
    for ln in spec_pairs_raw.splitlines():
        if "\t" in ln:
            sp_rel, sp_sha = ln.split("\t", 1)
            if sp_rel and sp_sha:
                full_sp = os.path.join(repo_root, sp_rel)
                try:
                    disk_bytes = read_regular_nofollow(full_sp, max_bytes=MAX_PLAN_BYTES)
                    disk_text = disk_bytes.decode("utf-8")
                except (FileNotFoundError, OSError, ValueError, UnicodeDecodeError):
                    continue
                if hashlib.sha256(disk_bytes).hexdigest() != sp_sha:
                    continue
                rb = subprocess.run(
                    ["git", "-C", repo_root, "cat-file", "blob", "%s:%s" % (head_sha, sp_rel)],
                    capture_output=True,
                    check=False,
                )
                if rb.returncode == 0 and hashlib.sha256(rb.stdout).hexdigest() == sp_sha:
                    spec_pairs.append([sp_rel, sp_sha])
                    injected_spec_chunks.append(
                        "\n--- 已绑定核验契约蓝图原文: %s (SHA256: %s) ---\n%s\n"
                        % (sp_rel, sp_sha, disk_text)
                    )
    exists, data, err = load_plan_state(plan_path)
    if exists and err:
        sys.stderr.write("ERROR: %s 已损坏、被篡改或为符号链接 (%s)，拒绝进入评审！\n" % (plan_path, err))
        sys.exit(1)
    if exists and data["status"] == "PLAN_REJECTED":
        sys.stderr.write("ERROR: 当前分支的计划评审处于 PLAN_REJECTED 状态（来源: %s），严禁跳过计划修正直接进入代码评审！请修订计划并重新运行 scripts/local-peer-review.sh plan <plan.md> 获批后再执行 r1。\n" % data["source"])
        sys.exit(1)
    spec_section = ""
    if review_mode == "contract" and injected_spec_chunks:
        spec_section = (
            "\n=== 已绑定并核验的契约蓝图完整原文（Contract-Spec 完整验收依据，未经截断） ==="
            + "".join(injected_spec_chunks)
        )
    if exists and data["status"] == "PLAN_APPROVED":
        header = (
            "\n=== 已批复计划与需求指北针快照（North Star Plan-to-Diff 强制对账） ===\n"
            "[来源: %s | Revision: %d | SHA256: %s]\n"
            "【P1 需求指北针强制对账红线】：你必须逐条核对下方已批复计划中的每一条核心需求（指北针）与验收交付项。"
            "凡计划承诺落为可执行代码、脚本、测试或 CI 工作流的条款，若在实际 Diff 中被静默删减、缩水、跳过或降级为纯文档建议"
            "（且无已登记人类裁决显式缩窄范围），必须作为 P1 阻断项（CHANGES_REQUESTED）打回！\n\n"
            % (data["source"], data["revision"], data["sha256"])
        )
        atomic_write_bytes(prompt_out, (spec_section + header + data["content"] + "\n").encode("utf-8"))
        print("APPROVED|%d|%s|0|" % (data["revision"], data["sha256"]))
    else:
        rev = data["revision"] if exists else 0
        if review_mode == "contract" and len(spec_pairs) >= 1:
            atomic_write_bytes(prompt_out, spec_section.encode("utf-8"))
            spec_b64 = base64.b64encode(json.dumps(spec_pairs, ensure_ascii=False).encode("utf-8")).decode("ascii")
            print("SPEC_EXEMPT|%d||1|%s" % (rev, spec_b64))
        elif diff_loc < 30:
            atomic_write_bytes(prompt_out, spec_section.encode("utf-8"))
            print("LOC_EXEMPT|%d||0|" % rev)
        else:
            atomic_write_bytes(prompt_out, b"")
            sys.stderr.write(
                "ERROR: 当前分支非锁文件变更达 %d 行 (>= 30 行小修豁免阈值)，且缺少已批准的前置计划 (PLAN_APPROVED) "
                "或可完整注入的已绑定契约蓝图 (SPEC_APPROVED)！严禁跳过前置评审或用 reset 绕过需求指北针对账，"
                "请先运行 scripts/local-peer-review.sh plan <plan.md>（跨模块契约请用 contract-spec <design.md>）。\n"
                % diff_loc
            )
            sys.exit(1)

elif action == "is-plan-rebased":
    bound_rev_s, bound_sha = sys.argv[3], sys.argv[4]
    exists, data, err = load_plan_state(plan_path)
    if exists and not err and data["status"] == "PLAN_APPROVED":
        if str(data["revision"]) != str(bound_rev_s) or data["sha256"] != bound_sha:
            sys.exit(0)
    sys.exit(1)

elif action == "verify-bound":
    bound_rev_s, bound_sha, spec_exempt, diff_loc_s, spec_b64, repo_root, spec_root, changed_files_raw, head_sha = (
        sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6], sys.argv[7], sys.argv[8], sys.argv[9], sys.argv[10], sys.argv[11]
    )
    exists, data, err = load_plan_state(plan_path)
    if exists and err:
        sys.stderr.write("ERROR: %s 已损坏、被篡改或为符号链接 (%s)，拒绝继续评审！\n" % (plan_path, err))
        sys.exit(1)
    if exists and data["status"] == "PLAN_REJECTED":
        sys.stderr.write("ERROR: 当前分支的计划评审处于 PLAN_REJECTED 状态，禁止沿用旧会话继续收口，请先修正计划并重新获批后重跑 r1！\n")
        sys.exit(1)
    live_rev = data["revision"] if exists else 0
    live_sha = data["sha256"] if (exists and data["status"] == "PLAN_APPROVED") else ""
    if str(live_rev) != str(bound_rev_s) or live_sha != bound_sha:
        sys.stderr.write(
            "ERROR: 当前分支的计划状态或内容摘要自 R1 封账以来已发生变更 (bound=rev:%s/%s vs live=rev:%d/%s)，"
            "禁止沿用旧评审会话继续收口，请重新运行 scripts/local-peer-review.sh r1 对齐最新计划！\n"
            % (bound_rev_s, bound_sha[:12], live_rev, live_sha[:12])
        )
        sys.exit(1)
    if spec_exempt == "1":
        try:
            pairs = json.loads(base64.b64decode(spec_b64.encode("ascii")).decode("utf-8"))
        except Exception:
            pairs = []
        if not isinstance(pairs, list) or not pairs:
            sys.stderr.write("ERROR: 契约蓝图豁免绑定元数据缺失或损坏，请重新运行 contract-r1！\n")
            sys.exit(1)
        changed_set = set(ln for ln in changed_files_raw.splitlines() if ln) if changed_files_raw != "SKIP" else None
        for entry in pairs:
            if not isinstance(entry, list) or len(entry) != 2 or not all(isinstance(x, str) and x for x in entry):
                sys.stderr.write("ERROR: 契约蓝图豁免绑定条目非法，请重新运行 contract-r1！\n")
                sys.exit(1)
            sp_rel, sp_sha = entry
            if changed_set is not None and sp_rel not in changed_set:
                sys.stderr.write("ERROR: 绑定的契约蓝图 '%s' 已从当前分支变更中移除/删除，豁免失效！请恢复并重审契约蓝图或补审 plan 后重跑 r1。\n" % sp_rel)
                sys.exit(1)
            full_sp = os.path.join(repo_root, sp_rel)
            try:
                live_sp_bytes = read_regular_nofollow(full_sp)
            except (FileNotFoundError, OSError, ValueError):
                sys.stderr.write("ERROR: 绑定的契约蓝图 '%s' 已缺失或非法，豁免失效！请重新执行 contract-spec 与 contract-r1。\n" % sp_rel)
                sys.exit(1)
            if hashlib.sha256(live_sp_bytes).hexdigest() != sp_sha:
                sys.stderr.write("ERROR: 绑定的契约蓝图 '%s' 内容已变更，豁免失效！请重新执行 contract-spec 与 contract-r1。\n" % sp_rel)
                sys.exit(1)
            rb = subprocess.run(
                ["git", "-C", repo_root, "cat-file", "blob", "%s:%s" % (head_sha, sp_rel)],
                capture_output=True,
                check=False,
            )
            if rb.returncode != 0 or hashlib.sha256(rb.stdout).hexdigest() != sp_sha:
                sys.stderr.write("ERROR: 绑定的契约蓝图 '%s' 在当前提交 (%s) 中的 Git blob 与已获批内容不一致，豁免失效！请先提交已获批蓝图并重跑 contract-r1。\n" % (sp_rel, head_sha[:7]))
                sys.exit(1)
            slug = re.sub(r"[/:@ ]", "-", sp_rel)
            stamp_p = os.path.join(spec_root, "spec-" + slug, "SPEC_APPROVED")
            try:
                stamp_val = read_regular_nofollow(stamp_p, max_bytes=256).decode("utf-8").strip()
            except (FileNotFoundError, OSError, ValueError, UnicodeDecodeError):
                stamp_val = ""
            if stamp_val != sp_sha:
                sys.stderr.write("ERROR: 绑定的契约蓝图 '%s' 的 SPEC_APPROVED 印章已失效，请重新执行 contract-spec 与 contract-r1。\n" % sp_rel)
                sys.exit(1)
    elif diff_loc_s != "SKIP" and bound_sha == "":
        diff_loc = int(diff_loc_s)
        if diff_loc >= 30:
            sys.stderr.write(
                "ERROR: 当前分支累计非锁文件变更已增长至 %d 行 (>= 30 行)，超出无计划小修豁免阈值！"
                "请先运行 scripts/local-peer-review.sh plan <plan.md> 获批后再重跑 r1。\n" % diff_loc
            )
            sys.exit(1)

elif action == "check-approval-allowed":
    exists, data, err = load_plan_state(plan_path)
    if exists and (err or data["status"] == "PLAN_REJECTED"):
        sys.exit(1)
    sys.exit(0)

elif action == "plan-mode":
    ledger_p = os.path.join(state_dir, "plan-r1-ledger.md")
    exists, data, err = load_plan_state(plan_path)
    if exists and not err and data["status"] == "PLAN_REJECTED" and os.path.isfile(ledger_p) and not os.path.islink(ledger_p):
        print("SEALED_R2")
    else:
        print("FRESH_R1")

elif action == "status":
    exists, data, err = load_plan_state(plan_path)
    if not exists:
        sys.exit(0)
    if err:
        print("PLAN_STATUS=CORRUPTED_OR_TAMPERED")
        sys.exit(0)
    if data["status"] == "PLAN_APPROVED":
        print("PLAN_STATUS=PLAN_APPROVED (%s | rev=%d)" % (data["source"], data["revision"]))
    elif data["status"] == "PLAN_REJECTED":
        print("PLAN_STATUS=PLAN_REJECTED (%s | rev=%d)" % (data["source"], data["revision"]))

elif action == "reset-plan":
    safe_unlink(approved_path)
    exists_pre, data_pre, err_pre = load_plan_state(plan_path)
    keep = {".branch.lock", "plan-state.json"}
    if exists_pre and not err_pre and data_pre["status"] == "PLAN_REJECTED":
        keep.add("plan-r1-ledger.md")
    try:
        entries = os.listdir(state_dir)
    except FileNotFoundError:
        entries = []
    for name in entries:
        if name in keep:
            continue
        p = os.path.join(state_dir, name)
        safe_unlink(p)
    exists, data, err = load_plan_state(plan_path)
    if exists:
        if err:
            try:
                if stat.S_ISLNK(os.lstat(plan_path).st_mode):
                    sys.stderr.write("ERROR: 拒绝重置符号链接 %s\n" % plan_path)
                    sys.exit(1)
            except FileNotFoundError:
                pass
            safe_unlink(plan_path)
        elif data["status"] == "PLAN_REJECTED":
            atomic_write_json(
                plan_path,
                {
                    "revision": data["revision"] + 1,
                    "status": "PLAN_REJECTED",
                    "source": data["source"],
                    "sha256": "",
                    "approved_at": "",
                    "content": "",
                },
            )
        else:
            atomic_write_json(
                plan_path,
                {
                    "revision": data["revision"] + 1,
                    "status": "PLAN_NONE",
                    "source": "",
                    "sha256": "",
                    "approved_at": "",
                    "content": "",
                },
            )
else:
    sys.stderr.write("ERROR: unknown plan_state_run action: %s\n" % action)
    sys.exit(1)
PY
}

count_diff_changed_loc() {
  local base_sha="$1"
  local head_sha="$2"
  git -c core.quotepath=false diff -M --numstat "$base_sha" "$head_sha" | awk -F '\t' '
    $1 == "-" || $2 == "-" { next }
    {
      p = $3
      if (p ~ / => /) {
        if (match(p, /\{[^}]* => [^}]*\}/)) {
          pre = substr(p, 1, RSTART - 1)
          mid = substr(p, RSTART + 1, RLENGTH - 2)
          suf = substr(p, RSTART + RLENGTH)
          sub(/^.* => /, "", mid)
          p = pre mid suf
        } else {
          sub(/^.* => /, "", p)
        }
      }
    }
    p ~ /(\.lockb?$|(^|\/)(package-lock\.json|npm-shrinkwrap\.json|pnpm-lock\.yaml|shrinkwrap\.yaml|go\.sum|Package\.resolved)$|\.snap$|\.generated\.|_pb2(_grpc)?\.pyi?$|\.pb\.go$)/ { next }
    { sum += $1 + $2 }
    END { print sum + 0 }
  '
}

MODE="${1:-help}"
if [[ "$MODE" != "help" && "$MODE" != "-h" && "$MODE" != "--help" && "$MODE" != "minors" ]]; then
  validate_reviewer_settings || exit 1
fi

case "$MODE" in
  plan|contract-spec|contract-spec-r2|contract-spec-r3|r1|contract-r1|r2|r3|continue-sealed|reset)
    if [[ "${LPR_BRANCH_LOCK_PID:-}" != "$$" ]] || [[ "${LPR_BRANCH_LOCK_DIR:-}" != "$STATE_DIR" ]] || ! ( : >&9 ) 2>/dev/null; then
      ensure_safe_state_dir "$STATE_DIR"
      mkdir -p "$STATE_DIR"
      ensure_safe_state_path "${STATE_DIR}/.branch.lock"
      acquire_branch_lock_exec "${STATE_DIR}/.branch.lock" "$SCRIPT_SELF" "$CALLER_PWD" "$@"
    fi
    ;;
esac

case "$MODE" in
  plan)
    RAW_PLAN="${2:?用法: scripts/local-peer-review.sh plan <plan.md>（跨模块架构/Wave 0 蓝图请用 contract-spec）}"
    if ! PLAN_FILE="$(resolve_input_file "$RAW_PLAN")"; then
      echo "ERROR: 找不到计划文档: $RAW_PLAN" >&2
      exit 1
    fi
    PLAN_REL="$(to_repo_rel_path "$PLAN_FILE" 2>/dev/null || true)"
    case "${PLAN_REL:-$RAW_PLAN}" in
      docs/specs/*|*contract-spec*|*contract_spec*)
        echo "ERROR: '${PLAN_REL:-$RAW_PLAN}' 属于跨模块架构或脊柱契约蓝图，严禁使用 30 秒轻量 plan 微审放水！" >&2
        echo "请改用挂载存量上下文的有状态契约深审: scripts/local-peer-review.sh contract-spec ${RAW_PLAN}" >&2
        exit 1
        ;;
    esac
    PLAN_CANDIDATE="${STATE_DIR}/.plan-candidate.md"
    rm -f "$PLAN_CANDIDATE"
    trap 'rm -f "${STATE_DIR}/.plan-candidate.md"' EXIT
    PLAN_CAND_SHA="$(plan_state_run "stage" "$STATE_DIR" "$PLAN_FILE" "$PLAN_CANDIDATE")"
    PLAN_PASS_MODE="$(plan_state_run "plan-mode" "$STATE_DIR")"
    PLAN_PROMPT="${STATE_DIR}/plan-prompt.txt"
    PLAN_OUT="${STATE_DIR}/plan-review.md"
    PLAN_LEDGER="${STATE_DIR}/plan-r1-ledger.md"
    if [[ "$PLAN_PASS_MODE" == "SEALED_R2" ]]; then
      {
        cat <<EOF
你是独立无状态只读架构评审员（Gate 0 · Plan 第 2 轮封账核销 / Sealed Plan Delta Verification）。
【封账免追诉与防泛化铁律 — 严禁移动球门！】
1. 你只能核查下方《第 1 轮计划封账账单》中已列出的 [P1]..[P3] 致命硬伤是否已在修订版计划中得到明确解决，以及修订版计划是否仍完整覆盖用户需求指北针（未静默删减或降级为纯文档建议）。
2. 严禁发明第 1 轮未提及的新假设、新边角料、非安全边界形式化证明或吹毛求疵的拆分品味！只要第 1 轮账单中的致命问题已合理解答或收口，必须直接输出 VERDICT: APPROVED。

输出格式要求：
- 仅当第 1 轮账单仍有未解决的致命硬伤时，按 [P1]..[P3] 列出残余项并在最后一行单独输出:
VERDICT: CHANGES_REQUESTED
- 若第 1 轮账单均已妥善解决，简述确认结论并在最后一行单独输出:
VERDICT: APPROVED

=== 第 1 轮计划封账账单 (plan-r1-ledger.md) ===
EOF
        cat "$PLAN_LEDGER"
        cat <<EOF

=== 修订后待核销计划文档 (${RAW_PLAN} | SHA256: ${PLAN_CAND_SHA}) ===
EOF
        cat "$PLAN_CANDIDATE"
      } > "$PLAN_PROMPT"
      echo "=== [Gate 0 · 单域 Plan 第 2 轮封账核销] 正在对照第 1 轮账单复核 ${RAW_PLAN} ==="
    else
      {
        cat <<EOF
你是独立无状态只读架构评审员（Fresh Stateless Read-Only Reviewer，零编码上下文偏见）。请用不超过 30 秒审阅下方单域常规实施计划（Plan 第 1 轮一次性封账微审），严禁讨论代码风格、命名品味、过度设计或对本地开发工具编造极端假设性并发故障。
仅围绕以下 4 个维度排查确凿的 P0/P1 致命架构硬伤（最多列出 3 条，若无致命硬伤直接放行）：
1. 接口契约、数据结构与调用边界是否存在明显自相矛盾或越界破坏跨模块共享契约（若触及跨模块契约/DB 表结构，才要求拆 contract-spine；单模块内部状态封装无需拆 contract-spine）？
2. 真实高频主路径的异常分支、并发幂等、事务回滚或鉴权边界是否有确凿致命遗漏（非安全边界工具遵循防泛化门槛，勿编造极端人工边角料）？
3. PR 切片是否合理可控（常规单层目标 <= 250 行、新子域/治理模块硬上限 <= 400 行且每层可独立编译测试逐层合入；单测与同步副本不计入核心逻辑上限）？
4. 需求指北针对齐：若计划包含用户核心需求/验收条款，每条核心目标是否都对应明确的可执行代码、脚本、测试或 CI 落地项（严禁将承诺的代码/CI 改造静默缩水或偷换为纯文档建议）？

输出格式要求：
- 若存在确凿 P0/P1 致命硬伤，按 [P1]..[P3] 编号给出具体修正建议（后续第 2 轮将严格以此封账核销，严禁移动球门），并在最后一行单独输出:
VERDICT: CHANGES_REQUESTED
- 若无致命硬伤，简述确认结论，并在最后一行单独输出:
VERDICT: APPROVED

=== 待审单域计划文档 (${RAW_PLAN} | SHA256: ${PLAN_CAND_SHA}) ===
EOF
        cat "$PLAN_CANDIDATE"
      } > "$PLAN_PROMPT"
      echo "=== [Gate 0 · 单域 Plan 30s 前置微审] 正在审阅 ${RAW_PLAN} ==="
    fi
    run_peer_llm "$PLAN_PROMPT" "$PLAN_OUT" "FAST"
    VERDICT="$(require_valid_verdict "$PLAN_OUT")"
    plan_state_run "publish" "$STATE_DIR" "$VERDICT" "${PLAN_REL:-$RAW_PLAN}" "$PLAN_CANDIDATE"
    trap - EXIT
    if [[ "$VERDICT" == "APPROVED" ]]; then
      rm -f "$PLAN_LEDGER"
    else
      cp -f "$PLAN_OUT" "$PLAN_LEDGER"
    fi
    if [[ "$VERDICT" == "APPROVED" ]]; then
      echo "[Plan 微审通过] 架构、切片与需求指北针已封存至 ${STATE_DIR}/plan-state.json (${PLAN_CAND_SHA:0:12})，后续 r1 将自动挂载强制对账。"
      exit 0
    else
      echo "[Plan 微审需修正] 已记录 PLAN_REJECTED 并撤销旧审批通行证，请在写业务代码前按 ${PLAN_OUT} 修正计划并重新获批。" >&2
      exit 1
    fi
    ;;

  contract-spec)
    RAW_SPEC="${2:?用法: scripts/local-peer-review.sh contract-spec <design-or-contract.md> [关联存量接口/Schema文件...]}"
    shift 2 || true
    if ! SPEC_FILE="$(resolve_input_file "$RAW_SPEC")"; then
      echo "ERROR: 找不到契约蓝图文档: $RAW_SPEC" >&2
      exit 1
    fi
    if ! SPEC_REL="$(to_repo_rel_path "$SPEC_FILE")"; then
      echo "ERROR: 契约蓝图必须位于当前仓库目录内且不得为符号链接: $RAW_SPEC" >&2
      exit 1
    fi
    SPEC_DIR="$(spec_state_dir_for "$SPEC_REL")"
    ensure_safe_state_dir "$SPEC_DIR"
    ensure_safe_state_path "${SPEC_DIR}/SPEC_APPROVED"
    mkdir -p "$SPEC_DIR"
    CUR_SPEC_HASH="$(file_sha256 "$SPEC_FILE")"

    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]] && [[ "$(cat "${SPEC_DIR}/SPEC_APPROVED")" == "$CUR_SPEC_HASH" ]]; then
      echo "[Info] 契约蓝图 '${SPEC_REL}' (${CUR_SPEC_HASH:0:12}) 已持有有效的 SPEC_APPROVED 印章，无需重复初审。"
      exit 0
    fi
    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]]; then
      echo "[Info] 检测到 '${SPEC_REL}' 在获批后发生了内容变更，旧 SPEC_APPROVED 印章自动失效，重新启动第 1 轮契约深审..."
      rm -f "${SPEC_DIR}/SPEC_APPROVED" "${SPEC_DIR}/spec-state.env" "${SPEC_DIR}/rebuttal.md" "${SPEC_DIR}/human-decisions.md" "${SPEC_DIR}"/spec-r*
    elif [[ -f "${SPEC_DIR}/spec-state.env" || -L "${SPEC_DIR}/spec-state.env" ]]; then
      safe_source_state_file "${SPEC_DIR}/spec-state.env"
      if [[ "${SPEC_HALTED_42:-0}" == "1" ]]; then
        echo "ERROR [契约蓝图深审硬熔断已激活]: '${SPEC_REL}' 已在第 ${SPEC_ROUND:-2} 轮触发硬熔断（详见 ${SPEC_LAST_VERDICT_FILE:-${SPEC_DIR}/spec-r2-verdict.md}）！" >&2
        echo "严禁重跑 contract-spec 绕过封账熔断！请交人类拍板（人类授权继续修订执行: scripts/local-peer-review.sh continue-sealed --human-approved ${SPEC_REL}）。" >&2
        exit 42
      elif [[ "${SPEC_ROUND:-0}" -ge 1 ]]; then
        echo "ERROR: '${SPEC_REL}' 已完成第 1 轮契约封账初审（账单已冻结于 ${SPEC_DIR}/spec-r1-ledger.md）！" >&2
        echo "修订蓝图后请直接运行增量核销: scripts/local-peer-review.sh ${SPEC_NEXT_CMD:-contract-spec-r2} ${SPEC_REL}" >&2
        exit 1
      fi
    fi

    if [[ -e "${SPEC_DIR}/human-decisions.md" || -L "${SPEC_DIR}/human-decisions.md" ]]; then
      ensure_safe_state_path "${SPEC_DIR}/human-decisions.md"
      rm -f "${SPEC_DIR}/human-decisions.md"
    fi
    SPEC_PROMPT="${SPEC_DIR}/spec-r1-prompt.txt"
    SPEC_LEDGER="${SPEC_DIR}/spec-r1-ledger.md"
    cp -f "$SPEC_FILE" "${SPEC_DIR}/spec-r1.snapshot.md"
    cp -f "$SPEC_FILE" "${SPEC_DIR}/spec-last.snapshot.md"
    {
      cat <<EOF
你是独立无状态只读首席架构契约审计官（Fresh Stateless Contract Auditor，深度封账重审模式 — 严禁按 30 秒微审敷衍放水！）。
项目契约与跨 Worktree 架构蓝图是所有后续并行开发的地基；一旦契约存在歧义、共享状态碰撞或漏定错误/兼容语义，下游多个 Worktree 将大规模返工。

请结合下方【存量仓库上下文】对【待审架构与脊柱契约蓝图 (${SPEC_REL})】逐项执行严苛的【六维脊柱契约必审红线】排查：
1. 【跨 Worktree 物理文件正交与防合并热点】：各并行子域的目录边界与扩展注册接缝是否物理隔离？是否存在多个子域必须同时高频修改同一个中心巨型 enum / match 分发器 / 路由表而未设计模块化分片或插件注册接缝的冲突隐患？
2. 【业务不变量与双态开关强类型唯一收口（Parse, Don't Validate）】：前缀剥离/ID 规范化、单位/时区/金额精度、三态空值（未传 vs null vs 空串）、合法状态机跃迁是否在契约层定义为唯一受控强类型（Newtype）或单一解析函数？严禁把“裸字符串/裸数值 + 布尔兼容开关”丢给下游各模块各自手写 if 判断！
3. 【前后向线级兼容与 Expand-Contract 演进】：跨进程/前后端 DTO、Tauri IPC 命令签名、HTTP/RPC/Proto 报文字段命名策略（camelCase/snake_case）、缺省值容错、未知枚举兜底是否与存量代码一致且向后兼容？DB Migration 是否满足零锁表可回滚（严禁无默认值直接新增 NOT NULL 列或破坏性删改在用列）？
4. 【失败分类、幂等、超时取消与并发所有权】：是否显式定义了结构化错误码枚举（严格区分可重试瞬态错误与不可重试终态错误）、写操作跨边界幂等键或乐观锁版本号（revision/CAS）、超时取消传播及锁持有边界（严禁跨异步 I/O 持锁）？
5. 【Wave 1 / contract-spine 契约黄金单测计划完备性】：蓝图是否明确规划了契约层必带的自动化契约测试（DTO/IPC 序列化往返黄金快照单测、旧版缺省报文反序列化兼容单测、契约强类型正反双态单测、DB Migration 实跑校验）？缺少契约测试方案必须打回！
6. 【未完成能力零泄漏围栏与切片可合入性】：未完成特性是否全部收束在默认 false 的 Feature Flag 或显式返回受控错误的 TODO(stub) 围栏内？后续 Wave 切片是否满足每层核心逻辑 <= 250 行（新子域上限 400 行）且由底向上每层可独立绿灯合入主干？

【评审纪律与输出格式】：
- 严禁挑刺排版措辞或纯主观命名偏好；仅针对上述六维地基隐患一次性封账列出最多 8 条 P0/P1 架构阻断项，按 [C1]..[C8] 独立成行编号，写明「冲突点/漏点 + 对下游并行开发的破坏机制 + 精确契约修订要求」。未在本轮列出的未改动章节，后续复审一律封账免追诉！
- 仓库 REVIEW.md 宪章参考如下：
EOF
      [[ -f "${REPO_ROOT}/REVIEW.md" ]] && cat "${REPO_ROOT}/REVIEW.md"
      printf '\n=== 存量仓库架构与关联源码上下文 ===\n'
    } > "$SPEC_PROMPT"
    append_safe_repo_context_files "$SPEC_PROMPT" "$SPEC_FILE" "$@"
    {
      cat <<EOF

=== 待审架构与脊柱契约蓝图 (${SPEC_REL}) ===
EOF
      cat "$SPEC_FILE"
      cat <<'EOF'

请输出六维契约审查账单，并在末尾最后两行严格输出阻断项总数与判定标记：
BLOCKER_COUNT: <0到8的整数>
VERDICT: APPROVED
（或当存在 P0/P1 契约阻断项时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } >> "$SPEC_PROMPT"

    echo "=== [Gate 0 · 脊柱契约蓝图六维深审 R1] 正在深度审阅 ${SPEC_REL}（已挂载仓库上下文） ==="
    run_peer_llm "$SPEC_PROMPT" "$SPEC_LEDGER" "DEEP"
    VERDICT="$(require_valid_verdict "$SPEC_LEDGER")"
    if [[ "$VERDICT" == "APPROVED" ]]; then
      SPEC_CNT=0
      SPEC_NEXT="DONE"
    else
      SPEC_CNT="$(parse_r1_blocker_count "$SPEC_LEDGER")"
      SPEC_NEXT="contract-spec-r2"
    fi
    {
      printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
      printf 'SPEC_R1_SHA256=%q\n' "$CUR_SPEC_HASH"
      printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
      printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_LEDGER"
      printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' ""
      printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' ""
      printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' ""
      printf 'SPEC_BLOCKER_COUNT=%d\n' "$SPEC_CNT"
      printf 'SPEC_ROUND=1\n'
      printf 'SPEC_MAX_ROUNDS=2\n'
      printf 'SPEC_HALTED_42=0\n'
      printf 'SPEC_NEXT_CMD=%q\n' "$SPEC_NEXT"
      printf 'SPEC_R1_VERDICT=%q\n' "$VERDICT"
    } > "${SPEC_DIR}/spec-state.env"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      echo "$CUR_SPEC_HASH" > "${SPEC_DIR}/SPEC_APPROVED"
      echo "[契约蓝图深审一次通过] 已签发绑定蓝图内容哈希的 SPEC_APPROVED 印章 (${CUR_SPEC_HASH:0:12})！"
      exit 0
    else
      rm -f "${SPEC_DIR}/SPEC_APPROVED"
      echo "[契约蓝图深审待修] 共锁定 ${SPEC_CNT} 项契约地基阻断项至 ${SPEC_LEDGER}。" >&2
      echo "请按账单直接修订 ${SPEC_REL} 补齐契约边界与测试设计，然后执行封账复审: scripts/local-peer-review.sh contract-spec-r2 ${SPEC_REL}" >&2
      exit 1
    fi
    ;;

  contract-spec-r2)
    RAW_SPEC="${2:?用法: scripts/local-peer-review.sh contract-spec-r2 <design-or-contract.md> [关联存量文件...]}"
    shift 2 || true
    if ! SPEC_FILE="$(resolve_input_file "$RAW_SPEC")" || ! SPEC_REL="$(to_repo_rel_path "$SPEC_FILE")"; then
      echo "ERROR: 找不到有效的仓库内契约蓝图文档: $RAW_SPEC" >&2
      exit 1
    fi
    SPEC_DIR="$(spec_state_dir_for "$SPEC_REL")"
    ensure_safe_state_dir "$SPEC_DIR"
    ensure_safe_state_path "${SPEC_DIR}/SPEC_APPROVED"
    CUR_SPEC_HASH="$(file_sha256 "$SPEC_FILE")"
    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]] && [[ "$(cat "${SPEC_DIR}/SPEC_APPROVED")" == "$CUR_SPEC_HASH" ]]; then
      echo "[Info] 契约蓝图 '${SPEC_REL}' 已持有有效的 SPEC_APPROVED 印章。"
      exit 0
    fi
    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]]; then
      echo "ERROR: 契约蓝图 '${SPEC_REL}' 曾获批 SPEC_APPROVED，但此后内容又发生了修改！请重新执行第 1 轮契约深审: scripts/local-peer-review.sh contract-spec ${SPEC_REL}" >&2
      exit 1
    fi
    if [[ ! -f "${SPEC_DIR}/spec-state.env" ]] || [[ ! -f "${SPEC_DIR}/spec-r1-ledger.md" ]]; then
      echo "ERROR: 未找到 '${SPEC_REL}' 的第 1 轮契约深审账单，请先执行: scripts/local-peer-review.sh contract-spec ${SPEC_REL}" >&2
      exit 1
    fi
    safe_source_state_file "${SPEC_DIR}/spec-state.env"
    if [[ "${SPEC_HALTED_42:-0}" == "1" ]]; then
      echo "ERROR [契约蓝图深审硬熔断已激活]: '${SPEC_REL}' 已在第 ${SPEC_ROUND:-2} 轮触发硬熔断（详见 ${SPEC_LAST_VERDICT_FILE}）！请交人类拍板。" >&2
      exit 42
    fi
    if (( ${SPEC_ROUND:-0} >= 2 )); then
      echo "ERROR: 第 2 轮契约蓝图核销已完成，请直接运行: scripts/local-peer-review.sh ${SPEC_NEXT_CMD:-contract-spec-r3} ${SPEC_REL}" >&2
      exit 1
    fi

    CUR_SPEC_REB="$(spec_rebuttal_cksum "$SPEC_DIR")"
    PURE_SPEC_REBUTTAL=0
    if [[ "$CUR_SPEC_HASH" == "${SPEC_R1_SHA256:-}" ]]; then
      if [[ -z "$CUR_SPEC_REB" ]] || [[ "$CUR_SPEC_REB" == "${SPEC_CONSUMED_REBUTTAL_CKSUM:-}" ]]; then
        echo "ERROR: 契约蓝图 '${SPEC_REL}' 内容未发生任何修改（若确属误报申诉，请将依据写入 ${SPEC_DIR}/rebuttal.md 后再跑 contract-spec-r2）。" >&2
        exit 1
      fi
      PURE_SPEC_REBUTTAL=1
    fi

    SPEC_DIFF="${SPEC_DIR}/spec-r2.diff"
    diff -u "${SPEC_DIR}/spec-r1.snapshot.md" "$SPEC_FILE" > "$SPEC_DIFF" || true
    SPEC_R2_PROMPT="${SPEC_DIR}/spec-r2-prompt.txt"
    SPEC_R2_OUT="${SPEC_DIR}/spec-r2-verdict.md"
    {
      cat <<EOF
你是独立无状态只读首席架构契约审计官（第 2 轮：契约蓝图封账账单增量核销 / Sealed Spec Delta Verification）。
待审蓝图: ${SPEC_REL} | R1 初始契约阻断数: ${SPEC_BLOCKER_COUNT:-1}

【封账核销纪律 — 严禁移动球门】：
1. 逐条核销下方《第 1 轮契约深审账单》中的 [C1]..[Ck] 是否已在修订版蓝图中彻底闭环明确（或被合理申诉证据证伪），必须按 "- [C1]: RESOLVED" 或 "- [C1]: UNRESOLVED (仍缺失的具体契约定义)" 逐项标明；
2. 检查本次蓝图修订增量本身是否引入了新的自相矛盾或破坏性契约漏洞；严禁对 R1 未报错的未改动章节追加新挑刺！
3. 若未核销项涉及业务产品目标根本冲突或必须破坏外部已发布协议需人类拍板，将 ESCALATION_REASON 标为 ARCH_CONTRACT_CONFLICT；若同一契约校验/启发式规则已连续 2 轮出现同构边角料，将 ESCALATION_REASON 标为 ISOMORPHIC_STOP_LOSS 立即触发架构止损熔断；否则标为 NONE。

=== 第 1 轮契约深审封账账单 (spec-r1-ledger.md) ===
EOF
      cat "${SPEC_DIR}/spec-r1-ledger.md"
      cat <<'EOF'

=== 架构申诉说明 (如有) ===
EOF
      if [[ -f "${SPEC_DIR}/rebuttal.md" ]]; then cat "${SPEC_DIR}/rebuttal.md"; else echo "（无申诉说明）"; fi
      cat <<'EOF'

=== 本轮契约蓝图修订 Diff ===
EOF
      cat "$SPEC_DIFF"
      printf '\n=== 存量仓库上下文核对 ===\n'
    } > "$SPEC_R2_PROMPT"
    append_safe_repo_context_files "$SPEC_R2_PROMPT" "$SPEC_FILE" "$@"
    {
      cat <<EOF

=== 修订后完整契约蓝图全文 (${SPEC_REL}) ===
EOF
      cat "$SPEC_FILE"
      cat <<'EOF'

请逐条输出 [C1]..[Ck] 的 RESOLVED / UNRESOLVED 核销结论，并在末尾最后四行严格输出：
UNRESOLVED_COUNT: <剩余未解决的R1契约阻断项整数>
NEW_REGRESSIONS: <本次修订新引入的确凿P0/P1契约缺陷整数>
ESCALATION_REASON: <NONE 或 ARCH_CONTRACT_CONFLICT 或 ISOMORPHIC_STOP_LOSS>
VERDICT: APPROVED
（或当 UNRESOLVED_COUNT + NEW_REGRESSIONS > 0 时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } >> "$SPEC_R2_PROMPT"

    echo "=== [Gate 0 · 脊柱契约蓝图深审 R2 封账核销] 正在核验 ${SPEC_REL} ==="
    run_peer_llm "$SPEC_R2_PROMPT" "$SPEC_R2_OUT" "DEEP"
    VERDICT="$(require_valid_verdict "$SPEC_R2_OUT")"
    cp -f "$SPEC_FILE" "${SPEC_DIR}/spec-last.snapshot.md"
    IFS='|' read -r UNRES_C NEW_REG_C ESC_C <<< "$(parse_r2_convergence "$SPEC_R2_OUT" "${SPEC_BLOCKER_COUNT:-1}")"

    if [[ "$VERDICT" == "APPROVED" && "$ESC_C" == "NONE" ]]; then
      {
        printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
        printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
        printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R2_OUT"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
        printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "${SPEC_APPROVED_DECISION_CKSUM:-}"
        printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "${SPEC_CONSUMED_DECISION_CKSUM:-}"
        printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
        printf 'SPEC_ROUND=2\n'
        printf 'SPEC_MAX_ROUNDS=2\n'
        printf 'SPEC_HALTED_42=0\n'
        printf 'SPEC_NEXT_CMD=%q\n' "DONE"
        printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R2_VERDICT=%q\n' "$VERDICT"
      } > "${SPEC_DIR}/spec-state.env"
      echo "$CUR_SPEC_HASH" > "${SPEC_DIR}/SPEC_APPROVED"
      echo "[契约蓝图 R2 核销通过] 已签发绑定最新蓝图哈希的 SPEC_APPROVED 印章 (${CUR_SPEC_HASH:0:12})！"
      exit 0
    else
      rm -f "${SPEC_DIR}/SPEC_APPROVED"
      TOT_REM_C=$(( UNRES_C + NEW_REG_C ))
      CAN_SPEC_R3=0
      SPEC_HALT_WHY=""
      if [[ "$ESC_C" == "ARCH_CONTRACT_CONFLICT" ]]; then
        SPEC_HALT_WHY="涉及跨系统/外部协议根本冲突 (ARCH_CONTRACT_CONFLICT)"
      elif [[ "$ESC_C" == "ISOMORPHIC_STOP_LOSS" ]]; then
        SPEC_HALT_WHY="同一契约校验/启发式规则连续 2 轮出现同构边角料，触发架构止损熔断 (ISOMORPHIC_STOP_LOSS)"
      elif [[ "$PURE_SPEC_REBUTTAL" == "1" ]]; then
        SPEC_HALT_WHY="未修订蓝图仅提交申诉且被独立架构审计驳回"
      elif (( TOT_REM_C < ${SPEC_BLOCKER_COUNT:-1} )); then
        CAN_SPEC_R3=1
      elif (( ${SPEC_BLOCKER_COUNT:-1} == 1 && UNRES_C == 1 && NEW_REG_C == 0 )); then
        CAN_SPEC_R3=1
      else
        SPEC_HALT_WHY="契约账单未呈单调收敛 (R1=${SPEC_BLOCKER_COUNT:-1} -> R2未核销=${UNRES_C} + 新增缺陷=${NEW_REG_C})"
      fi

      if (( CAN_SPEC_R3 == 1 )); then
        {
          printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
          printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
          printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
          printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R2_OUT"
          printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
          printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "${SPEC_APPROVED_DECISION_CKSUM:-}"
          printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "${SPEC_CONSUMED_DECISION_CKSUM:-}"
          printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
          printf 'SPEC_ROUND=2\n'
          printf 'SPEC_MAX_ROUNDS=3\n'
          printf 'SPEC_HALTED_42=0\n'
          printf 'SPEC_NEXT_CMD=%q\n' "contract-spec-r3"
          printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
          printf 'SPEC_R2_VERDICT=%q\n' "$VERDICT"
        } > "${SPEC_DIR}/spec-state.env"
        echo "[契约蓝图 R2 单调收敛 · 自动解锁 R3 收口] 残余 ${UNRES_C} 项待收口（详见 ${SPEC_R2_OUT}）。请直接补齐残余契约细节后运行: scripts/local-peer-review.sh contract-spec-r3 ${SPEC_REL}" >&2
        exit 1
      else
        {
          printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
          printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
          printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
          printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R2_OUT"
          printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
          printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "${SPEC_APPROVED_DECISION_CKSUM:-}"
          printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "${SPEC_CONSUMED_DECISION_CKSUM:-}"
          printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
          printf 'SPEC_ROUND=2\n'
          printf 'SPEC_MAX_ROUNDS=2\n'
          printf 'SPEC_HALTED_42=1\n'
          printf 'SPEC_NEXT_CMD=%q\n' "HALTED"
          printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
          printf 'SPEC_R2_VERDICT=%q\n' "$VERDICT"
        } > "${SPEC_DIR}/spec-state.env"
        echo "ERROR [契约蓝图 R2 硬熔断触发]: ${SPEC_HALT_WHY}（详见 ${SPEC_R2_OUT}）！请立即停机交人类架构师拍板（人类授权续审执行: scripts/local-peer-review.sh continue-sealed --human-approved ${SPEC_REL}）。" >&2
        exit 42
      fi
    fi
    ;;

  contract-spec-r3)
    RAW_SPEC="${2:?用法: scripts/local-peer-review.sh contract-spec-r3 <design-or-contract.md> [关联存量文件...]}"
    shift 2 || true
    if ! SPEC_FILE="$(resolve_input_file "$RAW_SPEC")" || ! SPEC_REL="$(to_repo_rel_path "$SPEC_FILE")"; then
      echo "ERROR: 找不到有效的仓库内契约蓝图文档: $RAW_SPEC" >&2
      exit 1
    fi
    SPEC_DIR="$(spec_state_dir_for "$SPEC_REL")"
    ensure_safe_state_dir "$SPEC_DIR"
    ensure_safe_state_path "${SPEC_DIR}/SPEC_APPROVED"
    CUR_SPEC_HASH="$(file_sha256 "$SPEC_FILE")"
    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]] && [[ "$(cat "${SPEC_DIR}/SPEC_APPROVED")" == "$CUR_SPEC_HASH" ]]; then
      echo "[Info] 契约蓝图 '${SPEC_REL}' 已持有有效的 SPEC_APPROVED 印章。"
      exit 0
    fi
    if [[ -f "${SPEC_DIR}/SPEC_APPROVED" ]]; then
      echo "ERROR: 契约蓝图 '${SPEC_REL}' 曾获批 SPEC_APPROVED，但此后内容又发生了修改！请重新执行第 1 轮契约深审: scripts/local-peer-review.sh contract-spec ${SPEC_REL}" >&2
      exit 1
    fi
    if [[ ! -f "${SPEC_DIR}/spec-state.env" ]] || [[ ! -f "${SPEC_DIR}/spec-r1-ledger.md" ]]; then
      echo "ERROR: 未找到 '${SPEC_REL}' 的第 1 轮契约账单，请先执行 contract-spec。" >&2
      exit 1
    fi
    safe_source_state_file "${SPEC_DIR}/spec-state.env"
    if (( ${SPEC_ROUND:-0} < 2 )); then
      echo "ERROR: 尚未完成 contract-spec-r2，请先执行: scripts/local-peer-review.sh contract-spec-r2 ${SPEC_REL}" >&2
      exit 1
    fi
    if [[ "${SPEC_HALTED_42:-0}" == "1" ]] || (( ${SPEC_ROUND:-2} >= ${SPEC_MAX_ROUNDS:-2} )); then
      echo "ERROR [契约蓝图深审硬熔断已触发]: '${SPEC_REL}' 已达当前封账核销上限 (第 ${SPEC_ROUND} 轮) 仍未闭环！请交人类检视 ${SPEC_LAST_VERDICT_FILE} 拍板。" >&2
      exit 42
    fi
    CUR_SPEC_REB="$(spec_rebuttal_cksum "$SPEC_DIR")"
    CUR_SPEC_DEC="$(spec_decision_cksum "$SPEC_DIR")"
    REG_SPEC_DEC="${SPEC_APPROVED_DECISION_CKSUM:-}"
    if [[ -n "$CUR_SPEC_DEC" && -z "$REG_SPEC_DEC" ]]; then
      echo "ERROR: 检测到未经 continue-sealed --human-approved --decision 登记的 ${SPEC_DIR}/human-decisions.md（本次未扣减轮次）！严禁绕过人类拍板流程私写裁决文件。" >&2
      exit 1
    fi
    if [[ -n "$REG_SPEC_DEC" && "$CUR_SPEC_DEC" != "$REG_SPEC_DEC" ]]; then
      echo "ERROR: ${SPEC_DIR}/human-decisions.md 内容与 continue-sealed --human-approved 登记校验值不一致（疑似被私改或缺失，本次未扣减轮次）！严禁篡改人类拍板裁决文件。" >&2
      exit 1
    fi
    HAS_NEW_SPEC_REB=0
    [[ -n "$CUR_SPEC_REB" && "$CUR_SPEC_REB" != "${SPEC_CONSUMED_REBUTTAL_CKSUM:-}" ]] && HAS_NEW_SPEC_REB=1
    HAS_NEW_SPEC_DEC=0
    [[ -n "$REG_SPEC_DEC" && "$CUR_SPEC_DEC" == "$REG_SPEC_DEC" && "$CUR_SPEC_DEC" != "${SPEC_CONSUMED_DECISION_CKSUM:-}" ]] && HAS_NEW_SPEC_DEC=1
    if [[ "$CUR_SPEC_HASH" == "${SPEC_LAST_SHA256:-}" ]] && (( HAS_NEW_SPEC_REB == 0 && HAS_NEW_SPEC_DEC == 0 )); then
      echo "ERROR: 契约蓝图 '${SPEC_REL}' 相较上一轮未发生任何修改（且 rebuttal.md 与人类 --decision 裁决均未更新，本次未扣减轮次）。" >&2
      exit 1
    fi

    NEXT_SPEC_ROUND=$(( SPEC_ROUND + 1 ))
    SPEC_STEP_DIFF="${SPEC_DIR}/spec-r${NEXT_SPEC_ROUND}-step.diff"
    SPEC_CUM_DIFF="${SPEC_DIR}/spec-r${NEXT_SPEC_ROUND}-cumulative.diff"
    diff -u "${SPEC_DIR}/spec-last.snapshot.md" "$SPEC_FILE" > "$SPEC_STEP_DIFF" || true
    diff -u "${SPEC_DIR}/spec-r1.snapshot.md" "$SPEC_FILE" > "$SPEC_CUM_DIFF" || true
    SPEC_R3_PROMPT="${SPEC_DIR}/spec-r${NEXT_SPEC_ROUND}-prompt.txt"
    SPEC_R3_OUT="${SPEC_DIR}/spec-r${NEXT_SPEC_ROUND}-verdict.md"
    {
      cat <<EOF
你是独立无状态只读首席架构契约审计官（第 ${NEXT_SPEC_ROUND} 轮：契约蓝图残余尾项终审收口 / Final Sealed Spec Verification）。
【终审封账免追诉铁律】：所有在前序核销记录中已标为 RESOLVED 的 [Ci] 契约项永久销号免追诉，严禁翻案！本轮仅核查上一轮残留的 UNRESOLVED 尾项是否在本次修订中彻底闭环，以及本次修订是否引入与存量仓库冲突的新契约矛盾。若下方存在《人类开发者权威拍板裁决》，其优先级高于第 1 轮原始账单中与之冲突的旧要求，凡已被人类降级或收窄范围的条款必须直接标为 RESOLVED。
EOF
      if [[ -n "$REG_SPEC_DEC" && "$CUR_SPEC_DEC" == "$REG_SPEC_DEC" && -s "${SPEC_DIR}/human-decisions.md" ]]; then
        cat <<'EOF'

=== 人类开发者权威拍板裁决 (human-decisions.md — 最高优先级约束，无状态评审员必须严格服从！) ===
EOF
        cat "${SPEC_DIR}/human-decisions.md"
      fi
      cat <<'EOF'

=== 第 1 轮契约深审账单 ===
EOF
      cat "${SPEC_DIR}/spec-r1-ledger.md"
      for (( sp_i=2; sp_i<=SPEC_ROUND; sp_i++ )); do
        if [[ -f "${SPEC_DIR}/spec-r${sp_i}-verdict.md" ]]; then
          printf '\n=== 第 %d 轮契约核销记录 (已标 RESOLVED 项永久免追诉) ===\n' "$sp_i"
          cat "${SPEC_DIR}/spec-r${sp_i}-verdict.md"
        fi
      done
      printf '\n=== 架构申诉说明 (如有) ===\n'
      if [[ -f "${SPEC_DIR}/rebuttal.md" ]]; then cat "${SPEC_DIR}/rebuttal.md"; else echo "（无申诉说明）"; fi
      printf '\n=== 本轮新增修订 Diff ===\n'
      if [[ -s "$SPEC_STEP_DIFF" ]]; then cat "$SPEC_STEP_DIFF"; else echo "（本轮未修改蓝图正文，请结合上方人类拍板裁决与架构申诉说明核对）"; fi
      printf '\n=== 自 R1 以来的累计蓝图修订 Diff ===\n'
      cat "$SPEC_CUM_DIFF"
      printf '\n=== 存量仓库上下文核对 ===\n'
    } > "$SPEC_R3_PROMPT"
    append_safe_repo_context_files "$SPEC_R3_PROMPT" "$SPEC_FILE" "$@"
    {
      printf '\n=== 最新完整契约蓝图全文 (%s) ===\n' "$SPEC_REL"
      cat "$SPEC_FILE"
      cat <<'EOF'

请仅针对上一轮残余契约尾项给出核销结论，并在最后一行单独输出精确判定标记（二选一）：
VERDICT: APPROVED
或
VERDICT: CHANGES_REQUESTED
EOF
    } >> "$SPEC_R3_PROMPT"

    echo "=== [Gate 0 · 脊柱契约蓝图深审 R${NEXT_SPEC_ROUND} 终审收口] 正在审阅 ${SPEC_REL} ==="
    run_peer_llm "$SPEC_R3_PROMPT" "$SPEC_R3_OUT" "FAST"
    VERDICT="$(require_valid_verdict "$SPEC_R3_OUT")"
    cp -f "$SPEC_FILE" "${SPEC_DIR}/spec-last.snapshot.md"
    if [[ "$VERDICT" == "APPROVED" ]]; then
      {
        printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
        printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
        printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R3_OUT"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
        printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "$REG_SPEC_DEC"
        printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "$CUR_SPEC_DEC"
        printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
        printf 'SPEC_ROUND=%d\n' "$NEXT_SPEC_ROUND"
        printf 'SPEC_MAX_ROUNDS=%d\n' "${SPEC_MAX_ROUNDS:-3}"
        printf 'SPEC_HALTED_42=0\n'
        printf 'SPEC_NEXT_CMD=%q\n' "DONE"
        printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R2_VERDICT=%q\n' "${SPEC_R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R3_VERDICT=%q\n' "$VERDICT"
      } > "${SPEC_DIR}/spec-state.env"
      echo "$CUR_SPEC_HASH" > "${SPEC_DIR}/SPEC_APPROVED"
      echo "[契约蓝图 R${NEXT_SPEC_ROUND} 收口通过] 已签发绑定最新蓝图哈希的 SPEC_APPROVED 印章 (${CUR_SPEC_HASH:0:12})！"
      exit 0
    else
      rm -f "${SPEC_DIR}/SPEC_APPROVED"
      {
        printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
        printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
        printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R3_OUT"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
        printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "$REG_SPEC_DEC"
        printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "$CUR_SPEC_DEC"
        printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
        printf 'SPEC_ROUND=%d\n' "$NEXT_SPEC_ROUND"
        printf 'SPEC_MAX_ROUNDS=%d\n' "${SPEC_MAX_ROUNDS:-3}"
        printf 'SPEC_HALTED_42=1\n'
        printf 'SPEC_NEXT_CMD=%q\n' "HALTED"
        printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R2_VERDICT=%q\n' "${SPEC_R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R3_VERDICT=%q\n' "$VERDICT"
      } > "${SPEC_DIR}/spec-state.env"
      echo "ERROR [契约蓝图终审硬熔断触发]: 第 ${NEXT_SPEC_ROUND} 轮收口仍未通过（详见 ${SPEC_R3_OUT}）！请立即停机交人类架构师拍板。" >&2
      exit 42
    fi
    ;;

  contract-r1|r1)
    FORCE_CONTRACT_MODE=0
    [[ "$MODE" == "contract-r1" ]] && FORCE_CONTRACT_MODE=1
    EXPLICIT_PARENT="${2:-}"
    SAVED_PARENT=""
    SAVED_REVIEW_MODE=""
    for env_src in "${STATE_DIR}/sticky.env" "${STATE_DIR}/state.env"; do
      [[ -e "$env_src" || -L "$env_src" ]] || continue
      ensure_safe_state_path "$env_src"
      [[ -f "$env_src" ]] || continue
      if [[ -z "$SAVED_PARENT" ]]; then
        SAVED_PARENT="$(
          safe_source_state_file "$env_src" 2>/dev/null || true
          printf '%s' "${PARENT_REF:-${STICKY_PARENT_REF:-}}"
        )"
      fi
      if [[ "$SAVED_REVIEW_MODE" != "contract" ]]; then
        CAND_MODE="$(
          safe_source_state_file "$env_src" 2>/dev/null || true
          printf '%s' "${REVIEW_MODE:-${STICKY_REVIEW_MODE:-}}"
        )"
        [[ -n "$CAND_MODE" ]] && SAVED_REVIEW_MODE="$CAND_MODE"
      fi
    done
    if [[ -n "$EXPLICIT_PARENT" ]]; then
      SAVED_PARENT=""
    fi
    if [[ -n "$EXPLICIT_PARENT" ]]; then
      PARENT_REF="$EXPLICIT_PARENT"
    elif [[ -n "$SAVED_PARENT" ]] && git rev-parse --verify --quiet "${SAVED_PARENT}^{commit}" >/dev/null; then
      PARENT_REF="$SAVED_PARENT"
    else
      PARENT_REF="$(detect_trunk_ref)"
    fi
    require_clean_tracked_tree

    if is_head_approved; then
      echo "[Info] 当前 HEAD ($(git rev-parse --short HEAD)) 已持有有效的本地 APPROVED 通行证，无需重复初审。"
      exit 0
    fi

    if [[ ! -f "${STATE_DIR}/APPROVED" ]] && [[ -f "${STATE_DIR}/state.env" || -L "${STATE_DIR}/state.env" ]]; then
      ensure_safe_state_path "${STATE_DIR}/state.env"
      OLD_STATE_SNAPSHOT=""
      OLD_STATE_RC=0
      OLD_STATE_SNAPSHOT="$(
        safe_source_state_file "${STATE_DIR}/state.env" || exit 1
        printf '%s|%s|%s|%s|%s|%s' "${HALTED_42:-0}" "${ROUND_COUNT:-0}" "${NEXT_CMD:-r2}" "${LAST_VERDICT_FILE:-${STATE_DIR}/r2-verdict.md}" "${PLAN_BOUND_REV:-0}" "${PLAN_BOUND_SHA:-}"
      )" || OLD_STATE_RC=$?
      if (( OLD_STATE_RC != 0 )) || [[ -z "$OLD_STATE_SNAPSHOT" ]]; then
        echo "ERROR: 读取旧封账会话状态失败（${STATE_DIR}/state.env 损坏或包含非法内容），拒绝重启 R1 以防覆盖原封账账单或绕过熔断！" >&2
        exit 1
      fi
      IFS='|' read -r OLD_HALTED_42 OLD_ROUND_COUNT OLD_NEXT_CMD OLD_LAST_VERDICT OLD_PLAN_BOUND_REV OLD_PLAN_BOUND_SHA <<< "$OLD_STATE_SNAPSHOT"
      if [[ "${OLD_HALTED_42:-0}" == "1" ]]; then
        echo "ERROR [封账评审硬熔断已激活]: 当前分支已在第 ${OLD_ROUND_COUNT:-2} 轮触发硬熔断（详见 ${OLD_LAST_VERDICT:-${STATE_DIR}/r2-verdict.md}）！" >&2
        echo "严禁重跑 r1 绕过封账熔断！请立即停机交人类开发者拍板（人类授权继续修补执行 continue-sealed --human-approved，推翻重做才执行 reset）。" >&2
        exit 42
      elif [[ "${OLD_ROUND_COUNT:-0}" -ge 1 ]]; then
        if plan_state_run "is-plan-rebased" "$STATE_DIR" "${OLD_PLAN_BOUND_REV:-0}" "${OLD_PLAN_BOUND_SHA:-}"; then
          echo "[Info] 检测到新获批的计划版本（需求指北针已更新），正在清理旧封账会话并基于父基线 ${PARENT_REF} 重新执行对齐最新计划的 R1 初审..."
          rm -f "${STATE_DIR}/state.env" "${STATE_DIR}/rebuttal.md" "${STATE_DIR}/human-decisions.md" "${STATE_DIR}"/r*-*
        else
          echo "ERROR: 当前分支已完成第 1 轮封账初审（账单已冻结于 ${STATE_DIR}/r1-ledger.md）！" >&2
          echo "为防止评审员移动球门，修复后请直接运行增量核销: scripts/local-peer-review.sh ${OLD_NEXT_CMD:-r2}" >&2
          echo "（严禁擅自执行 reset 摧毁封账保护；仅在架构推翻重做且获人类确认时才执行 reset）" >&2
          exit 1
        fi
      fi
    fi

    if ! git rev-parse --verify --quiet "${PARENT_REF}^{commit}" >/dev/null; then
      echo "ERROR: 找不到有效的父基线引用 '${PARENT_REF}'，请检查父分支名称或先执行 git fetch origin。" >&2
      exit 1
    fi

    if (( FORCE_CONTRACT_MODE == 1 )) || [[ "$SAVED_REVIEW_MODE" == "contract" ]]; then
      STICKY_MODE_TO_SAVE="contract"
    else
      STICKY_MODE_TO_SAVE="${SAVED_REVIEW_MODE:-}"
    fi
    {
      printf 'STICKY_PARENT_REF=%q\n' "$PARENT_REF"
      printf 'STICKY_REVIEW_MODE=%q\n' "$STICKY_MODE_TO_SAVE"
    } > "${STATE_DIR}/sticky.env"

    if [[ -f "${STATE_DIR}/APPROVED" ]]; then
      echo "[Info] 检测到在旧 APPROVED 快照之后又新增了提交，旧通行证自动失效，正在基于父基线 ${PARENT_REF} 重新执行 R1 封账初审..."
      rm -f "${STATE_DIR}/APPROVED" "${STATE_DIR}/state.env" "${STATE_DIR}/rebuttal.md" "${STATE_DIR}/human-decisions.md" "${STATE_DIR}"/r*-*
    fi

    run_deterministic_preflight

    MERGE_BASE="$(git merge-base "$PARENT_REF" HEAD)"
    PRE_FIX_SHA="$(git rev-parse HEAD)"
    DIFF_FILE="${STATE_DIR}/r1.diff"
    write_filtered_diff "$MERGE_BASE" "HEAD" "$DIFF_FILE"

    if [[ "$MERGE_BASE" == "$PRE_FIX_SHA" ]]; then
      echo "ERROR: 当前 HEAD (${PRE_FIX_SHA:0:7}) 相对于父基线 '${PARENT_REF}' 没有任何新提交（请确认未误传当前分支名作为父分支，且已完成本层 git commit）！" >&2
      exit 1
    fi

    require_approved_specs_before_code_r1 "$MERGE_BASE" "HEAD"
    check_diff_hygiene_and_secrets "$MERGE_BASE" "HEAD"

    CONTRACT_HIT_LIST="$(list_hit_contract_paths "$MERGE_BASE" "HEAD")"
    REVIEW_MODE="standard"
    if (( FORCE_CONTRACT_MODE == 1 )) || [[ "${SAVED_REVIEW_MODE:-}" == "contract" ]] || [[ "${REVIEW_PROFILE:-}" == "contract" ]] || [[ -n "$CONTRACT_HIT_LIST" ]]; then
      REVIEW_MODE="contract"
    else
      case "$CURRENT_BRANCH" in
        contract/*|contract-*|spine/*|*/contract-spine*) REVIEW_MODE="contract" ;;
      esac
    fi
    CONTRACT_HIT_SUMMARY="$(printf '%s' "$CONTRACT_HIT_LIST" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    MAX_R1_BLOCKERS=5
    if [[ "$REVIEW_MODE" == "contract" ]]; then
      MAX_R1_BLOCKERS=8
      echo "[Contract Deep-Audit] 已启用【六维脊柱契约深审模式】（触发源: ${MODE}${CONTRACT_HIT_SUMMARY:+ | 命中路径: ${CONTRACT_HIT_SUMMARY}}）！"
    fi

    if [[ ! -s "$DIFF_FILE" ]]; then
      plan_state_run "check-approval-allowed" "$STATE_DIR" || {
        echo "ERROR: 当前分支计划状态异常或处于 PLAN_REJECTED，禁止签发锁文件豁免通行证！" >&2
        exit 1
      }
      if plan_state_run "has-approved-plan" "$STATE_DIR"; then
        {
          echo "（本提交相对于 ${PARENT_REF} 仅包含锁文件或过滤产物变更；因当前分支存在已批复计划与需求指北针，严禁跳过计划对账，请逐条核对计划中承诺的代码/脚本/CI 交付是否漏交！）"
          git -c core.quotepath=false diff --stat "${MERGE_BASE}..HEAD"
        } > "$DIFF_FILE"
      else
        echo "$PRE_FIX_SHA" > "${STATE_DIR}/APPROVED"
        echo "[Info] 当前提交相对于 ${PARENT_REF} 仅包含锁文件变更且无待对账计划，已自动签发绑定当前 HEAD 的通行证 (${PRE_FIX_SHA:0:7})。"
        exit 0
      fi
    fi

    if [[ -e "${STATE_DIR}/human-decisions.md" || -L "${STATE_DIR}/human-decisions.md" ]]; then
      ensure_safe_state_path "${STATE_DIR}/human-decisions.md"
      rm -f "${STATE_DIR}/human-decisions.md"
    fi
    R1_PROMPT="${STATE_DIR}/r1-prompt.txt"
    R1_LEDGER="${STATE_DIR}/r1-ledger.md"
    {
      cat <<EOF
你是独立无状态只读代码评审员（第 1 轮：封账初审 / Sealed First-Pass Review | 评审强度: ${REVIEW_MODE}）。
当前分支: ${CURRENT_BRANCH} | 父基线: ${PARENT_REF} (${MERGE_BASE:0:7}..${PRE_FIX_SHA:0:7})

【铁血评审纪律 — 违反即视为无效评审】
1. 仅限 P0/P1 阻断（严禁吹毛求疵）：
   - P0（必拦）：可复现崩溃/空指针/数据丢失损坏、可利用鉴权绕过/注入/密钥泄露、越界篡改保护文件、破坏主干编译或既有功能；
   - P1（必拦）：正常路径核心状态机/业务逻辑错误、并发竞态/死锁/事务漏回滚、重构破坏外部行为等价、违反下方脊柱契约红线、核心变更缺失有效单测。
2. P2/P3 一律免拦并自动入台账：变量命名偏好、函数拆分品味、注释措辞、假想未来扩展性、代码风格、已被类型系统/调用方/错误出口兜底的防御性冗余，以及显式声明为 Defense-in-Depth 非授权边界的边角料，一律不得作为阻断项（严禁输出 CHANGES_REQUESTED）。请将此类非阻断观察统一写在末尾 === NON_BLOCKING_MINORS (P2/P3) === 小节（每条格式 "- [P2] 文件:行号 — 简述" 或 "- [P3] ..."，无则写 NONE），供脚本自动登记台账并在后续集中清理；随业务提交同车新增/更新的常规 docs/solutions/**/*.md 疑难经验沉淀属合法伴生文档（只要未泄露真实凭据且技术描述与代码一致，严禁判为越界混装）。
3. 禁止用正则启发式充当可执行语言授权边界，同时严禁非安全边界边角料泛化：
   - 若代码试图用 ad-hoc 正则/行扫描解析 Bash/SQL/HTML/JS 来充当安全授权边界，指出其应改用闭式机制（白名单/AST 解析器/模板哈希/OS 沙箱/显式确认），严禁陷入逐个枚举正则绕过边角料的打地鼠评审；
   - 【非安全边界防泛化 P1 门槛】：对于非安全授权边界的便利工具、脚手架、热升级器或配置辅助脚本，只要主流正常输入工作完备且对异常/未支持输入具备无损保留或 fail-closed 安全兜底，极罕见人工合成语法边角料（如显式 YAML 复杂键 '? key'、跨步锚点复用、非常规嵌套格式等真实工程极少出现的构造）严禁判为 P0/P1 阻断或要求泛化重写，必须降级写入 === NON_BLOCKING_MINORS (P2/P3) === 台账！
4. 一次性封账上限：阻断项最多列出 ${MAX_R1_BLOCKERS} 条，必须按 [B1]..[B${MAX_R1_BLOCKERS}] 独立成行编号写明「文件路径 + 行号/函数 + 触发缺陷的具体机制 + 最小修复与单测验收标准」。未在本轮账单列出的未改动代码，后续轮次一律封账免追诉！
EOF
      if [[ "$REVIEW_MODE" == "contract" ]]; then
        cat <<EOF

【脊柱契约深审专项强制红线 — 严禁对纯接口 / Stub / Schema PR 放水！】
当前分支涉及跨模块脊柱契约或共享 Schema/IPC 边界（${CONTRACT_HIT_SUMMARY:-显式 contract-r1 模式}）。即便代码中尚无复杂业务实现或仅含 trait/struct/DTO/Migration/TODO(stub)，你也必须逐条严格审计以下 6 项地基红线（任一违反均属 P0/P1 阻断）：
1. [多 Worktree 物理正交性] 扩展点与目录骨架是否消除了多子域并行修改同一巨型 enum / match / 中心注册表的合并冲突热点？
2. [不变量与开关强类型收口] 前缀兼容剥离、ID 规范化、单位/时区、三态空值及状态跃迁是否在契约类型层唯一固化（Newtype / 单一受控构造器），杜绝将“裸原始类型 + 布尔开关”暴露给下游各模块重复手写判断？
3. [前后向线级兼容与安全迁移] 序列化标签（camelCase/snake_case）、缺省字段容错（如 serde(default)）、未知枚举兜底是否齐备且不破坏在途分支？DB Migration 是否遵守 Expand-Contract（禁无默认值 NOT NULL、禁锁表破坏性删改）？
4. [失败模型、幂等与并发边界] 是否显式区分了可重试瞬态错误与终态错误码、定义了写操作幂等键或 CAS 版本号（revision）及异步取消/锁边界？
5. [契约黄金单测硬门槛（拒绝零测试裸接口）] 凡定义或修改跨模块/跨进程 DTO、IPC 命令参数、Proto/OpenAPI Schema、契约强类型或 DB Migration（纯注释/文档除外），本 PR 必须自带可执行的序列化往返黄金快照单测、旧版缺省字段兼容反序列化单测或 Migration 校验测试！若无配套契约测试，必须列为 P1 阻断项打回！
6. [未完成能力围栏] 所有 TODO(stub) 与未完入口是否严密收束在默认 false 的 Feature Flag 围栏内（确保主干随时可安全发版）？
EOF
      fi
      cat <<'EOF'

=== 仓库 REVIEW.md 基准 ===
EOF
      [[ -f "${REPO_ROOT}/REVIEW.md" ]] && cat "${REPO_ROOT}/REVIEW.md"
    } > "$R1_PROMPT"
    BOUND_SPEC_PAIRS=""
    BRANCH_CHANGED_FILES="$(git -c core.quotepath=false diff --diff-filter=ACMRT --no-renames --name-only "$MERGE_BASE" "HEAD")"
    if [[ "$REVIEW_MODE" == "contract" ]]; then
      printf '\n=== 契约深审关联仓库上下文、已批复蓝图与完整契约文件快照 ===\n' >> "$R1_PROMPT"
      local_ctx_args=()
      ensure_safe_state_path "$SPEC_STATE_ROOT"
      for senv in "${SPEC_STATE_ROOT}"/spec-*/spec-state.env; do
        [[ -e "$senv" || -L "$senv" ]] || continue
        ensure_safe_state_path "$senv"
        [[ -f "$senv" ]] || continue
        sdir="$(dirname "$senv")"
        if [[ -f "${sdir}/SPEC_APPROVED" && ! -L "${sdir}/SPEC_APPROVED" ]]; then
          approved_spec_rel="$(
            safe_source_state_file "$senv" 2>/dev/null || true
            printf '%s' "${SPEC_REL_PATH:-}"
          )"
          if [[ -n "$approved_spec_rel" ]] && [[ -f "${REPO_ROOT}/${approved_spec_rel}" ]]; then
            spec_live_sha="$(file_sha256 "${REPO_ROOT}/${approved_spec_rel}")"
            if [[ "$(cat "${sdir}/SPEC_APPROVED")" == "$spec_live_sha" ]]; then
              if printf '%s\n' "$BRANCH_CHANGED_FILES" | grep -Fxq "$approved_spec_rel"; then
                BOUND_SPEC_PAIRS="${BOUND_SPEC_PAIRS}${approved_spec_rel}"$'\t'"${spec_live_sha}"$'\n'
              else
                local_ctx_args+=("$approved_spec_rel")
              fi
            fi
          fi
        fi
      done
      while IFS= read -r hfile; do
        [[ -n "$hfile" ]] && [[ -f "${REPO_ROOT}/${hfile}" ]] && local_ctx_args+=("$hfile")
      done <<< "$CONTRACT_HIT_LIST"
      while IFS= read -r cfile; do
        [[ -z "$cfile" ]] && continue
        [[ -f "${REPO_ROOT}/${cfile}" ]] || continue
        if awk -v p="$cfile" 'BEGIN {
          if (p ~ /(^|\/)(tests?|__tests__|e2e|testdata)\// ||
              p ~ /(^|\/)test_[^\/]+\.py$/ ||
              p ~ /_test\.(go|py|rs)$/ ||
              p ~ /\.(test|spec)\.[A-Za-z0-9]+$/ ||
              p ~ /Tests?\.(java|kt|cs)$/) exit 1
          exit 0
        }'; then
          local_ctx_args+=("$cfile")
        fi
      done <<< "$BRANCH_CHANGED_FILES"
      append_safe_repo_context_files "$R1_PROMPT" "" "${local_ctx_args[@]+"${local_ctx_args[@]}"}"
    fi
    DIFF_CHANGED_LOC="$(count_diff_changed_loc "$MERGE_BASE" "$PRE_FIX_SHA")"
    PLAN_INJECT_FILE="${STATE_DIR}/.plan-inject.tmp"
    rm -f "$PLAN_INJECT_FILE"
    PLAN_GATE_INFO="$(plan_state_run "verify-and-render" "$STATE_DIR" "$PLAN_INJECT_FILE" "$REVIEW_MODE" "$DIFF_CHANGED_LOC" "$BOUND_SPEC_PAIRS" "$REPO_ROOT" "$PRE_FIX_SHA")"
    IFS='|' read -r PLAN_GATE_MODE PLAN_BOUND_REV PLAN_BOUND_SHA PLAN_SPEC_EXEMPT PLAN_BOUND_SPEC_B64 <<< "$PLAN_GATE_INFO"
    if [[ -s "$PLAN_INJECT_FILE" ]]; then
      cat "$PLAN_INJECT_FILE" >> "$R1_PROMPT"
    fi
    rm -f "$PLAN_INJECT_FILE"
    {
      cat <<EOF

=== 本层净增量 Diff (${MERGE_BASE:0:7}..${PRE_FIX_SHA:0:7}) ===
EOF
      cat "$DIFF_FILE"
      cat <<EOF

请输出结构化审查账单；如有非阻断 P2/P3 建议请放在以下小节（无则写 NONE），并在末尾最后两行严格按以下格式输出阻断项总数与判定标记：
=== NON_BLOCKING_MINORS (P2/P3) ===
- [P2] <file>:<line> — <non-blocking suggestion> (或 NONE)
BLOCKER_COUNT: <0到${MAX_R1_BLOCKERS}的整数>
VERDICT: APPROVED
（或当存在 P0/P1 阻断项时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } >> "$R1_PROMPT"

    R1_PROFILE="STANDARD"
    [[ "$REVIEW_MODE" == "contract" ]] && R1_PROFILE="DEEP"
    echo "=== [Round 1 · 本地封账初审 (${R1_PROFILE})] 基线 ${PARENT_REF} (${MERGE_BASE:0:7}..${PRE_FIX_SHA:0:7}) ==="
    run_peer_llm "$R1_PROMPT" "$R1_LEDGER" "$R1_PROFILE"
    VERDICT="$(require_valid_verdict "$R1_LEDGER")"
    record_minor_ledger "$R1_LEDGER" "$CURRENT_BRANCH" "$PRE_FIX_SHA" "R1"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      R1_BLOCKER_COUNT=0
      NEXT_CMD_VAL="DONE"
    else
      R1_BLOCKER_COUNT="$(parse_r1_blocker_count "$R1_LEDGER")"
      NEXT_CMD_VAL="r2"
    fi

    {
      printf 'PARENT_REF=%q\n' "$PARENT_REF"
      printf 'REVIEW_MODE=%q\n' "$REVIEW_MODE"
      printf 'CONTRACT_HIT_SUMMARY=%q\n' "$CONTRACT_HIT_SUMMARY"
      printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
      printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
      printf 'LAST_REVIEWED_SHA=%q\n' "$PRE_FIX_SHA"
      printf 'LAST_VERDICT_FILE=%q\n' "$R1_LEDGER"
      printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' ""
      printf 'APPROVED_DECISION_CKSUM=%q\n' ""
      printf 'CONSUMED_DECISION_CKSUM=%q\n' ""
      printf 'R1_BLOCKER_COUNT=%d\n' "$R1_BLOCKER_COUNT"
      printf 'ROUND_COUNT=1\n'
      printf 'MAX_ROUNDS=2\n'
      printf 'HALTED_42=0\n'
      printf 'NEXT_CMD=%q\n' "$NEXT_CMD_VAL"
      printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-0}"
      printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
      printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
      printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
      printf 'R1_VERDICT=%q\n' "$VERDICT"
    } > "${STATE_DIR}/state.env"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      echo "$PRE_FIX_SHA" > "${STATE_DIR}/APPROVED"
      echo "[R1 一次通过] 已签发绑定当前 HEAD 的本地封账通行证 (${PRE_FIX_SHA:0:7} | 模式: ${REVIEW_MODE})！"
      if [[ "$REVIEW_MODE" == "contract" ]]; then
        echo "[Contract Spine 必办提醒] 本分支属脊柱契约变更：提 PR 时必须挂载 --label contract-spine，且云端合入必须使用 posture:stack-ready 停驻绿灯交人类终审拍板！"
      fi
      exit 0
    else
      rm -f "${STATE_DIR}/APPROVED"
      echo "[R1 封账待修] 共锁定 ${R1_BLOCKER_COUNT} 项 P0/P1 阻断账单至 ${R1_LEDGER}。" >&2
      echo "【零请示自治指令】补齐测试与确定性缺陷修复无需询问人类！请直接按账单完成修复与配套回归单测、提交独立增量 commit（严禁 git commit --amend 抹除 ${PRE_FIX_SHA:0:7} 基线），然后执行: scripts/local-peer-review.sh r2" >&2
      exit 1
    fi
    ;;

  r2)
    require_clean_tracked_tree

    if is_head_approved; then
      echo "[Info] 当前 HEAD ($(git rev-parse --short HEAD)) 已持有有效的 APPROVED 通行证。"
      exit 0
    fi

    if [[ -f "${STATE_DIR}/APPROVED" ]]; then
      echo "ERROR: 当前分支曾在旧提交 ($(cut -c1-7 "${STATE_DIR}/APPROVED")) 获批，但之后又追加了新提交！请重新运行: scripts/local-peer-review.sh r1 [parent-branch]" >&2
      exit 1
    fi

    if [[ ! -f "${STATE_DIR}/state.env" ]] || [[ ! -f "${STATE_DIR}/r1-ledger.md" ]]; then
      echo "ERROR: 未找到第 1 轮封账账单，请先执行: scripts/local-peer-review.sh r1 [parent-branch]" >&2
      exit 1
    fi
    safe_source_state_file "${STATE_DIR}/state.env"

    if [[ "${HALTED_42:-0}" == "1" ]]; then
      echo "ERROR [封账评审硬熔断已激活]: 分支 ${CURRENT_BRANCH} 已在第 ${ROUND_COUNT:-2} 轮触发硬熔断（详见 ${LAST_VERDICT_FILE:-${STATE_DIR}/r2-verdict.md}）！" >&2
      echo "严禁 Agent 擅自重置或绕过！请立即停机交人类开发者拍板（人类授权继续修补后执行 scripts/local-peer-review.sh continue-sealed --human-approved）。" >&2
      exit 42
    fi

    if (( ${ROUND_COUNT:-0} >= 2 )); then
      echo "ERROR: 第 2 轮增量核销已完成且已解锁封账收口轮，请直接运行: scripts/local-peer-review.sh ${NEXT_CMD:-r3}" >&2
      exit 1
    fi

    CURRENT_SHA="$(git rev-parse HEAD)"
    CUR_REB_CKSUM="$(rebuttal_cksum)"
    PURE_REBUTTAL_MODE=0

    if [[ "$CURRENT_SHA" == "$PRE_FIX_SHA" ]]; then
      if [[ -z "$CUR_REB_CKSUM" ]] || [[ "$CUR_REB_CKSUM" == "${CONSUMED_REBUTTAL_CKSUM:-}" ]]; then
        echo "ERROR: HEAD 仍停留在第 1 轮快照 (${PRE_FIX_SHA:0:7})，未检测到增量修复 commit（若确属误报申诉，请将新证据写入 ${STATE_DIR}/rebuttal.md 后再跑 r2）。" >&2
        exit 1
      fi
      PURE_REBUTTAL_MODE=1
    elif ! git merge-base --is-ancestor "$PRE_FIX_SHA" "$CURRENT_SHA"; then
      echo "ERROR: 检测到 git commit --amend 或 rebase 改写了第 1 轮封账快照 (${PRE_FIX_SHA:0:7})！" >&2
      echo "评审修复期严禁改写历史抹除增量对比基线；若确需重置基线请经人类确认后执行 scripts/local-peer-review.sh reset。" >&2
      exit 1
    fi

    CUM_CHANGED_LOC="$(count_diff_changed_loc "$MERGE_BASE" "$CURRENT_SHA")"
    CUR_CHANGED_FILES="$(git -c core.quotepath=false diff --diff-filter=ACMRT --no-renames --name-only "$MERGE_BASE" "$CURRENT_SHA")"
    plan_state_run "verify-bound" "$STATE_DIR" "${PLAN_BOUND_REV:-0}" "${PLAN_BOUND_SHA:-}" "${PLAN_SPEC_EXEMPT:-0}" "$CUM_CHANGED_LOC" "${PLAN_BOUND_SPEC_B64:-}" "$REPO_ROOT" "$SPEC_STATE_ROOT" "$CUR_CHANGED_FILES" "$CURRENT_SHA"
    run_deterministic_preflight
    check_diff_hygiene_and_secrets "$MERGE_BASE" "$CURRENT_SHA"

    DELTA_DIFF="${STATE_DIR}/r2-delta.diff"
    write_filtered_diff "$PRE_FIX_SHA" "$CURRENT_SHA" "$DELTA_DIFF"
    if [[ ! -s "$DELTA_DIFF" ]]; then
      git -c core.quotepath=false diff --stat "${PRE_FIX_SHA}..${CURRENT_SHA}" > "$DELTA_DIFF"
    fi

    R2_PROMPT="${STATE_DIR}/r2-prompt.txt"
    R2_OUT="${STATE_DIR}/r2-verdict.md"
    {
      cat <<EOF
你是独立无状态只读代码评审员（第 2 轮：封账账单增量核销与收敛判别 / Delta-Only Verification）。
当前分支: ${CURRENT_BRANCH} | 评审模式: ${REVIEW_MODE:-standard} | 仅审修复增量: ${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7} | R1 初始阻断数: ${R1_BLOCKER_COUNT:-1}

【封账免追诉铁律 — 严禁移动球门】
1. 你的审查范围被严格锁定在以下两件事：
   (a) 逐条核销下方《第 1 轮封账账单》中的 [B1]..[Bk] 阻断项是否已被本次增量补丁修复（或被开发者申诉证据合理证伪），必须按 "- [B1]: RESOLVED" 或 "- [B1]: UNRESOLVED (剩余缺失点)" 逐项标明；
   (b) 检查本次增量补丁 Diff (${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7}) 本身是否新引入了确凿的 P0/P1 级崩溃、逻辑错误或安全漏洞。
2. 严禁对第 1 轮未报错的未改动代码追加任何新意见！严禁因命名、风格、重构品味等 P2/P3 事项阻断放行！（随修复补丁同车新增/更新的常规 docs/solutions/**/*.md 经验沉淀属合法伴生文档，只要未泄露真实凭据且与代码修复一致，严禁将其计入 NEW_REGRESSIONS 或判为越界混装。）
3. 若当前为 contract 脊柱契约深审模式，必须严查要求补齐的序列化往返/缺省兼容黄金单测或强类型不变量是否包含真实有效断言（严禁以 #[ignore]、.skip 或空测试体糊弄过关）。
4. 若未核销项属于「必须破坏已发布的公共接口契约/生产 DB 表结构或产品需求本身存在根本矛盾，AI 无权擅自决定」，将 ESCALATION_REASON 标为 ARCH_CONTRACT_CONFLICT；若仅属常规契约边界补齐或补充/强化单测断言，必须标为 NONE。
5. 【同类缺陷 2 轮架构止损与非安全边界防泛化红线（Anti-Whack-a-Mole）】：若同一函数/模块（尤其是试图用正则或启发式规则解析 Bash/SQL/HTML/JS 等可执行语言的安全校验）已连续 2 轮出现同构绕过或边角料缺陷，严禁要求第 3 轮继续叠正则补丁！必须将 ESCALATION_REASON 标为 ISOMORPHIC_STOP_LOSS 立即触发架构重置熔断（切换白名单/真实解析器/模板哈希校验/OS 权限隔离，或显式声明 Defense-in-Depth 非安全边界并降级为 P2 台账）。对于非安全授权边界的便利工具/热升级器，只要主流场景完备且异常输入已无损保留或安全兜底，极罕见人工合成语法边角料（如显式 '? key'、跨步锚点复用等）严禁判 P0/P1 阻断或计入 NEW_REGRESSIONS，必须降级写入 === NON_BLOCKING_MINORS (P2/P3) ===。

=== 第 1 轮封账账单 (r1-ledger.md) ===
EOF
      cat "${STATE_DIR}/r1-ledger.md"
      cat <<'EOF'

=== 开发者误报申诉说明 (如有) ===
EOF
      if [[ -f "${STATE_DIR}/rebuttal.md" ]]; then cat "${STATE_DIR}/rebuttal.md"; else echo "（无申诉说明）"; fi
      cat <<EOF

=== 本轮修复增量补丁 Diff (${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7}) ===
EOF
      cat "$DELTA_DIFF"
      cat <<'EOF'

请逐条输出 [B1]..[Bk] 的 RESOLVED / UNRESOLVED 核销结论（如有非阻断 P2/P3 建议请写入 === NON_BLOCKING_MINORS (P2/P3) ===），并在末尾最后四行严格输出以下结构化收敛统计与判定标记：
UNRESOLVED_COUNT: <剩余未解决的R1阻断项整数>
NEW_REGRESSIONS: <本次补丁新引入的确凿P0/P1缺陷整数>
ESCALATION_REASON: <NONE 或 ARCH_CONTRACT_CONFLICT 或 ISOMORPHIC_STOP_LOSS>
VERDICT: APPROVED
（或当 UNRESOLVED_COUNT + NEW_REGRESSIONS > 0 时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } > "$R2_PROMPT"

    R2_PROFILE="STANDARD"
    [[ "${REVIEW_MODE:-standard}" == "contract" ]] && R2_PROFILE="DEEP"
    echo "=== [Round 2 · 封账账单增量核销 (${R2_PROFILE})] 仅审补丁 ${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7} ==="
    run_peer_llm "$R2_PROMPT" "$R2_OUT" "$R2_PROFILE"
    VERDICT="$(require_valid_verdict "$R2_OUT")"
    record_minor_ledger "$R2_OUT" "$CURRENT_BRANCH" "$CURRENT_SHA" "R2"
    IFS='|' read -r UNRESOLVED_CNT NEW_REG_CNT ESC_REASON <<< "$(parse_r2_convergence "$R2_OUT" "${R1_BLOCKER_COUNT:-1}")"

    if [[ "$VERDICT" == "APPROVED" && "$ESC_REASON" == "NONE" ]]; then
      {
        printf 'PARENT_REF=%q\n' "$PARENT_REF"
        printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
        printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
        printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
        printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
        printf 'POST_FIX_SHA=%q\n' "$CURRENT_SHA"
        printf 'LAST_REVIEWED_SHA=%q\n' "$CURRENT_SHA"
        printf 'LAST_VERDICT_FILE=%q\n' "$R2_OUT"
        printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_REB_CKSUM"
        printf 'APPROVED_DECISION_CKSUM=%q\n' "${APPROVED_DECISION_CKSUM:-}"
        printf 'CONSUMED_DECISION_CKSUM=%q\n' "${CONSUMED_DECISION_CKSUM:-}"
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=2\n'
        printf 'MAX_ROUNDS=2\n'
        printf 'HALTED_42=0\n'
        printf 'NEXT_CMD=%q\n' "DONE"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
        printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
        printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
        printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
        printf 'R2_VERDICT=%q\n' "$VERDICT"
      } > "${STATE_DIR}/state.env"
      echo "$CURRENT_SHA" > "${STATE_DIR}/APPROVED"
      echo "[R2 增量核销通过] 已签发绑定当前 HEAD 的本地封账通行证 (${CURRENT_SHA:0:7} | 模式: ${REVIEW_MODE:-standard})！"
      if [[ "${REVIEW_MODE:-standard}" == "contract" ]]; then
        echo "[Contract Spine 必办提醒] 本分支属脊柱契约变更：提 PR 时必须挂载 --label contract-spine，且云端合入必须使用 posture:stack-ready 停驻绿灯交人类终审拍板！"
      fi
      exit 0
    else
      rm -f "${STATE_DIR}/APPROVED"
      TOTAL_REMAINING=$(( UNRESOLVED_CNT + NEW_REG_CNT ))
      CAN_AUTO_R3=0
      HALT_REASON=""

      if [[ "$ESC_REASON" == "ARCH_CONTRACT_CONFLICT" ]]; then
        HALT_REASON="涉及公共契约或架构语义分歧 (ARCH_CONTRACT_CONFLICT)"
      elif [[ "$ESC_REASON" == "ISOMORPHIC_STOP_LOSS" ]]; then
        HALT_REASON="同一模块/正则启发式规则连续 2 轮出现同构边角料，触发架构止损熔断 (ISOMORPHIC_STOP_LOSS) — 严禁第 3 轮叠正则补丁，请改用闭式机制或声明 Defense-in-Depth 非安全边界并降级为 P2 台账"
      elif [[ "$PURE_REBUTTAL_MODE" == "1" ]]; then
        HALT_REASON="未修改代码仅提交 rebuttal.md 申诉且被独立封账评审驳回，需人类裁决分歧"
      elif (( TOTAL_REMAINING < ${R1_BLOCKER_COUNT:-1} )); then
        CAN_AUTO_R3=1
      elif (( ${R1_BLOCKER_COUNT:-1} == 1 && UNRESOLVED_CNT == 1 && NEW_REG_CNT == 0 )); then
        CAN_AUTO_R3=1
      else
        HALT_REASON="账单未呈单调收敛 (R1=${R1_BLOCKER_COUNT:-1} -> R2未核销=${UNRESOLVED_CNT} + 新增回归=${NEW_REG_CNT})"
      fi

      if (( CAN_AUTO_R3 == 1 )); then
        {
          printf 'PARENT_REF=%q\n' "$PARENT_REF"
          printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
          printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
          printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
          printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
          printf 'POST_FIX_SHA=%q\n' "$CURRENT_SHA"
          printf 'LAST_REVIEWED_SHA=%q\n' "$CURRENT_SHA"
          printf 'LAST_VERDICT_FILE=%q\n' "$R2_OUT"
          printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_REB_CKSUM"
          printf 'APPROVED_DECISION_CKSUM=%q\n' "${APPROVED_DECISION_CKSUM:-}"
          printf 'CONSUMED_DECISION_CKSUM=%q\n' "${CONSUMED_DECISION_CKSUM:-}"
          printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
          printf 'ROUND_COUNT=2\n'
          printf 'MAX_ROUNDS=3\n'
          printf 'HALTED_42=0\n'
          printf 'NEXT_CMD=%q\n' "r3"
          printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
          printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
          printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
          printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
          printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
          printf 'R2_VERDICT=%q\n' "$VERDICT"
        } > "${STATE_DIR}/state.env"
        echo "[R2 单调收敛 · 自动解锁 R3 封账收口] 阻断项已收敛至剩余 ${UNRESOLVED_CNT} 项（新增回归 ${NEW_REG_CNT} 项，详见 ${R2_OUT}）。" >&2
        echo "【零请示自治指令】严禁暂停流水线呼叫人类拍板、严禁输出 A/B 选项、严禁执行 reset 重开 r1！请直接针对残余尾项补齐最小修复与回归单测，独立 git commit 后执行: scripts/local-peer-review.sh r3" >&2
        exit 1
      else
        {
          printf 'PARENT_REF=%q\n' "$PARENT_REF"
          printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
          printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
          printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
          printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
          printf 'POST_FIX_SHA=%q\n' "$CURRENT_SHA"
          printf 'LAST_REVIEWED_SHA=%q\n' "$CURRENT_SHA"
          printf 'LAST_VERDICT_FILE=%q\n' "$R2_OUT"
          printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_REB_CKSUM"
          printf 'APPROVED_DECISION_CKSUM=%q\n' "${APPROVED_DECISION_CKSUM:-}"
          printf 'CONSUMED_DECISION_CKSUM=%q\n' "${CONSUMED_DECISION_CKSUM:-}"
          printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
          printf 'ROUND_COUNT=2\n'
          printf 'MAX_ROUNDS=2\n'
          printf 'HALTED_42=1\n'
          printf 'NEXT_CMD=%q\n' "HALTED"
          printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
          printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
          printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
          printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
          printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
          printf 'R2_VERDICT=%q\n' "$VERDICT"
        } > "${STATE_DIR}/state.env"
        echo "ERROR [R2 非收敛硬熔断触发]: ${HALT_REASON}（详见 ${R2_OUT}）！" >&2
        echo "严禁 Agent 擅自调用 reset 或 continue-sealed！请立即停机并交人类开发者 30 秒拍板裁决（人类授权继续修补可执行 scripts/local-peer-review.sh continue-sealed --human-approved）。" >&2
        exit 42
      fi
    fi
    ;;

  r3)
    require_clean_tracked_tree

    if is_head_approved; then
      echo "[Info] 当前 HEAD ($(git rev-parse --short HEAD)) 已持有有效的 APPROVED 通行证。"
      exit 0
    fi

    if [[ -f "${STATE_DIR}/APPROVED" ]]; then
      echo "ERROR: 当前分支曾在旧提交 ($(cut -c1-7 "${STATE_DIR}/APPROVED")) 获批，但之后又追加了新提交！请重新运行: scripts/local-peer-review.sh r1 [parent-branch]" >&2
      exit 1
    fi

    if [[ ! -f "${STATE_DIR}/state.env" ]] || [[ ! -f "${STATE_DIR}/r1-ledger.md" ]]; then
      echo "ERROR: 未找到第 1 轮封账账单，请先执行: scripts/local-peer-review.sh r1 [parent-branch]" >&2
      exit 1
    fi
    safe_source_state_file "${STATE_DIR}/state.env"

    if (( ${ROUND_COUNT:-0} < 2 )); then
      echo "ERROR: 当前尚未完成第 2 轮核销，请先执行: scripts/local-peer-review.sh r2" >&2
      exit 1
    fi

    if [[ "${HALTED_42:-0}" == "1" ]] || (( ${ROUND_COUNT:-2} >= ${MAX_ROUNDS:-2} )); then
      echo "ERROR [封账评审硬熔断已触发]: 分支 ${CURRENT_BRANCH} 已达当前封账自动核销上限 (第 ${ROUND_COUNT} 轮) 仍未收敛！" >&2
      echo "严禁 Agent 擅自调用 reset 或 continue-sealed 绕过熔断！请立即停机交人类检视 ${LAST_VERDICT_FILE:-${STATE_DIR}/r2-verdict.md} 拍板（人类授权续审可执行 scripts/local-peer-review.sh continue-sealed --human-approved）。" >&2
      exit 42
    fi

    CURRENT_SHA="$(git rev-parse HEAD)"
    BASE_R_SHA="${LAST_REVIEWED_SHA:-${POST_FIX_SHA:-$PRE_FIX_SHA}}"
    CUR_REB_CKSUM="$(rebuttal_cksum)"
    CUR_DEC_CKSUM="$(decision_cksum)"
    REG_DEC_CKSUM="${APPROVED_DECISION_CKSUM:-}"
    if [[ -n "$CUR_DEC_CKSUM" && -z "$REG_DEC_CKSUM" ]]; then
      echo "ERROR: 检测到未经 continue-sealed --human-approved --decision 登记的 ${STATE_DIR}/human-decisions.md（本次未扣减轮次）！严禁绕过人类拍板流程私写裁决文件。" >&2
      exit 1
    fi
    if [[ -n "$REG_DEC_CKSUM" && "$CUR_DEC_CKSUM" != "$REG_DEC_CKSUM" ]]; then
      echo "ERROR: ${STATE_DIR}/human-decisions.md 内容与 continue-sealed --human-approved 登记校验值不一致（疑似被私改或缺失，本次未扣减轮次）！严禁篡改人类拍板裁决文件。" >&2
      exit 1
    fi
    HAS_NEW_REB=0
    [[ -n "$CUR_REB_CKSUM" && "$CUR_REB_CKSUM" != "${CONSUMED_REBUTTAL_CKSUM:-}" ]] && HAS_NEW_REB=1
    HAS_NEW_DEC=0
    [[ -n "$REG_DEC_CKSUM" && "$CUR_DEC_CKSUM" == "$REG_DEC_CKSUM" && "$CUR_DEC_CKSUM" != "${CONSUMED_DECISION_CKSUM:-}" ]] && HAS_NEW_DEC=1

    if [[ "$CURRENT_SHA" == "$BASE_R_SHA" ]] && (( HAS_NEW_REB == 0 && HAS_NEW_DEC == 0 )); then
      echo "ERROR: HEAD 仍停留在上一轮快照 (${BASE_R_SHA:0:7})，未检测到新的收口修复与单测 commit（且 rebuttal.md 与人类 --decision 裁决均未更新，本次未扣减轮次）。" >&2
      exit 1
    elif [[ "$CURRENT_SHA" != "$BASE_R_SHA" ]] && ( ! git merge-base --is-ancestor "$BASE_R_SHA" "$CURRENT_SHA" || ! git merge-base --is-ancestor "$PRE_FIX_SHA" "$CURRENT_SHA" ); then
      echo "ERROR: 检测到 git commit --amend 或 rebase 改写了封账评审基线 (${BASE_R_SHA:0:7})！严禁改写历史抹除对比基线；确需重开请经人类确认后执行 reset。" >&2
      exit 1
    fi

    CUM_CHANGED_LOC="$(count_diff_changed_loc "$MERGE_BASE" "$CURRENT_SHA")"
    CUR_CHANGED_FILES="$(git -c core.quotepath=false diff --diff-filter=ACMRT --no-renames --name-only "$MERGE_BASE" "$CURRENT_SHA")"
    plan_state_run "verify-bound" "$STATE_DIR" "${PLAN_BOUND_REV:-0}" "${PLAN_BOUND_SHA:-}" "${PLAN_SPEC_EXEMPT:-0}" "$CUM_CHANGED_LOC" "${PLAN_BOUND_SPEC_B64:-}" "$REPO_ROOT" "$SPEC_STATE_ROOT" "$CUR_CHANGED_FILES" "$CURRENT_SHA"
    run_deterministic_preflight
    check_diff_hygiene_and_secrets "$MERGE_BASE" "$CURRENT_SHA"
    NEXT_ROUND=$(( ROUND_COUNT + 1 ))

    STEP_DIFF="${STATE_DIR}/r${NEXT_ROUND}-step.diff"
    CUM_DIFF="${STATE_DIR}/r${NEXT_ROUND}-cumulative.diff"
    write_filtered_diff "$BASE_R_SHA" "$CURRENT_SHA" "$STEP_DIFF"
    if [[ ! -s "$STEP_DIFF" ]]; then
      git -c core.quotepath=false diff --stat "${BASE_R_SHA}..${CURRENT_SHA}" > "$STEP_DIFF"
    fi
    write_filtered_diff "$PRE_FIX_SHA" "$CURRENT_SHA" "$CUM_DIFF"

    R3_PROMPT="${STATE_DIR}/r${NEXT_ROUND}-prompt.txt"
    R3_OUT="${STATE_DIR}/r${NEXT_ROUND}-verdict.md"
    {
      cat <<EOF
你是独立无状态只读代码评审员（第 ${NEXT_ROUND} 轮：封账残余尾项终审收口 / Final Sealed Tail Verification）。
当前分支: ${CURRENT_BRANCH} | 评审模式: ${REVIEW_MODE:-standard} | 本轮新增收口补丁: ${BASE_R_SHA:0:7}..${CURRENT_SHA:0:7} | 累计修复范围: ${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7}

【终审封账免追诉与防泛化铁律 — 违反即视为无效评审】
1. 所有在前序核销记录中已标记为 RESOLVED 的条目已永久封账销号，绝对禁止翻案重审！
2. 若下方存在《人类开发者权威拍板裁决 (human-decisions.md)》，其优先级高于第 1 轮原始账单中与之冲突的旧要求！凡已被人类明确降级为 P2/台账、收窄支持范围或认可当前安全兜底行为的条款，本轮必须直接标为 RESOLVED（可写入 === NON_BLOCKING_MINORS (P2/P3) ===），绝对禁止继续以此为由输出 UNRESOLVED 或 CHANGES_REQUESTED！
3. 本轮仅允许核查以下两件事：
   (a) 上一轮残留的 UNRESOLVED / 新增回归尾项，是否已在本次收口补丁（结合累计修复上下文、申诉证据及人类权威裁决）中妥善解决；
   (b) 本次新增收口补丁 (${BASE_R_SHA:0:7}..${CURRENT_SHA:0:7}) 本身是否引入了新的真实生产 P0/P1 级崩溃、逻辑错误或安全漏洞。
4. 若当前为 contract 脊柱契约深审模式，必须确认补齐的契约序列化往返/缺省兼容单测或强类型断言真实可执行（严禁以 #[ignore]、.skip 或空测试体蒙混过关）。
5. 严禁对 R1 未报错的未改动代码追加新意见！严禁因 P2/P3 命名、拆分品味或注释措辞阻断放行；对非安全授权边界的便利工具/热升级器，严禁在终审收口阶段为了追求泛化而新发明超出真实工程常见输入范围的极罕见合成边角料（如显式 '? key'、跨步锚点复用等）来阻断放行——此类观察一律只写入 === NON_BLOCKING_MINORS (P2/P3) ===！（随收口补丁同车新增/更新的常规 docs/solutions/**/*.md 经验沉淀属合法伴生文档，不得阻断放行。）
EOF
      if [[ -n "$REG_DEC_CKSUM" && "$CUR_DEC_CKSUM" == "$REG_DEC_CKSUM" && -s "${STATE_DIR}/human-decisions.md" ]]; then
        cat <<'EOF'

=== 人类开发者权威拍板裁决 (human-decisions.md — 最高优先级约束，无状态评审员必须严格服从！) ===
EOF
        cat "${STATE_DIR}/human-decisions.md"
      fi
      cat <<'EOF'

=== 第 1 轮原始封账账单 (r1-ledger.md) ===
EOF
      cat "${STATE_DIR}/r1-ledger.md"
      for (( prev_idx=2; prev_idx<=ROUND_COUNT; prev_idx++ )); do
        if [[ -f "${STATE_DIR}/r${prev_idx}-verdict.md" ]]; then
          cat <<EOF

=== 第 ${prev_idx} 轮核销记录 (r${prev_idx}-verdict.md — 其中已标 RESOLVED 项永久免追诉) ===
EOF
          cat "${STATE_DIR}/r${prev_idx}-verdict.md"
        fi
      done
      cat <<'EOF'

=== 开发者误报申诉说明 (如有) ===
EOF
      if [[ -f "${STATE_DIR}/rebuttal.md" ]]; then cat "${STATE_DIR}/rebuttal.md"; else echo "（无申诉说明）"; fi
      cat <<EOF

=== 本轮新增收口补丁 Diff (${BASE_R_SHA:0:7}..${CURRENT_SHA:0:7}) ===
EOF
      if [[ -s "$STEP_DIFF" ]]; then cat "$STEP_DIFF"; else echo "（本轮未新增代码提交，请严格依据上方人类拍板裁决、申诉说明与累计修复上下文完成收口核销）"; fi
      cat <<EOF

=== 自 R1 以来的累计修复上下文 Diff (${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7}，仅供关联核对) ===
EOF
      cat "$CUM_DIFF"
      cat <<'EOF'

请仅针对上一轮残余尾项给出核销结论（RESOLVED / UNRESOLVED），并在最后一行单独输出精确判定标记（二选一）：
VERDICT: APPROVED
或
VERDICT: CHANGES_REQUESTED
EOF
    } > "$R3_PROMPT"

    echo "=== [Round ${NEXT_ROUND} · 封账残余尾项终审收口] 审阅收口补丁 ${BASE_R_SHA:0:7}..${CURRENT_SHA:0:7} ==="
    run_peer_llm "$R3_PROMPT" "$R3_OUT" "FAST"
    VERDICT="$(require_valid_verdict "$R3_OUT")"
    record_minor_ledger "$R3_OUT" "$CURRENT_BRANCH" "$CURRENT_SHA" "R${NEXT_ROUND}"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      {
        printf 'PARENT_REF=%q\n' "$PARENT_REF"
        printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
        printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
        printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
        printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
        printf 'POST_FIX_SHA=%q\n' "${POST_FIX_SHA:-$CURRENT_SHA}"
        printf 'LAST_REVIEWED_SHA=%q\n' "$CURRENT_SHA"
        printf 'LAST_VERDICT_FILE=%q\n' "$R3_OUT"
        printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_REB_CKSUM"
        printf 'APPROVED_DECISION_CKSUM=%q\n' "$REG_DEC_CKSUM"
        printf 'CONSUMED_DECISION_CKSUM=%q\n' "$CUR_DEC_CKSUM"
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=%d\n' "$NEXT_ROUND"
        printf 'MAX_ROUNDS=%d\n' "${MAX_ROUNDS:-3}"
        printf 'HALTED_42=0\n'
        printf 'NEXT_CMD=%q\n' "DONE"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
        printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
        printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
        printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
        printf 'R3_VERDICT=%q\n' "$VERDICT"
      } > "${STATE_DIR}/state.env"
      echo "$CURRENT_SHA" > "${STATE_DIR}/APPROVED"
      echo "[R${NEXT_ROUND} 封账收口通过] 已签发绑定当前 HEAD 的本地封账通行证 (${CURRENT_SHA:0:7} | 模式: ${REVIEW_MODE:-standard})！"
      if [[ "${REVIEW_MODE:-standard}" == "contract" ]]; then
        echo "[Contract Spine 必办提醒] 本分支属脊柱契约变更：提 PR 时必须挂载 --label contract-spine，且云端合入必须使用 posture:stack-ready 停驻绿灯交人类终审拍板！"
      fi
      exit 0
    else
      rm -f "${STATE_DIR}/APPROVED"
      {
        printf 'PARENT_REF=%q\n' "$PARENT_REF"
        printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
        printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
        printf 'MERGE_BASE=%q\n' "$MERGE_BASE"
        printf 'PRE_FIX_SHA=%q\n' "$PRE_FIX_SHA"
        printf 'POST_FIX_SHA=%q\n' "${POST_FIX_SHA:-$CURRENT_SHA}"
        printf 'LAST_REVIEWED_SHA=%q\n' "$CURRENT_SHA"
        printf 'LAST_VERDICT_FILE=%q\n' "$R3_OUT"
        printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_REB_CKSUM"
        printf 'APPROVED_DECISION_CKSUM=%q\n' "$REG_DEC_CKSUM"
        printf 'CONSUMED_DECISION_CKSUM=%q\n' "$CUR_DEC_CKSUM"
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=%d\n' "$NEXT_ROUND"
        printf 'MAX_ROUNDS=%d\n' "${MAX_ROUNDS:-3}"
        printf 'HALTED_42=1\n'
        printf 'NEXT_CMD=%q\n' "HALTED"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
        printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
        printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
        printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
        printf 'R3_VERDICT=%q\n' "$VERDICT"
      } > "${STATE_DIR}/state.env"
      echo "ERROR [封账收口硬熔断触发]: 第 ${NEXT_ROUND} 轮封账收口仍未通过（详见 ${R3_OUT}）！" >&2
      echo "已达自动封账收口上限，严禁 Agent 擅自调用 reset 或 continue-sealed！请立即停机并交人类开发者 30 秒拍板裁决（人类指示继续修补后执行 scripts/local-peer-review.sh continue-sealed --human-approved）。" >&2
      exit 42
    fi
    ;;

  continue-sealed)
    if [[ "${2:-}" != "--human-approved" ]]; then
      echo "ERROR: continue-sealed 仅限人类开发者明确拍板授权后调用（精确语法: scripts/local-peer-review.sh continue-sealed --human-approved [--decision \"<人类裁决>\" | --decision-file <path>] [可选:spec.md]）！严禁 Agent 未经人类当轮指令擅自解锁熔断。" >&2
      exit 1
    fi
    shift 2 || true
    CS_SPEC_ARG=""
    CS_DECISION=""
    CS_HAS_DECISION=0
    while (( $# > 0 )); do
      case "$1" in
        --decision)
          if (( CS_HAS_DECISION == 1 )); then
            echo "ERROR: --decision / --decision-file 仅允许指定一次。" >&2
            exit 1
          fi
          if (( $# < 2 )); then
            echo "ERROR: --decision 缺少裁决内容参数。" >&2
            exit 1
          fi
          CS_DECISION="$2"
          CS_HAS_DECISION=1
          shift 2
          ;;
        --decision=*)
          if (( CS_HAS_DECISION == 1 )); then
            echo "ERROR: --decision / --decision-file 仅允许指定一次。" >&2
            exit 1
          fi
          CS_DECISION="${1#--decision=}"
          CS_HAS_DECISION=1
          shift
          ;;
        --decision-file|--decision-file=*)
          if (( CS_HAS_DECISION == 1 )); then
            echo "ERROR: --decision / --decision-file 仅允许指定一次。" >&2
            exit 1
          fi
          CS_DF=""
          if [[ "$1" == "--decision-file" ]]; then
            if (( $# < 2 )); then
              echo "ERROR: --decision-file 缺少文件路径参数。" >&2
              exit 1
            fi
            CS_DF="$2"
            shift 2
          else
            CS_DF="${1#--decision-file=}"
            shift
          fi
          if [[ -z "$CS_DF" || -L "$CS_DF" || ! -f "$CS_DF" || ! -r "$CS_DF" ]]; then
            echo "ERROR: --decision-file 必须是存在且可读的常规非软链接文件: ${CS_DF}" >&2
            exit 1
          fi
          CS_DF_BYTES="$(wc -c < "$CS_DF" | tr -d '[:space:]')"
          if (( CS_DF_BYTES > 65536 )); then
            echo "ERROR: --decision-file 超过 64 KiB 上限，请精简人类拍板裁决内容: ${CS_DF}" >&2
            exit 1
          fi
          CS_DECISION="$(cat "$CS_DF")"
          CS_HAS_DECISION=1
          ;;
        --*)
          echo "ERROR: continue-sealed 未知参数: $1（支持: --decision \"<文本>\" | --decision-file <文件> [spec.md]）" >&2
          exit 1
          ;;
        *)
          if [[ -n "$CS_SPEC_ARG" ]]; then
            echo "ERROR: continue-sealed 最多接受一个契约蓝图路径参数（多余参数: $1）。" >&2
            exit 1
          fi
          CS_SPEC_ARG="$1"
          shift
          ;;
      esac
    done
    if (( CS_HAS_DECISION == 1 )); then
      CS_DEC_TRIM="$(printf '%s' "$CS_DECISION" | tr -d '[:space:]')"
      if [[ -z "$CS_DEC_TRIM" ]]; then
        echo "ERROR: --decision 裁决内容不能为空白。" >&2
        exit 1
      fi
    fi

    if [[ -n "$CS_SPEC_ARG" ]]; then
      if ! TARGET_SPEC_FILE="$(resolve_input_file "$CS_SPEC_ARG")" || ! TARGET_SPEC_REL="$(to_repo_rel_path "$TARGET_SPEC_FILE")"; then
        echo "ERROR: 找不到有效的仓库内契约蓝图: $CS_SPEC_ARG" >&2
        exit 1
      fi
      TARGET_SPEC_DIR="$(spec_state_dir_for "$TARGET_SPEC_REL")"
      ensure_safe_state_dir "$TARGET_SPEC_DIR"
      ensure_safe_state_path "${TARGET_SPEC_DIR}/SPEC_APPROVED"
      ensure_safe_state_path "${TARGET_SPEC_DIR}/human-decisions.md"
      if [[ ! -f "${TARGET_SPEC_DIR}/spec-state.env" ]]; then
        echo "ERROR: '${TARGET_SPEC_REL}' 不存在进行中的契约深审会话。" >&2
        exit 1
      fi
      safe_source_state_file "${TARGET_SPEC_DIR}/spec-state.env"
      CUR_TARGET_HASH="$(file_sha256 "$TARGET_SPEC_FILE")"
      if [[ -f "${TARGET_SPEC_DIR}/SPEC_APPROVED" ]] && [[ "$(cat "${TARGET_SPEC_DIR}/SPEC_APPROVED")" == "$CUR_TARGET_HASH" ]]; then
        if (( CS_HAS_DECISION == 1 )); then
          echo "ERROR: 契约蓝图 '${TARGET_SPEC_REL}' 已持有有效 SPEC_APPROVED 印章，拒绝静默丢弃 --decision。" >&2
          exit 1
        fi
        echo "[Info] 契约蓝图 '${TARGET_SPEC_REL}' 已持有有效 SPEC_APPROVED 印章，无需解锁。"
        exit 0
      fi
      if [[ "${SPEC_HALTED_42:-0}" != "1" ]] && (( ${SPEC_ROUND:-0} < ${SPEC_MAX_ROUNDS:-2} )); then
        if (( CS_HAS_DECISION == 1 )); then
          echo "ERROR: 契约蓝图 '${TARGET_SPEC_REL}' 尚未触发硬熔断，拒绝静默丢弃 --decision（请直接运行 ${SPEC_NEXT_CMD:-contract-spec-r2}，或在熔断后再传 --decision）。" >&2
          exit 1
        fi
        echo "[Info] 契约蓝图 '${TARGET_SPEC_REL}' 尚未触发硬熔断，请直接按流程运行: scripts/local-peer-review.sh ${SPEC_NEXT_CMD:-contract-spec-r2} ${TARGET_SPEC_REL}"
        exit 0
      fi
      if (( ${SPEC_ROUND:-0} >= 5 )); then
        echo "ERROR: 契约蓝图单次封账会话已达 5 轮物理上限，请执行 reset 后重新梳理架构。" >&2
        exit 1
      fi
      NEW_SPEC_MAX=$(( ${SPEC_ROUND:-2} + 1 ))
      PRE_SPEC_DEC="$(spec_decision_cksum "$TARGET_SPEC_DIR")"
      NEW_SPEC_REG_DEC="${SPEC_APPROVED_DECISION_CKSUM:-}"
      if [[ "$PRE_SPEC_DEC" != "$NEW_SPEC_REG_DEC" ]]; then
        echo "ERROR: ${TARGET_SPEC_DIR}/human-decisions.md 存在未经登记的私改内容或已缺失，拒绝继续续审授权！" >&2
        exit 1
      fi
      if (( CS_HAS_DECISION == 1 )); then
        CS_DEC_FLAT="$(printf '%s' "$CS_DECISION" | tr '\r\n' '  ' | awk '{ gsub(/[[:blank:]]+/, " "); sub(/^[[:blank:]]+/, ""); sub(/[[:blank:]]+$/, ""); print }')"
        printf -- '- [Round %d -> %d 人类拍板裁决] %s\n' "${SPEC_ROUND:-2}" "$NEW_SPEC_MAX" "$CS_DEC_FLAT" >> "${TARGET_SPEC_DIR}/human-decisions.md"
        NEW_SPEC_REG_DEC="$(spec_decision_cksum "$TARGET_SPEC_DIR")"
      fi
      {
        printf 'SPEC_REL_PATH=%q\n' "${SPEC_REL_PATH:-$TARGET_SPEC_REL}"
        printf 'SPEC_R1_SHA256=%q\n' "${SPEC_R1_SHA256:-}"
        printf 'SPEC_LAST_SHA256=%q\n' "${SPEC_LAST_SHA256:-}"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "${SPEC_LAST_VERDICT_FILE:-${TARGET_SPEC_DIR}/spec-r2-verdict.md}"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "${SPEC_CONSUMED_REBUTTAL_CKSUM:-}"
        printf 'SPEC_APPROVED_DECISION_CKSUM=%q\n' "$NEW_SPEC_REG_DEC"
        printf 'SPEC_CONSUMED_DECISION_CKSUM=%q\n' "${SPEC_CONSUMED_DECISION_CKSUM:-}"
        printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
        printf 'SPEC_ROUND=%d\n' "${SPEC_ROUND:-2}"
        printf 'SPEC_MAX_ROUNDS=%d\n' "$NEW_SPEC_MAX"
        printf 'SPEC_HALTED_42=0\n'
        printf 'SPEC_NEXT_CMD=%q\n' "contract-spec-r3"
        printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R2_VERDICT=%q\n' "${SPEC_R2_VERDICT:-CHANGES_REQUESTED}"
      } > "${TARGET_SPEC_DIR}/spec-state.env"
      echo "[契约蓝图封账续审已授权] 已保留原契约封账账单并解锁第 ${NEW_SPEC_MAX} 轮收口额度$( (( CS_HAS_DECISION == 1 )) && printf '（已写入人类权威拍板裁决至 %s/human-decisions.md，将自动注入下一轮评审 Prompt）' "$TARGET_SPEC_DIR" )（请运行: scripts/local-peer-review.sh contract-spec-r3 ${TARGET_SPEC_REL}）。"
      exit 0
    fi
    ensure_safe_state_dir "$STATE_DIR"
    ensure_safe_state_path "${STATE_DIR}/human-decisions.md"
    if [[ ! -f "${STATE_DIR}/state.env" ]] || [[ ! -f "${STATE_DIR}/r1-ledger.md" ]]; then
      echo "ERROR: 当前分支不存在进行中的封账评审会话，无需 continue-sealed（请直接运行 r1）。" >&2
      exit 1
    fi
    safe_source_state_file "${STATE_DIR}/state.env"
    if [[ "${HALTED_42:-0}" == "1" ]] && plan_state_run "is-plan-rebased" "$STATE_DIR" "${PLAN_BOUND_REV:-0}" "${PLAN_BOUND_SHA:-}"; then
      if (( CS_HAS_DECISION == 1 )); then
        echo "ERROR: 当前分支计划已换版，解除熔断将按新批准计划重启 R1（无需 --decision，请直接执行 continue-sealed --human-approved 后跑 r1）。" >&2
        exit 1
      fi
      rm -f "${STATE_DIR}/APPROVED" "${STATE_DIR}/state.env" "${STATE_DIR}/rebuttal.md" "${STATE_DIR}/human-decisions.md" "${STATE_DIR}"/r*-*
      echo "[人类授权按新计划重启 R1] 已解除硬熔断并保留新批准的计划状态，请直接运行: scripts/local-peer-review.sh r1"
      exit 0
    fi
    CS_HEAD_SHA="$(git rev-parse HEAD)"
    plan_state_run "verify-bound" "$STATE_DIR" "${PLAN_BOUND_REV:-0}" "${PLAN_BOUND_SHA:-}" "${PLAN_SPEC_EXEMPT:-0}" "SKIP" "${PLAN_BOUND_SPEC_B64:-}" "$REPO_ROOT" "$SPEC_STATE_ROOT" "SKIP" "$CS_HEAD_SHA"
    if is_head_approved; then
      if (( CS_HAS_DECISION == 1 )); then
        echo "ERROR: 当前 HEAD 已持有有效 APPROVED 通行证，拒绝静默丢弃 --decision。" >&2
        exit 1
      fi
      echo "[Info] 当前 HEAD 已持有有效 APPROVED 通行证，无需解锁。"
      exit 0
    fi
    if [[ "${HALTED_42:-0}" != "1" ]] && (( ${ROUND_COUNT:-0} < ${MAX_ROUNDS:-2} )); then
      if (( CS_HAS_DECISION == 1 )); then
        echo "ERROR: 当前分支尚未触发硬熔断，拒绝静默丢弃 --decision（请直接运行 ${NEXT_CMD:-r2}，或在熔断后再传 --decision）。" >&2
        exit 1
      fi
      echo "[Info] 当前分支尚未触发硬熔断，可直接按流程运行: scripts/local-peer-review.sh ${NEXT_CMD:-r2}"
      exit 0
    fi
    if (( ${ROUND_COUNT:-0} >= 5 )); then
      echo "ERROR: 单次封账会话累计核销已达 5 轮物理上限，说明实现方向需重新梳理，请执行 scripts/local-peer-review.sh reset 后重开 r1。" >&2
      exit 1
    fi
    NEW_MAX=$(( ${ROUND_COUNT:-2} + 1 ))
    PRE_DEC_CKSUM="$(decision_cksum)"
    NEW_REG_DEC="${APPROVED_DECISION_CKSUM:-}"
    if [[ "$PRE_DEC_CKSUM" != "$NEW_REG_DEC" ]]; then
      echo "ERROR: ${STATE_DIR}/human-decisions.md 存在未经登记的私改内容或已缺失，拒绝继续续审授权！" >&2
      exit 1
    fi
    if (( CS_HAS_DECISION == 1 )); then
      CS_DEC_FLAT="$(printf '%s' "$CS_DECISION" | tr '\r\n' '  ' | awk '{ gsub(/[[:blank:]]+/, " "); sub(/^[[:blank:]]+/, ""); sub(/[[:blank:]]+$/, ""); print }')"
      printf -- '- [Round %d -> %d 人类拍板裁决] %s\n' "${ROUND_COUNT:-2}" "$NEW_MAX" "$CS_DEC_FLAT" >> "${STATE_DIR}/human-decisions.md"
      NEW_REG_DEC="$(decision_cksum)"
    fi
    {
      printf 'PARENT_REF=%q\n' "${PARENT_REF:-}"
      printf 'REVIEW_MODE=%q\n' "${REVIEW_MODE:-standard}"
      printf 'CONTRACT_HIT_SUMMARY=%q\n' "${CONTRACT_HIT_SUMMARY:-}"
      printf 'MERGE_BASE=%q\n' "${MERGE_BASE:-}"
      printf 'PRE_FIX_SHA=%q\n' "${PRE_FIX_SHA:-}"
      printf 'POST_FIX_SHA=%q\n' "${POST_FIX_SHA:-}"
      printf 'LAST_REVIEWED_SHA=%q\n' "${LAST_REVIEWED_SHA:-${POST_FIX_SHA:-$PRE_FIX_SHA}}"
      printf 'LAST_VERDICT_FILE=%q\n' "${LAST_VERDICT_FILE:-${STATE_DIR}/r2-verdict.md}"
      printf 'CONSUMED_REBUTTAL_CKSUM=%q\n' "${CONSUMED_REBUTTAL_CKSUM:-}"
      printf 'APPROVED_DECISION_CKSUM=%q\n' "$NEW_REG_DEC"
      printf 'CONSUMED_DECISION_CKSUM=%q\n' "${CONSUMED_DECISION_CKSUM:-}"
      printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
      printf 'ROUND_COUNT=%d\n' "${ROUND_COUNT:-2}"
      printf 'MAX_ROUNDS=%d\n' "$NEW_MAX"
      printf 'HALTED_42=0\n'
      printf 'SAVED_ALLOW_GOV=%q\n' "${SAVED_ALLOW_GOV:-0}"
      printf 'PLAN_BOUND_REV=%q\n' "${PLAN_BOUND_REV:-0}"
      printf 'PLAN_BOUND_SHA=%q\n' "${PLAN_BOUND_SHA:-}"
      printf 'PLAN_SPEC_EXEMPT=%q\n' "${PLAN_SPEC_EXEMPT:-0}"
      printf 'PLAN_BOUND_SPEC_B64=%q\n' "${PLAN_BOUND_SPEC_B64:-}"
      printf 'NEXT_CMD=%q\n' "r3"
      printf 'R1_VERDICT=%q\n' "${R1_VERDICT:-CHANGES_REQUESTED}"
      printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
    } > "${STATE_DIR}/state.env"
    echo "[封账续审已授权] 已保留原 R1 封账账单 (${STATE_DIR}/r1-ledger.md) 免受移动球门干扰，并单次解锁第 ${NEW_MAX} 轮增量收口额度$( (( CS_HAS_DECISION == 1 )) && printf '（已写入人类权威拍板裁决至 %s/human-decisions.md，将自动注入下一轮评审 Prompt，无需修改代码亦可直接重审）' "$STATE_DIR" )（请运行: scripts/local-peer-review.sh r3）。"
    ;;

  status)
    validate_reviewer_settings || exit 1
    HEAD_NOW="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    ST_MODE="$(resolve_peer_review_mode)"
    ST_HOST="$(detect_host_generator)"
    ST_REV="$(select_peer_cli_candidate "$ST_MODE" "$ST_HOST" "1" "STANDARD")"
    echo "分支: ${CURRENT_BRANCH} | HEAD: ${HEAD_NOW:0:7} | 状态目录: ${STATE_DIR}"
    echo "评审配置: mode=${ST_MODE} | host=${ST_HOST} | reviewer=${ST_REV} | effort(FAST/STANDARD/DEEP)=$(resolve_profile_raw_effort FAST)/$(resolve_profile_raw_effort STANDARD)/$(resolve_profile_raw_effort DEEP)"
    ensure_safe_state_dir "$STATE_DIR" "plan-state.json"
    ensure_safe_state_path "${STATE_DIR}/state.env"
    ensure_safe_state_path "${STATE_DIR}/APPROVED"
    ensure_safe_state_path "${STATE_DIR}/human-decisions.md"
    [[ -f "${STATE_DIR}/state.env" ]] && cat "${STATE_DIR}/state.env" || echo "尚未发起本地封账评审。"
    ST_REG_DEC=""
    if [[ -f "${STATE_DIR}/state.env" ]]; then
      ST_REG_DEC="$(safe_source_state_file "${STATE_DIR}/state.env" 2>/dev/null || true; printf '%s' "${APPROVED_DECISION_CKSUM:-}")"
    fi
    ST_CUR_DEC="$(decision_cksum)"
    if [[ -n "$ST_CUR_DEC" || -n "$ST_REG_DEC" ]]; then
      if [[ -n "$ST_REG_DEC" && "$ST_CUR_DEC" == "$ST_REG_DEC" ]]; then
        echo "HUMAN_DECISIONS=$(wc -l < "${STATE_DIR}/human-decisions.md" | tr -d '[:space:]')"
      else
        echo "HUMAN_DECISIONS=UNREGISTERED_OR_TAMPERED"
      fi
    fi
    plan_state_run "status" "$STATE_DIR"
    if [[ -f "${STATE_DIR}/APPROVED" ]]; then
      APP_SHA="$(cat "${STATE_DIR}/APPROVED")"
      if ! plan_state_run "check-approval-allowed" "$STATE_DIR"; then
        echo "APPROVAL_STATUS=INVALIDATED_BY_PLAN_STATE (计划状态已驳回或异常，旧通行证无效)"
      elif [[ "$APP_SHA" == "$HEAD_NOW" ]]; then
        echo "APPROVAL_STATUS=VALID (${APP_SHA:0:7})"
      else
        echo "APPROVAL_STATUS=STALE (获批快照 ${APP_SHA:0:7} != 当前 HEAD ${HEAD_NOW:0:7}，需重跑 r1)"
      fi
    fi
    ensure_safe_state_dir "$SPEC_STATE_ROOT"
    for senv in "${SPEC_STATE_ROOT}"/spec-*/spec-state.env; do
      [[ -e "$senv" || -L "$senv" ]] || continue
      ensure_safe_state_path "$senv"
      [[ -f "$senv" ]] || continue
      sdir="$(dirname "$senv")"
      (
        safe_source_state_file "$senv"
        [[ -n "${SPEC_REL_PATH:-}" ]] && [[ -f "${REPO_ROOT}/${SPEC_REL_PATH}" ]] || exit 0
        cur_sh="$(file_sha256 "${REPO_ROOT}/${SPEC_REL_PATH}")"
        if [[ -f "${sdir}/SPEC_APPROVED" ]]; then
          if [[ "$(cat "${sdir}/SPEC_APPROVED")" == "$cur_sh" ]]; then
            echo "SPEC_APPROVAL_STATUS[${SPEC_REL_PATH}]=VALID"
          else
            echo "SPEC_APPROVAL_STATUS[${SPEC_REL_PATH}]=STALE (蓝图内容已变更，需重跑 contract-spec)"
          fi
        elif [[ "${SPEC_HALTED_42:-0}" == "1" ]]; then
          echo "SPEC_APPROVAL_STATUS[${SPEC_REL_PATH}]=HALTED_42"
        else
          echo "SPEC_APPROVAL_STATUS[${SPEC_REL_PATH}]=PENDING (${SPEC_NEXT_CMD:-contract-spec-r2})"
        fi
        st_sp_cur="$(spec_decision_cksum "$sdir")"
        st_sp_reg="${SPEC_APPROVED_DECISION_CKSUM:-}"
        if [[ -n "$st_sp_cur" || -n "$st_sp_reg" ]]; then
          if [[ -n "$st_sp_reg" && "$st_sp_cur" == "$st_sp_reg" ]]; then
            echo "SPEC_HUMAN_DECISIONS[${SPEC_REL_PATH}]=$(wc -l < "${sdir}/human-decisions.md" | tr -d '[:space:]')"
          else
            echo "SPEC_HUMAN_DECISIONS[${SPEC_REL_PATH}]=UNREGISTERED_OR_TAMPERED"
          fi
        fi
      )
    done
    ;;

  minors)
    minor_ledger_run "print" "" "" "" ""
    ;;

  reset)
    ensure_safe_state_dir "$STATE_DIR"
    ensure_safe_state_dir "$SPEC_STATE_ROOT"
    if [[ "${2:-}" == "--all" ]]; then
      plan_state_run "reset-plan" "$STATE_DIR"
      rm -rf "$SPEC_STATE_ROOT"
      echo "已重置分支 ${CURRENT_BRANCH} 及当前 Worktree 全部契约蓝图的本地封账评审状态（已拒绝的 PLAN_REJECTED 仍保留至新计划获批）。"
    elif [[ -n "${2:-}" ]]; then
      NORM_RESET_ARG="${2#./}"
      NORM_RESET_ARG="${NORM_RESET_ARG#/}"
      if RESET_SPEC_FILE="$(resolve_input_file "$2" 2>/dev/null)" && RESET_SPEC_REL="$(to_repo_rel_path "$RESET_SPEC_FILE" 2>/dev/null)"; then
        rm -rf "$(spec_state_dir_for "$RESET_SPEC_REL")"
        echo "已重置契约蓝图 '${RESET_SPEC_REL}' 的封账深审状态。"
      elif [[ -n "$NORM_RESET_ARG" ]] && [[ -d "$(spec_state_dir_for "$NORM_RESET_ARG")" ]]; then
        RESET_SPEC_REL="$NORM_RESET_ARG"
        rm -rf "$(spec_state_dir_for "$RESET_SPEC_REL")"
        echo "已清理已删除契约蓝图 '${RESET_SPEC_REL}' 的历史封账深审状态。"
      else
        echo "ERROR: 找不到要重置的仓库内契约蓝图或对应评审记录: $2" >&2
        exit 1
      fi
    else
      plan_state_run "reset-plan" "$STATE_DIR"
      echo "已重置分支 ${CURRENT_BRANCH} 的本地代码封账评审状态（已拒绝的 PLAN_REJECTED 仍保留至新计划获批；如需重置契约蓝图请传 reset <spec.md> 或 reset --all）。"
    fi
    ;;

  *)
    echo "用法: scripts/local-peer-review.sh {plan <plan.md> | contract-spec <design.md> [ctx...] | contract-spec-r2 <design.md> | contract-spec-r3 <design.md> | contract-r1 [parent-branch] | r1 [parent-branch] | r2 | r3 | continue-sealed --human-approved [--decision \"<text>\" | --decision-file <path>] [spec.md] | status | minors | reset}"
    exit 1
    ;;
esac
