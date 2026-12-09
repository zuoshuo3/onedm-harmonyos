#!/usr/bin/env bash
# Build libfetcher.so (openharmony/arm64, buildmode=c-shared) with the
# star4277/ohos-go toolchain. Re-runnable; output lands next to this script
# and is also copied into the test app's entry/libs/arm64-v8a/.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OHOS_GO="${OHOS_GO:-$HOME/workspace/utls-smoke/toolchain/ohos-go-1.26.5}"
SDK_NATIVE="${DEVECO_SDK_HOME:-$HOME/deveco-clt/command-line-tools/sdk}/default/openharmony/native"
CC="$SDK_NATIVE/llvm/bin/aarch64-unknown-linux-ohos-clang"
CXX="$SDK_NATIVE/llvm/bin/aarch64-unknown-linux-ohos-clang++"

export PATH="$OHOS_GO/bin:$PATH"
export GOTOOLCHAIN=local
export GOPROXY="${GOPROXY:-https://proxy.golang.org,direct}"
export CGO_ENABLED=1
export GOOS=openharmony
export GOARCH=arm64
export CC CXX
# musl only accepts general-dynamic TLS in dlopen'ed libraries; the ohos-go
# fork's TLSDESC runtime needs the C side compiled the same way.
export CGO_CFLAGS="-ftls-model=global-dynamic"
export CGO_CXXFLAGS="-ftls-model=global-dynamic"

cd "$HERE"
go mod tidy
go build -buildmode=c-shared -trimpath -o libfetcher.so .

APP_LIBS="$HOME/workspace/utls-smoke/app/entry/libs/arm64-v8a"
mkdir -p "$APP_LIBS"
cp libfetcher.so "$APP_LIBS/libfetcher.so"
# The c-shared header is informational only; the NAPI bridge declares the
# two prototypes itself.
rm -f "$APP_LIBS/libfetcher.h"
echo "built: $HERE/libfetcher.so"
