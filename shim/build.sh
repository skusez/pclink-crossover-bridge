#!/bin/bash
# Rebuild the ftd2xx.dll shim from source (needs mingw-w64: brew install mingw-w64)
set -euo pipefail
cd "$(dirname "$0")"
i686-w64-mingw32-gcc -shared -O2 -o ftd2xx.dll ftd2xx_shim.c ftd2xx.def \
    -lws2_32 -static-libgcc
echo "Built shim/ftd2xx.dll"
