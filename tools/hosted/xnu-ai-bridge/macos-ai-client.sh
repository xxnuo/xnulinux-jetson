#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-only
# Pure bash+curl+awk client for hosted macOS guests (no python3 dependency).
set -euo pipefail

AI_ENDPOINT="${AI_ENDPOINT:-http://192.168.77.1:11434}"
AI_ENDPOINT="${AI_ENDPOINT%/}"
AI_MODEL="${AI_MODEL:-default}"
MAX_TOKENS="${MAX_TOKENS:-128}"
MODE="bench"
PROMPT=""

usage() {
  cat <<EOF
Usage: $(basename "$0") [OPTIONS] ["prompt"]

Options:
  --models            List models from \$AI_ENDPOINT/v1/models
  --bench             Run deterministic coding/reasoning benchmark (default)
  -p, --prompt TEXT   Send a chat prompt and print assistant reply
  --endpoint URL      Override endpoint (default: http://192.168.77.1:11434)
  --model NAME        Override model field (default: default)
  --max-tokens N      Override max_tokens (default: 128)
  -h, --help          Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --models)
      MODE="models"
      shift
      ;;
    --bench)
      MODE="bench"
      shift
      ;;
    -p|--prompt)
      [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
      MODE="prompt"
      PROMPT="$2"
      shift 2
      ;;
    --endpoint)
      [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
      AI_ENDPOINT="${2%/}"
      shift 2
      ;;
    --model)
      [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
      AI_MODEL="$2"
      shift 2
      ;;
    --max-tokens)
      [ $# -ge 2 ] || { echo "missing value for $1" >&2; exit 2; }
      MAX_TOKENS="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    -*)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
    *)
      if [ -n "$PROMPT" ]; then
        PROMPT="$PROMPT $1"
      else
        PROMPT="$1"
      fi
      MODE="prompt"
      shift
      ;;
  esac
done

now_sec() {
  if command -v perl >/dev/null 2>&1 && perl -MTime::HiRes -e 1 >/dev/null 2>&1; then
    perl -MTime::HiRes=time -e 'printf "%.6f\n", time'
  else
    date +%s
  fi
}

json_escape() {
  awk '
  BEGIN { ORS="" }
  {
    if (NR > 1) printf "\\n"
    line = $0
    gsub(/\\/, "\\\\", line)
    gsub(/"/, "\\\"", line)
    gsub(/\t/, "\\t", line)
    gsub(/\r/, "\\r", line)
    printf "%s", line
  }'
}

json_get_num() {
  local json="$1" key="$2"
  printf '%s' "$json" | tr -d '\r\n' | awk -v k="\"$key\"" '
  {
    s = $0
    idx = index(s, k)
    if (!idx) exit
    rest = substr(s, idx + length(k))
    sub(/^[ \t]*:[ \t]*/, "", rest)
    if (match(rest, /^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?/)) {
      print substr(rest, RSTART, RLENGTH)
    }
  }'
}

json_get_str() {
  local json="$1" key="$2"
  printf '%s' "$json" | tr -d '\r\n' | awk -v k="\"$key\"" '
  {
    s = $0
    idx = index(s, k)
    if (!idx) exit
    rest = substr(s, idx + length(k))
    sub(/^[ \t]*:[ \t]*/, "", rest)
    if (substr(rest, 1, 1) != "\"") exit
    i = 2
    out = ""
    n = length(rest)
    while (i <= n) {
      c = substr(rest, i, 1)
      if (c == "\\") {
        i++
        if (i > n) break
        nc = substr(rest, i, 1)
        if (nc == "n") out = out "\n"
        else if (nc == "r") out = out "\r"
        else if (nc == "t") out = out "\t"
        else out = out nc
      } else if (c == "\"") {
        print out
        exit
      } else {
        out = out c
      }
      i++
    }
  }'
}

do_chat() {
  local prompt_text="$1"
  local esc_prompt payload
  esc_prompt="$(printf '%s' "$prompt_text" | json_escape)"
  payload=$(printf '{"model":"%s","messages":[{"role":"user","content":"%s"}],"max_tokens":%s,"temperature":0,"stream":false}' \
    "$AI_MODEL" "$esc_prompt" "$MAX_TOKENS")
  curl -fsS --max-time 120 \
    -H "Content-Type: application/json" \
    -d "$payload" \
    "$AI_ENDPOINT/v1/chat/completions"
}

case "$MODE" in
  models)
    curl -fsS --max-time 10 "$AI_ENDPOINT/v1/models"
    printf '\n'
    ;;
  prompt)
    resp="$(do_chat "$PROMPT")"
    content="$(json_get_str "$resp" "content")"
    if [ -z "$content" ]; then
      echo "xnu-ai-client: empty response from $AI_ENDPOINT" >&2
      printf '%s\n' "$resp" >&2
      exit 1
    fi
    printf '%s\n' "$content"
    ;;
  bench)
    bench_prompt="Write a concise C function int gcd(int a, int b) using Euclid's algorithm and state its time complexity in one sentence."
    t0="$(now_sec)"
    resp="$(do_chat "$bench_prompt")"
    t1="$(now_sec)"
    wall_s="$(awk -v a="$t0" -v b="$t1" 'BEGIN { d = b - a; if (d <= 0) d = 0.001; printf "%.3f", d }')"

    model="$(json_get_str "$resp" "model")"
    [ -n "$model" ] || model="$AI_MODEL"
    comp_tok="$(json_get_num "$resp" "completion_tokens")"
    prompt_tok="$(json_get_num "$resp" "prompt_tokens")"
    decode_tps="$(json_get_num "$resp" "predicted_per_second")"
    prompt_tps="$(json_get_num "$resp" "prompt_per_second")"

    if [ -z "$comp_tok" ]; then
      comp_tok="$(json_get_num "$resp" "predicted_n")"
    fi
    if [ -z "$comp_tok" ] || [ "$comp_tok" = "0" ]; then
      echo "AI_BRIDGE_BENCH=FAIL reason=no_completion_tokens wall_s=$wall_s" >&2
      exit 1
    fi
    if [ -z "$decode_tps" ]; then
      decode_tps="$(awk -v c="$comp_tok" -v w="$wall_s" 'BEGIN { printf "%.2f", c / w }')"
    else
      decode_tps="$(awk -v v="$decode_tps" 'BEGIN { printf "%.2f", v + 0 }')"
    fi
    if [ -z "$prompt_tps" ]; then
      if [ -n "$prompt_tok" ]; then
        prompt_tps="$(awk -v p="$prompt_tok" -v w="$wall_s" 'BEGIN { printf "%.2f", p / w }')"
      else
        prompt_tps="0.00"
      fi
    else
      prompt_tps="$(awk -v v="$prompt_tps" 'BEGIN { printf "%.2f", v + 0 }')"
    fi

    printf 'AI_BRIDGE_BENCH=PASS model=%s prompt_tps=%s decode_tps=%s completion_tokens=%s wall_s=%s\n' \
      "$model" "$prompt_tps" "$decode_tps" "$comp_tok" "$wall_s"
    ;;
esac
