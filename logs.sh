#!/usr/bin/env bash
# ============================================================================
# logs.sh — follow the server logs
#
#   ./logs.sh                 # the single running server (or lists them)
#   ./logs.sh heabsy          # follow heabsy logs
#   ./logs.sh heabsy -n 50    # last 50 lines, then follow
#   ./logs.sh --no-follow     # print and exit (no -f)
# ============================================================================
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

FOLLOW=true
TAIL=100
MODEL_KEY=""

args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    case "${args[$i]}" in
        -n)          TAIL="${args[$((i+1))]}"; ((i++)) ;;
        -n*)         TAIL="${args[$i]#-n}" ;;
        --no-follow|-f=off) FOLLOW=false ;;
        -h|--help)   sed -n '2,10p' "$0"; exit 0 ;;
        -*)          err "Unknown option: ${args[$i]} (try --help)" ;;
        *)
            if is_model "${args[$i]}"; then MODEL_KEY="${args[$i]}"
            else err "Unknown model '${args[$i]}'. Available: ${ALL_MODELS[*]}"; fi ;;
    esac
done

if [[ -z "$MODEL_KEY" ]]; then
    # no model given: use the only running one, else list and bail
    running=()
    for m in "${ALL_MODELS[@]}"; do
        container_running "$(model_container "$m")" && running+=("$m")
    done
    if (( ${#running[@]} == 1 )); then
        MODEL_KEY="${running[0]}"
    elif (( ${#running[@]} == 0 )); then
        err "no qwen4-unc-* containers running. Start one: ./start.sh ${ALL_MODELS[0]}"
    else
        err "several servers running (${running[*]}). Pick one: ./logs.sh ${running[0]}"
    fi
fi

CONTAINER_NAME="$(model_container "$MODEL_KEY")"
container_running "$CONTAINER_NAME" \
    || err "'$CONTAINER_NAME' is not running (start it: ./start.sh $MODEL_KEY)"

if [[ "$FOLLOW" == "true" ]]; then
    exec docker logs -f --tail "$TAIL" "$CONTAINER_NAME"
else
    docker logs --tail "$TAIL" "$CONTAINER_NAME"
fi