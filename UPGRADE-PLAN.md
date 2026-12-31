# Ciro — Remediation & Upgrade Plan

Companion to `AUDIT.md`. Each phase is independently shippable. Phases 1-2 are release blockers for 0.3.0.

---

## Phase 0 — Verify the two runtime hazards (DONE)

Run on **R 4.3.3 and R 4.6.1** (uvr-managed installations):

| Check | R 4.3.3 | R 4.6.1 | Verdict |
|---|---|---|---|
| `exists("%||%", baseenv())` | `FALSE` | `TRUE` | **C1 confirmed**: `%||%` is base R only since **4.4.0**; package declares `R (>= 4.3.0)` |
| `logical(0) \|\| TRUE` | `TRUE` | `TRUE` | **C2 retracted**: zero-length logical yields `NA`, no error |
| `logical(0) \|\| FALSE` | `NA` | `NA` | same |
| `NULL \|\| TRUE` | error (`invalid 'x' type in 'x \|\| y'`) | error | only literal `NULL` operands error |
| Baseline tinytest suite (R 4.6.1, no `NOT_CRAN`) | — | 2,195 assertions OK / 0 fail | green baseline |

**Decisions taken:**
- C1 is fixed in Phase 1 by defining `%||%` locally in `R/utils.R` (keeps `R (>= 4.3.0)` true instead of bumping the floor).
- C2 is closed as a false positive; `R/EncodeDecodeMiddleware.R` is still simplified to an explicit guard for readability (behaviour unchanged).
- R 4.3 is not covered by oldrel-1 CI — add a 4.3 matrix entry or install R 4.3 in CI (Phase 6/7) so this class of bug cannot recur.

---

## Phase 1 — Fix C1 (DONE)

### 1a. Define `%||%` locally

`R/utils.R`:

```r
# Null-coalescing infix. Base R only provides %||% since R 4.4.0, while Ciro
# supports R >= 4.3.0, so keep a package-local definition with identical
# semantics (shadowing the base version when present).
`%||%` = function(x, y) {
  if (is.null(x)) y else x
}
```

Kept **internal** (no `@export`) so the operator never leaks into user `search()` paths.

### 1b. Explicit guard in `EncodeDecodeMiddleware` (readability, no behaviour change)

`R/EncodeDecodeMiddleware.R`:

```r
        body_name = names(response$body)
        if (length(body_name) == 1L && !is.na(body_name) &&
            body_name %in% c("file", "tmpfile")) {
          # do nothing - body is considered as file path
```

### 1c. Regression tests — `inst/tinytest/test-r43-compat.R`

Covers: `%||%` exists in the Ciro namespace with correct semantics; `openapi_spec()` works; string bodies under `application/json`, custom media types, `/metrics` (prometheus) and `/openapi.json` all return 200.

### 1d. Follow-up (open): CI coverage for R 4.3

`oldrel-1` currently runs R 4.5.x, which already has `%||%`. Add R 4.3 to the CI matrix (or a dedicated `R 4.3` job) so the declared support floor is actually tested.

---

## Phase 2 — Stop swallowing unknown arguments (C4) — DONE

Internal helper added to `R/utils.R`; it uses `...length()`/`...names()` so
argument values are never evaluated:

```r
.check_no_dots = function(..., .fn = "function") {
  n = ...length()
  if (n > 0L) {
    nms = ...names()
    nms[is.na(nms) | !nzchar(nms)] = "<unnamed>"
    stop(
      sprintf("%s does not accept argument(s): %s",
              .fn, paste(unique(nms), collapse = ", ")),
      call. = FALSE
    )
  }
  invisible(TRUE)
}
```

Wired into the public entry points that accept a documented "not used" `...`:

- `Application$initialize` (`Application$new()`) and `Application$add_route()`
  (covers `add_get`/`add_post`/`add_put`/`add_delete`/`add_patch`/
  `add_options`/`add_head`/`add_static`, which forward `...`).
- `Router$add_route()` (covers the Router verb shorthands).
- `Request$new()`, `Response$new()`.
- `BackendNanonext$new()` and `BackendNanonext$start()` (`Application$run()`
  forwards to `start()`, so it is covered too).
- `Middleware$new()` has no `...` in its formals — R already rejects unknown
  arguments there; no change needed.

Regression tests in `inst/tinytest/test-api-dots.R` (12 assertions): every
entry point above errors on a typo (`asnyc`/`typo`) and valid arguments still
work. Full suite after the change: 2,223 assertions OK, 0 failures.

---

## Phase 3 — Decouple from nanonext/mizu internals (C3)

Goal: the primary async path must never *depend* on unexported bindings; pinned fast paths are fine.

`R/executor.R`:

```r
# Fast completion hooks are taken only on verified upstream versions; the
# generic promises::then() fallback is always present and tested.
.nanonext_keep_available = local({
  available = NULL
  function() {
    if (is.null(available)) {
      keep = tryCatch(get(".keep", envir = asNamespace("nanonext")),
                      error = function(e) NULL)
      unresolved = tryCatch(get(".unresolved", envir = asNamespace("nanonext")),
                            error = function(e) NULL)
      available = is.function(keep) && is.function(unresolved) &&
        utils::packageVersion("nanonext") >= "1.10.0"   # version that was verified
    }
    available
  }
})
```

Key change in `.when_task_done_mirai`: call `.nanonext_keep_available()` instead of re-reaching into the namespace, and route through `.executor_promise_fallback` otherwise. Same pattern for `.executor_resolve_mirai` (`::.unresolved` → cached binding) and for the mizu private-subscription block (feature-detect `mizu::mizu_collect_async` + private shape; keep the fallback).

Add a CI job (below) that runs `test-deferred.R`, `test-application-async.R` and `test-batch.R` with `NOT_CRAN=true` on every push — those tests are the canary.

Also add a comment header in `R/executor.R` documenting this coupling contract so future maintainers don't "fix" the detection away.

---

## Phase 4 — Correctness hardening (H1, H2, H5, H9)

### H1 — `RateLimit-Reset` should be an epoch timestamp

`R/RateLimitMiddleware.R`, `reject()` (line ~119) and the success path (~176):

```r
reject = function(response, retry_after, reset_at) {
  now_t = clock()
  headers = list(
    # ...
    "RateLimit-Reset" = as.character(as.integer(ceiling(now_t + retry_after))),
    "Retry-After"    = as.character(max(1L, as.integer(ceiling(retry_after))))
  )
  ...
}
# success path:
reset_epoch = as.integer(ceiling(now_t + ((min(ts) + self$window) - now_t)))
```

Update `test-rate-limit.R` accordingly (it currently asserts the duration style). Keep `Retry-After` as seconds (correct per RFC).

### H2 — validate status in `Response$json`/`$text` before coercion

```r
json = function(body, status = NULL) {
  if (!is.null(status)) {
    self$set_status_code(status)   # validates integer-ness first
  }
  self$set_content_type("application/json")
  self$set_body(body)
  invisible(self)
}
```

(drop the `as.integer()`; `set_status_code` already coerces after validating). Same for `$text()`.

### H5 — NA-safe URL helpers

`src/url_decode.cpp` / `src/url_encode.cpp`: return `NA_STRING` for `NA_STRING` input instead of `"NA"`:

```cpp
if (STRING_ELT(x, i) == NA_STRING) { out[i] = NA_STRING; continue; }
```

Add expectations in `test-url-encoding.R`.

### H9 — multiple Set-Cookie headers

In `Backend.R` `convert_response` / `stream_wire`, stop `paste(cookies, collapse = ", ")`-ing distinct cookies into one header value. Use the `\r\n`-separated multi-value output natively (nanonext accepts vector headers), or split into repeated `Set-Cookie` entries. Verify with a two-cookie test over real HTTP (`test-phase3-http.R`).

---

## Phase 5 — Simplification & hygiene (H3, H4, H6, H7)

1. Delete `is_path()` and `list_named()` from `R/utils.R`.
2. Purge unused roxygen imports (`stats::runif`, unused `checkmate` entries); re-run `roxygen2::roxygenise()`.
3. `R/schema.R:243` — replace the precedence puzzle:

```r
items = sch$items
if (!is.null(items) && (!is.list(items) || !is.null(names(items)))) {
  for (i in seq_len(n)) validate(arr[[i]], items, paste0(p, "/", i - 1L))
} else if (is.list(items)) {
  for (i in seq_len(min(n, length(items)))) validate(arr[[i]], items[[i]], paste0(p, "/", i - 1L))
}
```

   and delete the unused `err = .pipeline_apply_error` at `R/schema.R:432`.
4. Add `call. = FALSE` to the user-facing `stop()`s listed in AUDIT (route_registry, AuthMiddleware, ETagMiddleware, logging, CORSMiddleware).
5. Optionally unify `.pipeline_copy_response` / `.pipeline_adopt_response` (identical field lists, `R/middleware_pipeline.R:23-58`) via a single internal `Response$load(response)` R6 method; keeps one canonical field list.
6. Optionally add a "dispatch decision table" comment block above `Application$process_request()` documenting which path serves which app configuration (C++ fast / R light / full) — this is the main readability gap of the file.

---

## Phase 6 — Performance & build hygiene (P1, P2, T2, T3)

1. `R/Router.R:141-152` — preallocate:

```r
n = length(partial)
tmpl_prefixes = character(n); tmpl_templates = character(n); tmpl_ids = integer(n)
k = 0L
for (pfx in names(partial)) {
  patterns = partial[[pfx]][["patterns"]]
  if (is.null(patterns)) next
  patterns = as.list(patterns)
  for (pattern in names(patterns)) {
    k = k + 1L
    tmpl_prefixes[k] = pfx
    tmpl_templates[k] = as.character(patterns[[pattern]][["template"]])
    tmpl_ids[k] = as.integer(patterns[[pattern]][["id"]])
  }
}
length(tmpl_prefixes) = length(tmpl_templates) = length(tmpl_ids) = k
```

2. `R/http_utils.R` — return `list(token = character(), q = numeric())` from `.parse_q_list` (callers `.encoding_q` only index `$token`/`$q`); avoid `data.frame()` and `c()`-growth.
3. Align `uvr.toml` `r_version` with `DESCRIPTION` (`>=4.3.0`) and add a CI matrix entry that runs the FULL `NOT_CRAN=true` suite on oldrel-1 (not just CRAN-style check) — this is how C1/C2-class bugs escape.
4. Delete `Ciro_0.1.1.tar.gz` from the repo and add `*.tar.gz` to `.gitignore`.

---

## Phase 7 — Tooling for a "high-performance" claim

1. **Valgrind/rchk CI job** (schedule: weekly + on `src/` changes):
   ```yaml
   runs-on: ubuntu-latest
   strategy:
     matrix: { r: ['devel'] }
   env: { NOT_CRAN: 'true' }
   steps:
     - uses: r-lib/actions/setup-r@v2
     - run: rcmdcheck::rcmdcheck(args = c("--use-valgrind"), ...)
   ```
   The bespoke `R_PreserveObject` caches make this genuinely valuable, not ceremonial.
2. **Benchmark job**: microbenchmark (or plain `system.time`) harness in `bench/` covering: sync GET text, sync POST json (1 KB/1 MB), regex route match, 404 miss, header-heavy request, gzip on 1 MB — publish results as a PR comment so perf regressions are visible. Gate `CompressionMiddleware` blocking (P4) decisions on this data.
3. Run `R CMD check --as-cran --no-manual` on R release + one oldrel with `NOT_CRAN=true` before submitting 0.3.0, and update `cran-comments.md` with the matrix actually run.

---

## Definition of "done" for 0.3.0

- [x] `%||%` is package-local; tests pass independent of the base R version (`test-r43-compat.R`).
- [x] String-body / `/metrics` / `/openapi.json` regression tests green (`test-r43-compat.R`).
- [ ] All public `...` entry points reject unknown args with a clear message.
- [ ] Async paths route through the feature-gated executor wrappers; fallback tests pass.
- [ ] `R CMD check --as-cran`: 0 errors / 0 warnings / 0 notes on R release and oldrel-1.
- [ ] Full `NOT_CRAN=true` tinytest suite green on Linux + one other OS.
- [ ] CI matrix includes R 4.3 (declared support floor).
