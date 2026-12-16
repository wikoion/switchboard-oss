// Message text: the safe subset of Matrix HTML that bridges produce, links
// in plain text, mention pills, equations and code blocks.

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_math_fork/flutter_math.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'package:re_highlight/languages/bash.dart';
import 'package:re_highlight/languages/c.dart';
import 'package:re_highlight/languages/cpp.dart';
import 'package:re_highlight/languages/css.dart';
import 'package:re_highlight/languages/dart.dart';
import 'package:re_highlight/languages/go.dart';
import 'package:re_highlight/languages/java.dart';
import 'package:re_highlight/languages/javascript.dart';
import 'package:re_highlight/languages/json.dart';
import 'package:re_highlight/languages/kotlin.dart';
import 'package:re_highlight/languages/python.dart';
import 'package:re_highlight/languages/ruby.dart';
import 'package:re_highlight/languages/rust.dart';
import 'package:re_highlight/languages/sql.dart';
import 'package:re_highlight/languages/swift.dart';
import 'package:re_highlight/languages/typescript.dart';
import 'package:re_highlight/languages/xml.dart';
import 'package:re_highlight/languages/yaml.dart';
import 'package:re_highlight/re_highlight.dart';
import 'package:re_highlight/styles/github-dark.dart';
import 'package:re_highlight/styles/github.dart';
import 'package:url_launcher/url_launcher.dart';

import 'emoji.dart';

/// One run of text with its styling.
class Run {
  const Run(
    this.text, {
    this.bold = false,
    this.italic = false,
    this.strike = false,
    this.code = false,
    this.quote = false,
    this.link,
    this.mention,
    this.math,
  });

  final String text;
  final bool bold;
  final bool italic;
  final bool strike;
  final bool code;
  final bool quote;
  final String? link;

  /// The user ID of a matrix.to pill.
  final String? mention;

  /// The LaTeX source of an inline equation; [text] is its fallback.
  final String? math;

  @override
  String toString() => [
        text,
        if (bold) 'b',
        if (italic) 'i',
        if (strike) 's',
        if (code) 'code',
        if (quote) 'quote',
        if (link != null) 'link',
        if (mention != null) '@$mention',
        if (math != null) 'math',
      ].join('|');
}

/// A message is a list of blocks: styled text, display equations and code.
sealed class Block {
  const Block();
}

/// Styled text, with inline equations among its runs.
final class TextBlock extends Block {
  const TextBlock(this.runs);
  final List<Run> runs;

  @override
  String toString() => 'text(${runs.join(', ')})';
}

/// A display equation (`<div data-mx-maths>`).
final class MathBlock extends Block {
  const MathBlock(this.tex);
  final String tex;

  @override
  String toString() => 'math($tex)';
}

/// A code block (`<pre><code class="language-…">`), kept exactly as sent.
final class CodeBlock extends Block {
  const CodeBlock(this.code, {this.language});
  final String code;

  /// The fence's language tag, if it had one.
  final String? language;

  @override
  String toString() => 'code(${language ?? ''}: $code)';
}

/// A line break the message has (`<br>`), as opposed to the newline that
/// separates block elements: it is kept at the edge of a text block.
final class _Break extends Run {
  const _Break() : super('\n');
}

/// The text of a `<pre>`, with `<br>` as a newline.
String _preText(dom.Node node) => switch (node) {
      dom.Text() => node.text,
      dom.Element(localName: 'br') => '\n',
      _ => node.nodes.map(_preText).join(),
    };

final _url = RegExp(r'''\bhttps?://[^\s<>"']+[^\s<>"'.,;:!?)\]]''', caseSensitive: false);

/// Splits plain text into runs, marking URLs as links.
List<Run> linkify(String text) {
  final out = <Run>[];
  var at = 0;
  for (final m in _url.allMatches(text)) {
    if (m.start > at) out.add(Run(text.substring(at, m.start)));
    out.add(Run(m[0]!, link: m[0]));
    at = m.end;
  }
  if (at < text.length) out.add(Run(text.substring(at)));
  return out;
}

/// The user ID a matrix.to link points at, if it is a user.
String? mentionTarget(String href) {
  const prefix = 'https://matrix.to/#/';
  if (!href.startsWith(prefix)) return null;
  // Clients may percent-encode the user ID, @ included.
  final String rest;
  try {
    rest = Uri.decodeComponent(href.substring(prefix.length));
  } on ArgumentError {
    return null;
  }
  final id = rest.split(RegExp(r'[/?]')).first;
  return id.startsWith('@') && id.contains(':') ? id : null;
}

/// Parses Matrix HTML into blocks. Code blocks are taken whole as text
/// before anything else, so nothing in them becomes a link or an equation;
/// equations come only from `data-mx-maths` elements. Unknown tags keep
/// their text; the reply fallback (`mx-reply`) is dropped, as the app draws
/// replies itself.
List<Block> parseBlocks(String source) {
  final blocks = <Block>[];
  var out = <Run>[];
  final root = html.parseFragment(source);
  // The newline that follows `<br>` in the source, as in `<br />\n`, is
  // only formatting.
  var afterBreak = false;

  void add(String text, _Style s) {
    if (afterBreak && text.startsWith('\n')) text = text.substring(1);
    afterBreak = false;
    if (text.isEmpty) return;
    if (s.link != null || s.code) {
      out.add(s.run(text));
    } else {
      for (final r in linkify(text)) {
        out.add(r.link != null ? s.withLink(r.link!).run(r.text) : s.run(r.text));
      }
    }
  }

  void newline() {
    if (out.isNotEmpty && !out.last.text.endsWith('\n')) out.add(const Run('\n'));
  }

  bool blank(Run r) => r is! _Break && r.math == null && r.text.trim().isEmpty && r.text.contains('\n');

  // Ends the text block in progress, without the newlines block elements
  // and source formatting leave at either end; the message's own line
  // breaks stay.
  void flush() {
    while (out.isNotEmpty && blank(out.last)) {
      out.removeLast();
    }
    while (out.isNotEmpty && blank(out.first)) {
      out.removeAt(0);
    }
    if (out.isNotEmpty) blocks.add(TextBlock(out));
    out = <Run>[];
  }

  void walk(dom.Node node, _Style s) {
    if (node is dom.Text) {
      add(node.text, s);
      return;
    }
    if (node is! dom.Element) {
      for (final c in node.nodes) {
        walk(c, s);
      }
      return;
    }
    afterBreak = false;
    final tag = node.localName;
    final tex = node.attributes['data-mx-maths'];
    if (tex != null && (tag == 'div' || tag == 'span')) {
      if (tag == 'div') {
        flush();
        blocks.add(MathBlock(tex));
      } else {
        out.add(s.run(node.text).withMath(tex));
      }
      return;
    }
    switch (tag) {
      case 'mx-reply':
        return;
      case 'pre':
        flush();
        final code = node.querySelector('code');
        final language = code?.classes
            .where((c) => c.startsWith('language-') && c.length > 'language-'.length)
            .map((c) => c.substring('language-'.length))
            .firstOrNull;
        final text = _preText(node);
        blocks.add(CodeBlock(text.endsWith('\n') ? text.substring(0, text.length - 1) : text, language: language));
        return;
      case 'br':
        out.add(const _Break());
        afterBreak = true;
        return;
      case 'li':
        newline();
        final parent = node.parent;
        final bullet = parent?.localName == 'ol' ? '${parent!.children.indexOf(node) + 1}. ' : '• ';
        add(bullet, s);
        for (final c in node.nodes) {
          walk(c, s);
        }
        newline();
        return;
    }
    final next = switch (tag) {
      'b' || 'strong' => s.copy(bold: true),
      'i' || 'em' => s.copy(italic: true),
      's' || 'del' || 'strike' => s.copy(strike: true),
      'code' => s.copy(code: true),
      'blockquote' => s.copy(quote: true),
      'a' => s.withLink(node.attributes['href'] ?? ''),
      _ => s,
    };
    final block = const {'p', 'div', 'blockquote', 'ul', 'ol', 'h1', 'h2', 'h3', 'h4', 'h5', 'h6'}.contains(tag);
    if (block) newline();
    for (final c in node.nodes) {
      walk(c, next);
    }
    if (block) newline();
  }

  walk(root, const _Style());
  flush();
  return blocks;
}

/// The blocks a message shows: its formatted HTML when it has some,
/// otherwise its plain text with links found.
List<Block> messageBlocks(String body, String? html) => html == null ? [TextBlock(linkify(body))] : parseBlocks(html);

/// The web link to preview under a message: the first one it shows as a
/// link, so nothing inside code or an equation counts, nor a mention.
String? previewLink(String body, String? html) {
  for (final b in messageBlocks(body, html)) {
    if (b is! TextBlock) continue;
    for (final r in b.runs) {
      final link = r.link;
      if (link == null || r.code || r.math != null) continue;
      final scheme = Uri.tryParse(link)?.scheme;
      if (scheme == 'https' || scheme == 'http') return link;
    }
  }
  return null;
}

/// Parses Matrix HTML into runs: [parseBlocks] with its blocks one after
/// another, code as code runs and equations as their source.
List<Run> parseHtml(String source) {
  final out = <Run>[];
  for (final b in parseBlocks(source)) {
    if (out.isNotEmpty) out.add(const Run('\n'));
    switch (b) {
      case TextBlock(:final runs):
        out.addAll(runs);
      case MathBlock(:final tex):
        out.add(Run(tex, math: tex));
      case CodeBlock(:final code):
        out.add(Run(code, code: true));
    }
  }
  return out;
}

class _Style {
  const _Style({
    this.bold = false,
    this.italic = false,
    this.strike = false,
    this.code = false,
    this.quote = false,
    this.link,
  });
  final bool bold, italic, strike, code, quote;
  final String? link;

  _Style copy({bool? bold, bool? italic, bool? strike, bool? code, bool? quote}) => _Style(
        bold: bold ?? this.bold,
        italic: italic ?? this.italic,
        strike: strike ?? this.strike,
        code: code ?? this.code,
        quote: quote ?? this.quote,
        link: link,
      );

  _Style withLink(String href) =>
      _Style(bold: bold, italic: italic, strike: strike, code: code, quote: quote, link: href);

  Run run(String text) {
    final target = link == null ? null : mentionTarget(link!);
    return Run(
      text,
      bold: bold,
      italic: italic,
      strike: strike,
      code: code,
      quote: quote,
      link: target == null ? link : null,
      mention: target,
    );
  }
}

extension on Run {
  Run withMath(String tex) =>
      Run(text, bold: bold, italic: italic, strike: strike, quote: quote, link: link, mention: mention, math: tex);
}

// Code highlighting.

/// The grammars code blocks are highlighted with, by the name a fence tag
/// or detection gives. Each has its usual aliases too (py, js, ts, sh…).
final Map<String, Mode> _grammars = {
  'python': langPython,
  'javascript': langJavascript,
  'typescript': langTypescript,
  'json': langJson,
  'bash': langBash,
  'rust': langRust,
  'dart': langDart,
  'swift': langSwift,
  'kotlin': langKotlin,
  'go': langGo,
  'java': langJava,
  'c': langC,
  'cpp': langCpp,
  'sql': langSql,
  'yaml': langYaml,
  'xml': langXml,
  'css': langCss,
  'ruby': langRuby,
};

final Highlight _highlighter = Highlight()
  ..registerLanguages(_grammars)
  ..registerAliases(['html', 'svg', 'plist'], 'xml')
  ..registerAliases(['shell', 'zsh'], 'bash');

/// Longest code that is highlighted, and longest that detection is tried
/// on: detection runs every grammar over the code.
const maxHighlightLength = 20000;
const maxDetectLength = 4000;

/// The language detection is sure of, or null when no grammar clearly
/// beats every other one: a short or ambiguous snippet stays plain. That
/// includes code that is as good in a related grammar, such as C that is
/// also C++, or JavaScript that is also TypeScript.
String? detectLanguage(String code) {
  if (code.trim().isEmpty || code.length > maxDetectLength) return null;
  final scores = <String, num>{
    for (final name in _grammars.keys)
      name: switch (_highlighter.highlight(code: code, language: name, ignoreIllegals: false)) {
        final r when r.illegal => 0,
        final r => r.relevance,
      },
  };
  final ranked = scores.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
  final best = ranked.first;
  final second = ranked.length > 1 ? ranked[1].value : 0;
  if (best.value < 5 || best.value - second < 2 || best.value < second * 1.5) return null;
  return best.key;
}

/// Whether a fence tag names a grammar the app has.
bool hasGrammar(String tag) => _highlighter.getLanguage(tag) != null;

/// What a code block shows: its label (the tag as written, or the language
/// detected) and the language it is coloured as, if any.
({String? label, String? language}) codeLanguage(CodeBlock block) {
  final tag = block.language;
  if (tag != null && tag.isNotEmpty) {
    return (label: tag, language: hasGrammar(tag) && block.code.length <= maxHighlightLength ? tag : null);
  }
  final found = detectLanguage(block.code);
  return (label: found, language: found);
}

final _spans = <String, TextSpan>{};

/// The code as coloured spans, with recent results kept since messages
/// rebuild often.
TextSpan highlightedCode(String code, String language, TextStyle base, {required bool dark}) {
  final key = '$dark\u0000$language\u0000$code';
  final hit = _spans.remove(key);
  if (hit != null) return _spans[key] = hit;
  final renderer = TextSpanRenderer(base, dark ? githubDarkTheme : githubTheme);
  _highlighter.highlight(code: code, language: language).render(renderer);
  final span = renderer.span ?? TextSpan(text: code, style: base);
  if (_spans.length >= 64) _spans.remove(_spans.keys.first);
  return _spans[key] = span;
}

const _mono = TextStyle(fontFamily: 'Menlo', fontFamilyFallback: ['Courier', emojiFontFamily]);

/// Longest equation the app tries to typeset; longer ones show their source.
const maxMathLength = 2000;

const _mathSettings = TexParserSettings(strict: Strict.ignore, maxExpand: 200);

/// Renders a message body: formatted HTML when the event has it, otherwise
/// plain text with links found.
class MessageText extends StatefulWidget {
  const MessageText({super.key, required this.body, this.html, required this.style, required this.own});

  final String body;
  final String? html;
  final TextStyle style;
  final bool own;

  @override
  State<MessageText> createState() => _MessageTextState();
}

class _MessageTextState extends State<MessageText> {
  final _recognizers = <TapGestureRecognizer>[];

  void _clear() {
    for (final r in _recognizers) {
      r.dispose();
    }
    _recognizers.clear();
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    _clear();
    final scheme = Theme.of(context).colorScheme;
    final linkColor = widget.own ? Colors.white : scheme.primary;
    final blocks = messageBlocks(widget.body, widget.html);
    if (blocks.isEmpty) return _text(const [], linkColor, scheme);
    if (blocks case [TextBlock(:final runs)]) return _text(runs, linkColor, scheme);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (final (i, b) in blocks.indexed)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 6),
            child: switch (b) {
              TextBlock(:final runs) => _text(runs, linkColor, scheme),
              MathBlock(:final tex) => DisplayMath(tex: tex, style: widget.style),
              CodeBlock() => CodeBlockView(block: b),
            },
          ),
      ],
    );
  }

  Widget _text(List<Run> runs, Color linkColor, ColorScheme scheme) => Text.rich(
        TextSpan(
          // The emoji font after the fallbacks this text would inherit.
          style: widget.style.merge(emojiFallbackFor(DefaultTextStyle.of(context).style.merge(widget.style))),
          children: [
            for (final r in runs) _span(r, linkColor, scheme),
          ],
        ),
      );

  InlineSpan _span(Run r, Color linkColor, ColorScheme scheme) {
    if (r.math case final tex?) {
      final link = r.link;
      final math = InlineMath(tex: tex, style: widget.style);
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: link == null
            ? math
            : Semantics(
                link: true,
                child: GestureDetector(onTap: () => _open(link), behavior: HitTestBehavior.opaque, child: math),
              ),
      );
    }
    var style = TextStyle(
      fontWeight: r.bold || r.mention != null ? FontWeight.w700 : null,
      fontStyle: r.italic || r.quote ? FontStyle.italic : null,
      decoration: r.strike ? TextDecoration.lineThrough : (r.link != null ? TextDecoration.underline : null),
      decorationColor: linkColor,
      color: r.link != null || r.mention != null ? linkColor : null,
      fontFamily: r.code ? 'Menlo' : null,
      fontFamilyFallback: r.code ? const ['Courier', emojiFontFamily] : null,
      backgroundColor: r.code ? (widget.own ? Colors.white24 : scheme.surfaceContainerHigh) : null,
    );
    if (r.quote) style = style.copyWith(color: widget.own ? Colors.white70 : scheme.onSurfaceVariant);
    final link = r.link;
    TapGestureRecognizer? tap;
    if (link != null) _recognizers.add(tap = TapGestureRecognizer()..onTap = () => _open(link));
    final parts = emojiSpans(r.text, recognizer: tap);
    if (parts != null) return TextSpan(style: style, children: parts);
    return TextSpan(text: r.text, style: style, recognizer: tap);
  }

  Future<void> _open(String link) async {
    final uri = Uri.tryParse(link);
    if (uri == null || !(uri.scheme == 'https' || uri.scheme == 'http' || uri.scheme == 'mailto')) return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }
}

/// The source of an equation that can't be typeset, as it was written.
class MathSource extends StatelessWidget {
  const MathSource({super.key, required this.tex, required this.display, required this.style});
  final String tex;
  final bool display;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final fence = display ? r'$$' : r'$';
    return Text('$fence$tex$fence', style: style.merge(_mono), softWrap: false);
  }
}

Widget _typeset(String tex, {required bool display, required TextStyle style}) {
  if (tex.trim().isEmpty || tex.length > maxMathLength) {
    return MathSource(tex: tex, display: display, style: style);
  }
  return Math.tex(
    tex,
    mathStyle: display ? MathStyle.display : MathStyle.text,
    textStyle: style,
    settings: _mathSettings,
    onErrorFallback: (_) => MathSource(tex: tex, display: display, style: style),
  );
}

/// An equation in a line of text. A wide one scrolls rather than
/// overflowing the bubble.
class InlineMath extends StatelessWidget {
  const InlineMath({super.key, required this.tex, required this.style});
  final String tex;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: _typeset(tex, display: false, style: style),
      );
}

/// An equation on its own line, scrolling sideways when wider than the
/// bubble.
class DisplayMath extends StatelessWidget {
  const DisplayMath({super.key, required this.tex, required this.style});
  final String tex;
  final TextStyle style;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: _typeset(tex, display: true, style: style),
        ),
      );
}

/// A code block: monospaced, indentation kept, scrolling sideways rather
/// than wrapping, coloured when its language is known, with the language
/// over it.
class CodeBlockView extends StatelessWidget {
  const CodeBlockView({super.key, required this.block});
  final CodeBlock block;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final theme = dark ? githubDarkTheme : githubTheme;
    final root = theme['root']!;
    final base = _mono.copyWith(fontSize: 14, height: 1.35, color: root.color);
    final (:label, :language) = codeLanguage(block);
    final span = withEmojiFont(language == null
        ? TextSpan(text: block.code, style: base)
        : highlightedCode(block.code, language, base, dark: dark));
    return Container(
      decoration: BoxDecoration(
        color: root.backgroundColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: root.color!.withValues(alpha: 0.15)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (label != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
              child: Text(
                label,
                style: TextStyle(fontSize: 12, color: root.color!.withValues(alpha: 0.7), fontWeight: FontWeight.w600),
              ),
            ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: EdgeInsets.fromLTRB(10, label == null ? 8 : 4, 10, 8),
            child: Text.rich(span, softWrap: false),
          ),
        ],
      ),
    );
  }
}
