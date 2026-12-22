#[link(name = "dnsapi")]
extern "system" {
    fn DnsFlushResolverCache() -> i32;
}

/// Empties the Windows DNS client cache.
pub fn flush_resolver_cache() -> bool {
    // SAFETY: the function takes no arguments and has no preconditions.
    unsafe { DnsFlushResolverCache() != 0 }
}
