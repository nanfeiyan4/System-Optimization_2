#!/bin/bash
# Reassemble the Docker build root filesystem split into <100 MB parts.
set -e
cd "$(dirname "$0")"
cat rootfs.tar.gz.part-* > rootfs.tar.gz
sha256sum -c rootfs.tar.gz.sha256
echo "created $(pwd)/rootfs.tar.gz"
