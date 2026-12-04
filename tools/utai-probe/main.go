// tools/utai-probe/main.go
//
// Reusable multi-gateway LLM catalog surveyor and live tool-call smoke prober.
// Zero external dependencies (Go standard library only).
//
// Examples:
//   go run tools/utai-probe/main.go
//   go run tools/utai-probe/main.go -gateways kilo,openrouter,ollama -format table
//   go run tools/utai-probe/main.go -gateways kilo,openrouter -format json -out .utai-catalog.json
//   go run tools/utai-probe/main.go -gateways custom -custom-name omniroute \
//       -custom-base http://127.0.0.1:8080/v1 -custom-key-env OMNIROUTE_API_KEY
package main

import (
	"bytes"
	"context"
	"encoding/json"
	"flag"
	"fmt"
	"io"
	"math"
	"net/http"
	"os"
	"regexp"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

const probeSchemaVersion = "0.1.0"

// ProbeStatus classifies live smoke-test outcomes into routing & lease actions.
type ProbeStatus string

const (
	StatusPassTool        ProbeStatus = "PASS_TOOL"
	StatusPassTextOnly    ProbeStatus = "PASS_TEXT_ONLY"
	StatusCatalogOnly     ProbeStatus = "CATALOG_ONLY"
	StatusFailEmpty200    ProbeStatus = "FAIL_EMPTY_200"
	StatusFailBadToolJSON ProbeStatus = "FAIL_BAD_TOOL_JSON"
	StatusThrottledGW     ProbeStatus = "THROTTLED_GATEWAY"
	StatusThrottledModel  ProbeStatus = "THROTTLED_MODEL"
	StatusQuarantineCred  ProbeStatus = "QUARANTINE_CREDITS"
	StatusQuarantineGone  ProbeStatus = "QUARANTINE_UNAVAILABLE"
	StatusFailTimeout     ProbeStatus = "FAIL_TIMEOUT"
	StatusFailTransport   ProbeStatus = "FAIL_TRANSPORT"
)

type GatewaySpec struct {
	Name        string
	Kind        string // "kilo", "openrouter", "ollama", "custom"
	BaseURL     string // OpenAI-compatible /v1 base
	APIKey      string
	DirectNoPrx bool
	Pace        time.Duration
}

type CatalogModel struct {
	Gateway         string
	ModelID         string
	ContextLength   int
	PromptPrice     float64
	CompletionPrice float64
	PriceKnown      bool
	SupportsTools   bool
	ToolsKnown      bool
	LogsForTraining bool
	IsMetaRouter    bool
}

type ProbeResult struct {
	Gateway         string             `json:"gateway"`
	ModelID         string             `json:"model_id"`
	ThrottleDomain  string             `json:"throttle_domain"`
	ContextLength   int                `json:"context_length"`
	IsFree          bool               `json:"is_free"`
	LogsForTraining bool               `json:"logs_for_training"`
	Status          ProbeStatus        `json:"status"`
	HTTPStatus      int                `json:"http_status,omitempty"`
	LatencyMs       int64              `json:"latency_ms"`
	RetryAfterSec   int                `json:"retry_after_sec,omitempty"`
	ThrottleScope   string             `json:"throttle_scope,omitempty"` // "gateway_account" | "model_pool"
	NichePriors     map[string]float64 `json:"niche_priors"`
	Detail          string             `json:"detail,omitempty"`
}

type GatewaySummary struct {
	Gateway          string `json:"gateway"`
	BaseURL          string `json:"base_url"`
	CatalogDiscov    int    `json:"catalog_discovered"`
	CatalogAdmitted  int    `json:"catalog_admitted"`
	Probed           int    `json:"probed"`
	PassTool         int    `json:"pass_tool"`
	GatewayThrottled bool   `json:"gateway_throttled"`
	Error            string `json:"error,omitempty"`
}

type ProbeReport struct {
	SchemaVersion string           `json:"schema_version"`
	GeneratedAt   string           `json:"generated_at"`
	Gateways      []GatewaySummary `json:"gateways"`
	Results       []ProbeResult    `json:"results"`
	Recommended   []string         `json:"recommended_chain"`
}

type Config struct {
	GatewaysCSV     string
	DirectCSV       string
	CustomName      string
	CustomBase      string
	CustomKeyEnv    string
	KiloBase        string
	OpenRouterBase  string
	OllamaHost      string
	AllowMetered    bool
	IncludeMeta     bool
	SkipProbe       bool
	MinContext      int
	MaxPerGateway   int
	Timeout         time.Duration
	OllamaTimeout   time.Duration
	OpenRouterPace  time.Duration
	DefaultPace     time.Duration
	Format          string
	OutPath         string
	Verbose         bool
}

var (
	reHighPrior   = regexp.MustCompile(`(?i)(nemotron-3-ultra|deepseek-v[34]|deepseek-r1|glm-5|minimax-m[23]|qwen3\.[5-9]|qwen-?3-coder|codestral|particle-1|claude|gemini-3|gemini-4|gpt-5)`)
	reMedPrior    = regexp.MustCompile(`(?i)(nemotron-3\.5|nemotron-3-super|nemotron3|ernie-5|beam-free|gemma-4-31b|gemma-4-26b|qwen2\.5-coder|mistral-large|llama-4|devstral)`)
	reSmallPrior  = regexp.MustCompile(`(?i)(nano|mini|lite|3b|4b|7b|8b|9b|12b|14b|flash-lite)`)
	// reMetaRouter  = regexp.MustCompile(`(?i)(^auto$|^auto/|/auto$|^openrouter/free$|^kilo-auto/|^smart$|^router/)`)
	reMetaRouter = regexp.MustCompile(`(?i)(^auto$|^auto/|/auto$|/auto-|^openrouter/free$|^openrouter/pareto-|^kilo-auto/|^smart$|^router/|/switchyard$)`)
	reTrainingLog = regexp.MustCompile(`(?i)(^nvidia/|:free$)`)
)

func main() {
	cfg := parseFlags()

	specs, err := buildGatewaySpecs(cfg)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[utai-probe] config error: %v\n", err)
		os.Exit(2)
	}
	if len(specs) == 0 {
		fmt.Fprintf(os.Stderr, "[utai-probe] no gateways configured (pass -gateways kilo,openrouter,ollama,custom)\n")
		os.Exit(2)
	}

	var (
		mu        sync.Mutex
		summaries []GatewaySummary
		allRes    []ProbeResult
		wg        sync.WaitGroup
	)

	for _, gw := range specs {
		wg.Add(1)
		go func(spec GatewaySpec) {
			defer wg.Done()
			sum, res := runGateway(cfg, spec)
			mu.Lock()
			summaries = append(summaries, sum)
			allRes = append(allRes, res...)
			mu.Unlock()
		}(gw)
	}
	wg.Wait()

	sort.Slice(summaries, func(i, j int) bool {
		return summaries[i].Gateway < summaries[j].Gateway
	})
	sortResults(allRes)

	report := ProbeReport{
		SchemaVersion: probeSchemaVersion,
		GeneratedAt:   time.Now().UTC().Format(time.RFC3339),
		Gateways:      summaries,
		Results:       allRes,
		Recommended:   buildRecommendedChain(allRes),
	}

	var rendered string
	switch cfg.Format {
	case "table":
		rendered = renderTable(report)
	case "json":
		raw, err := json.MarshalIndent(report, "", "  ")
		if err != nil {
			fmt.Fprintf(os.Stderr, "[utai-probe] json marshal error: %v\n", err)
			os.Exit(2)
		}
		rendered = string(raw) + "\n"
	case "dhall":
		rendered = renderDhall(report)
	default:
		fmt.Fprintf(os.Stderr, "[utai-probe] invalid -format %q (want table, json, or dhall)\n", cfg.Format)
		os.Exit(2)
	}

	if cfg.OutPath != "" {
		if err := os.WriteFile(cfg.OutPath, []byte(rendered), 0o644); err != nil {
			fmt.Fprintf(os.Stderr, "[utai-probe] write %s failed: %v\n", cfg.OutPath, err)
			os.Exit(1)
		}
		fmt.Fprintf(os.Stderr, "[utai-probe] wrote %s report to %s (%d candidates, %d recommended)\n",
			cfg.Format, cfg.OutPath, len(report.Results), len(report.Recommended))
		return
	}
	fmt.Print(rendered)
}

func parseFlags() Config {
	cfg := Config{}
	flag.StringVar(&cfg.GatewaysCSV, "gateways", "kilo,openrouter,ollama", "Comma-separated gateways to survey: kilo,openrouter,ollama,custom")
	flag.StringVar(&cfg.DirectCSV, "direct-gateways", "kilo", "Comma-separated gateways that bypass HTTP_PROXY/HTTPS_PROXY (equivalent to curl --noproxy '*')")
	flag.StringVar(&cfg.KiloBase, "kilo-base", "https://ai-gateway.kilo.ai/api/v1", "Kilo AI Gateway OpenAI-compatible base URL")
	flag.StringVar(&cfg.OpenRouterBase, "openrouter-base", "https://openrouter.ai/api/v1", "OpenRouter OpenAI-compatible base URL")
	flag.StringVar(&cfg.OllamaHost, "ollama-host", envOrDefault("OLLAMA_HOST", "http://127.0.0.1:11434"), "Ollama host URL")
	flag.StringVar(&cfg.CustomName, "custom-name", "custom", "Label for custom OpenAI-compatible gateway")
	flag.StringVar(&cfg.CustomBase, "custom-base", "", "Base URL (ending in /v1) for custom OpenAI-compatible gateway")
	flag.StringVar(&cfg.CustomKeyEnv, "custom-key-env", "", "Environment variable holding API key for custom gateway")
	flag.BoolVar(&cfg.AllowMetered, "allow-metered", false, "Include paid/metered models in addition to $0 free models")
	flag.BoolVar(&cfg.IncludeMeta, "include-meta-routers", false, "Include opaque meta-router aliases (auto/*, openrouter/free, etc.)")
	flag.BoolVar(&cfg.SkipProbe, "skip-probe", false, "Survey and filter catalogs only without sending live tool-call smoke probes")
	flag.IntVar(&cfg.MinContext, "min-context", 64000, "Minimum context window (tokens) required to admit a model (0 disables)")
	flag.IntVar(&cfg.MaxPerGateway, "max-probes-per-gateway", 10, "Maximum top-prior candidates to live-probe per gateway (0 = unlimited)")
	flag.DurationVar(&cfg.Timeout, "timeout", 15*time.Second, "Per-probe HTTP timeout")
	flag.DurationVar(&cfg.OllamaTimeout, "ollama-timeout", 90*time.Second, "Per-probe HTTP timeout for local Ollama models")
	flag.DurationVar(&cfg.OpenRouterPace, "openrouter-pace", 3500*time.Millisecond, "Minimum delay between OpenRouter probe calls (avoids 20 RPM cap)")
	flag.DurationVar(&cfg.DefaultPace, "default-pace", 500*time.Millisecond, "Minimum delay between probe calls on non-OpenRouter gateways")
	flag.StringVar(&cfg.Format, "format", "table", "Output format: table, json, or dhall")
	flag.StringVar(&cfg.OutPath, "out", "", "Optional output file path (defaults to stdout)")
	flag.BoolVar(&cfg.Verbose, "v", false, "Verbose stderr progress logging")
	flag.Parse()
	return cfg
}

func buildGatewaySpecs(cfg Config) ([]GatewaySpec, error) {
	directSet := make(map[string]bool)
	for _, s := range strings.Split(cfg.DirectCSV, ",") {
		t := strings.ToLower(strings.TrimSpace(s))
		if t != "" {
			directSet[t] = true
		}
	}

	var specs []GatewaySpec
	for _, raw := range strings.Split(cfg.GatewaysCSV, ",") {
		g := strings.ToLower(strings.TrimSpace(raw))
		if g == "" {
			continue
		}
		switch g {
		case "kilo":
			specs = append(specs, GatewaySpec{
				Name:        "kilo",
				Kind:        "kilo",
				BaseURL:     strings.TrimRight(cfg.KiloBase, "/"),
				APIKey:      strings.TrimSpace(os.Getenv("KILO_API_KEY")),
				DirectNoPrx: directSet["kilo"],
				Pace:        cfg.DefaultPace,
			})
		case "openrouter":
			specs = append(specs, GatewaySpec{
				Name:        "openrouter",
				Kind:        "openrouter",
				BaseURL:     strings.TrimRight(cfg.OpenRouterBase, "/"),
				APIKey:      strings.TrimSpace(os.Getenv("OPENROUTER_API_KEY")),
				DirectNoPrx: directSet["openrouter"],
				Pace:        cfg.OpenRouterPace,
			})
		case "ollama":
			host := strings.TrimRight(cfg.OllamaHost, "/")
			host = strings.TrimSuffix(host, "/v1")
			specs = append(specs, GatewaySpec{
				Name:        "ollama",
				Kind:        "ollama",
				BaseURL:     host + "/v1",
				DirectNoPrx: true,
				Pace:        100 * time.Millisecond,
			})
		case "custom":
			if strings.TrimSpace(cfg.CustomBase) == "" {
				return nil, fmt.Errorf("gateway 'custom' requested but -custom-base is empty")
			}
			key := ""
			if cfg.CustomKeyEnv != "" {
				key = strings.TrimSpace(os.Getenv(cfg.CustomKeyEnv))
			}
			name := strings.TrimSpace(cfg.CustomName)
			if name == "" {
				name = "custom"
			}
			specs = append(specs, GatewaySpec{
				Name:        name,
				Kind:        "custom",
				BaseURL:     strings.TrimRight(cfg.CustomBase, "/"),
				APIKey:      key,
				DirectNoPrx: directSet[strings.ToLower(name)] || directSet["custom"],
				Pace:        cfg.DefaultPace,
			})
		default:
			return nil, fmt.Errorf("unknown gateway %q (want kilo, openrouter, ollama, custom)", g)
		}
	}
	return specs, nil
}

func makeHTTPClient(timeout time.Duration, directNoProxy bool) *http.Client {
	baseTr, ok := http.DefaultTransport.(*http.Transport)
	var tr *http.Transport
	if ok {
		tr = baseTr.Clone()
	} else {
		tr = &http.Transport{}
	}
	if directNoProxy {
		tr.Proxy = nil
	}
	return &http.Client{
		Timeout:   timeout,
		Transport: tr,
	}
}

func runGateway(cfg Config, spec GatewaySpec) (GatewaySummary, []ProbeResult) {
	sum := GatewaySummary{
		Gateway: spec.Name,
		BaseURL: spec.BaseURL,
	}
	tmo := cfg.Timeout
	if spec.Kind == "ollama" && cfg.OllamaTimeout > 0 {
		tmo = cfg.OllamaTimeout
	}
	client := makeHTTPClient(tmo, spec.DirectNoPrx)

	if cfg.Verbose {
		fmt.Fprintf(os.Stderr, "[%s] surveying catalog at %s ...\n", spec.Name, spec.BaseURL)
	}

	models, err := fetchCatalog(client, spec)
	if err != nil {
		sum.Error = err.Error()
		if cfg.Verbose {
			fmt.Fprintf(os.Stderr, "[%s] catalog error: %v\n", spec.Name, err)
		}
		return sum, nil
	}
	sum.CatalogDiscov = len(models)

	// Static metadata gate (zero tokens).
	admitted := filterCatalog(cfg, spec, models)
	sum.CatalogAdmitted = len(admitted)

	// Rank admitted models by systems-typed cold-start prior so -max-probes-per-gateway
	// probes the strongest coding candidates first.
	sort.Slice(admitted, func(i, j int) bool {
		pi := computePriors(admitted[i].ModelID, admitted[i].ContextLength, admitted[i].IsMetaRouter)["systems-typed"]
		pj := computePriors(admitted[j].ModelID, admitted[j].ContextLength, admitted[j].IsMetaRouter)["systems-typed"]
		if pi != pj {
			return pi > pj
		}
		if admitted[i].ContextLength != admitted[j].ContextLength {
			return admitted[i].ContextLength > admitted[j].ContextLength
		}
		return admitted[i].ModelID < admitted[j].ModelID
	})

	if cfg.MaxPerGateway > 0 && len(admitted) > cfg.MaxPerGateway {
		admitted = admitted[:cfg.MaxPerGateway]
	}

	var results []ProbeResult
	for idx, m := range admitted {
		priors := computePriors(m.ModelID, m.ContextLength, m.IsMetaRouter)
		domain := throttleDomainFor(spec, m)
		isFree := isModelFree(spec, m)

		if cfg.SkipProbe {
			results = append(results, ProbeResult{
				Gateway:         spec.Name,
				ModelID:         m.ModelID,
				ThrottleDomain:  domain,
				ContextLength:   m.ContextLength,
				IsFree:          isFree,
				LogsForTraining: m.LogsForTraining,
				Status:          StatusCatalogOnly,
				NichePriors:     priors,
				Detail:          "catalog-only (-skip-probe)",
			})
			continue
		}

		if spec.Kind == "openrouter" && spec.APIKey == "" {
			results = append(results, ProbeResult{
				Gateway:         spec.Name,
				ModelID:         m.ModelID,
				ThrottleDomain:  domain,
				ContextLength:   m.ContextLength,
				IsFree:          isFree,
				LogsForTraining: m.LogsForTraining,
				Status:          StatusCatalogOnly,
				NichePriors:     priors,
				Detail:          "OPENROUTER_API_KEY unset; skipped live probe",
			})
			continue
		}

		if idx > 0 && spec.Pace > 0 {
			time.Sleep(spec.Pace)
		}

		if cfg.Verbose {
			fmt.Fprintf(os.Stderr, "[%s] probing (%d/%d) %s ...\n", spec.Name, idx+1, len(admitted), m.ModelID)
		}

		res := probeModelToolCall(client, spec, m, priors, domain, isFree)
		sum.Probed++
		if res.Status == StatusPassTool {
			sum.PassTool++
		}
		results = append(results, res)

		// Level-1 gateway throttle: stop hammering this gateway immediately.
		if res.Status == StatusThrottledGW || res.Status == StatusQuarantineCred {
			sum.GatewayThrottled = true
			if cfg.Verbose {
				fmt.Fprintf(os.Stderr, "[%s] level-1 throttle/credit stop (%s); halting remaining probes for this gateway\n", spec.Name, res.Detail)
			}
			break
		}
	}

	return sum, results
}

func fetchCatalog(client *http.Client, spec GatewaySpec) ([]CatalogModel, error) {
	if spec.Kind == "ollama" {
		return fetchOllamaCatalog(client, spec)
	}
	return fetchOpenAICatalog(client, spec)
}

func fetchOllamaCatalog(client *http.Client, spec GatewaySpec) ([]CatalogModel, error) {
	tagsURL := strings.TrimSuffix(spec.BaseURL, "/v1") + "/api/tags"
	req, err := http.NewRequest(http.MethodGet, tagsURL, nil)
	if err != nil {
		return nil, err
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET %s: %w", tagsURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return nil, fmt.Errorf("GET %s: HTTP %d: %s", tagsURL, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var parsed struct {
		Models []struct {
			Name string `json:"name"`
		} `json:"models"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&parsed); err != nil {
		return nil, fmt.Errorf("decode %s: %w", tagsURL, err)
	}

	out := make([]CatalogModel, 0, len(parsed.Models))
	for _, m := range parsed.Models {
		if m.Name == "" {
			continue
		}
		out = append(out, CatalogModel{
			Gateway:         spec.Name,
			ModelID:         m.Name,
			ContextLength:   65536, // Ollama /api/tags omits num_ctx; treat as eligible for probe
			PriceKnown:      true,
			PromptPrice:     0,
			CompletionPrice: 0,
			SupportsTools:   true,
			ToolsKnown:      false,
			LogsForTraining: false,
			IsMetaRouter:    false,
		})
	}
	return out, nil
}

func fetchOpenAICatalog(client *http.Client, spec GatewaySpec) ([]CatalogModel, error) {
	modelsURL := spec.BaseURL + "/models"
	req, err := http.NewRequest(http.MethodGet, modelsURL, nil)
	if err != nil {
		return nil, err
	}
	if spec.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+spec.APIKey)
	}
	resp, err := client.Do(req)
	if err != nil {
		return nil, fmt.Errorf("GET %s: %w", modelsURL, err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		body, _ := io.ReadAll(io.LimitReader(resp.Body, 512))
		return nil, fmt.Errorf("GET %s: HTTP %d: %s", modelsURL, resp.StatusCode, strings.TrimSpace(string(body)))
	}

	var parsed struct {
		Data []struct {
			ID                  string   `json:"id"`
			ContextLength       int      `json:"context_length"`
			MaxContextLength    int      `json:"max_context_length"`
			SupportedParameters []string `json:"supported_parameters"`
			Pricing             *struct {
				Prompt     json.RawMessage `json:"prompt"`
				Completion json.RawMessage `json:"completion"`
			} `json:"pricing"`
		} `json:"data"`
	}
	if err := json.NewDecoder(resp.Body).Decode(&parsed); err != nil {
		return nil, fmt.Errorf("decode %s: %w", modelsURL, err)
	}

	out := make([]CatalogModel, 0, len(parsed.Data))
	for _, d := range parsed.Data {
		if d.ID == "" {
			continue
		}
		ctxLen := d.ContextLength
		if ctxLen == 0 {
			ctxLen = d.MaxContextLength
		}
		pIn, pOut, pKnown := 0.0, 0.0, false
		if d.Pricing != nil {
			inV, okIn := parseFlexFloat(d.Pricing.Prompt)
			outV, okOut := parseFlexFloat(d.Pricing.Completion)
			if okIn && okOut {
				pIn, pOut, pKnown = inV, outV, true
			}
		}
		toolsKnown := len(d.SupportedParameters) > 0
		supportsTools := !toolsKnown
		for _, param := range d.SupportedParameters {
			if param == "tools" || param == "tool_choice" {
				supportsTools = true
				break
			}
		}
		isMeta := reMetaRouter.MatchString(d.ID)
		logsTrain := (spec.Kind == "openrouter" || spec.Kind == "kilo") && (reTrainingLog.MatchString(d.ID) || (pKnown && pIn == 0 && pOut == 0))
		out = append(out, CatalogModel{
			Gateway:         spec.Name,
			ModelID:         d.ID,
			ContextLength:   ctxLen,
			PromptPrice:     pIn,
			CompletionPrice: pOut,
			PriceKnown:      pKnown,
			SupportsTools:   supportsTools,
			ToolsKnown:      toolsKnown,
			LogsForTraining: logsTrain,
			IsMetaRouter:    isMeta,
		})
	}
	return out, nil
}

func filterCatalog(cfg Config, spec GatewaySpec, models []CatalogModel) []CatalogModel {
	var admitted []CatalogModel
	for _, m := range models {
		if m.IsMetaRouter && !cfg.IncludeMeta {
			continue
		}
		if !cfg.AllowMetered && !isModelFree(spec, m) {
			continue
		}
		if cfg.MinContext > 0 && m.ContextLength > 0 && m.ContextLength < cfg.MinContext {
			continue
		}
		if m.ToolsKnown && !m.SupportsTools {
			continue
		}
		// Skip embedding / image / audio-only models.
		low := strings.ToLower(m.ModelID)
		if strings.Contains(low, "embed") || strings.Contains(low, "whisper") ||
			strings.Contains(low, "tts") || strings.Contains(low, "dall-e") ||
			strings.Contains(low, "flux") || strings.Contains(low, "moderation") {
			continue
		}
		if strings.Contains(low, "embed") || strings.Contains(low, "whisper") ||
		   strings.Contains(low, "tts") || strings.Contains(low, "dall-e") ||
		   strings.Contains(low, "flux") || strings.Contains(low, "moderation") ||
		   strings.Contains(low, "bge-") || strings.Contains(low, "minilm") ||
		   strings.Contains(low, "veo") || strings.Contains(low, "seedance") {
			continue
		}
		admitted = append(admitted, m)
	}
	return admitted
}

func isModelFree(spec GatewaySpec, m CatalogModel) bool {
	if spec.Kind == "ollama" {
		return true
	}
	if m.PriceKnown {
		return m.PromptPrice <= 0 && m.CompletionPrice <= 0
	}
	return strings.HasSuffix(strings.ToLower(m.ModelID), ":free") ||
		strings.Contains(strings.ToLower(m.ModelID), "-free")
}

func throttleDomainFor(spec GatewaySpec, m CatalogModel) string {
	switch spec.Kind {
	case "openrouter":
		if isModelFree(spec, m) {
			return "openrouter:free"
		}
		return "openrouter:paid"
	case "kilo":
		if spec.APIKey != "" {
			return "kilo:account"
		}
		return "kilo:ip-anon"
	case "ollama":
		return "ollama:local"
	default:
		return spec.Name + ":default"
	}
}

func probeModelToolCall(
	client *http.Client,
	spec GatewaySpec,
	m CatalogModel,
	priors map[string]float64,
	domain string,
	isFree bool,
) ProbeResult {
	res := ProbeResult{
		Gateway:         spec.Name,
		ModelID:         m.ModelID,
		ThrottleDomain:  domain,
		ContextLength:   m.ContextLength,
		IsFree:          isFree,
		LogsForTraining: m.LogsForTraining,
		NichePriors:     priors,
	}

	payload := map[string]any{
		"model":       m.ModelID,
		"temperature": 0,
		"max_tokens":  128,
		"tool_choice": "auto",
		"messages": []map[string]string{
			{
				"role":    "system",
				"content": "You are a coding assistant. Always invoke the requested tool directly.",
			},
			{
				"role":    "user",
				"content": "Call the read_file tool with path \"README.md\". Do not write prose.",
			},
		},
		"tools": []map[string]any{
			{
				"type": "function",
				"function": map[string]any{
					"name":        "read_file",
					"description": "Read a text file from the workspace.",
					"parameters": map[string]any{
						"type": "object",
						"properties": map[string]any{
							"path": map[string]any{
								"type":        "string",
								"description": "Relative file path",
							},
						},
						"required": []string{"path"},
					},
				},
			},
		},
	}

	bodyBytes, _ := json.Marshal(payload)
	url := spec.BaseURL + "/chat/completions"

	req, err := http.NewRequest(http.MethodPost, url, bytes.NewReader(bodyBytes))
	if err != nil {
		res.Status = StatusFailTransport
		res.Detail = err.Error()
		return res
	}
	req.Header.Set("Content-Type", "application/json")
	if spec.APIKey != "" {
		req.Header.Set("Authorization", "Bearer "+spec.APIKey)
	}
	if spec.Kind == "openrouter" {
		req.Header.Set("HTTP-Referer", "https://github.com/NadiaYvette/sarutahiko")
		req.Header.Set("X-Title", "utai-probe")
	}

	t0 := time.Now()
	resp, err := client.Do(req)
	res.LatencyMs = time.Since(t0).Milliseconds()
	if err != nil {
		if os.IsTimeout(err) || strings.Contains(err.Error(), "context deadline exceeded") ||
			strings.Contains(strings.ToLower(err.Error()), "timeout") {
			res.Status = StatusFailTimeout
		} else {
			res.Status = StatusFailTransport
		}
		res.Detail = truncate(err.Error(), 140)
		return res
	}
	defer resp.Body.Close()

	res.HTTPStatus = resp.StatusCode
	rawResp, _ := io.ReadAll(io.LimitReader(resp.Body, 1<<20))
	retrySec := parseRetrySeconds(resp.Header)
	res.RetryAfterSec = retrySec

	if resp.StatusCode != http.StatusOK {
		classifyHTTPError(&res, spec, resp.StatusCode, resp.Header, string(rawResp))
		return res
	}

	var parsed struct {
		Choices []struct {
			FinishReason string `json:"finish_reason"`
			Message      struct {
				Content          string `json:"content"`
				Reasoning        string `json:"reasoning"`
				ReasoningContent string `json:"reasoning_content"`
				ToolCalls        []struct {
					Function struct {
						Name      string `json:"name"`
						Arguments string `json:"arguments"`
					} `json:"function"`
				} `json:"tool_calls"`
			} `json:"message"`
		} `json:"choices"`
		Error *struct {
			Message string `json:"message"`
		} `json:"error"`
	}

	if err := json.Unmarshal(rawResp, &parsed); err != nil {
		res.Status = StatusFailTransport
		res.Detail = "invalid JSON body: " + truncate(err.Error(), 100)
		return res
	}
	if parsed.Error != nil && parsed.Error.Message != "" {
		classifyHTTPError(&res, spec, 429, resp.Header, parsed.Error.Message)
		return res
	}
	if len(parsed.Choices) == 0 {
		res.Status = StatusFailEmpty200
		res.Detail = "HTTP 200 with 0 choices"
		return res
	}

	msg := parsed.Choices[0].Message
	if len(msg.ToolCalls) > 0 {
		tc := msg.ToolCalls[0]
		if tc.Function.Name != "read_file" {
			res.Status = StatusFailBadToolJSON
			res.Detail = fmt.Sprintf("unexpected tool name %q", tc.Function.Name)
			return res
		}
		var args map[string]any
		if err := json.Unmarshal([]byte(tc.Function.Arguments), &args); err != nil {
			res.Status = StatusFailBadToolJSON
			res.Detail = "malformed tool arguments JSON: " + truncate(tc.Function.Arguments, 80)
			return res
		}
		pathVal, _ := args["path"].(string)
		if strings.TrimSpace(pathVal) == "" {
			res.Status = StatusFailBadToolJSON
			res.Detail = "tool arguments missing non-empty 'path'"
			return res
		}
		res.Status = StatusPassTool
		res.Detail = fmt.Sprintf("read_file(%q)", pathVal)
		return res
	}

	if strings.TrimSpace(msg.Content) != "" {
		res.Status = StatusPassTextOnly
		res.Detail = "no tool_calls; text=" + truncate(msg.Content, 70)
		return res
	}

	// Empty content and zero tool calls: the exact auto/best-coding failure mode.
	res.Status = StatusFailEmpty200
	if strings.TrimSpace(msg.Reasoning) != "" || strings.TrimSpace(msg.ReasoningContent) != "" {
		res.Detail = fmt.Sprintf("empty content/tool_calls (reasoning exhausted max_tokens; finish=%s)", parsed.Choices[0].FinishReason)
	} else {
		res.Detail = fmt.Sprintf("empty content and no tool_calls (finish=%s)", parsed.Choices[0].FinishReason)
	}
	return res
}

func classifyHTTPError(res *ProbeResult, spec GatewaySpec, code int, hdr http.Header, body string) {
	low := strings.ToLower(body)
	switch code {
	case 402:
		if strings.Contains(low, "paid model") ||
			strings.Contains(low, "switch to a free") ||
			strings.Contains(low, "never purchased credits") {
			res.Status = StatusQuarantineGone
			res.ThrottleScope = "model_pool"
			res.Detail = fmt.Sprintf("HTTP %d unavailable/restricted: %s", code, truncate(body, 110))
		} else {
			res.Status = StatusQuarantineCred
			res.ThrottleScope = "gateway_account"
			res.Detail = "HTTP 402 credits/budget exhausted: " + truncate(body, 110)
		}
	case 401, 403, 404:
		res.Status = StatusQuarantineGone
		res.ThrottleScope = "model_pool"
		res.Detail = fmt.Sprintf("HTTP %d unavailable/restricted: %s", code, truncate(body, 110))
	case 429:
		rem := strings.TrimSpace(hdr.Get("X-RateLimit-Remaining"))
		hasReset := strings.TrimSpace(hdr.Get("X-RateLimit-Reset")) != ""
		hasRetry := strings.TrimSpace(hdr.Get("Retry-After")) != ""
		isORAccount := strings.Contains(low, "free-models-per-min") ||
			strings.Contains(low, "free-models-per-day") ||
			strings.Contains(low, "openrouter_free_tier") ||
			(spec.Kind == "openrouter" && rem == "0" && hasReset)
		isUpstream := strings.Contains(low, "temporarily rate-limited upstream") ||
			strings.Contains(low, "upstream") ||
			strings.Contains(low, "provider returned error")
		isKiloAccount := spec.Kind == "kilo" && !isUpstream && (hasRetry || rem == "0")

		if isORAccount || isKiloAccount {
			res.Status = StatusThrottledGW
			res.ThrottleScope = "gateway_account"
		} else {
			res.Status = StatusThrottledModel
			res.ThrottleScope = "model_pool"
		}
		res.Detail = fmt.Sprintf("HTTP 429 (%s): %s", res.ThrottleScope, truncate(body, 110))
	case 503, 529:
		res.Status = StatusThrottledModel
		res.ThrottleScope = "model_pool"
		res.Detail = fmt.Sprintf("HTTP %d upstream overloaded: %s", code, truncate(body, 110))
	default:
		res.Status = StatusFailTransport
		res.Detail = fmt.Sprintf("HTTP %d: %s", code, truncate(body, 110))
	}
}

func parseRetrySeconds(hdr http.Header) int {
	if ra := strings.TrimSpace(hdr.Get("Retry-After")); ra != "" {
		if sec, err := strconv.Atoi(ra); err == nil && sec > 0 {
			return sec
		}
		if t, err := http.ParseTime(ra); err == nil {
			d := int(math.Ceil(time.Until(t).Seconds()))
			if d > 0 {
				return d
			}
		}
	}
	if rst := strings.TrimSpace(hdr.Get("X-RateLimit-Reset")); rst != "" {
		if v, err := strconv.ParseInt(rst, 10, 64); err == nil && v > 0 {
			if v > 1_000_000_000_000 { // milliseconds epoch
				v = v / 1000
			}
			d := int(v - time.Now().Unix())
			if d > 0 {
				return d
			}
		}
	}
	return 0
}

func computePriors(modelID string, contextLen int, isMeta bool) map[string]float64 {
	if isMeta {
		return map[string]float64{
			"systems-typed":    0.05,
			"tooling-plumbing": 0.05,
			"docs-triage":      0.05,
		}
	}
	sys, tool, docs := 0.50, 0.55, 0.60
	switch {
	case reHighPrior.MatchString(modelID):
		sys, tool, docs = 0.72, 0.74, 0.72
	case reMedPrior.MatchString(modelID):
		sys, tool, docs = 0.60, 0.66, 0.68
	case reSmallPrior.MatchString(modelID):
		sys, tool, docs = 0.35, 0.52, 0.58
	}
	if contextLen >= 200000 {
		docs = math.Min(0.85, docs+0.05)
	}
	return map[string]float64{
		"systems-typed":    round2(sys),
		"tooling-plumbing": round2(tool),
		"docs-triage":      round2(docs),
	}
}

func sortResults(res []ProbeResult) {
	rank := func(s ProbeStatus) int {
		switch s {
		case StatusPassTool:
			return 0
		case StatusCatalogOnly:
			return 1
		case StatusPassTextOnly:
			return 2
		case StatusThrottledModel:
			return 3
		case StatusThrottledGW:
			return 4
		case StatusFailEmpty200, StatusFailBadToolJSON:
			return 5
		case StatusFailTimeout, StatusFailTransport:
			return 6
		default:
			return 7
		}
	}
	sort.Slice(res, func(i, j int) bool {
		ri, rj := rank(res[i].Status), rank(res[j].Status)
		if ri != rj {
			return ri < rj
		}
		pi, pj := res[i].NichePriors["systems-typed"], res[j].NichePriors["systems-typed"]
		if pi != pj {
			return pi > pj
		}
		if res[i].LatencyMs != res[j].LatencyMs {
			return res[i].LatencyMs < res[j].LatencyMs
		}
		if res[i].Gateway != res[j].Gateway {
			return res[i].Gateway < res[j].Gateway
		}
		return res[i].ModelID < res[j].ModelID
	})
}

// buildRecommendedChain partitions PASS_TOOL winners into primary (systems-typed >= 0.50)
// and fallback (< 0.50), interleaving domains within primary first and appending
// fallback at the very end.
func buildRecommendedChain(res []ProbeResult) []string {
	interleave := func(items []ProbeResult) []string {
		byDomain := make(map[string][]ProbeResult)
		var domains []string
		for _, r := range items {
			if _, seen := byDomain[r.ThrottleDomain]; !seen {
				domains = append(domains, r.ThrottleDomain)
			}
			byDomain[r.ThrottleDomain] = append(byDomain[r.ThrottleDomain], r)
		}
		sort.Strings(domains)
		var out []string
		for round := 0; ; round++ {
			added := false
			for _, d := range domains {
				list := byDomain[d]
				if round < len(list) {
					out = append(out, fmt.Sprintf("%s:%s", list[round].Gateway, list[round].ModelID))
					added = true
				}
			}
			if !added {
				break
			}
		}
		return out
	}

	var primary, fallback []ProbeResult
	for _, r := range res {
		if r.Status != StatusPassTool {
			continue
		}
		if r.NichePriors["systems-typed"] >= 0.50 {
			primary = append(primary, r)
		} else {
			fallback = append(fallback, r)
		}
	}
	return append(interleave(primary), interleave(fallback)...)
}

func renderTable(rep ProbeReport) string {
	var b strings.Builder
	fmt.Fprintf(&b, "=== utai-probe report (%s) ===\n\n", rep.GeneratedAt)
	fmt.Fprintf(&b, "GATEWAYS\n")
	fmt.Fprintf(&b, "  %-12s %-8s %-8s %-8s %-9s %s\n", "GATEWAY", "DISCOV", "ADMIT", "PROBED", "PASS_TOOL", "NOTE")
	for _, g := range rep.Gateways {
		note := "ok"
		if g.Error != "" {
			note = "ERR: " + truncate(g.Error, 60)
		} else if g.GatewayThrottled {
			note = "LEVEL-1 THROTTLED (stopped early)"
		}
		fmt.Fprintf(&b, "  %-12s %-8d %-8d %-8d %-9d %s\n",
			g.Gateway, g.CatalogDiscov, g.CatalogAdmitted, g.Probed, g.PassTool, note)
	}

	fmt.Fprintf(&b, "\nCANDIDATES (%d)\n", len(rep.Results))
	fmt.Fprintf(&b, "  %-11s %-40s %-18s %-7s %-6s %s\n",
		"GATEWAY", "MODEL", "STATUS", "MS", "SYS0", "DETAIL")
	for _, r := range rep.Results {
		fmt.Fprintf(&b, "  %-11s %-40s %-18s %-7d %-6.2f %s\n",
			truncate(r.Gateway, 11),
			truncate(r.ModelID, 40),
			string(r.Status),
			r.LatencyMs,
			r.NichePriors["systems-typed"],
			truncate(r.Detail, 56))
	}

	fmt.Fprintf(&b, "\nRECOMMENDED HETEROGENEOUS FALLBACK CHAIN (PASS_TOOL)\n")
	if len(rep.Recommended) == 0 {
		fmt.Fprintf(&b, "  (none passed live tool-call probe; check API keys / connectivity or try -v)\n")
	} else {
		for i, entry := range rep.Recommended {
			fmt.Fprintf(&b, "  %d. %s\n", i+1, entry)
		}
	}
	return b.String()
}

func renderDhall(rep ProbeReport) string {
	var b strings.Builder
	fmt.Fprintf(&b, "-- Generated by utai-probe %s at %s\n", rep.SchemaVersion, rep.GeneratedAt)
	fmt.Fprintf(&b, "let Candidate =\n")
	fmt.Fprintf(&b, "      { gateway : Text\n")
	fmt.Fprintf(&b, "      , modelId : Text\n")
	fmt.Fprintf(&b, "      , throttleDomain : Text\n")
	fmt.Fprintf(&b, "      , contextLength : Natural\n")
	fmt.Fprintf(&b, "      , isFree : Bool\n")
	fmt.Fprintf(&b, "      , logsForTraining : Bool\n")
	fmt.Fprintf(&b, "      , status : Text\n")
	fmt.Fprintf(&b, "      , latencyMs : Natural\n")
	fmt.Fprintf(&b, "      , priorSystemsTyped : Double\n")
	fmt.Fprintf(&b, "      , priorToolingPlumbing : Double\n")
	fmt.Fprintf(&b, "      , priorDocsTriage : Double\n")
	fmt.Fprintf(&b, "      }\n\n")
	fmt.Fprintf(&b, "in  { schemaVersion = \"%s\"\n", dhallEscape(rep.SchemaVersion))
	fmt.Fprintf(&b, "    , generatedAt = \"%s\"\n", dhallEscape(rep.GeneratedAt))
	fmt.Fprintf(&b, "    , candidates =\n")
	if len(rep.Results) == 0 {
		fmt.Fprintf(&b, "        [] : List Candidate\n")
	} else {
		for i, r := range rep.Results {
			prefix := "        [ "
			if i > 0 {
				prefix = "        , "
			}
			ctxLen := r.ContextLength
			if ctxLen < 0 {
				ctxLen = 0
			}
			lat := r.LatencyMs
			if lat < 0 {
				lat = 0
			}
			fmt.Fprintf(&b, "%s{ gateway = \"%s\", modelId = \"%s\", throttleDomain = \"%s\", contextLength = %d, isFree = %t, logsForTraining = %t, status = \"%s\", latencyMs = %d, priorSystemsTyped = %.2f, priorToolingPlumbing = %.2f, priorDocsTriage = %.2f }\n",
				prefix,
				dhallEscape(r.Gateway),
				dhallEscape(r.ModelID),
				dhallEscape(r.ThrottleDomain),
				ctxLen,
				r.IsFree,
				r.LogsForTraining,
				dhallEscape(string(r.Status)),
				lat,
				r.NichePriors["systems-typed"],
				r.NichePriors["tooling-plumbing"],
				r.NichePriors["docs-triage"],
			)
		}
		fmt.Fprintf(&b, "        ]\n")
	}
	fmt.Fprintf(&b, "    }\n")
	return b.String()
}

func parseFlexFloat(raw json.RawMessage) (float64, bool) {
	s := strings.TrimSpace(string(raw))
	if s == "" || s == "null" {
		return 0, false
	}
	if len(s) >= 2 && s[0] == '"' && s[len(s)-1] == '"' {
		unq, err := strconv.Unquote(s)
		if err != nil {
			return 0, false
		}
		s = strings.TrimSpace(unq)
	}
	v, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return 0, false
	}
	return v, true
}

func dhallEscape(s string) string {
	r := strings.NewReplacer("\\", "\\\\", "\"", "\\\"", "${", "\\${", "\n", "\\n", "\r", "")
	return r.Replace(s)
}

func envOrDefault(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

func round2(v float64) float64 {
	return math.Round(v*100) / 100
}

func truncate(s string, maxLen int) string {
	s = strings.Join(strings.Fields(s), " ")
	if len(s) <= maxLen {
		return s
	}
	if maxLen <= 3 {
		return s[:maxLen]
	}
	return s[:maxLen-3] + "..."
}

// Keep context import available for future per-gateway cancel extensions.
var _ = context.Background
