// Saving photos and videos from chats: to the Photos library on a phone, to
// the Downloads folder on desktop. Sharing them on a phone.
//
// Both fetch the original from the server (not the preview the chat shows)
// and name the copy after the message's file name or caption, with the
// extension of what the file really is: read from its first bytes, or from
// the type the message gives when the bytes aren't recognised.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:gal/gal.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../rust/api/client.dart';
import '../rust/api/types.dart';
import '../state/session.dart';
import 'layout.dart';
import 'media_bubbles.dart';

/// "Save to Photos" on a phone, "Save to Downloads" on desktop.
String get saveMediaLabel => isDesktop ? 'Save to Downloads' : 'Save to Photos';

IconData get saveMediaIcon => Icons.download_rounded;

/// A photo or video in a message, as the message describes it.
@immutable
class MediaAttachment {
  const MediaAttachment({required this.mxc, required this.video, this.caption = '', this.filename, this.mimetype});

  final String mxc;

  /// Whether the message calls it a video. The saved copy goes by what the
  /// file turns out to be.
  final bool video;

  /// The message body: a caption, or the file name when there's no caption.
  final String caption;

  /// The file's own name, when the message has one.
  final String? filename;
  final String? mimetype;

  String get noun => video ? 'video' : 'photo';
}

/// A photo or video message's attachment as [e] holds it, for saving,
/// sharing and forwarding; null for any other message.
MediaAttachment? attachmentOf(EventItem e) => switch (e.body) {
      EventBody_Image(:final mxc?, :final body, :final filename, :final mimetype) =>
        MediaAttachment(mxc: mxc, video: false, caption: body, filename: filename, mimetype: mimetype),
      // The core gives a video's file name as its body when it has one.
      EventBody_Video(:final mxc?, :final body, :final mimetype) =>
        MediaAttachment(mxc: mxc, video: true, caption: body, mimetype: mimetype),
      _ => null,
    };

/// A kind of file Photos and file managers know.
typedef MediaType = ({String extension, String mimetype, bool video});

const _jpeg = (extension: 'jpg', mimetype: 'image/jpeg', video: false);
const _png = (extension: 'png', mimetype: 'image/png', video: false);
const _gif = (extension: 'gif', mimetype: 'image/gif', video: false);
const _webp = (extension: 'webp', mimetype: 'image/webp', video: false);
const _heic = (extension: 'heic', mimetype: 'image/heic', video: false);
const _heif = (extension: 'heif', mimetype: 'image/heif', video: false);
const _avif = (extension: 'avif', mimetype: 'image/avif', video: false);
const _tiff = (extension: 'tiff', mimetype: 'image/tiff', video: false);
const _mp4 = (extension: 'mp4', mimetype: 'video/mp4', video: true);
const _m4v = (extension: 'm4v', mimetype: 'video/x-m4v', video: true);
const _mov = (extension: 'mov', mimetype: 'video/quicktime', video: true);
const _threeGp = (extension: '3gp', mimetype: 'video/3gpp', video: true);
const _webm = (extension: 'webm', mimetype: 'video/webm', video: true);
const _mkv = (extension: 'mkv', mimetype: 'video/x-matroska', video: true);

const _byMime = <String, MediaType>{
  'image/jpeg': _jpeg,
  'image/jpg': _jpeg,
  'image/png': _png,
  'image/gif': _gif,
  'image/webp': _webp,
  'image/heic': _heic,
  'image/heif': _heif,
  'image/avif': _avif,
  'image/tiff': _tiff,
  'video/mp4': _mp4,
  'video/x-m4v': _m4v,
  'video/quicktime': _mov,
  'video/3gpp': _threeGp,
  'video/webm': _webm,
  'video/x-matroska': _mkv,
};

/// Extensions a name may already end in, dropped before the real one goes on.
final _mediaExtensions = {for (final t in _byMime.values) t.extension, 'jpeg', 'jpe', 'tif', 'qt'};

/// What [bytes] are, from their signature, or null if it isn't one of
/// the photo and video formats above.
MediaType? sniffMediaType(Uint8List bytes) {
  bool at(int offset, List<int> sig) {
    if (bytes.length < offset + sig.length) return false;
    for (var i = 0; i < sig.length; i++) {
      if (bytes[offset + i] != sig[i]) return false;
    }
    return true;
  }

  String ascii(int from, int to) => bytes.length < to ? '' : String.fromCharCodes(bytes.sublist(from, to));

  if (at(0, const [0xFF, 0xD8, 0xFF])) return _jpeg;
  if (at(0, const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return _png;
  if (ascii(0, 6) case 'GIF87a' || 'GIF89a') return _gif;
  if (ascii(0, 4) == 'RIFF' && ascii(8, 12) == 'WEBP') return _webp;
  if (at(0, const [0x49, 0x49, 0x2A, 0x00]) || at(0, const [0x4D, 0x4D, 0x00, 0x2A])) return _tiff;
  if (at(0, const [0x1A, 0x45, 0xDF, 0xA3])) {
    final head = String.fromCharCodes(bytes.sublist(0, bytes.length < 64 ? bytes.length : 64));
    return head.contains('webm') ? _webm : _mkv;
  }
  // ISO base media: a box size, then "ftyp" and the major brand.
  if (ascii(4, 8) == 'ftyp') {
    return switch (ascii(8, 12)) {
      'heic' || 'heix' || 'hevc' || 'hevx' || 'heim' || 'heis' => _heic,
      'mif1' || 'msf1' => _heif,
      'avif' || 'avis' => _avif,
      'qt  ' => _mov,
      'M4V ' || 'M4VH' || 'M4VP' => _m4v,
      '3gp4' || '3gp5' || '3gp6' || '3g2a' => _threeGp,
      'isom' ||
      'iso2' ||
      'iso3' ||
      'iso4' ||
      'iso5' ||
      'iso6' ||
      'mp41' ||
      'mp42' ||
      'avc1' ||
      'dash' ||
      'MSNV' ||
      'mmp4' ||
      'f4v ' => _mp4,
      _ => null,
    };
  }
  // Old QuickTime files start with a movie box instead.
  if (ascii(4, 8) case 'moov' || 'mdat' || 'wide') return _mov;
  return null;
}

/// Thrown with a message for the user when a save can't go ahead.
class SaveMediaFailure implements Exception {
  const SaveMediaFailure(this.message);
  final String message;

  @override
  String toString() => message;
}

/// What the original is: its signature first, as the message's type can be
/// wrong or missing, then the type the message gives.
MediaType mediaTypeOf(Uint8List bytes, MediaAttachment media) {
  final type = sniffMediaType(bytes) ?? _byMime[media.mimetype?.toLowerCase().split(';').first.trim()];
  if (type == null) {
    throw SaveMediaFailure("Couldn't save: Switchboard can't tell what kind of file this ${media.noun} is.");
  }
  return type;
}

/// A file name for the saved copy: the message's file name, else its
/// caption, made safe for a file system, with [type]'s extension.
String saveFileName(MediaAttachment media, MediaType type) {
  final given = (media.filename?.trim().isNotEmpty ?? false) ? media.filename! : media.caption;
  // Only the last part of anything that looks like a path.
  var stem = given.split(RegExp(r'[/\\]')).last;
  stem = stem.replaceAll(RegExp(r'[\x00-\x1F\x7F<>:"|?*]'), '_').replaceAll(RegExp(r'\s+'), ' ').trim();
  final dot = stem.lastIndexOf('.');
  if (dot > 0 && _mediaExtensions.contains(stem.substring(dot + 1).toLowerCase())) {
    stem = stem.substring(0, dot);
  }
  // No hidden files, and no trailing dots, which some file systems drop.
  stem = stem.replaceAll(RegExp(r'^[.\s]+|[.\s]+$'), '');
  // Long captions make poor file names.
  if (stem.runes.length > 60) stem = String.fromCharCodes(stem.runes.take(60)).trimRight();
  if (stem.isEmpty) stem = type.video ? 'video' : 'photo';
  return '$stem.${type.extension}';
}

/// The original of [media], downloaded now from the server: never a
/// thumbnail or a cached preview.
Future<Uint8List> downloadOriginal(SwitchboardCore core, MediaAttachment media) async {
  try {
    final bytes = await core.media(mxc: media.mxc, width: 0, height: 0);
    if (bytes.isEmpty) throw StateError('the server sent no data');
    return bytes;
  } catch (e) {
    debugPrint('downloading ${media.mxc}: ${'$e'.split('\n').first}');
    throw SaveMediaFailure("Couldn't download the original ${media.noun} from the server.");
  }
}

/// The Downloads folder: the one XDG names, or `~/Downloads` when none is
/// set (xdg-user-dir then answers with the home folder itself).
Future<Directory> downloadsDirectory({
  Future<Directory?> Function() xdg = getDownloadsDirectory,
  Map<String, String>? environment,
}) async {
  final home = (environment ?? Platform.environment)['HOME'];
  Directory? dir;
  try {
    dir = await xdg();
  } catch (_) {
    dir = null;
  }
  String trim(String p) => p.length > 1 && p.endsWith('/') ? p.substring(0, p.length - 1) : p;
  if (dir != null && dir.path.isNotEmpty && (home == null || trim(dir.path) != trim(home))) return dir;
  if (home == null || home.isEmpty) {
    throw const SaveMediaFailure("Couldn't save: there's no Downloads folder or home folder to save to.");
  }
  return Directory('${trim(home)}/Downloads');
}

/// The Downloads folder saves go to; tests point it elsewhere.
final downloadsDirectoryProvider = Provider<Future<Directory> Function()>((ref) => downloadsDirectory);

/// Writes [bytes] to a new file in [dir] named [name], or `name (2)` and so
/// on if that's taken: each name is claimed with an exclusive create, so an
/// existing file is never overwritten, and a file that fails to write is
/// removed again.
Future<File> saveNewFile(Directory dir, String name, List<int> bytes) async {
  await dir.create(recursive: true);
  final dot = name.lastIndexOf('.');
  final stem = dot > 0 ? name.substring(0, dot) : name;
  final ext = dot > 0 ? name.substring(dot) : '';
  for (var n = 1; n < 10000; n++) {
    final file = File('${dir.path}/${n == 1 ? name : '$stem ($n)$ext'}');
    try {
      await file.create(exclusive: true);
    } on FileSystemException {
      if (await FileSystemEntity.type(file.path, followLinks: false) != FileSystemEntityType.notFound) continue;
      rethrow;
    }
    try {
      await file.writeAsBytes(bytes, flush: true);
      return file;
    } catch (_) {
      await file.delete().then((_) {}, onError: (_) {});
      rethrow;
    }
  }
  throw FileSystemException('Too many copies of $name', dir.path);
}

/// The app's PhotoKit import (ios/Runner/AppDelegate.swift).
const photosChannel = MethodChannel('switchboard/photos');

const _photosDenied = "Switchboard isn't allowed to add to Photos. Turn it on in Settings → Switchboard → Photos.";

/// Adds [bytes] to Photos as [name]. The file is staged in its own
/// temporary folder, which goes once Photos has the copy or has turned it
/// down.
Future<void> _addToPhotos(Uint8List bytes, String name, MediaType type, MediaAttachment media) async {
  final staging = await (await getTemporaryDirectory()).createTemp('save-');
  try {
    final file = File('${staging.path}/$name');
    await file.writeAsBytes(bytes, flush: true);
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      await photosChannel.invokeMethod<void>('import', {'path': file.path, 'video': type.video, 'name': name});
    } else {
      type.video ? await Gal.putVideo(file.path) : await Gal.putImage(file.path);
    }
  } on PlatformException catch (e) {
    debugPrint('Photos import: ${e.code} ${e.message} ${e.details}');
    if (e.code == 'unreadable') {
      throw SaveMediaFailure("Couldn't save: this ${media.noun} is damaged or in a format Photos can't open.");
    }
    throw SaveMediaFailure("Photos couldn't add this ${media.noun}: ${e.message ?? e.code}");
  } on GalException catch (e) {
    if (e.type == GalExceptionType.accessDenied) throw const SaveMediaFailure(_photosDenied);
    throw SaveMediaFailure("Photos couldn't add this ${media.noun}: ${e.type.message}");
  } finally {
    await staging.delete(recursive: true).then((_) {}, onError: (_) {});
  }
}

/// Downloads the original of [media] and saves it: to Photos on a phone,
/// returning null, or to a new file in Downloads on desktop, returning it.
/// Throws [SaveMediaFailure] with what to tell the user.
///
/// Everything it needs from [ref] is read straight away, while the widget
/// that asked is still there: the save carries on if the person closes the
/// viewer or leaves the chat during the download.
Future<File?> saveOriginal(WidgetRef ref, MediaAttachment media) =>
    saveOriginalWith(ref.read(coreProvider), ref.read(downloadsDirectoryProvider), media);

/// [saveOriginal], given the core and the Downloads folder resolver.
Future<File?> saveOriginalWith(
  SwitchboardCore core,
  Future<Directory> Function() downloads,
  MediaAttachment media,
) async {
  final phone = defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.android;
  // Gal asks for add-only access, which is all a save needs. No point
  // downloading what Photos won't take.
  if (phone && !await Gal.hasAccess() && !await Gal.requestAccess()) throw const SaveMediaFailure(_photosDenied);
  final bytes = await downloadOriginal(core, media);
  final type = mediaTypeOf(bytes, media);
  final name = saveFileName(media, type);
  if (phone) {
    await _addToPhotos(bytes, name, type, media);
    return null;
  }
  final dir = await downloads();
  try {
    return await saveNewFile(dir, name, bytes);
  } on FileSystemException catch (e) {
    throw SaveMediaFailure("Couldn't save to ${_folderName(dir)}: ${e.osError?.message ?? e.message}");
  }
}

String _folderName(Directory dir) => dir.path.split('/').where((p) => p.isNotEmpty).lastOrNull ?? dir.path;

/// Downloads the original of a photo or video and saves it. Says how it
/// went in a snack bar.
Future<void> saveMedia(BuildContext context, WidgetRef ref, MediaAttachment media) =>
    _reportSave(ScaffoldMessenger.of(context), () => saveOriginal(ref, media));

Future<void> _reportSave(ScaffoldMessengerState messenger, Future<File?> Function() save) async {
  try {
    final file = await save();
    if (file == null) {
      messenger.showSnackBar(const SnackBar(content: Text('Saved to Photos')));
      return;
    }
    messenger.showSnackBar(
      SnackBar(
        content: Text('Saved to ${_folderName(file.parent)} as ${file.uri.pathSegments.last}'),
        action: SnackBarAction(label: 'Show', onPressed: () => launchUrl(Uri.directory(file.parent.path))),
      ),
    );
  } on SaveMediaFailure catch (e) {
    messenger.showSnackBar(SnackBar(content: Text(e.message)));
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text("Couldn't save: $e")));
  }
}

/// Whether this device can share files: share_plus can't on Linux.
bool get canShareMedia => !isDesktop;

const shareMediaIcon = Icons.ios_share_rounded;

/// Downloads the original of a photo or video and opens the share sheet
/// with it, next to [context]'s widget on an iPad. Unlike a save, any file
/// goes: the share sheet's apps decide what they take, by the name and type
/// the message gives.
Future<void> shareMedia(BuildContext context, WidgetRef ref, MediaAttachment media) =>
    _share(ScaffoldMessenger.of(context), _shareOrigin(context), ref.read(coreProvider), media);

Rect? _shareOrigin(BuildContext context) {
  final box = context.findRenderObject() as RenderBox?;
  return box == null ? null : box.localToGlobal(Offset.zero) & box.size;
}

Future<void> _share(ScaffoldMessengerState messenger, Rect? origin, SwitchboardCore core, MediaAttachment media) async {
  try {
    final name = shareFileName(media);
    final file = await cachedMediaWith(core, media.mxc, name);
    await SharePlus.instance.share(
      ShareParams(
        files: [XFile(file.path, mimeType: media.mimetype)],
        sharePositionOrigin: origin,
      ),
    );
  } catch (e) {
    messenger.showSnackBar(SnackBar(content: Text("Couldn't share: $e")));
  }
}

/// The name a shared copy goes by: the message's file name or caption, with
/// an extension from the message's type when it has none.
String shareFileName(MediaAttachment media) {
  final given = (media.filename?.trim().isNotEmpty ?? false) ? media.filename!.trim() : media.caption.trim();
  final clean = given.isEmpty ? media.noun : given.split(RegExp(r'[/\\]')).last;
  if (RegExp(r'\.[A-Za-z0-9]{2,5}$').hasMatch(clean)) return clean;
  final ext = _byMime[media.mimetype?.toLowerCase().split(';').first.trim()]?.extension ?? (media.video ? 'mp4' : 'jpg');
  // Long captions make poor file names.
  final stem = clean.runes.length > 60 ? String.fromCharCodes(clean.runes.take(60)).trimRight() : clean;
  return '$stem.$ext';
}

/// Saves, or with [share] shares, the photo or video in a message the
/// device's index recorded (the chat's gallery), after looking the message
/// up as it is now. The index can be out of date: it keeps a bridge's
/// stand-in (a still in place of a reel) even after an edit has replaced it
/// with the real file, so its attachment may be only a preview.
Future<void> saveIndexedMedia(
  BuildContext context,
  WidgetRef ref, {
  required String roomId,
  required String eventId,
  required bool video,
  bool share = false,
}) async {
  // All read now: the gallery may be closed before the lookup is back.
  final messenger = ScaffoldMessenger.of(context);
  final origin = share ? _shareOrigin(context) : null;
  final core = ref.read(coreProvider);
  final downloads = ref.read(downloadsDirectoryProvider);
  final noun = video ? 'video' : 'photo';
  final failed = share ? "Couldn't share" : "Couldn't save";
  EventItem? event;
  try {
    final item = await core.currentEvent(roomId: roomId, eventId: eventId);
    if (item?.kind case TimelineItemKind_Event(field0: final e)) event = e;
  } catch (e) {
    debugPrint('looking up $eventId: ${'$e'.split('\n').first}');
    messenger.showSnackBar(SnackBar(content: Text("$failed: couldn't reach the server to find this $noun.")));
    return;
  }
  final media = event == null ? null : attachmentOf(event);
  if (event == null || media == null) {
    messenger.showSnackBar(SnackBar(content: Text('$failed: this $noun is no longer in the chat.')));
    return;
  }
  if (event.unresolvedMedia != null) {
    messenger.showSnackBar(const SnackBar(content: Text(galleryPreviewOnlyMessage)));
    return;
  }
  if (share) {
    await _share(messenger, origin, core, media);
  } else {
    await _reportSave(messenger, () => saveOriginalWith(core, downloads, media));
  }
}

/// A bridge's stand-in (a reel sent as its still) isn't the original, so it
/// isn't saved or shared as one.
const chatPreviewOnlyMessage = 'Only a preview is here so far. Tap it to fetch the original, then save it.';
const galleryPreviewOnlyMessage =
    'Only a preview is here so far. Tap it in the chat to fetch the original, then save it.';
