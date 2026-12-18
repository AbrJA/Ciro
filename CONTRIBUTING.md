## Contributing to Ciro

Contributions are welcome: bug reports, documentation fixes, new tests and
pull requests that improve the functionality of `Ciro`.

### Questions and bug reports

- Open a [GitHub issue](https://github.com/AbrJA/ciro/issues) for questions
  and bug reports.
- One issue per purpose: do not mix several unrelated bugs or feature
  requests in the same issue.
- For bug reports, include a minimal reproducible example and the output of
  `sessionInfo()`.

### Pull requests

- For anything beyond a small fix, open an issue first to discuss the idea.
  This avoids duplicate work and makes sure the change fits the project.
- Keep each PR focused on one feature or bug fix; small PRs are easier to
  review.
- Every new feature or bug fix should include one or more tests in
  `inst/tinytest/`.
- Make sure the test suite passes before submitting the PR:

  ```r
  tinytest::test_package("Ciro")
  ```

- Please open PRs against the `main` branch.

### Feature requests

Feature requests are welcome as issues for discussion, but issues without
code are not a promise that a feature will be implemented. If you can
contribute an implementation or tests, that is the fastest path to getting a
feature merged.

## Programming style

The project uses [lintr](https://github.com/AbrJA/ciro/blob/main/.lintr) for
consistent code style.

In a nutshell:

- Follow the style of the surrounding files and do not invent a new one.
- Use `=` for assignment (not `<-`).
- Use CamelCase for `R6` classes and snake_case for other names.
- Do not use `.` inside names.
- Otherwise, stick to base R style.
- Spacing:
  - 2-space indentation.
  - No trailing whitespace.
  - Put a space before opening brackets: `if (condition) {`.
- Use the `L` suffix for integers: `x[1L]`, not `x[1]`.
