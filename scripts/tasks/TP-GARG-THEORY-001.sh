#!/bin/sh
set -eu

echo "[TP-GARG-THEORY-001] Applying TheoryDriver coherence & restriction-category patch..."
if git apply --check scripts/tasks/TP-GARG-THEORY-001.patch >/dev/null 2>&1; then
    git apply scripts/tasks/TP-GARG-THEORY-001.patch
elif grep -q 'applyTheoryCommands' packages/sarutahiko/sarutahiko-agent/src/Sarutahiko/Controller/TheoryDriver.hs 2>/dev/null; then
    echo "[TP-GARG-THEORY-001] Patch already applied."
else
    echo "[TP-GARG-THEORY-001] ERROR: Cannot apply patch."
    exit 1
fi

echo "[TP-GARG-THEORY-001] Building sarutahiko-agent..."
cabal -v0 build sarutahiko-agent

echo "[TP-GARG-THEORY-001] Step implementation complete."
