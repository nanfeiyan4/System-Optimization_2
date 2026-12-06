#!/bin/bash
# Reproduce the CPython guard-fallback (no-regression) experiment.
set -u

cd /opt/bolt
B=bin/llvm-bolt
OUT=results
mkdir -p "$OUT"

export PYTHONHOME=/opt/bolt/workloads/python

echo "== CPython: C3-SW guard should fall back to HFSort =="
$B workloads/python/python-reloc -o "$OUT/py.hfsort" \
    --data=workloads/python/python.prof --reorder-functions=hfsort \
    > "$OUT/py.hfsort.log" 2>&1
$B workloads/python/python-reloc -o "$OUT/py.c3" \
    --data=workloads/python/python.prof --reorder-functions=c3 \
    > "$OUT/py.c3.log" 2>&1

echo "-- C3 guard decision --"
grep -E 'C3 guard|C3 layout score' "$OUT/py.c3.log" || true

objcopy -O binary --only-section=.text "$OUT/py.hfsort" "$OUT/py.hfsort.text"
objcopy -O binary --only-section=.text "$OUT/py.c3" "$OUT/py.c3.text"
echo "-- .text hashes (must match) --"
sha256sum "$OUT/py.hfsort.text" "$OUT/py.c3.text"

echo "-- smoke test --"
( cd workloads/python && ./python-reloc bench.py > "../../$OUT/py.hfsort.out" 2>&1 )
"$OUT/py.c3" workloads/python/bench.py > "$OUT/py.c3.out" 2>&1
if diff -q "$OUT/py.hfsort.out" "$OUT/py.c3.out" >/dev/null; then
    echo "outputs identical"
else
    echo "outputs differ"
    diff "$OUT/py.hfsort.out" "$OUT/py.c3.out" | head -10
fi

echo "Python results stored in $OUT"
