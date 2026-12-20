#![deny(unsafe_code)]
#![cfg_attr(test, allow(clippy::unwrap_used, clippy::expect_used))]

fn main() {
    std::process::exit(openpath_native_host::run_main());
}
