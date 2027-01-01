# Ciro 0.3.0 — Production-Readiness Audit

**Auditor:** Principal R Engineer review · **Date:** 2026-12-31
**Method:** Static review of `DESCRIPTION`, `NAMESPACE`, all 40 `R/` files, all 11 `src/` files, `inst/tinytest/` (2,321 assertions across 72 files), vignettes and build config, followed by **Phase 0 runtime verification** on R 4.6.1 and R 4.3.3 (the declared support floor) with `uvr`-managed R installations.

> **Phase 0 verification outcome (2026-12-31):**
> - **C1 confirmed** — `%||%` exists in base R only since **R 4.4.0** (`exists("%||%", baseenv())` is `FALSE` on R 4.3.3, `TRUE` on R 4.6.1). With `R (>= 4.3.0)` in `DESCRIPTION`, `openapi_spec()`, `serve(rate_limit = ...)` and string schema coercion fail on R 4.3.x. **Fixed** by defining `%||%` locally in `R/utils.R` (see `UPGRADE-PLAN.md` Phase 1).
> - **C2 retracted** — on R 4.3.3 and R 4.6.1 `logical(0) || FALSE` evaluates to `NA` (not an error; only a literal `NULL || ...` errors), so `isTRUE(logical(0) || logical(0))` is `FALSE` and the middleware does not crash. The guard was still rewritten in `R/EncodeDecodeMiddleware.R` as an explicit `length() == 1L && %in%` check for clarity (behaviour unchanged).
> - Baseline test suite: **2,195 assertions OK, 0 failures** (suite without `NOT_CRAN=true` HTTP integration tests).

---

## 1. Executive Verdict

**Rating: 8.5/10 architecture, 7/10 correctness, 8/10 documentation·tests — not yet safe to ship 0.3.0 as-is.**

Ciro is an unusually well-engineered R package. This is one of the few R HTTP frameworks with a genuine performance envelope: pooled R6 `Request`/`Response` objects mutated in place and reused via a C++ fast path (`Rcpp` + raw environment access in `src/fast_env.h`, `src/fast_path.cpp`, `src/request_parse.cpp`), object-pooled async coordination (`task_coordinator.R`), minimal serialization to background workers (`async-utils.R` strips `srcref`, prunes closure environments, ships plain lists), and a hybrid HTTP/1.1-vs-stream transport selection in `Backend.R`/`serve.R`. The test suite is deep (edge cases, error paths, HTTP conformance, drain semantics), CI is multi-OS, and the package recently passed `R CMD check --as-cran` with 0 errors / 0 warnings / 0 notes.

**Biggest architectural strength:** the *layered performance envelope*. Hot work happens in C++; user-facing behavior has a correct, debuggable R reference implementation; async/batch/stream paths share one coordinator. Few packages—including most CRAN web frameworks—reach this maturity.

**Biggest architectural weakness:** the *triple-dispatch pipeline* in `Application$process_request()` (C++ fast path → R "light" fast path → full R pipeline; ~350 lines, `R/Application.R:951-1239`) **plus the amount of upstream coupling in the async layer** (nanonext dot-prefixed completion hooks — verified exported — and, before Phase 3, mizu/promises private fields, now removed). The Phase 0 runtime check also confirmed one portability defect on R 4.3 (`%||%` is a base-R addition from 4.4.0, while the package declares `R (>= 4.3.0)`), now fixed by a local definition. The suspected encode-path crash (former C2) was a false positive and retracted.

**Bottom line:** keep the architecture; close the remaining API-hygiene and robustness items, then re-run the full `NOT_CRAN=true` suite on R 4.3, 4.4, 4.5, 4.6 before the CRAN submission.

---

## 2. Critical Issues (Must Fix)

### C1. `%||%` is used but not provided on the declared R floor (CONFIRMED — fixed in Phase 1)

`%||%` is called in 10 places and was **not defined anywhere in `R/`, `src/`, or `NAMESPACE`**:

```
R/serve.R:173,175,177,179
R/schema.R:272
R/openapi_generator.R:110,112,145,184,194
```

**Verified in Phase 0:** base R provides `%||%` only since **R 4.4.0** (its NEWS entry sits in the 4.4.0 section). On R 4.3.3 — the declared floor of `R (>= 4.3.0)` — `exists("%||%", baseenv())` is `FALSE`, so:

- `app$openapi_spec()` fails on R 4.3.x (first statement, `openapi_generator.R:110`).
- `serve(rate_limit = ...)` fails on R 4.3.x when `rate`/`burst`/`nodelay`/`zone_size` are omitted.
- Schema coercion of character query/path params fails on R 4.3.x in `.schema_coerce()`.

R 4.4–4.6 (including the R 4.6.1 dev machine and oldrel-1 CI) are unaffected, which is why the suite was green.

**Fix applied:** package-local definition in `R/utils.R` (shadows the base version when present, identical semantics):

```r
`%||%` = function(x, y) {
  if (is.null(x)) y else x
}
```

Regression coverage added in `inst/tinytest/test-r43-compat.R` (asserts the binding exists in the Ciro namespace and exercises `openapi_spec()`, `/metrics` and `/openapi.json`).

### C2. ~~`EncodeDecodeMiddleware` zero-length logical `||`~~ — RETRACTED after Phase 0 (not a bug)

`R/EncodeDecodeMiddleware.R:90-91` originally read:

```r
body_name = names(response$body)          # NULL for any unnamed scalar body
if (isTRUE(body_name == "file" || body_name == "tmpfile")) {
```

`NULL == "file"` is `logical(0)`, but on all supported R versions `logical(0) || logical(0)` evaluates to `NA` (not an error; only a literal `NULL || ...` errors — verified on 4.3.3 and 4.6.1), so `isTRUE(NA)` is `FALSE` and the middleware encodes the body as intended. No runtime failure.

The guard was nevertheless rewritten to the explicit form for readability (behaviour unchanged) and covered by `test-r43-compat.R`:

```r
if (length(body_name) == 1L && !is.na(body_name) &&
    body_name %in% c("file", "tmpfile")) {
```

### C3. Upstream nanonext/mizu internals coupling (FIXED in Phase 3 — reclassified)

`R/executor.R` touched internals of external packages:

- `get(".keep", envir = asNamespace("nanonext"))` for the mirai completion hook.
- `while (nanonext::.unresolved(task$data))` in `.executor_resolve_mirai`.
- `.when_task_done_mizu()` poked the `promises` package Promise object internals
  (`attr(promise, "promise_impl")`, `priv$state`, `priv$onFulfilled`,
  `priv$onRejected`, `priv$rejectionHandled`) returned by
  `mizu::mizu_collect_async()`.

**Verified in Phase 3:** `nanonext::.keep` and `nanonext::.unresolved` are
actually **exported** by nanonext (dot-prefixed but part of its export surface),
so that half of the finding was overstated. The mizu half was real: it read
private fields of `promises` promise objects.

**Fix applied:**
- `.when_task_done_mizu()` now uses only the public promise API:
  `promises::then(promises::as.promise(task), ...)` (`as.promise.mizu_task()`
  is defined by mizu and equals `mizu_collect_async()`). ~27 lines of private
  introspection removed.
- The mirai fast hook now calls the exported `nanonext::.keep()` directly and
  caches capability detection in `.executor_hooks_state` /
  `.nanonext_hooks_available()`; the generic `promises::then()` fallback is
  retained and documented in the file header.
- Full suite after the change: 2,223 assertions OK, 0 failures (covers mirai
  and mizu completion hooks, worker errors, drain and batch paths).

### C4. Public API silently swallows misspelled arguments (FIXED in Phase 2)

`Application$new(..., )` (`R/Application.R:210`), `Application$add_route(..., )` (`:392-395`), the `add_get/post/...` shorthands, `Router$add_route(..., )` (`R/router_group.R:176-179`) and `Application$run(..., )` all accept `...` that is **never inspected**. A typo like `add_route(..., asnyc=TRUE)` is silently dropped — the classic "works but does nothing" production footgun. For an options-heavy API surface (20+ registration arguments) this is a real hazard.

**Fix applied:** internal `.check_no_dots(..., .fn = ...)` helper in `R/utils.R` (uses `...length()`/`...names()`, never evaluates values). Wired into `Application$new()`, `Application$add_route()` (covers all verb shorthands and `add_static`), `Router$add_route()`, `Request$new()`, `Response$new()`, `BackendNanonext$new()` and `BackendNanonext$start()` (`Application$run()` forwards to `start()`). `Middleware$new()` has no `...` formal, so R already rejects unknown args. Regression tests in `inst/tinytest/test-api-dots.R`.

---

## 3. High / Medium Issues

### Correctness & edge cases

| # | Location | Issue | Suggested fix |
|---|----------|-------|---------------|
| H1 | `R/RateLimitMiddleware.R:119-141, 176` | **Re-classified in Phase 4 (no semantic change):** `RateLimit-Reset` is *delta-seconds until reset*, which matches the IETF RateLimit header draft (`RateLimit-Reset` = seconds until quota resets), so the behavior is correct. The internal `reject(reset_at)` parameter name was misleading. | Renamed to `reset_in`, comment added documenting the IETF delta-seconds semantics; test locks the value (`RateLimit-Reset` == "10" for a 10 s window). |
| H2 | `R/Response.R:161-168` (`$json()`, `$text()`) | `as.integer(status)` silently truncates (200.5 -> 200); `set_status_code` validation only runs afterwards. **Fixed in Phase 4.** | Calls `set_status_code(status)` directly; tests added for 200.5 / 99 / 600 / non-numeric. |
| H3 | `R/utils.R:58-60, 69-83` | `is_path()`, `list_named()` were dead code (RestRserve leftovers, never called). **Fixed in Phase 5.** | Deleted (plus their tests in `test-misc.R` and one assertion in `test-hardening.R`). |
| H4 | `R/zzz.R:6` | `importFrom(stats, runif)` was unused, and nearly all `importFrom` entries were unnecessary because the code calls `pkg::fun` qualified. **Fixed in Phase 5.** | Roxygen imports reduced to `methods`, `Rcpp::sourceCpp`, `utils::packageName/packageVersion`, `stats::setNames`; `NAMESPACE` regenerated (`-45` lines). |
| H5 | `src/url_decode.cpp:54-56`, `src/url_encode.cpp:38-40` | `NA_character_` input returned the literal string `"NA"` in the public `cpp_url_decode`/`cpp_url_encode` helpers (used by tests/utilities). **Fixed in Phase 4.** | Outputs `NA_STRING` for NA input; tests updated in `test-url-encoding.R`. |
| H6 | `R/schema.R:243-244` | Operator-precedence soup in the `items` condition; dead `err = .pipeline_apply_error` assignment at `R/schema.R:432`. **Fixed in Phase 5.** | Rewritten with an explicit `single_schema` flag + comment; dead assignment removed. |
| H7 | `R/auth` + several stops | `stop()` calls without `call. = FALSE` in `route_registry.R`, `AuthMiddleware.R`, `ETagMiddleware.R`, `CORSMiddleware.R`, `logging.R`, `Stream.R`, `Application.R` — internal calls leaked into user-facing errors. **Fixed in Phase 5.** | `call. = FALSE` added consistently for user-facing validation errors. |
| H8 | `R/Application.R:670` | `add_swagger_ui()` requires the OpenAPI endpoint to be registered *first* (`assert_choice(path_openapi, self$endpoints$GET[...])`); ordering requirement is not documented and the error is cryptic. | Validate lazily or document the order; produce a named error. |
| H9 | `R/Backend.R:762, ~950` | Multiple `Set-Cookie` headers were concatenated with `", "` (RFC 6265 says not to; `Expires` contains commas). **Fixed in Phase 4.** Verified that nanonext collapses duplicate header names (last wins) for both sync and streaming handlers, but passes CRLF inside a header value through — producing separate wire headers. | `convert_response()` and `stream_wire()` join validated cookie lines with `"\r\n"` (cookie strings are control-char-free by C++ validation); test in `test-format-cookies.R`. |
| M1 | `R/Response.R:39-64` | `Response` allows `status_code` 1xx/others to carry `Set-Cookie`/`Content-Length` etc.; managed-header list checks are centralized in C++ fallback but R validation duplicated between `initialize`, `set_header`, `append_header`, `set_cookie`. | Extract a private `check_managed_header(name)` helper to remove triplication. |
| M2 | `R/utils.R:410-425` | `.http_date_format` truncates sub-seconds (`as.integer(floor(lt$sec))`) and returns `NA_character_` for any NA — acceptable, but `leap second 60` is not rendered. | Leave as-is; add a comment. |
| M3 | `.onLoad` (zzz.R:91-123) | Assigns `HTTPError`/`.req`/`.res` into the imports environment and only *adds* options that don't exist (won't restore on unload). RestRserve heritage, works, but the global-singleton contract is undocumented at the object level. | Document in `HTTPError` Rd that mutation is process-global (tests already rely on `Ciro::HTTPError$reset()`). |

### Performance

| # | Location | Issue | Fix |
|---|----------|-------|-----|
| P1 | `R/Router.R:141-152` | `tmpl_prefixes <- c(tmpl_prefixes, pfx)` etc. inside a nested loop — quadratic copy during router rebuild (once per route dirties). Small *n*, but trivially fixable. | Preallocate via `vector("character", n_patterns)` with index counter, or `unlist(lapply(...), use.names=FALSE)`. |
| P2 | `R/http_utils.R:19-41` | `.parse_q_list` grows `tokens`/`weights` with `c()` per token and returns a `data.frame` per `Accept-Encoding` parse — allocation churn on a per-response header path (`CompressionMiddleware`). | Build with preallocated vectors or an index counter; return a `list(token=, q=)` and adapt `.encoding_q` (data.frame rarely needed). |
| P3 | `R/Application.R:1114-1148` | `mw_called <- c(mw_called, id)` in a loop — O(n_mw²) cumulatively per request. Negligible for small n_mw; leave or switch to `length(n_mw)` counter. | Low priority; note only. |
| P4 | `R/CompressionMiddleware.R:130` | `memCompress(type="gzip")` (zlib) runs **on the server event-loop thread** in the `post_encode` stage — large bodies stall all requests. For a "high-performance" framework this is the single most visible blocking point. | (a) Guard: skip compression above a size cap or offload to `n_workers` executors for async-capable apps; (b) benchmark; optionally use a faster gzip strategy (e.g., `gzcon` level tuning or nanonext's compress utilities if available). Document the tradeoff. |
| P5 | `R/ContentHandlersFactory.R:40-60,79-104` | `get_encode`/`get_decode` reconstruct env lookups per response; fine, but `handlers[[content_type]]` on a missing key then `normalize_media_type` adds a second lookup + regex. | Acceptable; consider caching the charset-stripped key per content handler factory (one-time). |
| P6 | `R/Application.R:987-991` | `getOption("Ciro.headers.server")` read in R on the fallback path each request before `cpp_reset_response` (C++ already caches by string compare). | Move the option read into the C++ reset (already partially done); or cache in the private env, invalidated rarely. |

### Robustness / tooling

| # | Location | Issue |
|---|----------|-------|
| T1 | `src/` (whole tree) | Heavy-but-careful use of `R_PreserveObject`/`R_ReleaseObject`, static caches (`fast_env.h`, `split_names_cache`, `reset_cached_headers`). Nobody has run this under **valgrind/rchk** per the docs. | Add a scheduled CI job: `R CMD check --use-valgrind` for the async/stream tests; run rchk locally before CRAN. This is the highest-leverage C++ QA action available. |
| T2 | `uvr.toml:3` | Pins `r_version = ">=4.6.0"` while `DESCRIPTION` says `R (>= 4.3.0)` — dev envs may silently hide 4.3–4.5 bugs (possibly exactly what happened with `%||%`, C1). | Align pins; keep oldrel-1 in CI *actually running* the full suite (currently `NOT_CRAN=true` only on specified runners). |
| T3 | Repo root | Stale `Ciro_0.1.1.tar.gz` (771 KB) committed; `.Rbuildignore` excludes it from the build but it bloats the source tree. | Delete and add `*.tar.gz` note to `.gitignore`. |
| T4 | `tests/tinytest.R` | Thin wrapper is fine, but no `tinytest` **snapshot/expect** for C2-relevant strings; add them (Phase 1). |
| T5 | `man/` | Docs are complete, `@examples` run (many in tests). `HTTPError` Rd is generated from `error_methods` — keep generator comment in sync (`R/HTTPError.R:34-41`). |

---

## 4. What is *right* (don't touch)

- **R6 over R7/S4 is the correct choice here.** The C++ layer reads object fields via raw environment access; R6 is the only OOP system where that's clean, and S4 (`HTTPDate`) is used only where `setAs` coercions justify it. Do not "simplify" into S3/functions — it would cost the fast path.
- Pooled Request/Response + `detach_responses` copy-on-escape semantics (`.pipeline_maybe_detach_response`) is a rare and correct instance of mutability discipline in R.
- The `route_table` structure-of-arrays + C++ external-pointer router (`src/router.cpp`) is idiomatic for the performance tier claimed.
- Error-mapping pipeline (`.pipeline_apply_error`, `CiroDaemonError` round-trips, `HTTPErrorRaise` as a signal class) is coherent and test-covered.
- `NAMESPACE` hygiene is otherwise good: internal helpers dot-prefixed, exports minimal, `useDynLib(..., .registration=TRUE)`.
- Documentation quality (`@param` coverage on 20-arg initializers, `@examples` that actually run) is well above the CRAN median.
- Test suite: 72 files / 2,321 assertions including conformance tests is excellent; error paths are explicitly tested.

---

## 5. Actionable Checklist

Priority-ordered; see `UPGRADE-PLAN.md` for the working plan with code.

1. **[P0 · DONE in Phase 1]** C1 verified and fixed (package-local `%||%` in `R/utils.R`); C2 retracted after Phase 0 (zero-length logical `||` yields `NA`, not an error); `EncodeDecodeMiddleware` guard made explicit; regression tests in `inst/tinytest/test-r43-compat.R`.
2. **[P0 · DONE in Phase 2]** C4 fixed — unknown `...` now rejected in `Application$new`, `add_route` + shorthands, `Router$add_route`, `Request$new`, `Response$new`, `BackendNanonext$new/start` (covers `run`); tests in `test-api-dots.R`.
3. **[P1 · DONE in Phase 3]** C3 — mizu private promise-field access replaced with the public `promises::then(promises::as.promise(task))` path; nanonext hook detection cached and documented (`.keep`/`.unresolved` verified exported).
4. **[P1 · DONE in Phase 4]** H1 (re-classified: IETF delta-seconds is correct; naming/comment/test improved), H2 status validation in `json()`/`text()`, H5 NA-safe URL helpers, H9 CRLF-separated `Set-Cookie` lines.
5. **[P1 · DONE in Phase 5]** H3/H4/H6/H7 — dead code and tests removed, minimal roxygen imports (NAMESPACE regenerated), schema `items` condition + dead assignment fixed, `call. = FALSE` everywhere user-facing; unified `.pipeline_copy_response`/`.pipeline_adopt_response`; added dispatch-strategy comment to `Application$process_request()`.
6. **[P2 · DONE in Phase 6]** P1/P2 — preallocated router template build, list-based `.parse_q_list` (no data.frame); T2 uvr.toml `r_version` aligned locally (file is gitignored); T3 stale tarball removed.
7. **[P2 · DONE in Phase 7 + pre-release validation]** T1 valgrind workflow added (`.github/workflows/valgrind.yaml`); CI matrix extended with R 4.3 and `NOT_CRAN=true` on oldrel-1; benchmark harness in `bench/benchmark.R`; local `R CMD check --no-manual` and `--as-cran --no-manual` both Status: OK; full `NOT_CRAN=true` suite 2,546 assertions OK on R 4.6.1 and R 4.3.3. **CI matrix run on GitHub: all green** (release, devel, oldrel-1, 4.3 with `NOT_CRAN=true`, macOS, Windows; valgrind, coverage, pkgdown). Validation surfaced two additional fixes: the router test used base `%||%` (broken on R 4.3, commit `788df62`) and `serve()` used `ipc://` paths that exceed the macOS Unix-socket path limit (fixed with `.ipc_tempfile()`, commit `7b4c88b`). `cran-comments.md`, `NEWS.md` and README updated.
