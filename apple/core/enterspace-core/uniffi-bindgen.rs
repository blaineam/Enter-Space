//! `uniffi-bindgen` entry point.
//!
//! UniFFI's generator is not a standalone install — it ships as a library and
//! each project builds its own binary at the matching version. A separately
//! installed `uniffi-bindgen` will drift from the `uniffi` crate version and
//! emit bindings that fail to link in confusing ways.
//!
//! Invoked by `scripts/regen-bindings.sh`; not called by hand.

fn main() {
    uniffi::uniffi_bindgen_main()
}
