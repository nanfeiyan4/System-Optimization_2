#!/bin/bash
# Reassemble the Docker image split into <100 MB parts for GitHub.
set -e
cd "$(dirname "$0")"
cat c3-bolt-image.tar.gz.part-* > c3-bolt-image.tar.gz
sha256sum -c c3-bolt-image.tar.gz.sha256
echo "created $(pwd)/c3-bolt-image.tar.gz"
