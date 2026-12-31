## Resubmission

This is a resubmission (version 0.3.0) adding validation schemas, OpenAPI 3.1
generation, rate limiting and gzip compression middleware, together with the
0.2.0 production hardening and performance/refactor work accumulated in `dev`.

## Test environments

- local: Manjaro Linux, R 4.6.1
- GitHub Actions:
  - Ubuntu: R release, R devel (with `NOT_CRAN=true` integration tests), oldrel-1
  - macOS: R release
  - Windows: R release

## R CMD check results

0 errors | 0 warnings | 0 notes

(`R CMD check --as-cran --no-manual Ciro_0.3.0.tar.gz` with
`_R_CHECK_CRAN_INCOMING_REMOTE_=false` because the CRAN archive metadata
endpoint timed out in the local network; local incoming feasibility checks
passed. Full `NOT_CRAN=true` tinytest suite: 2496 assertions OK.)

## Notes

- `Ciro` is a proper name, chosen in honor of Ciro Jaimes; it is not an
  acronym.
- Ciro is derived from RestRserve 1.2.4 (GPL-2), and the original RestRserve
  authors and copyright holder are retained in `Authors@R`.
