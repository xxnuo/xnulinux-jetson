#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Host-native CUDA (Orin Ampere / Thor Blackwell FP4) llama-server manager for hosted macOS guests.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd -P)"

AI_HOST="${AI_HOST:-0.0.0.0}"
AI_PORT="${AI_PORT:-11434}"
AI_NGL="${AI_NGL:-99}"
AI_CTX="${AI_CTX:-4096}"
STATE_DIR="${XNU_AI_STATE_DIR:-$REPO_ROOT/.tmp}"
PID_FILE="$STATE_DIR/xnu-ai-bridge.pid"
LOG_FILE="$STATE_DIR/xnu-ai-bridge.log"
META_FILE="$STATE_DIR/xnu-ai-bridge.env"

usage() {
  cat <<EOF
Usage: $(basename "$0") <start|stop|status|ensure-bin|--help>

Environment overrides:
  AI_HOST          Bind address (default: 0.0.0.0)
  AI_PORT          Listen port (default: 11434)
  AI_MODEL         Path to GGUF model (auto-discovered if unset)
  AI_NGL           GPU layers to offload (default: 99)
  AI_CTX           Context size (default: 4096)
  AI_CPUS          CPU list for taskset (default: HOSTCPUS, or 0,1 if xnu.ko loaded)
  LLAMA_SERVER     Path to llama-server binary (auto-discovered/built if unset)
  XNU_AI_STATE_DIR State directory for pid/log (default: <repo>/.tmp)

Note: When using large guest CMA RAM_MB (e.g. 64 GiB on Thor), start XNU via
scripts/xnulinux-boot.sh BEFORE starting xnu-ai-bridge.sh so pinned CUDA buffers
do not fragment CMA before alloc_contig.
EOF
}

search_bases() {
  local base
  for base in \
    "$REPO_ROOT" \
    "$REPO_ROOT/.." \
    "$REPO_ROOT/../.." \
    "$HOME"/projects/xnulinux-* \
    "/home/${SUDO_USER:-$USER}"/projects/xnulinux-* \
    /home/*/projects/xnulinux-*; do
    [ -d "$base" ] && printf '%s\n' "$base"
  done
}

find_llama_server() {
  if [ -n "${LLAMA_SERVER:-}" ] && [ -x "$LLAMA_SERVER" ]; then
    printf '%s\n' "$LLAMA_SERVER"
    return 0
  fi
  if command -v llama-server >/dev/null 2>&1; then
    command -v llama-server
    return 0
  fi

  local base cand
  shopt -s nullglob
  while IFS= read -r base; do
    for cand in \
      "$base"/llama-native/build/bin/llama-server \
      "$base"/llama-native/llama.cpp/build/bin/llama-server \
      "$base"/artifacts/llm/llama-server; do
      if [ -x "$cand" ]; then
        shopt -u nullglob
        printf '%s\n' "$cand"
        return 0
      fi
    done
  done < <(search_bases)
  shopt -u nullglob
  return 1
}

ensure_bin() {
  local bin=""
  if bin="$(find_llama_server)"; then
    printf '%s\n' "$bin"
    return 0
  fi

  local build_dir="" base cand
  shopt -s nullglob
  while IFS= read -r base; do
    for cand in \
      "$base"/llama-native/build \
      "$base"/llama-native/llama.cpp/build; do
      if [ -f "$cand/CMakeCache.txt" ]; then
        build_dir="$cand"
        break 2
      fi
    done
  done < <(search_bases)
  shopt -u nullglob

  if [ -z "$build_dir" ]; then
    echo "xnu-ai-bridge: llama-server not found and no configured CMakeCache.txt in llama-native" >&2
    return 1
  fi

  echo "xnu-ai-bridge: building llama-server in $build_dir ..." >&2
  cmake --build "$build_dir" --target llama-server -j"$(nproc)" >&2

  if bin="$(find_llama_server)"; then
    printf '%s\n' "$bin"
    return 0
  fi
  bin="$(find "$build_dir" -maxdepth 3 -name llama-server -type f -executable 2>/dev/null | head -n 1 || true)"
  if [ -n "$bin" ] && [ -x "$bin" ]; then
    printf '%s\n' "$bin"
    return 0
  fi

  echo "xnu-ai-bridge: build finished but llama-server binary not found under $build_dir" >&2
  return 1
}

find_model() {
  if [ -n "${AI_MODEL:-}" ]; then
    if [ -f "$AI_MODEL" ]; then
      printf '%s\n' "$AI_MODEL"
      return 0
    fi
    echo "xnu-ai-bridge: AI_MODEL not found: $AI_MODEL" >&2
    return 1
  fi

  local base dir name cand
  local dirs=()
  shopt -s nullglob
  while IFS= read -r base; do
    dir="$base/artifacts/llm"
    [ -d "$dir" ] && dirs+=("$dir")
  done < <(search_bases)
  for dir in "${dirs[@]}"; do
    for name in Qwen2.5-7B-Instruct-Q4_K_M.gguf Qwen2.5-1.5B-Instruct-Q4_K_M.gguf; do
      if [ -f "$dir/$name" ]; then
        shopt -u nullglob
        printf '%s\n' "$dir/$name"
        return 0
      fi
    done
  done
  for dir in "${dirs[@]}"; do
    for cand in "$dir"/*.gguf; do
      if [ -f "$cand" ]; then
        shopt -u nullglob
        printf '%s\n' "$cand"
        return 0
      fi
    done
  done
  shopt -u nullglob

  echo "xnu-ai-bridge: no GGUF model found (set AI_MODEL=/path/to/model.gguf)" >&2
  return 1
}

detect_cpus() {
  if [ -n "${AI_CPUS:-}" ]; then
    printf '%s\n' "$AI_CPUS"
    return 0
  fi
  if [ -n "${HOSTCPUS:-}" ]; then
    printf '%s\n' "$HOSTCPUS"
    return 0
  fi
  if [ -d /sys/module/xnu ]; then
    local cpus=""
    cpus=$(systemctl show -p AllowedCPUs --value user.slice 2>/dev/null || true)
    printf '%s\n' "${cpus:-0,1}"
    return 0
  fi
  return 0
}

read_pid() {
  [ -f "$PID_FILE" ] || return 1
  local pid
  pid="$(tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true)"
  [[ "$pid" =~ ^[0-9]+$ ]] || return 1
  kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}

probe_host_for() {
  local h="$1"
  if [ "$h" = "0.0.0.0" ] || [ "$h" = "::" ] || [ -z "$h" ]; then
    printf '127.0.0.1\n'
  else
    printf '%s\n' "$h"
  fi
}

check_http_ready() {
  local ph
  ph="$(probe_host_for "${1:-$AI_HOST}")"
  local port="${2:-$AI_PORT}"
  curl -fsS --max-time 2 "http://$ph:$port/health" >/dev/null 2>&1 \
    && curl -fsS --max-time 2 "http://$ph:$port/v1/models" >/dev/null 2>&1
}

cmd_start() {
  local pid=""
  if pid="$(read_pid)"; then
    if check_http_ready; then
      echo "xnu-ai-bridge: already running (pid=$pid endpoint=http://$AI_HOST:$AI_PORT)"
      return 0
    fi
    echo "xnu-ai-bridge: pid=$pid exists but not healthy; restarting..." >&2
    cmd_stop
  else
    rm -f "$PID_FILE"
  fi

  local bin model cpus
  bin="$(ensure_bin)"
  model="$(find_model)"
  cpus="$(detect_cpus)"

  mkdir -p "$STATE_DIR"

  local cmd=()
  if [ -n "$cpus" ] && command -v taskset >/dev/null 2>&1; then
    cmd+=(taskset -c "$cpus")
  fi
  cmd+=("$bin" -m "$model" --host "$AI_HOST" --port "$AI_PORT" -ngl "$AI_NGL" -c "$AI_CTX")

  nohup "${cmd[@]}" >"$LOG_FILE" 2>&1 < /dev/null &
  pid=$!
  printf '%s\n' "$pid" > "$PID_FILE"
  {
    printf 'AI_BRIDGE_MODEL=%q\n' "$model"
    printf 'AI_BRIDGE_HOST=%q\n' "$AI_HOST"
    printf 'AI_BRIDGE_PORT=%q\n' "$AI_PORT"
    printf 'AI_BRIDGE_BIN=%q\n' "$bin"
    printf 'AI_BRIDGE_CPUS=%q\n' "$cpus"
  } > "$META_FILE"

  local i
  for i in $(seq 1 60); do
    if ! kill -0 "$pid" 2>/dev/null; then
      echo "xnu-ai-bridge: llama-server exited prematurely (see $LOG_FILE):" >&2
      tail -n 30 "$LOG_FILE" >&2 || true
      rm -f "$PID_FILE"
      return 1
    fi
    if check_http_ready; then
      echo "xnu-ai-bridge: started pid=$pid model=$model endpoint=http://$AI_HOST:$AI_PORT${cpus:+ cpus=$cpus}"
      return 0
    fi
    sleep 1
  done

  echo "xnu-ai-bridge: timed out after 60s waiting for http://127.0.0.1:$AI_PORT/health (pid=$pid)" >&2
  tail -n 20 "$LOG_FILE" >&2 || true
  return 1
}

cmd_stop() {
  local pid=""
  if [ ! -f "$PID_FILE" ]; then
    echo "xnu-ai-bridge: not running (no pidfile)"
    rm -f "$META_FILE"
    return 0
  fi

  pid="$(tr -d '[:space:]' < "$PID_FILE" 2>/dev/null || true)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in $(seq 1 25); do
      kill -0 "$pid" 2>/dev/null || break
      sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill -KILL "$pid" 2>/dev/null || true
      sleep 0.2
    fi
    echo "xnu-ai-bridge: stopped pid=$pid"
  else
    echo "xnu-ai-bridge: cleaned stale pidfile"
  fi
  rm -f "$PID_FILE" "$META_FILE"
}

cmd_status() {
  local pid="" model="unknown" host="$AI_HOST" port="$AI_PORT"
  if [ -f "$META_FILE" ]; then
    # shellcheck disable=SC1090
    source "$META_FILE"
    model="${AI_BRIDGE_MODEL:-$model}"
    host="${AI_BRIDGE_HOST:-$host}"
    port="${AI_BRIDGE_PORT:-$port}"
  fi

  if ! pid="$(read_pid)"; then
    echo "status=stopped pid=none model=$model endpoint=http://$host:$port"
    return 1
  fi

  local health models ph
  ph="$(probe_host_for "$host")"
  health="$(curl -fsS --max-time 2 "http://$ph:$port/health" 2>/dev/null || true)"
  models="$(curl -fsS --max-time 2 "http://$ph:$port/v1/models" 2>/dev/null || true)"
  if [ -z "$health" ] || [ -z "$models" ]; then
    echo "status=unhealthy pid=$pid model=$model endpoint=http://$host:$port"
    return 1
  fi

  echo "status=running pid=$pid model=$model endpoint=http://$host:$port health=$health"
}

case "${1:-}" in
  start)
    cmd_start
    ;;
  stop)
    cmd_stop
    ;;
  status)
    cmd_status
    ;;
  ensure-bin)
    ensure_bin
    ;;
  -h|--help|"")
    usage
    [ -n "${1:-}" ] && exit 0 || exit 2
    ;;
  *)
    echo "unknown subcommand: $1" >&2
    usage >&2
    exit 2
    ;;
esac
