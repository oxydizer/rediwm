//! Common text clipboard wire formats and the shell paste ceiling.
pub const max_text_bytes: usize = 1 << 20;
pub const text_mime_types = [_][:0]const u8{
    "text/plain;charset=utf-8", "text/plain", "UTF8_STRING", "STRING", "TEXT",
};
