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

## Phase 3 — Decouple from nanonext/mizu internals (C3) — DONE

**Phase 3 findings:** `nanonext::.keep` and `nanonext::.unresolved` are
*exported* (dot-prefixed) by nanonext, so the mirai hook was already using a
supported surface — the finding was narrowed to the mizu path, which poked
the private R6 fields of `promises` Promise objects
(`attr(p, "promise_impl")`, `priv$state`, `priv$onFulfilled`, ...).

**Changes applied (`R/executor.R`):**
- `.when_task_done_mizu()` reduced to the public promise API:
  `promises::then(promises::as.promise(task), ...)` (`mizu` registers
  `as.promise.mizu_task` = `mizu_collect_async`). Removes ~27 lines of private
  introspection.
- `.when_task_done_mirai()` calls `nanonext::.keep()` directly; capability
  detection (`get(".keep"/.unresolved", asNamespace("nanonext"))`) is cached
  once in `.executor_hooks_state` via `.nanonext_hooks_available()`. The
  generic `.executor_promise_fallback()` stays as the fallback.
- File-level comment added documenting the coupling contract (do not remove
  the fallbacks).

Full suite after the change: 2,223 assertions OK, 0 failures (includes
mirai/mizu completion hooks, worker errors, batch and drain tests).

---

## Phase 4 — Correctness hardening (H1, H2, H5, H9) — DONE

### H1 — `RateLimit-Reset` semantics (re-classified, no behavior change)

Re-checked against the IETF RateLimit header-fields draft: `RateLimit-Reset` is
**delta-seconds until the quota resets** (same units as `Retry-After`), not an
epoch timestamp. The existing behavior was therefore correct; only the
internal `reject(reset_at)` parameter name conflated duration and timestamp.

- `reject()` renamed to `reject(response, reset_in)`, computes the ceiling once
  and uses it for `RateLimit-Reset`, `Retry-After` and the JSON body.
- Comment documents the IETF delta-seconds semantics.
- `test-rate-limit.R` now asserts the header value explicitly (`"10"` for a
  10-second window, both on success and on 429).

### H2 — validate status in `Response$json`/`$text` — DONE

Both helpers now call `self$set_status_code(status)` directly (no
`as.integer()` truncation). Tests added in `test-ergonomics.R` for 200.5, 99,
600 and non-numeric statuses.

### H5 — NA-safe URL helpers — DONE

`src/url_decode.cpp` / `src/url_encode.cpp` return `NA_STRING` for
`NA_STRING` input. `test-url-encoding.R` updated to expect `NA_character_`.

### H9 — multiple Set-Cookie headers — DONE

Verified empirically against nanonext 1.10.4:
- duplicate header names in the handler's named character vector collapse
  (last wins) — both for `handler()` and `handler_stream()`/`conn$set_header()`;
- a header value containing `\r\n` is transmitted verbatim, producing separate
  wire headers for both handler types.

`convert_response()` and `stream_wire()` in `R/Backend.R` now join the
validated cookie lines with `"\r\n"` instead of `", "` (the cookie fields are
already validated control-char-free in `cpp_format_cookies`). Test added in
`test-format-cookies.R` asserting `headers[["Set-Cookie"]] == "a=1\r\nb=2"`.

---

## Phase 5 — Simplification & hygiene (H3, H4, H6, H7) — DONE

1. Deleted dead `is_path()` and `list_named()` from `R/utils.R` (plus their tests
   in `test-misc.R` and one assertion in `test-hardening.R`; 16 assertions
   removed, suite remains green at 2,217 assertions).
2. Purged unnecessary roxygen imports: `R/zzz.R` now only imports `methods`,
   `Rcpp::sourceCpp`, `utils::packageName/packageVersion` and `stats::setNames`
   (everything else is called with `pkg::fun`). `NAMESPACE` regenerated with
   roxygen2 8.1.2 (diff: -45 lines, no other generated changes).
3. Rewrote the `items` condition in `.schema_validate()` with an explicit
   `single_schema` flag and comment; removed the dead
   `err = .pipeline_apply_error` assignment in `.validate_response_schema()`.
4. Added `call. = FALSE` to all remaining user-facing `stop()` calls
   (`route_registry.R`, `AuthMiddleware.R`, `AuthBackend.R`, `ETagMiddleware.R`,
   `CORSMiddleware.R`, `logging.R`, `Stream.R`, `Application.R`, `Backend.R`).
5. Deduplicated `.pipeline_copy_response()` / `.pipeline_adopt_response()` via
   the shared internal `.pipeline_copy_response_fields()` helper (single
   canonical Response field list).
6. Added a "dispatch strategy" comment block above the fast paths in
   `Application$process_request()` documenting the C++ fast / R light / full
   pipeline selection.

---

## Phase 6 — Performance & build hygiene (P1, P2, T2, T3) — DONE

1. `R/Router.R` `build_router()` — template vectors are now preallocated
   (count pass + index fill) instead of growing with `c()` inside the loop.
2. `R/http_utils.R` — `.parse_q_list()` returns
   `list(token = character(), q = numeric())` built with preallocated vectors
   (no `data.frame()` allocation, no `c()`-growth); `.encoding_q()` updated to
   `length(parsed$token)` (test-phase3-infra assertions only use `$token`/`$q`).
3. `uvr.toml` `r_version` aligned to `>=4.3.0` (dev-only file: it is
   `.gitignore`d, so this change is local to the working copy; the lockfile
   still pins R 4.6.1). CI coverage for R 4.3 remains a Phase 7 follow-up.
4. Deleted the stale `Ciro_0.1.1.tar.gz` from the working copy (untracked;
   `Ciro*.tar.gz` is already in `.gitignore`).

Full suite after the change: 2,217 assertions OK, 0 failures.

---

## Phase 7 — Tooling for a "high-performance" claim — DONE

1. **Valgrind CI job** — `.github/workflows/valgrind.yaml`: weekly schedule +
   `workflow_dispatch` + push on `src/**`; runs `R CMD check --use-valgrind`
   (unit-test suite, `NOT_CRAN=false` by default; comment explains how to
   enable the HTTP integration tests for a deeper manual run). Covers the
   bespoke `R_PreserveObject` caches and the R/C++ boundary.
2. **CI matrix** — `.github/workflows/R-CMD-check.yaml`: `oldrel-1` now runs
   with `NOT_CRAN=true` and a new **R 4.3** entry (declared support floor) runs
   the full suite with `NOT_CRAN=true`. All dependencies declare R >= 4.3
   compatibility (mizu/mori require >= 4.3).
3. **Benchmark harness** — `bench/benchmark.R` (base R, no extra deps; excluded
   from the tarball via `.Rbuildignore`): GET text fast path, POST JSON
   decode+encode, regex template match, 404 miss, 20-header request, gzip of a
   1 MiB body, ETag sha256 middleware. Usage: `Rscript bench/benchmark.R [n]`.
   A CI benchmark job publishing PR comments is left as a future enhancement
   (the harness is ready for it; results vary too much on shared runners to
   gate PRs without a dedicated benchmark runner).
4. **Local check results** (R 4.6.1, uvr-managed library, 2026-12-31):
   - `R CMD build --no-manual .` — OK
   - `R CMD check --no-manual Ciro_0.3.0.tar.gz` — **Status: OK** (vignettes
     rebuilt, tests + examples green)
   - `R CMD check --as-cran --no-manual` (`_R_CHECK_CRAN_INCOMING_REMOTE_=false`)
     — **Status: OK**
   - Full `NOT_CRAN=true` tinytest suite — **2,546 assertions OK, 0 failures**
     (includes HTTP/async/drain/streaming integration tests).

Note: the import cleanup initially produced an R CMD check NOTE ("Namespaces in
Imports field not imported from: R6, base64enc, digest, mori, uuid") because
`pkg::fun` calls made only inside R6 class methods are invisible to the check's
usage scanner. Minimal `importFrom` entries for those five namespaces were
restored in `R/zzz.R` with an explanatory comment; `NAMESPACE` regenerated.

---

## Definition of "done" for 0.3.0

- [x] `%||%` is package-local; tests pass independent of the base R version (`test-r43-compat.R`).
- [x] String-body / `/metrics` / `/openapi.json` regression tests green (`test-r43-compat.R`).
- [x] All public `...` entry points reject unknown args with a clear message (`test-api-dots.R`).
- [x] Async paths route through the feature-gated executor wrappers; fallback tests pass.
- [x] `R CMD check --as-cran --no-manual`: Status OK locally (R 4.6.1); R 4.3.3: clean except
  installed-size NOTE.
- [x] Full `NOT_CRAN=true` tinytest suite green locally on R 4.6.1 and R 4.3.3 (2,546
  assertions); CI green on release, devel, oldrel-1 and R 4.3, macOS, Windows.
- [x] CI matrix includes R 4.3 (declared support floor) — `.github/workflows/R-CMD-check.yaml`.
- [x] Valgrind workflow green (`.github/workflows/valgrind.yaml`), coverage and pkgdown green.
- [x] R 4.3 validation surfaced `inst/tinytest/test-router.R:91` using base `%||%` — fixed
  (`788df62`); first CI run surfaced macOS `ipc://` path-length failure in `serve()` —
  fixed with `.ipc_tempfile()` (`7b4c88b`).
- [x] `NEWS.md`, `cran-comments.md` and README updated for the release.

---

## Post-0.3.0 simplification pass (0.3.1) — DONE

Executed on `dev` after `v0.3.0` was tagged and released (`main` untouched):

- **A — dead code & dependencies**: removed `src/nonstd/` (unused),
  `R/openapi.R` legacy helpers, `.etag_tokens`, `.accepts_encoding` /
  `.parse_accept_encoding`, simplified `.openapi_plain`; replaced `uuid` with
  internal `cpp_new_request_id()`; moved `AUDIT.md`/`UPGRADE-PLAN.md` to
  `dev-notes/`.
- **B — API simplification**: `HTTPError` methods compacted to one-line
  definitions; removed `Response$set_response()`, `Request$accept_json` and
  `Request$accept_xml`.
- **D1 — low-ROI removals / RestRserve pattern replacements**:
  - removed `AuthBackend`/`AuthBackendBasic`/`AuthBackendBearer`/
    `AuthMiddleware` (replaced by guard recipes in the rewritten
    `Authentication` vignette) and `RateLimitMiddleware` (nginx
    `serve(rate_limit = )` remains);
  - removed the `CiroServe` message bus (`Application$on_message()`,
    `CiroServe$broadcast()`, `CiroServe$update_shared()`, worker pub/sub
    socket; per-worker metrics IPC remains);
  - removed `Application$add_swagger_ui()` and bundled Swagger UI assets
    (`inst/swagger` keeps only `index.html`; `add_docs()` loads UI assets from
    CDN and serves HTML from memory);
  - removed the S4 `HTTPDate` class and `methods` dependency (internal
    `.http_date_format()`/`.http_parse_date()` remain);
  - removed `ContentHandlersFactory`; `EncodeDecodeMiddleware` now exposes
    `set_encode()/get_encode()/set_decode()/get_decode()/reset()` directly
    (`R/content_handlers.R` keeps plain helper functions);
  - simplified `Logger` (single level table, same API), deduplicated the
    response wire header builder (`Backend$response_wire_headers()`), dropped
    `uuid`, `base64enc` and `methods` from Imports.
- **Verification**: R 4.6.1 and R 4.3.3 full `NOT_CRAN=true` suites
  (2,331 assertions OK); `R CMD check --as-cran --no-manual` Status OK;
  source tarball 362 KB (was 801 KB); installed size 10.4 MB (down from 12.3;
  remaining size is C++ DWARF debug info).
- **Backlog (untouched)**: D3 measured performance simplifications
  (`Ciro.runtime.traceback` expanded pipeline, string worker expressions,
  handler env pruning, srcref scrubbing, C++ caches/fast-path mirror,
  `cpp_sync_dispatch`) and C architecture items (plugins `attach()` removal,
  unified dispatch, splitting `Application.R`/`serve.R`, `BackendNanonext`
  refactor, single C++ router API).
