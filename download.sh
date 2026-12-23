#!/usr/bin/env bash
# ============================================================================
# download.sh — fetch model weights (into the standard HF cache) + docker image
#
#   ./download.sh                 # both uncensored models + drafter + image
#   ./download.sh heabsy          # just one model
#   ./download.sh drafter         # just the RadixArk DFlash2 drafter
#   ./download.sh --image-only    # just pull the vLLM image
#   ./download.sh --no-image      # weights only
#
# Idempotent: already-downloaded files are skipped by the hf CLI.
# Weights land in ~/.cache/huggingface/hub (standard cache, no duplication).
# Note: heabsy/* is a gated repo — accept the license on HF and set HF_TOKEN
# in config.env (or run `hf auth login`) if the download 401s.
# ============================================================================
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

export PATH="$HOME/.local/bin:$PATH"
DO_IMAGE=true
DO_SGLANG=false
TARGETS=()

for arg in "$@"; do
    case "$arg" in
        --image-only) DO_IMAGE=true; DO_SGLANG=true; TARGETS=(); break ;;
        --no-image)   DO_IMAGE=false ;;
        -h|--help)    sed -n '2,16p' "$0"; exit 0 ;;
        heabsy|benthecarman|drafter|all)
            TARGETS+=("$arg")
            if [[ "$arg" == "drafter" || "$arg" == "all" ]]; then DO_SGLANG=true; fi ;;
        -*)           err "Unknown option: $arg (try --help)" ;;
        *)            err "Unknown target: $arg (heabsy|benthecarman|drafter|all)" ;;
    esac
done
if [[ ${#TARGETS[@]} -eq 0 ]]; then
    TARGETS=(heabsy benthecarman drafter)
fi

# ---- hf CLI -------------------------------------------------------------------
HF_CMD=""
if command -v hf >/dev/null 2>&1; then
    HF_CMD="hf download"
elif command -v huggingface-cli >/dev/null 2>&1; then
    HF_CMD="huggingface-cli download"
elif python3 -m pip install --quiet --user -U huggingface_hub >/dev/null 2>&1 && command -v hf >/dev/null 2>&1; then
    HF_CMD="hf download"
    ok "installed huggingface_hub (--user)"
else
    err "no 'hf'/'huggingface-cli' and auto-install failed. Install: python3 -m pip install --user -U huggingface_hub"
fi
TOKEN_ARGS=()
[[ -n "$HF_TOKEN" ]] && TOKEN_ARGS=(--token "$HF_TOKEN")

# ---- weights ------------------------------------------------------------------
for t in "${TARGETS[@]}"; do
    read -ra repos <<< "$(model_hf_repos "$t")"
    # already complete locally?
    if [[ -n "$(resolve_snapshot "$t")" ]]; then
        ok "$t already downloaded ($(resolve_snapshot "$t"))"
        continue
    fi
    downloaded=false
    for repo in "${repos[@]}"; do
        info "downloading $repo ..."
        if $HF_CMD "$repo" "${TOKEN_ARGS[@]+"${TOKEN_ARGS[@]}"}"; then
            downloaded=true; break
        fi
        warn "$repo failed (gated/renamed?); trying next candidate if any"
    done
    $downloaded || err "could not download '$t' (tried: ${repos[*]})"
    ok "$t downloaded"
done

# ---- docker image ---------------------------------------------------------------
if [[ "$DO_IMAGE" == "true" ]]; then
    images=("$IMAGE")
    if [[ "$DO_SGLANG" == "true" ]]; then
        images+=("$SGLANG_IMAGE")
    fi
    for img in "${images[@]}"; do
        if docker image inspect "$img" >/dev/null 2>&1; then
            ok "image $img present"
        else
            info "pulling $img (~25 GB, takes a while) ..."
            docker pull "$img"
            ok "image $img pulled"
        fi
    done
fi

echo
info "summary:"
for m in "${ALL_MODELS[@]}"; do
    snap="$(resolve_snapshot "$m")"
    st="MISSING"; [[ -n "$snap" ]] && st="ok"
    printf '  %-14s weights: %-8s %s\n' "$m" "$st" "$snap"
done
snap="$(resolve_snapshot drafter)"
st="MISSING"; [[ -n "$snap" ]] && st="ok"
printf '  %-14s weights: %-8s %s\n' "drafter" "$st" "$snap"
echo
info "start a server:  ./start.sh heabsy   (or: ./start.sh benthecarman)"