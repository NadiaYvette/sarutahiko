// nadiverse-resource-gov: Linux PSI, Memory & IRQ-Aware Resource Governor
//
// Samples /proc/pressure/memory, /proc/meminfo, /proc/vmstat (pswpout), and
// /proc/interrupts deltas to emit recommended MPL, TMPDIR, and CPU affinity
// masks for throughput vs interactive compilation workloads.
package main

import (
	"bufio"
	"encoding/json"
	"flag"
	"fmt"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"time"
)

type GovReport struct {
	Mode           string     `json:"mode"`
	Timestamp      string     `json:"timestamp"`
	MPL            int        `json:"mpl"`
	PauseSpawning  bool       `json:"pauseSpawning"`
	PauseReason    string     `json:"pauseReason,omitempty"`
	MemTotalKb     int64      `json:"memTotalKb"`
	MemAvailableKb int64      `json:"memAvailableKb"`
	Pswpout        int64      `json:"pswpout"`
	PswpoutDelta   int64      `json:"pswpoutDelta"`
	PsiSomeAvg10   float64    `json:"psiSomeAvg10"`
	PsiFullAvg10   float64    `json:"psiFullAvg10"`
	AllowedCPUs    string     `json:"allowedCpus"`
	TasksetList    string     `json:"tasksetList"`
	RecommendedTmp string     `json:"recommendedTmpdir"`
	MemorySwapMax  string     `json:"memorySwapMax"`
	RankedCPUs     []CpuDelta `json:"rankedCpus"`
}

type CpuDelta struct {
	CPU      int   `json:"cpu"`
	IrqDelta int64 `json:"irqDelta"`
}

func readPsiMemory() (someAvg10 float64, fullAvg10 float64, err error) {
	data, err := os.ReadFile("/proc/pressure/memory")
	if err != nil {
		return 0, 0, err
	}
	lines := strings.Split(string(data), "\n")
	reSome := regexp.MustCompile(`some\s+avg10=([0-9.]+)`)
	reFull := regexp.MustCompile(`full\s+avg10=([0-9.]+)`)
	for _, l := range lines {
		if m := reSome.FindStringSubmatch(l); len(m) > 1 {
			someAvg10, _ = strconv.ParseFloat(m[1], 64)
		}
		if m := reFull.FindStringSubmatch(l); len(m) > 1 {
			fullAvg10, _ = strconv.ParseFloat(m[1], 64)
		}
	}
	return someAvg10, fullAvg10, nil
}

func readMemInfo() (totalKb, availKb int64, err error) {
	f, err := os.Open("/proc/meminfo")
	if err != nil {
		return 0, 0, err
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		line := scanner.Text()
		fields := strings.Fields(line)
		if len(fields) >= 2 {
			if fields[0] == "MemTotal:" {
				totalKb, _ = strconv.ParseInt(fields[1], 10, 64)
			} else if fields[0] == "MemAvailable:" {
				availKb, _ = strconv.ParseInt(fields[1], 10, 64)
			}
		}
	}
	return totalKb, availKb, scanner.Err()
}

func readPswpout() (int64, error) {
	f, err := os.Open("/proc/vmstat")
	if err != nil {
		return 0, err
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) >= 2 && fields[0] == "pswpout" {
			v, err := strconv.ParseInt(fields[1], 10, 64)
			return v, err
		}
	}
	return 0, nil
}

func parseInterrupts() (map[int]int64, error) {
	f, err := os.Open("/proc/interrupts")
	if err != nil {
		return nil, err
	}
	defer f.Close()

	scanner := bufio.NewScanner(f)
	if !scanner.Scan() {
		return nil, fmt.Errorf("empty /proc/interrupts")
	}

	headerFields := strings.Fields(scanner.Text())
	cpuCount := len(headerFields)
	counts := make(map[int]int64, cpuCount)

	for scanner.Scan() {
		fields := strings.Fields(scanner.Text())
		if len(fields) < 2 {
			continue
		}
		for i := 0; i < cpuCount && i+1 < len(fields); i++ {
			c, err := strconv.ParseInt(fields[i+1], 10, 64)
			if err == nil {
				counts[i] += c
			}
		}
	}
	return counts, scanner.Err()
}

func formatCpuList(cpus []int) string {
	if len(cpus) == 0 {
		return ""
	}
	sort.Ints(cpus)
	var parts []string
	start := cpus[0]
	prev := cpus[0]

	for i := 1; i < len(cpus); i++ {
		cur := cpus[i]
		if cur == prev+1 {
			prev = cur
		} else {
			if start == prev {
				parts = append(parts, strconv.Itoa(start))
			} else {
				parts = append(parts, fmt.Sprintf("%d-%d", start, prev))
			}
			start = cur
			prev = cur
		}
	}
	if start == prev {
		parts = append(parts, strconv.Itoa(start))
	} else {
		parts = append(parts, fmt.Sprintf("%d-%d", start, prev))
	}
	return strings.Join(parts, ",")
}

func main() {
	mode := flag.String("mode", "throughput", "Target operating mode: 'throughput' (batch build) or 'interactive' (desktop responsiveness)")
	window := flag.Duration("window", 250*time.Millisecond, "Sampling window duration for IRQ deltas")
	psiThreshold := flag.Float64("psi-threshold", 5.0, "PSI some avg10 threshold to trigger spawn pause")
	jsonFlag := flag.Bool("json", false, "Output results as formatted JSON")
	flag.Parse()

	// 1. Initial snapshot of interrupts and swap-out counters
	irq0, err := parseInterrupts()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Warning: failed to read /proc/interrupts: %v\n", err)
	}
	pswpoutStart, _ := readPswpout()

	time.Sleep(*window)

	// 2. Second snapshot of interrupts and swap-out counters
	irq1, err := parseInterrupts()
	if err != nil && irq0 != nil {
		irq1 = irq0
	}
	pswpoutEnd, _ := readPswpout()
	pswpoutDelta := pswpoutEnd - pswpoutStart
	if pswpoutDelta < 0 {
		pswpoutDelta = 0
	}

	// 3. Compute IRQ deltas per CPU
	var ranked []CpuDelta
	for cpu, count0 := range irq0 {
		count1 := irq1[cpu]
		delta := count1 - count0
		if delta < 0 {
			delta = 0
		}
		ranked = append(ranked, CpuDelta{CPU: cpu, IrqDelta: delta})
	}
	// Sort by delta ascending (quietest first)
	sort.Slice(ranked, func(i, j int) bool {
		if ranked[i].IrqDelta == ranked[j].IrqDelta {
			return ranked[i].CPU < ranked[j].CPU
		}
		return ranked[i].IrqDelta < ranked[j].IrqDelta
	})

	// 4. Memory and PSI metrics
	some10, full10, _ := readPsiMemory()
	totalKb, availKb, _ := readMemInfo()

	pause := false
	var pauseReasons []string
	if some10 > *psiThreshold {
		pause = true
		pauseReasons = append(pauseReasons, fmt.Sprintf("PSI memory pressure high (some avg10 = %.2f > %.2f)", some10, *psiThreshold))
	}
	if full10 > 1.0 {
		pause = true
		pauseReasons = append(pauseReasons, fmt.Sprintf("PSI memory full pressure high (full avg10 = %.2f > 1.0)", full10))
	}
	if availKb < 8*1024*1024 {
		pause = true
		pauseReasons = append(pauseReasons, fmt.Sprintf("available memory low (%d MiB < 8192 MiB)", availKb/1024))
	}
	if pswpoutDelta > 0 {
		pause = true
		pauseReasons = append(pauseReasons, fmt.Sprintf("swap-out activity detected (pswpout delta = %d)", pswpoutDelta))
	}
	pauseReason := strings.Join(pauseReasons, "; ")

	// Calculate MPL (Max Parallelism Level)
	// Base on available memory (e.g., 3.5GB per concurrent compiler worker) and total cores
	totalCpus := len(ranked)
	if totalCpus == 0 {
		totalCpus = 1
	}
	memPerWorkerKb := int64(3500 * 1024) // 3.5 GB
	memWorkers := int(availKb / memPerWorkerKb)
	if memWorkers < 1 {
		memWorkers = 1
	}

	mpl := totalCpus
	if memWorkers < mpl {
		mpl = memWorkers
	}
	if mpl > totalCpus {
		mpl = totalCpus
	}

	var allowedList []int
	if *mode == "interactive" {
		// In interactive mode, reserve the quietest 2 cores for desktop/interactive tasks,
		// giving the rest to background compilation.
		if len(ranked) > 2 {
			for i := 2; i < len(ranked); i++ {
				allowedList = append(allowedList, ranked[i].CPU)
			}
			if mpl > len(allowedList) {
				mpl = len(allowedList)
			}
		} else {
			for _, r := range ranked {
				allowedList = append(allowedList, r.CPU)
			}
		}
	} else {
		// In throughput mode, allocate all cores, prioritizing quietest cores if capped
		if mpl < len(ranked) {
			for i := 0; i < mpl; i++ {
				allowedList = append(allowedList, ranked[i].CPU)
			}
		} else {
			for _, r := range ranked {
				allowedList = append(allowedList, r.CPU)
			}
		}
	}

	allowedFormatted := formatCpuList(allowedList)

	// Recommended tmpdir off tmpfs to avoid eating RAM
	recommendedTmp := "/var/tmp/nadiverse-build"
	_ = os.MkdirAll(recommendedTmp, 0755)

	report := GovReport{
		Mode:           *mode,
		Timestamp:      time.Now().UTC().Format(time.RFC3339),
		MPL:            mpl,
		PauseSpawning:  pause,
		PauseReason:    pauseReason,
		MemTotalKb:     totalKb,
		MemAvailableKb: availKb,
		Pswpout:        pswpoutEnd,
		PswpoutDelta:   pswpoutDelta,
		PsiSomeAvg10:   some10,
		PsiFullAvg10:   full10,
		AllowedCPUs:    allowedFormatted,
		TasksetList:    allowedFormatted,
		RecommendedTmp: filepath.Clean(recommendedTmp),
		MemorySwapMax:  "0",
		RankedCPUs:     ranked,
	}

	if *jsonFlag {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		if err := enc.Encode(report); err != nil {
			fmt.Fprintf(os.Stderr, "Error encoding JSON: %v\n", err)
			os.Exit(1)
		}
	} else {
		fmt.Printf("Nadiverse Resource Governor Report (%s)\n", report.Timestamp)
		fmt.Printf("====================================================\n")
		fmt.Printf("Target Mode:          %s\n", report.Mode)
		fmt.Printf("Recommended MPL:      %d\n", report.MPL)
		fmt.Printf("Pause Spawning:       %v (%s)\n", report.PauseSpawning, report.PauseReason)
		fmt.Printf("Available Memory:     %.2f GB (Total: %.2f GB)\n", float64(report.MemAvailableKb)/1048576.0, float64(report.MemTotalKb)/1048576.0)
		fmt.Printf("Swap Out Count:       %d\n", report.Pswpout)
		fmt.Printf("PSI Mem (avg10):      some=%.2f full=%.2f\n", report.PsiSomeAvg10, report.PsiFullAvg10)
		fmt.Printf("Allowed CPU List:     %s\n", report.AllowedCPUs)
		fmt.Printf("Recommended TMPDIR:   %s\n", report.RecommendedTmp)
		fmt.Printf("MemorySwapMax Slice:  %s\n", report.MemorySwapMax)
		fmt.Printf("====================================================\n")
	}
}
