#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")"

# Build script for SuzuDB using the Blaise compiler and PasBuild.

BLAISE_BIN="$(command -v blaise 2>/dev/null || true)"
if [ -z "${BLAISE_BIN}" ] || [ ! -x "${BLAISE_BIN}" ]; then
  if [ -x "${HOME}/.local/bin/blaise" ]; then
    BLAISE_BIN="${HOME}/.local/bin/blaise"
  fi
fi

if [ -z "${BLAISE_BIN}" ]; then
  echo "Error: Blaise compiler binary not found in PATH or ~/.local/bin/blaise" >&2
  exit 1
fi

# Blaise needs a writable RTL object cache. Keep it inside the project unless
# the caller picked one explicitly.
export BLAISE_RTL_CACHE="${BLAISE_RTL_CACHE:-$PWD/target/blaise-rtl-cache}"

TARGET="${1:-compile}"
if [ "$#" -gt 0 ]; then
  shift 1
fi

case "${TARGET}" in
  compile|test|install|clean|package)
    pasbuild "${TARGET}" --compiler "${BLAISE_BIN}" "$@"
    ;;
  bench)
    # Developer-only benchmark runner: build the library, then compile and run
    # src/bench/pascal/BenchRunner.pas. Remaining arguments go to the runner.
    pasbuild compile --compiler "${BLAISE_BIN}"
    "${BLAISE_BIN}" --source src/bench/pascal/BenchRunner.pas \
      --unit-path target/units --unit-path src/main/pascal \
      --output target/BenchRunner --unit-cache target/bench-units
    ./target/BenchRunner "$@"
    ;;
  *)
    echo "Error: unknown target '${TARGET}'." >&2
    echo "Usage: ./build.sh [compile|test|install|clean|package|bench]" >&2
    exit 2
    ;;
esac
