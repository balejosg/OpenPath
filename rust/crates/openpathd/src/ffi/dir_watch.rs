use super::wide;
use std::io;
use std::path::Path;
use windows_sys::Win32::Foundation::{CloseHandle, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{
    CreateFileW, ReadDirectoryChangesW, FILE_FLAG_BACKUP_SEMANTICS, FILE_LIST_DIRECTORY,
    FILE_NOTIFY_CHANGE_FILE_NAME, FILE_NOTIFY_CHANGE_LAST_WRITE, FILE_SHARE_DELETE,
    FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING,
};

const BUFFER_WORDS: usize = 4096;

/// Reports the file names that change in `directory` from a dedicated thread,
/// `None` when too much changed to list. The thread lives with the process.
pub fn watch(
    directory: &Path,
    on_change: impl Fn(Option<&str>) + Send + 'static,
) -> io::Result<()> {
    let name = wide(directory.as_os_str());
    // SAFETY: `name` is NUL-terminated; the returned handle is checked below.
    let handle = unsafe {
        CreateFileW(
            name.as_ptr(),
            FILE_LIST_DIRECTORY,
            FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
            std::ptr::null(),
            OPEN_EXISTING,
            FILE_FLAG_BACKUP_SEMANTICS,
            std::ptr::null_mut(),
        )
    };
    if handle == INVALID_HANDLE_VALUE {
        return Err(io::Error::last_os_error());
    }
    let handle = handle as usize;
    std::thread::spawn(move || {
        let handle = handle as *mut std::ffi::c_void;
        // FILE_NOTIFY_INFORMATION requires DWORD alignment.
        let mut buffer = vec![0u32; BUFFER_WORDS];
        loop {
            let mut returned = 0u32;
            // SAFETY: `handle` is an open directory handle owned by this
            // thread; the buffer is DWORD-aligned and its byte length is
            // passed; the call is synchronous.
            let read = unsafe {
                ReadDirectoryChangesW(
                    handle,
                    buffer.as_mut_ptr().cast(),
                    (BUFFER_WORDS * 4) as u32,
                    0,
                    FILE_NOTIFY_CHANGE_FILE_NAME | FILE_NOTIFY_CHANGE_LAST_WRITE,
                    &mut returned,
                    std::ptr::null_mut(),
                    None,
                )
            };
            if read == 0 {
                break;
            }
            if returned == 0 {
                on_change(None);
                continue;
            }
            for name in names(&buffer, returned as usize) {
                on_change(Some(&name));
            }
        }
        // SAFETY: the handle is closed once, by the thread that owns it.
        unsafe {
            CloseHandle(handle);
        }
    });
    Ok(())
}

/// Walks the FILE_NOTIFY_INFORMATION chain: next offset, action, name length
/// in bytes, then the UTF-16 name.
fn names(buffer: &[u32], length: usize) -> Vec<String> {
    let mut found = Vec::new();
    let words = &buffer[..(length / 4).min(buffer.len())];
    let mut start = 0;
    while let Some([next, _action, bytes]) = words.get(start..start + 3) {
        let units: Vec<u16> = words[start + 3..]
            .iter()
            .flat_map(|word| [*word as u16, (*word >> 16) as u16])
            .take(*bytes as usize / 2)
            .collect();
        found.push(String::from_utf16_lossy(&units));
        if *next == 0 {
            break;
        }
        start += *next as usize / 4;
    }
    found
}
