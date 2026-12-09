//! The package's `[[bin]]` manifest: the build produces the binary under the
//! name every downstream suite resolves (`skilltest-fake-provider`). Nothing
//! here spawns it; the journeys that do live in `skilltest-cli-e2e`.
//!
//! This is also the package's one integration test, and that is load-bearing:
//! cargo builds a package's binaries only for its own integration tests, so
//! without it `just coverage` (`cargo llvm-cov nextest --workspace`) would not
//! build the instrumented binary the e2e crates resolve beside their test
//! executables.

use std::path::Path;

#[test]
fn the_build_produces_the_fake_provider_binary() {
    let path = Path::new(env!("CARGO_BIN_EXE_skilltest-fake-provider"));
    assert!(path.is_file(), "not built at {}", path.display());
    assert_eq!(
        path.file_stem().and_then(|s| s.to_str()),
        Some("skilltest-fake-provider"),
        "unexpected binary name: {}",
        path.display()
    );
}
