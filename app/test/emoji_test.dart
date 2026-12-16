import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switchboard/src/ui/emoji.dart';

final catalog = EmojiCatalog.parse(File('linux/emoji/catalog.json').readAsStringSync());

/// The draft after typing a closing colon with the caret at `|`, or null
/// when the colon is typed as it is.
String? typeColon(String draft) {
  final caret = draft.indexOf('|');
  final value = TextEditingValue(
    text: draft.replaceFirst('|', ''),
    selection: TextSelection.collapsed(offset: caret),
  );
  final out = expandShortcode(value, catalog);
  if (out == null) return null;
  return out.text.replaceRange(out.selection.baseOffset, out.selection.baseOffset, '|');
}

void main() {
  group('catalog', () {
    test('has full sequences, labels, categories, aliases and tones', () {
      expect(catalog.forAlias('joy'), '\u{1F602}');
      for (final uk in ['gb', 'uk', 'flag-gb']) {
        expect(catalog.forAlias(uk), '\u{1F1EC}\u{1F1E7}');
      }
      expect(catalog.forAlias('+1'), '\u{1F44D}');
      final runner = catalog.entries.firstWhere((e) => e.aliases.contains('woman-running'));
      expect(runner.emoji, '\u{1F3C3}‍♀️');
      expect(runner.label, 'woman running');
      expect(catalog.categories[runner.category], 'People & Body');
      expect(runner.tones, hasLength(5));
      expect(runner.inTone(2), '\u{1F3C3}\u{1F3FD}‍♀️');
      // Emoji 17.0.
      expect(catalog.forAlias('orca'), '\u{1FACD}');
      expect(catalog.forAlias('nope'), isNull);
    });

    test('keeps the gender-neutral emoji upstream marks obsolete, with their shortcodes', () {
      expect(catalog.forAlias('runner'), '\u{1F3C3}');
      expect(catalog.forAlias('running'), '\u{1F3C3}');
      expect(catalog.forAlias('family'), '\u{1F46A}');
      expect(catalog.forAlias('cop'), '\u{1F46E}');
      expect(catalog.forAlias('genie'), '\u{1F9DE}');
      expect(catalog.forAlias('person_with_ball'), '\u{26F9}\uFE0F');
      final runner = catalog.entries.firstWhere((e) => e.aliases.contains('runner'));
      expect(runner.inTone(4), '\u{1F3C3}\u{1F3FF}');
      // Every alias names one emoji.
      final aliases = [for (final e in catalog.entries) ...e.aliases];
      expect(aliases.toSet(), hasLength(aliases.length));
    });

    test("keeps each person's tone for two people who can differ", () {
      final paired = catalog.entries.where((e) => e.pairs.isNotEmpty).toList();
      expect(paired, hasLength(19));
      for (final e in paired) {
        expect(e.pairs, hasLength(25), reason: e.label);
        expect(e.pairs.toSet(), hasLength(25), reason: e.label);
        // The same tone twice is the entry's uniform tone.
        for (var t = 0; t < 5; t++) {
          expect(e.pairs[t * 5 + t], e.tones[t], reason: e.label);
        }
      }
      final hands = catalog.entries.firstWhere((e) => e.aliases.contains('handshake'));
      expect(hands.pairs[1], '\u{1FAF1}\u{1F3FB}\u200D\u{1FAF2}\u{1F3FC}');
      expect(hands.pairs[5 * 4], '\u{1FAF1}\u{1F3FF}\u200D\u{1FAF2}\u{1F3FB}');
      final couple = catalog.entries.firstWhere((e) => e.aliases.contains('people_holding_hands'));
      expect(couple.pairs[4], '\u{1F9D1}\u{1F3FB}\u200D\u{1F91D}\u200D\u{1F9D1}\u{1F3FF}');
      // One-person emoji take one tone only.
      expect(catalog.entries.firstWhere((e) => e.aliases.contains('+1')).pairs, isEmpty);
    });

    test('searches shortcodes and names', () {
      expect(catalog.search(':joy').map((e) => e.emoji), contains('\u{1F602}'));
      expect(catalog.search('United Kingdom').map((e) => e.emoji), ['\u{1F1EC}\u{1F1E7}']);
      expect(catalog.search('  '), isEmpty);
    });
  });

  group('typed closing colon', () {
    test('replaces a known shortcode before the caret and puts the caret after it', () {
      expect(typeColon(':joy|'), '\u{1F602}|');
      expect(typeColon('so funny :joy|'), 'so funny \u{1F602}|');
      expect(typeColon('so :joy| funny'), 'so \u{1F602}| funny');
      expect(typeColon('flag :flag-gb|'), 'flag \u{1F1EC}\u{1F1E7}|');
      expect(typeColon('ok :+1|'), 'ok \u{1F44D}|');
      expect(typeColon('(:joy|)'), '(\u{1F602}|)');
      expect(typeColon('\u{1F602}:joy|'), '\u{1F602}\u{1F602}|');
      expect(typeColon('line one\n:joy|'), 'line one\n\u{1F602}|');
    });

    test('leaves unknown shortcodes and colons inside words as typed', () {
      expect(typeColon(':nope|'), isNull);
      expect(typeColon('word:joy|'), isNull);
      expect(typeColon('10:30|'), isNull);
      expect(typeColon('::joy|'), isNull);
      expect(typeColon(':joy|ful'), isNull);
      expect(typeColon(':JOY|'), isNull);
    });

    test('leaves code spans and fenced code alone', () {
      expect(typeColon('`:joy|'), isNull);
      expect(typeColon('see `a :joy|` here'), isNull);
      expect(typeColon('``a ` :joy|'), isNull);
      expect(typeColon('`code` :joy|'), '`code` \u{1F602}|');
      expect(typeColon('```\n:joy|'), isNull);
      expect(typeColon('```dart\nx\n:joy|'), isNull);
      expect(typeColon('~~~\n:joy|'), isNull);
      expect(typeColon('````\n```\n:joy|'), isNull);
      expect(typeColon('```\ncode\n```\n:joy|'), '```\ncode\n```\n\u{1F602}|');
      expect(typeColon('~~~\ncode\n~~~\nnice :joy|'), '~~~\ncode\n~~~\nnice \u{1F602}|');
      expect(typeColon('``` :joy|'), isNull);
      expect(typeColon('    indented :joy|'), isNull);
      // A backtick left open in an earlier paragraph doesn't carry over.
      expect(typeColon('a ` b\n\n:joy|'), 'a ` b\n\n\u{1F602}|');
    });

    test('leaves URLs and link destinations alone', () {
      expect(typeColon('https://example.com/:joy|'), isNull);
      expect(typeColon('https://example.com/?q=:joy|'), isNull);
      expect(typeColon('www.example.com#:joy|'), isNull);
      expect(typeColon('mailto::joy|'), isNull);
      expect(typeColon('<https://example.com/a?:joy|'), isNull);
      expect(typeColon('[here](https://example.com/ :joy|'), isNull);
      expect(typeColon('[here](https://example.com/(a) :joy|'), isNull);
      expect(typeColon('[here](https://example.com/) :joy|'), '[here](https://example.com/) \u{1F602}|');
      expect(typeColon('[ref]: :joy|'), isNull);
    });

    test('leaves a shortcode after an unpaired dollar alone', () {
      expect(typeColon(r'cost $5 :joy|'), isNull);
      expect(typeColon(r'$x :joy|'), isNull);
      expect(typeColon(r'$x$ :joy|'), '\$x\$ \u{1F602}|');
      expect(typeColon(r'$$x$$ :joy|'), '\$\$x\$\$ \u{1F602}|');
      expect(typeColon(r'cost \$5 :joy|'), 'cost \\\$5 \u{1F602}|');
      expect(typeColon(r'`$` :joy|'), '`\$` \u{1F602}|');
    });

    group('with the Markdown grammar', () {
      final calls = <(String, int, int)>[];
      var answer = true;
      setUp(() {
        calls.clear();
        answer = true;
        markdownProse = (draft, start, end) {
          calls.add((draft, start, end));
          return answer;
        };
      });
      tearDown(() => markdownProse = null);

      test('asks about the shortcode in the draft as typed, closing colon and all', () {
        expect(typeColon('> quoted :joy|'), '> quoted \u{1F602}|');
        expect(calls, [('> quoted :joy:', 9, 14)]);
        calls.clear();
        expect(typeColon('\u{1F602} :joy| after'), '\u{1F602} \u{1F602}| after');
        expect(calls, [('\u{1F602} :joy: after', 3, 8)]);
      });

      test('leaves the shortcode as typed where the grammar says it is not prose', () {
        answer = false;
        expect(typeColon('> ~~~\n> :joy|'), isNull);
        expect(calls, [('> ~~~\n> :joy:', 8, 13)]);
        expect(typeColon('- ```\n  :joy|'), isNull);
      });

      test('leaves the shortcode as typed when the grammar fails', () {
        markdownProse = (_, _, _) => throw StateError('no core');
        expect(typeColon('so :joy|'), isNull);
      });

      test('is not asked when the text around the shortcode already rules it out', () {
        expect(typeColon('`a :joy|'), isNull);
        expect(typeColon(':nope|'), isNull);
        expect(calls, isEmpty);
      });
    });

    test('needs a collapsed caret and an idle input method', () {
      const text = ':joy';
      expect(
        expandShortcode(
          const TextEditingValue(text: text, selection: TextSelection(baseOffset: 0, extentOffset: 4)),
          catalog,
        ),
        isNull,
      );
      expect(
        expandShortcode(
          const TextEditingValue(
            text: text,
            selection: TextSelection.collapsed(offset: 4),
            composing: TextRange(start: 1, end: 4),
          ),
          catalog,
        ),
        isNull,
      );
    });
  });

  test('a picked emoji replaces the selection and the caret follows it', () {
    final v = insertEmoji(
      const TextEditingValue(text: 'hello world', selection: TextSelection(baseOffset: 6, extentOffset: 11)),
      '\u{1F44B}\u{1F3FD}',
    );
    expect(v.text, 'hello \u{1F44B}\u{1F3FD}');
    expect(v.selection, const TextSelection.collapsed(offset: 10));
    expect(insertEmoji(const TextEditingValue(text: 'hi'), '\u{1F602}').text, 'hi\u{1F602}');
  });

  group('a typed colon', () {
    late ShortcodeFormatter f;
    setUp(() => f = ShortcodeFormatter(() => catalog));
    TextEditingValue v(String text) => TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));

    /// Text arriving one character at a time after [from].
    String arrive(String from, String chars) {
      var value = v(from);
      for (final c in chars.split('')) {
        value = f.formatEditUpdate(value, v(value.text + c));
      }
      return value.text;
    }

    test('expands when its text arrives after the text of the keys before it', () {
      // No colon key: as typed.
      expect(arrive('a :joy', ':'), 'a :joy:');
      // The keys for "y" and ":", then their text.
      f.keyTyped('y');
      f.keyTyped(':');
      expect(arrive('a :jo', 'y:'), 'a \u{1F602}');
      expect(f.debugWaitingKeys, isEmpty);
    });

    test('a paste or deletion forgets keys whose text has not come', () {
      f.keyTyped(':');
      expect(f.formatEditUpdate(v('b'), v('b pasted :+1')).text, 'b pasted :+1');
      expect(f.debugWaitingKeys, isEmpty);
      expect(arrive('b pasted :+1', ':'), 'b pasted :+1:');
      f.keyTyped(':');
      expect(f.formatEditUpdate(v(':joy!'), v(':joy')).text, ':joy');
      expect(arrive(':joy', ':'), ':joy:');
    });

    test('a colon key whose text never came does not let a later colon expand', () {
      // Text with no keys of its own drops the colon key.
      f.keyTyped(':');
      expect(arrive('', 'Later :joy:'), 'Later :joy:');
      // Text from later keys skips over it.
      f.keyTyped(':');
      for (final c in 'Later :joy'.split('')) {
        f.keyTyped(c);
      }
      expect(arrive('', 'Later :joy'), 'Later :joy');
      expect(f.debugWaitingKeys, isEmpty);
      expect(arrive('Later :joy', ':'), 'Later :joy:');
    });

    test('an input method composing drops the waiting keys', () {
      f.keyTyped(':');
      final composing = f.formatEditUpdate(
        v(':joy'),
        const TextEditingValue(text: ':joy:', selection: TextSelection.collapsed(offset: 5), composing: TextRange(start: 4, end: 5)),
      );
      expect(composing.text, ':joy:');
      expect(f.debugWaitingKeys, isEmpty);
    });
  });

  group('emoji runs in the bundled font', () {
    setUp(() => debugEmojiFontLoaded = true);
    tearDown(() => debugEmojiFontLoaded = false);

    /// Each run's text, with the ones in the emoji font in brackets.
    String runs(String text) {
      final spans = emojiSpans(text);
      if (spans == null) return text;
      expect(spans.map((s) => s.text).join(), text);
      return [
        for (final s in spans) s.style?.fontFamily == emojiFontFamily ? '[${s.text}]' : s.text,
      ].join();
    }

    test('every catalog emoji, skin tone and pair of tones counts as one emoji', () {
      for (final e in catalog.entries) {
        for (final seq in [e.emoji, for (var t = 0; t < e.tones.length; t++) e.inTone(t), ...e.pairs]) {
          expect(seq.characters, hasLength(1), reason: seq.runes.map((r) => r.toRadixString(16)).join(' '));
          expect(isEmojiGrapheme(seq), isTrue, reason: seq.runes.map((r) => r.toRadixString(16)).join(' '));
        }
      }
    });

    test('text that some emoji are built from stays text', () {
      for (final t in ['a', '1', '#', '*', ' ', '\u00A9', '\u00AE', '\u263A', '\u2665', '\u2640', '\u263A\uFE0E', '\u00E9']) {
        expect(isEmojiGrapheme(t), isFalse, reason: t.runes.map((r) => r.toRadixString(16)).join(' '));
      }
      expect(isEmojiGrapheme('\u2B50'), isTrue);
      expect(isEmojiGrapheme('\u263A\uFE0F'), isTrue);
      expect(isEmojiGrapheme('1\uFE0F\u20E3'), isTrue);
    });

    test('splits text and emoji, keeping each sequence whole', () {
      expect(runs('so funny \u{1F602}!'), 'so funny [\u{1F602}]!');
      expect(
        runs('Morning! \u{1F44D}\u{1F3FD} \u{1F1EC}\u{1F1E7} \u{1F3C3}\u{1F3FD}\u200D\u2640\uFE0F 10 \u2B50\u{1F602}'),
        'Morning! [\u{1F44D}\u{1F3FD}] [\u{1F1EC}\u{1F1E7}] [\u{1F3C3}\u{1F3FD}\u200D\u2640\uFE0F] 10 [\u2B50\u{1F602}]',
      );
      expect(emojiSpans('no emoji here, 100% \u00A9 \u263A'), isNull);
    });

    test('changes nothing where the font was not loaded', () {
      debugEmojiFontLoaded = false;
      expect(emojiSpans('\u{1F602}'), isNull);
      expect(emojiText('\u{1F602}').text, '\u{1F602}');
      final code = TextSpan(text: 'x \u{1F602}');
      expect(withEmojiFont(code), same(code));
    });

    test('a link stays a link across its emoji', () {
      final tap = TapGestureRecognizer();
      addTearDown(tap.dispose);
      final spans = emojiSpans('see \u{1F602} here', recognizer: tap)!;
      expect(spans, hasLength(3));
      expect(spans.every((s) => s.recognizer == tap), isTrue);
    });

    test('highlighted code keeps its styles with emoji in the bundled font', () {
      const keyword = TextStyle(color: Colors.red);
      final out = withEmojiFont(const TextSpan(
        style: TextStyle(fontFamily: 'Menlo'),
        children: [TextSpan(text: 'let', style: keyword), TextSpan(text: ' x = "\u{1F602}"')],
      ));
      expect(out.toPlainText(), 'let x = "\u{1F602}"');
      expect(out.style?.fontFamily, 'Menlo');
      final kids = out.children!.cast<TextSpan>();
      expect(kids[0].style, keyword);
      final parts = kids[1].children!.cast<TextSpan>();
      expect(parts.map((s) => s.text), [' x = "', '\u{1F602}', '"']);
      expect(parts[1].style?.fontFamily, emojiFontFamily);
    });

    testWidgets('the composer draws emoji in the bundled font, but not mid-composition', (tester) async {
      final controller = EmojiTextEditingController(text: 'hi \u{1F602}');
      addTearDown(controller.dispose);
      await tester.pumpWidget(MaterialApp(home: Material(child: TextField(controller: controller))));
      final context = tester.element(find.byType(TextField));
      var span = controller.buildTextSpan(context: context, withComposing: true);
      expect(span.toPlainText(), 'hi \u{1F602}');
      expect(span.children!.cast<TextSpan>().last.style?.fontFamily, emojiFontFamily);
      controller.value = controller.value.copyWith(composing: const TextRange(start: 0, end: 2));
      span = controller.buildTextSpan(context: context, withComposing: true);
      expect(span.children?.any((s) => (s as TextSpan).style?.fontFamily == emojiFontFamily) ?? false, isFalse);
    });
  });
}
