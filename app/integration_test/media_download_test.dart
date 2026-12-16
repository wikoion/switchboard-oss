// Saving a received photo and video through the chat's own Save action, in
// the real app against the demo homeserver's "Saved media" chat
// (tool/demo/demo.sh media), with the originals from
// integration_test/fixtures.
//
// iOS: tool/test-media-download-ios.sh runs it on its own Simulator, once
// with Photos access denied and once with it granted, then checks what
// landed in the Simulator's Photos library.
//
// Linux: tool/test-media-download-linux.sh runs it under Xvfb with a
// throwaway home folder whose user-dirs.dirs names the Downloads folder
// (SB_MEDIA_DOWNLOADS), then checks the saved files again itself. By hand:
//   export SB_MEDIA_SERVER=http://localhost:18480 SB_MEDIA_USER=alex \
//     SB_MEDIA_PASSWORD=<demo password> SB_MEDIA_ROOM=<room from media.json> \
//     HOME=$(mktemp -d) SB_MEDIA_DOWNLOADS=<the XDG_DOWNLOAD_DIR you set>
//   mkdir -p ~/.config && echo "XDG_DOWNLOAD_DIR=\"$SB_MEDIA_DOWNLOADS\"" > ~/.config/user-dirs.dirs
//   flutter test integration_test/media_download_test.dart -d linux
// Each setting can also come as a --dart-define.

import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:switchboard/main.dart';
import 'package:switchboard/src/rust/frb_generated.dart';
import 'package:switchboard/src/state/session.dart';
import 'package:switchboard/src/ui/chat_screen.dart';
import 'package:switchboard/src/ui/media_bubbles.dart';
import 'package:switchboard/src/ui/router.dart';
import 'package:switchboard/src/ui/save_media.dart';

const _defines = {
  'SB_MEDIA_SERVER': String.fromEnvironment('SB_MEDIA_SERVER'),
  'SB_MEDIA_USER': String.fromEnvironment('SB_MEDIA_USER'),
  'SB_MEDIA_PASSWORD': String.fromEnvironment('SB_MEDIA_PASSWORD'),
  'SB_MEDIA_ROOM': String.fromEnvironment('SB_MEDIA_ROOM'),
  // iOS: "denied" or "granted", as the script set Photos access.
  'SB_MEDIA_PHOTOS': String.fromEnvironment('SB_MEDIA_PHOTOS'),
  // Linux: where the uploaded originals are, to compare the saved files.
  'SB_MEDIA_FIXTURES': String.fromEnvironment('SB_MEDIA_FIXTURES'),
  // Linux: the Downloads folder the runner configured in user-dirs.dirs.
  'SB_MEDIA_DOWNLOADS': String.fromEnvironment('SB_MEDIA_DOWNLOADS'),
};

String _setting(String key, {String? fallback}) {
  final value = _defines[key]!.isNotEmpty ? _defines[key]! : (Platform.environment[key] ?? fallback ?? '');
  if (value.isEmpty) throw StateError('Set $key (environment or --dart-define)');
  return value;
}

const _photoCaption = 'Sunset at the pier';
const _photoName = 'pier.png';
const _videoName = 'harbour.mp4';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final ios = Platform.isIOS;
  final photos = ios ? _setting('SB_MEDIA_PHOTOS') : '';

  setUpAll(() async {
    await RustLib.init();
    MediaKit.ensureInitialized();
  });

  /// Waits, letting real time pass, until [done] or [timeout].
  Future<void> waitFor(
    WidgetTester tester,
    bool Function() done,
    String what, {
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final end = DateTime.now().add(timeout);
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
    }
  }

  Finder photoBubble(String caption) => find.byWidgetPredicate(
    (w) => w.runtimeType.toString() == '_Image' && (w as dynamic).alt == caption,
    description: 'photo "$caption"',
  );
  final videoBubble = find.byWidgetPredicate(
    (w) => w is VideoBubble && w.name == _videoName,
    description: 'video $_videoName',
  );

  /// Scrolls the chat until [bubble] is on screen: back to older messages
  /// first, then forward again.
  Future<void> reveal(WidgetTester tester, Finder bubble) async {
    for (var i = 0; i < 30 && bubble.evaluate().isEmpty; i++) {
      final centre = tester.getCenter(find.byType(ChatScreen));
      await tester.dragFrom(centre, Offset(0, i < 10 ? 250 : -250));
      await tester.pump(const Duration(milliseconds: 300));
    }
    expect(bubble, findsOneWidget);
    await tester.ensureVisible(bubble);
    await tester.pump(const Duration(milliseconds: 300));
  }

  /// Opens [bubble]'s actions as a person would (a long press on a phone, a
  /// right click on desktop), taps Save, and returns what the snack bar then
  /// says.
  Future<String> save(WidgetTester tester, Finder bubble) async {
    // A press while the last save's menu is still closing can go nowhere;
    // press again.
    for (var attempt = 1; ; attempt++) {
      await reveal(tester, bubble);
      if (ios) {
        await tester.longPress(bubble);
      } else {
        await tester.tap(bubble, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
      }
      try {
        await waitFor(
          tester,
          () => find.text(saveMediaLabel).evaluate().isNotEmpty,
          'the $saveMediaLabel action',
          timeout: const Duration(seconds: 5),
        );
        break;
      } on TestFailure {
        if (attempt == 3) rethrow;
        debugPrint('no actions after press $attempt; pressing again');
        await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
        await tester.pump();
      }
    }
    // Let the sheet finish sliding up before tapping in it.
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await tester.pump();
    await tester.ensureVisible(find.text(saveMediaLabel));
    await tester.pump();
    await tester.tap(find.text(saveMediaLabel));
    final snack = find.descendant(of: find.byType(SnackBar), matching: find.byType(Text));
    await waitFor(tester, () => snack.evaluate().isNotEmpty, 'what happened to the save');
    final text = (tester.widget<Text>(snack.first)).data ?? '';
    debugPrint('save → $text');
    // Gone at once, so the next save's snack bar can't be mistaken for it.
    // On desktop it shows in both panes' scaffolds, under one messenger.
    tester.element(find.byType(SnackBar).first).findAncestorStateOfType<ScaffoldMessengerState>()!.removeCurrentSnackBar();
    await tester.pump();
    expect(find.byType(SnackBar), findsNothing);
    return text;
  }

  testWidgets('saves a received photo and video from the chat', (tester) async {
    // The action sheet's row of quick reactions overflows on a phone-sized
    // Simulator. That's layout, not saving: log it rather than fail on it.
    final reportError = FlutterError.onError;
    FlutterError.onError = (details) {
      if (details.exceptionAsString().contains('A RenderFlex overflowed')) {
        debugPrint('Layout overflow (not failing the test): ${details.exceptionAsString()}');
        return;
      }
      reportError?.call(details);
    };
    try {
      await _saveFromChat(
        tester,
        ios: ios,
        photos: photos,
        save: save,
        photoBubble: photoBubble,
        videoBubble: videoBubble,
      );
    } finally {
      FlutterError.onError = reportError;
    }
  });
}

Future<void> _saveFromChat(
  WidgetTester tester, {
  required bool ios,
  required String photos,
  required Future<String> Function(WidgetTester, Finder) save,
  required Finder Function(String) photoBubble,
  required Finder videoBubble,
}) async {
  Future<void> waitFor(bool Function() done, String what) async {
    final end = DateTime.now().add(const Duration(seconds: 90));
    while (!done()) {
      if (DateTime.now().isAfter(end)) fail('Timed out waiting for $what');
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
      await tester.pump();
    }
  }

  {
    final container = ProviderContainer(
      overrides: [initialRouteProvider.overrideWithValue('/room/${Uri.encodeComponent(_setting('SB_MEDIA_ROOM'))}')],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const SwitchboardApp()));
    await waitFor(() => !container.read(sessionProvider).isLoading, 'the saved session to load');
    if (container.read(sessionProvider).value == null) {
      await tester.runAsync(
        () => container
            .read(sessionProvider.notifier)
            .login(
              server: _setting('SB_MEDIA_SERVER'),
              username: _setting('SB_MEDIA_USER'),
              password: _setting('SB_MEDIA_PASSWORD'),
            ),
      );
    }
    final photo = photoBubble(_photoCaption);
    await waitFor(
      () => photo.evaluate().isNotEmpty && videoBubble.evaluate().isNotEmpty,
      'the chat to show the photo and the video',
    );

    if (ios && photos == 'denied') {
      for (final bubble in [photo, videoBubble]) {
        expect(await save(tester, bubble), contains("isn't allowed to add to Photos"));
      }
      return;
    }

    final missing = await save(tester, photoBubble('Lost photo'));
    expect(missing, "Couldn't download the original photo from the server.");
    final unknown = await save(tester, photoBubble('Mystery attachment'));
    expect(unknown, "Couldn't save: Switchboard can't tell what kind of file this photo is.");

    if (ios) {
      expect(await save(tester, photo), 'Saved to Photos');
      expect(await save(tester, videoBubble), 'Saved to Photos');
      // Photos has no place for WebM, so it turns the import down.
      final webm = find.byWidgetPredicate((w) => w is VideoBubble && w.name == 'clip.webm', description: 'clip.webm');
      expect(await save(tester, webm), startsWith("Photos couldn't add this video: "));
      return;
    }

    // Desktop: files in Downloads, the same bytes as the uploaded originals.
    // The folder is the one the runner set up, not whatever the app's own
    // lookup says.
    final downloads = Directory(_setting('SB_MEDIA_DOWNLOADS'));
    expect((await downloadsDirectory()).path, downloads.path, reason: "the app didn't pick XDG's Downloads folder");
    debugPrint('Downloads: ${downloads.path}');
    final fixtures = _setting('SB_MEDIA_FIXTURES', fallback: 'integration_test/fixtures');
    final png = await File('$fixtures/$_photoName').readAsBytes();
    final mp4 = await File('$fixtures/$_videoName').readAsBytes();

    expect(
      await save(tester, photo),
      'Saved to ${downloads.uri.pathSegments.where((s) => s.isNotEmpty).last} as $_photoName',
    );
    expect(await save(tester, videoBubble), endsWith('as $_videoName'));
    final savedPhoto = File('${downloads.path}/$_photoName');
    final savedVideo = File('${downloads.path}/$_videoName');
    expect(listEquals(await savedPhoto.readAsBytes(), png), isTrue, reason: 'saved photo differs from the original');
    expect(listEquals(await savedVideo.readAsBytes(), mp4), isTrue, reason: 'saved video differs from the original');

    // Saving again keeps the first copy and makes a second.
    expect(await save(tester, photo), endsWith('as pier (2).png'));
    expect(listEquals(await savedPhoto.readAsBytes(), png), isTrue, reason: 'the first copy changed');
    expect(listEquals(await File('${downloads.path}/pier (2).png').readAsBytes(), png), isTrue);

    // The saved photo opens and the saved video plays.
    final opened = await tester.runAsync(() async {
      final codec = await ui.instantiateImageCodec(await savedPhoto.readAsBytes());
      final frame = await codec.getNextFrame();
      return (frame.image.width, frame.image.height);
    });
    expect(opened, (64, 48));
    // Both on screen: on desktop, video frames are decoded into the texture
    // a Video widget shows, and a bare Player decodes no video at all.
    final player = Player();
    final video = VideoController(player);
    var firstFrame = false;
    var completed = false;
    var reached = Duration.zero;
    unawaited(video.waitUntilFirstFrameRendered.then((_) => firstFrame = true));
    final subscriptions = [
      player.stream.completed.listen((done) => completed = completed || done),
      player.stream.position.listen((p) => reached = p > reached ? p : reached),
    ];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Row(
            children: [
              Expanded(child: Image.file(savedPhoto, fit: BoxFit.contain, filterQuality: FilterQuality.none)),
              Expanded(child: Video(controller: video, controls: NoVideoControls)),
            ],
          ),
        ),
      ),
    );
    try {
      await tester.runAsync(() async {
        await player.setVolume(0);
        await player.open(Media(savedVideo.path));
      });
      await waitFor(() => firstFrame, "the saved video's first frame");
      await waitFor(() => completed, 'the saved video to play to the end');
      debugPrint(
        'played saved video: ${player.state.duration}, ${player.state.width}x${player.state.height}, '
        'frame ${video.rect.value}, reached $reached',
      );
      expect(player.state.duration, greaterThan(const Duration(milliseconds: 2900)));
      expect((player.state.width, player.state.height), (160, 120));
      expect(video.rect.value?.size, const Size(160, 120), reason: 'no decoded video frame');
      expect(reached, greaterThan(const Duration(seconds: 2)), reason: "playback didn't advance");
    } finally {
      for (final s in subscriptions) {
        await s.cancel();
      }
      await tester.runAsync(() => player.dispose().timeout(const Duration(seconds: 10), onTimeout: () {}));
    }
  }
}
