import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switchboard/src/rust/api/client.dart';
import 'package:switchboard/src/rust/api/types.dart';
import 'package:switchboard/src/state/session.dart';
import 'package:switchboard/src/ui/save_media.dart';

// The fixtures the demo's "Saved media" chat uploads.
final png = File('integration_test/fixtures/pier.png').readAsBytesSync();
final mp4 = File('integration_test/fixtures/harbour.mp4').readAsBytesSync();

Uint8List bytes(List<int> head) => Uint8List.fromList([...head, ...List.filled(32, 0)]);
Uint8List ascii(String head) => bytes(head.codeUnits);

/// Serves each original from [originals]; anything else isn't on the server.
class FakeCore implements SwitchboardCore {
  FakeCore(this.originals);
  final Map<String, Uint8List> originals;
  final requests = <String>[];

  /// When set, downloads wait for it.
  Completer<void>? gate;

  /// Messages as they are now, by event ID, for [currentEvent]; a missing
  /// one isn't in the room. [lookupFails] makes the lookup fail.
  final events = <String, EventItem>{};
  var lookupFails = false;

  @override
  Future<Uint8List> media({required String mxc, required int width, required int height}) async {
    requests.add('$mxc ${width}x$height');
    await gate?.future;
    final b = originals[mxc];
    if (b == null) throw Exception('M_NOT_FOUND');
    return b;
  }

  @override
  Future<TimelineItem?> currentEvent({required String roomId, required String eventId}) async {
    if (lookupFails) throw Exception('connection refused');
    final e = events[eventId];
    return e == null ? null : TimelineItem(uniqueId: eventId, kind: TimelineItemKind.event(e));
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

EventItem event(EventBody body, {String? unresolvedMedia}) => EventItem(
      eventId: r'$reel',
      canReply: true,
      canEdit: false,
      sender: '@iris:switchboard.internal',
      isOwn: false,
      timestampMs: 0,
      body: body,
      sendState: const SendState.sent(),
      reactions: const [],
      isEdited: unresolvedMedia == null,
      readBy: const [],
      unresolvedMedia: unresolvedMedia,
    );

/// A list whose elements can't be read, so writing it fails part way.
class Unreadable extends ListBase<int> {
  @override
  int length = 8;
  @override
  int operator [](int index) => throw const FileSystemException('disk full');
  @override
  void operator []=(int index, int value) {}
}

const photo = MediaAttachment(mxc: 'mxc://x/photo', video: false, caption: 'Sunset at the pier', filename: 'pier.png');
const video = MediaAttachment(mxc: 'mxc://x/video', video: true, caption: 'harbour.mp4', mimetype: 'video/mp4');

void main() {
  group('type', () {
    test('comes from the file signature', () {
      expect(sniffMediaType(png)?.extension, 'png');
      expect(sniffMediaType(mp4)?.extension, 'mp4');
      expect(sniffMediaType(bytes([0xFF, 0xD8, 0xFF, 0xE0]))?.extension, 'jpg');
      expect(sniffMediaType(ascii('GIF89a'))?.extension, 'gif');
      expect(sniffMediaType(ascii('RIFF\x00\x00\x00\x00WEBPVP8 '))?.extension, 'webp');
      expect(sniffMediaType(ascii('\x00\x00\x00\x18ftypheic'))?.mimetype, 'image/heic');
      expect(sniffMediaType(ascii('\x00\x00\x00\x14ftypqt  '))?.extension, 'mov');
      expect(sniffMediaType(bytes([0x1A, 0x45, 0xDF, 0xA3, ...'webm'.codeUnits]))?.extension, 'webm');
      expect(sniffMediaType(ascii('neither a photo nor a video')), isNull);
      expect(sniffMediaType(Uint8List(0)), isNull);
    });

    test('trusts the bytes over the message, then the message, then gives up', () {
      // A PNG sent as a JPEG keeps its real type.
      const wrong = MediaAttachment(mxc: 'm', video: false, mimetype: 'image/jpeg');
      expect(mediaTypeOf(png, wrong).extension, 'png');
      const mov = MediaAttachment(mxc: 'm', video: true, mimetype: 'video/quicktime; codecs=avc1');
      expect(mediaTypeOf(ascii('????'), mov).extension, 'mov');
      expect(
        () => mediaTypeOf(ascii('????'), const MediaAttachment(mxc: 'm', video: false)),
        throwsA(isA<SaveMediaFailure>().having((e) => e.message, 'message', contains("can't tell what kind of file"))),
      );
    });
  });

  group('file name', () {
    final pngType = sniffMediaType(png)!;
    final mp4Type = sniffMediaType(mp4)!;
    String name(String caption, {String? filename, MediaType? type}) =>
        saveFileName(MediaAttachment(mxc: 'm', video: false, caption: caption, filename: filename), type ?? pngType);

    test("is the file's own name, with its real extension", () {
      expect(name('Sunset at the pier', filename: 'pier.png'), 'pier.png');
      expect(name('Sunset', filename: 'IMG_1.jpg'), 'IMG_1.png');
      expect(name('Sunset', filename: 'IMG_1.JPEG'), 'IMG_1.png');
      expect(name('clip.mov', type: mp4Type), 'clip.mp4');
    });

    test('falls back to the caption, keeping dots that are not extensions', () {
      expect(name('Sunset at the pier'), 'Sunset at the pier.png');
      expect(name('Release v1.2'), 'Release v1.2.png');
      expect(name('Sunset', filename: '  '), 'Sunset.png');
    });

    test('is safe for a file system', () {
      expect(name('../../etc/passwd'), 'passwd.png');
      expect(name(r'C:\Users\me\shot.png'), 'shot.png');
      expect(name('a: b? <c> "d" | e*\n\tf'), 'a_ b_ _c_ _d_ _ e___f.png');
      expect(name('.hidden'), 'hidden.png');
      expect(name('ends with dots...'), 'ends with dots.png');
      expect(name('x' * 100).length, 60 + '.png'.length);
      // Cut on characters, not halfway through one.
      expect(name('😀' * 70), '${'😀' * 60}.png');
    });

    test('has a plain name when nothing else will do', () {
      expect(name(''), 'photo.png');
      expect(name('...'), 'photo.png');
      expect(name('', type: mp4Type), 'video.mp4');
    });

    test('for sharing, keeps the name the message gives, extension and all', () {
      expect(shareFileName(photo), 'pier.png');
      expect(shareFileName(video), 'harbour.mp4');
      expect(shareFileName(const MediaAttachment(mxc: 'm', video: true, caption: 'clip.avi')), 'clip.avi');
      expect(shareFileName(const MediaAttachment(mxc: 'm', video: false, caption: 'Sunset', mimetype: 'image/gif')),
          'Sunset.gif');
      expect(shareFileName(const MediaAttachment(mxc: 'm', video: true, caption: '')), 'video.mp4');
    });
  });

  group('Downloads', () {
    final home = {'HOME': '/home/alex'};

    test("is XDG's Downloads folder", () async {
      final dir = await downloadsDirectory(xdg: () async => Directory('/home/alex/Téléchargements'), environment: home);
      expect(dir.path, '/home/alex/Téléchargements');
    });

    test('is ~/Downloads when XDG names none, not the home folder', () async {
      // xdg-user-dir answers with the home folder for a name it doesn't have.
      for (final xdg in <Future<Directory?> Function()>[
        () async => Directory('/home/alex'),
        () async => Directory('/home/alex/'),
        () async => null,
        () async => throw const ProcessException('xdg-user-dir', []),
      ]) {
        expect((await downloadsDirectory(xdg: xdg, environment: home)).path, '/home/alex/Downloads');
      }
      await expectLater(
        downloadsDirectory(xdg: () async => null, environment: const {}),
        throwsA(isA<SaveMediaFailure>()),
      );
    });
  });

  group('saving a file', () {
    late Directory tmp;
    setUp(() => tmp = Directory.systemTemp.createTempSync('save-media-test-'));
    tearDown(() => tmp.deleteSync(recursive: true));

    List<String> names(Directory dir) => [for (final f in dir.listSync()) f.uri.pathSegments.last]..sort();

    test('makes the folder and writes the bytes', () async {
      final dir = Directory('${tmp.path}/Downloads');
      final file = await saveNewFile(dir, 'pier.png', png);
      expect(file.path, '${dir.path}/pier.png');
      expect(file.readAsBytesSync(), png);
    });

    test('never overwrites: a second save gets a numbered name', () async {
      await saveNewFile(tmp, 'pier.png', png);
      final second = await saveNewFile(tmp, 'pier.png', [1, 2, 3]);
      final third = await saveNewFile(tmp, 'pier.png', [4]);
      expect(names(tmp), ['pier (2).png', 'pier (3).png', 'pier.png']);
      expect(File('${tmp.path}/pier.png').readAsBytesSync(), png);
      expect(second.readAsBytesSync(), [1, 2, 3]);
      expect(third.readAsBytesSync(), [4]);
      // A folder in the way counts as taken too.
      Directory('${tmp.path}/clip.mp4').createSync();
      expect((await saveNewFile(tmp, 'clip.mp4', mp4)).path, endsWith('/clip (2).mp4'));
    });

    test('removes the file it claimed when writing fails', () async {
      await expectLater(saveNewFile(tmp, 'pier.png', Unreadable()), throwsA(anything));
      expect(names(tmp), isEmpty);
    });
  });

  group('saveMedia', () {
    late Directory tmp;
    late FakeCore core;
    final calls = <MethodCall>[];
    final staged = <String, Uint8List>{};
    var access = true;
    PlatformException? rejection;

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('save-media-test-');
      Directory('${tmp.path}/tmp').createSync();
      core = FakeCore({'mxc://x/photo': png, 'mxc://x/video': mp4});
      calls.clear();
      staged.clear();
      access = true;
      rejection = null;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('gal'), (call) async {
        calls.add(call);
        return access;
      });
      messenger.setMockMethodCallHandler(photosChannel, (call) async {
        calls.add(call);
        final path = (call.arguments as Map)['path'] as String;
        staged[path] = File(path).readAsBytesSync();
        if (rejection != null) throw rejection!;
        return null;
      });
      messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async {
        return '${tmp.path}/tmp';
      });
    });

    tearDown(() {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final name in ['gal', 'switchboard/photos', 'plugins.flutter.io/path_provider']) {
        messenger.setMockMethodCallHandler(MethodChannel(name), null);
      }
      tmp.deleteSync(recursive: true);
    });

    /// Taps Save for [media] (or runs [action]) and returns what the snack
    /// bar says. [whileSaving] runs once the save has started.
    Future<String> save(
      WidgetTester tester,
      MediaAttachment? media, {
      void Function(BuildContext context, WidgetRef ref)? action,
      Future<void> Function()? whileSaving,
    }) async {
      final shown = ValueNotifier(true);
      await tester.pumpWidget(ProviderScope(
        overrides: [
          coreProvider.overrideWithValue(core),
          downloadsDirectoryProvider.overrideWithValue(() async => Directory('${tmp.path}/Downloads')),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: shown,
              builder: (_, show, _) => !show
                  ? const Text('Closed')
                  : Consumer(
                      builder: (context, ref, _) => TextButton(
                        onPressed: () => action != null ? action(context, ref) : saveMedia(context, ref, media!),
                        child: const Text('Save'),
                      ),
                    ),
            ),
          ),
        ),
      ));
      await tester.runAsync(() async {
        await tester.tap(find.text('Save'));
        if (whileSaving != null) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          // The screen that asked goes away mid-save.
          shown.value = false;
          await tester.pump();
          expect(find.text('Closed'), findsOneWidget);
          await whileSaving();
        }
        for (var i = 0; i < 50 && find.byType(SnackBar).evaluate().isEmpty; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
          await tester.pump();
        }
      });
      await tester.pump();
      final text = tester.widget<Text>(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)).first);
      tester.state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger)).removeCurrentSnackBar();
      await tester.pump();
      return text.data!;
    }

    testWidgets('on iOS, imports the original through PhotoKit and cleans up', variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      expect(await save(tester, photo), 'Saved to Photos');
      expect(await save(tester, video), 'Saved to Photos');
      final imports = calls.where((c) => c.method == 'import').map((c) => c.arguments as Map).toList();
      expect([for (final i in imports) (i['name'], i['video'])], [('pier.png', false), ('harbour.mp4', true)]);
      expect(staged.values.toList(), [png, mp4]);
      // Only the original was asked for, and nothing staged is left behind.
      expect(core.requests, ['mxc://x/photo 0x0', 'mxc://x/video 0x0']);
      expect(staged.keys.where((p) => File(p).existsSync()), isEmpty);
      expect(Directory('${tmp.path}/tmp').listSync(), isEmpty);
    });

    testWidgets('on iOS, says why Photos turned it down', variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      access = false;
      expect(await save(tester, photo), contains("isn't allowed to add to Photos"));
      expect(core.requests, isEmpty, reason: 'nothing to download without access');

      access = true;
      rejection = PlatformException(code: 'rejected', message: 'The operation couldn’t be completed.');
      expect(await save(tester, video), "Photos couldn't add this video: The operation couldn’t be completed.");
      expect(Directory('${tmp.path}/tmp').listSync(), isEmpty);
    });

    testWidgets('on iOS, says when a photo is unreadable', variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      rejection = PlatformException(code: 'unreadable', message: 'no image in the file');
      expect(await save(tester, photo), "Couldn't save: this photo is damaged or in a format Photos can't open.");
      expect(Directory('${tmp.path}/tmp').listSync(), isEmpty);
    });

    testWidgets('says when the original or its type is missing', variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      const lost = MediaAttachment(mxc: 'mxc://x/lost', video: false, caption: 'Lost photo');
      expect(await save(tester, lost), "Couldn't download the original photo from the server.");
      core.originals['mxc://x/mystery'] = ascii('neither a photo nor a video');
      const mystery = MediaAttachment(mxc: 'mxc://x/mystery', video: false, caption: 'Mystery');
      expect(await save(tester, mystery), "Couldn't save: Switchboard can't tell what kind of file this photo is.");
      expect(calls.where((c) => c.method == 'import'), isEmpty);
    });

    testWidgets('on Linux, saves to Downloads, keeping earlier copies', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
      expect(await save(tester, photo), 'Saved to Downloads as pier.png');
      expect(await save(tester, photo), 'Saved to Downloads as pier (2).png');
      expect(await save(tester, video), 'Saved to Downloads as harbour.mp4');
      final downloads = '${tmp.path}/Downloads';
      expect(File('$downloads/pier.png').readAsBytesSync(), png);
      expect(File('$downloads/pier (2).png').readAsBytesSync(), png);
      expect(File('$downloads/harbour.mp4').readAsBytesSync(), mp4);
      expect(calls, isEmpty, reason: 'no Photos on desktop');
    });

    testWidgets('on Linux, says when Downloads can’t be written', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
      // A file where the folder should be.
      File('${tmp.path}/Downloads').writeAsStringSync('');
      expect(await save(tester, photo), startsWith("Couldn't save to Downloads: "));
    });

    testWidgets('on Linux, a save finishes after the screen that started it closes', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
      core.gate = Completer();
      final said = await save(tester, photo, whileSaving: () async => core.gate!.complete());
      expect(said, 'Saved to Downloads as pier.png');
      expect(File('${tmp.path}/Downloads/pier.png').readAsBytesSync(), png);
    });

    group('from the gallery', () {
      void fromGallery(BuildContext context, WidgetRef ref, {bool share = false}) =>
          saveIndexedMedia(context, ref, roomId: '!room', eventId: r'$reel', video: false, share: share);

      testWidgets('saves the attachment the message has now, not the one indexed', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
        // The bridge first sent a still; an edit has since made it the video.
        core.events[r'$reel'] = event(const EventBody.video(body: 'harbour.mp4', mxc: 'mxc://x/video', mimetype: 'video/mp4'));
        expect(await save(tester, null, action: fromGallery), 'Saved to Downloads as harbour.mp4');
        expect(core.requests, ['mxc://x/video 0x0']);
        expect(File('${tmp.path}/Downloads/harbour.mp4').readAsBytesSync(), mp4);
      });

      testWidgets("doesn't save a stand-in that is still only a preview", variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
        core.events[r'$reel'] = event(const EventBody.image(body: 'reel', mxc: 'mxc://x/photo'), unresolvedMedia: 'permanent');
        expect(await save(tester, null, action: fromGallery), galleryPreviewOnlyMessage);
        expect(await save(tester, null, action: (c, r) => fromGallery(c, r, share: true)), galleryPreviewOnlyMessage);
        expect(core.requests, isEmpty);
        expect(Directory('${tmp.path}/Downloads').existsSync(), isFalse);
      });

      testWidgets('says when the message is gone or the server is out of reach', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
        expect(await save(tester, null, action: fromGallery), "Couldn't save: this photo is no longer in the chat.");
        core.lookupFails = true;
        expect(await save(tester, null, action: fromGallery), "Couldn't save: couldn't reach the server to find this photo.");
        expect(core.requests, isEmpty);
      });

      testWidgets('finishes after the gallery closes', variant: TargetPlatformVariant.only(TargetPlatform.linux), (tester) async {
        core.events[r'$reel'] = event(const EventBody.image(body: 'Sunset', mxc: 'mxc://x/photo', filename: 'pier.png'));
        core.gate = Completer();
        final said = await save(tester, null, action: fromGallery, whileSaving: () async => core.gate!.complete());
        expect(said, 'Saved to Downloads as pier.png');
      });
    });
  });

  group('shareMedia', () {
    late Directory tmp;
    final shared = <Map<Object?, Object?>>[];

    setUp(() {
      tmp = Directory.systemTemp.createTempSync('share-media-test-');
      shared.clear();
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/path_provider'), (call) async => tmp.path);
      messenger.setMockMethodCallHandler(const MethodChannel('dev.fluttercommunity.plus/share'), (call) async {
        shared.add(call.arguments as Map<Object?, Object?>);
        return 'dev.fluttercommunity.plus/share/unavailable';
      });
    });

    tearDown(() {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      for (final name in ['plugins.flutter.io/path_provider', 'dev.fluttercommunity.plus/share']) {
        messenger.setMockMethodCallHandler(MethodChannel(name), null);
      }
      tmp.deleteSync(recursive: true);
    });

    testWidgets('passes on any file, by the name and type the message gives', variant: TargetPlatformVariant.only(TargetPlatform.iOS), (tester) async {
      // Not a photo or video format a save would take.
      final core = FakeCore({'mxc://x/avi': ascii('RIFF\x00\x00\x00\x00AVI LIST')});
      const avi = MediaAttachment(mxc: 'mxc://x/avi', video: true, caption: 'clip.avi', mimetype: 'video/x-msvideo');
      await tester.pumpWidget(ProviderScope(
        overrides: [coreProvider.overrideWithValue(core)],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) =>
                  TextButton(onPressed: () => shareMedia(context, ref, avi), child: const Text('Share')),
            ),
          ),
        ),
      ));
      for (var round = 0; round < 2; round++) {
        await tester.runAsync(() async {
          await tester.tap(find.text('Share'));
          for (var i = 0; i < 50 && shared.length <= round; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 20));
            await tester.pump();
          }
        });
      }
      expect(find.byType(SnackBar), findsNothing);
      expect(shared, hasLength(2));
      expect((shared.first['paths'] as List).single, endsWith('clip.avi'));
      expect(shared.first['mimeTypes'], ['video/x-msvideo']);
      // The second share reuses the downloaded copy.
      expect(core.requests, ['mxc://x/avi 0x0']);
    });
  });
}
