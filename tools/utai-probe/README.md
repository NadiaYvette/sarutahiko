# `utai-probe`

Standalone, zero-dependency Go utility for surveying OpenAI-compatible LLM
gateways (Kilo AI Gateway, OpenRouter, local Ollama, and custom proxies such as
OmniRoute, vLLM, or llama.cpp), filtering for coding-capable free or metered
models, and running a fast live **tool-call smoke probe**.

Built for [`sarutahiko`](../../README.md) / `yamaarashi-exec`, and designed to
work out of the box for anyone evaluating their own provider keys or local
models.

---

## Quick Start

Requires Go 1.21+ (standard library only; no `go.mod` dependencies).

```sh
# Survey Kilo (anonymous or $KILO_API_KEY), OpenRouter ($OPENROUTER_API_KEY),
# and local Ollama ($OLLAMA_HOST), printing a human-readable summary table:
go run tools/utai-probe/main.go -v -format table

# Build a reusable binary:
go build -o utai-probe ./tools/utai-probe
./utai-probe -format table
```

### Probing a Custom Gateway (OmniRoute, vLLM, Direct BYOK)

```sh
export OMNIROUTE_API_KEY="..."
./utai-probe -v \
  -gateways kilo,openrouter,ollama,custom \
  -custom-name omniroute \
  -custom-base [http://127.0.0.1:20128/v1](http://127.0.0.1:20128/v1) \
  -custom-key-env OMNIROUTE_API_KEY \
  -format json -out utai-catalog.json
```

### Exporting a Typed Dhall Manifest

```sh
./utai-probe -gateways kilo,openrouter -format dhall -out utai-catalog.dhall
dhall type --file utai-catalog.dhall
```

---

## Environment Variables

| Variable | Used By | Notes |
| :--- | :--- | :--- |
| `KILO_API_KEY` | `kilo` | Optional. Unauthenticated requests work against `$0` models (IP-capped at ~200 req/hr); setting a key tracks per-account limits. |
| `OPENROUTER_API_KEY` | `openrouter` | Required for live probes on OpenRouter. When unset, OpenRouter models are still surveyed and emitted as `CATALOG_ONLY`. |
| `OLLAMA_HOST` | `ollama` | Optional. Defaults to `http://127.0.0.1:11434`. |
| `<custom>` | `custom` | Name of the env var passed via `-custom-key-env`. |

---

## Key Flags

| Flag | Default | Description |
| :--- | :--- | :--- |
| `-gateways` | `kilo,openrouter,ollama` | Comma-separated gateways to survey (`kilo`, `openrouter`, `ollama`, `custom`). |
| `-direct-gateways` | `kilo` | Gateways that bypass `HTTP_PROXY`/`HTTPS_PROXY` (equivalent to `curl --noproxy '*'`). |
| `-allow-metered` | `false` | Include paid/metered models in addition to `$0` free models. |
| `-include-meta-routers` | `false` | Include opaque meta-router aliases (`auto/*`, `openrouter/free`, etc.). Excluded by default because they obscure upstream throttle attribution. |
| `-skip-probe` | `false` | Fetch and statically filter catalogs only (0 inference tokens). |
| `-min-context` | `64000` | Minimum context window (tokens) required to admit a model (`0` disables). |
| `-max-probes-per-gateway` | `10` | Maximum top-prior models to live-probe per gateway (`0` = unlimited). |
| `-timeout` | `15s` | Per-probe HTTP timeout (increase to `60s`–`90s` if cold-loading large local Ollama models). |
| `-openrouter-pace` | `3500ms` | Delay between OpenRouter probes to stay under the 20 RPM `:free` cap. |
| `-format` | `table` | Output format: `table`, `json`, or `dhall`. |
| `-out` | stdout | Write output to a file path instead of stdout. |

---

## How the Probe Works

1. **Static metadata gate (0 tokens):** Fetches `/models` (or Ollama's
   `/api/tags`) and filters out paid models (unless `-allow-metered`), models
   below `-min-context`, models advertising no tool support, embedding/audio/image
   models, and opaque meta-routers.
2. **Live tool-call smoke test (~80 tokens):** Sends a minimal deterministic
   chat-completion request with a single `read_file(path)` tool definition and
   `max_tokens: 128`. A model earns `PASS_TOOL` only if it emits a valid
   OpenAI-format `tool_calls` entry with parseable JSON arguments.
3. **Two-level throttle classification:**
   - **Level 1 (`THROTTLED_GATEWAY`, scope `gateway_account`):** Account-wide
     or IP-wide rate limit (e.g., OpenRouter `free-models-per-min` /
     `free-models-per-day`, Kilo `Retry-After`, or HTTP `402`). Immediately
     halts further probes on that gateway without affecting other gateways.
   - **Level 2 (`THROTTLED_MODEL`, scope `model_pool`):** Upstream per-model
     congestion (`429` upstream error, `503`, `529`). Records a model-scoped
     cooldown and continues probing other models on the same gateway.
4. **Silent-failure detection:** Explicitly catches `FAIL_EMPTY_200` (HTTP `200`
   with empty `content` and zero `tool_calls`, including reasoning-token
   truncation) and `FAIL_BAD_TOOL_JSON`.
5. **Heterogeneous recommendation:** Interleaves `PASS_TOOL` winners across
   distinct `throttle_domain`s (`kilo:*`, `openrouter:free`, `ollama:local`,
   custom) so fallback chains span independent rate-limit pools.

---

## Probe Status Reference

| Status | Meaning | Recommended Router Action |
| :--- | :--- | :--- |
| `PASS_TOOL` | Emitted valid `read_file` tool call JSON | Admit to active Tier-2 pool |
| `PASS_TEXT_ONLY` | Responded with prose but no `tool_calls` | Suitable for `docs-triage` only; exclude from tool-using coding loops |
| `CATALOG_ONLY` | Admitted by metadata; live probe skipped | Re-probe once API key is set |
| `THROTTLED_MODEL` | Upstream per-model `429`/`503`/`529` | Short model-level cooldown; rotate to another model |
| `THROTTLED_GATEWAY` | Gateway/account `429` cap | Cooldown entire gateway until `retry_after_sec`; rotate gateway |
| `FAIL_EMPTY_200` | HTTP `200` with empty content and no tool calls | Quarantine (prevents wasted repair loops) |
| `FAIL_BAD_TOOL_JSON` | Invalid tool name or unparseable JSON arguments | Quarantine for tool-using agents |
| `QUARANTINE_UNAVAILABLE` | HTTP `401`/`403`/`404` (paid-only, retired, restricted) | 24h quarantine until next catalog sync |
| `QUARANTINE_CREDITS` | HTTP `402` credits exhausted | Lock gateway until balance/key reset |
| `FAIL_TIMEOUT` / `FAIL_TRANSPORT` | Timeout or network error | Short cooldown (raise `-timeout` for cold local Ollama models) |

---

## Privacy & Airgap Note

Many `$0` endpoints on Kilo and OpenRouter log prompts and completions for
model training. `utai-probe` flags these models with `"logs_for_training": true`
so downstream orchestrators (such as `yamaarashi-exec`) can automatically
exclude them on `airgap` or sensitive task packets.