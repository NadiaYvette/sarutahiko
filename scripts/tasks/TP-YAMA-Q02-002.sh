#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-002] Applying Store and Lease blackboard implementation ==="
if [ ! -f packages/yamaarashi/yamaarashi/src/Yamaarashi/Daemon/Store.hs ]; then
  git apply scripts/tasks/TP-YAMA-Q02-002.patch
fi

echo "=== [TP-YAMA-Q02-002] Verifying compilation and test suite ==="
cabal v2-build yamaarashi
cabal v2-test yamaarashi

echo "=== [TP-YAMA-Q02-002] Step execution completed successfully ==="
