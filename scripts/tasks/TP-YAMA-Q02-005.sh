#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-005] Applying Q02 Wiring Finish patch ==="
if [ -f scripts/tasks/TP-YAMA-Q02-005.patch ]; then
  git apply scripts/tasks/TP-YAMA-Q02-005.patch
  rm -f scripts/tasks/TP-YAMA-Q02-005.patch
fi

echo "=== [TP-YAMA-Q02-005] Verifying compilation and test suite ==="
cabal v2-build --ghc-options=-Werror utai yamaarashi yamaarashi-flow
cabal v2-test utai yamaarashi yamaarashi-flow

echo "=== [TP-YAMA-Q02-005] Step execution completed successfully ==="
