use super::wide;
use crate::locks::OsMutex;
use std::io;
use std::time::Duration;
use windows_sys::Win32::Foundation::{
    CloseHandle, HANDLE, WAIT_ABANDONED_0, WAIT_OBJECT_0, WAIT_TIMEOUT,
};
use windows_sys::Win32::System::Threading::{CreateMutexW, ReleaseMutex, WaitForSingleObject};

/// A named mutex. The handle stays on the thread that opened it.
pub struct NamedMutex(HANDLE);

impl NamedMutex {
    pub fn open(name: &str) -> Result<Self, String> {
        let name = wide(name.as_ref());
        // SAFETY: `name` is NUL-terminated; default security attributes; the
        // mutex is not initially owned.
        let handle = unsafe { CreateMutexW(std::ptr::null(), 0, name.as_ptr()) };
        if handle.is_null() {
            return Err(io::Error::last_os_error().to_string());
        }
        Ok(Self(handle))
    }
}

impl OsMutex for NamedMutex {
    fn acquire(&mut self, timeout: Duration) -> Result<bool, String> {
        let millis = u32::try_from(timeout.as_millis()).unwrap_or(u32::MAX - 1);
        // SAFETY: `self.0` is an open mutex handle.
        match unsafe { WaitForSingleObject(self.0, millis) } {
            // Abandoned by a dead process still grants ownership.
            WAIT_OBJECT_0 | WAIT_ABANDONED_0 => Ok(true),
            WAIT_TIMEOUT => Ok(false),
            _ => Err(io::Error::last_os_error().to_string()),
        }
    }

    fn release(&mut self) {
        // SAFETY: called on the thread that acquired it, per `OsMutex`.
        unsafe {
            ReleaseMutex(self.0);
        }
    }
}

impl Drop for NamedMutex {
    fn drop(&mut self) {
        // SAFETY: `self.0` is open and closed exactly once.
        unsafe {
            CloseHandle(self.0);
        }
    }
}
