#!/bin/bash
# Staged CPU load to walk thermod through its rules: 1, 2, 4, 8, then all cores, then a cooldown.
# Usage: scripts/heat.sh [secs per stage, default 60]. Ctrl-C stops every worker.
set -u
step=${1:-60}
cores=$(sysctl -n hw.ncpu)
thermod="$(dirname "$0")/../.build/release/thermod"
pids=()

stop() {
    [ ${#pids[@]} -gt 0 ] && kill "${pids[@]}" 2>/dev/null
    wait 2>/dev/null
    pids=()
}
trap 'stop; exit 130' INT TERM
trap stop EXIT

watch() {
    local end=$(($(date +%s) + $1))
    while [ "$(date +%s)" -lt "$end" ]; do
        "$thermod" status | awk -v t="$(date +%T)" '
            /^fan/ { f = f " " $3 }
            /^cpu/ { c = $2 "  gpu " $4 }
            END    { print t "  cpu " c "  fans" f }'
        sleep 5
    done
}

for n in 1 2 4 8 "$cores"; do
    [ "$n" -gt "$cores" ] && continue
    while [ ${#pids[@]} -lt "$n" ]; do
        yes >/dev/null &
        pids+=($!)
    done
    echo "== $n/$cores cores busy for ${step}s"
    watch "$step"
done

stop
echo "== cooldown for $((step * 2))s"
watch $((step * 2))
