//! Windows Named Pipe transport for the local agent control channel.
//!
//! This is the only module allowed to use `unsafe` (crate denies unsafe_code
//! with a scoped `#[allow(unsafe_code)]` and documented SAFETY comments).

use openpath_core::ipc_notify::LocalDaemonNotifier;
use std::time::Duration;

#[allow(unsafe_code)]
pub struct NamedPipeNotifier {
    pipe_name: Vec<u16>,
    timeout: Duration,
}

impl NamedPipeNotifier {
    pub fn new(pipe_name: &str, timeout: Duration) -> Self {
        let mut encoded: Vec<u16> = pipe_name.encode_utf16().collect();
        encoded.push(0);
        Self {
            pipe_name: encoded,
            timeout,
        }
    }
}

#[allow(unsafe_code)]
impl LocalDaemonNotifier for NamedPipeNotifier {
    fn notify(&self, payload: &[u8]) -> bool {
        use windows_sys::Win32::Foundation::{CloseHandle, GENERIC_WRITE, INVALID_HANDLE_VALUE};
        use windows_sys::Win32::Storage::FileSystem::{
            CreateFileW, WriteFile, FILE_ATTRIBUTE_NORMAL, OPEN_EXISTING,
        };
        use windows_sys::Win32::System::Pipes::WaitNamedPipeW;

        let timeout_ms = self.timeout.as_millis().clamp(1, 5) as u32;
        // SAFETY: `self.pipe_name` is a NUL-terminated UTF-16 string owned by
        // `self` for the duration of the call; `WaitNamedPipeW` only reads it
        // and the timeout is bounded to <= 5ms.
        let pipe_ready = unsafe { WaitNamedPipeW(self.pipe_name.as_ptr(), timeout_ms) };
        if pipe_ready == 0 {
            // The Phase 2 daemon is not installed; the on-disk queue fallback
            // continues without an error, matching ERROR_FILE_NOT_FOUND.
            return false;
        }
        // SAFETY: `self.pipe_name` is NUL-terminated; the access mode and
        // creation disposition are constants; the returned handle is checked
        // against INVALID_HANDLE_VALUE before any use and closed below.
        let handle = unsafe {
            CreateFileW(
                self.pipe_name.as_ptr(),
                GENERIC_WRITE,
                0,
                std::ptr::null(),
                OPEN_EXISTING,
                FILE_ATTRIBUTE_NORMAL,
                std::ptr::null_mut(),
            )
        };
        if handle == INVALID_HANDLE_VALUE {
            return false;
        }
        let mut written: u32 = 0;
        // SAFETY: `handle` is a valid pipe handle opened for writing, `payload`
        // is a valid readable buffer of `payload.len()` bytes, and `written`
        // points to valid writable u32 storage.
        let ok = unsafe {
            WriteFile(
                handle,
                payload.as_ptr(),
                payload.len() as u32,
                &mut written,
                std::ptr::null_mut(),
            )
        };
        // SAFETY: `handle` was returned by CreateFileW and has not been closed.
        unsafe {
            CloseHandle(handle);
        }
        ok != 0
    }
}
