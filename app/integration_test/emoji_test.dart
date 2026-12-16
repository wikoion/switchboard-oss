// Emoji in the real Linux window: the bundled font and catalog, shortcodes
// typed on the keyboard, a paste, the picker clicked with the mouse, and a
// fixture conversation with emoji in both directions. Linux only, driven
// from outside by xdotool:
//   tool/linux-emoji-test.sh [out-dir]
//
// The test asks the script for each input by writing `<n>.todo` (an action
// and its argument on two lines) to SB_EMOJI_DIR and waits for `<n>.done`.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:switchboard/src/rust/api/types.dart';
import 'package:switchboard/src/rust/frb_generated.dart';
import 'package:switchboard/src/state/rooms.dart';
import 'package:switchboard/src/state/session.dart';
import 'package:switchboard/src/state/timeline.dart';
import 'package:switchboard/src/ui/chat_screen.dart';
import 'package:switchboard/src/ui/emoji.dart';
import 'package:switchboard/src/ui/theme.dart';

const _dir = String.fromEnvironment('SB_EMOJI_DIR');
const _roomId = '!emoji:switchboard.internal';

/// A skin-tone variant, a flag, two joined emoji and a joined flag.
const tone = '\u{1F44D}\u{1F3FD}';
const flag = '\u{1F1EC}\u{1F1E7}';
const family = '\u{1F469}‍\u{1F469}‍\u{1F467}‍\u{1F466}';
const runner = '\u{1F3C3}\u{1F3FD}‍♀️';
const rainbow = '\u{1F3F3}️‍\u{1F308}';
const joy = '\u{1F602}';

final _t0 = DateTime(2026, 11, 30, 9).millisecondsSinceEpoch;

EventItem _message(String id, String body, {required bool own, int minutes = 0}) => EventItem(
      eventId: id,
      canReply: true,
      canEdit: own,
      sender: own ? '@richard:switchboard.internal' : '@alice:switchboard.internal',
      senderName: own ? 'Richard' : 'Alice',
      isOwn: own,
      timestampMs: _t0 + minutes * 60000,
      body: EventBody.text(body: body),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const [],
    );

/// The conversation: sent messages are added to it as if echoed back.
class _Timeline extends TimelineNotifier {
  _Timeline() : super(_roomId);
  final sent = <String>[];

  @override
  TimelineState build() => TimelineState(
        items: [
          for (final e in [
            _message(r'$1', 'Morning! $tone $flag $family $runner', own: false),
            _message(r'$2', 'Hello $rainbow and :joy: in `code $joy`', own: true, minutes: 1),
          ])
            TimelineItem(uniqueId: e.eventId!, kind: TimelineItemKind.event(e)),
        ],
        atStart: true,
      );

  @override
  Future<void> send(String body, {List<String> mentions = const [], String? threadRoot}) async {
    sent.add(body);
    final e = _message('\$s${sent.length}', body, own: true, minutes: 2 + sent.length);
    state = TimelineState(
      items: [...?state.items, TimelineItem(uniqueId: e.eventId!, kind: TimelineItemKind.event(e))],
      atStart: true,
    );
  }
}

final _room = RoomSummary(
  id: _roomId,
  name: 'Alice',
  isDm: true,
  dmUserIds: const ['@alice:switchboard.internal'],
  memberCount: 2,
  heroUserIds: const [],
  isInvite: false,
  isFavourite: false,
  isLowPriority: false,
  isMarkedUnread: false,
  unreadCount: 0,
  mentionCount: 0,
  unreadMessages: 0,
);

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('emoji in the Linux composer and conversation', (tester) async {
    expect(Platform.isLinux, isTrue, reason: 'run by tool/linux-emoji-test.sh');
    expect(_dir, isNotEmpty, reason: 'run by tool/linux-emoji-test.sh');
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    // The script's mouse clicks are the input under test.
    binding.shouldPropagateDevicePointerEvents = true;
    try {
      await _run(tester);
    } finally {
      binding.shouldPropagateDevicePointerEvents = false;
    }
  });
}

Future<void> _run(WidgetTester tester) async {
  // The bundle carries both, as data/emoji (linux/CMakeLists.txt). The
  // composer asks the core's Markdown parser about shortcodes, as the app
  // sets it up in main.
  final loaded = await loadLinuxEmoji();
  expect(loaded, (catalog: true, font: true));
  await RustLib.init();
  useCoreMarkdownGrammar();

  // Set as the app sets message text, every sequence is one glyph as wide
  // as a single emoji, not a row of pieces or boxes. And it comes from the
  // bundled colour font: in pure blue text, a monochrome glyph from a system
  // font (DejaVu Sans has 😂) would paint nothing but blue.
  final style = Typography.blackHelsinki.bodyLarge!
      .merge(emojiFallbackFor(Typography.blackHelsinki.bodyLarge))
      .copyWith(fontSize: 40, color: const Color(0xFF0000FF));
  Future<(double, bool)> draw(String s) async {
    final painter = TextPainter(text: emojiText(s, style: style), textDirection: TextDirection.ltr)..layout();
    final recorder = ui.PictureRecorder();
    painter.paint(Canvas(recorder), Offset.zero);
    final image = await recorder.endRecording().toImage(painter.width.ceil(), painter.height.ceil());
    final pixels = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!;
    var colour = false;
    for (var i = 0; i < pixels.lengthInBytes && !colour; i += 4) {
      colour = pixels.getUint8(i + 3) > 128 && (pixels.getUint8(i) > 64 || pixels.getUint8(i + 1) > 64);
    }
    final w = painter.width;
    image.dispose();
    painter.dispose();
    return (w, colour);
  }

  final (one, joyColour) = await draw(joy);
  debugPrint('emoji at 40 px: joy width $one, colour $joyColour');
  expect(joyColour, isTrue, reason: 'joy in the bundled colour font');
  for (final s in [tone, flag, family, runner, rainbow]) {
    final (w, colour) = await draw(s);
    final name = s.runes.map((r) => r.toRadixString(16)).join(' ');
    debugPrint('  $name: width $w, colour $colour');
    expect(w, closeTo(one, one * 0.1), reason: 'one glyph for $name');
    expect(colour, isTrue, reason: 'colour glyph for $name');
  }

  final timeline = _Timeline();
  await tester.pumpWidget(ProviderScope(
    overrides: [
      timelineProvider(_roomId).overrideWith(() => timeline),
      roomSummaryProvider(_roomId).overrideWithValue(_room),
      syncStatusProvider.overrideWithValue(const AsyncData(SyncStatus.running)),
      membersProvider(_roomId).overrideWith((ref) async => <String, Member>{}),
      typingProvider(_roomId).overrideWith((ref) => Stream.value(const <Member>[])),
      typingNoticeProvider(_roomId).overrideWithValue((_) {}),
      roomFeaturesProvider(_roomId).overrideWith((ref) async => null),
    ],
    child: MaterialApp(
      theme: buildTheme(Brightness.light),
      debugShowCheckedModeBanner: false,
      home: const ChatScreen(roomId: _roomId),
    ),
  ));
  await _settle(tester);

  final composer = find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'Message');
  TextEditingController draft() => tester.widget<TextField>(composer).controller!;
  bool focused() => tester.widget<TextField>(composer).focusNode!.hasFocus;
  Future<void> expectDraft(String text, {int? caret}) async {
    for (var i = 0; i < 50 && draft().text != text; i++) {
      await _settle(tester);
    }
    expect(draft().text, text, reason: '${draft().value}');
    if (caret != null) expect(draft().selection, TextSelection.collapsed(offset: caret));
  }

  Future<void> click(Finder f, {String action = 'click'}) async {
    final view = tester.view;
    final at = tester.getCenter(f) * view.devicePixelRatio;
    await _ask(tester, action, '${at.dx.round()} ${at.dy.round()}');
  }

  // Typed shortcodes: replaced on the closing colon, caret after the emoji.
  await click(composer);
  expect(focused(), isTrue);
  await _ask(tester, 'type', 'so funny :joy:');
  await expectDraft('so funny $joy', caret: 'so funny $joy'.length);
  await _ask(tester, 'type', ' :flag-gb: x');
  await expectDraft('so funny $joy $flag x', caret: 'so funny $joy $flag x'.length);

  // Unknown, in code and in a URL: as typed.
  draft().clear();
  const literal = ':nope: `a :joy:` https://example.com/:joy: [b](https://x.y/ :joy:)';
  await _ask(tester, 'type', literal);
  await expectDraft(literal);

  // A fence inside a quote or a list item makes the lines after it code,
  // as the Markdown parser the message goes out through reads them. Text
  // in a quote is still prose.
  for (final (before, expands) in [('> ~~~\n> ', false), ('- ```\n  ', false), ('> quoted ', true)]) {
    draft().value = TextEditingValue(text: before, selection: TextSelection.collapsed(offset: before.length));
    await _settle(tester);
    await _ask(tester, 'type', ':joy:');
    await expectDraft(expands ? '$before$joy' : '$before:joy:');
  }

  // Pasted: as pasted.
  draft().clear();
  await Clipboard.setData(const ClipboardData(text: 'pasted :joy: :+1:'));
  await _ask(tester, 'key', 'ctrl+v');
  await expectDraft('pasted :joy: :+1:');

  // The picker: insert at the caret, focus back in the composer.
  draft().value = const TextEditingValue(text: 'pick  end', selection: TextSelection.collapsed(offset: 5));
  await click(find.byTooltip('Emoji'));
  for (var i = 0; i < 20 && find.byType(EmojiPicker).evaluate().isEmpty; i++) {
    await _settle(tester);
  }
  expect(find.byType(EmojiPicker), findsOneWidget);
  await click(find.descendant(of: find.byType(GridView), matching: find.text(joy)));
  await expectDraft('pick $joy end', caret: 5 + joy.length);
  expect(focused(), isTrue);
  await click(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)));
  await _ask(tester, 'type', 'flag-gb');
  await _settle(tester);
  await click(find.descendant(of: find.byType(GridView), matching: find.text(flag)));
  await expectDraft('pick $joy$flag end', caret: 5 + joy.length + flag.length);
  expect(focused(), isTrue);
  await _ask(tester, 'type', '!');
  await expectDraft('pick $joy$flag! end');

  // Two people, each with their own tone: right-click, then pick the pair.
  final hands = EmojiCatalog.instance!.entries.firstWhere((e) => e.aliases.contains('handshake'));
  final lightDark = hands.pairs[4];
  await click(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)));
  await _ask(tester, 'key', 'ctrl+a');
  await _ask(tester, 'type', 'handshake');
  await _settle(tester);
  await click(find.descendant(of: find.byType(GridView), matching: find.text(hands.emoji)), action: 'rightclick');
  for (var i = 0; i < 20 && find.byType(AlertDialog).evaluate().isEmpty; i++) {
    await _settle(tester);
  }
  expect(find.byType(AlertDialog), findsOneWidget);
  await _ask(tester, 'shot', 'tones');
  await click(find.descendant(of: find.byType(AlertDialog), matching: find.text(lightDark)));
  await expectDraft('pick $joy$flag!$lightDark end', caret: 'pick $joy$flag!$lightDark'.length);
  expect(focused(), isTrue);
  await _ask(tester, 'shot', 'picker');
  await _ask(tester, 'key', 'Escape');
  await _settle(tester);
  expect(find.byType(EmojiPicker), findsNothing);

  // Emoji pasted into the composer, then sent: the composer, a received and
  // a sent message, each with a skin tone, a flag and joined emoji.
  draft().clear();
  await Clipboard.setData(const ClipboardData(text: 'Sent $tone $flag $family $runner $rainbow'));
  await _ask(tester, 'key', 'ctrl+v');
  await expectDraft('Sent $tone $flag $family $runner $rainbow');
  await _ask(tester, 'type', ' :joy:');
  await expectDraft('Sent $tone $flag $family $runner $rainbow $joy');
  await _ask(tester, 'shot', 'composer');
  await _ask(tester, 'key', 'Return');
  for (var i = 0; i < 20 && timeline.sent.isEmpty; i++) {
    await _settle(tester);
  }
  expect(timeline.sent, ['Sent $tone $flag $family $runner $rainbow $joy']);
  await _settle(tester);
  await _ask(tester, 'shot', 'conversation');
}

/// Lets real time pass for the window to take input and draw.
Future<void> _settle(WidgetTester tester) async {
  await Future<void>.delayed(const Duration(milliseconds: 200));
  await tester.pump();
}

var _step = 0;

/// Has the script do [action] with [arg] in the window, and waits for it.
Future<void> _ask(WidgetTester tester, String action, String arg) async {
  _step++;
  final done = File('$_dir/$_step.done');
  File('$_dir/$_step.todo.tmp')
    ..writeAsStringSync('$action\n$arg\n')
    ..renameSync('$_dir/$_step.todo');
  for (var i = 0; i < 300 && !done.existsSync(); i++) {
    await _settle(tester);
  }
  expect(done.existsSync(), isTrue, reason: 'the script did not do $action $arg');
  await _settle(tester);
}
