import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

class Track {
  Track({required this.id, required this.title, required this.artist, required this.art, required this.bigArt, this.length});
  final String id, title, artist, art, bigArt;
  final Duration? length;
  Map<String, dynamic> toJson() => {'id': id, 't': title, 'a': artist, 'r': art, 'b': bigArt, 'l': length?.inSeconds};
  factory Track.fromJson(Map<String, dynamic> j) => Track(
      id: j['id'], title: j['t'], artist: j['a'], art: j['r'], bigArt: j['b'], length: j['l'] == null ? null : Duration(seconds: j['l']));
}

/// The signed-in cookies (set by the app after Google sign-in).
String? cookie;

Map<String, String> _auth() {
  final m = RegExp(r'(?:^|;\s*)(?:SAPISID|__Secure-3PAPISID)=([^;]+)').firstMatch(cookie ?? '');
  if (m == null) return {};
  final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final h = sha1.convert(utf8.encode('$ts ${m.group(1)} https://music.youtube.com')).toString();
  return {'Cookie': cookie!, 'Authorization': 'SAPISIDHASH ${ts}_$h', 'X-Goog-AuthUser': '0', 'X-Origin': 'https://music.youtube.com'};
}

class Coll {
  Coll(this.id, this.title, this.sub, this.art);
  final String id, title, sub, art;
}

class Shelf {
  Shelf(this.title, this.items);
  final String title;
  final List<Object> items; // Track or Coll
}

const _web = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15';

Future<dynamic> _post(String url, Map<String, dynamic> body, Map<String, String> headers) async {
  final r = await http
      .post(Uri.parse(url), headers: {'Content-Type': 'application/json', ...headers}, body: jsonEncode(body))
      .timeout(const Duration(seconds: 15));
  if (r.statusCode != 200) throw 'YouTube answered ${r.statusCode}';
  return jsonDecode(utf8.decode(r.bodyBytes));
}

/// Real YouTube Music search (the same service the Linux app uses).
Future<List<Track>> searchSongs(String q) async {
  for (final params in ['EgWKAQIIAUICCAFqDBAOEAoQAxAEEAkQBQ%3D%3D', null]) {
    final j = await _post(
        'https://music.youtube.com/youtubei/v1/search?prettyPrint=false',
        {
          'context': {'client': {'clientName': 'WEB_REMIX', 'clientVersion': '1.20250101.01.00', 'hl': 'en', 'gl': 'US'}},
          'query': q,
          if (params != null) 'params': params,
        },
        {'Origin': 'https://music.youtube.com', 'User-Agent': _web, ..._auth()});
    final out = <Track>[];
    _walk(j, out);
    if (out.isNotEmpty) return out;
  }
  return [];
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
    final thumbs = r['thumbnail']?['musicThumbnailRenderer']?['thumbnail']?['thumbnails'] as List?;
    final url = thumbs == null || thumbs.isEmpty ? (fallback ?? '') : thumbs.last['url'] as String;
    final google = url.contains('googleusercontent') || url.contains('ggpht');
    final base = url.split('=').first;
    return Track(
        id: id,
        title: title,
        artist: parts.first.isEmpty ? 'Unknown artist' : parts.first,
        art: google ? '$base=w300-h300-l90-rj' : url,
        bigArt: google ? '$base=w1000-h1000-l90-rj' : url,
        length: len);
  } catch (_) {
    return null;
  }
}

const _clients = <Map<String, Object>>[
  {
    'ctx': {'clientName': 'ANDROID_VR', 'clientVersion': '1.60.19', 'deviceMake': 'Oculus', 'deviceModel': 'Quest 3', 'androidSdkVersion': 32, 'osName': 'Android', 'osVersion': '12L', 'hl': 'en', 'gl': 'US'},
    'ua': 'com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip',
    'id': '28'
  },
  {
    'ctx': {'clientName': 'IOS', 'clientVersion': '20.10.4', 'deviceMake': 'Apple', 'deviceModel': 'iPhone16,2', 'osName': 'iPhone', 'osVersion': '18.3.2.22D82', 'hl': 'en', 'gl': 'US'},
    'ua': 'com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)',
    'id': '5'
  },
];

/// A direct audio link that iOS can play (m4a), plus the User-Agent it was issued for.
Future<({Uri url, String ua})> audioLink(String id, {required bool saver}) async {
  Object? last;
  for (final c in _clients) {
    try {
      final ctx = c['ctx'] as Map<String, Object>;
      final j = await _post(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
          {'context': {'client': ctx}, 'videoId': id, 'contentCheckOk': true, 'racyCheckOk': true},
          {'User-Agent': c['ua'] as String, 'X-YouTube-Client-Name': c['id'] as String, 'X-YouTube-Client-Version': ctx['clientVersion'] as String});
      final f = ((j['streamingData']?['adaptiveFormats'] as List?) ?? [])
          .where((x) => (x['mimeType'] as String).startsWith('audio/mp4') && x['url'] != null)
          .toList()
        ..sort((a, b) => (a['bitrate'] as int).compareTo(b['bitrate'] as int));
      if (f.isEmpty) throw 'no playable audio from ${ctx['clientName']}';
      return (url: Uri.parse((saver ? f.first : f.last)['url'] as String), ua: c['ua'] as String);
    } catch (e) {
      last = e;
    }
  }
  throw last ?? 'no link';
}

Future<dynamic> browse(String id) => _post('https://music.youtube.com/youtubei/v1/browse?prettyPrint=false',
    {'context': {'client': {'clientName': 'WEB_REMIX', 'clientVersion': '1.20250101.01.00', 'hl': 'en', 'gl': 'US'}}, 'browseId': id},
    {'Origin': 'https://music.youtube.com', 'User-Agent': _web, ..._auth()});

String _txt(dynamic runs) => ((runs as List?) ?? []).map((r) => r['text']).join();
String _sized(String url, int n) => url.contains('googleusercontent') || url.contains('ggpht') ? '${url.split('=').first}=w$n-h$n-l90-rj' : url;

/// A card from a shelf: a playable song, or a playlist/album to open.
Object? _two(Map r) {
  try {
    final title = _txt(r['title']['runs']);
    final sub = _txt(r['subtitle']?['runs']);
    final thumbs = r['thumbnailRenderer']['musicThumbnailRenderer']['thumbnail']['thumbnails'] as List;
    final url = thumbs.last['url'] as String;
    final nav = r['navigationEndpoint'];
    final vid = nav['watchEndpoint']?['videoId'] as String?;
    if (vid != null) {
      final parts = sub.split(' • ');
      if (parts.length > 1 && (parts.first == 'Song' || parts.first == 'Video')) parts.removeAt(0);
      return Track(id: vid, title: title, artist: parts.first, art: _sized(url, 300), bigArt: _sized(url, 1000));
    }
    final b = nav['browseEndpoint']?['browseId'] as String?;
    return b == null ? null : Coll(b, title, sub, _sized(url, 300));
  } catch (_) {
    return null;
  }
}

List<Shelf> parseShelves(dynamic j) {
  final out = <Shelf>[];
  void walk(dynamic n) {
    if (n is Map) {
      final s = n['musicCarouselShelfRenderer'];
      if (s is Map) {
        final title = _txt(s['header']?['musicCarouselShelfBasicHeaderRenderer']?['title']?['runs']);
        final items = <Object>[];
        for (final c in (s['contents'] as List? ?? [])) {
          final two = c['musicTwoRowItemRenderer'];
          final one = c['musicResponsiveListItemRenderer'];
          final o = two is Map ? _two(two) : one is Map ? _item(one) : null;
          if (o != null) items.add(o);
        }
        if (title.isNotEmpty && items.isNotEmpty) out.add(Shelf(title, items));
        return;
      }
      n.values.forEach(walk);
    } else if (n is List) {
      n.forEach(walk);
    }
  }
  walk(j);
  return out;
}

List<Coll> parseColls(dynamic j) {
  final out = <Coll>[];
  void walk(dynamic n) {
    if (n is Map) {
      final r = n['musicTwoRowItemRenderer'];
      if (r is Map) {
        final o = _two(r);
        if (o is Coll) out.add(o);
        return;
      }
      n.values.forEach(walk);
    } else if (n is List) {
      n.forEach(walk);
    }
  }
  walk(j);
  return out;
}

Future<List<Track>> playlistTracks(String id, String art) async {
  final out = <Track>[];
  _walk(await browse(id.startsWith('VL') || id.startsWith('MPRE') || id.startsWith('FE') ? id : 'VL$id'), out, art);
  return out;
}
