#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-006] Applying Q02 Closing Seal patch ==="
if [ -f scripts/tasks/TP-YAMA-Q02-006.patch ]; then
  git apply scripts/tasks/TP-YAMA-Q02-006.patch
  rm -f scripts/tasks/TP-YAMA-Q02-006.patch
fi

echo "=== [TP-YAMA-Q02-006] Verifying compilation and test suite ==="
cabal v2-build --ghc-options=-Werror utai yamaarashi yamaarashi-flow
cabal v2-test utai yamaarashi yamaarashi-flow

echo "=== [TP-YAMA-Q02-006] Step execution completed successfully ==="
