use windows_sys::Win32::Foundation::SYSTEMTIME;
use windows_sys::Win32::System::SystemInformation::GetLocalTime;

/// Local time as `Write-OpenPathLog` formats it.
pub fn local_timestamp() -> String {
    // SAFETY: SYSTEMTIME is plain data, so zero is a valid value.
    let mut now: SYSTEMTIME = unsafe { std::mem::zeroed() };
    // SAFETY: `now` is valid for writes.
    unsafe { GetLocalTime(&mut now) };
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond
    )
}
