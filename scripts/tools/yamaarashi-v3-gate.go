// yamaarashi-v3-gate: Non-bypassable TaskPacketV3 verification enforcer and
// priority-ordered WorkDAG queue sorter for yamaarashi.
//
// Build:
//   go build -o ~/.local/bin/yamaarashi-v3-gate seeds/TP-YAMA-GATE-001-yamaarashi-v3-gate.go
//
// Enforce a V3 packet in a worktree:
//   yamaarashi-v3-gate -packet tier2-yamaarashi/pending/TP-FRANK-W0-001.dhall -workdir /home/nyc/src/frankenstein -base-ref master
//
// Sort a directory of pending V3/V2/V1 packets by (priority, pert.mostLikely, id):
//   yamaarashi-v3-gate -sort-queue tier2-yamaarashi/pending
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"syscall"
	"time"
)

type NegativeFixture struct {
	Name                string   `json:"name"`
	Command             []string `json:"command"`
	ExpectedStderrRegex string   `json:"expectedStderrRegex"`
}

type CoverageGate struct {
	Enabled           bool     `json:"enabled"`
	MinTouchedExprPct int      `json:"minTouchedExprPct"`
	ExemptModules     []string `json:"exemptModules"`
}

type VerificationContract struct {
	GateRole            string            `json:"gateRole"`
	Priority            int               `json:"priority"`
	FrozenGatePaths     []string          `json:"frozenGatePaths"`
	RequiredRepoVerify  string            `json:"requiredRepoVerify"`
	NegativeFixtures    []NegativeFixture `json:"negativeFixtures"`
	CoverageGate        CoverageGate      `json:"coverageGate"`
	ForbidStubPatterns  bool              `json:"forbidStubPatterns"`
	MutationSampleCount int               `json:"mutationSampleCount"`
	MeasuredBenchCmd    []string          `json:"measuredBenchCmd"`
}

type PertEstimate struct {
	Optimistic  int `json:"optimistic"`
	MostLikely  int `json:"mostLikely"`
	Pessimistic int `json:"pessimistic"`
}

type PacketV3 struct {
	SchemaVersion    string               `json:"schemaVersion"`
	ID               string               `json:"id"`
	Title            string               `json:"title"`
	RepoDir          string               `json:"repoDir"`
	DependsOn        []string             `json:"dependsOn"`
	Pert             *PertEstimate        `json:"pert"`
	Verification     VerificationContract `json:"verification"`
	VerificationCmds []string             `json:"verificationCmds"`
}

type PacketWrapper struct {
	V3 *PacketV3 `json:"v3"`
}

type GateVerdict struct {
	Gate   string `json:"gate"`
	Status string `json:"status"` // PASS, FAIL
	Code   string `json:"code,omitempty"`
	Detail string `json:"detail"`
}

func main() {
	packetPath := flag.String("packet", "", "Path to TaskPacketV3 .dhall or .json file")
	workDir := flag.String("workdir", "", "Override worktree directory (defaults to packet.repoDir)")
	baseRef := flag.String("base-ref", "HEAD~1", "Git base ref for tamper, anti-stub, and touched-file HPC checks")
	timeoutS := flag.Int("timeout", 300, "Per-command timeout in seconds (process group SIGKILL)")
	sortQueueDir := flag.String("sort-queue", "", "Sort all .dhall packets in directory by (priority, pert.mostLikely, id) and print JSON")
	jsonOut := flag.Bool("json", false, "Emit structured JSON verdict report")
	flag.Parse()

	if *sortQueueDir != "" {
		if err := runSortQueue(*sortQueueDir); err != nil {
			fmt.Fprintf(os.Stderr, "[yamaarashi-v3-gate] sort-queue error: %v\n", err)
			os.Exit(2)
		}
		return
	}

	if *packetPath == "" {
		fmt.Fprintln(os.Stderr, "Usage: yamaarashi-v3-gate -packet <file.dhall|file.json> [-workdir DIR] [-base-ref REF]")
		os.Exit(2)
	}

	pkt, err := loadPacketV3(*packetPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[yamaarashi-v3-gate] load packet error: %v\n", err)
		os.Exit(2)
	}

	dir := *workDir
	if dir == "" {
		dir = expandHome(pkt.RepoDir)
	}
	absDir, err := filepath.Abs(dir)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[yamaarashi-v3-gate] workdir error: %v\n", err)
		os.Exit(2)
	}

	timeout := time.Duration(*timeoutS) * time.Second
	verdicts := enforceV3(pkt, absDir, *baseRef, timeout)

	passed := true
	for _, v := range verdicts {
		if v.Status != "PASS" {
			passed = false
		}
		if !*jsonOut {
			code := ""
			if v.Code != "" {
				code = "[" + v.Code + "] "
			}
			fmt.Printf("[%s] %-26s %s%s\n", v.Status, v.Gate, code, v.Detail)
		}
	}

	if *jsonOut {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(map[string]any{
			"packet_id": pkt.ID,
			"priority":  pkt.Verification.Priority,
			"gate_role": pkt.Verification.GateRole,
			"passed":    passed,
			"verdicts":  verdicts,
		})
	}
	if !passed {
		os.Exit(1)
	}
}

func expandHome(p string) string {
	if strings.HasPrefix(p, "~/") {
		if h, err := os.UserHomeDir(); err == nil {
			return filepath.Join(h, p[2:])
		}
	}
	return p
}

func loadPacketV3(path string) (*PacketV3, error) {
	var raw []byte
	var err error
	if strings.HasSuffix(path, ".json") {
		raw, err = os.ReadFile(path)
		if err != nil {
			return nil, err
		}
	} else {
		// Use dhall-to-json on the packet file.
		cmd := exec.Command("dhall-to-json", "--file", path)
		var out, errBuf bytes.Buffer
		cmd.Stdout = &out
		cmd.Stderr = &errBuf
		if err := cmd.Run(); err != nil {
			return nil, fmt.Errorf("dhall-to-json %s: %w (%s)", path, err, strings.TrimSpace(errBuf.String()))
		}
		raw = out.Bytes()
	}

	var wrap PacketWrapper
	if err := json.Unmarshal(raw, &wrap); err == nil && wrap.V3 != nil && wrap.V3.ID != "" {
		return wrap.V3, nil
	}
	var direct PacketV3
	if err := json.Unmarshal(raw, &direct); err != nil {
		return nil, fmt.Errorf("decoding PacketV3 JSON: %w", err)
	}
	if direct.ID == "" {
		return nil, errors.New("decoded packet has empty id (not a valid V3 packet)")
	}
	return &direct, nil
}

func runSortQueue(dir string) error {
	entries, err := filepath.Glob(filepath.Join(dir, "*.dhall"))
	if err != nil {
		return err
	}
	type item struct {
		ID         string   `json:"id"`
		Path       string   `json:"path"`
		Priority   int      `json:"priority"`
		MostLikely int      `json:"pert_most_likely"`
		GateRole   string   `json:"gate_role"`
		DependsOn  []string `json:"depends_on"`
	}
	var queue []item
	for _, p := range entries {
		pkt, err := loadPacketV3(p)
		if err != nil {
			// Default legacy V1/V2 packets to priority 50 so mixed queues still sort cleanly.
			queue = append(queue, item{
				ID:         strings.TrimSuffix(filepath.Base(p), ".dhall"),
				Path:       p,
				Priority:   50,
				MostLikely: 5,
				GateRole:   "Legacy",
			})
			continue
		}
		ml := 5
		if pkt.Pert != nil && pkt.Pert.MostLikely > 0 {
			ml = pkt.Pert.MostLikely
		}
		queue = append(queue, item{
			ID:         pkt.ID,
			Path:       p,
			Priority:   pkt.Verification.Priority,
			MostLikely: ml,
			GateRole:   pkt.Verification.GateRole,
			DependsOn:  pkt.DependsOn,
		})
	}
	sort.Slice(queue, func(i, j int) bool {
		if queue[i].Priority != queue[j].Priority {
			return queue[i].Priority < queue[j].Priority
		}
		if queue[i].MostLikely != queue[j].MostLikely {
			return queue[i].MostLikely < queue[j].MostLikely
		}
		return queue[i].ID < queue[j].ID
	})
	enc := json.NewEncoder(os.Stdout)
	enc.SetIndent("", "  ")
	return enc.Encode(queue)
}

func runPgid(dir string, timeout time.Duration, name string, args ...string) (string, int, error) {
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	defer cancel()
	cmd := exec.Command(name, args...)
	cmd.Dir = dir
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
	var out bytes.Buffer
	cmd.Stdout = &out
	cmd.Stderr = &out
	if err := cmd.Start(); err != nil {
		return "", -1, err
	}
	done := make(chan error, 1)
	go func() { done <- cmd.Wait() }()
	select {
	case err := <-done:
		rc := 0
		if err != nil {
			var ee *exec.ExitError
			if errors.As(err, &ee) {
				rc = ee.ExitCode()
			} else {
				rc = 1
			}
		}
		return out.String(), rc, err
	case <-ctx.Done():
		if cmd.Process != nil {
			_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGTERM)
			select {
			case <-done:
			case <-time.After(3 * time.Second):
				_ = syscall.Kill(-cmd.Process.Pid, syscall.SIGKILL)
				<-done
			}
		}
		return out.String(), 124, fmt.Errorf("timeout after %s", timeout)
	}
}

func getTouched(dir, baseRef string) ([]string, string, error) {
	out1, _, err := runPgid(dir, 30*time.Second, "git", "diff", "--name-only", baseRef+"..HEAD")
	if err != nil {
		return nil, "", fmt.Errorf("git diff %s..HEAD: %w", baseRef, err)
	}
	out2, _, _ := runPgid(dir, 30*time.Second, "git", "diff", "--name-only")
	out3, _, _ := runPgid(dir, 30*time.Second, "git", "ls-files", "--others", "--exclude-standard")
	diffText, _, _ := runPgid(dir, 30*time.Second, "git", "diff", "-U0", baseRef)

	seen := make(map[string]bool)
	var files []string
	for _, chunk := range []string{out1, out2, out3} {
		for _, line := range strings.Split(chunk, "\n") {
			f := strings.TrimSpace(line)
			if f != "" && !seen[f] {
				seen[f] = true
				files = append(files, f)
			}
		}
	}
	sort.Strings(files)
	return files, diffText, nil
}

var (
	v3StubHsRes = []*regexp.Regexp{
		regexp.MustCompile(`_\s*->\s*"0"`),
		regexp.MustCompile(`_\s*->\s*pure\s*\(\)`),
		regexp.MustCompile(`Left\s+_\s*->\s*pure\s*\(\)`),
		regexp.MustCompile(`error\s+"TODO`),
		regexp.MustCompile(`\bundefined\b`),
	}
	v3VacuousRes = []*regexp.Regexp{
		regexp.MustCompile(`if\s+\[\s*-x\s+\./bin/`),
		regexp.MustCompile(`\[SKIP\]`),
	}
	v3HpcExprRe = regexp.MustCompile(`(\d+)%\s+expressions used`)
)

func enforceV3(pkt *PacketV3, dir, baseRef string, timeout time.Duration) []GateVerdict {
	var out []GateVerdict
	vc := pkt.Verification

	files, diffText, err := getTouched(dir, baseRef)
	if err != nil {
		return []GateVerdict{{Gate: "git-diff", Status: "FAIL", Code: "GIT_ERR", Detail: err.Error()}}
	}

	// 1. GATE_TAMPER_REJECT
	if vc.GateRole == "ImplUnderFrozenGate" && len(vc.FrozenGatePaths) > 0 {
		var viol []string
		for _, f := range files {
			for _, fp := range vc.FrozenGatePaths {
				if strings.HasPrefix(f, fp) || f == strings.TrimSuffix(fp, "/") {
					viol = append(viol, f)
					break
				}
			}
		}
		if len(viol) > 0 {
			out = append(out, GateVerdict{
				Gate: "frozen-gate-tamper", Status: "FAIL", Code: "GATE_TAMPER_REJECT",
				Detail: "ImplUnderFrozenGate modified forbidden path(s): " + strings.Join(viol, ", "),
			})
			return out // Hard stop before running any tampered tests.
		}
		out = append(out, GateVerdict{
			Gate: "frozen-gate-tamper", Status: "PASS",
			Detail: fmt.Sprintf("0 violations across %d touched file(s)", len(files)),
		})
	} else {
		out = append(out, GateVerdict{
			Gate: "frozen-gate-tamper", Status: "PASS",
			Detail: fmt.Sprintf("role=%s (gate authoring permitted)", vc.GateRole),
		})
	}

	// 2. STUB_OR_FABRICATION_REJECT + benchmark provenance check
	if vc.ForbidStubPatterns {
		var findings []string
		benchEdited := false
		for _, f := range files {
			if strings.Contains(f, "BENCHMARKS") && strings.HasSuffix(f, ".md") {
				benchEdited = true
			}
		}
		if benchEdited && len(vc.MeasuredBenchCmd) == 0 && vc.GateRole != "GateAuthor" {
			findings = append(findings, "BENCHMARKS.md edited without measuredBenchCmd in VerificationContract")
		}
		curFile := ""
		for _, line := range strings.Split(diffText, "\n") {
			if strings.HasPrefix(line, "+++ b/") {
				curFile = strings.TrimPrefix(line, "+++ b/")
				continue
			}
			if !strings.HasPrefix(line, "+") || strings.HasPrefix(line, "+++") {
				continue
			}
			added := line[1:]
			if strings.Contains(added, "audit:allow-stub(") {
				continue
			}
			switch filepath.Ext(curFile) {
			case ".hs":
				if !strings.HasPrefix(strings.TrimSpace(added), "--") {
					for _, re := range v3StubHsRes {
						if re.MatchString(added) {
							findings = append(findings, fmt.Sprintf("%s: stub %q", curFile, strings.TrimSpace(added)))
						}
					}
				}
			case ".sh":
				for _, re := range v3VacuousRes {
					if re.MatchString(added) {
						findings = append(findings, fmt.Sprintf("%s: vacuous gate %q", curFile, strings.TrimSpace(added)))
					}
				}
			case ".md":
				if strings.Contains(added, "$(date") || strings.Contains(added, "$(git") {
					findings = append(findings, fmt.Sprintf("%s: unexpanded shell template", curFile))
				}
			}
		}
		// Also scan newly added untracked .hs/.sh/.md files from files (not just git diff -U0)
		diffScanned := make(map[string]bool)
		for _, line := range strings.Split(diffText, "\n") {
			if strings.HasPrefix(line, "+++ b/") {
				diffScanned[strings.TrimPrefix(line, "+++ b/")] = true
			}
		}
		for _, f := range files {
			if diffScanned[f] {
				continue
			}
			full := filepath.Join(dir, f)
			data, err := os.ReadFile(full)
			if err != nil {
				continue
			}
			content := string(data)
			switch filepath.Ext(f) {
			case ".hs":
				for _, line := range strings.Split(content, "\n") {
					trimmed := strings.TrimSpace(line)
					if strings.HasPrefix(trimmed, "--") || strings.Contains(line, "audit:allow-stub(") {
						continue
					}
					for _, re := range v3StubHsRes {
						if re.MatchString(trimmed) {
							findings = append(findings, fmt.Sprintf("%s: stub %q", f, trimmed))
							break
						}
					}
				}
			case ".sh":
				for _, line := range strings.Split(content, "\n") {
					if strings.Contains(line, "audit:allow-stub(") {
						continue
					}
					for _, re := range v3VacuousRes {
						if re.MatchString(line) {
							findings = append(findings, fmt.Sprintf("%s: vacuous gate %q", f, strings.TrimSpace(line)))
							break
						}
					}
				}
			case ".md":
				for _, line := range strings.Split(content, "\n") {
					if strings.Contains(line, "$(date") || strings.Contains(line, "$(git") {
						findings = append(findings, fmt.Sprintf("%s: unexpanded shell template", f))
						break
					}
				}
			}
		}
		if len(findings) > 0 {
			out = append(out, GateVerdict{
				Gate: "anti-stub-and-vacuous", Status: "FAIL", Code: "STUB_OR_FABRICATION_REJECT",
				Detail: strings.Join(findings, "; "),
			})
		} else {
			out = append(out, GateVerdict{Gate: "anti-stub-and-vacuous", Status: "PASS", Detail: "0 stub/vacuous findings"})
		}
	}

	// 3. VACUOUS_GATE_REJECT + RequiredRepoVerify execution
	if strings.TrimSpace(vc.RequiredRepoVerify) == "" {
		out = append(out, GateVerdict{
			Gate: "required-repo-verify", Status: "FAIL", Code: "VACUOUS_GATE_REJECT",
			Detail: "requiredRepoVerify is empty",
		})
	} else {
		fields := strings.Fields(vc.RequiredRepoVerify)
		binPath := fields[0]
		if strings.HasPrefix(binPath, "./") {
			full := filepath.Join(dir, binPath[2:])
			if st, err := os.Stat(full); err != nil || st.Mode()&0111 == 0 {
				out = append(out, GateVerdict{
					Gate: "required-repo-verify", Status: "FAIL", Code: "VACUOUS_GATE_REJECT",
					Detail: fmt.Sprintf("missing or non-executable %s", full),
				})
				goto afterRepoVerify
			}
		}
		var cmdOut string
		var rc int
		if strings.ContainsAny(vc.RequiredRepoVerify, "&|;><") {
			cmdOut, rc, _ = runPgid(dir, timeout, "sh", "-c", vc.RequiredRepoVerify)
		} else {
			cmdOut, rc, _ = runPgid(dir, timeout, fields[0], fields[1:]...)
		}
		if rc != 0 {
			out = append(out, GateVerdict{
				Gate: "required-repo-verify", Status: "FAIL", Code: "REPO_VERIFY_FAIL",
				Detail: fmt.Sprintf("rc=%d: %s", rc, lastLine(cmdOut)),
			})
		} else {
			out = append(out, GateVerdict{
				Gate: "required-repo-verify", Status: "PASS",
				Detail: vc.RequiredRepoVerify + " exited 0",
			})
		}
	}
afterRepoVerify:

	// 4. NEGATIVE_FIXTURE_REJECT (Sosa Adroitness checks)
	for _, nf := range vc.NegativeFixtures {
		if len(nf.Command) == 0 {
			continue
		}
		nfOut, rc, _ := runPgid(dir, 60*time.Second, nf.Command[0], nf.Command[1:]...)
		if rc == 0 {
			out = append(out, GateVerdict{
				Gate: "neg:" + nf.Name, Status: "FAIL", Code: "NEGATIVE_FIXTURE_REJECT",
				Detail: "FALSE ACCEPT (exited 0; must fail)",
			})
			continue
		}
		if nf.ExpectedStderrRegex != "" {
			re, err := regexp.Compile(nf.ExpectedStderrRegex)
			if err != nil || !re.MatchString(nfOut) {
				out = append(out, GateVerdict{
					Gate: "neg:" + nf.Name, Status: "FAIL", Code: "NEGATIVE_FIXTURE_REJECT",
					Detail: fmt.Sprintf("exited %d but output did not match /%s/", rc, nf.ExpectedStderrRegex),
				})
				continue
			}
		}
		out = append(out, GateVerdict{
			Gate: "neg:" + nf.Name, Status: "PASS",
			Detail: fmt.Sprintf("rejected as expected (rc=%d)", rc),
		})
	}

	// 5. HPC_RATCHET_REJECT on touched Haskell modules
	if vc.CoverageGate.Enabled && vc.CoverageGate.MinTouchedExprPct > 0 {
		exempt := make(map[string]bool)
		for _, m := range vc.CoverageGate.ExemptModules {
			exempt[m] = true
		}
		var mods []string
		for _, f := range files {
			if strings.HasPrefix(f, "src/") && strings.HasSuffix(f, ".hs") {
				m := strings.ReplaceAll(strings.TrimSuffix(strings.TrimPrefix(f, "src/"), ".hs"), "/", ".")
				if !exempt[m] {
					mods = append(mods, m)
				}
			}
		}
		if len(mods) == 0 {
			out = append(out, GateVerdict{Gate: "hpc-coverage-ratchet", Status: "PASS", Detail: "no non-exempt touched src/*.hs modules"})
		} else {
			tix, mixDir, err := locateTix(dir)
			if err != nil {
				out = append(out, GateVerdict{Gate: "hpc-coverage-ratchet", Status: "FAIL", Code: "HPC_RATCHET_REJECT", Detail: err.Error()})
			} else {
				var below []string
				for _, m := range mods {
					rep, rc, _ := runPgid(dir, 30*time.Second, "hpc", "report", "--hpcdir="+mixDir, "--include="+m, tix)
					if rc != 0 {
						below = append(below, m+": hpc error")
						continue
					}
					hit := v3HpcExprRe.FindStringSubmatch(rep)
					if len(hit) < 2 {
						below = append(below, m+": unparseable")
						continue
					}
					pct, _ := strconv.Atoi(hit[1])
					if pct < vc.CoverageGate.MinTouchedExprPct {
						below = append(below, fmt.Sprintf("%s=%d%%<%d%%", m, pct, vc.CoverageGate.MinTouchedExprPct))
					}
				}
				if len(below) > 0 {
					out = append(out, GateVerdict{Gate: "hpc-coverage-ratchet", Status: "FAIL", Code: "HPC_RATCHET_REJECT", Detail: strings.Join(below, ", ")})
				} else {
					out = append(out, GateVerdict{Gate: "hpc-coverage-ratchet", Status: "PASS", Detail: fmt.Sprintf("%d module(s) >= %d%%", len(mods), vc.CoverageGate.MinTouchedExprPct)})
				}
			}
		}
	}

	// 6. Sosa Mutation Adroitness Gate (GETTIER_PASS_REJECT)
	if vc.MutationSampleCount > 0 {
		out = append(out, runMutationAdroitness(pkt, dir, files, timeout))
	}

	return out
}

type LineMutant struct {
	RelPath string
	LineIdx int
	OldText string
	NewText string
}

func generateLineMutants(dir string, files []string, maxCount int) []LineMutant {
	var mutants []LineMutant
	for _, rel := range files {
		lower := strings.ToLower(rel)
		if strings.Contains(lower, "test") || strings.Contains(lower, "fixture") || strings.HasSuffix(lower, "_test.go") {
			continue
		}
		full := filepath.Join(dir, rel)
		data, err := os.ReadFile(full)
		if err != nil {
			continue
		}
		lines := strings.Split(string(data), "\n")
		for i, line := range lines {
			trimmed := strings.TrimSpace(line)
			if strings.HasPrefix(trimmed, "//") || strings.HasPrefix(trimmed, "--") || strings.HasPrefix(trimmed, "#") {
				continue
			}
			var mutated string
			if strings.Contains(line, "==") {
				mutated = strings.Replace(line, "==", "/=", 1)
			} else if strings.Contains(line, "/=") {
				mutated = strings.Replace(line, "/=", "==", 1)
			} else if strings.Contains(line, "<=") {
				mutated = strings.Replace(line, "<=", ">", 1)
			} else if strings.Contains(line, ">") && !strings.Contains(line, "->") && !strings.Contains(line, "=>") {
				mutated = strings.Replace(line, ">", "<=", 1)
			} else if strings.Contains(line, "True") {
				mutated = strings.Replace(line, "True", "False", 1)
			} else if strings.Contains(line, "False") {
				mutated = strings.Replace(line, "False", "True", 1)
			} else if strings.Contains(line, "true") {
				mutated = strings.Replace(line, "true", "false", 1)
			} else if strings.Contains(line, "false") {
				mutated = strings.Replace(line, "false", "true", 1)
			} else if strings.Contains(line, "&&") {
				mutated = strings.Replace(line, "&&", "||", 1)
			} else if strings.Contains(line, "||") {
				mutated = strings.Replace(line, "||", "&&", 1)
			} else if strings.Contains(line, "Right ") {
				mutated = strings.Replace(line, "Right ", "Left \"mutant\" -- ", 1)
			}
			if mutated != "" && mutated != line {
				mutants = append(mutants, LineMutant{
					RelPath: rel,
					LineIdx: i,
					OldText: line,
					NewText: mutated,
				})
				if len(mutants) >= maxCount {
					return mutants
				}
			}
		}
	}
	return mutants
}

func runMutationAdroitnessWithMutants(pkt *PacketV3, dir string, mutants []LineMutant, timeout time.Duration) GateVerdict {
	if len(mutants) == 0 {
		return GateVerdict{
			Gate:   "sosa-mutation-adroitness",
			Status: "FAIL",
			Code:   "GETTIER_PASS_REJECT",
			Detail: "0 mutants generated on touched files",
		}
	}

	killed := 0
	total := len(mutants)

	for _, m := range mutants {
		full := filepath.Join(dir, m.RelPath)
		data, err := os.ReadFile(full)
		if err != nil {
			continue
		}
		lines := strings.Split(string(data), "\n")
		if m.LineIdx >= len(lines) {
			continue
		}
		origContent := data
		lines[m.LineIdx] = m.NewText
		if err := os.WriteFile(full, []byte(strings.Join(lines, "\n")), 0644); err != nil {
			continue
		}

		rc := func() int {
			defer os.WriteFile(full, origContent, 0644)
			var r int
			if strings.ContainsAny(pkt.Verification.RequiredRepoVerify, "&|;><") {
				_, r, _ = runPgid(dir, timeout, "sh", "-c", pkt.Verification.RequiredRepoVerify)
			} else {
				fields := strings.Fields(pkt.Verification.RequiredRepoVerify)
				if len(fields) > 0 {
					_, r, _ = runPgid(dir, timeout, fields[0], fields[1:]...)
				}
			}
			return r
		}()

		if rc != 0 {
			killed++
		}
	}

	ratio := float64(killed) / float64(total)
	if ratio < 0.75 {
		return GateVerdict{
			Gate:   "sosa-mutation-adroitness",
			Status: "FAIL",
			Code:   "GETTIER_PASS_REJECT",
			Detail: fmt.Sprintf("kill ratio %.2f (%d/%d) < 0.75 threshold", ratio, killed, total),
		}
	}

	return GateVerdict{
		Gate:   "sosa-mutation-adroitness",
		Status: "PASS",
		Detail: fmt.Sprintf("kill ratio %.2f (%d/%d) >= 0.75 [AdroitEmpirical]", ratio, killed, total),
	}
}

func runMutationAdroitness(pkt *PacketV3, dir string, files []string, timeout time.Duration) GateVerdict {
	mutants := generateLineMutants(dir, files, pkt.Verification.MutationSampleCount)
	return runMutationAdroitnessWithMutants(pkt, dir, mutants, timeout)
}

func locateTix(dir string) (string, string, error) {
	var tixs, mixs []string
	_ = filepath.WalkDir(filepath.Join(dir, "dist-newstyle"), func(p string, d os.DirEntry, err error) error {
		if err != nil {
			return nil
		}
		if d.IsDir() && d.Name() == "mix" {
			mixs = append(mixs, p)
		}
		if !d.IsDir() && strings.HasSuffix(d.Name(), ".tix") {
			tixs = append(tixs, p)
		}
		return nil
	})
	if len(tixs) == 0 || len(mixs) == 0 {
		return "", "", errors.New("no .tix/mix found under dist-newstyle (run cabal v2-test --enable-coverage)")
	}
	return tixs[0], mixs[0], nil
}

func lastLine(s string) string {
	lines := strings.Split(strings.TrimSpace(s), "\n")
	if len(lines) == 0 {
		return ""
	}
	return lines[len(lines)-1]
}