import 'dart:convert';
import 'dart:io';
import 'package:http/http.dart' as http;
import 'ytm.dart';

/// Everything the app keeps on the phone so it keeps working offline and loads fast:
/// cover pictures, the last home page / library / playlists, and songs that had to be downloaded.
///
/// All of it is safe to lose: a missing or damaged file is simply fetched again.
class Disk {
  Disk._();
  static Directory? _root;

  static Directory get _covers => Directory('${_root!.path}/covers');
  static Directory get _lists => Directory('${_root!.path}/lists');
  static Directory get _songs => Directory('${_root!.path}/songs');

  /// Call once at start-up with the app's private folder.
  static Future<void> init(Directory root) async {
    for (final d in [Directory('${root.path}/covers'), Directory('${root.path}/lists'), Directory('${root.path}/songs')]) {
      await d.create(recursive: true);
    }
    _root = root;
    // housekeeping in the background; never blocks start-up
    _trim(_covers, 4000);
    _trim(_songs, 20);
  }

  /// A short file name for any text: two 32-bit FNV-1a hashes plus the length.
  static String name(String s) {
    int fnv(int h) {
      for (final u in s.codeUnits) {
        h = ((h ^ u) * 0x01000193) & 0xFFFFFFFF;
      }
      return h;
    }

    String hex(int n) => n.toRadixString(16).padLeft(8, '0');
    return '${hex(fnv(0x811c9dc5))}${hex(fnv(0x9747b28c))}${s.length.toRadixString(16)}';
  }

  static Future<void> _trim(Directory d, int keep) async {
    try {
      final files = <(File, DateTime)>[];
      await for (final e in d.list()) {
        if (e is File) files.add((e, e.lastModifiedSync()));
      }
      if (files.length <= keep) return;
      files.sort((a, b) => b.$2.compareTo(a.$2)); // newest first
      for (final f in files.skip(keep)) {
        f.$1.deleteSync();
      }
    } catch (_) {}
  }

  // ------------------------------------------------------------ covers

  static final _seen = <String>{};

  /// The saved picture for [url] if we already have it. Instant: safe to call while building a screen.
  static File? cachedCover(String url) {
    if (_root == null || url.isEmpty) return null;
    final f = File('${_covers.path}/${name(url)}');
    if (_seen.contains(url)) return f;
    if (f.existsSync() && f.lengthSync() > 0) {
      _seen.add(url);
      return f;
    }
    return null;
  }

  static final _inflight = <String, Future<File?>>{};

  /// The picture for [url]: from disk if saved, otherwise downloaded once and saved. Null if it can't be had (e.g. offline).
  static Future<File?> cover(String url) {
    if (_root == null || url.isEmpty) return Future.value(null);
    final hit = cachedCover(url);
    if (hit != null) return Future.value(hit);
    // NB: the callback must not return the future it belongs to (an arrow body would), or it would wait on itself forever
    return _inflight[url] ??= _fetch(url).whenComplete(() {
      _inflight.remove(url);
    });
  }

  static Future<File?> _fetch(String url) async {
    try {
      final r = await http.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
      final type = r.headers['content-type'] ?? 'image/';
      if (r.statusCode != 200 || r.bodyBytes.length < 64 || !type.startsWith('image/')) return null;
      final f = File('${_covers.path}/${name(url)}');
      final tmp = File('${f.path}.part');
      await tmp.writeAsBytes(r.bodyBytes, flush: true);
      await tmp.rename(f.path);
      _seen.add(url);
      return f;
    } catch (_) {
      return null;
    }
  }

  /// Quietly saves many pictures in the background (four at a time) so they're there when you go offline.
  static void prefetch(Iterable<String> urls) {
    if (_root == null) return;
    final todo = urls.where((u) => u.isNotEmpty && cachedCover(u) == null).toSet().take(300).toList();
    var next = 0;
    Future<void> worker() async {
      while (next < todo.length) {
        await cover(todo[next++]);
      }
    }

    for (var i = 0; i < 4; i++) {
      worker();
    }
  }

  // ------------------------------------------------------------ saved lists (home, library, playlists)

  static File _list(String key) => File('${_lists.path}/${name(key)}.json');

  /// What was last saved under [key], or null if nothing (or it's damaged).
  static Future<dynamic> readJson(String key) async {
    if (_root == null) return null;
    try {
      final f = _list(key);
      if (!f.existsSync()) return null;
      return jsonDecode(await f.readAsString());
    } catch (_) {
      return null;
    }
  }

  static Future<void> writeJson(String key, Object value) async {
    if (_root == null) return;
    try {
      final f = _list(key);
      final tmp = File('${f.path}.part');
      await tmp.writeAsString(jsonEncode(value), flush: true);
      await tmp.rename(f.path);
    } catch (_) {}
  }

  // ------------------------------------------------------------ songs

  /// A song downloaded to disk (used when streaming it directly fails). Reused if already there.
  static Future<File> song(String id, Uri url, String ua) async {
    if (_root == null) throw 'storage not ready';
    final f = File('${_songs.path}/${name(id)}.m4a');
    if (f.existsSync() && f.lengthSync() > 2048) return f;
    await downloadAudio(url, ua, f);
    return f;
  }

  // ------------------------------------------------------------ housekeeping

  /// Deletes everything saved here and reports roughly how many megabytes that was.
  static Future<double> clear() async {
    if (_root == null) return 0;
    var bytes = 0;
    for (final d in [_covers, _lists, _songs]) {
      await for (final e in d.list()) {
        if (e is File) {
          bytes += e.lengthSync();
          e.deleteSync();
        }
      }
    }
    _seen.clear();
    return bytes / (1024 * 1024);
  }
}
