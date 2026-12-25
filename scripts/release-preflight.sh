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

# Initializer Agent 在阶段 1 填入全量测试 + 生产级打包命令
DEFAULT_RELEASE_BUILD_CMD="go vet ./internal/... ./cmd/... && go test -race -p 1 ./internal/... ./cmd/... && make build"
DEFAULT_PEER_CMD=""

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

SUBCMD="${1:-help}"
if [[ "$SUBCMD" != "help" && "$SUBCMD" != "-h" && "$SUBCMD" != "--help" ]]; then
  validate_reviewer_settings || exit 1
fi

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

    python3 - "$REPO_ROOT" "$QA_DIR" "$TAG" "$TRUNK_REF" "$FREEZE_SHA" "$HEAD_SHA" "$OVERRIDE_BASE_TAG" "$FORCE_FULL_STABLE" "$RESET_DEFAULT_BASE" "$ALLOW_HIST_SHA" <<'PY'
import glob
import json
import os
import re
import subprocess
import sys

repo_root, qa_dir, tag, trunk_ref, freeze_sha, head_sha, override_base_tag, force_full_stable, reset_default_base, allow_hist_sha = sys.argv[1:11]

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
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMR", "--name-only", tag_commit_ref(diff_base_tag), head_sha],
        text=True,
    ).splitlines()
else:
    diff_files = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "ls-files"],
        text=True,
    ).splitlines()

if last_stable_tag and last_stable_tag != diff_base_tag:
    stable_cycle_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMR", "--name-only", tag_commit_ref(last_stable_tag), head_sha],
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
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMRD", "--name-only", tag_commit_ref(prev_any_tag), head_sha],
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

stub_pattern = re.compile(r"(TODO\(stub\)|FIXME\(stub\)|NOT_IMPLEMENTED_STUB)")
exposed_stubs = []
for rel in full_cycle_prod:
    ab = os.path.join(repo_root, rel)
    if os.path.isfile(ab):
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

if baseline_mode == "initial_release" and len(changed_prod) > 25:
    baseline_mode = "initial_golden_plus_entrypoints"

golden_path = os.path.join(repo_root, "docs", "GOLDEN_JOURNEYS.md")
golden_ids = []
if os.path.isfile(golden_path):
    with open(golden_path, "r", encoding="utf-8") as gf:
        for line in gf:
            m = re.match(r"^(?:###\s+|[-*]\s+\*\*)(S\d{2,})\b", line.strip())
            if m and m.group(1) not in golden_ids:
                golden_ids.append(m.group(1))

def discover_tauri_version_confs():
    found = []
    for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
        for ab in sorted(glob.glob(os.path.join(repo_root, pat))):
            if not os.path.isfile(ab):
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

def _step_toml_ml_im(raw_line, ml_delim):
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
            if not in_sq and raw_line.startswith('"""', i):
                ml_delim = '"""'
                i += 3
                continue
            if not in_dq and raw_line.startswith("'''", i):
                ml_delim = "'''"
                i += 3
                continue
            if ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == "\\" and in_dq:
                i += 2
                continue
            i += 1
    return ml_delim

def _parse_toml_sec_im(raw_line):
    s = raw_line.strip()
    m = re.match(r"^(\[\[?)([^\]]+?)(\]\]?)(?:\s*#.*)?$", s)
    if not m or len(m.group(1)) != len(m.group(3)):
        return None
    inn = m.group(2).strip()
    if not inn or not re.match(r"^[A-Za-z_]", inn) or re.search(r"[,=]", inn):
        return None
    norm = re.sub(r"\s*\.\s*", ".", inn)
    return ("[[" + norm + "]]") if len(m.group(1)) == 2 else norm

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
            if cs == "package":
                has_p = True
            continue
        if cs == "package":
            mn = re.match(r"""^\s*name\s*=\s*(["'])(?!\1)([^"']+)\1""", ln)
            if mn and not p_nm:
                p_nm = mn.group(2)
            mv = re.match(r"""^\s*version\s*=\s*(["'])(?!\1)([^"']+)\1""", ln)
            if mv and p_v is None:
                p_v = mv.group(2)
        elif cs == "workspace.package":
            mv = re.match(r"""^\s*version\s*=\s*(["'])(?!\1)([^"']+)\1""", ln)
            if mv and w_v is None:
                w_v = mv.group(2)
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
            if re.match(r"^\s*source\s*=", ln):
                has_src = True
            mn = re.match(r"""^\s*name\s*=\s*["']([^"']+)["']""", ln)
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
for t_cand in discover_tauri_version_confs():
    if t_cand not in manifests:
        manifests.append(t_cand)
if os.path.isfile(os.path.join(repo_root, "pyproject.toml")):
    manifests.append("pyproject.toml")

tag_policy = os.environ.get("RELEASE_TAG_POLICY", "").strip()
ci_creates_release = False
wf_files = sorted(glob.glob(os.path.join(repo_root, ".github", "workflows", "*.yml")) + glob.glob(os.path.join(repo_root, ".github", "workflows", "*.yaml")))
has_controlled_tag_gate = any(
    os.path.isfile(os.path.join(repo_root, sp))
    for sp in ("scripts/verify-release-ci.mjs", "scripts/verify-release-ci.js", "scripts/verify-release-ci.sh", "scripts/verify-release-ci.py")
)
for wf in wf_files:
    try:
        wtxt = open(wf, "r", encoding="utf-8", errors="ignore").read()
    except OSError:
        continue
    wclean = "\n".join(ln for ln in wtxt.splitlines() if not ln.lstrip().startswith("#"))
    if "verify-release-ci" in wclean or "verify-master-ci" in wclean:
        has_controlled_tag_gate = True
    if re.search(r"\btags\s*:", wclean) and re.search(r"(softprops/action-gh-release|ncipollo/release-action|\bgh\s+release\s+create\b)", wclean):
        ci_creates_release = True
if tag_policy not in ("trunk-first", "adaptive"):
    tag_policy = "trunk-first" if has_controlled_tag_gate else "adaptive"

doc_coverage_script = ""
for dc_cand in ("scripts/release-doc-coverage.mjs", "scripts/release-doc-coverage.js", "scripts/release-doc-coverage.ts", "scripts/release-doc-coverage.py"):
    if os.path.isfile(os.path.join(repo_root, dc_cand)):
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
    "sticky_full_since_stable": (force_full_stable == "1"),
    "tag_policy": tag_policy,
    "ci_creates_release": ci_creates_release,
    "doc_coverage_script": doc_coverage_script,
    "changed_prod_files": changed_prod,
    "full_cycle_prod_count": len(full_cycle_prod),
    "migration_files": migration_files,
    "env_templates_changed": env_templates,
    "golden_ids": golden_ids,
    "detected_manifests": manifests,
}
with open(scope_file, "w", encoding="utf-8") as sf:
    json.dump(scope_data, sf, indent=2, ensure_ascii=False)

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
import json
import os
import re
import subprocess
import sys

repo_root, ver, qa_dir = sys.argv[1:4]
updated = []

for pkg_rel in ("package.json",):
    p = os.path.join(repo_root, pkg_rel)
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as fh:
            raw = fh.read()
        data = json.loads(raw)
        if "version" in data:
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
                with open(p, "w", encoding="utf-8") as fh:
                    fh.write(new_raw)
            updated.append(pkg_rel)

import glob

lock_rel = "package-lock.json"
lock_p = os.path.join(repo_root, lock_rel)
if "package.json" in updated and os.path.isfile(lock_p):
    with open(lock_p, "r", encoding="utf-8") as fh:
        ldata = json.load(fh)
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
            with open(lock_p, "w", encoding="utf-8") as fh:
                json.dump(ldata, fh, indent=2, ensure_ascii=False)
                fh.write("\n")
        updated.append(lock_rel)

tauri_cands = []
for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
    for ab in sorted(glob.glob(os.path.join(repo_root, pat))):
        if os.path.isfile(ab):
            rel = os.path.relpath(ab, repo_root).replace("\\", "/")
            if rel not in tauri_cands:
                tauri_cands.append(rel)

for tauri_rel in tauri_cands:
    p = os.path.join(repo_root, tauri_rel)
    if os.path.isfile(p):
        with open(p, "r", encoding="utf-8") as fh:
            data = json.load(fh)
        if not isinstance(data, dict):
            continue
        changed = False
        if "version" in data:
            if data["version"] != ver:
                data["version"] = ver
                changed = True
            updated.append(tauri_rel)
        elif isinstance(data.get("package"), dict) and "version" in data["package"]:
            if data["package"]["version"] != ver:
                data["package"]["version"] = ver
                changed = True
            updated.append(tauri_rel)
        if changed:
            with open(p, "w", encoding="utf-8") as fh:
                json.dump(data, fh, indent=2, ensure_ascii=False)
                fh.write("\n")

def _step_toml_ml(raw_line, ml_delim):
    i = 0
    n = len(raw_line)
    in_sq = False
    in_dq = False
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
            if not in_sq and raw_line.startswith('"""', i):
                ml_delim = '"""'
                i += 3
                continue
            if not in_dq and raw_line.startswith("'''", i):
                ml_delim = "'''"
                i += 3
                continue
            if ch == '"' and not in_sq:
                in_dq = not in_dq
            elif ch == "'" and not in_dq:
                in_sq = not in_sq
            elif ch == "\\" and in_dq:
                i += 2
                continue
            i += 1
    return ml_delim

def _parse_toml_sec(raw_line):
    s = raw_line.strip()
    m = re.match(r"^(\[\[?)([^\]]+?)(\]\]?)(?:\s*#.*)?$", s)
    if not m or len(m.group(1)) != len(m.group(3)):
        return None
    inner = m.group(2).strip()
    if not inner or not re.match(r"^[A-Za-z_]", inner) or re.search(r"[,=]", inner):
        return None
    norm = re.sub(r"\s*\.\s*", ".", inner)
    return ("[[" + norm + "]]") if len(m.group(1)) == 2 else norm

def bump_toml_section(path_rel, target_sections):
    p = os.path.join(repo_root, path_rel)
    if not os.path.isfile(p):
        return
    with open(p, "r", encoding="utf-8") as fh:
        lines = fh.readlines()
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
        if cur_sec in target_sections and cur_sec not in seen_in_sec:
            m_ver = re.match(r"""^(\s*version\s*=\s*["'])(?!["'])([^"']+)(["'].*)$""", line)
            if m_ver:
                seen_in_sec.add(cur_sec)
                found = True
                if m_ver.group(2) != ver:
                    line = "%s%s%s\n" % (m_ver.group(1), ver, m_ver.group(3).rstrip("\r\n"))
                    changed = True
        ml_state = _step_toml_ml(line, ml_state)
        out.append(line)
    if found:
        if changed:
            with open(p, "w", encoding="utf-8") as fh:
                fh.writelines(out)
        updated.append(path_rel)

_WS_VER_RE = re.compile(r"^\s*version(?:\.workspace\s*=\s*true|\s*=\s*\{[^}]*\bworkspace\s*=\s*true\b[^}]*\})")
_SKIP_CARGO_DIRS = {".git", "target", "node_modules", ".wt-meta", ".wt-target"}

def extract_bumped_cargo_pkg_names(cargo_rel):
    p = os.path.join(repo_root, cargo_rel)
    if not os.path.isfile(p):
        return set()
    names = set()
    has_ws_ver = False
    cur_s = ""
    ml_s = ""
    pkg_name = ""
    pkg_has_ver = False
    for ln in open(p, "r", encoding="utf-8", errors="ignore"):
        if ml_s:
            ml_s = _step_toml_ml(ln, ml_s)
            continue
        sec_hdr = _parse_toml_sec(ln)
        if sec_hdr is not None:
            cur_s = sec_hdr
            continue
        if cur_s == "package":
            mn = re.match(r"""^\s*name\s*=\s*(["'])(?!\1)([^"']+)\1""", ln)
            if mn and not pkg_name:
                pkg_name = mn.group(2)
            if re.match(r"""^\s*version\s*=\s*(["'])(?!\1)[^"']+\1""", ln) or _WS_VER_RE.match(ln):
                pkg_has_ver = True
        elif cur_s == "workspace.package":
            if re.match(r"""^\s*version\s*=\s*(["'])(?!\1)[^"']+\1""", ln):
                has_ws_ver = True
        ml_s = _step_toml_ml(ln, ml_s)
    if pkg_name and pkg_has_ver:
        names.add(pkg_name)
    if has_ws_ver:
        base_d = os.path.dirname(p) or repo_root
        for wroot, wdirs, wfiles in os.walk(base_d):
            wdirs[:] = sorted(d for d in wdirs if d not in _SKIP_CARGO_DIRS)
            if "Cargo.toml" not in wfiles:
                continue
            mp = os.path.join(wroot, "Cargo.toml")
            if os.path.abspath(mp) == os.path.abspath(p):
                continue
            cs = ""
            mml = ""
            mn_val = ""
            uses_ws = False
            for mln in open(mp, "r", encoding="utf-8", errors="ignore"):
                if mml:
                    mml = _step_toml_ml(mln, mml)
                    continue
                msec = _parse_toml_sec(mln)
                if msec is not None:
                    cs = msec
                    continue
                if cs == "package":
                    mmn = re.match(r"""^\s*name\s*=\s*(["'])(?!\1)([^"']+)\1""", mln)
                    if mmn and not mn_val:
                        mn_val = mmn.group(2)
                    if _WS_VER_RE.match(mln):
                        uses_ws = True
                mml = _step_toml_ml(mln, mml)
            if mn_val and uses_ws:
                names.add(mn_val)
    return names

def sync_cargo_lock(lock_rel, pkg_names):
    lp = os.path.join(repo_root, lock_rel)
    if not pkg_names or not os.path.isfile(lp):
        return
    with open(lp, "r", encoding="utf-8", newline="") as _lf:
        raw_lines = _lf.readlines()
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
    changed = False
    matched_any = False
    for blk in blocks:
        if _parse_toml_sec(blk[0]) != "[[package]]":
            continue
        has_source = any(re.match(r"^\s*source\s*=", bln) for bln in blk[1:])
        if has_source:
            continue
        b_name = ""
        for bln in blk[1:]:
            mn = re.match(r"""^\s*name\s*=\s*["']([^"']+)["']""", bln)
            if mn:
                b_name = mn.group(1)
                break
        if b_name in pkg_names:
            for i in range(1, len(blk)):
                mv = re.match(r"""^(\s*version\s*=\s*["'])([^"']+)(["'].*)$""", blk[i].rstrip("\r\n"))
                if mv:
                    matched_any = True
                    if mv.group(2) != ver:
                        eol = "\r\n" if blk[i].endswith("\r\n") else "\n"
                        blk[i] = "%s%s%s%s" % (mv.group(1), ver, mv.group(3), eol)
                        changed = True
                    break
    if matched_any:
        if changed:
            with open(lp, "w", encoding="utf-8", newline="") as fh:
                for blk in blocks:
                    fh.writelines(blk)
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
            if cs == "package":
                has_pkg = True
            continue
        mv = re.match(r'''^\s*version\s*=\s*(["'])(?!\1)([^"']+)\1''', ln)
        if cs == "package" and mv and pkg_explicit_ver is None:
            pkg_explicit_ver = mv.group(2)
        elif cs == "workspace.package" and mv and ws_ver is None:
            ws_ver = mv.group(2)
        ml_st = _step_toml_ml(ln, ml_st)
    return has_pkg, pkg_explicit_ver, ws_ver

def _inspect_cargo_manifest(rel_p):
    ab = os.path.join(repo_root, rel_p)
    if not os.path.isfile(ab):
        return False, None, None
    with open(ab, "r", encoding="utf-8", errors="ignore") as _cf:
        return _inspect_cargo_text(_cf.read())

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

for cargo_rel, lock_cands in (("Cargo.toml", ("Cargo.lock",)), ("src-tauri/Cargo.toml", ("src-tauri/Cargo.lock", "Cargo.lock"))):
    if cargo_rel == "Cargo.toml" and _skip_independent_root_ws:
        continue
    bump_toml_section(cargo_rel, {"package", "workspace.package"})
    if cargo_rel in updated:
        c_names = extract_bumped_cargo_pkg_names(cargo_rel)
        for lc in lock_cands:
            sync_cargo_lock(lc, c_names)

bump_toml_section("pyproject.toml", {"project", "tool.poetry"})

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

    if [[ -z "$BUILD_CMD" ]] || [[ "$BUILD_CMD" == "<"* ]]; then
      echo "ERROR: 未配置全量生产构建命令 (RELEASE_BUILD_CMD)！发版前严禁仅依赖差量检查，必须传入全量测试与生产构建命令。" >&2
      exit 1
    fi

    BUILD_EPOCH="$(python3 -c 'import time; print("%.3f" % time.time())')"
    echo "=== [Gate R4 · 全量测试与生产级打包预演] 执行: ${BUILD_CMD} ==="
    BUILD_RC=0
    ( CI="${CI:-true}" eval "$BUILD_CMD" < /dev/null ) || BUILD_RC=$?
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
    rm -f "${QA_DIR}/EVIDENCE_VERIFIED" "${QA_DIR}/QA_APPROVED" "${QA_DIR}/dmg-verified.json" "${QA_DIR}/SHA256SUMS.txt"
    echo "[Gate R4/R5 通过] 已签发生产构建基线印章 (SHA=${BUILT_SHA:0:7}, epoch=${BUILD_EPOCH})。"
    ;;

  verify-dmg)
    TAG="${2:?用法: scripts/release-preflight.sh verify-dmg <vX.Y.Z> <path/to/app.dmg>}"
    DMG_PATH="${3:?请传入构建生成的 .dmg 文件路径}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    RAW_VER="${TAG#v}"

    if [[ ! -f "$DMG_PATH" ]] || [[ ! -s "$DMG_PATH" ]]; then
      echo "ERROR: 找不到有效的 .dmg 产物文件: $DMG_PATH" >&2
      exit 1
    fi
    HEAD_SHA="$(git rev-parse HEAD)"
    if [[ ! -f "${QA_DIR}/build.json" ]]; then
      echo "ERROR: 请先执行 record-build 生成当前提交的生产构建基线印章，再校验 .dmg 产物！" >&2
      exit 1
    fi
    python3 - "${QA_DIR}/build.json" "$HEAD_SHA" "$DMG_PATH" <<'PY'
import json, os, sys
bp, head_sha, dmg_p = sys.argv[1:4]
b = json.load(open(bp, "r", encoding="utf-8"))
if b.get("built_sha") != head_sha:
    sys.stderr.write("ERROR: build.json 记录 SHA (%s) != 当前 HEAD (%s)，请先重跑 record-build 重打最新 .dmg！\n" % (str(b.get("built_sha"))[:7], head_sha[:7]))
    sys.exit(1)
if os.path.getmtime(dmg_p) + 1.0 < float(b.get("build_epoch", 0.0)):
    sys.stderr.write("ERROR: .dmg 文件修改时间早于本次 record-build 构建时间（严禁挂载旧构建残留的陈旧 .dmg）: %s\n" % dmg_p)
    sys.exit(1)
PY

    DMG_SHA256="$(python3 - "$DMG_PATH" <<'PY'
import hashlib, sys
h = hashlib.sha256()
with open(sys.argv[1], "rb") as f:
    for chunk in iter(lambda: f.read(1048576), b""):
        h.update(chunk)
print(h.hexdigest())
PY
)"
    FALLBACK_APP="${4:-}"
    APP_BUNDLE_NAME=""
    CODESIGN_STATE="skipped_non_darwin"
    FOUND_APP=""
    if [[ "$(uname -s)" == "Darwin" ]]; then
      MNT_DIR="$(mktemp -d /tmp/rc-dmg.XXXXXX)"
      MOUNTED_OK=0
      cleanup_dmg() {
        if (( MOUNTED_OK == 1 )); then
          hdiutil detach "$MNT_DIR" -force >/dev/null 2>&1 || true
        fi
        rmdir "$MNT_DIR" >/dev/null 2>&1 || true
      }
      trap cleanup_dmg EXIT
      if command -v hdiutil >/dev/null 2>&1 && hdiutil attach "$DMG_PATH" -nobrowse -readonly -noverify -mountpoint "$MNT_DIR" >/dev/null 2>&1; then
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
      PLIST_PATH="${FOUND_APP}/Contents/Info.plist"
      if [[ -f "$PLIST_PATH" ]] && [[ -x "/usr/libexec/PlistBuddy" ]]; then
        BUNDLE_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST_PATH" 2>/dev/null || true)"
        if [[ -n "$BUNDLE_VER" ]] && [[ "$BUNDLE_VER" != "$RAW_VER" ]] && [[ "$BUNDLE_VER" != "${RAW_VER%%-*}" ]]; then
          echo "ERROR: 应用包 Info.plist 版本号 (${BUNDLE_VER}) 与目标发版号 (${RAW_VER}) 不一致！请先运行 sync-version 再重新打包。" >&2
          exit 1
        fi
      fi
      # Gate R6: 生产包零测试后门污染阻断（流式扫描 Contents/MacOS 与 Frameworks，禁止将 --features isolated-test 编入正式 .dmg）
      if [[ "${ALLOW_WEBDRIVER_IN_DMG:-0}" != "1" ]]; then
        python3 - "$FOUND_APP" <<'PY'
import os, sys
app_root = sys.argv[1]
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
if os.path.isdir(macos_dir):
    for name in sorted(os.listdir(macos_dir)):
        fp = os.path.join(macos_dir, name)
        if os.path.isfile(fp) and not os.path.islink(fp):
            scan_file(fp, "Contents/MacOS/" + name)

fw_dir = os.path.join(app_root, "Contents", "Frameworks")
if os.path.isdir(fw_dir):
    for root, _, files in os.walk(fw_dir):
        for name in sorted(files):
            fp = os.path.join(root, name)
            if (name.endswith(".dylib") or ".framework/" in fp.replace("\\", "/")) and os.path.isfile(fp) and not os.path.islink(fp):
                scan_file(fp, os.path.relpath(fp, app_root))
PY
      fi
      if codesign --verify --deep --strict "$FOUND_APP" >/dev/null 2>&1; then
        CODESIGN_STATE="verified_strict"
      elif [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]]; then
        echo "ERROR: 应用签名校验失败 (codesign --verify --deep --strict 未通过)！" >&2
        exit 1
      else
        CODESIGN_STATE="unsigned_or_adhoc_warning"
      fi
      STAGED_DIR="${QA_DIR}/staged-app"
      rm -rf "$STAGED_DIR" && mkdir -p "$STAGED_DIR"
      ditto "$FOUND_APP" "${STAGED_DIR}/${APP_BUNDLE_NAME}"
      cleanup_dmg
      trap - EXIT
    elif [[ -n "$FALLBACK_APP" ]] && [[ -d "$FALLBACK_APP" ]]; then
      FOUND_APP="$FALLBACK_APP"
      APP_BUNDLE_NAME="$(basename "$FOUND_APP")"
      if [[ "${ALLOW_WEBDRIVER_IN_DMG:-0}" != "1" ]]; then
        python3 - "$FOUND_APP" <<'PY'
import os, sys
app_root = sys.argv[1]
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
if os.path.isdir(macos_dir):
    for name in sorted(os.listdir(macos_dir)):
        fp = os.path.join(macos_dir, name)
        if os.path.isfile(fp) and not os.path.islink(fp):
            scan_file(fp, "Contents/MacOS/" + name)

fw_dir = os.path.join(app_root, "Contents", "Frameworks")
if os.path.isdir(fw_dir):
    for root, _, files in os.walk(fw_dir):
        for name in sorted(files):
            fp = os.path.join(root, name)
            if (name.endswith(".dylib") or ".framework/" in fp.replace("\\", "/")) and os.path.isfile(fp) and not os.path.islink(fp):
                scan_file(fp, os.path.relpath(fp, app_root))
PY
      fi
      if [[ "${REQUIRE_STRICT_CODESIGN:-0}" == "1" ]]; then
        echo "ERROR: 非 macOS 宿主机无法执行 codesign 严格签名核验 (REQUIRE_STRICT_CODESIGN=1)，请切回本地 macOS 主机执行 verify-dmg！" >&2
        exit 1
      fi
    elif [[ "${ALLOW_NON_DARWIN_DMG_HASH_ONLY:-0}" != "1" ]]; then
      echo "ERROR: macOS .dmg 真包挂载、Info.plist 版本核验、codesign 签名校验与 Gate R6 二进制验毒必须在 macOS (Darwin) 宿主机执行！" >&2
      exit 1
    fi

    python3 - "${QA_DIR}/dmg-verified.json" "${QA_DIR}/SHA256SUMS.txt" "$DMG_PATH" "$DMG_SHA256" "$APP_BUNDLE_NAME" "$CODESIGN_STATE" "$HEAD_SHA" <<'PY'
import json, os, sys
out_p, sums_p, dmg_p, sha, app_name, cs, v_sha = sys.argv[1:8]
fname = os.path.basename(dmg_p)
entry = {
    "dmg_path": os.path.abspath(dmg_p),
    "dmg_filename": fname,
    "sha256": sha,
    "app_bundle": app_name,
    "codesign": cs,
}
artifacts = []
if os.path.isfile(out_p):
    try:
        prev = json.load(open(out_p, "r", encoding="utf-8"))
        if isinstance(prev, dict) and prev.get("verified_sha") == v_sha:
            for item in prev.get("artifacts", []):
                if isinstance(item, dict) and item.get("dmg_filename") != fname:
                    artifacts.append(item)
    except Exception:
        artifacts = []
artifacts.append(entry)
payload = dict(entry)
payload["verified_sha"] = v_sha
payload["artifacts"] = artifacts
with open(out_p, "w", encoding="utf-8") as fh:
    json.dump(payload, fh, indent=2)
with open(sums_p, "w", encoding="utf-8") as sf:
    for item in artifacts:
        sf.write("%s  %s\n" % (item["sha256"], item["dmg_filename"]))
PY
    # 若当前 HEAD 已获 judge 签发 QA_APPROVED（如第 6B 步拉回多架构/多区域远端商业签名 .dmg 二次复验），同步刷新 RELEASE_VERIFICATION.md 中的全部正式包指纹
    if [[ -f "${QA_DIR}/QA_APPROVED" ]] && [[ "$(cat "${QA_DIR}/QA_APPROVED")" == "$HEAD_SHA" ]] && [[ -f "${QA_DIR}/matrix.json" ]] && [[ -f "${QA_DIR}/scope.json" ]]; then
      python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
import json, os, sys
qa_dir, tag, sha = sys.argv[1:4]
matrix = json.load(open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8"))
scope = json.load(open(os.path.join(qa_dir, "scope.json"), "r", encoding="utf-8"))
d = json.load(open(os.path.join(qa_dir, "dmg-verified.json"), "r", encoding="utf-8"))
m_items = matrix.get("items", [])
pass_cnt = sum(1 for x in m_items if x.get("status") == "PASS")
skip_cnt = sum(1 for x in m_items if x.get("status") == "SKIP_EXTERNAL")
summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
    scope.get("baseline_mode", "strict_delta"),
    scope.get("diff_base_tag") or scope.get("last_tag") or "INITIAL",
    scope.get("notes_start_tag") or scope.get("last_stable_tag") or "INITIAL",
)
lines = [
    "### Release Readiness & Real-Environment Verification (%s)" % tag,
    "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (sha[:7], str(scope.get("freeze_sha", ""))[:7], b_label),
    "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
]
for art in (d.get("artifacts") or [d]):
    lines.append("- Packaged Desktop Artifact: `%s` (`SHA256: %s`, codesign: `%s`)" % (art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
if scope.get("migration_files") or scope.get("env_templates_changed"):
    lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope.get("migration_files", []) + scope.get("env_templates_changed", [])))
with open(os.path.join(qa_dir, "RELEASE_VERIFICATION.md"), "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
    fi
    echo "[DMG 真包校验通过] ${DMG_PATH} (SHA256=${DMG_SHA256:0:16}..., codesign=${CODESIGN_STATE})，已提取至 ${QA_DIR}/staged-app 供实机一图一测。"
    ;;

  verify-evidence)
    TAG="${2:?用法: scripts/release-preflight.sh verify-evidence <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    HEAD_SHA="$(git rev-parse HEAD)"

    python3 - "$REPO_ROOT" "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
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

for req_p, label in ((scope_p, "init-matrix"), (build_p, "record-build"), (matrix_p, "matrix.json")):
    if not os.path.isfile(req_p):
        sys.stderr.write("ERROR: 缺少 %s 阶段产物 (%s)，请按顺序执行发版预检流程！\n" % (label, req_p))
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

dmg_meta_p = os.path.join(qa_dir, "dmg-verified.json")
if os.path.isfile(dmg_meta_p):
    try:
        with open(dmg_meta_p, "r", encoding="utf-8") as _df:
            dmg_meta = json.load(_df)
        if dmg_meta.get("verified_sha") != head_sha:
            errors.append("DMG 验签记录过期: dmg-verified.json SHA (%s) != 当前 HEAD (%s)，重打包后必须重新执行 verify-dmg！" % (str(dmg_meta.get("verified_sha"))[:7], head_sha[:7]))
    except Exception as exc:
        errors.append("读取 dmg-verified.json 失败: %s" % exc)

# Gate R3: Multi-manifest version consistency verification (including package-lock.json & regional tauri.*.conf.json)
def check_manifests():
    import glob
    pkg_has_ver = False
    pkg_p = os.path.join(repo_root, "package.json")
    if os.path.isfile(pkg_p):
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
    if pkg_has_ver and os.path.isfile(lock_p):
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
    for pat in ("src-tauri/tauri.conf.json", "src-tauri/tauri.*.conf.json", "tauri.conf.json", "tauri.*.conf.json"):
        for ab in sorted(glob.glob(os.path.join(repo_root, pat))):
            if os.path.isfile(ab):
                rel = os.path.relpath(ab, repo_root).replace("\\", "/")
                if rel not in tauri_cands:
                    tauri_cands.append(rel)

    for tauri_rel in tauri_cands:
        tp = os.path.join(repo_root, tauri_rel)
        if os.path.isfile(tp):
            try:
                with open(tp, "r", encoding="utf-8") as fh:
                    d = json.load(fh)
                if not isinstance(d, dict):
                    continue
                tv = d.get("version") if "version" in d else (d.get("package", {}).get("version") if isinstance(d.get("package"), dict) else None)
                if tv is not None and str(tv) != expected_ver:
                    errors.append("清单版本不一致 (%s): 当前 '%s' != 目标 '%s'" % (tauri_rel, tv, expected_ver))
            except Exception as exc:
                errors.append("解析 %s 失败: %s" % (tauri_rel, exc))

    def _step_toml_ml(raw_line, ml_delim):
        i = 0
        n = len(raw_line)
        in_sq = False
        in_dq = False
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
                if not in_sq and raw_line.startswith('"""', i):
                    ml_delim = '"""'
                    i += 3
                    continue
                if not in_dq and raw_line.startswith("'''", i):
                    ml_delim = "'''"
                    i += 3
                    continue
                if ch == '"' and not in_sq:
                    in_dq = not in_dq
                elif ch == "'" and not in_dq:
                    in_sq = not in_sq
                elif ch == "\\" and in_dq:
                    i += 2
                    continue
                i += 1
        return ml_delim

    def _parse_toml_sec(raw_line):
        s = raw_line.strip()
        m = re.match(r"^(\[\[?)([^\]]+?)(\]\]?)(?:\s*#.*)?$", s)
        if not m or len(m.group(1)) != len(m.group(3)):
            return None
        inner = m.group(2).strip()
        if not inner or not re.match(r"^[A-Za-z_]", inner) or re.search(r"[,=]", inner):
            return None
        norm = re.sub(r"\s*\.\s*", ".", inner)
        return ("[[" + norm + "]]") if len(m.group(1)) == 2 else norm

    def check_toml_ver(rel_p, sections):
        ab = os.path.join(repo_root, rel_p)
        if not os.path.isfile(ab):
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
                if cur_sec in sections and cur_sec not in seen_sec:
                    mv = re.match(r'''^\s*version\s*=\s*(["'])(?!\1)([^"']+)\1''', line)
                    if mv:
                        seen_sec.add(cur_sec)
                        if mv.group(2) != expected_ver:
                            errors.append("清单版本不一致 (%s [%s]): 当前 '%s' != 目标 '%s'" % (rel_p, cur_sec, mv.group(2), expected_ver))
                ml_st = _step_toml_ml(line, ml_st)

    _ws_ver_re = re.compile(r"^\s*version(?:\.workspace\s*=\s*true|\s*=\s*\{[^}]*\bworkspace\s*=\s*true\b[^}]*\})")
    _skip_cargo_dirs = {".git", "target", "node_modules", ".wt-meta", ".wt-target"}
    checked_lock_pairs = set()

    def extract_local_cargo_names(cargo_rel):
        ab = os.path.join(repo_root, cargo_rel)
        if not os.path.isfile(ab):
            return set()
        names = set()
        has_ws_ver = False
        cs = ""
        ml_s = ""
        p_name = ""
        p_ver = False
        for ln in open(ab, "r", encoding="utf-8", errors="ignore"):
            if ml_s:
                ml_s = _step_toml_ml(ln, ml_s)
                continue
            sec_hdr = _parse_toml_sec(ln)
            if sec_hdr is not None:
                cs = sec_hdr
                continue
            if cs == "package":
                mn = re.match(r"""^\s*name\s*=\s*(["'])(?!\1)([^"']+)\1""", ln)
                if mn and not p_name:
                    p_name = mn.group(2)
                if re.match(r"""^\s*version\s*=\s*(["'])(?!\1)[^"']+\1""", ln) or _ws_ver_re.match(ln):
                    p_ver = True
            elif cs == "workspace.package" and re.match(r"""^\s*version\s*=\s*(["'])(?!\1)[^"']+\1""", ln):
                has_ws_ver = True
            ml_s = _step_toml_ml(ln, ml_s)
        if p_name and p_ver:
            names.add(p_name)
        if has_ws_ver:
            bd = os.path.dirname(ab) or repo_root
            for wroot, wdirs, wfiles in os.walk(bd):
                wdirs[:] = sorted(d for d in wdirs if d not in _skip_cargo_dirs)
                if "Cargo.toml" not in wfiles:
                    continue
                mp = os.path.join(wroot, "Cargo.toml")
                if os.path.abspath(mp) == os.path.abspath(ab):
                    continue
                mcs = ""
                mml = ""
                mn_v = ""
                u_ws = False
                for mln in open(mp, "r", encoding="utf-8", errors="ignore"):
                    if mml:
                        mml = _step_toml_ml(mln, mml)
                        continue
                    msec = _parse_toml_sec(mln)
                    if msec is not None:
                        mcs = msec
                        continue
                    if mcs == "package":
                        mmn = re.match(r"""^\s*name\s*=\s*(["'])(?!\1)([^"']+)\1""", mln)
                        if mmn and not mn_v:
                            mn_v = mmn.group(2)
                        if _ws_ver_re.match(mln):
                            u_ws = True
                    mml = _step_toml_ml(mln, mml)
                if mn_v and u_ws:
                    names.add(mn_v)
        return names

    def check_cargo_lock_ver(lock_rel, pkg_names):
        lp = os.path.join(repo_root, lock_rel)
        if not pkg_names or not os.path.isfile(lp):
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
        for blk in blocks:
            if _parse_toml_sec(blk[0]) != "[[package]]":
                continue
            if any(re.match(r"^\s*source\s*=", bln) for bln in blk[1:]):
                continue
            b_name = ""
            b_ver = None
            for bln in blk[1:]:
                mn = re.match(r"""^\s*name\s*=\s*["']([^"']+)["']""", bln)
                if mn:
                    b_name = mn.group(1)
                mv = re.match(r"""^\s*version\s*=\s*["']([^"']+)["']""", bln)
                if mv and b_ver is None:
                    b_ver = mv.group(1)
            if b_name in pkg_names and (lock_rel, b_name) not in checked_lock_pairs:
                checked_lock_pairs.add((lock_rel, b_name))
                if b_ver is not None and b_ver != expected_ver:
                    errors.append("清单版本不一致 (%s [[package]] %s): 当前 '%s' != 目标 '%s'（请执行 sync-version 同步 Cargo.lock 本地包版本）" % (lock_rel, b_name, b_ver, expected_ver))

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
                if cs == "package":
                    has_pkg = True
                continue
            mv = re.match(r'''^\s*version\s*=\s*(["'])(?!\1)([^"']+)\1''', ln)
            if cs == "package" and mv and pkg_v is None:
                pkg_v = mv.group(2)
            elif cs == "workspace.package" and mv and ws_v is None:
                ws_v = mv.group(2)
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

    for cargo_rel, lock_cands in (("Cargo.toml", ("Cargo.lock",)), ("src-tauri/Cargo.toml", ("src-tauri/Cargo.lock", "Cargo.lock"))):
        if cargo_rel == "Cargo.toml" and _skip_indep_root_ws:
            continue
        check_toml_ver(cargo_rel, {"package", "workspace.package"})
        c_names = extract_local_cargo_names(cargo_rel)
        for lc in lock_cands:
            check_cargo_lock_ver(lc, c_names)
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
    if prev and prev[0] != iid:
        errors.append("[%s] 检测到跨用例复制重命名假图 (%s)！与 [%s] (%s) 的 PNG SHA-256 完全雷同 (%s)" % (iid, label, prev[0], prev[1], sh[:12]))
    elif not prev:
        cross_item_png_hashes[sh] = (iid, label)

real_qa_dir = os.path.realpath(os.path.join(qa_dir, "evidence"))

def resolve_ev(rel_or_abs):
    if not rel_or_abs or not isinstance(rel_or_abs, str):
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
    iid = str(it.get("id", "ITEM_%d" % idx)).strip()
    if iid in item_ids:
        errors.append("[%s] matrix.json 中存在重复用例 ID！" % iid)
    item_ids.add(iid)
    kind = str(it.get("kind", "")).strip()
    status = str(it.get("status", "")).strip()
    for cf in it.get("covered_files", []) or []:
        norm_cf = re.sub(r"^\./+", "", str(cf).strip().replace("\\", "/")).lstrip("/")
        if norm_cf:
            covered_files.add(norm_cf)

    if kind not in ALLOWED_KINDS:
        errors.append("[%s] 非法 kind='%s'（可选: %s）" % (iid, kind, ",".join(sorted(ALLOWED_KINDS))))
        continue

    if status == "PASS":
        if not str(it.get("user_journey", "")).strip():
            errors.append("[%s] 缺少真实用户操作路径描述 (user_journey)" % iid)
        if not str(it.get("boundary_check", "")).strip():
            errors.append("[%s] 纵向完备性缺失: 未记录负向/空值/异常边界防御校验结果 (boundary_check)" % iid)

        prim = resolve_ev(it.get("primary_evidence"))
        if not prim:
            errors.append("[%s] 找不到主实机证据文件 (primary_evidence=%s)" % (iid, it.get("primary_evidence")))
        else:
            if os.path.getmtime(prim) + 1.0 < build_epoch:
                errors.append("[%s] 主证据时间戳早于本次生产打包时间（陈旧截图/回执严禁复用）: %s" % (iid, prim))
            if kind in ("web_ui", "desktop_gui"):
                if not prim.lower().endswith(".png"):
                    errors.append("[%s] UI 功能 (%s) 主证据必须为真实 .png 截图: %s" % (iid, kind, prim))
                else:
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
                if os.path.getmtime(pers) + 1.0 < build_epoch:
                    errors.append("[%s] 持久化证据时间戳早于本次打包时间: %s" % (iid, pers))
                if prim and os.path.samefile(pers, prim):
                    errors.append("[%s] 持久化证据不能与主截图指向同一个文件，必须刷新/回读后独立采集！" % iid)
                if pers.lower().endswith(".png"):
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
        cat = str(it.get("skip_category", "")).strip()
        if cat not in ALLOWED_SKIP_CATS:
            errors.append("[%s] 非法 SKIP_EXTERNAL 豁免类别 '%s'（严禁跳过内部功能；仅限外部物理阻断: %s）" % (iid, cat, ",".join(sorted(ALLOWED_SKIP_CATS))))
        pre_ev = resolve_ev(it.get("pre_block_evidence"))
        if not pre_ev:
            errors.append("[%s] SKIP_EXTERNAL 必须提供抵达外部拦截界面前一刻的实机截图/回执 (pre_block_evidence)" % iid)
        else:
            if os.path.getmtime(pre_ev) + 1.0 < build_epoch:
                errors.append("[%s] SKIP_EXTERNAL 拦截前证据时间戳早于本次打包时间: %s" % (iid, pre_ev))
            if pre_ev.lower().endswith(".png"):
                pre_err = inspect_png(pre_ev)
                if pre_err:
                    errors.append("[%s] SKIP_EXTERNAL 拦截前截图无效: %s" % (iid, pre_err))
                else:
                    register_item_png_hash(iid, "pre_block_evidence", pre_ev)
            elif os.path.getsize(pre_ev) < 16:
                errors.append("[%s] SKIP_EXTERNAL 拦截前回执文件过小或为空: %s" % (iid, pre_ev))
        if not str(it.get("fallback_automated_test", "")).strip():
            errors.append("[%s] SKIP_EXTERNAL 必须提供覆盖内部逻辑的自动化测试通过记录 (fallback_automated_test)" % iid)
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
    if _TAURI_CONF_RE.search(p) and is_version_only_tauri_conf(p, base_ref=base_ref):
        return True
    if re.search(r"(\.md$|\.lockb?$|(^|/)(package-lock\.json|npm-shrinkwrap\.json|pnpm-lock\.yaml|shrinkwrap\.yaml|go\.sum|Cargo\.lock|Package\.resolved)$|\.snap$)", p):
        return True
    if re.search(r"((^|/)(tests?|__tests__|e2e|fixtures)/|(^|/)(playwright|vitest|jest|cypress)\.config\.[A-Za-z0-9]+$|(^|/)test_[^/]+\.py$|_test\.(go|py|rs)$|\.(test|spec)\.[A-Za-z0-9]+$|Tests?\.(java|kt|cs)$)", p):
        return True
    return False

if diff_base_tag and b_mode in DELTA_MODES:
    live_diff = subprocess.check_output(
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMR", "--name-only", tag_commit_ref(diff_base_tag), head_sha],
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
        ["git", "-C", repo_root, "-c", "core.quotepath=false", "diff", "--no-renames", "--diff-filter=ACMR", "--name-only", tag_commit_ref(last_stable_tag), head_sha],
        text=True,
    ).splitlines()
    stub_scan_files.update(f for f in cycle_diff if f and not is_non_prod(f, base_ref=last_stable_tag))

stub_pattern = re.compile(r"(TODO\(stub\)|FIXME\(stub\)|NOT_IMPLEMENTED_STUB)")
live_stubs = []
for rel in sorted(stub_scan_files):
    ab = os.path.join(repo_root, rel)
    if os.path.isfile(ab):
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

if errors:
    sys.stderr.write("=== [一图一测四维完备性门禁未通过 (%d 项阻断)] ===\n" % len(errors))
    for e in errors:
        sys.stderr.write("  - %s\n" % e)
    sys.exit(1)

with open(os.path.join(qa_dir, "EVIDENCE_VERIFIED"), "w", encoding="utf-8") as vf:
    vf.write(head_sha + "\n")
print("[四维完备性硬校验通过] 共核验 %d 项功能/黄金链路（清单版本一致、零孤儿改动文件、持久化齐全、PNG 像素熵合规、遥测零报错）。" % len(items))
PY
    ;;

  judge)
    TAG="${2:?用法: scripts/release-preflight.sh judge <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    require_release_branch "$TAG"
    require_clean_tracked_tree

    HEAD_SHA="$(git rev-parse HEAD)"
    ensure_safe_state_path "${QA_DIR}/EVIDENCE_VERIFIED"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED"
    if [[ ! -f "${QA_DIR}/EVIDENCE_VERIFIED" ]] || [[ "$(cat "${QA_DIR}/EVIDENCE_VERIFIED")" != "$HEAD_SHA" ]]; then
      echo "ERROR: 当前 HEAD (${HEAD_SHA:0:7}) 尚未通过确定性完备性校验，请先运行: scripts/release-preflight.sh verify-evidence ${TAG}" >&2
      exit 1
    fi

    if [[ -f "${QA_DIR}/QA_APPROVED" ]] && [[ "$(cat "${QA_DIR}/QA_APPROVED")" == "$HEAD_SHA" ]]; then
      echo "[Info] 当前 HEAD (${HEAD_SHA:0:7}) 已获得独立多模态验图 APPROVED 通行证。"
      exit 0
    fi

    QA_STATE="${QA_DIR}/qa-state.env"
    QA_ROUND=0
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

    NEXT_ROUND=$(( QA_ROUND + 1 ))
    printf 'QA_ROUND=%d\nLAST_VERDICT=%q\nLAST_SHA=%q\n' "$NEXT_ROUND" "$VERDICT" "$HEAD_SHA" > "$QA_STATE"

    if [[ "$VERDICT" == "APPROVED" ]]; then
      echo "$HEAD_SHA" > "${QA_DIR}/QA_APPROVED"
      python3 - "$QA_DIR" "$TAG" "$HEAD_SHA" <<'PY'
import json, os, sys
qa_dir, tag, sha = sys.argv[1:4]
matrix = json.load(open(os.path.join(qa_dir, "matrix.json"), "r", encoding="utf-8"))
scope = json.load(open(os.path.join(qa_dir, "scope.json"), "r", encoding="utf-8"))
dmg_p = os.path.join(qa_dir, "dmg-verified.json")
m_items = matrix.get("items", [])
pass_cnt = sum(1 for x in m_items if x.get("status") == "PASS")
skip_cnt = sum(1 for x in m_items if x.get("status") == "SKIP_EXTERNAL")
summary_str = ("%d/%d PASS" % (pass_cnt, len(m_items))) if skip_cnt == 0 else ("%d PASS + %d SKIP_EXTERNAL (contract-tested) / %d total" % (pass_cnt, skip_cnt, len(m_items)))
b_label = "%s (diff base: `%s`, release-notes base: `%s`)" % (
    scope.get("baseline_mode", "strict_delta"),
    scope.get("diff_base_tag") or scope.get("last_tag") or "INITIAL",
    scope.get("notes_start_tag") or scope.get("last_stable_tag") or "INITIAL",
)
lines = [
    "### Release Readiness & Real-Environment Verification (%s)" % tag,
    "- Verified Commit: `%s` (Freeze Anchor: `%s`, Baseline: %s)" % (sha[:7], str(scope.get("freeze_sha", ""))[:7], b_label),
    "- Feature & Golden Journey Matrix: **%s** (100%% diff traceability, persistence reload & zero-error telemetry)" % summary_str,
]
if os.path.isfile(dmg_p):
    d = json.load(open(dmg_p, "r", encoding="utf-8"))
    for art in (d.get("artifacts") or [d]):
        lines.append("- Packaged Desktop Artifact: `%s` (`SHA256: %s`, codesign: `%s`)" % (art.get("dmg_filename"), art.get("sha256"), art.get("codesign")))
if scope.get("migration_files") or scope.get("env_templates_changed"):
    lines.append("- Migration / Env Notice: touched `%s`" % ", ".join(scope.get("migration_files", []) + scope.get("env_templates_changed", [])))
with open(os.path.join(qa_dir, "RELEASE_VERIFICATION.md"), "w", encoding="utf-8") as out:
    out.write("\n".join(lines) + "\n")
PY
      echo "[独立多模态验图通过] 已签发发版准出证 (${HEAD_SHA:0:7}) 并生成 ${QA_DIR}/RELEASE_VERIFICATION.md！"
      exit 0
    else
      rm -f "${QA_DIR}/QA_APPROVED"
      if (( NEXT_ROUND >= 3 )); then
        echo "ERROR [发版 3 轮自愈硬熔断触发]: 第 3 轮独立多模态验图仍未通过（详见 ${JUDGE_OUT}）！立即停止打 Tag 并交人类裁决。" >&2
        exit 42
      fi
      echo "[多模态验图打回 · 第 ${NEXT_ROUND}/3 轮] 请按 ${JUDGE_OUT} 修复缺陷并补回归测试、跑通 local-peer-review.sh 后重打真包复测！" >&2
      exit 1
    fi
    ;;

  status)
    TAG="${2:?用法: scripts/release-preflight.sh status <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    ensure_safe_state_path "${QA_DIR}/qa-state.env"
    ensure_safe_state_path "${QA_DIR}/QA_APPROVED"
    HEAD_NOW="$(git rev-parse HEAD 2>/dev/null || echo unknown)"
    echo "发版标签: ${TAG} | 当前分支: $(git symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached) | HEAD: ${HEAD_NOW:0:7}"
    [[ -f "${QA_DIR}/qa-state.env" ]] && cat "${QA_DIR}/qa-state.env" || echo "QA_ROUND=0"
    if [[ -f "${QA_DIR}/QA_APPROVED" ]] && [[ "$(cat "${QA_DIR}/QA_APPROVED")" == "$HEAD_NOW" ]]; then
      echo "RELEASE_QA_STATUS=APPROVED (${HEAD_NOW:0:7})"
    else
      echo "RELEASE_QA_STATUS=PENDING"
    fi
    ;;

  reset)
    TAG="${2:?用法: scripts/release-preflight.sh reset <vX.Y.Z>}"
    validate_tag_and_qa_dir "$TAG"
    rm -rf "$QA_DIR"
    if [[ "${RELEASE_OFFLINE:-0}" != "1" ]] && command -v gh >/dev/null 2>&1; then
      CUR_FREEZE_VAR="$(gh variable get RELEASE_FREEZE_TAG 2>/dev/null || true)"
      if [[ "$CUR_FREEZE_VAR" == "$TAG" ]]; then
        gh variable delete RELEASE_FREEZE_TAG >/dev/null 2>&1 || true
        echo "已同步解除远端主干封版软锁 (RELEASE_FREEZE_TAG=${TAG})。"
      fi
    fi
    echo "已重置 ${TAG} 的本地发版预检与实机验收状态。"
    ;;

  *)
    echo "用法: scripts/release-preflight.sh {init-matrix <vX.Y.Z> [--base-tag <vA.B.C>] [--full-since-stable] [--default-base] [--allow-historical-sha] | sync-version <vX.Y.Z> | record-build <vX.Y.Z> [cmd] | verify-dmg <vX.Y.Z> <dmg> | verify-evidence <vX.Y.Z> | judge <vX.Y.Z> | status <vX.Y.Z> | reset <vX.Y.Z>}"
    exit 1
    ;;
esac
