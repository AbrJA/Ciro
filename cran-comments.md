## Resubmission

This is a resubmission (version 0.3.1) adding validation schemas, OpenAPI 3.1
generation, gzip compression and nginx rate limiting, together with the 0.2.0
production hardening and performance/refactor work accumulated in `dev`, the
pre-submission audit fixes (R 4.3 compatibility, stricter argument validation,
multi-`Set-Cookie` headers, macOS IPC socket paths) and a simplification pass
that removes rarely used RestRserve-derived helpers and dependencies.

## Test environments

- local: Manjaro Linux, R 4.6.1
- local: Manjaro Linux, R 4.3.3 (declared support floor; full test suite OK;
  `R CMD check` clean except the installed-size NOTE)
- GitHub Actions (all green):
  - Ubuntu: R release, R devel, oldrel-1 and R 4.3, all with `NOT_CRAN=true`
    integration tests
  - macOS: R release
  - Windows: R release
  - valgrind: `R CMD check --use-valgrind` (unit-test suite) on Ubuntu
  - test-coverage and pkgdown workflows

## R CMD check results

0 errors | 0 warnings | 0 notes

(`R CMD check --as-cran --no-manual Ciro_0.3.1.tar.gz` on R 4.6.1 with
`_R_CHECK_CRAN_INCOMING_REMOTE_=false` because the CRAN archive metadata
endpoint timed out in the local network; local incoming feasibility checks
passed. Full `NOT_CRAN=true` tinytest suite: 2331 assertions OK on R 4.6.1
and on R 4.3.3.)

## Notes

- `Ciro` is a proper name, chosen in honor of Ciro Jaimes; it is not an
  acronym.
- Ciro is derived from RestRserve 1.2.4 (GPL-2), and the original RestRserve
  authors and copyright holder are retained in `Authors@R`.
