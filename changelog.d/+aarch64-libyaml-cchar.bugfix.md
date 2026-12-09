Cast `unsafe_libyaml` `*const i8` error/context pointers via `.cast()` before passing to `CStr::from_ptr` so `aarch64-unknown-linux-musl` (where `c_char` is `u8`) compiles cleanly.
