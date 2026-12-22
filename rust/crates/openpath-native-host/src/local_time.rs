//! Local wall-clock time for `native-host.log`, which the other agent logs and
//! the log collectors read as local time.

/// Formats the current local time as `YYYY-MM-DD HH:MM:SS.mmm`.
#[cfg(windows)]
#[allow(unsafe_code)]
pub fn log_timestamp(_utc_millis: i64) -> String {
    use windows_sys::Win32::Foundation::SYSTEMTIME;
    use windows_sys::Win32::System::SystemInformation::GetLocalTime;

    // SAFETY: SYSTEMTIME is a plain struct of integers, so all zeroes is valid.
    let mut now: SYSTEMTIME = unsafe { std::mem::zeroed() };
    // SAFETY: `now` is valid writable storage for the duration of the call.
    unsafe { GetLocalTime(&mut now) };
    format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}.{:03}",
        now.wYear, now.wMonth, now.wDay, now.wHour, now.wMinute, now.wSecond, now.wMilliseconds
    )
}

/// Formats `utc_millis` as local time, or as UTC if the offset is unavailable.
#[cfg(unix)]
#[allow(unsafe_code)]
// `tm_gmtoff` is a C long, which is narrower than i64 on 32-bit targets.
#[allow(clippy::useless_conversion)]
pub fn log_timestamp(utc_millis: i64) -> String {
    let offset_seconds = libc::time_t::try_from(utc_millis.div_euclid(1000))
        .ok()
        .and_then(|seconds| {
            // SAFETY: `tm` is a plain C struct for which all zeroes is valid.
            let mut local: libc::tm = unsafe { std::mem::zeroed() };
            // SAFETY: both pointers refer to live values owned by this frame.
            let result = unsafe { libc::localtime_r(&seconds, &mut local) };
            (!result.is_null()).then_some(i64::from(local.tm_gmtoff))
        })
        .unwrap_or(0);
    openpath_core::time_util::format_log_timestamp(utc_millis + offset_seconds * 1000)
}

#[cfg(not(any(windows, unix)))]
pub fn log_timestamp(utc_millis: i64) -> String {
    openpath_core::time_util::format_log_timestamp(utc_millis)
}
