// Build scripts are allowed to read Cargo/toolchain environment variables.
#![allow(clippy::disallowed_methods)]

use std::env;
use std::fs;
use std::path::PathBuf;

fn windows_four_part_version(version: &str) -> String {
    let mut parts: Vec<String> = version
        .trim()
        .split('.')
        .take(3)
        .map(|part| {
            part.chars()
                .take_while(char::is_ascii_digit)
                .collect::<String>()
        })
        .map(|part| {
            if part.is_empty() {
                "0".to_string()
            } else {
                part
            }
        })
        .collect();
    while parts.len() < 3 {
        parts.push("0".to_string());
    }
    parts.push("0".to_string());
    parts.join(".")
}

fn main() {
    println!("cargo:rerun-if-changed=../../../VERSION");
    let manifest_dir = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap_or_default());
    let version_path = manifest_dir.join("../../../VERSION");
    let version = fs::read_to_string(&version_path)
        .map(|text| text.trim().to_string())
        .unwrap_or_else(|_| env::var("CARGO_PKG_VERSION").unwrap_or_else(|_| "0.0.0".to_string()));
    let four_part = windows_four_part_version(&version);
    println!("cargo:rustc-env=OPENPATH_EMBEDDED_VERSION={}", version);

    let target_os = env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    if target_os != "windows" {
        return;
    }
    if env::var("OPENPATH_SKIP_WINDOWS_RESOURCE").ok().as_deref() == Some("1") {
        return;
    }

    println!("cargo:rerun-if-changed=build.rs");
    let mut resource = winresource::WindowsResource::new();
    resource.set("ProductName", "OpenPath");
    resource.set("FileDescription", "OpenPath Native Host");
    resource.set("OriginalFilename", "OpenPath-NativeHost.exe");
    resource.set("FileVersion", &four_part);
    resource.set("ProductVersion", &four_part);
    resource.set("InternalName", "OpenPath-NativeHost");
    resource.set("CompanyName", "OpenPath");
    resource.set("LegalCopyright", "OpenPath contributors");
    // The Windows resource metadata is pinned by
    // tests/repo-config/native-host-signing-contracts.test.mjs.
    if let Err(error) = resource.compile() {
        panic!("failed to embed Windows resource metadata: {error}");
    }
}
