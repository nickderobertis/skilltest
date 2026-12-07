//! The package's `[[bin]]` manifest: the build that enables `fake-provider`
//! produces both binaries under the names every downstream suite resolves
//! (`skilltest`, `skilltest-fake-provider`). Nothing here spawns them; the
//! journeys that do live in `skilltest-cli-e2e`.
//!
//! This is also the package's one integration test, and that is load-bearing:
//! cargo builds a package's binaries only for its own integration tests, so
//! without it `just coverage` (`cargo llvm-cov nextest --workspace`) would not
//! build the instrumented binaries the e2e crates resolve beside their test
//! executables.

#![cfg(feature = "fake-provider")]

use std::path::Path;

#[test]
fn the_fake_provider_build_produces_both_binaries() {
    for (name, path) in [
        ("skilltest", env!("CARGO_BIN_EXE_skilltest")),
        (
            "skilltest-fake-provider",
            env!("CARGO_BIN_EXE_skilltest-fake-provider"),
        ),
    ] {
        let path = Path::new(path);
        assert!(path.is_file(), "{name} was not built at {}", path.display());
        let stem = path.file_stem().and_then(|s| s.to_str());
        assert_eq!(
            stem,
            Some(name),
            "unexpected binary name: {}",
            path.display()
        );
    }
}
