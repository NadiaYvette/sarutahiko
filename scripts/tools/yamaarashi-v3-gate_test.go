package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"
)

func TestMutationAdroitness_VacuousGate(t *testing.T) {
	tmpDir := t.TempDir()
	srcFile := filepath.Join(tmpDir, "Foo.hs")
	origCode := "checkVal x = x == 42\n"
	if err := os.WriteFile(srcFile, []byte(origCode), 0644); err != nil {
		t.Fatalf("failed to write test file: %v", err)
	}

	mutants := generateLineMutants(tmpDir, []string{"Foo.hs"}, 5)
	if len(mutants) == 0 {
		t.Fatalf("expected mutants to be generated, got 0")
	}

	pkt := &PacketV3{
		Verification: VerificationContract{
			RequiredRepoVerify:  "true", // Vacuous gate: always exits 0
			MutationSampleCount: len(mutants),
		},
	}

	verdict := runMutationAdroitnessWithMutants(pkt, tmpDir, mutants, 5*time.Second)
	if verdict.Status != "FAIL" {
		t.Errorf("expected FAIL on vacuous gate, got %s", verdict.Status)
	}
	if verdict.Code != "GETTIER_PASS_REJECT" {
		t.Errorf("expected GETTIER_PASS_REJECT code, got %s", verdict.Code)
	}
}

func TestMutationAdroitness_DiscriminatingGate(t *testing.T) {
	tmpDir := t.TempDir()
	srcFile := filepath.Join(tmpDir, "Foo.hs")
	origCode := "checkVal x = x == 42\n"
	if err := os.WriteFile(srcFile, []byte(origCode), 0644); err != nil {
		t.Fatalf("failed to write test file: %v", err)
	}

	mutants := generateLineMutants(tmpDir, []string{"Foo.hs"}, 5)
	if len(mutants) == 0 {
		t.Fatalf("expected mutants to be generated, got 0")
	}

	pkt := &PacketV3{
		Verification: VerificationContract{
			RequiredRepoVerify:  "grep -q '==' Foo.hs", // Discriminating gate: fails when mutated
			MutationSampleCount: len(mutants),
		},
	}

	verdict := runMutationAdroitnessWithMutants(pkt, tmpDir, mutants, 5*time.Second)
	if verdict.Status != "PASS" {
		t.Errorf("expected PASS on discriminating gate, got %s (detail: %s)", verdict.Status, verdict.Detail)
	}
}
