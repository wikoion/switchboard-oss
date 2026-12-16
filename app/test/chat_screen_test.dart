import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switchboard/src/rust/api/types.dart';
import 'package:switchboard/src/state/rooms.dart';
import 'package:switchboard/src/state/session.dart';
import 'package:switchboard/src/state/timeline.dart';
import 'package:switchboard/src/ui/chat_screen.dart';
import 'package:switchboard/src/ui/emoji.dart';
import 'package:switchboard/src/ui/rich_text.dart';
import 'package:switchboard/src/ui/theme.dart';

const roomId = '!room:switchboard.internal';
final t0 = DateTime(2026, 10, 30, 9, 20).millisecondsSinceEpoch;

EventItem message(
  String id,
  String body, {
  bool own = false,
  SendState state = const SendState.sent(),
  String? txn,
  int minutes = 0,
  ThreadSummary? thread,
  String? threadRoot,
  String? html,
}) =>
    EventItem(
      thread: thread,
      threadRoot: threadRoot,
      eventId: id.isEmpty ? null : id,
      transactionId: txn,
      canReply: id.isNotEmpty,
      canEdit: own,
      sender: own ? '@richard:switchboard.internal' : '@alice:switchboard.internal',
      senderName: own ? 'Richard' : 'Alice',
      isOwn: own,
      timestampMs: t0 + minutes * 60000,
      body: EventBody.text(body: body, formattedHtml: html),
      sendState: state,
      reactions: const [],
      isEdited: false,
      readBy: const [],
    );

TimelineItem item(EventItem e) => TimelineItem(uniqueId: e.eventId ?? e.transactionId!, kind: TimelineItemKind.event(e));

class FakeTimeline extends TimelineNotifier {
  FakeTimeline(this.items) : super(roomId);
  final List<EventItem> items;
  final calls = <String>[];

  @override
  TimelineState build() => TimelineState(items: [for (final e in items) item(e)], atStart: true);

  @override
  Future<void> send(String body, {List<String> mentions = const [], String? threadRoot}) async =>
      calls.add([if (threadRoot != null) 'in $threadRoot', 'send $body', ...mentions].join(' '));
  @override
  Future<void> reply(String body, String eventId, {List<String> mentions = const [], String? threadRoot}) async =>
      calls.add([if (threadRoot != null) 'in $threadRoot', 'reply $eventId $body'].join(' '));
  @override
  Future<void> edit(String id, String body) async => calls.add('edit $id $body');
  @override
  Future<void> unsend(String id) async => calls.add('unsend $id');
  @override
  Future<void> retry(String transactionId) async => calls.add('retry $transactionId');
  @override
  Future<void> cancel(String transactionId) async => calls.add('cancel $transactionId');
  @override
  Future<void> react(String eventId, String key) async => calls.add('react $eventId $key');
  @override
  Future<void> sendFile(
    String path,
    String mimeType, {
    int? width,
    int? height,
    int? durationMs,
    bool isVoice = false,
    String? threadRoot,
  }) async =>
      calls.add([if (threadRoot != null) 'in $threadRoot', 'file $path $mimeType'].join(' '));
}

/// A thread's replies as the core streams them, with the message that
/// started it first.
class FakeThread extends ThreadNotifier {
  FakeThread(super.key, this.items);
  final List<EventItem> items;

  @override
  TimelineState build() => TimelineState(items: [for (final e in items) item(e)], atStart: true);
}

/// Slack: no replies other than threads.
const threadsOnly = RoomFeatures(
  reply: 0,
  thread: 2,
  edit: 2,
  delete: 2,
  reaction: 2,
  allowedReactions: [],
  images: true,
  video: true,
  audio: true,
  voice: false,
  files: true,
  typingNotifications: true,
  readReceipts: true,
);

final room = RoomSummary(
  id: roomId,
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

final notices = <bool>[];

Future<FakeTimeline> open(
  WidgetTester tester,
  List<EventItem> events, {
  List<Member> typing = const [],
  List<Member> members = const [],
  RoomFeatures? features,
  Map<String, List<EventItem>> threads = const {},
}) async {
  notices.clear();
  final fake = FakeTimeline(events);
  await tester.pumpWidget(ProviderScope(
    overrides: [
      timelineProvider(roomId).overrideWith(() => fake),
      roomSummaryProvider(roomId).overrideWithValue(room),
      syncStatusProvider.overrideWithValue(const AsyncData(SyncStatus.running)),
      membersProvider(roomId).overrideWith((ref) async => {for (final m in members) m.userId: m}),
      typingProvider(roomId).overrideWith((ref) => Stream.value(typing)),
      typingNoticeProvider(roomId).overrideWithValue(notices.add),
      roomFeaturesProvider(roomId).overrideWith((ref) async => features),
      for (final MapEntry(key: rootId, value: replies) in threads.entries)
        threadProvider((roomId: roomId, rootId: rootId)).overrideWith(
          () => FakeThread((roomId: roomId, rootId: rootId), replies),
        ),
    ],
    child: const MaterialApp(home: ChatScreen(roomId: roomId)),
  ));
  // The typing dots animate forever, so pump frames rather than settle.
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
  return fake;
}

void main() {
  testWidgets('edit your own message from the long-press menu', (tester) async {
    final fake = await open(tester, [message(r'$1', 'Hello', own: true)]);
    await tester.longPress(find.text('Hello'));
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('Unsend'), findsOneWidget);

    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    expect(find.text('Editing message'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Hello there');
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(fake.calls, [r'edit $1 Hello there']);
    expect(find.text('Editing message'), findsNothing);
  });

  testWidgets("a bridge's stand-in for a photo isn't saved as the original", (tester) async {
    final standIn = EventItem(
      eventId: r'$reel',
      canReply: true,
      canEdit: false,
      sender: '@alice:switchboard.internal',
      senderName: 'Alice',
      isOwn: false,
      timestampMs: t0,
      body: const EventBody.image(body: 'reel', mxc: 'mxc://x/still', width: 400, height: 100),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const [],
      unresolvedMedia: 'permanent',
    );
    await open(tester, [standIn]);
    await tester.longPress(find.byWidgetPredicate((w) => w.runtimeType.toString() == '_UnresolvedMedia'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save to Photos'));
    await tester.pump();
    expect(find.text('Only a preview is here so far. Tap it to fetch the original, then save it.'), findsOneWidget);
  });

  testWidgets("swipe right to reply to someone else's message", (tester) async {
    final fake = await open(tester, [message(r'$2', 'Are you around?')]);
    expect(find.text('Edit'), findsNothing);
    await tester.drag(find.text('Are you around?'), const Offset(200, 0));
    await tester.pumpAndSettle();
    expect(find.text('Replying to Alice'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Yes');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(fake.calls, [r'reply $2 Yes']);
  });

  testWidgets('a failed message can be retried or dropped', (tester) async {
    final failed = message('', 'Lost', own: true, txn: 'txn1', state: const SendState.failed(error: 'offline', recoverable: true));
    final fake = await open(tester, [failed]);
    expect(find.byIcon(Icons.error_rounded), findsOneWidget);

    await tester.tap(find.text('Lost'));
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsNothing);
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Lost'));
    await tester.pumpAndSettle();
    await tester.tap(find.text("Don't send"));
    await tester.pumpAndSettle();
    expect(fake.calls, ['retry txn1', 'cancel txn1']);
  });

  testWidgets('a plain message sends as text', (tester) async {
    final fake = await open(tester, const []);
    await tester.enterText(find.byType(TextField), '  hi  ');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(fake.calls, ['send hi']);
  });

  group('threads', () {
    final root = message(
      r'$root',
      'Deploy is at 3',
      thread: const ThreadSummary(replyCount: 2, latestSenderName: 'Alice', latestText: 'Done'),
    );
    final replies = [
      root,
      message(r'$r1', 'On it', own: true, threadRoot: r'$root', minutes: 1),
      message(r'$r2', 'Done', threadRoot: r'$root', minutes: 2),
    ];

    testWidgets('a thread shows as a line under its message and opens in place', (tester) async {
      await open(tester, [root, message(r'$after', 'Lunch?', minutes: 5)], threads: {r'$root': replies});
      expect(find.text('2 replies'), findsOneWidget);
      expect(find.textContaining('Alice: Done'), findsOneWidget);
      // The replies aren't in the chat until the thread is opened.
      expect(find.text('On it'), findsNothing);

      await tester.tap(find.text('2 replies'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('On it'), findsOneWidget);
      expect(find.text('Done'), findsOneWidget);
      // The message that started it isn't repeated among its replies.
      expect(find.text('Deploy is at 3'), findsOneWidget);
      // Under the message, above what came after it in the chat.
      expect(tester.getTopLeft(find.text('Done')).dy, lessThan(tester.getTopLeft(find.text('Lunch?')).dy));
      expect(tester.getTopLeft(find.text('Done')).dy, greaterThan(tester.getTopLeft(find.text('Deploy is at 3')).dy));

      await tester.tap(find.text('2 replies'));
      await tester.pump();
      expect(find.text('On it'), findsNothing);
    });

    testWidgets('Reply in thread keeps the composer in the thread for every message after', (tester) async {
      final fake = await open(tester, [root], features: threadsOnly, threads: {r'$root': replies});
      await tester.tap(find.text('2 replies'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(find.widgetWithText(TextButton, 'Reply in thread'));
      await tester.pump();
      expect(find.text('Replying in thread'), findsOneWidget);

      for (final text in ['First', 'Second']) {
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
        await tester.pump();
      }
      expect(fake.calls, [r'in $root send First', r'in $root send Second']);
      expect(find.text('Replying in thread'), findsOneWidget);

      // Closing the banner goes back to the channel.
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pump();
      expect(find.text('Replying in thread'), findsNothing);
      await tester.enterText(find.byType(TextField), 'To everyone');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(fake.calls.last, 'send To everyone');
    });

    testWidgets('where the network has only threads, a swipe starts one', (tester) async {
      final fake = await open(tester, [message(r'$2', 'Are you around?')], features: threadsOnly, threads: {r'$2': []});
      await tester.drag(find.text('Are you around?'), const Offset(200, 0));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('Replying in thread'), findsOneWidget);
      expect(find.text('Thread'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'Yes');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      expect(fake.calls, [r'in $2 send Yes']);
    });

    testWidgets("networks without threads don't offer them", (tester) async {
      await open(tester, [message(r'$2', 'Are you around?')]);
      await tester.longPress(find.text('Are you around?'));
      await tester.pumpAndSettle();
      expect(find.text('Reply'), findsOneWidget);
      expect(find.text('Reply in thread'), findsNothing);
    });
  });

  testWidgets('typing: shows who is typing and sends our own notices', (tester) async {
    await open(tester, const [], typing: [Member(userId: '@alice:switchboard.internal', name: 'Alice')]);
    expect(find.text('Alice is typing'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'h');
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    expect(notices, [true], reason: 'one notice per 3 s while typing');

    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    expect(notices, [true, false], reason: 'sending stops typing');
  });

  testWidgets('"Seen" under your message in a DM', (tester) async {
    final read = EventItem(
      eventId: r'$9',
      canReply: true,
      canEdit: true,
      sender: '@richard:switchboard.internal',
      isOwn: true,
      timestampMs: t0,
      body: const EventBody.text(body: 'Read me'),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const ['@alice:switchboard.internal'],
    );
    await open(tester, [read]);
    expect(find.text('Seen'), findsOneWidget);
    expect(find.byIcon(Icons.done_all_rounded), findsOneWidget);
  });

  testWidgets('a bridge delivery failure shows on the message and offers Send again', (tester) async {
    final status = EventItem(
      eventId: r'$s1',
      canReply: false,
      canEdit: false,
      sender: '@whatsappbot:switchboard.internal',
      isOwn: false,
      timestampMs: t0,
      body: const EventBody.sendStatus(
        forEventId: r'$1',
        status: BridgeStatus.retriable,
        message: 'Not delivered to WhatsApp',
      ),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const [],
    );
    final fake = await open(tester, [message(r'$1', 'Hello', own: true), status]);
    expect(find.textContaining('Unsupported'), findsNothing, reason: 'status events are not shown');
    expect(find.byIcon(Icons.error_rounded), findsOneWidget);

    await tester.tap(find.text('Hello'));
    await tester.pumpAndSettle();
    expect(find.text('Not delivered'), findsOneWidget);
    expect(find.text('Not delivered to WhatsApp'), findsOneWidget);
    await tester.tap(find.text('Send again'));
    await tester.pumpAndSettle();
    expect(fake.calls, ['send Hello']);
  });

  testWidgets("actions the network can't do are hidden", (tester) async {
    const noEdits = RoomFeatures(
      reply: 2,
      thread: 0,
      edit: -2,
      delete: 2,
      reaction: 0,
      allowedReactions: [],
      images: false,
      video: false,
      audio: false,
      voice: false,
      files: false,
      typingNotifications: false,
      readReceipts: true,
    );
    await open(tester, [message(r'$1', 'Hello', own: true)], features: noEdits);
    expect(find.byIcon(Icons.add_circle_outline_rounded), findsNothing, reason: 'no media on this network');
    expect(find.byIcon(Icons.mic_none_rounded), findsNothing, reason: 'no voice notes either');

    await tester.longPress(find.text('Hello'));
    await tester.pumpAndSettle();
    expect(find.text('Reply'), findsOneWidget);
    expect(find.text('Unsend'), findsOneWidget);
    expect(find.text('Edit'), findsNothing);
    expect(find.text('👍'), findsNothing);
  });

  testWidgets('@ suggests members and sends a pill with m.mentions', (tester) async {
    final fake = await open(tester, const [], members: const [
      Member(userId: '@alice:switchboard.internal', name: 'Alice Smith'),
      Member(userId: '@bob:switchboard.internal', name: 'Bob'),
    ]);
    await tester.enterText(find.byType(TextField), 'hi @al');
    await tester.pump();
    await tester.pump(); // members load
    expect(find.text('Alice Smith'), findsOneWidget);
    expect(find.text('Bob'), findsNothing);

    await tester.tap(find.text('Alice Smith'));
    await tester.pump();
    expect(find.text('hi @Alice Smith '), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
    expect(fake.calls, [
      'send hi [Alice Smith](https://matrix.to/#/@alice:switchboard.internal) @alice:switchboard.internal',
    ]);
  });

  testWidgets('formatted messages render their styling and pills', (tester) async {
    final formatted = EventItem(
      eventId: r'$f',
      canReply: true,
      canEdit: false,
      sender: '@alice:switchboard.internal',
      isOwn: false,
      timestampMs: t0,
      body: const EventBody.text(
        body: '*bold* Richard',
        formattedHtml: '<strong>bold</strong> <a href="https://matrix.to/#/@richard:switchboard.internal">Richard</a>',
      ),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const [],
    );
    await open(tester, [formatted]);
    expect(find.text('bold Richard'), findsOneWidget, reason: 'the HTML is shown, not the plain fallback');
  });

  testWidgets('received equations and code render in the timeline, HTML or plain', (tester) async {
    EventItem received(String id, String body, String html) => EventItem(
          eventId: id,
          canReply: true,
          canEdit: false,
          sender: '@alice:switchboard.internal',
          senderName: 'Alice',
          isOwn: false,
          timestampMs: t0,
          body: EventBody.text(body: body, formattedHtml: html),
          sendState: const SendState.sent(),
          reactions: const [],
          isEdited: false,
          readBy: const [],
        );
    await open(tester, [
      // Formatted by the sender's client.
      received(r'$m1', r'Area $\pi r^2$', r'Area <span data-mx-maths="\pi r^2"><code>\pi r^2</code></span>'),
      // A plain body, as the core presents its equation and fence.
      received(
        r'$m2',
        "```python\nprint('\$x\$')\n```\n\$\$\\sqrt{2}\$\$",
        "<pre><code class=\"language-python\">print('\$x\$')\n</code></pre>"
            r'<div data-mx-maths="\sqrt{2}"><code>\sqrt{2}</code></div>',
      ),
    ]);
    expect(find.byType(InlineMath), findsOneWidget);
    expect(find.byType(DisplayMath), findsOneWidget);
    expect(find.byType(CodeBlockView), findsOneWidget);
    expect(find.text('python'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(CodeBlockView), matching: find.text(r"print('$x$')", findRichText: true)),
      findsOneWidget,
      reason: 'dollars in code stay literal',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('the composer explains equations and code once the draft uses them', (tester) async {
    await open(tester, const []);
    expect(find.byType(FormattingHelp), findsNothing);
    await tester.enterText(find.byType(TextField), r'costs $5');
    await tester.pump();
    expect(find.byType(FormattingHelp), findsOneWidget);
    final help = tester.widget<Text>(find.descendant(of: find.byType(FormattingHelp), matching: find.byType(Text)));
    final text = help.textSpan!.toPlainText();
    expect(text, contains(r'$x^2$ inline equation'));
    expect(text, contains(r'$$\frac{a}{b}$$ on its own line'));
    expect(text, contains('\\\u2060\$ for a dollar sign'));
    expect(text, contains('```python on the line before code'));
    await tester.enterText(find.byType(TextField), 'plain');
    await tester.pump();
    expect(find.byType(FormattingHelp), findsNothing);
  });

  testWidgets('sends, replies and edits pass the equations and fences as typed', (tester) async {
    final fake = await open(tester, [message(r'$1', 'Hello', own: true), message(r'$2', 'Question?', minutes: 1)]);
    const sent = 'Area \$\\pi r^2\$ for \\\$5\n```js\nconst x = 1;\n```';
    await tester.enterText(find.byType(TextField), sent);
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();

    await tester.drag(find.text('Question?'), const Offset(200, 0));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), r'$$\frac{1}{2}$$');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();

    await tester.longPress(find.text('Hello'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), r'Hello $x$');
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pumpAndSettle();
    expect(fake.calls, ['send $sent', r'reply $2 $$\frac{1}{2}$$', r'edit $1 Hello $x$']);
  });

  testWidgets('the mic shows while the composer is empty, Send once there is text', (tester) async {
    await open(tester, const []);
    expect(find.byIcon(Icons.mic_none_rounded), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'hi');
    await tester.pump();
    expect(find.byIcon(Icons.mic_none_rounded), findsNothing);
    expect(find.byIcon(Icons.arrow_upward_rounded), findsOneWidget);
  });

  testWidgets("a bridge's link preview shows under the message", (tester) async {
    final linked = EventItem(
      eventId: r'$l',
      canReply: true,
      canEdit: false,
      sender: '@alice:switchboard.internal',
      isOwn: false,
      timestampMs: t0,
      body: const EventBody.text(body: 'look https://example.com/x'),
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: false,
      readBy: const [],
      linkPreview: const LinkPreview(
        url: 'https://example.com/x',
        title: 'Example page',
        description: 'What the sender saw',
        siteName: 'Example',
      ),
    );
    await open(tester, [linked]);
    expect(find.text('Example page'), findsOneWidget);
    expect(find.text('What the sender saw'), findsOneWidget);
  });

  testWidgets('conversation golden: every bubble state', (tester) async {
    tester.view.physicalSize = const Size(1179, 2556);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    EventItem ev(
      String id,
      EventBody body, {
      bool own = false,
      String sender = '@alice:switchboard.internal',
      String? name = 'Alice',
      int minutes = 0,
      SendState state = const SendState.sent(),
      List<Reaction> reactions = const [],
      ReplyPreview? reply,
      bool edited = false,
      List<String> readBy = const [],
      String? txn,
    }) =>
        EventItem(
          eventId: id.isEmpty ? null : id,
          transactionId: txn,
          canReply: true,
          canEdit: own,
          sender: own ? '@richard:switchboard.internal' : sender,
          senderName: own ? 'Richard' : name,
          isOwn: own,
          timestampMs: t0 + minutes * 60000,
          body: body,
          sendState: state,
          reactions: reactions,
          replyTo: reply,
          isEdited: edited,
          readBy: readBy,
        );
    final events = [
      ev(r'$1', const EventBody.text(body: 'Morning all'), minutes: 0),
      ev(r'$2', const EventBody.text(body: 'Who is in for lunch?'), minutes: 1,
          reactions: const [Reaction(key: '👍', count: 2, byMe: true)]),
      ev(r'$3', const EventBody.text(body: 'Me'), sender: '@bob:switchboard.internal', name: 'Bob', minutes: 2),
      ev(r'$4', const EventBody.text(body: 'Count me in'), own: true, minutes: 3,
          reply: const ReplyPreview(eventId: r'$2', senderName: 'Alice', text: 'Who is in for lunch?'),
          readBy: const ['@alice:switchboard.internal']),
      ev(r'$5', const EventBody.text(body: 'Fixed the typo'), own: true, minutes: 4, edited: true),
      ev(r'$6', const EventBody.redacted(), minutes: 5),
      ev('', const EventBody.text(body: 'On its way'), own: true, minutes: 6, txn: 't1', state: const SendState.sending()),
      ev('', const EventBody.text(body: 'This one failed'), own: true, minutes: 7, txn: 't2',
          state: const SendState.failed(error: 'offline', recoverable: true)),
    ];
    final fake = FakeTimeline(events);
    await tester.pumpWidget(ProviderScope(
      overrides: [
        timelineProvider(roomId).overrideWith(() => fake),
        roomSummaryProvider(roomId).overrideWithValue(RoomSummary(
          id: roomId,
          name: 'Lunch',
          network: const Network(id: 'whatsapp', name: 'WhatsApp'),
          isDm: false,
          dmUserIds: const [],
          memberCount: 2,
          heroUserIds: const [],
          isInvite: false,
          isFavourite: false,
          isLowPriority: false,
          isMarkedUnread: false,
          unreadCount: 0,
          mentionCount: 0,
          unreadMessages: 0,
        )),
        syncStatusProvider.overrideWithValue(const AsyncData(SyncStatus.running)),
        membersProvider(roomId).overrideWith((ref) async => {
              '@alice:switchboard.internal': const Member(userId: '@alice:switchboard.internal', name: 'Alice'),
            }),
        typingProvider(roomId).overrideWith((ref) => Stream.value(const [])),
        typingNoticeProvider(roomId).overrideWithValue((_) {}),
        roomFeaturesProvider(roomId).overrideWith((ref) async => null),
      ],
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: buildTheme(Brightness.light),
        home: const ChatScreen(roomId: roomId),
      ),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await expectLater(find.byType(ChatScreen), matchesGoldenFile('goldens/conversation.png'));
  });

  group('desktop', () {
    final linux = TargetPlatformVariant.only(TargetPlatform.linux);

    Future<void> key(WidgetTester tester, LogicalKeyboardKey k, {bool shift = false}) async {
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(k);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
    }

    testWidgets('Enter sends and Shift+Enter does not', variant: linux, (tester) async {
      final fake = await open(tester, const []);
      await tester.enterText(find.byType(TextField), 'hi');
      await key(tester, LogicalKeyboardKey.enter, shift: true);
      expect(fake.calls, isEmpty);
      await key(tester, LogicalKeyboardKey.enter);
      expect(fake.calls, ['send hi']);
    });

    testWidgets('↑ in an empty composer edits your last message, Esc cancels', variant: linux, (tester) async {
      await open(tester, [
        message(r'$1', 'First', own: true),
        message(r'$2', 'Second', own: true, minutes: 1),
        message(r'$3', 'From Alice', minutes: 2),
      ]);
      await tester.showKeyboard(find.byType(TextField));
      await key(tester, LogicalKeyboardKey.arrowUp);
      expect(find.text('Editing message'), findsOneWidget);
      expect(find.widgetWithText(TextField, 'Second'), findsOneWidget);

      await key(tester, LogicalKeyboardKey.escape);
      expect(find.text('Editing message'), findsNothing);
      expect(find.widgetWithText(TextField, 'Second'), findsNothing);
    });

    testWidgets('right-click opens the actions as a menu, with reactions', variant: linux, (tester) async {
      final fake = await open(tester, [message(r'$2', 'Are you around?')]);
      await tester.tap(find.text('Are you around?'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.text('Reply'), findsOneWidget);
      await tester.tap(find.text('👍'));
      await tester.pumpAndSettle();
      expect(fake.calls, [r'react $2 👍']);

      await tester.tap(find.text('Are you around?'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reply'));
      await tester.pumpAndSettle();
      expect(find.text('Replying to Alice'), findsOneWidget);
    });

    Future<void> paste(WidgetTester tester, {List<String> files = const [], String? text}) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('pasteboard'),
        (call) async => call.method == 'files' ? files : null,
      );
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData' ? {'text': text} : null,
      );
      addTearDown(() {
        messenger.setMockMethodCallHandler(const MethodChannel('pasteboard'), null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      await tester.showKeyboard(find.byType(TextField));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
    }

    testWidgets('Ctrl+V with a copied file asks, then sends it', variant: linux, (tester) async {
      final fake = await open(tester, const []);
      await paste(tester, files: ['/home/me/report.pdf']);
      expect(find.text('Send report.pdf?'), findsOneWidget);
      await tester.tap(find.text('Send'));
      await tester.pumpAndSettle();
      expect(fake.calls, ['file /home/me/report.pdf application/pdf']);
    });

    testWidgets('Ctrl+V with only text pastes the text', variant: linux, (tester) async {
      final fake = await open(tester, const []);
      await paste(tester, text: 'hello');
      expect(find.widgetWithText(TextField, 'hello'), findsOneWidget);
      expect(fake.calls, isEmpty);
    });

    group('emoji', () {
      setUp(() => EmojiCatalog.instance = EmojiCatalog.parse(File('linux/emoji/catalog.json').readAsStringSync()));
      tearDown(() => EmojiCatalog.instance = null);

      final composer = find.byWidgetPredicate((w) => w is TextField && w.decoration?.hintText == 'Message');
      TextEditingController draft(WidgetTester tester) => tester.widget<TextField>(composer).controller!;

      /// Text from the input method, replacing the selection.
      Future<void> commit(WidgetTester tester, String text) async {
        final v = draft(tester).value;
        tester.testTextInput.updateEditingValue(TextEditingValue(
          text: v.text.replaceRange(v.selection.start, v.selection.end, text),
          selection: TextSelection.collapsed(offset: v.selection.start + text.length),
          composing: v.composing,
        ));
        await tester.pump();
      }

      /// Types a character as GTK delivers it: the key event, then its text
      /// from the input method.
      Future<void> typeKey(WidgetTester tester, String char, {bool keyEvent = true}) async {
        if (keyEvent) {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.semicolon, character: char);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        }
        await commit(tester, char);
      }

      Future<void> colon(WidgetTester tester) => typeKey(tester, ':');

      /// Only the key event for [char], its text still to come.
      Future<void> pressKey(WidgetTester tester, String char) async {
        if (char == ':') {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.semicolon, character: ':');
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        } else {
          await tester.sendKeyEvent(LogicalKeyboardKey(char.toLowerCase().codeUnitAt(0)), character: char);
        }
      }

      testWidgets('a typed closing colon turns a known shortcode into its emoji', variant: linux, (tester) async {
        await open(tester, const []);
        await tester.enterText(composer, 'so funny :joy');
        await colon(tester);
        expect(draft(tester).text, 'so funny \u{1F602}');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 'so funny \u{1F602}'.length));

        // In the middle of the draft, the caret lands after the emoji.
        draft(tester).value = const TextEditingValue(
          text: 'a :flag-gb b',
          selection: TextSelection.collapsed(offset: 10),
        );
        await colon(tester);
        expect(draft(tester).text, 'a \u{1F1EC}\u{1F1E7} b');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 6));
      });

      testWidgets('unknown and protected shortcodes stay as typed', variant: linux, (tester) async {
        await open(tester, const []);
        for (final text in [':nope', 'see `x :joy', '```\n:joy', 'https://example.com/:joy', '[a](https://x.y/ :joy']) {
          await tester.enterText(composer, text);
          await colon(tester);
          expect(draft(tester).text, '$text:');
        }
      });

      testWidgets('a colon key that gets ahead of the text before it still expands the whole shortcode', variant: linux, (tester) async {
        await open(tester, const []);
        // The colon's key event comes in while the text of "b" and "2" is
        // still on its way: judged then, ":flag-g" is unknown and ":cat" is
        // 🐱.
        await tester.enterText(composer, 'a :flag-g');
        await pressKey(tester, 'b');
        await pressKey(tester, ':');
        expect(draft(tester).text, 'a :flag-g');
        await commit(tester, 'b');
        await commit(tester, ':');
        expect(draft(tester).text, 'a \u{1F1EC}\u{1F1E7}');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 6));

        await tester.enterText(composer, ':cat');
        await pressKey(tester, '2');
        await pressKey(tester, ':');
        await commit(tester, '2');
        await commit(tester, ':');
        expect(draft(tester).text, '\u{1F408}');

        // A colon that arrives with no key event of its own is left alone.
        await tester.enterText(composer, ':joy');
        await typeKey(tester, ':', keyEvent: false);
        expect(draft(tester).text, ':joy:');
      });

      testWidgets('a colon key whose text never came does not expand a later colon', variant: linux, (tester) async {
        await open(tester, const []);
        await tester.enterText(composer, '');
        // Its text never comes; then text typed with no keys, and a colon.
        await pressKey(tester, ':');
        for (final c in 'Later :joy:'.split('')) {
          await commit(tester, c);
        }
        expect(draft(tester).text, 'Later :joy:');

        // Or keys typed after it, each with its text.
        await tester.enterText(composer, '');
        await pressKey(tester, ':');
        for (final c in 'Later :joy'.split('')) {
          await typeKey(tester, c);
        }
        await typeKey(tester, ':', keyEvent: false);
        expect(draft(tester).text, 'Later :joy:');
      });

      testWidgets('the Markdown grammar the message is sent with has the last word', variant: linux, (tester) async {
        final asked = <(String, int, int)>[];
        markdownProse = (draft, start, end) {
          asked.add((draft, start, end));
          // As core's prose_at: a fence in a quote makes the rest code.
          return !draft.contains('~~~');
        };
        addTearDown(() => markdownProse = null);
        await open(tester, const []);
        draft(tester).value = const TextEditingValue(text: '> ~~~\n> :joy', selection: TextSelection.collapsed(offset: 12));
        await colon(tester);
        expect(draft(tester).text, '> ~~~\n> :joy:');
        expect(asked, [('> ~~~\n> :joy:', 8, 13)]);

        draft(tester).value = const TextEditingValue(text: '> quoted :joy', selection: TextSelection.collapsed(offset: 13));
        await colon(tester);
        expect(draft(tester).text, '> quoted \u{1F602}');
      });

      testWidgets('while the input method is composing, a colon is left to it', variant: linux, (tester) async {
        await open(tester, const []);
        await tester.showKeyboard(composer);
        draft(tester).value = const TextEditingValue(
          text: ':joy',
          selection: TextSelection.collapsed(offset: 4),
          composing: TextRange(start: 1, end: 4),
        );
        await colon(tester);
        expect(draft(tester).text, ':joy:');
      });

      testWidgets('pasted shortcodes stay as they are', variant: linux, (tester) async {
        await open(tester, const []);
        await paste(tester, text: 'say :joy: and :+1:');
        expect(draft(tester).text, 'say :joy: and :+1:');
      });

      testWidgets('shortcodes are Linux only', variant: TargetPlatformVariant.only(TargetPlatform.macOS), (tester) async {
        await open(tester, const []);
        await tester.enterText(composer, ':joy');
        await colon(tester);
        expect(draft(tester).text, ':joy:');
        expect(find.byTooltip('Emoji'), findsNothing);
      });

      testWidgets('the picker inserts at the caret and hands focus back', variant: linux, (tester) async {
        await open(tester, const []);
        draft(tester).value = const TextEditingValue(text: 'hi there', selection: TextSelection.collapsed(offset: 2));
        await tester.tap(find.byTooltip('Emoji'));
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPicker), findsOneWidget);

        await tester.tap(find.text('\u{1F602}'));
        await tester.pump();
        expect(draft(tester).text, 'hi\u{1F602} there');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 4));
        expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);

        // Searching takes the focus; the next pick still lands at the caret.
        await tester.enterText(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)), 'flag-gb');
        await tester.pump();
        await tester.tap(find.text('\u{1F1EC}\u{1F1E7}'));
        await tester.pumpAndSettle();
        expect(draft(tester).text, 'hi\u{1F602}\u{1F1EC}\u{1F1E7} there');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 8));
        expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);

        await tester.tap(find.byTooltip('Skin tone'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('✋\u{1F3FD}').last);
        await tester.pumpAndSettle();
        await tester.enterText(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)), 'woman-running');
        await tester.pump();
        await tester.tap(find.text('\u{1F3C3}\u{1F3FD}‍♀️'));
        await tester.pumpAndSettle();
        expect(draft(tester).text, 'hi\u{1F602}\u{1F1EC}\u{1F1E7}\u{1F3C3}\u{1F3FD}‍♀️ there');

        // Esc from the search field closes the picker; the caret stays put.
        await tester.enterText(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)), 'joy');
        await tester.pump();
        expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isFalse);
        await key(tester, LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(find.byType(EmojiPicker), findsNothing);
        expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);
        expect(draft(tester).selection.isCollapsed, isTrue);
      });

      testWidgets('each person in a pair of people takes their own tone from the picker', variant: linux, (tester) async {
        await open(tester, const []);
        draft(tester).value = const TextEditingValue(text: 'deal ', selection: TextSelection.collapsed(offset: 5));
        await tester.tap(find.byTooltip('Emoji'));
        await tester.pumpAndSettle();
        await tester.enterText(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)), 'handshake');
        await tester.pump();
        await tester.longPress(find.descendant(of: find.byType(GridView), matching: find.text('\u{1F91D}')));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsOneWidget);
        // The base emoji and 25 pairs, light-light to dark-dark.
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.byType(InkWell)), findsNWidgets(26));
        const lightDark = '\u{1FAF1}\u{1F3FB}\u200D\u{1FAF2}\u{1F3FF}';
        expect(find.bySemanticsLabel('handshake, light and dark skin tones'), findsOneWidget);
        await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text(lightDark)));
        await tester.pumpAndSettle();
        expect(find.byType(AlertDialog), findsNothing);
        expect(draft(tester).text, 'deal $lightDark');
        expect(draft(tester).selection, const TextSelection.collapsed(offset: 5 + lightDark.length));
        expect(tester.widget<TextField>(composer).focusNode!.hasFocus, isTrue);

        // One person: the five tones. Right-click works as well.
        await tester.enterText(find.descendant(of: find.byType(EmojiPicker), matching: find.byType(TextField)), '+1');
        await tester.pump();
        await tester.tap(find.descendant(of: find.byType(GridView), matching: find.text('\u{1F44D}')), buttons: kSecondaryButton);
        await tester.pumpAndSettle();
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.byType(InkWell)), findsNWidgets(6));
        await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.text('\u{1F44D}\u{1F3FE}')));
        await tester.pumpAndSettle();
        expect(draft(tester).text, 'deal $lightDark\u{1F44D}\u{1F3FE}');
      });

      testWidgets('at the smallest window the picker leaves the draft and send button in view', variant: linux, (tester) async {
        tester.view.physicalSize = const Size(420, 480);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await open(tester, const []);
        draft(tester).value = const TextEditingValue(
          text: 'one\ntwo\nthree\nfour\nfive\nsix',
          selection: TextSelection.collapsed(offset: 27),
        );
        await tester.pumpAndSettle();
        final field = tester.getRect(composer);
        await tester.tap(find.byTooltip('Emoji'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.byType(EmojiPicker), findsOneWidget);
        // The draft keeps its six lines and stays on screen, with the send
        // button, and the picker shows emoji in the space left.
        expect(tester.getRect(composer).height, field.height);
        expect(tester.getRect(composer).bottom, lessThanOrEqualTo(480));
        final send = find.byIcon(Icons.arrow_upward_rounded);
        expect(tester.getRect(send).bottom, lessThanOrEqualTo(480));
        expect(tester.getRect(find.byType(EmojiPicker)).bottom, lessThanOrEqualTo(tester.getRect(composer).top));
        expect(find.descendant(of: find.byType(GridView), matching: find.text('\u{1F602}')), findsOneWidget);
        await tester.tap(send);
        await tester.pumpAndSettle();
        expect(draft(tester).text, isEmpty);

        // Shorter than supported, still nothing overflows.
        tester.view.physicalSize = const Size(420, 330);
        draft(tester).value = const TextEditingValue(text: 'one\ntwo\nthree\nfour\nfive\nsix');
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      });

      testWidgets('emoji go out unchanged when sending, replying and editing', variant: linux, (tester) async {
        final fake = await open(tester, [
          message(r'$1', 'Hello', own: true),
          message(r'$2', 'Are you around? \u{1F44B}\u{1F3FD}', minutes: 1),
        ]);
        await tester.enterText(composer, 'yes :+1');
        await colon(tester);
        await key(tester, LogicalKeyboardKey.enter);

        await tester.tap(find.text('Are you around? \u{1F44B}\u{1F3FD}'), buttons: kSecondaryButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Reply'));
        await tester.pumpAndSettle();
        await tester.enterText(composer, '\u{1F469}‍\u{1F469}‍\u{1F467} :joy');
        await colon(tester);
        await key(tester, LogicalKeyboardKey.enter);

        await tester.tap(find.text('Hello'), buttons: kSecondaryButton);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.enterText(composer, 'Hello :uk');
        await colon(tester);
        await key(tester, LogicalKeyboardKey.enter);

        expect(fake.calls, [
          'send yes \u{1F44D}',
          'reply \$2 \u{1F469}‍\u{1F469}‍\u{1F467} \u{1F602}',
          'edit \$1 Hello \u{1F1EC}\u{1F1E7}',
        ]);
      });

      testWidgets('the composer and messages draw emoji in the bundled font', variant: linux, (tester) async {
        debugEmojiFontLoaded = true;
        addTearDown(() => debugEmojiFontLoaded = false);
        await open(tester, [
          message(
            r'$1',
            'plain \u{1F602} `code \u{1F44D}\u{1F3FD}`',
            html: 'plain \u{1F602} <code>code \u{1F44D}\u{1F3FD}</code>',
          ),
        ]);
        // After the fonts Flutter's Linux text theme falls back to.
        final linuxFallback = [...?Typography.blackHelsinki.bodyLarge!.fontFamilyFallback, emojiFontFamily];
        expect(tester.widget<TextField>(composer).style?.fontFamilyFallback, linuxFallback);
        final rich = tester.widget<RichText>(find.descendant(of: find.byType(MessageText), matching: find.byType(RichText)));
        final spans = <TextStyle?>[];
        void walk(InlineSpan span) {
          spans.add(span.style);
          if (span is TextSpan) span.children?.forEach(walk);
        }

        walk(rich.text);
        expect(spans.firstWhere((s) => s?.fontFamilyFallback?.last == emojiFontFamily)?.fontFamilyFallback, linuxFallback);
        expect(spans.where((s) => s?.fontFamily == 'Menlo').single?.fontFamilyFallback, ['Courier', emojiFontFamily]);

        // Each emoji is set in the bundled font itself: DejaVu Sans, one of
        // the theme's fallbacks, would otherwise draw 😂 in monochrome.
        String? fontOf(String text) {
          String? found;
          void find(InlineSpan span, String? family) {
            if (span is! TextSpan) return;
            family = span.style?.fontFamily ?? family;
            if (span.text == text) found = family;
            span.children?.forEach((c) => find(c, family));
          }

          find(rich.text, null);
          return found;
        }

        expect(fontOf('\u{1F602}'), emojiFontFamily);
        expect(fontOf('\u{1F44D}\u{1F3FD}'), emojiFontFamily);
        expect(fontOf('code '), 'Menlo');
        expect(rich.text.toPlainText(), 'plain \u{1F602} code \u{1F44D}\u{1F3FD}');

        await tester.enterText(composer, 'hi \u{1F602} 10');
        final draft = tester.widget<TextField>(composer).controller!;
        final drawn = draft.buildTextSpan(context: tester.element(composer), withComposing: false);
        expect(drawn.toPlainText(), 'hi \u{1F602} 10');
        expect([for (final c in drawn.children!.cast<TextSpan>()) (c.text, c.style?.fontFamily)], [
          ('hi ', null),
          ('\u{1F602}', emojiFontFamily),
          (' 10', null),
        ]);
      });
    });

    testWidgets('hovering a message shows Reply', variant: linux, (tester) async {
      await open(tester, [message(r'$2', 'Are you around?')]);
      final reply = find.byTooltip('Reply');
      expect(tester.widget<Visibility>(find.ancestor(of: reply, matching: find.byType(Visibility))).visible, isFalse);

      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: tester.getCenter(find.text('Are you around?')));
      await tester.pump();
      expect(tester.widget<Visibility>(find.ancestor(of: reply, matching: find.byType(Visibility))).visible, isTrue);

      await tester.tap(reply);
      await tester.pump();
      expect(find.text('Replying to Alice'), findsOneWidget);
    });
  });
}
