//! Enter Space shared core.
//!
//! Domain logic shared by iOS, macOS, tvOS, Windows, and Android. See
//! `docs/cross-platform/01-RUST-CORE.md` for the migration ledger and
//! `core/README.md` for the platform traits a new host must implement.
//!
//! Two rules hold everywhere in this crate:
//!
//! 1. **No platform types.** No Foundation, no Apple path assumptions, no NFD
//!    normalization. `CORE-07` enforces this with a grep.
//! 2. **No panics across the FFI boundary.** A panic here aborts the host app.
//!    `unwrap`/`expect`/`panic!` are denied by lint; return a `CoreError`.

uniffi::setup_scaffolding!();

/// Errors crossing the FFI boundary.
///
/// Every variant must be actionable by the caller. "Something went wrong" forces
/// three platforms to each invent their own guess at what the user should do.
// PartialEq/Eq so tests and host code can compare results directly. Errors
// crossing an FFI boundary get asserted on constantly; without this every
// assertion has to be a match block.
#[derive(Debug, PartialEq, Eq, thiserror::Error, uniffi::Error)]
pub enum CoreError {
    /// A code path reachable only before its owning task has landed.
    #[error("not implemented: {name}")]
    NotImplemented { name: String },

    /// Malformed or unreadable input. Carries what was wrong, not just that
    /// something was.
    #[error("invalid input for {field}: {reason}")]
    InvalidInput { field: String, reason: String },
}

/// Build provenance for the compiled core.
///
/// Exists so a host can prove *which* core it is actually running. Stale
/// bindings are the most common cross-platform failure on this project: neither
/// Gradle nor xcodebuild rebuilds the core when `core/` changes, so a fix gets
/// written, the app gets rebuilt, and the old library is still loaded. Surface
/// this in a debug screen on every platform.
#[derive(Debug, Clone, uniffi::Record)]
pub struct CoreBuildInfo {
    /// Crate version from `Cargo.toml`.
    pub version: String,
    /// `debug` or `release`.
    pub profile: String,
    /// Target triple the library was compiled for.
    pub target: String,
}

/// The core's version string.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Full build provenance. See [`CoreBuildInfo`].
#[uniffi::export]
pub fn core_build_info() -> CoreBuildInfo {
    CoreBuildInfo {
        version: env!("CARGO_PKG_VERSION").to_string(),
        profile: if cfg!(debug_assertions) {
            "debug"
        } else {
            "release"
        }
        .to_string(),
        target: current_target().to_string(),
    }
}

/// Round-trips a string through the FFI boundary.
///
/// Pipeline smoke test for `CORE-00`: proves functions, records, errors, and
/// non-ASCII string marshalling all work on a given platform before any real
/// module depends on them. Non-ASCII matters — remote paths are NFC and Apple
/// file URLs normalize to NFD, which has already caused not-found bugs here.
#[uniffi::export]
pub fn core_echo(input: String) -> Result<String, CoreError> {
    if input.is_empty() {
        return Err(CoreError::InvalidInput {
            field: "input".to_string(),
            reason: "must not be empty".to_string(),
        });
    }
    Ok(input)
}

/// Target triple, resolved at compile time.
///
/// `std` exposes no runtime accessor for this, so it is assembled from `cfg`.
/// Kept exhaustive over the targets this project actually ships; anything else
/// reports `unknown` rather than silently claiming a wrong triple.
const fn current_target() -> &'static str {
    if cfg!(all(target_os = "ios", target_arch = "aarch64")) {
        "aarch64-apple-ios"
    } else if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        "aarch64-apple-darwin"
    } else if cfg!(all(target_os = "macos", target_arch = "x86_64")) {
        "x86_64-apple-darwin"
    } else if cfg!(all(target_os = "tvos", target_arch = "aarch64")) {
        "aarch64-apple-tvos"
    } else if cfg!(all(target_os = "windows", target_arch = "aarch64")) {
        "aarch64-pc-windows-msvc"
    } else if cfg!(all(target_os = "windows", target_arch = "x86_64")) {
        "x86_64-pc-windows-msvc"
    } else if cfg!(all(target_os = "android", target_arch = "aarch64")) {
        "aarch64-linux-android"
    } else if cfg!(all(target_os = "android", target_arch = "arm")) {
        "armv7-linux-androideabi"
    } else if cfg!(all(target_os = "android", target_arch = "x86_64")) {
        "x86_64-linux-android"
    } else if cfg!(all(target_os = "linux", target_arch = "aarch64")) {
        // Linux ships no core yet; its tests run there on CI.
        "aarch64-unknown-linux-gnu"
    } else if cfg!(all(target_os = "linux", target_arch = "x86_64")) {
        "x86_64-unknown-linux-gnu"
    } else {
        "unknown"
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn version_is_not_empty() {
        assert!(!core_version().is_empty());
    }

    #[test]
    fn build_info_reports_a_known_target() {
        let info = core_build_info();
        assert_ne!(
            info.target, "unknown",
            "current_target() has no arm for this platform — add it"
        );
        assert_eq!(info.version, core_version());
    }

    #[test]
    fn echo_round_trips_non_ascii() {
        // NFC vs NFD is a live bug class on this project: Apple file URLs
        // normalize to NFD, remote paths are NFC. The core must not touch either.
        let nfc = "Ünïcôde/日本語/emoji-🎬.mov";
        assert_eq!(core_echo(nfc.to_string()), Ok(nfc.to_string()));
    }

    #[test]
    fn echo_rejects_empty_with_an_actionable_error() {
        match core_echo(String::new()) {
            Err(CoreError::InvalidInput { field, reason }) => {
                assert_eq!(field, "input");
                assert!(!reason.is_empty());
            }
            other => panic!("expected InvalidInput, got {other:?}"),
        }
    }
}
