#!/usr/bin/env bash
set -euo pipefail

# scripts/local-peer-review.sh — 左移分层契约深审与本地无状态封账单调收敛评审引擎 (v3.4)
# 退出码契约:
#   0  评审通过 (VERDICT: APPROVED)
#   1  存在可自动收敛的 P0/P1 待修项 (R1->R2 或收敛态 R2->R3，严禁停机请示人类) 或前置参数/预检校验未通过
#   2  未找到可用评审 CLI（或 cross 模式下无合规异构 CLI）
#   3  评审 CLI 调用异常/限流/未输出有效 VERDICT 标记（不扣减封账轮次，可直接重试）
#   42 触发硬熔断（R2 发散/纯申诉驳回/架构契约冲突/R3 收口未过，或评审子进程违反只读红线擅自修改工作区/.wt-meta），立即停机交人类拍板

CALLER_PWD="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
  local cur="$sp"
  [[ "$cur" != /* ]] && cur="${REPO_ROOT}/${cur#./}"
  while [[ -n "$cur" && "$cur" != "/" && "$cur" != "." ]]; do
    if [[ -L "$cur" ]]; then
      echo "ERROR: 拒绝访问包含符号链接的状态路径: ${sp} (发现软链接组件: ${cur})" >&2
      exit 1
    fi
    [[ "$cur" == "$REPO_ROOT" ]] && break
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
  ensure_safe_state_path "$sd"
  if [[ -d "$sd" ]]; then
    local sym_hit
    sym_hit="$(find "$sd" -type l -print -quit 2>/dev/null || true)"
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
ensure_safe_state_dir "$STATE_DIR"
ensure_safe_state_dir "$SPEC_STATE_ROOT"
mkdir -p "$STATE_DIR"

# Initializer Agent 在阶段 1 将下方替换为实测命令（DEFAULT_PEER_CMD 留空则走运行时 self/cross 与三档 effort 动态路由）
DEFAULT_VERIFY_CMD="go vet ./internal/... ./cmd/... && go build ./... && go test -run=^$ ./tests/e2e/... ./tests/integration/... && go test -race -p 1 ./internal/... ./cmd/..."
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

run_peer_llm() {
  local prompt_file="$1"
  local output_file="$2"
  local profile="${3:-STANDARD}"
  validate_reviewer_settings || exit 1
  local mode host_gen raw_effort res_model res_effort eff_banner chosen_cli pre_fp post_fp
  local active_cmd="${PEER_REVIEW_CMD:-$DEFAULT_PEER_CMD}"
  local cli_rc=0 sel_rc=0
  mode="$(resolve_peer_review_mode)"
  host_gen="$(detect_host_generator)"
  raw_effort="$(resolve_profile_raw_effort "$profile")"
  rm -f "$output_file"

  if [[ -n "$active_cmd" ]] && [[ "$active_cmd" != "<"* ]]; then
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
        invoke_cli_family "$active_cmd" "$prompt_file" "$res_model" "$res_effort" | tee "$output_file" || cli_rc=$?
      else
        echo "[Peer Review] mode=${mode} | host=${host_gen} | reviewer=custom-cmd | profile=${profile} | model=${PEER_MODEL:-custom} | effort=${raw_effort}" >&2
        ( eval "$active_cmd" ) < "$prompt_file" | tee "$output_file" || cli_rc=$?
      fi
      post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
      if [[ "$pre_fp" != "$post_fp" ]]; then
        rm -f "$output_file"
        echo "ERROR [硬熔断 exit=42]: 只读评审红线违规！评审子进程擅自修改了工作区文件、未跟踪文件或评审印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
        GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
        exit 42
      fi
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
  invoke_cli_family "$chosen_cli" "$prompt_file" "$res_model" "$res_effort" | tee "$output_file" || cli_rc=$?
  post_fp="$(snapshot_worktree_fingerprint "$output_file")" || { rm -f "$output_file"; echo "ERROR [硬熔断 exit=42]: 工作区只读指纹采样失败！" >&2; exit 42; }
  if [[ "$pre_fp" != "$post_fp" ]]; then
    rm -f "$output_file"
    echo "ERROR [硬熔断 exit=42]: 只读评审红线违规！评审子进程 (${chosen_cli}) 擅自修改了工作区文件、未跟踪文件或评审印章，严禁自动重跑覆盖现场，请人工核查以下变更：" >&2
    GIT_CONFIG_NOSYSTEM=1 git -c core.fsmonitor=false -c core.hooksPath=/dev/null -c core.quotepath=false status --short >&2 || true
    exit 42
  fi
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
  done < <(git -c core.quotepath=false diff --diff-filter=ACMR --no-renames --name-only "$base_sha" "$head_sha")
}

is_head_approved() {
  local head_sha
  head_sha="$(git rev-parse HEAD)"
  ensure_safe_state_path "${STATE_DIR}/APPROVED"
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
  if [[ -z "$VERIFY_CMD" ]] || [[ "$VERIFY_CMD" == "<"* ]]; then
    echo "[Preflight] 未配置 LOCAL_VERIFY_CMD，跳过本地预检。"
    return 0
  fi
  echo "[Preflight] 先跑本地确定性门禁（零 Token 消耗拦截编译/类型/单测错误）: $VERIFY_CMD"
  local pre_rc=0
  ( CI="${CI:-true}" eval "$VERIFY_CMD" < /dev/null ) || pre_rc=$?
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
        if (val == "ARCH_CONTRACT_CONFLICT") esc = "ARCH_CONTRACT_CONFLICT"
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

MODE="${1:-help}"
if [[ "$MODE" != "help" && "$MODE" != "-h" && "$MODE" != "--help" ]]; then
  validate_reviewer_settings || exit 1
fi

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
    PLAN_PROMPT="${STATE_DIR}/plan-prompt.txt"
    PLAN_OUT="${STATE_DIR}/plan-review.md"
    {
      cat <<EOF
你是独立无状态只读架构评审员（Fresh Stateless Read-Only Reviewer，零编码上下文偏见）。请用不超过 30 秒审阅下方单域常规实施计划（Plan 微审），严禁讨论代码风格、命名品味或过度设计。
仅围绕以下 3 个维度排查致命架构硬伤（最多列出 3 条，若无硬伤直接放行）：
1. 接口契约、数据结构与调用边界是否存在明显自相矛盾或越界破坏共享契约（若触及跨模块契约/DB 表结构，必须打回要求先拆 contract-spine 走深度契约审查）？
2. 核心异常分支、并发幂等、事务回滚或鉴权边界是否有致命遗漏？
3. PR 切片是否满足每层核心手写逻辑 <= 250 行（新子域上限 400 行）且每层可独立编译单测、支持由底向上逐层独立合入主干？

输出格式要求：
- 若存在致命硬伤，按 [P1]..[P3] 编号给出具体修正建议，并在最后一行单独输出:
VERDICT: CHANGES_REQUESTED
- 若无致命硬伤，简述确认结论，并在最后一行单独输出:
VERDICT: APPROVED

=== 待审单域计划文档 (${RAW_PLAN}) ===
EOF
      cat "$PLAN_FILE"
    } > "$PLAN_PROMPT"
    echo "=== [Gate 0 · 单域 Plan 30s 前置微审] 正在审阅 ${RAW_PLAN} ==="
    run_peer_llm "$PLAN_PROMPT" "$PLAN_OUT" "FAST"
    VERDICT="$(require_valid_verdict "$PLAN_OUT")"
    if [[ "$VERDICT" == "APPROVED" ]]; then
      echo "[Plan 微审通过] 架构与切片边界清晰，可开始第一层 TDD 编码。"
      exit 0
    else
      echo "[Plan 微审需修正] 请在写业务代码前按 ${PLAN_OUT} 修正计划（最多再微调 1 次，严禁反复拉锯）。" >&2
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
      rm -f "${SPEC_DIR}/SPEC_APPROVED" "${SPEC_DIR}/spec-state.env" "${SPEC_DIR}/rebuttal.md" "${SPEC_DIR}"/spec-r*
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
3. 若未核销项涉及业务产品目标根本冲突或必须破坏外部已发布协议需人类拍板，将 ESCALATION_REASON 标为 ARCH_CONTRACT_CONFLICT，否则标为 NONE。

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
ESCALATION_REASON: <NONE 或 ARCH_CONTRACT_CONFLICT>
VERDICT: APPROVED
（或当 UNRESOLVED_COUNT + NEW_REGRESSIONS > 0 时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } >> "$SPEC_R2_PROMPT"

    echo "=== [Gate 0 · 脊柱契约蓝图深审 R2 封账核销] 正在核验 ${SPEC_REL} ==="
    run_peer_llm "$SPEC_R2_PROMPT" "$SPEC_R2_OUT" "DEEP"
    VERDICT="$(require_valid_verdict "$SPEC_R2_OUT")"
    cp -f "$SPEC_FILE" "${SPEC_DIR}/spec-last.snapshot.md"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      {
        printf 'SPEC_REL_PATH=%q\n' "$SPEC_REL"
        printf 'SPEC_R1_SHA256=%q\n' "$SPEC_R1_SHA256"
        printf 'SPEC_LAST_SHA256=%q\n' "$CUR_SPEC_HASH"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "$SPEC_R2_OUT"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "$CUR_SPEC_REB"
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
      IFS='|' read -r UNRES_C NEW_REG_C ESC_C <<< "$(parse_r2_convergence "$SPEC_R2_OUT" "${SPEC_BLOCKER_COUNT:-1}")"
      TOT_REM_C=$(( UNRES_C + NEW_REG_C ))
      CAN_SPEC_R3=0
      SPEC_HALT_WHY=""
      if [[ "$ESC_C" == "ARCH_CONTRACT_CONFLICT" ]]; then
        SPEC_HALT_WHY="涉及跨系统/外部协议根本冲突 (ARCH_CONTRACT_CONFLICT)"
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
    if [[ "$CUR_SPEC_HASH" == "${SPEC_LAST_SHA256:-}" ]]; then
      if [[ -z "$CUR_SPEC_REB" ]] || [[ "$CUR_SPEC_REB" == "${SPEC_CONSUMED_REBUTTAL_CKSUM:-}" ]]; then
        echo "ERROR: 契约蓝图 '${SPEC_REL}' 相较上一轮未发生任何修改（且 rebuttal.md 未更新，本次未扣减轮次）。" >&2
        exit 1
      fi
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
【终审封账免追诉铁律】：所有在前序核销记录中已标为 RESOLVED 的 [Ci] 契约项永久销号免追诉，严禁翻案！本轮仅核查上一轮残留的 UNRESOLVED 尾项是否在本次修订中彻底闭环，以及本次修订是否引入与存量仓库冲突的新契约矛盾。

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
      if [[ -s "$SPEC_STEP_DIFF" ]]; then cat "$SPEC_STEP_DIFF"; else echo "（本轮未修改蓝图正文，请结合上方架构申诉说明核对）"; fi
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
      safe_source_state_file "${STATE_DIR}/state.env"
      if [[ "${HALTED_42:-0}" == "1" ]]; then
        echo "ERROR [封账评审硬熔断已激活]: 当前分支已在第 ${ROUND_COUNT:-2} 轮触发硬熔断（详见 ${LAST_VERDICT_FILE:-${STATE_DIR}/r2-verdict.md}）！" >&2
        echo "严禁重跑 r1 绕过封账熔断！请立即停机交人类开发者拍板（人类授权继续修补执行 continue-sealed --human-approved，推翻重做才执行 reset）。" >&2
        exit 42
      elif [[ "${ROUND_COUNT:-0}" -ge 1 ]]; then
        echo "ERROR: 当前分支已完成第 1 轮封账初审（账单已冻结于 ${STATE_DIR}/r1-ledger.md）！" >&2
        echo "为防止评审员移动球门，修复后请直接运行增量核销: scripts/local-peer-review.sh ${NEXT_CMD:-r2}" >&2
        echo "（严禁擅自执行 reset 摧毁封账保护；仅在架构推翻重做且获人类确认时才执行 reset）" >&2
        exit 1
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
      rm -f "${STATE_DIR}/APPROVED" "${STATE_DIR}/state.env" "${STATE_DIR}/rebuttal.md" "${STATE_DIR}"/r*-*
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
      echo "$PRE_FIX_SHA" > "${STATE_DIR}/APPROVED"
      echo "[Info] 当前提交相对于 ${PARENT_REF} 仅包含锁文件变更，已自动签发绑定当前 HEAD 的通行证 (${PRE_FIX_SHA:0:7})。"
      exit 0
    fi

    R1_PROMPT="${STATE_DIR}/r1-prompt.txt"
    R1_LEDGER="${STATE_DIR}/r1-ledger.md"
    {
      cat <<EOF
你是独立无状态只读代码评审员（第 1 轮：封账初审 / Sealed First-Pass Review | 评审强度: ${REVIEW_MODE}）。
当前分支: ${CURRENT_BRANCH} | 父基线: ${PARENT_REF} (${MERGE_BASE:0:7}..${PRE_FIX_SHA:0:7})

【铁血评审纪律 — 违反即视为无效评审】
1. 仅限 P0/P1 阻断（严禁吹毛求疵）：只有确凿的崩溃/空指针、业务逻辑或状态机错误、并发竞态/事务漏回滚、鉴权/注入安全漏洞、越界篡改保护文件、重构破坏外部行为等价、单层独立合入主干会破坏编译/现有功能、违反下方脊柱契约红线、或核心变更缺失有效单测，才允许打回（CHANGES_REQUESTED）。
2. P2/P3 一律免拦：变量命名偏好、函数拆分品味、注释措辞、假想未来扩展性、代码风格一律不得作为阻断项（可将非阻断 Minor 观察附在末尾备忘，但必须输出 APPROVED）；随业务提交同车新增/更新的常规 docs/solutions/**/*.md 疑难经验沉淀属合法伴生文档（只要未泄露真实凭据且技术描述与代码一致，严禁判为越界混装）。
3. 一次性封账上限：阻断项最多列出 ${MAX_R1_BLOCKERS} 条，必须按 [B1]..[B${MAX_R1_BLOCKERS}] 独立成行编号写明「文件路径 + 行号/函数 + 触发缺陷的具体机制 + 最小修复与单测验收标准」。未在本轮账单列出的未改动代码，后续轮次一律封账免追诉！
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
          if [[ -n "$approved_spec_rel" ]] && [[ -f "${REPO_ROOT}/${approved_spec_rel}" ]] && [[ "$(cat "${sdir}/SPEC_APPROVED")" == "$(file_sha256 "${REPO_ROOT}/${approved_spec_rel}")" ]]; then
            local_ctx_args+=("$approved_spec_rel")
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
      done < <(git -c core.quotepath=false diff --diff-filter=ACMR --no-renames --name-only "$MERGE_BASE" "HEAD")
      append_safe_repo_context_files "$R1_PROMPT" "" "${local_ctx_args[@]+"${local_ctx_args[@]}"}"
    fi
    {
      cat <<EOF

=== 本层净增量 Diff (${MERGE_BASE:0:7}..${PRE_FIX_SHA:0:7}) ===
EOF
      cat "$DIFF_FILE"
      cat <<EOF

请输出结构化审查账单，并在末尾最后两行严格按以下格式输出阻断项总数与判定标记：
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
      printf 'R1_BLOCKER_COUNT=%d\n' "$R1_BLOCKER_COUNT"
      printf 'ROUND_COUNT=1\n'
      printf 'MAX_ROUNDS=2\n'
      printf 'HALTED_42=0\n'
      printf 'NEXT_CMD=%q\n' "$NEXT_CMD_VAL"
      printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-0}"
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

请逐条输出 [B1]..[Bk] 的 RESOLVED / UNRESOLVED 核销结论，并在末尾最后四行严格输出以下结构化收敛统计与判定标记：
UNRESOLVED_COUNT: <剩余未解决的R1阻断项整数>
NEW_REGRESSIONS: <本次补丁新引入的确凿P0/P1缺陷整数>
ESCALATION_REASON: <NONE 或 ARCH_CONTRACT_CONFLICT>
VERDICT: APPROVED
（或当 UNRESOLVED_COUNT + NEW_REGRESSIONS > 0 时最后一行输出 VERDICT: CHANGES_REQUESTED）
EOF
    } > "$R2_PROMPT"

    R2_PROFILE="STANDARD"
    [[ "${REVIEW_MODE:-standard}" == "contract" ]] && R2_PROFILE="DEEP"
    echo "=== [Round 2 · 封账账单增量核销 (${R2_PROFILE})] 仅审补丁 ${PRE_FIX_SHA:0:7}..${CURRENT_SHA:0:7} ==="
    run_peer_llm "$R2_PROMPT" "$R2_OUT" "$R2_PROFILE"
    VERDICT="$(require_valid_verdict "$R2_OUT")"

    if [[ "$VERDICT" == "APPROVED" ]]; then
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
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=2\n'
        printf 'MAX_ROUNDS=2\n'
        printf 'HALTED_42=0\n'
        printf 'NEXT_CMD=%q\n' "DONE"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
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
      IFS='|' read -r UNRESOLVED_CNT NEW_REG_CNT ESC_REASON <<< "$(parse_r2_convergence "$R2_OUT" "${R1_BLOCKER_COUNT:-1}")"
      TOTAL_REMAINING=$(( UNRESOLVED_CNT + NEW_REG_CNT ))
      CAN_AUTO_R3=0
      HALT_REASON=""

      if [[ "$ESC_REASON" == "ARCH_CONTRACT_CONFLICT" ]]; then
        HALT_REASON="涉及公共契约或架构语义分歧 (ARCH_CONTRACT_CONFLICT)"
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
          printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
          printf 'ROUND_COUNT=2\n'
          printf 'MAX_ROUNDS=3\n'
          printf 'HALTED_42=0\n'
          printf 'NEXT_CMD=%q\n' "r3"
          printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
          printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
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
          printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
          printf 'ROUND_COUNT=2\n'
          printf 'MAX_ROUNDS=2\n'
          printf 'HALTED_42=1\n'
          printf 'NEXT_CMD=%q\n' "HALTED"
          printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
          printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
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

    if [[ "$CURRENT_SHA" == "$BASE_R_SHA" ]]; then
      if [[ -z "$CUR_REB_CKSUM" ]] || [[ "$CUR_REB_CKSUM" == "${CONSUMED_REBUTTAL_CKSUM:-}" ]]; then
        echo "ERROR: HEAD 仍停留在上一轮快照 (${BASE_R_SHA:0:7})，未检测到新的收口修复与单测 commit（且 rebuttal.md 未更新，本次未扣减轮次）。" >&2
        exit 1
      fi
    elif ! git merge-base --is-ancestor "$BASE_R_SHA" "$CURRENT_SHA" || ! git merge-base --is-ancestor "$PRE_FIX_SHA" "$CURRENT_SHA"; then
      echo "ERROR: 检测到 git commit --amend 或 rebase 改写了封账评审基线 (${BASE_R_SHA:0:7})！严禁改写历史抹除对比基线；确需重开请经人类确认后执行 reset。" >&2
      exit 1
    fi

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

【终审封账免追诉铁律 — 违反即视为无效评审】
1. 所有在前序核销记录中已标记为 RESOLVED 的条目已永久封账销号，绝对禁止翻案重审！
2. 本轮仅允许核查以下两件事：
   (a) 上一轮残留的 UNRESOLVED / 新增回归尾项，是否已在本次收口补丁（结合累计修复上下文）中妥善修复并补齐有效单测（或被新申诉证据合理证伪）；
   (b) 本次新增收口补丁 (${BASE_R_SHA:0:7}..${CURRENT_SHA:0:7}) 本身是否引入了新的 P0/P1 崩溃、逻辑错误或安全漏洞。
3. 若当前为 contract 脊柱契约深审模式，必须确认补齐的契约序列化往返/缺省兼容单测或强类型断言真实可执行（严禁以 #[ignore]、.skip 或空测试体蒙混过关）。
4. 严禁对 R1 未报错的未改动代码追加任何新意见！严禁因 P2/P3 命名、拆分品味或注释措辞阻断放行！（随收口补丁同车新增/更新的常规 docs/solutions/**/*.md 经验沉淀属合法伴生文档，只要未泄露真实凭据且与代码一致，不得阻断放行。）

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
      cat "$STEP_DIFF"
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
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=%d\n' "$NEXT_ROUND"
        printf 'MAX_ROUNDS=%d\n' "${MAX_ROUNDS:-3}"
        printf 'HALTED_42=0\n'
        printf 'NEXT_CMD=%q\n' "DONE"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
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
        printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
        printf 'ROUND_COUNT=%d\n' "$NEXT_ROUND"
        printf 'MAX_ROUNDS=%d\n' "${MAX_ROUNDS:-3}"
        printf 'HALTED_42=1\n'
        printf 'NEXT_CMD=%q\n' "HALTED"
        printf 'R1_VERDICT=%q\n' "$R1_VERDICT"
        printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
        printf 'SAVED_ALLOW_GOV=%q\n' "${ALLOW_GOVERNANCE_EDIT:-${SAVED_ALLOW_GOV:-0}}"
        printf 'R3_VERDICT=%q\n' "$VERDICT"
      } > "${STATE_DIR}/state.env"
      echo "ERROR [封账收口硬熔断触发]: 第 ${NEXT_ROUND} 轮封账收口仍未通过（详见 ${R3_OUT}）！" >&2
      echo "已达自动封账收口上限，严禁 Agent 擅自调用 reset 或 continue-sealed！请立即停机并交人类开发者 30 秒拍板裁决（人类指示继续修补后执行 scripts/local-peer-review.sh continue-sealed --human-approved）。" >&2
      exit 42
    fi
    ;;

  continue-sealed)
    if [[ "${2:-}" != "--human-approved" ]]; then
      echo "ERROR: continue-sealed 仅限人类开发者明确拍板授权后调用（精确语法: scripts/local-peer-review.sh continue-sealed --human-approved [可选:spec.md]）！严禁 Agent 未经人类当轮指令擅自解锁熔断。" >&2
      exit 1
    fi
    if [[ -n "${3:-}" ]]; then
      if ! TARGET_SPEC_FILE="$(resolve_input_file "$3")" || ! TARGET_SPEC_REL="$(to_repo_rel_path "$TARGET_SPEC_FILE")"; then
        echo "ERROR: 找不到有效的仓库内契约蓝图: $3" >&2
        exit 1
      fi
      TARGET_SPEC_DIR="$(spec_state_dir_for "$TARGET_SPEC_REL")"
      ensure_safe_state_dir "$TARGET_SPEC_DIR"
      ensure_safe_state_path "${TARGET_SPEC_DIR}/SPEC_APPROVED"
      if [[ ! -f "${TARGET_SPEC_DIR}/spec-state.env" ]]; then
        echo "ERROR: '${TARGET_SPEC_REL}' 不存在进行中的契约深审会话。" >&2
        exit 1
      fi
      safe_source_state_file "${TARGET_SPEC_DIR}/spec-state.env"
      CUR_TARGET_HASH="$(file_sha256 "$TARGET_SPEC_FILE")"
      if [[ -f "${TARGET_SPEC_DIR}/SPEC_APPROVED" ]] && [[ "$(cat "${TARGET_SPEC_DIR}/SPEC_APPROVED")" == "$CUR_TARGET_HASH" ]]; then
        echo "[Info] 契约蓝图 '${TARGET_SPEC_REL}' 已持有有效 SPEC_APPROVED 印章，无需解锁。"
        exit 0
      fi
      if [[ "${SPEC_HALTED_42:-0}" != "1" ]] && (( ${SPEC_ROUND:-0} < ${SPEC_MAX_ROUNDS:-2} )); then
        echo "[Info] 契约蓝图 '${TARGET_SPEC_REL}' 尚未触发硬熔断，请直接按流程运行: scripts/local-peer-review.sh ${SPEC_NEXT_CMD:-contract-spec-r2} ${TARGET_SPEC_REL}"
        exit 0
      fi
      if (( ${SPEC_ROUND:-0} >= 5 )); then
        echo "ERROR: 契约蓝图单次封账会话已达 5 轮物理上限，请执行 reset 后重新梳理架构。" >&2
        exit 1
      fi
      NEW_SPEC_MAX=$(( ${SPEC_ROUND:-2} + 1 ))
      {
        printf 'SPEC_REL_PATH=%q\n' "${SPEC_REL_PATH:-$TARGET_SPEC_REL}"
        printf 'SPEC_R1_SHA256=%q\n' "${SPEC_R1_SHA256:-}"
        printf 'SPEC_LAST_SHA256=%q\n' "${SPEC_LAST_SHA256:-}"
        printf 'SPEC_LAST_VERDICT_FILE=%q\n' "${SPEC_LAST_VERDICT_FILE:-${TARGET_SPEC_DIR}/spec-r2-verdict.md}"
        printf 'SPEC_CONSUMED_REBUTTAL_CKSUM=%q\n' "${SPEC_CONSUMED_REBUTTAL_CKSUM:-}"
        printf 'SPEC_BLOCKER_COUNT=%d\n' "${SPEC_BLOCKER_COUNT:-1}"
        printf 'SPEC_ROUND=%d\n' "${SPEC_ROUND:-2}"
        printf 'SPEC_MAX_ROUNDS=%d\n' "$NEW_SPEC_MAX"
        printf 'SPEC_HALTED_42=0\n'
        printf 'SPEC_NEXT_CMD=%q\n' "contract-spec-r3"
        printf 'SPEC_R1_VERDICT=%q\n' "${SPEC_R1_VERDICT:-CHANGES_REQUESTED}"
        printf 'SPEC_R2_VERDICT=%q\n' "${SPEC_R2_VERDICT:-CHANGES_REQUESTED}"
      } > "${TARGET_SPEC_DIR}/spec-state.env"
      echo "[契约蓝图封账续审已授权] 已保留原契约封账账单并解锁第 ${NEW_SPEC_MAX} 轮收口额度（修订后请运行: scripts/local-peer-review.sh contract-spec-r3 ${TARGET_SPEC_REL}）。"
      exit 0
    fi
    if [[ ! -f "${STATE_DIR}/state.env" ]] || [[ ! -f "${STATE_DIR}/r1-ledger.md" ]]; then
      echo "ERROR: 当前分支不存在进行中的封账评审会话，无需 continue-sealed（请直接运行 r1）。" >&2
      exit 1
    fi
    safe_source_state_file "${STATE_DIR}/state.env"
    if is_head_approved; then
      echo "[Info] 当前 HEAD 已持有有效 APPROVED 通行证，无需解锁。"
      exit 0
    fi
    if [[ "${HALTED_42:-0}" != "1" ]] && (( ${ROUND_COUNT:-0} < ${MAX_ROUNDS:-2} )); then
      echo "[Info] 当前分支尚未触发硬熔断，可直接按流程运行: scripts/local-peer-review.sh ${NEXT_CMD:-r2}"
      exit 0
    fi
    if (( ${ROUND_COUNT:-0} >= 5 )); then
      echo "ERROR: 单次封账会话累计核销已达 5 轮物理上限，说明实现方向需重新梳理，请执行 scripts/local-peer-review.sh reset 后重开 r1。" >&2
      exit 1
    fi
    NEW_MAX=$(( ${ROUND_COUNT:-2} + 1 ))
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
      printf 'R1_BLOCKER_COUNT=%d\n' "${R1_BLOCKER_COUNT:-1}"
      printf 'ROUND_COUNT=%d\n' "${ROUND_COUNT:-2}"
      printf 'MAX_ROUNDS=%d\n' "$NEW_MAX"
      printf 'HALTED_42=0\n'
      printf 'SAVED_ALLOW_GOV=%q\n' "${SAVED_ALLOW_GOV:-0}"
      printf 'NEXT_CMD=%q\n' "r3"
      printf 'R1_VERDICT=%q\n' "${R1_VERDICT:-CHANGES_REQUESTED}"
      printf 'R2_VERDICT=%q\n' "${R2_VERDICT:-CHANGES_REQUESTED}"
    } > "${STATE_DIR}/state.env"
    echo "[封账续审已授权] 已保留原 R1 封账账单 (${STATE_DIR}/r1-ledger.md) 免受移动球门干扰，并单次解锁第 ${NEW_MAX} 轮增量收口额度（提交修复后请运行: scripts/local-peer-review.sh r3）。"
    ;;

  status)
    validate_reviewer_settings || exit 1
    HEAD_NOW="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    ST_MODE="$(resolve_peer_review_mode)"
    ST_HOST="$(detect_host_generator)"
    ST_REV="$(select_peer_cli_candidate "$ST_MODE" "$ST_HOST" "1" "STANDARD")"
    echo "分支: ${CURRENT_BRANCH} | HEAD: ${HEAD_NOW:0:7} | 状态目录: ${STATE_DIR}"
    echo "评审配置: mode=${ST_MODE} | host=${ST_HOST} | reviewer=${ST_REV} | effort(FAST/STANDARD/DEEP)=$(resolve_profile_raw_effort FAST)/$(resolve_profile_raw_effort STANDARD)/$(resolve_profile_raw_effort DEEP)"
    ensure_safe_state_dir "$STATE_DIR"
    ensure_safe_state_path "${STATE_DIR}/state.env"
    ensure_safe_state_path "${STATE_DIR}/APPROVED"
    [[ -f "${STATE_DIR}/state.env" ]] && cat "${STATE_DIR}/state.env" || echo "尚未发起本地封账评审。"
    if [[ -f "${STATE_DIR}/APPROVED" ]]; then
      APP_SHA="$(cat "${STATE_DIR}/APPROVED")"
      if [[ "$APP_SHA" == "$HEAD_NOW" ]]; then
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
      )
    done
    ;;

  reset)
    ensure_safe_state_dir "$STATE_DIR"
    ensure_safe_state_dir "$SPEC_STATE_ROOT"
    if [[ "${2:-}" == "--all" ]]; then
      rm -rf "$STATE_DIR" "$SPEC_STATE_ROOT"
      echo "已重置分支 ${CURRENT_BRANCH} 及当前 Worktree 全部契约蓝图的本地封账评审状态。"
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
      rm -rf "$STATE_DIR"
      echo "已重置分支 ${CURRENT_BRANCH} 的本地代码封账评审状态（如需重置契约蓝图请传 reset <spec.md> 或 reset --all）。"
    fi
    ;;

  *)
    echo "用法: scripts/local-peer-review.sh {plan <plan.md> | contract-spec <design.md> [ctx...] | contract-spec-r2 <design.md> | contract-spec-r3 <design.md> | contract-r1 [parent-branch] | r1 [parent-branch] | r2 | r3 | continue-sealed --human-approved [spec.md] | status | reset}"
    exit 1
    ;;
esac
