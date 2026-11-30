#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-007] Applying Q02 Micro-Seal & Kilo.ai patch ==="
if [ -f scripts/tasks/TP-YAMA-Q02-007.patch ]; then
  git apply scripts/tasks/TP-YAMA-Q02-007.patch
  rm -f scripts/tasks/TP-YAMA-Q02-007.patch
fi

echo "=== [TP-YAMA-Q02-007] Verifying compilation and test suite ==="
cabal v2-build --ghc-options=-Werror utai yamaarashi-flow
cabal v2-test utai yamaarashi-flow

echo "=== [TP-YAMA-Q02-007] Step execution completed successfully ==="
