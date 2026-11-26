#!/bin/sh
set -eu

echo "[TP-YAMA-W0-002] Verifying yamaarashi-v3-gate mutation adroitness..."
go vet scripts/tools/yamaarashi-v3-gate.go
go test -v scripts/tools/yamaarashi-v3-gate.go scripts/tools/yamaarashi-v3-gate_test.go
go build -o /home/nyc/.local/bin/yamaarashi-v3-gate scripts/tools/yamaarashi-v3-gate.go
echo "[TP-YAMA-W0-002] Mutation adroitness gate verified cleanly."
