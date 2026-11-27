#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-003] Applying Bubblewrap isolation cage and governor admission ==="
if [ ! -f packages/yamaarashi/yamaarashi/src/Yamaarashi/Sandbox/Bwrap.hs ]; then
  git apply scripts/tasks/TP-YAMA-Q02-003.patch
fi

echo "=== [TP-YAMA-Q02-003] Verifying compilation and test suite ==="
cabal v2-build yamaarashi
cabal v2-test yamaarashi

echo "=== [TP-YAMA-Q02-003] Step execution completed successfully ==="
