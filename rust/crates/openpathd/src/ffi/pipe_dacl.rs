use super::security::SecurityDescriptor;
use std::ffi::c_void;
use std::io;
use tokio::net::windows::named_pipe::{NamedPipeServer, ServerOptions};

/// One inbound, byte-mode, local-only instance with the given DACL. The first
/// instance claims the name and fails if somebody else already owns it. Must
/// be called inside a tokio runtime.
pub fn create_instance(name: &str, sddl: &str, first: bool) -> io::Result<NamedPipeServer> {
    let descriptor = SecurityDescriptor::from_sddl(sddl)?;
    let mut attributes = descriptor.attributes();
    let mut options = ServerOptions::new();
    options
        .access_inbound(true)
        .access_outbound(false)
        .first_pipe_instance(first)
        .reject_remote_clients(true)
        .in_buffer_size(8192);
    // SAFETY: `attributes` is a valid SECURITY_ATTRIBUTES whose descriptor
    // lives until the end of this function; CreateNamedPipeW copies it.
    unsafe {
        options.create_with_security_attributes_raw(
            name,
            std::ptr::from_mut(&mut attributes).cast::<c_void>(),
        )
    }
}
