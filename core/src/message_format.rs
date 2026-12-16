//! Markdown with equations: the formatted body of messages sent from the
//! composer, and presentation HTML for plain messages received with
//! explicit equations or fenced code.
//!
//! Equations follow the Matrix spec's mathematical messages: the LaTeX
//! source goes in a `data-mx-maths` attribute on a `span` (inline) or `div`
//! (display), with the source in `<code>` as the fallback for clients that
//! don't render it. Fenced code keeps pulldown-cmark's
//! `<pre><code class="language-…">`. Both are allowed by the sanitizer the
//! timeline runs over received HTML.

use std::borrow::Cow;

use matrix_sdk::ruma::events::room::message::{FormattedBody, TextMessageEventContent};
use pulldown_cmark::{CodeBlockKind, CowStr, Event, LinkType, Options, Parser, Tag, TagEnd};

/// The options Ruma's own formatter uses, plus `$…$` and `$$…$$`.
const OPTIONS: Options = Options::ENABLE_TABLES
    .union(Options::ENABLE_STRIKETHROUGH)
    .union(Options::ENABLE_MATH);

/// A text message from what was typed in the composer. The body keeps the
/// Markdown as written. A message without equations gets Ruma's own HTML;
/// one with them gets the same Markdown rendering with the equations as
/// `data-mx-maths` elements.
pub(crate) fn text_message(body: String) -> TextMessageEventContent {
    match markdown_with_math(&body) {
        Some(html) => TextMessageEventContent::html(body, html),
        None => TextMessageEventContent::markdown(body),
    }
}

/// The formatted body for Markdown with at least one equation, or `None`
/// when there are none, so that Ruma's formatter handles it unchanged.
fn markdown_with_math(text: &str) -> Option<String> {
    let (src, _) = math_source(text);
    let mut any_math = false;
    let mut events = Vec::new();
    for (event, range) in Parser::new_ext(&src, OPTIONS).into_offset_iter() {
        events.push(match event {
            Event::InlineMath(tex) if plausible_inline(&tex) => {
                any_math = true;
                Event::InlineHtml(maths_html("span", &tex).into())
            }
            // Ambiguous dollars past MAX_REPARSE stay as they were typed.
            Event::InlineMath(_) => Event::Text(CowStr::Borrowed(&src[range])),
            Event::DisplayMath(tex) => {
                any_math = true;
                Event::Html(maths_html("div", tex.trim()).into())
            }
            Event::SoftBreak => Event::HardBreak,
            other => other,
        });
    }
    if !any_math {
        return None;
    }
    let events = lift_display_math(events);

    // Like Ruma: a single paragraph of inline content is sent without the
    // paragraph around it.
    let inline = matches!(events.first(), Some(Event::Start(Tag::Paragraph)))
        && matches!(events.last(), Some(Event::End(TagEnd::Paragraph)))
        && !events[1..events.len() - 1].iter().any(|e| match e {
            Event::Start(tag) => is_block(tag),
            Event::Html(_) => true,
            _ => false,
        });
    let mut html = String::new();
    let body = if inline { &events[1..events.len() - 1] } else { &events[..] };
    pulldown_cmark::html::push_html(&mut html, body.iter().cloned());
    Some(html.trim_end_matches('\n').to_owned())
}

/// How many ambiguous inline equations are made literal, each followed by
/// a fresh parse, before the rest are left as pulldown-cmark paired them.
const MAX_REPARSE: usize = 16;

/// The text to parse: `text` with a backslash before the opening dollar of
/// each inline equation [`plausible_inline`] turns down, so that dollar is
/// literal and its closing dollar is free to open the next equation, as in
/// `$5—$x$`. Also where those backslashes went, in the returned text.
fn math_source(text: &str) -> (Cow<'_, str>, Vec<usize>) {
    let mut src = Cow::Borrowed(text);
    let mut inserted: Vec<usize> = Vec::new();
    for _ in 0..MAX_REPARSE {
        let rejected = Parser::new_ext(&src, OPTIONS).into_offset_iter().find_map(|(event, range)| match event {
            Event::InlineMath(tex) if !plausible_inline(&tex) => Some(range.start),
            _ => None,
        });
        let Some(at) = rejected else { break };
        let mut owned = src.into_owned();
        owned.insert(at, '\\');
        for p in inserted.iter_mut().filter(|p| **p >= at) {
            *p += 1;
        }
        inserted.push(at);
        src = Cow::Owned(owned);
    }
    (src, inserted)
}

/// Moves display equations out of the paragraphs pulldown-cmark puts them
/// in, since a `div` can't sit inside a `p`. The text around an equation
/// becomes paragraphs of its own, without the line breaks next to it.
/// Emphasis, links and the like open across an equation are closed before
/// it and opened again after it, so each paragraph is balanced.
fn lift_display_math(events: Vec<Event<'_>>) -> Vec<Event<'_>> {
    let mut out = Vec::with_capacity(events.len());
    let mut paragraph: Option<Vec<Event>> = None;
    for event in events {
        match (&mut paragraph, event) {
            (None, Event::Start(Tag::Paragraph)) => paragraph = Some(Vec::new()),
            (Some(_), Event::End(TagEnd::Paragraph)) => {
                let inner = paragraph.take().unwrap_or_default();
                if !inner.iter().any(|e| matches!(e, Event::Html(_))) {
                    out.push(Event::Start(Tag::Paragraph));
                    out.extend(inner);
                    out.push(Event::End(TagEnd::Paragraph));
                    continue;
                }
                let mut open: Vec<Tag> = Vec::new();
                let mut run = Vec::new();
                for e in inner {
                    match e {
                        Event::Html(_) => {
                            run.extend(open.iter().rev().map(|tag| Event::End(tag.to_end())));
                            push_paragraph(&mut out, std::mem::take(&mut run));
                            out.push(e);
                            run.extend(open.iter().cloned().map(Event::Start));
                        }
                        Event::Start(ref tag) => {
                            open.push(tag.clone());
                            run.push(e);
                        }
                        Event::End(_) => {
                            open.pop();
                            run.push(e);
                        }
                        e => run.push(e),
                    }
                }
                push_paragraph(&mut out, run);
            }
            (Some(p), e) => p.push(e),
            (None, e) => out.push(e),
        }
    }
    out
}

/// Adds `run` as a paragraph, without the line breaks at either end (looking
/// past the tags around them), or nothing when it has no content.
fn push_paragraph<'a>(out: &mut Vec<Event<'a>>, mut run: Vec<Event<'a>>) {
    let blank = |e: &Event| match e {
        Event::HardBreak | Event::SoftBreak => true,
        Event::Text(t) => t.trim().is_empty(),
        _ => false,
    };
    let mut i = 0;
    while i < run.len() {
        if matches!(run[i], Event::Start(_)) {
            i += 1;
        } else if blank(&run[i]) {
            run.remove(i);
        } else {
            // The space after an equation's closing `$$` would start the line.
            if let Event::Text(t) = &mut run[i] {
                *t = CowStr::from(t.trim_start().to_owned());
            }
            break;
        }
    }
    let mut i = run.len();
    while i > 0 {
        if matches!(run[i - 1], Event::End(_)) {
            i -= 1;
        } else if blank(&run[i - 1]) {
            run.remove(i - 1);
            i -= 1;
        } else {
            break;
        }
    }
    if run.iter().all(|e| matches!(e, Event::Start(_) | Event::End(_))) {
        return;
    }
    out.push(Event::Start(Tag::Paragraph));
    out.extend(run);
    out.push(Event::End(TagEnd::Paragraph));
}

fn is_block(tag: &Tag) -> bool {
    !matches!(
        tag,
        Tag::Emphasis
            | Tag::Strong
            | Tag::Strikethrough
            | Tag::Superscript
            | Tag::Subscript
            | Tag::Link { .. }
            | Tag::Image { .. }
    )
}

/// pulldown-cmark already refuses `$ 5$`, `$5 $` and `$x$5`. What it still
/// takes is text between two prices, like `$5, total 10$` or `$5—$`. An
/// inline equation that starts with a number is kept when it has TeX
/// structure (a command, a group, a sub- or superscript: `$2\sqrt{ab}$`,
/// `$10^3$`), or else when it is only numbers, one-letter variables and
/// arithmetic (`$2x + 3y = 10$`). Anything else is left as text.
fn plausible_inline(tex: &str) -> bool {
    if !tex.starts_with(|c: char| c.is_ascii_digit()) {
        return true;
    }
    if tex.contains(['\\', '{', '^', '_']) {
        return true;
    }
    let arithmetic = tex.chars().all(|c| c.is_ascii_alphanumeric() || c == ' ' || "+-*/=<>().,:;!|'".contains(c));
    let word = tex.split(|c: char| !c.is_ascii_alphabetic()).any(|w| w.len() >= 2);
    arithmetic && !word
}

fn maths_html(tag: &str, tex: &str) -> String {
    let source = escape(tex);
    format!(r#"<{tag} data-mx-maths="{source}"><code>{source}</code></{tag}>"#)
}

fn escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            c => out.push(c),
        }
    }
    out
}

/// Whether `start..end` of a composer draft, in UTF-16 code units as Dart
/// counts them, is prose to the Markdown grammar the draft is sent with:
/// covered by text, and not in fenced or indented code, a code span, a link
/// destination or definition, an autolink, HTML or an equation. Containers
/// such as quotes and lists are parsed as they are when the message goes
/// out, so a fence inside a quote protects its lines. An offset that is out
/// of range or splits a character counts as not prose.
pub(crate) fn prose_at(text: &str, start: usize, end: usize) -> bool {
    let (Some(start), Some(end)) = (byte_offset(text, start), byte_offset(text, end)) else {
        return false;
    };
    if start >= end {
        return false;
    }
    // The first byte of the range not yet seen inside prose text.
    let mut seen = start;
    // For each open element, whether text in it is literal.
    let mut literal: Vec<bool> = Vec::new();
    for (event, range) in Parser::new_ext(text, OPTIONS).into_offset_iter() {
        match event {
            Event::Start(tag) => {
                let inside = literal.last().copied().unwrap_or(false);
                literal.push(inside || literal_tag(&tag));
            }
            Event::End(_) => {
                literal.pop();
            }
            Event::Text(_) if !literal.last().copied().unwrap_or(false) => {
                if range.start <= seen && seen < range.end {
                    seen = range.end;
                }
            }
            _ => {}
        }
        if seen >= end {
            return true;
        }
    }
    false
}

/// Elements whose text is shown or sent as written.
fn literal_tag(tag: &Tag) -> bool {
    matches!(
        tag,
        Tag::CodeBlock(_)
            | Tag::HtmlBlock
            | Tag::MetadataBlock(_)
            | Tag::Link { link_type: LinkType::Autolink | LinkType::Email, .. }
    )
}

/// The byte offset of a UTF-16 offset into `text`, if it falls between
/// characters.
fn byte_offset(text: &str, utf16: usize) -> Option<usize> {
    let mut units = 0;
    for (i, c) in text.char_indices() {
        if units == utf16 {
            return Some(i);
        }
        units += c.len_utf16();
        if units > utf16 {
            return None;
        }
    }
    (units == utf16).then_some(text.len())
}

/// Presentation HTML for a received message that has only a plain body:
/// its explicit equations and fenced code blocks become the same elements
/// as in formatted messages, and everything else is shown exactly as it
/// was written, line breaks included. `None` when it has neither, so the
/// app shows the plain text as before.
pub(crate) fn plain_presentation(body: &str) -> Option<String> {
    let (src, inserted) = math_source(body);
    let mut html = String::new();
    let mut at = 0;
    let mut code: Option<(String, std::ops::Range<usize>, String)> = None;
    let mut found = false;

    // The source between `at` and `start`, escaped; `block` drops the line
    // breaks that separate it from a block element.
    // Offsets are into `src`, whose added backslashes are not shown.
    let gap = |html: &mut String, from: usize, to: usize, before_block: bool, after_block: bool| {
        let source: String = if inserted.iter().any(|p| (from..to).contains(p)) {
            src[from..to].char_indices().filter(|(i, _)| !inserted.contains(&(from + i))).map(|(_, c)| c).collect()
        } else {
            src[from..to].to_owned()
        };
        let mut text = source.as_str();
        if after_block {
            text = text.strip_prefix('\n').unwrap_or(text);
        }
        if before_block {
            text = text.strip_suffix('\n').unwrap_or(text);
        }
        html.push_str(&escape(text).replace('\n', "<br>"));
    };
    let mut last_was_block = false;

    for (event, range) in Parser::new_ext(&src, OPTIONS).into_offset_iter() {
        match event {
            Event::Start(Tag::CodeBlock(CodeBlockKind::Fenced(lang))) if code.is_none() => {
                code = Some((lang.split_whitespace().next().unwrap_or("").to_owned(), range, String::new()));
            }
            Event::Text(t) if code.is_some() => code.as_mut().unwrap().2.push_str(&t),
            Event::End(TagEnd::CodeBlock) if code.is_some() => {
                let (lang, range, text) = code.take().unwrap();
                gap(&mut html, at, range.start, true, last_was_block);
                let class = if lang.is_empty() { String::new() } else { format!(r#" class="language-{}""#, escape(&lang)) };
                html.push_str(&format!("<pre><code{class}>{}</code></pre>", escape(&text)));
                at = range.end;
                last_was_block = true;
                found = true;
            }
            Event::InlineMath(tex) if plausible_inline(&tex) => {
                gap(&mut html, at, range.start, false, last_was_block);
                html.push_str(&maths_html("span", &tex));
                at = range.end;
                last_was_block = false;
                found = true;
            }
            Event::DisplayMath(tex) => {
                gap(&mut html, at, range.start, true, last_was_block);
                html.push_str(&maths_html("div", tex.trim()));
                at = range.end;
                last_was_block = true;
                found = true;
            }
            _ => {}
        }
    }
    if !found {
        return None;
    }
    gap(&mut html, at, src.len(), false, last_was_block);
    Some(html)
}

/// The formatted body to show for a text message: its own HTML when it
/// has some, else presentation HTML for a plain body with equations or
/// fenced code.
pub(crate) fn display_html(body: &str, formatted: Option<&FormattedBody>) -> Option<String> {
    use matrix_sdk::ruma::events::room::message::MessageFormat;
    match formatted {
        Some(f) if f.format == MessageFormat::Html => Some(f.body.clone()),
        _ => plain_presentation(body),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use matrix_sdk::ruma::html::{sanitize_html, HtmlSanitizerMode, RemoveReplyFallback};

    fn formatted(body: &str) -> Option<String> {
        let content = text_message(body.to_owned());
        assert_eq!(content.body, body, "the plain body keeps the Markdown as typed");
        content.formatted.map(|f| f.body)
    }

    /// What the timeline hands the app after its sanitizer has run.
    fn sanitized(html: &str) -> String {
        sanitize_html(html, HtmlSanitizerMode::Compat, RemoveReplyFallback::Yes)
    }

    #[test]
    fn message_format_inline_math_is_a_maths_span() {
        let html = formatted("Area is $\\pi r^2$ here").unwrap();
        assert_eq!(html, r#"Area is <span data-mx-maths="\pi r^2"><code>\pi r^2</code></span> here"#);
        assert_eq!(sanitized(&html), html, "the sanitizer keeps data-mx-maths");
    }

    #[test]
    fn message_format_display_math_is_a_maths_div_outside_paragraphs() {
        let body = "Roots:\n$$\n\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}\n$$\nand a matrix\n\n$$\\begin{pmatrix}1&2\\\\3&4\\end{pmatrix}$$";
        let html = formatted(body).unwrap();
        assert_eq!(
            html,
            "<p>Roots:</p>\n\
             <div data-mx-maths=\"\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}\"><code>\\frac{-b \\pm \\sqrt{b^2-4ac}}{2a}</code></div>\n\
             <p>and a matrix</p>\n\
             <div data-mx-maths=\"\\begin{pmatrix}1&amp;2\\\\3&amp;4\\end{pmatrix}\"><code>\\begin{pmatrix}1&amp;2\\\\3&amp;4\\end{pmatrix}</code></div>"
        );
        let clean = sanitized(&html);
        assert!(clean.contains(r#"<div data-mx-maths="\frac{-b \pm \sqrt{b^2-4ac}}{2a}">"#), "{clean}");
        assert!(clean.contains("data-mx-maths=\"\\begin{pmatrix}1&amp;2"), "{clean}");
    }

    #[test]
    fn message_format_text_after_display_math_starts_cleanly() {
        let html = formatted("Rows: $$a$$ and $b$").unwrap();
        assert_eq!(
            html,
            "<p>Rows: </p>\n<div data-mx-maths=\"a\"><code>a</code></div>\n\
             <p>and <span data-mx-maths=\"b\"><code>b</code></span></p>"
        );
    }

    #[test]
    fn message_format_aligned_rows_keep_their_line_breaks() {
        let body = "$$\n\\begin{aligned}\na &= b + c \\\\\nd &= e\n\\end{aligned}\n$$";
        let html = formatted(body).unwrap();
        assert!(html.starts_with("<div data-mx-maths=\"\\begin{aligned}\na &amp;= b + c \\\\\nd &amp;= e\n\\end{aligned}\">"), "{html}");
    }

    #[test]
    fn message_format_currency_and_escaped_dollars_stay_text() {
        // No equation: Ruma's own formatter, which sends plain text as is.
        assert_eq!(formatted("It costs $5 or $10 today"), None);
        assert_eq!(formatted("I have $20 and you have $30."), None);
        // Prose between two prices is not an equation.
        assert_eq!(formatted("price $5, total 10$ ok"), None);
        // An escaped dollar next to a real equation.
        let html = formatted("Pay \\$5 for $x^2$ and $10 later").unwrap();
        assert_eq!(html, r#"Pay $5 for <span data-mx-maths="x^2"><code>x^2</code></span> and $10 later"#);
        // Arithmetic that starts with a number is still an equation.
        assert!(formatted("$2x + 3y = 10 \\cdot 3$").unwrap().contains("data-mx-maths=\"2x + 3y = 10 \\cdot 3\""));
    }

    /// `prose_at` for the first `:joy:` in `text`.
    fn joy_is_prose(text: &str) -> bool {
        let at = text.find(":joy:").expect("a :joy: in the draft");
        let start = text[..at].encode_utf16().count();
        prose_at(text, start, start + 5)
    }

    #[test]
    fn message_format_prose_at_takes_text_in_containers() {
        for text in [
            ":joy:",
            "so funny :joy:",
            "> quoted :joy:",
            "- item :joy:",
            "> - nested :joy:",
            "*stressed :joy:*",
            "[label :joy:](https://example.com)",
            "a :smiley_cat: :joy:",
            "\u{1F602}\u{1F44D}\u{1F3FD} :joy:",
            "```\ncode\n```\n:joy:",
            "> ~~~\n> code\n> ~~~\n> :joy:",
            "`x` :joy:",
        ] {
            assert!(joy_is_prose(text), "{text:?}");
        }
    }

    #[test]
    fn message_format_prose_at_refuses_code_links_and_equations() {
        for text in [
            "`a :joy:`",
            "``a ` :joy:``",
            "```\n:joy:",
            "```\n:joy:\n```",
            "~~~\n:joy:",
            "> ~~~\n> :joy:",
            ">~~~\n>:joy:",
            "- ```\n  :joy:",
            "1. > ~~~\n   > :joy:",
            "    :joy:",
            "text\n\n    :joy:",
            "[a](https://x.y/:joy:)",
            "[a](<https://x.y/ :joy:>)",
            "[a]: https://x.y/:joy:",
            "<https://x.y/:joy:>",
            "<div>\n:joy:\n</div>",
            "$x :joy:$",
            "$$\n:joy:\n$$",
        ] {
            assert!(!joy_is_prose(text), "{text:?}");
        }
    }

    #[test]
    fn message_format_prose_at_counts_utf16_and_refuses_bad_ranges() {
        let text = "\u{1F602} :joy:";
        assert!(prose_at(text, 3, 8));
        // Inside the surrogate pair, past the end, or empty.
        assert!(!prose_at(text, 1, 8));
        assert!(!prose_at(text, 3, 9));
        assert!(!prose_at(text, 3, 3));
    }

    #[test]
    fn message_format_dollars_in_code_stay_literal() {
        let html = formatted("Use `$x$` and\n\n```python\nprice = '$5'  # $x$\n```").unwrap();
        // No equation, so this is Ruma's own HTML, trailing newline and all.
        assert_eq!(html, "<p>Use <code>$x$</code> and</p>\n<pre><code class=\"language-python\">price = '$5'  # $x$\n</code></pre>\n");
        assert!(!html.contains("data-mx-maths"));
        let clean = sanitized(&html);
        assert!(clean.contains(r#"<code class="language-python">"#), "the sanitizer keeps the fence's tag: {clean}");
    }

    #[test]
    fn message_format_code_with_math_elsewhere_keeps_fence_tag() {
        let html = formatted("$a$\n\n```js\nconst x = `${a}$`;\n```").unwrap();
        assert!(html.starts_with(r#"<p><span data-mx-maths="a"><code>a</code></span></p>"#), "{html}");
        assert!(html.contains("<pre><code class=\"language-js\">const x = `${a}$`;\n</code></pre>"), "{html}");
    }

    #[test]
    fn message_format_markdown_and_mentions_alongside_math() {
        let body = "**Hi** [Alice](https://matrix.to/#/@alice:switchboard.internal), $e^{i\\pi}+1=0$";
        let html = formatted(body).unwrap();
        assert_eq!(
            html,
            "<strong>Hi</strong> <a href=\"https://matrix.to/#/@alice:switchboard.internal\">Alice</a>, \
             <span data-mx-maths=\"e^{i\\pi}+1=0\"><code>e^{i\\pi}+1=0</code></span>"
        );
        // Without math, Ruma's formatter as before.
        assert_eq!(formatted("**bold** text").as_deref(), Some("<strong>bold</strong> text"));
    }

    #[test]
    fn message_format_attribute_is_escaped() {
        let html = formatted("$a<b \"q\"$").unwrap();
        assert_eq!(html, r#"<span data-mx-maths="a&lt;b &quot;q&quot;"><code>a&lt;b &quot;q&quot;</code></span>"#);
        assert_eq!(sanitized(&html).matches("data-mx-maths").count(), 1);
    }

    #[test]
    fn message_format_plain_bodies_with_math_or_fences_get_presentation_html() {
        assert_eq!(plain_presentation("just text, $5 and $10\nline two"), None);
        assert_eq!(plain_presentation("`$x$` in code only"), None);

        let html = plain_presentation("Energy <is> $E=mc^2$, *not* bold\nnext line").unwrap();
        assert_eq!(
            html,
            "Energy &lt;is&gt; <span data-mx-maths=\"E=mc^2\"><code>E=mc^2</code></span>, *not* bold<br>next line"
        );

        let html = plain_presentation("Look:\n```python\ndef f(x):\n    return '$x$'\n```\nthen\n$$\\sqrt{2}$$\nend").unwrap();
        assert_eq!(
            html,
            "Look:<pre><code class=\"language-python\">def f(x):\n    return &#39;$x$&#39;\n</code></pre>then\
             <div data-mx-maths=\"\\sqrt{2}\"><code>\\sqrt{2}</code></div>end"
        );
        let clean = sanitized(&html);
        assert!(clean.contains("language-python") && clean.contains("data-mx-maths"), "{clean}");

        // An untagged fence has no class.
        assert_eq!(plain_presentation("```\nx = 1\n```").unwrap(), "<pre><code>x = 1\n</code></pre>");
    }

    #[test]
    fn message_format_display_math_keeps_paragraphs_balanced() {
        let html = formatted("**Before $$x$$ after** and [a $$y$$ b](https://example.org)").unwrap();
        assert_eq!(
            html,
            "<p><strong>Before </strong></p>\n<div data-mx-maths=\"x\"><code>x</code></div>\n\
             <p><strong>after</strong> and <a href=\"https://example.org\">a </a></p>\n\
             <div data-mx-maths=\"y\"><code>y</code></div>\n\
             <p><a href=\"https://example.org\">b</a></p>"
        );
        assert_eq!(sanitized(&html).matches("<strong>").count(), 2, "{html}");
    }

    #[test]
    fn message_format_numbers_with_tex_structure_are_equations() {
        let html = formatted("Mean $2\\sqrt{ab}$ and $x^2$, $10^3$").unwrap();
        assert_eq!(html.matches("data-mx-maths").count(), 3, "{html}");
        assert!(html.contains(r#"data-mx-maths="2\sqrt{ab}""#), "{html}");
    }

    #[test]
    fn message_format_a_rejected_price_frees_the_next_equation() {
        let html = formatted("Tickets $5—$x^2$ each").unwrap();
        assert_eq!(html, r#"Tickets $5—<span data-mx-maths="x^2"><code>x^2</code></span> each"#);
        let html = formatted("price $5, total 10$ then $y$").unwrap();
        assert_eq!(html, r#"price $5, total 10$ then <span data-mx-maths="y"><code>y</code></span>"#);
        // The same for plain bodies, with no added backslash showing.
        assert_eq!(
            plain_presentation("Tickets $5—$x^2$ each\n\\$3").unwrap(),
            r#"Tickets $5—<span data-mx-maths="x^2"><code>x^2</code></span> each<br>\$3"#
        );
        assert_eq!(plain_presentation("$5—$ and more"), None);
    }

    #[test]
    fn message_format_plain_bodies_keep_blank_lines_around_blocks() {
        assert_eq!(
            plain_presentation("Look:\n\n```\nx\n```\n\nthen").unwrap(),
            "Look:<br><pre><code>x\n</code></pre><br>then"
        );
    }

    #[test]
    fn message_format_timeline_prefers_the_messages_own_html() {
        let own = FormattedBody::html("<b>$x$</b>");
        assert_eq!(display_html("$x$", Some(&own)).as_deref(), Some("<b>$x$</b>"));
        assert!(display_html("$x$", None).unwrap().contains("data-mx-maths=\"x\""));
        assert_eq!(display_html("hello", None), None);
    }
}
