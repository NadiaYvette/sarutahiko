#!/usr/bin/env bash
set -euo pipefail

echo "=== [TP-YAMA-Q02-001] Applying Q02 ToS and Gate Hardening ==="

# Build Haskell packages
cabal v2-build utai yamaarashi-flow
cabal v2-test utai yamaarashi-flow

# Vet, test and install Go tools
go vet scripts/tools/yamaarashi-v3-gate.go
go vet scripts/tools/nadiverse-resource-gov.go
go test -v ./scripts/tools/yamaarashi-v3-gate.go ./scripts/tools/yamaarashi-v3-gate_test.go
go build -o /home/nyc/.local/bin/yamaarashi-v3-gate scripts/tools/yamaarashi-v3-gate.go
go build -o /home/nyc/.local/bin/nadiverse-resource-gov scripts/tools/nadiverse-resource-gov.go

echo "=== [TP-YAMA-Q02-001] Step execution completed successfully ==="
