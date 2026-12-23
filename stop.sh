#!/usr/bin/env bash
# ============================================================================
# stop.sh — stop one or all Qwen4-Uncensored servers
#
#   ./stop.sh                # stop every running qwen4-unc-* container
#   ./stop.sh heabsy         # stop one model
#   ./stop.sh --list         # show what is running
# ============================================================================
set -euo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

stopped=0
stop_one() {
    local m="$1" name
    name="$(model_container "$m")"
    if container_running "$name"; then
        docker rm -f "$name" >/dev/null
        ok "stopped $name"
        stopped=$((stopped + 1))
    else
        info "$name is not running"
    fi
}

case "${1:-all}" in
    -h|--help) sed -n '2,9p' "$0"; exit 0 ;;
    --list|-l)
        found=false
        for c in $(docker ps -q -f name='^qwen4-unc-' 2>/dev/null); do
            docker inspect -f '{{.Name}} (port mapped: {{range $p, $conf := .NetworkSettings.Ports}}{{$p}}->{{(index $conf 0).HostPort}} {{end}})' "$c"
            found=true
        done
        $found || info "no qwen4-unc-* containers running"
        ;;
    all)
        for m in "${ALL_MODELS[@]}"; do stop_one "$m"; done
        (( stopped > 0 )) || true
        ;;
    *)
        is_model "$1" || err "Unknown model '$1'. Available: ${ALL_MODELS[*]} or 'all'"
        stop_one "$1"
        ;;
esac