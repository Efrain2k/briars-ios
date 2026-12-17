import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

class Track {
  Track({required this.id, required this.title, required this.artist, required this.art, required this.bigArt, this.length});
  final String id, title, artist, art, bigArt;
  final Duration? length;
  Map<String, dynamic> toJson() => {'id': id, 't': title, 'a': artist, 'r': art, 'b': bigArt, 'l': length?.inSeconds};
  factory Track.fromJson(Map<String, dynamic> j) => Track(
      id: j['id'] as String,
      title: j['t'] as String,
      artist: j['a'] as String,
      art: j['r'] as String,
      bigArt: j['b'] as String,
      length: j['l'] == null ? null : Duration(seconds: j['l'] as int));
}

/// The signed-in cookies (set by the app after Google sign-in).
String? cookie;

const _origin = 'https://music.youtube.com';

Map<String, String> _auth() {
  final m = RegExp(r'(?:^|;\s*)(?:SAPISID|__Secure-3PAPISID)=([^;]+)').firstMatch(cookie ?? '');
  if (m == null) return {};
  final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final h = sha1.convert(utf8.encode('$ts ${m.group(1)} $_origin')).toString();
  return {'Cookie': cookie!, 'Authorization': 'SAPISIDHASH ${ts}_$h', 'X-Goog-AuthUser': '0', 'X-Origin': _origin};
}

/// A playlist or album you can open.
class Coll {
  Coll(this.id, this.title, this.sub, this.art);
  final String id, title, sub, art;
  Map<String, dynamic> toJson() => {'id': id, 't': title, 's': sub, 'a': art};
  factory Coll.fromJson(Map<String, dynamic> j) => Coll(j['id'] as String, j['t'] as String, j['s'] as String, j['a'] as String);
}

class Shelf {
  Shelf(this.title, this.items);
  final String title;
  final List<Object> items; // Track or Coll
  Map<String, dynamic> toJson() => {
        'title': title,
        'items': [for (final o in items) o is Track ? {'k': 't', ...o.toJson()} : {'k': 'c', ...(o as Coll).toJson()}]
      };
  factory Shelf.fromJson(Map<String, dynamic> j) => Shelf(j['title'] as String, [
        for (final e in j['items'] as List)
          if ((e as Map<String, dynamic>)['k'] == 't') Track.fromJson(e) else Coll.fromJson(e)
      ]);
}

/// Where a song's audio can be fetched: the link, the User-Agent it was issued for ('' = none) and which client got it.
typedef StreamLink = ({Uri url, String ua, String via});

const _web = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15';

/// YouTube Music wants a recent web client version; yesterday's date keeps it current without ever needing an update.
String _remixVersion() {
  final d = DateTime.now().toUtc().subtract(const Duration(days: 1));
  String two(int n) => n.toString().padLeft(2, '0');
  return '1.${d.year}${two(d.month)}${two(d.day)}.01.00';
}

Map<String, dynamic> _webContext() => {
      'client': {'clientName': 'WEB_REMIX', 'clientVersion': _remixVersion(), 'hl': 'en', 'gl': 'US'}
    };

Map<String, String> _webHeaders() => {'Origin': _origin, 'User-Agent': _web, ..._auth()};

Future<dynamic> _post(String url, Map<String, dynamic> body, Map<String, String> headers) async {
  final r = await http
      .post(Uri.parse(url), headers: {'Content-Type': 'application/json', ...headers}, body: jsonEncode(body))
      .timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw 'YouTube answered ${r.statusCode}';
  return jsonDecode(utf8.decode(r.bodyBytes));
}

/// Like [_post], but the (often huge) JSON is decoded and turned into objects on a background isolate,
/// so the app never freezes while a big home page or playlist is being read.
Future<T> _postParse<T>(String url, Map<String, dynamic> body, Map<String, String> headers, T Function(dynamic json) parse) async {
  final r = await http
      .post(Uri.parse(url), headers: {'Content-Type': 'application/json', ...headers}, body: jsonEncode(body))
      .timeout(const Duration(seconds: 20));
  if (r.statusCode != 200) throw 'YouTube answered ${r.statusCode}';
  final bytes = r.bodyBytes;
  return Isolate.run(() => parse(jsonDecode(utf8.decode(bytes))));
}

// ---------------------------------------------------------------- small helpers for YouTube's JSON

/// Joins the "runs" of a YouTube text object into one string.
String _text(dynamic n) {
  if (n is! Map) return '';
  final runs = n['runs'];
  if (runs is! List) return '';
  return runs.map((r) => r is Map ? '${r['text'] ?? ''}' : '').join();
}

/// The biggest thumbnail URL in a thumbnails list, if any.
String? _lastThumb(dynamic thumbs) {
  if (thumbs is List && thumbs.isNotEmpty) {
    final last = thumbs.last;
    final u = last is Map ? last['url'] : null;
    if (u is String && u.isNotEmpty) return u;
  }
  return null;
}

/// Asks Google's image host for a square picture of [px] pixels (other hosts are left alone).
String _sized(String url, int px) {
  final google = url.contains('googleusercontent') || url.contains('ggpht');
  return google ? '${url.split('=').first}=w$px-h$px-l90-rj' : url;
}

// ---------------------------------------------------------------- search

const _songsFilter = 'EgWKAQIIAUICCAFqDBAOEAoQAxAEEAkQBQ%3D%3D';

/// Real YouTube Music search (the same service the Linux app uses).
Future<List<Track>> searchSongs(String q) async {
  Object? lastError;
  for (final params in <String?>[_songsFilter, null]) {
    try {
      final out = await _postParse(
          '$_origin/youtubei/v1/search?prettyPrint=false',
          {
            'context': _webContext(),
            'query': q.trim(),
            if (params != null) 'params': params,
          },
          _webHeaders(),
          parseTracks);
      if (out.isNotEmpty) return out;
      lastError = null;
    } catch (e) {
      lastError = e;
    }
  }
  if (lastError != null) throw lastError;
  return [];
}

/// Every song row found anywhere in a YouTube Music response.
List<Track> parseTracks(dynamic j, [String? art]) {
  final out = <Track>[];
  _walk(j, out, art);
  return out;
}

void _walk(dynamic n, List<Track> out, [String? art]) {
  if (n is Map) {
    final r = n['musicResponsiveListItemRenderer'];
    if (r is Map) {
      final t = _item(r, art);
      if (t != null && !out.any((o) => o.id == t.id)) out.add(t);
      return;
    }
    for (final v in n.values) {
      _walk(v, out, art);
    }
  } else if (n is List) {
    for (final v in n) {
      _walk(v, out, art);
    }
  }
}

Track? _item(Map r, [String? fallback]) {
  try {
    final id = r['playlistItemData']?['videoId'] as String?;
    if (id == null) return null;
    final cols = r['flexColumns'] as List;
    List runs(int i) => (cols[i]['musicResponsiveListItemFlexColumnRenderer']['text']['runs'] as List?) ?? [];
    final title = runs(0).first['text'] as String;
    final parts = <String>[];
    var cur = '';
    for (final x in cols.length > 1 ? runs(1) : []) {
      final s = x['text'] as String;
      if (s == ' • ') {
        parts.add(cur);
        cur = '';
      } else {
        cur += s;
      }
    }
    parts.add(cur);
    if (parts.length > 1 && (parts.first == 'Song' || parts.first == 'Video')) parts.removeAt(0);
    final time = RegExp(r'^(\d+):(\d\d)$').firstMatch(parts.last);
    final len = time == null ? null : Duration(minutes: int.parse(time.group(1)!), seconds: int.parse(time.group(2)!));
    final url = _lastThumb(r['thumbnail']?['musicThumbnailRenderer']?['thumbnail']?['thumbnails']) ?? fallback ?? '';
    return Track(
        id: id,
        title: title,
        artist: parts.first.isEmpty ? 'Unknown artist' : parts.first,
        art: _sized(url, 300),
        bigArt: _sized(url, 1000),
        length: len);
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------- home, library, playlists

/// Opens a YouTube Music page, e.g. `FEmusic_home`, `FEmusic_liked_playlists`, `VLLM` or a playlist/album id.
Future<dynamic> browse(String id) => _post('$_origin/youtubei/v1/browse?prettyPrint=false', {'context': _webContext(), 'browseId': id}, _webHeaders());

Future<T> _browseParse<T>(String id, T Function(dynamic json) parse) =>
    _postParse('$_origin/youtubei/v1/browse?prettyPrint=false', {'context': _webContext(), 'browseId': id}, _webHeaders(), parse);

/// The rows of the home page ("Quick picks", "Albums for you", ...).
Future<List<Shelf>> homeShelves() => _browseParse('FEmusic_home', parseShelves);

/// Your playlists and albums (needs sign-in).
Future<List<Coll>> libraryColls() => _browseParse('FEmusic_liked_playlists', parseColls);

({List<Track> tracks, String? token}) _page(dynamic j, String art) => (tracks: parseTracks(j, art), token: _token(j));

/// All songs on a playlist or album page, following "load more" links for long ones.
/// [art] is used for songs that carry no picture of their own (album tracks).
Future<List<Track>> playlistTracks(String id, [String art = '']) async {
  var page = await _browseParse(id, (j) => _page(j, art));
  final out = [...page.tracks];
  for (var n = 0; n < 8 && page.token != null; n++) {
    final t = page.token!;
    try {
      page = await _postParse('$_origin/youtubei/v1/browse?ctoken=$t&continuation=$t&type=next&prettyPrint=false', {'context': _webContext(), 'continuation': t}, _webHeaders(), (j) => _page(j, art));
    } catch (_) {
      break; // keep what we already have
    }
    final before = out.length;
    for (final x in page.tracks) {
      if (!out.any((o) => o.id == x.id)) out.add(x);
    }
    if (out.length == before) break;
  }
  return out;
}

String? _token(dynamic n) {
  if (n is Map) {
    final a = n['nextContinuationData']?['continuation'] ?? n['continuationCommand']?['token'];
    if (a is String) return a;
    for (final v in n.values) {
      final t = _token(v);
      if (t != null) return t;
    }
  } else if (n is List) {
    for (final v in n) {
      final t = _token(v);
      if (t != null) return t;
    }
  }
  return null;
}

/// The horizontal rows of the home page ("Quick picks", "Albums for you", ...).
List<Shelf> parseShelves(dynamic j) {
  final out = <Shelf>[];
  void visit(dynamic n) {
    if (n is Map) {
      final c = n['musicCarouselShelfRenderer'];
      if (c is Map) {
        final title = _text(c['header']?['musicCarouselShelfBasicHeaderRenderer']?['title']);
        final items = <Object>[];
        final contents = c['contents'];
        if (contents is List) {
          for (final e in contents) {
            final o = _shelfItem(e);
            if (o != null) items.add(o);
          }
        }
        if (items.isNotEmpty) out.add(Shelf(title.isEmpty ? 'More to explore' : title, items));
        return;
      }
      for (final v in n.values) {
        visit(v);
      }
    } else if (n is List) {
      for (final v in n) {
        visit(v);
      }
    }
  }

  visit(j);
  return out;
}

/// The playlists and albums on a library page.
List<Coll> parseColls(dynamic j) {
  final out = <Coll>[];
  void visit(dynamic n) {
    if (n is Map) {
      final t = n['musicTwoRowItemRenderer'];
      if (t is Map) {
        final c = _twoRow(t);
        if (c is Coll && !out.any((o) => o.id == c.id)) out.add(c);
        return;
      }
      for (final v in n.values) {
        visit(v);
      }
    } else if (n is List) {
      for (final v in n) {
        visit(v);
      }
    }
  }

  visit(j);
  return out;
}

Object? _shelfItem(dynamic e) {
  if (e is! Map) return null;
  final row = e['musicResponsiveListItemRenderer'];
  if (row is Map) return _item(row);
  final card = e['musicTwoRowItemRenderer'];
  if (card is Map) return _twoRow(card);
  return null;
}

/// A square card: a [Track] (song/video), or a [Coll] (playlist/album). Artists and other pages are skipped.
Object? _twoRow(Map r) {
  try {
    final title = _text(r['title']);
    if (title.isEmpty) return null;
    final nav = r['navigationEndpoint'];
    final sub = _text(r['subtitle']);
    final url = _lastThumb(r['thumbnailRenderer']?['musicThumbnailRenderer']?['thumbnail']?['thumbnails']) ?? '';
    final vid = nav?['watchEndpoint']?['videoId'];
    if (vid is String) {
      final parts = sub.split(' • ');
      if (parts.length > 1 && (parts.first == 'Song' || parts.first == 'Video')) parts.removeAt(0);
      return Track(id: vid, title: title, artist: parts.first.isEmpty ? 'Unknown artist' : parts.first, art: _sized(url, 300), bigArt: _sized(url, 1000));
    }
    final b = nav?['browseEndpoint']?['browseId'];
    final p = nav?['watchPlaylistEndpoint']?['playlistId'];
    final id = b is String ? b : (p is String ? 'VL$p' : null);
    if (id == null || !RegExp(r'^(VL(PL|OLAK5uy|RDCLAK|LM)|MPREb)').hasMatch(id)) return null;
    return Coll(id, title, sub, _sized(url, 544));
  } catch (_) {
    return null;
  }
}

// ---------------------------------------------------------------- audio

/// A way of asking YouTube for a song. YouTube now demands a "proof of origin" token for the Android/iOS clients
/// (their links answer 403), but not for these first two, which is why they come first. Values mirror yt-dlp's
/// client table (yt_dlp/extractor/youtube/_base.py).
class _Client {
  const _Client(this.key, this.id, this.version, this.ua, this.fields);
  final String key, id, version, ua;
  final Map<String, Object> fields;
}

const _clients = <_Client>[
  _Client('visionos', '101', '1.02', 'Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15',
      {'clientName': 'VISIONOS', 'deviceMake': 'Apple', 'deviceModel': 'RealityDevice17,1', 'osName': 'visionOS', 'osVersion': '26.5.23O471'}),
  _Client('ios_producer', '92', '0.147.945', 'com.google.ios.youtubeproducer/0.147.945 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
      {'clientName': 'IOS_PRODUCER', 'deviceMake': 'Apple', 'deviceModel': 'iPhone16,2', 'osName': 'iPhone', 'osVersion': '18.3.2.22D82'}),
  _Client('android_vr', '28', '1.65.10', 'com.google.android.apps.youtube.vr.oculus/1.65.10 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
      {'clientName': 'ANDROID_VR', 'deviceMake': 'Oculus', 'deviceModel': 'Quest 3', 'androidSdkVersion': 32, 'osName': 'Android', 'osVersion': '12L'}),
  _Client('ios', '5', '21.26.4', 'com.google.ios.youtube/21.26.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
      {'clientName': 'IOS', 'deviceMake': 'Apple', 'deviceModel': 'iPhone16,2', 'osName': 'iPhone', 'osVersion': '18.3.2.22D82'}),
];

Map<String, String> _mediaHeaders(String ua) => {if (ua.isNotEmpty) 'User-Agent': ua};

/// True when the first bytes of [url] can really be fetched (YouTube answers 403 for links it won't serve).
Future<bool> _reachable(String url, String ua) async {
  try {
    final r = await http.get(Uri.parse(url), headers: {..._mediaHeaders(ua), 'Range': 'bytes=0-1023'}).timeout(const Duration(seconds: 8));
    return (r.statusCode == 200 || r.statusCode == 206) && r.bodyBytes.isNotEmpty;
  } catch (_) {
    return false;
  }
}

/// A direct audio link that iOS can play, checked before use, plus the User-Agent it was issued for.
Future<StreamLink> audioLink(String id, {required bool saver}) async {
  final why = <String>[];
  String? visitor;
  for (final c in _clients) {
    try {
      final client = {...c.fields, 'clientVersion': c.version, 'userAgent': c.ua, 'hl': 'en', 'timeZone': 'UTC', 'utcOffsetMinutes': 0, if (visitor != null) 'visitorData': visitor};
      final j = await _post(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
          {
            'context': {'client': client},
            'videoId': id,
            'playbackContext': {
              'contentPlaybackContext': {'html5Preference': 'HTML5_PREF_WANTS'}
            },
            'contentCheckOk': true,
            'racyCheckOk': true,
          },
          {'User-Agent': c.ua, 'Origin': 'https://www.youtube.com', 'X-YouTube-Client-Name': c.id, 'X-YouTube-Client-Version': c.version, if (visitor != null) 'X-Goog-Visitor-Id': visitor});
      visitor ??= j['responseContext']?['visitorData'] as String?;
      final f = ((j['streamingData']?['adaptiveFormats'] as List?) ?? [])
          .where((x) => '${x['mimeType']}'.startsWith('audio/mp4') && x['url'] != null)
          .toList()
        ..sort((a, b) => ((a['bitrate'] as num?) ?? 0).compareTo((b['bitrate'] as num?) ?? 0));
      // try at most three candidates: each check can take a few seconds when YouTube refuses
      for (final x in (saver ? f : f.reversed).take(3)) {
        if (await _reachable(x['url'] as String, c.ua)) return (url: Uri.parse(x['url'] as String), ua: c.ua, via: c.key);
      }
      final hls = j['streamingData']?['hlsManifestUrl'] as String?;
      if (hls != null) return (url: Uri.parse(hls), ua: c.ua, via: '${c.key}/hls');
      why.add('${c.key}: ${f.isEmpty ? (j['playabilityStatus']?['reason'] ?? j['playabilityStatus']?['status'] ?? 'no audio') : 'links refused (403)'}');
    } catch (e) {
      why.add('${c.key}: $e');
    }
  }
  throw why.join(' | ');
}

/// Downloads a song in 1 MB pieces (YouTube refuses one giant request) and saves it to [out].
/// Playing from a local file sidesteps every streaming quirk of the iOS player.
Future<void> downloadAudio(Uri url, String ua, File out) async {
  final part = File('${out.path}.part');
  final sink = part.openWrite();
  try {
    var start = 0;
    int? total;
    while (total == null || start < total) {
      final r = await http.get(url, headers: {..._mediaHeaders(ua), 'Range': 'bytes=$start-${start + (1 << 20) - 1}'}).timeout(const Duration(seconds: 25));
      if (r.statusCode != 200 && r.statusCode != 206) throw 'download refused (${r.statusCode})';
      if (r.bodyBytes.isEmpty) break;
      sink.add(r.bodyBytes);
      start += r.bodyBytes.length;
      if (r.statusCode == 200) break; // the server ignored the range and sent everything at once
      final m = RegExp(r'/(\d+)\s*$').firstMatch(r.headers['content-range'] ?? '');
      if (m == null) break;
      total = int.parse(m.group(1)!);
    }
    await sink.close();
  } catch (_) {
    await sink.close().catchError((Object _) {});
    if (part.existsSync()) part.deleteSync();
    rethrow;
  }
  if (part.lengthSync() < 2048) {
    part.deleteSync();
    throw 'download was empty';
  }
  part.renameSync(out.path);
}
