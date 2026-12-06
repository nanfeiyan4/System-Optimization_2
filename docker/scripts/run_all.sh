#!/bin/bash
# Run all reproduction experiments inside the container.
set -u

cd /opt/bolt
mkdir -p results

{
    echo "# C3-SW reproduction report"
    echo
    echo "llvm-bolt: $(bin/llvm-bolt --version | sed -n '2p')"
    echo
    bash scripts/run_sqlite.sh
    echo
    bash scripts/run_python.sh
} 2>&1 | tee results/report.log
