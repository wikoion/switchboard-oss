// Emoji on Linux: the catalog behind the picker and the composer's colon
// shortcodes, and the colour emoji font the app ships and loads itself.
// Both live in the bundle's data/emoji (see linux/CMakeLists.txt and
// linux/emoji/), so no other platform carries them.

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../rust/api/compose.dart';

/// The bundled Noto Color Emoji, as the app registers it. Text that can
/// show emoji lists it as a fallback; where it was never loaded (any
/// platform but Linux) the name matches no font and changes nothing.
const emojiFontFamily = 'Switchboard Emoji';
const emojiFallback = [emojiFontFamily];

/// [style]'s fallback fonts with the emoji font after them, for merging
/// into it. Flutter's Linux text theme lists likely system fonts as
/// fallbacks; they stay, and come first.
TextStyle emojiFallbackFor(TextStyle? style) =>
    TextStyle(fontFamilyFallback: [...?style?.fontFamilyFallback, emojiFontFamily]);

/// Whether the bundled emoji font is registered: on Linux, once
/// [loadLinuxEmoji] has loaded it.
bool get emojiFontLoaded => _emojiFontLoaded;
var _emojiFontLoaded = false;

@visibleForTesting
set debugEmojiFontLoaded(bool loaded) => _emojiFontLoaded = loaded;

const _emojiStyle = TextStyle(fontFamily: emojiFontFamily);

/// Single code points shown as emoji with no variation selector
/// (Emoji_Presentation=Yes) below U+1F000.
const _bmpEmoji = {
  0x231A, 0x231B, 0x23E9, 0x23EA, 0x23EB, 0x23EC, 0x23F0, 0x23F3, 0x25FD, 0x25FE, //
  0x2614, 0x2615, 0x2648, 0x2649, 0x264A, 0x264B, 0x264C, 0x264D, 0x264E, 0x264F,
  0x2650, 0x2651, 0x2652, 0x2653, 0x267F, 0x2693, 0x26A1, 0x26AA, 0x26AB, 0x26BD,
  0x26BE, 0x26C4, 0x26C5, 0x26CE, 0x26D4, 0x26EA, 0x26F2, 0x26F3, 0x26F5, 0x26FA,
  0x26FD, 0x2705, 0x270A, 0x270B, 0x2728, 0x274C, 0x274E, 0x2753, 0x2754, 0x2755,
  0x2757, 0x2795, 0x2796, 0x2797, 0x27B0, 0x27BF, 0x2B1B, 0x2B1C, 0x2B50, 0x2B55,
};

/// Whether one grapheme is an emoji: a pictograph, flag or skin tone from
/// U+1F000 up, anything asked for as emoji (U+FE0F) or a keycap, or a
/// symbol that is shown as emoji by default. A bare digit, `#`, `©` or ☺
/// is text.
bool isEmojiGrapheme(String grapheme) {
  final runes = grapheme.runes;
  for (final r in runes) {
    if ((r >= 0x1F000 && r <= 0x1FAFF) || r == 0xFE0F || r == 0x20E3) return true;
  }
  return runes.length == 1 && _bmpEmoji.contains(runes.first);
}

/// [text] split into runs with each emoji set in the bundled font, or null
/// when that changes nothing (no emoji, or no bundled font). The emoji font
/// only follows the theme's Linux fallbacks, so text glyphs such as digits
/// and spaces never come from it. But DejaVu Sans, one of those fallbacks,
/// has monochrome glyphs for the emoticons and would draw 😂 and its like
/// itself. Every run carries [recognizer], so a link stays a link across
/// its emoji.
List<TextSpan>? emojiSpans(String text, {GestureRecognizer? recognizer}) {
  if (!_emojiFontLoaded || !text.codeUnits.any((c) => c >= 0x231A)) return null;
  final spans = <TextSpan>[];
  final run = StringBuffer();
  var inEmoji = false;
  void flush() {
    if (run.isEmpty) return;
    spans.add(TextSpan(text: run.toString(), style: inEmoji ? _emojiStyle : null, recognizer: recognizer));
    run.clear();
  }

  for (final g in text.characters) {
    final emoji = isEmojiGrapheme(g);
    if (emoji != inEmoji) {
      flush();
      inEmoji = emoji;
    }
    run.write(g);
  }
  flush();
  return spans.any((s) => s.style != null) ? spans : null;
}

/// [text] in [style] as one span, with its emoji in the bundled font.
TextSpan emojiText(String text, {TextStyle? style}) {
  final parts = emojiSpans(text);
  return parts == null ? TextSpan(text: text, style: style) : TextSpan(style: style, children: parts);
}

/// [span] with the emoji in its text set in the bundled font, for spans
/// built elsewhere (highlighted code).
TextSpan withEmojiFont(TextSpan span) {
  if (!_emojiFontLoaded) return span;
  final text = span.text;
  final parts = text == null ? null : emojiSpans(text, recognizer: span.recognizer);
  final children = span.children;
  if (parts == null && children == null) return span;
  return TextSpan(
    style: span.style,
    recognizer: parts == null ? span.recognizer : null,
    semanticsLabel: span.semanticsLabel,
    text: parts == null ? text : null,
    children: [
      ...?parts,
      for (final c in children ?? const <InlineSpan>[]) c is TextSpan ? withEmojiFont(c) : c,
    ],
  );
}

/// The composer's controller: draws the draft's emoji in the bundled font
/// as messages do, except while an input method is composing.
class EmojiTextEditingController extends TextEditingController {
  EmojiTextEditingController({super.text});

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final parts = withComposing && value.isComposingRangeValid ? null : emojiSpans(text);
    if (parts == null) return super.buildTextSpan(context: context, style: style, withComposing: withComposing);
    return TextSpan(style: style, children: parts);
  }
}

class EmojiEntry {
  const EmojiEntry({
    required this.category,
    required this.emoji,
    required this.label,
    required this.aliases,
    this.tones = const [],
    this.pairs = const [],
  });

  final int category;

  /// The full sequence, with any joiners and variation selectors.
  final String emoji;
  final String label;

  /// Shortcode names without colons: `joy`, `flag-gb`, `+1`.
  final List<String> aliases;

  /// The light to dark skin-tone variants, or empty.
  final List<String> tones;

  /// For two people who can each take a tone, all 25 pairs: the first
  /// person's tone (light to dark) major, then the second's. Else empty.
  final List<String> pairs;

  String inTone(int? tone) => tone != null && tones.isNotEmpty ? tones[tone] : emoji;
}

class EmojiCatalog {
  EmojiCatalog(this.categories, this.entries)
      : _byAlias = {
          for (final e in entries.reversed)
            for (final a in e.aliases) a: e.emoji,
        };

  /// Reads `linux/emoji/catalog.json` (see make_catalog.py there).
  factory EmojiCatalog.parse(String source) {
    final json = jsonDecode(source) as Map<String, dynamic>;
    return EmojiCatalog(
      List<String>.from(json['categories'] as List),
      [
        for (final row in json['emoji'] as List)
          EmojiEntry(
            category: row[0] as int,
            emoji: row[1] as String,
            label: row[2] as String,
            aliases: List<String>.from(row[3] as List),
            tones: row.length > 4 ? List<String>.from(row[4] as List) : const [],
            pairs: row.length > 5 ? List<String>.from(row[5] as List) : const [],
          ),
      ],
    );
  }

  /// The catalog the app loaded at start, or null where there is none.
  static EmojiCatalog? instance;

  final List<String> categories;
  final List<EmojiEntry> entries;
  final Map<String, String> _byAlias;

  String? forAlias(String alias) => _byAlias[alias];

  List<EmojiEntry> inCategory(int category) => [for (final e in entries) if (e.category == category) e];

  /// Emoji whose shortcode or name contains [query].
  List<EmojiEntry> search(String query) {
    final q = query.trim().toLowerCase().replaceAll(':', '');
    if (q.isEmpty) return const [];
    return [
      for (final e in entries)
        if (e.aliases.any((a) => a.contains(q)) || e.label.toLowerCase().contains(q)) e,
    ];
  }
}

/// On Linux, before the app starts: reads the catalog and registers the
/// emoji font from the bundle, and says which of the two it managed. Either
/// can fail alone; emoji then still work as far as the system's fonts allow.
Future<({bool catalog, bool font})> loadLinuxEmoji() async {
  final dir = '${File(Platform.resolvedExecutable).parent.path}/data/emoji';
  var catalog = false, font = false;
  try {
    EmojiCatalog.instance = EmojiCatalog.parse(await File('$dir/catalog.json').readAsString());
    catalog = true;
  } catch (e) {
    debugPrint('emoji catalog: $e');
  }
  try {
    final bytes = await File('$dir/NotoColorEmoji.ttf').readAsBytes();
    await (FontLoader(emojiFontFamily)..addFont(Future.value(ByteData.sublistView(bytes)))).load();
    font = _emojiFontLoaded = true;
  } catch (e) {
    debugPrint('emoji font: $e');
  }
  return (catalog: catalog, font: font);
}

/// Expands a shortcode when a typed closing colon reaches the composer's
/// text. Only a key says the colon was typed rather than pasted, so the
/// composer reports the character of each key typed ([keyTyped]). But on
/// Linux a key event can reach the app before the text of the keys typed
/// just ahead of it, so the draft is only judged when the colon itself
/// arrives: by then, `:flag-g` has become `:flag-gb`.
///
/// Each character that arrives as typed text is matched to the oldest key
/// still waiting for it, and only a colon that matches a colon key expands.
/// Keys skipped over never sent their text (a dead key, say) and are
/// dropped. Typed text that matches no key, any other edit, and an input
/// method composing all drop every waiting key, so a colon key whose text
/// never came can't stand in for a later colon.
class ShortcodeFormatter extends TextInputFormatter {
  ShortcodeFormatter(this._catalog);
  final EmojiCatalog? Function() _catalog;

  /// The characters of keys typed whose text hasn't come yet, oldest first.
  final _keys = <String>[];

  /// A key that types [character] was pressed; its text is on its way.
  void keyTyped(String character) {
    _keys.add(character);
    if (_keys.length > 32) _keys.removeAt(0);
  }

  @visibleForTesting
  List<String> get debugWaitingKeys => List.unmodifiable(_keys);

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (oldValue.text == newValue.text) return newValue;
    final caret = newValue.selection.baseOffset;
    final typedOne = newValue.selection.isCollapsed &&
        caret > 0 &&
        newValue.text.length == oldValue.text.length + 1 &&
        newValue.text.replaceRange(caret - 1, caret, '') == oldValue.text &&
        !newValue.composing.isValid;
    final key = typedOne ? _keys.indexOf(newValue.text[caret - 1]) : -1;
    if (key < 0) {
      // Not typing (a paste, a deletion, a replaced selection, composing),
      // or text no key here typed.
      _keys.clear();
      return newValue;
    }
    _keys.removeRange(0, key + 1);
    final catalog = _catalog();
    if (newValue.text[caret - 1] != ':' || catalog == null) return newValue;
    final before = TextEditingValue(text: oldValue.text, selection: TextSelection.collapsed(offset: caret - 1));
    return expandShortcode(before, catalog) ?? newValue;
  }
}

/// Asks the Markdown grammar the composer's messages are sent with whether
/// `start..end` of a draft is prose (core's `prose_at`): not code, a link
/// destination, an autolink, HTML or an equation, in quotes and lists too.
/// The app sets it on Linux once the Rust core is loaded; tests set their
/// own. Unset, only the checks in [shortcodeAllowedAt] apply.
bool Function(String draft, int start, int end)? markdownProse;

/// [markdownProse] from the Rust core.
void useCoreMarkdownGrammar() =>
    markdownProse = (draft, start, end) => markdownProseAt(draft: draft, start: start, end: end);

/// The composer's draft once a closing colon is typed at its caret: the
/// shortcode before the caret swapped for its emoji and the caret after
/// it, or null to type the colon as it is.
TextEditingValue? expandShortcode(TextEditingValue value, EmojiCatalog catalog) {
  final selection = value.selection;
  if (!selection.isValid || !selection.isCollapsed || value.composing.isValid) return null;
  final caret = selection.baseOffset;
  final from = caret > 64 ? caret - 64 : 0;
  final match = _shortcodeBeforeCaret.firstMatch(value.text.substring(from, caret));
  if (match == null) return null;
  final emoji = catalog.forAlias(match.group(1)!);
  final colon = from + match.start;
  if (emoji == null || !shortcodeAllowedAt(value.text, colon, caret)) return null;
  // The draft as it is with the closing colon typed.
  final grammar = markdownProse;
  if (grammar != null) {
    final typed = value.text.replaceRange(caret, caret, ':');
    bool prose;
    try {
      prose = grammar(typed, colon, caret + 1);
    } catch (e) {
      debugPrint('markdown grammar: $e');
      prose = false;
    }
    if (!prose) return null;
  }
  return TextEditingValue(
    text: value.text.replaceRange(colon, caret, emoji),
    selection: TextSelection.collapsed(offset: colon + emoji.length),
  );
}

final _shortcodeBeforeCaret = RegExp(r':([a-z0-9_+\-]+)$');
final _wordBefore = RegExp(r'[A-Za-z0-9_:/\\]');
final _wordAfter = RegExp(r'[A-Za-z0-9_]');
final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})');
final _blank = RegExp(r'^[ \t]*$');
final _scheme = RegExp(r'^<?[A-Za-z][A-Za-z0-9+.\-]*:');
final _referenceDefinition = RegExp(r'^ {0,3}\[[^\]]*\]:');

/// Whether a shortcode from [colon] to [caret] is plain prose that may
/// become an emoji, as far as the draft's text around it shows. It stays as
/// typed inside a word, a URL, and wherever the draft so far leaves that
/// unclear: after a backtick, `$`, `](` or `<` that nothing has closed yet,
/// which the next keys could still make code, an equation, a link
/// destination or an autolink. The Markdown grammar ([markdownProse]) then
/// has the last word on what the draft is now, in quotes and lists as well.
/// The line-start checks for fences, indented code and link definitions
/// here are only what the composer falls back on without it.
@visibleForTesting
bool shortcodeAllowedAt(String text, int colon, int caret) {
  if (colon > 0 && _wordBefore.hasMatch(text[colon - 1])) return false;
  if (caret < text.length && _wordAfter.hasMatch(text[caret])) return false;

  // Lines before this one: track fences, and where this paragraph starts.
  final lineStart = colon == 0 ? 0 : text.lastIndexOf('\n', colon - 1) + 1;
  final line = text.substring(lineStart, colon);
  String? open; // the open fence's run, like ``` or ~~~~
  var paragraph = 0;
  var offset = 0;
  for (final l in text.substring(0, lineStart).split('\n')) {
    offset += l.length + 1;
    if (offset > lineStart) break; // the empty string after the last newline
    final fence = _fence.firstMatch(l)?.group(1);
    if (open != null) {
      if (fence != null && fence[0] == open[0] && fence.length >= open.length && _blank.hasMatch(l.substring(l.indexOf(fence) + fence.length))) {
        open = null;
        paragraph = offset;
      }
    } else if (fence != null) {
      open = fence;
    } else if (_blank.hasMatch(l)) {
      paragraph = offset;
    }
  }
  if (open != null || _fence.hasMatch(line)) return false;
  if (line.startsWith('\t') || line.startsWith('    ')) return false;
  if (_referenceDefinition.hasMatch(line)) return false;

  final prose = text.substring(paragraph, colon);
  if (_inCodeSpan(prose)) return false;
  if (_openDollar(prose)) return false;

  // A link's destination: `](` not yet closed.
  final link = prose.lastIndexOf('](');
  if (link >= 0) {
    var depth = 0;
    for (final c in prose.substring(link + 1).split('')) {
      if (c == '(') depth++;
      if (c == ')') depth--;
    }
    if (depth > 0) return false;
  }

  // The token the colon ends: a URL, an address or an autolink.
  final token = prose.split(RegExp(r'\s')).last;
  if (token.contains('://') || token.startsWith('www.') || token.contains('<') || _scheme.hasMatch(token)) return false;
  return true;
}

/// Whether [prose] ends inside a backtick code span, or after a backtick
/// run nothing has closed yet.
bool _inCodeSpan(String prose) {
  var i = 0;
  while (i < prose.length) {
    if (prose[i] != '`') {
      i++;
      continue;
    }
    var n = 0;
    while (i + n < prose.length && prose[i + n] == '`') {
      n++;
    }
    final close = _closingRun(prose, i + n, n);
    if (close < 0) return true;
    i = close + n;
  }
  return false;
}

/// Whether [prose], outside its code spans, has a `$` that no later one
/// pairs with: a closing `$` typed next could make the shortcode part of an
/// equation. `$$` counts as a pair of its own, and `\$` as text.
bool _openDollar(String prose) {
  var open = false;
  var i = 0;
  while (i < prose.length) {
    final c = prose[i];
    if (c == r'\') {
      i += 2;
    } else if (c == '`') {
      var n = 0;
      while (i + n < prose.length && prose[i + n] == '`') {
        n++;
      }
      final close = _closingRun(prose, i + n, n);
      if (close < 0) return open;
      i = close + n;
    } else {
      if (c == r'$') open = !open;
      i++;
    }
  }
  return open;
}

/// Where a run of exactly [n] backticks starts at or after [from], or -1.
int _closingRun(String s, int from, int n) {
  var i = from;
  while (i < s.length) {
    if (s[i] != '`') {
      i++;
      continue;
    }
    var m = 0;
    while (i + m < s.length && s[i + m] == '`') {
      m++;
    }
    if (m == n) return i;
    i += m;
  }
  return -1;
}

/// [value] with [emoji] in place of its selection, or at its end, and the
/// caret after it.
TextEditingValue insertEmoji(TextEditingValue value, String emoji) {
  final at = value.selection.isValid ? value.selection : TextSelection.collapsed(offset: value.text.length);
  return TextEditingValue(
    text: value.text.replaceRange(at.start, at.end, emoji),
    selection: TextSelection.collapsed(offset: at.start + emoji.length),
  );
}

const _toneSamples = ['✋', '✋🏻', '✋🏼', '✋🏽', '✋🏾', '✋🏿'];
const _toneNames = ['light', 'medium-light', 'medium', 'medium-dark', 'dark'];
const _emojiStyle26 = TextStyle(fontSize: 26, fontFamilyFallback: emojiFallback);

/// Browse emoji by category or find one by name; tapping one hands it to
/// [onPick]. Right-clicking or long-pressing one that takes skin tones
/// offers each of them, and for two people, each person's tone. Esc or the
/// close button calls [onClose].
///
/// It takes the height it is given, up to [maxHeight], so that in a small
/// window the draft and its send button stay in view. Short of room, it
/// drops its category tabs, then its grid, then its search row.
class EmojiPicker extends StatefulWidget {
  const EmojiPicker({super.key, required this.catalog, required this.onPick, required this.onClose});

  final EmojiCatalog catalog;
  final ValueChanged<String> onPick;
  final VoidCallback onClose;

  static const maxHeight = 300.0;
  static const _header = 48.0;
  static const _tabs = 36.0;
  static const _cell = 44.0;

  @override
  State<EmojiPicker> createState() => _EmojiPickerState();
}

class _EmojiPickerState extends State<EmojiPicker> {
  final _search = TextEditingController();
  var _category = 0;
  int? _tone;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  /// Offers [e]'s skin tones and picks the one chosen.
  Future<void> _chooseTone(EmojiEntry e) async {
    final picked = await showDialog<String>(
      context: context,
      builder: (_) => _ToneChooser(entry: e),
    );
    if (picked != null && mounted) widget.onPick(picked);
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onClose},
      child: Container(
        constraints: const BoxConstraints(maxHeight: EmojiPicker.maxHeight),
        margin: const EdgeInsets.fromLTRB(10, 6, 10, 0),
        decoration: BoxDecoration(color: scheme.surfaceContainerLow, borderRadius: BorderRadius.circular(12)),
        clipBehavior: Clip.antiAlias,
        child: LayoutBuilder(builder: (context, box) => _content(context, box.maxHeight)),
      ),
    );
  }

  Widget _content(BuildContext context, double height) {
    final scheme = Theme.of(context).colorScheme;
    final catalog = widget.catalog;
    final query = _search.text;
    final browsing = query.trim().isEmpty;
    final grid = height >= EmojiPicker._header + EmojiPicker._cell + 12;
    final tabs = browsing && height >= EmojiPicker._header + EmojiPicker._tabs + 2 * EmojiPicker._cell + 12;
    if (height < EmojiPicker._header) return const SizedBox.shrink();
    final shown = browsing ? catalog.inCategory(_category) : catalog.search(query);
    return Column(
      mainAxisSize: grid ? MainAxisSize.max : MainAxisSize.min,
      children: [
        SizedBox(
          height: EmojiPicker._header,
          child: Padding(
            padding: const EdgeInsets.only(left: 10, right: 4),
            child: Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _search,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(
                      isDense: true,
                      hintText: 'Search emoji',
                      prefixIcon: Icon(Icons.search_rounded, size: 20),
                      prefixIconConstraints: BoxConstraints(minWidth: 36, minHeight: 36),
                      border: InputBorder.none,
                    ),
                  ),
                ),
                PopupMenuButton<int>(
                  tooltip: 'Skin tone',
                  initialValue: (_tone ?? -1) + 1,
                  onSelected: (i) => setState(() => _tone = i == 0 ? null : i - 1),
                  itemBuilder: (_) => [
                    for (final (i, sample) in _toneSamples.indexed)
                      PopupMenuItem(
                        value: i,
                        child: Text(sample, style: const TextStyle(fontSize: 22, fontFamilyFallback: emojiFallback)),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(_toneSamples[(_tone ?? -1) + 1], style: const TextStyle(fontSize: 20, fontFamilyFallback: emojiFallback)),
                  ),
                ),
                IconButton(
                  visualDensity: VisualDensity.compact,
                  tooltip: 'Close emoji',
                  icon: const Icon(Icons.close_rounded, size: 20),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),
        ),
        if (tabs)
          SizedBox(
            height: EmojiPicker._tabs,
            child: ListView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              children: [
                for (final (i, name) in catalog.categories.indexed)
                  Tooltip(
                    message: name,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(8),
                      onTap: () => setState(() => _category = i),
                      child: Container(
                        alignment: Alignment.center,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          borderRadius: BorderRadius.circular(8),
                          color: i == _category ? scheme.secondaryContainer : null,
                        ),
                        child: Text(
                          catalog.inCategory(i).first.emoji,
                          style: const TextStyle(fontSize: 18, fontFamilyFallback: emojiFallback),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        if (grid)
          Expanded(
            child: shown.isEmpty
                ? Center(
                    child: Text('No emoji found', style: TextStyle(color: scheme.onSurfaceVariant)),
                  )
                : GridView.builder(
                    padding: const EdgeInsets.all(6),
                    gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(maxCrossAxisExtent: EmojiPicker._cell),
                    itemCount: shown.length,
                    itemBuilder: (_, i) {
                      final e = shown[i];
                      final emoji = e.inTone(_tone);
                      final toned = e.tones.isNotEmpty;
                      return Tooltip(
                        message: '${e.label}  :${e.aliases.first}:${toned ? '\nRight-click or long-press for skin tones' : ''}',
                        waitDuration: const Duration(milliseconds: 500),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => widget.onPick(emoji),
                          onLongPress: toned ? () => _chooseTone(e) : null,
                          onSecondaryTap: toned ? () => _chooseTone(e) : null,
                          child: Semantics(
                            label: e.label,
                            hint: toned ? 'Long-press for skin tones' : null,
                            button: true,
                            excludeSemantics: true,
                            child: Center(child: Text(emoji, style: _emojiStyle26)),
                          ),
                        ),
                      );
                    },
                  ),
          ),
      ],
    );
  }
}

/// One emoji's skin tones to choose from: the five tones, or for two people
/// who each take one, a row per first person's tone and a column per
/// second's. Pops with the sequence chosen.
class _ToneChooser extends StatelessWidget {
  const _ToneChooser({required this.entry});

  final EmojiEntry entry;

  Widget _option(BuildContext context, String emoji, String name) => Tooltip(
    message: name,
    child: InkWell(
      borderRadius: BorderRadius.circular(8),
      onTap: () => Navigator.pop(context, emoji),
      child: Semantics(
        label: name,
        button: true,
        excludeSemantics: true,
        child: SizedBox.square(
          dimension: 44,
          child: Center(child: Text(emoji, style: _emojiStyle26)),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final e = entry;
    final muted = TextStyle(color: Theme.of(context).colorScheme.onSurfaceVariant, fontSize: 12);
    return AlertDialog(
      title: Text(e.label),
      contentPadding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _option(context, e.emoji, '${e.label}, no skin tone'),
            if (e.pairs.isEmpty)
              Wrap(children: [for (final (i, t) in e.tones.indexed) _option(context, t, '${e.label}, ${_toneNames[i]} skin tone')])
            else ...[
              const SizedBox(height: 8),
              Text("Each row is the first person's tone, each column the second's.", style: muted),
              const SizedBox(height: 4),
              for (var a = 0; a < 5; a++)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var b = 0; b < 5; b++)
                      _option(context, e.pairs[a * 5 + b], '${e.label}, ${_toneNames[a]} and ${_toneNames[b]} skin tones'),
                  ],
                ),
            ],
          ],
        ),
      ),
    );
  }
}
