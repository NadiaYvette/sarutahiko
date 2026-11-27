#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-004] Applying Detached Daemon and Control Plane patch ==="
if [ ! -f packages/yamaarashi/yamaarashi-flow/src/Yamaarashi/Daemon/Control.hs ]; then
  git apply scripts/tasks/TP-YAMA-Q02-004.patch
fi

echo "=== [TP-YAMA-Q02-004] Verifying compilation and test suite ==="
cabal v2-build yamaarashi yamaarashi-flow
cabal v2-test yamaarashi yamaarashi-flow
cabal v2-exec -- yamaarashi --help
cabal v2-exec -- yamaarashi-exec --help

echo "=== [TP-YAMA-Q02-004] Step execution completed successfully ==="
