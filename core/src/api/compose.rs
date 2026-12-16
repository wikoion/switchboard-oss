//! What the composer asks of the Markdown its drafts are sent as.

use flutter_rust_bridge::frb;

/// Whether `start..end` of `draft`, in UTF-16 code units, is prose to the
/// Markdown grammar messages are sent with: not code, a link destination,
/// an autolink, HTML or an equation, inside quotes and lists as well.
#[frb(sync)]
pub fn markdown_prose_at(draft: String, start: u32, end: u32) -> bool {
    crate::message_format::prose_at(&draft, start as usize, end as usize)
}
