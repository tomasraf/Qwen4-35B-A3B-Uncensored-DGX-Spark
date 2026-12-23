#!/usr/bin/env bash
# ============================================================================
# common.sh — shared helpers for the Qwen4-35B-A3B-Uncensored recipe.
# Sourced by start.sh / stop.sh / logs.sh / download.sh. Not run directly.
# ============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=config.env
source "$SCRIPT_DIR/config.env"

info() { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
ok()   { echo -e "\033[1;32m[ OK ]\033[0m  $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
err()  { echo -e "\033[1;31m[ERR ]\033[0m  $*"; exit 1; }

# ---- model registry ----------------------------------------------------------
# Two uncensored NVFP4 finetunes of Qwen/Qwen4-35B-A3B (qwen4_moe, ~47 GB)
# plus the RadixArk DFlash2 drafter (SGLang-only). Both finetunes stay in the
# standard HF cache; nothing is duplicated. benthecarman's repo was renamed to
# spellbreak/* on HF, so both cache dir names are accepted.

ALL_MODELS=(heabsy benthecarman)

is_model() { [[ " ${ALL_MODELS[*]} " == *" $1 "* ]]; }

# HuggingFace repo ids (space-separated; first existing local cache wins)
model_hf_repos() {
    case "$1" in
        heabsy)       echo "heabsy/Qwen4-35B-A3B-Uncensored-NVFP4" ;;
        benthecarman) echo "benthecarman/Qwen4-35B-A3B-uncensored-NVFP4 spellbreak/Qwen4-35B-A3B-uncensored-NVFP4" ;;
        drafter)      echo "RadixArk/Qwen4-35B-A3B-Dflash2" ;;
        *) return 1 ;;
    esac
}

# HF cache dir names (models--org--repo), space-separated candidates
model_cache_dirs() {
    case "$1" in
        heabsy)       echo "models--heabsy--Qwen4-35B-A3B-Uncensored-NVFP4" ;;
        benthecarman) echo "models--benthecarman--Qwen4-35B-A3B-uncensored-NVFP4 models--spellbreak--Qwen4-35B-A3B-uncensored-NVFP4" ;;
        drafter)      echo "models--RadixArk--Qwen4-35B-A3B-Dflash2" ;;
        *) return 1 ;;
    esac
}

model_container() { echo "qwen4-unc-$1"; }

model_port() {
    case "$1" in
        heabsy)       echo "$PORT_HEABSY" ;;
        benthecarman) echo "$PORT_BENTHECARMAN" ;;
        *) return 1 ;;
    esac
}

model_served() {
    case "$1" in
        heabsy)       echo "qwen4-35b-a3b-uncensored-heabsy" ;;
        benthecarman) echo "qwen4-35b-a3b-uncensored-benthecarman" ;;
        *) return 1 ;;
    esac
}

# ---- snapshot resolution -------------------------------------------------------
# Echo the snapshot dir of the first cache-dir candidate that holds a complete
# checkpoint (config.json + at least one *.safetensors). Empty if none.
#   $1 = model key (heabsy|benthecarman|drafter)
resolve_snapshot() {
    local key="$1" cand dir best="" n_st best_st
    for cand in $(model_cache_dirs "$key"); do
        for dir in "$HF_CACHE/$cand"/snapshots/*/; do
            [[ -f "${dir}config.json" ]] || continue
            n_st=$(find "$dir" -maxdepth 1 -name '*.safetensors' 2>/dev/null | wc -l)
            if [[ "$n_st" -gt "${best_st:-0}" ]]; then
                best="$dir"; best_st="$n_st"
            fi
        done
    done
    [[ -n "$best" ]] && echo "${best%/}"
    return 0
}

require_snapshot() {  # $1 = model key, $2 = human label
    local snap
    snap="$(resolve_snapshot "$1")"
    if [[ -z "$snap" ]]; then
        err "No complete checkpoint for '$2' in $HF_CACHE.
  Run:  ./download.sh $1"
    fi
    echo "$snap"
}

require_image() {  # $1 = image
    if ! docker image inspect "$1" >/dev/null 2>&1; then
        if [[ "${DRY_RUN:-false}" == "true" ]]; then
            warn "docker image '$1' not present locally (would need: docker pull $1)"
        else
            err "Docker image '$1' not present.
  Run:  ./download.sh --image-only   (or: docker pull $1)"
        fi
    fi
}

container_running() {  # $1 = container name
    [[ -n "$(docker ps -q -f name="^${1}$" 2>/dev/null)" ]]
}

container_exists() {
    [[ -n "$(docker ps -aq -f name="^${1}$" 2>/dev/null)" ]]
}

drop_page_caches() {
    [[ "$DROP_CACHES" == "true" ]] || return 0
    sync
    if echo 3 | sudo -n tee /proc/sys/vm/drop_caches >/dev/null 2>&1; then
        ok "page cache dropped"
    else
        warn "page cache NOT dropped (needs passwordless sudo for: tee /proc/sys/vm/drop_caches)"
    fi
}

wait_for_health() {  # $1 = port, $2 = timeout seconds
    local port="$1" timeout="$2" waited=0
    info "waiting for http://127.0.0.1:${port}/health (up to ${timeout}s; 1M-context boots can be slow) ..."
    while true; do
        if curl -sf "http://127.0.0.1:${port}/health" >/dev/null 2>&1; then
            ok "server is healthy"
            return 0
        fi
        if ! container_running "$CONTAINER_NAME"; then
            err "container '$CONTAINER_NAME' exited during startup. Logs:
  docker logs $CONTAINER_NAME
  ./logs.sh ${MODEL_KEY:-} -n 100"
        fi
        if (( waited >= timeout )); then
            err "health check timed out after ${timeout}s. Check: ./logs.sh ${MODEL_KEY:-}"
        fi
        sleep 5
        waited=$((waited + 5))
        (( waited % 60 == 0 )) && info "  ...still waiting (${waited}s)"
    done
}