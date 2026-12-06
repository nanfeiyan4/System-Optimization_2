#!/bin/bash
# Reproduce the SQLite C3-SW experiment.
set -u

cd /opt/bolt
B=bin/llvm-bolt
OUT=results
mkdir -p "$OUT"

echo "== SQLite speedtest1: HFSort vs C3-SW =="
$B workloads/sqlite/speedtest1_bolt -o "$OUT/st.hfsort" \
    --data=workloads/sqlite/st.prof --reorder-functions=hfsort \
    > "$OUT/st.hfsort.log" 2>&1
$B workloads/sqlite/speedtest1_bolt -o "$OUT/st.c3" \
    --data=workloads/sqlite/st.prof --reorder-functions=c3 \
    > "$OUT/st.c3.log" 2>&1

echo "-- C3 guard decision --"
grep -E 'C3 guard|C3 layout score' "$OUT/st.c3.log" || true

median_ms() {
    local reps=$1
    shift
    local t0 t1
    local times=()
    for _ in $(seq 1 "$reps"); do
        t0=$(date +%s%N)
        "$@" >/dev/null 2>&1
        t1=$(date +%s%N)
        times+=($(( (t1 - t0) / 1000000 )))
    done
    printf '%s\n' "${times[@]}" | sort -n | awk -v n="$reps" 'NR==int((n+1)/2){print $1}'
}

HF_MS=$(median_ms 10 "$OUT/st.hfsort" --memdb --size 30 --testset main)
C3_MS=$(median_ms 10 "$OUT/st.c3" --memdb --size 30 --testset main)
echo "wall median: hfsort=${HF_MS}ms c3=${C3_MS}ms"

if command -v valgrind >/dev/null 2>&1; then
    for b in hfsort c3; do
        echo "-- cachegrind $b --"
        valgrind --tool=cachegrind --cache-sim=yes --I1=32768,8,64 \
            --cachegrind-out-file="$OUT/cg.$b.out" \
            "$OUT/st.$b" --memdb --size 10 --testset main \
            > "$OUT/cg.$b.log" 2>&1
        grep -E 'I refs|I1  misses' "$OUT/cg.$b.log" || true
    done
fi

echo "SQLite results stored in $OUT"
