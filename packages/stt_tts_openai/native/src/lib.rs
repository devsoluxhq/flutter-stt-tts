#![deny(unsafe_op_in_unsafe_fn)]

// With no Cargo feature this crate contains no HTTP client or cloud SDK.
#[cfg(feature = "openai")]
mod openai;

#[no_mangle]
pub extern "C" fn stt_openai_abi_version() -> u32 {
    1
}
