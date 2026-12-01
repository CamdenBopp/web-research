# RMATP in BrowserKit

An implementation of the **Resource Manifest and Addressed Transformation
Protocol, draft v0.1**, wired into the web-browsing tool loop.

## What it changes about the browser tool

Before: `fetch_page` on a JSON API dumped the payload into the model's context
as windowed text, and the model discovered the schema, located fields, filtered,
reshaped, and formatted — all at once, in prose.

Now: a structured response is decoded, assigned a **manifest** of addressed
fields, and the model reads it with `project_data`. The payload itself never
enters the conversation.

```
fetch_page(https://api.weather.gov/gridpoints/ILN/85,71/forecast/hourly)
  → ns_api_weather_gov_gridpoints_forecast_hourly · schema r2 · res_20260725T2100Z_a91f
    properties.periods[] — 156 rows — collection 12 — primary
        17  startTime      timestamp   2026-07-25T21:00 … 2026-08-01T12:00
        21  temperature    temperature, °F   65–84
        27  windDirection  bearing     complete: N NE E SE S SW W NW · empty in 14
        …

project_data({"collection": 12, "window": {"first": 12},
              "fields": {"time": {"address": 17, "format": "time.short"},
                         "temp": {"address": 21, "unit": "celsius"}}})
  → {"rows": [{"time": "9 PM", "temp": 22}, …], "meta": {"matchedRows": 152, …}}
```

Three tools are offered, and only once a structured resource exists:
`project_data` (§10), `inspect_fields` (§6.7), and `search_fields` (§6.8).

## Conformance

**Profile: RMATP-Core-1** (§17.1). Every Core requirement is implemented:
persisted monotonic addressing with the §2.7 invariant, cumulative schema
merging with monotone type widening, the four-identity model, a complete
field-name index with bounded rich metadata, deterministic field search,
type-specific observation summaries, projection with explicit boolean structure,
row-local derived fields, scoped aggregates, unit conversion, enumerated
formatting, visual/spoken rendering pairs, explicit presentation context with an
echoed `evaluationTime`, the normative execution order, closed-vocabulary errors
with corrective payloads, and capability advertisement.

**Curated overlays** (§14) are also implemented, including synthetic fields
(§14.5), which is part of RMATP-Extended-1. A weather.gov overlay ships as the
worked example.

### Advertised capability document

§17.3 requires publishing what the implementation advertises. This is
`RMATPCapabilities.core`, sent in every manifest:

```json
{
  "rowSelectors": ["offsetCount", "first", "last", "range"],
  "predicates": ["equals", "notEquals", "greaterThan", "greaterThanOrEqual",
                 "lessThan", "lessThanOrEqual", "isNull", "isNotNull",
                 "inSet", "contains", "atOrAfterEvaluationTime", "beforeEvaluationTime"],
  "booleanCombinators": ["all", "any", "not"],
  "sort": { "supported": true, "maxKeys": 3 },
  "derivedOperations": ["add", "subtract", "multiply", "divide",
                        "coalesce", "roundTo", "dateComponent"],
  "aggregations": ["count", "min", "max", "sum", "average", "distinctCount", "modeValue"],
  "grouping": false,
  "unitConversion": true,
  "accessibilityRendering": true,
  "transformEngines": []
}
```

### Deliberately not implemented

The §15 extensions, advertised as absent rather than silently missing:

- **Grouping** (§15.1) — v0.1 leaves its interaction with sort and window
  undefined, and defining it badly here would be worse than not having it.
- **Multi-phase derivation** (§15.2) — derivation is row-local, which is what
  keeps the execution order stateable in one list.
- **Cross-collection joins** (§15.3).
- **Transform engines** (§15.4) — the last rung of the escalation ladder, and
  the one whose value §18 says should be measured rather than assumed. A
  malformed `jq` program has no equivalent of a corrective payload: there is no
  list of nearby addresses to offer, because the engine never resolved an
  address.

## Provider agnosticism

JSON and CSV/TSV decode today; anything a host can shape into `RMATPValue`
(SQL result sets, decoded binary structures) enters through
`RMATPRuntime.ingest(value:kind:contentHash:…)` and gets the same treatment.

## Notes on choices the spec left open

- **Address form** (§19.1). Core mandates integers, so integers it is. The
  decoder additionally accepts an address sent as a numeric string, since that
  is a serialization artifact rather than an invented token.
- **Namespace derivation for parameterized APIs** (§19.2). Query parameters are
  excluded unless the caller declares them significant. Path segments that are
  numeric, coordinate-like, UUIDs, dates, or long opaque tokens are wildcarded;
  the rules live in `BindingKey.normalizeSegment`. An overlay's `match` pattern
  overrides the default entirely (§14.3) — that is how two weather grid points
  come to share one symbol table, since no mechanical rule can know an office
  code is data.
- **Retirement policy** (§19.3). Never automatic by default. A field absent from
  one payload goes dormant, not retired; `RMATPSchema.automaticRetirementThreshold`
  opts in, and `RMATPRuntime.retire(address:in:)` retires explicitly.
- **Manifest transmission format** (§19.4). The model receives the rendered
  listing (§6.3); the JSON metadata form (§6.4) is what `inspect_fields`
  returns. This splits the token cost along the same line as §6.1's tradeoff.

## Persistence

Symbol tables and schemas live in the `RMATPRuntime` actor and survive across
turns, which is what makes an address from an earlier turn still resolve.
Payloads are evicted oldest-first; **schemas and symbol tables are not**, since
an address must keep resolving long after its resource is gone. The store is
in-memory in this build — surviving process restart would mean persisting
`SymbolTable`, which is `Codable` for exactly that reason.

## Tests

`swift test` runs 90 tests. The two the specification makes mandatory:

- **§18.4 schema mutation suite** — `RMATPInvariantTests`. For each mutation
  (insert before/between/after, remove and restore, rename, widen a type, change
  nullability, reorder keys, convert a fixed-key object to a map and back) it
  records every address→path binding, applies the mutation, and asserts that no
  binding moved and that anything unresolvable fails explicitly.
- **§18.5 determinism suite** — identical requests produce byte-identical
  results across repeat calls, across cache-warm and cache-cold states, and
  across a fresh runtime with the same input.

**Empirical evaluation status.** A prior pilot compared raw payloads and named
paths (an extra control, labelled C1 in the harness), manifests and integer
addresses (C3), and manifests and named paths (C5), using one model and one trial per case. Its recorded results and
limitations are in [the evaluation harness README](../../rmatp-eval/README.md).
The recovered [draft](../../rmatp-eval/RMATP-draft-v0.1.md) defines C1 as a
natural-language baseline, which the pilot did not test. It also omitted C2 and
C4, and its raw trial data has not been
preserved in this repository. It should not be treated as a completed §18.1
study or as evidence of a general accuracy or speed advantage.
