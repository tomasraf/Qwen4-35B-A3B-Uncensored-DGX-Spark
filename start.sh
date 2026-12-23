#!/usr/bin/env bash
# ============================================================================
# start.sh — serve a Qwen4-35B-A3B-Uncensored NVFP4 finetune on one DGX Spark
#
# Models live in the standard HF cache (~/.cache/huggingface/hub) and are
# mounted read-only — nothing is copied. Two isolated launches:
#
#   ./start.sh heabsy          -> container qwen4-unc-heabsy        port 8000
#   ./start.sh benthecarman    -> container qwen4-unc-benthecarman  port 8001
#
# Default profile: vLLM (vllm/vllm-openai:qwen4) + MTP=1 — the proven
# single-Spark tier (tonyd2wild/Qwen4-35B-A3B-DGX-Spark, CONTEXT profile).
# Experimental profile: --profile dflash2 (SGLang + RadixArk DFlash2 drafter).
#
# Usage:
#   ./start.sh [heabsy|benthecarman] [options]
#     --profile vllm|dflash2   engine profile (default: vllm)
#     --port N                 override host port
#     --fg                     run in the foreground (Ctrl-C stops the server)
#     --no-wait                do not wait for /health
#     --dry-run                print the docker command and exit
#     --list                   list models, caches, containers and ports
#     --help
# ============================================================================
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

MODEL_KEY="heabsy"
PROFILE="vllm"
PORT_OVERRIDE=""
FOREGROUND=false
DO_WAIT=true
DRY_RUN=false
DO_LIST=false

args=("$@")
i=0
while (( i < ${#args[@]} )); do
    case "${args[$i]}" in
        --profile) PROFILE="${args[$((i+1))]}"; i=$((i+2)) ;;
        --port)    PORT_OVERRIDE="${args[$((i+1))]}"; i=$((i+2)) ;;
        --fg)      FOREGROUND=true; i=$((i+1)) ;;
        --no-wait) DO_WAIT=false;   i=$((i+1)) ;;
        --dry-run) DRY_RUN=true;    i=$((i+1)) ;;
        --list|-l) DO_LIST=true;    i=$((i+1)) ;;
        -h|--help) sed -n '2,24p' "$0"; exit 0 ;;
        -*)        err "Unknown option: ${args[$i]} (try --help)" ;;
        *)
            if is_model "${args[$i]}"; then MODEL_KEY="${args[$i]}"
            else err "Unknown model '${args[$i]}'. Available: ${ALL_MODELS[*]} (try --help)"; fi
            i=$((i+1)) ;;
    esac
done

if [[ "$DO_LIST" == "true" ]]; then
    for m in "${ALL_MODELS[@]}"; do
        snap="$(resolve_snapshot "$m")"
        st="MISSING"; [[ -n "$snap" ]] && st="ok"
        run="stopped"; container_running "$(model_container "$m")" && run="RUNNING"
        printf '%-14s port %-6s container %-24s weights: %-8s %s\n' \
            "$m" "$(model_port "$m")" "$(model_container "$m")" "$st" "$run"
    done
    snap="$(resolve_snapshot drafter)"
    st="MISSING"; [[ -n "$snap" ]] && st="ok"
    printf '%-14s %-34s drafter weights: %s\n' "drafter" "RadixArk/...-Dflash2" "$st"
    exit 0
fi

is_model "$MODEL_KEY" || err "'$MODEL_KEY' is not standalone-servable (drafter is not). Try --list"
SNAPSHOT="$(require_snapshot "$MODEL_KEY" "$MODEL_KEY")"
CONTAINER_NAME="$(model_container "$MODEL_KEY")"
PORT="${PORT_OVERRIDE:-$(model_port "$MODEL_KEY")}"
SERVED="$(model_served "$MODEL_KEY")"
ok "model=$MODEL_KEY  snapshot=$SNAPSHOT"

# The HF cache (new huggingface_hub layout) stores data in a shared central
# store: snapshot file -> repo blobs/<sha> symlink -> hub/blobs/<xx>/<sha256>.
# Mounting only the snapshot dir leaves every symlink dangling in-container.
# Mounting the repo dir at /hub/<cand> AND the central store at /hub/blobs
# preserves the relative chain, so the snapshot path resolves inside too.
hub_mounts() {  # $1 = host snapshot dir -> sets MOUNT_ARGS, MNT_PATH
    local repo cand hash
    repo="$(dirname "$(dirname "$1")")"
    cand="$(basename "$repo")"
    hash="$(basename "$1")"
    MOUNT_ARGS=(-v "$repo:/hub/$cand:ro" -v "$HF_CACHE/blobs:/hub/blobs:ro")
    MNT_PATH="/hub/$cand/snapshots/$hash"
}

# refuse to steal a port already used by another qwen4-unc container
for m in "${ALL_MODELS[@]}"; do
    [[ "$m" == "$MODEL_KEY" ]] && continue
    if [[ "$(model_port "$m")" == "$PORT" ]] && container_running "$(model_container "$m")"; then
        err "port $PORT is used by '$(model_container "$m")'. Stop it first or pass --port."
    fi
done

# ---- build the docker command -------------------------------------------------
CMD=(docker run --rm --name "$CONTAINER_NAME"
     --gpus all --ipc=host --ulimit memlock=-1 --ulimit stack=67108864
     -p "${HOST}:${PORT}:8000")
[[ -n "$EXTRA_DOCKER_ARGS" ]] && CMD+=($EXTRA_DOCKER_ARGS)

if [[ "$PROFILE" == "dflash2" ]]; then
    # Experimental: SGLang + DFlash2 drafter (see the drafter repo README).
    DRAFTER_SNAPSHOT="$(require_snapshot drafter "drafter")"
    require_image "$SGLANG_IMAGE"
    hub_mounts "$DRAFTER_SNAPSHOT"; DRAFTER_MNT="$MNT_PATH"; D_MOUNT_ARGS=("${MOUNT_ARGS[@]}")
    hub_mounts "$SNAPSHOT"
    CMD+=("${D_MOUNT_ARGS[@]}" "${MOUNT_ARGS[@]}"
         -e HF_HUB_OFFLINE=1
         --entrypoint python3
         "$SGLANG_IMAGE" -m sglang.launch_server
         --model-path "$MNT_PATH"
         --trust-remote-code
         --tp-size 1
         --mem-fraction-static "$SGLANG_MEM_FRACTION"
         --disable-radix-cache
         --max-running-requests "$MAX_NUM_SEQS"
         --context-length "$MAX_MODEL_LEN"
         --speculative-algorithm DFLASH
         --speculative-draft-model-path "$DRAFTER_MNT"
         --speculative-dflash-block-size 8
         --speculative-draft-kv-cache-dtype bf16
         --speculative-use-block-verification
         --host 0.0.0.0 --port 8000)
    [[ -n "$SGLANG_EXTRA_ARGS" ]] && CMD+=($SGLANG_EXTRA_ARGS)
    warn "profile: dflash2 (SGLang, EXPERIMENTAL — image must support Qwen4 DFlash)"
else
    require_image "$IMAGE"
    hub_mounts "$SNAPSHOT"
    CMD+=("${MOUNT_ARGS[@]}"
         -e HF_HUB_OFFLINE=1
         -e VLLM_USE_RUST_FRONTEND=1
         "$IMAGE" "$MNT_PATH"
         --served-model-name "$SERVED"
         --host 0.0.0.0 --port 8000
         --trust-remote-code
         --enable-prefix-caching
         --tensor-parallel-size 1
         --max-model-len "$MAX_MODEL_LEN"
         --gpu-memory-utilization "$GPU_MEMORY_UTILIZATION"
         --max-num-seqs "$MAX_NUM_SEQS"
         --disable-flashinfer-autotune
         --kv-cache-dtype "$KV_CACHE_DTYPE"
         --enable-auto-tool-choice --tool-call-parser qwen4
         --reasoning-parser qwen4)
    if [[ "$MTP_NUM_SPECULATIVE_TOKENS" != "0" ]]; then
        CMD+=(--speculative-config "{\"method\":\"mtp\",\"num_speculative_tokens\":${MTP_NUM_SPECULATIVE_TOKENS},\"index_share_for_mtp_iteration\":true}")
    fi
    [[ -n "$EXTRA_VLLM_ARGS" ]] && CMD+=($EXTRA_VLLM_ARGS)
    info "profile: vllm (MTP=${MTP_NUM_SPECULATIVE_TOKENS}, util ${GPU_MEMORY_UTILIZATION}, ctx ${MAX_MODEL_LEN}, seqs ${MAX_NUM_SEQS})"
fi

if [[ "$DRY_RUN" == "true" ]]; then
    printf '%q ' "${CMD[@]}"; echo
    exit 0
fi

# ---- launch ---------------------------------------------------------------------
docker rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
drop_page_caches

if [[ "$FOREGROUND" == "true" ]]; then
    info "serving in foreground on http://${HOST}:${PORT}/v1 (model ${SERVED}) — Ctrl-C stops"
    exec "${CMD[@]}"
fi

"${CMD[@]}" >/dev/null
ok "container '$CONTAINER_NAME' started"
info "API:  http://$(hostname -I 2>/dev/null | awk '{print $1}'):${PORT}/v1   (model: ${SERVED})"
info "logs: ./logs.sh $MODEL_KEY"
if [[ "$DO_WAIT" == "true" ]]; then
    wait_for_health "$PORT" "$HEALTH_TIMEOUT"
    info "quick test:"
    echo "  curl http://127.0.0.1:${PORT}/v1/chat/completions -H 'Content-Type: application/json' \\"
    echo "    -d '{\"model\":\"${SERVED}\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello!\"}]}'"
fi