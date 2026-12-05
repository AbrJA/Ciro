if (requireNamespace("tinytest", quietly = TRUE)) {
  options(Ciro.runtime.asserts = TRUE)
  # set a seed to make the test deterministic
  set.seed(42)

  # run tests (package must be installed)
  tinytest::test_package("Ciro")
  # tinytest::test_package(
  #   pkgname = "Ciro",
  #   ncpu = getOption("Ncpus", 1L),
  #   side_effects = TRUE
  # )
}
