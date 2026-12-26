//! Security descriptors, by numeric SID so they do not depend on the Windows
//! display language.

/// `FILE_WRITE_DATA | FILE_WRITE_EA | FILE_READ_ATTRIBUTES |
/// FILE_WRITE_ATTRIBUTES | READ_CONTROL | SYNCHRONIZE`. Not
/// `FILE_GENERIC_WRITE`: that includes 0x4, which on a pipe lets the holder
/// create server instances.
pub const STUDENT_PIPE_ACCESS: u32 = 0x0012_0192;

pub const PIPE_SDDL: &str = "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;0x00120192;;;BU)";

/// Administrators-only except that `BUILTIN\Users` may read.
pub const STUDENT_READABLE_FILE_SDDL: &str = "D:P(A;;FA;;;SY)(A;;FA;;;BA)(A;;0x001200a9;;;BU)";

/// Protected lock directory ACL: SYSTEM and Administrators only (inherited).
pub const PRIVILEGED_LOCK_DIR_SDDL: &str = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";
