// nadiverse-bibcheck: Verify BibTeX citations against live CrossRef, DBLP,
// arXiv, and OpenAlex APIs to catch hallucinated or mashed-up references.
package main

import (
	"encoding/json"
	"encoding/xml"
	"flag"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"regexp"
	"strings"
	"time"
	"unicode"
)

type BibEntry struct {
	Type   string
	Key    string
	Title  string
	Author string
	Year   string
	DOI    string
	EPrint string
	Venue  string
}

type CheckResult struct {
	Key        string  `json:"key"`
	Status     string  `json:"status"` // VERIFIED, MISMATCH, UNVERIFIED
	Source     string  `json:"source"`
	TitleSim   float64 `json:"title_similarity"`
	FoundTitle string  `json:"found_title,omitempty"`
	FoundYear  string  `json:"found_year,omitempty"`
	FoundAuth  string  `json:"found_authors,omitempty"`
	Notes      string  `json:"notes,omitempty"`
}

func main() {
	bibPath := flag.String("bib", "REFERENCES.bib", "Path to BibTeX file to verify")
	mailto := flag.String("mailto", "nadia.yvette.chambers@ik.me", "Contact email for CrossRef/OpenAlex polite pool")
	minSim := flag.Float64("min-sim", 0.72, "Minimum token Jaccard title similarity to pass")
	jsonOut := flag.Bool("json", false, "Emit machine-readable JSON report")
	delayMs := flag.Int("delay-ms", 250, "Polite delay between external HTTP requests (ms)")
	flag.Parse()

	raw, err := os.ReadFile(*bibPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "[nadiverse-bibcheck] error reading %s: %v\n", *bibPath, err)
		os.Exit(2)
	}
	entries := parseBibTeX(string(raw))
	if len(entries) == 0 {
		fmt.Fprintf(os.Stderr, "[nadiverse-bibcheck] no BibTeX entries found in %s\n", *bibPath)
		os.Exit(2)
	}

	client := &http.Client{Timeout: 15 * time.Second}
	ua := fmt.Sprintf("nadiverse-bibcheck/0.1 (mailto:%s)", *mailto)

	var results []CheckResult
	failures := 0
	for i, e := range entries {
		if i > 0 && *delayMs > 0 {
			time.Sleep(time.Duration(*delayMs) * time.Millisecond)
		}
		res := verifyEntry(client, ua, e, *minSim)
		results = append(results, res)
		if res.Status != "VERIFIED" {
			failures++
		}
		if !*jsonOut {
			fmt.Printf("%-10s %-28s [%-9s sim=%.2f] %s\n", res.Status, res.Key, res.Source, res.TitleSim, res.Notes)
		}
	}

	if *jsonOut {
		enc := json.NewEncoder(os.Stdout)
		enc.SetIndent("", "  ")
		_ = enc.Encode(results)
	} else {
		fmt.Printf("\nSummary: %d/%d verified, %d flagged.\n", len(results)-failures, len(results), failures)
	}
	if failures > 0 {
		os.Exit(1)
	}
}

// --- Lightweight BibTeX parser ---

var entryHeadRe = regexp.MustCompile(`(?m)^@([A-Za-z]+)\s*\{\s*([^,\s]+)\s*,`)
var fieldRe = regexp.MustCompile(`(?is)\b([A-Za-z0-9_-]+)\s*=\s*(\{(?:[^{}]|\{[^{}]*\})*\}|"[^"]*"|[0-9]+)`)

func parseBibTeX(src string) []BibEntry {
	locs := entryHeadRe.FindAllStringSubmatchIndex(src, -1)
	var out []BibEntry
	for i, loc := range locs {
		start := loc[0]
		end := len(src)
		if i+1 < len(locs) {
			end = locs[i+1][0]
		}
		block := src[start:end]
		e := BibEntry{
			Type: strings.ToLower(src[loc[2]:loc[3]]),
			Key:  strings.TrimSpace(src[loc[4]:loc[5]]),
		}
		if e.Type == "comment" || e.Type == "preamble" || e.Type == "string" {
			continue
		}
		for _, m := range fieldRe.FindAllStringSubmatch(block, -1) {
			k := strings.ToLower(strings.TrimSpace(m[1]))
			v := cleanBibVal(m[2])
			switch k {
			case "title":
				e.Title = v
			case "author":
				e.Author = v
			case "year":
				e.Year = v
			case "doi":
				e.DOI = strings.TrimPrefix(strings.TrimPrefix(v, "https://doi.org/"), "http://dx.doi.org/")
			case "eprint", "arxiv":
				e.EPrint = v
			case "journal", "booktitle":
				e.Venue = v
			}
		}
		out = append(out, e)
	}
	return out
}

func cleanBibVal(s string) string {
	s = strings.TrimSpace(s)
	if (strings.HasPrefix(s, "{") && strings.HasSuffix(s, "}")) ||
		(strings.HasPrefix(s, "\"") && strings.HasSuffix(s, "\"")) {
		s = s[1 : len(s)-1]
	}
	s = strings.ReplaceAll(s, "{", "")
	s = strings.ReplaceAll(s, "}", "")
	return strings.Join(strings.Fields(s), " ")
}

func tokenize(s string) map[string]bool {
	m := make(map[string]bool)
	var b strings.Builder
	for _, r := range strings.ToLower(s) {
		if unicode.IsLetter(r) || unicode.IsDigit(r) {
			b.WriteRune(r)
		} else if b.Len() > 0 {
			w := b.String()
			if len(w) >= 2 {
				m[w] = true
			}
			b.Reset()
		}
	}
	if b.Len() >= 2 {
		m[b.String()] = true
	}
	return m
}

func jaccard(a, b string) float64 {
	ta, tb := tokenize(a), tokenize(b)
	if len(ta) == 0 || len(tb) == 0 {
		return 0
	}
	inter := 0
	for k := range ta {
		if tb[k] {
			inter++
		}
	}
	union := len(ta) + len(tb) - inter
	return float64(inter) / float64(union)
}

func firstSurname(authorField string) string {
	if authorField == "" {
		return ""
	}
	first := strings.Split(authorField, " and ")[0]
	first = strings.TrimSpace(first)
	if idx := strings.Index(first, ","); idx != -1 {
		return strings.ToLower(strings.TrimSpace(first[:idx]))
	}
	parts := strings.Fields(first)
	if len(parts) == 0 {
		return ""
	}
	return strings.ToLower(parts[len(parts)-1])
}

func httpGet(client *http.Client, ua, rawURL string) ([]byte, error) {
	req, err := http.NewRequest("GET", rawURL, nil)
	if err != nil {
		return nil, err
	}
	req.Header.Set("User-Agent", ua)
	resp, err := client.Do(req)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return io.ReadAll(resp.Body)
}

func verifyEntry(client *http.Client, ua string, e BibEntry, minSim float64) CheckResult {
	// 1. Direct DOI lookup via CrossRef (highest precision).
	if e.DOI != "" {
		if r, ok := checkCrossRefDOI(client, ua, e, minSim); ok {
			return r
		}
	}
	// 2. Direct arXiv ID lookup.
	if e.EPrint != "" {
		if r, ok := checkArxiv(client, ua, e, minSim); ok {
			return r
		}
	}
	// 3. DBLP title+author search (strongest for CS venues).
	if r, ok := checkDBLP(client, ua, e, minSim); ok && r.Status == "VERIFIED" {
		return r
	}
	// 4. CrossRef bibliographic search.
	if r, ok := checkCrossRefQuery(client, ua, e, minSim); ok && r.Status == "VERIFIED" {
		return r
	}
	// 5. OpenAlex broad fallback.
	if r, ok := checkOpenAlex(client, ua, e, minSim); ok {
		return r
	}
	return CheckResult{Key: e.Key, Status: "UNVERIFIED", Source: "none", Notes: "no matching record found in CrossRef/DBLP/arXiv/OpenAlex"}
}

func evaluateCandidate(e BibEntry, source, foundTitle, foundAuth, foundYear string, minSim float64) CheckResult {
	sim := jaccard(e.Title, foundTitle)
	surname := firstSurname(e.Author)
	authOK := surname == "" || strings.Contains(strings.ToLower(foundAuth), surname)
	yearOK := e.Year == "" || foundYear == "" || strings.Contains(foundYear, e.Year)

	res := CheckResult{
		Key:        e.Key,
		Source:     source,
		TitleSim:   sim,
		FoundTitle: foundTitle,
		FoundYear:  foundYear,
		FoundAuth:  foundAuth,
	}
	switch {
	case sim >= minSim && authOK && yearOK:
		res.Status = "VERIFIED"
		res.Notes = fmt.Sprintf("matched %q (%s)", foundTitle, foundYear)
	case sim >= minSim:
		res.Status = "MISMATCH"
		var diffs []string
		if !authOK {
			diffs = append(diffs, fmt.Sprintf("first-author %q not in %q", surname, foundAuth))
		}
		if !yearOK {
			diffs = append(diffs, fmt.Sprintf("year %s != %s", e.Year, foundYear))
		}
		res.Notes = strings.Join(diffs, "; ")
	default:
		res.Status = "MISMATCH"
		res.Notes = fmt.Sprintf("low title similarity vs %q (%s)", foundTitle, foundYear)
	}
	return res
}

func checkCrossRefDOI(client *http.Client, ua string, e BibEntry, minSim float64) (CheckResult, bool) {
	b, err := httpGet(client, ua, "https://api.crossref.org/works/"+url.PathEscape(e.DOI))
	if err != nil {
		return CheckResult{}, false
	}
	var payload struct {
		Message struct {
			Title  []string `json:"title"`
			Author []struct {
				Given  string `json:"given"`
				Family string `json:"family"`
			} `json:"author"`
			Issued struct {
				DateParts [][]int `json:"date-parts"`
			} `json:"issued"`
		} `json:"message"`
	}
	if json.Unmarshal(b, &payload) != nil || len(payload.Message.Title) == 0 {
		return CheckResult{}, false
	}
	var auths []string
	for _, a := range payload.Message.Author {
		auths = append(auths, strings.TrimSpace(a.Given+" "+a.Family))
	}
	yr := ""
	if len(payload.Message.Issued.DateParts) > 0 && len(payload.Message.Issued.DateParts[0]) > 0 {
		yr = fmt.Sprintf("%d", payload.Message.Issued.DateParts[0][0])
	}
	return evaluateCandidate(e, "crossref-doi", payload.Message.Title[0], strings.Join(auths, ", "), yr, minSim), true
}

func checkCrossRefQuery(client *http.Client, ua string, e BibEntry, minSim float64) (CheckResult, bool) {
	q := url.QueryEscape(strings.TrimSpace(e.Title + " " + firstSurname(e.Author)))
	b, err := httpGet(client, ua, "https://api.crossref.org/works?rows=3&query.bibliographic="+q)
	if err != nil {
		return CheckResult{}, false
	}
	var payload struct {
		Message struct {
			Items []struct {
				Title  []string `json:"title"`
				Author []struct {
					Given  string `json:"given"`
					Family string `json:"family"`
				} `json:"author"`
				Issued struct {
					DateParts [][]int `json:"date-parts"`
				} `json:"issued"`
			} `json:"items"`
		} `json:"message"`
	}
	if json.Unmarshal(b, &payload) != nil || len(payload.Message.Items) == 0 {
		return CheckResult{}, false
	}
	best := CheckResult{TitleSim: -1}
	for _, it := range payload.Message.Items {
		if len(it.Title) == 0 {
			continue
		}
		var auths []string
		for _, a := range it.Author {
			auths = append(auths, strings.TrimSpace(a.Given+" "+a.Family))
		}
		yr := ""
		if len(it.Issued.DateParts) > 0 && len(it.Issued.DateParts[0]) > 0 {
			yr = fmt.Sprintf("%d", it.Issued.DateParts[0][0])
		}
		cand := evaluateCandidate(e, "crossref", it.Title[0], strings.Join(auths, ", "), yr, minSim)
		if cand.Status == "VERIFIED" {
			return cand, true
		}
		if cand.TitleSim > best.TitleSim {
			best = cand
		}
	}
	return best, best.TitleSim >= 0
}

func checkDBLP(client *http.Client, ua string, e BibEntry, minSim float64) (CheckResult, bool) {
	q := url.QueryEscape(strings.TrimSpace(e.Title + " " + firstSurname(e.Author)))
	b, err := httpGet(client, ua, "https://dblp.org/search/publ/api?format=json&h=3&q="+q)
	if err != nil {
		return CheckResult{}, false
	}
	var payload struct {
		Result struct {
			Hits struct {
				Hit []struct {
					Info struct {
						Title   string          `json:"title"`
						Year    string          `json:"year"`
						Authors json.RawMessage `json:"authors"`
					} `json:"info"`
				} `json:"hit"`
			} `json:"hits"`
		} `json:"result"`
	}
	if json.Unmarshal(b, &payload) != nil || len(payload.Result.Hits.Hit) == 0 {
		return CheckResult{}, false
	}
	best := CheckResult{TitleSim: -1}
	for _, h := range payload.Result.Hits.Hit {
		cand := evaluateCandidate(e, "dblp", strings.TrimSuffix(h.Info.Title, "."), string(h.Info.Authors), h.Info.Year, minSim)
		if cand.Status == "VERIFIED" {
			return cand, true
		}
		if cand.TitleSim > best.TitleSim {
			best = cand
		}
	}
	return best, best.TitleSim >= 0
}

func checkArxiv(client *http.Client, ua string, e BibEntry, minSim float64) (CheckResult, bool) {
	b, err := httpGet(client, ua, "https://export.arxiv.org/api/query?id_list="+url.QueryEscape(e.EPrint))
	if err != nil {
		return CheckResult{}, false
	}
	var feed struct {
		Entries []struct {
			Title     string `xml:"title"`
			Published string `xml:"published"`
			Authors   []struct {
				Name string `xml:"name"`
			} `xml:"author"`
		} `xml:"entry"`
	}
	if xml.Unmarshal(b, &feed) != nil || len(feed.Entries) == 0 {
		return CheckResult{}, false
	}
	ent := feed.Entries[0]
	var auths []string
	for _, a := range ent.Authors {
		auths = append(auths, a.Name)
	}
	yr := ""
	if len(ent.Published) >= 4 {
		yr = ent.Published[:4]
	}
	return evaluateCandidate(e, "arxiv", strings.Join(strings.Fields(ent.Title), " "), strings.Join(auths, ", "), yr, minSim), true
}

func checkOpenAlex(client *http.Client, ua string, e BibEntry, minSim float64) (CheckResult, bool) {
	q := url.QueryEscape(strings.TrimSpace(e.Title))
	b, err := httpGet(client, ua, "https://api.openalex.org/works?per-page=3&search="+q)
	if err != nil {
		return CheckResult{}, false
	}
	var payload struct {
		Results []struct {
			Title       string `json:"title"`
			PubYear     int    `json:"publication_year"`
			Authorships []struct {
				Author struct {
					DisplayName string `json:"display_name"`
				} `json:"author"`
			} `json:"authorships"`
		} `json:"results"`
	}
	if json.Unmarshal(b, &payload) != nil || len(payload.Results) == 0 {
		return CheckResult{}, false
	}
	best := CheckResult{TitleSim: -1}
	for _, r := range payload.Results {
		var auths []string
		for _, a := range r.Authorships {
			auths = append(auths, a.Author.DisplayName)
		}
		yr := ""
		if r.PubYear > 0 {
			yr = fmt.Sprintf("%d", r.PubYear)
		}
		cand := evaluateCandidate(e, "openalex", r.Title, strings.Join(auths, ", "), yr, minSim)
		if cand.Status == "VERIFIED" {
			return cand, true
		}
		if cand.TitleSim > best.TitleSim {
			best = cand
		}
	}
	return best, best.TitleSim >= 0
}