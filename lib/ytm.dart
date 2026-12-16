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

Future<bool> _reachable(String url, String ua) async {
  try {
    final r = await http.get(Uri.parse(url), headers: {'User-Agent': ua, 'Range': 'bytes=0-1'}).timeout(const Duration(seconds: 8));
    return r.statusCode == 200 || r.statusCode == 206;
  } catch (_) {
    return false;
  }
}

/// A direct audio link that iOS can play, checked before use, plus the User-Agent it was issued for.
Future<({Uri url, String ua})> audioLink(String id, {required bool saver}) async {
  final why = <String>[];
  for (final c in _clients) {
    final ctx = c['ctx'] as Map<String, Object>;
    final name = ctx['clientName'] as String, ua = c['ua'] as String;
    try {
      final j = await _post(
          'https://www.youtube.com/youtubei/v1/player?prettyPrint=false',
          {'context': {'client': ctx}, 'videoId': id, 'contentCheckOk': true, 'racyCheckOk': true},
          {'User-Agent': ua, 'X-YouTube-Client-Name': c['id'] as String, 'X-YouTube-Client-Version': ctx['clientVersion'] as String});
      final f = ((j['streamingData']?['adaptiveFormats'] as List?) ?? [])
          .where((x) => (x['mimeType'] as String).startsWith('audio/mp4') && x['url'] != null)
          .toList()
        ..sort((a, b) => (a['bitrate'] as int).compareTo(b['bitrate'] as int));
      for (final x in saver ? f : f.reversed) {
        if (await _reachable(x['url'] as String, ua)) return (url: Uri.parse(x['url'] as String), ua: ua);
      }
      final hls = j['streamingData']?['hlsManifestUrl'] as String?;
      if (hls != null) return (url: Uri.parse(hls), ua: ua);
      why.add('$name: ${f.isEmpty ? (j['playabilityStatus']?['reason'] ?? j['playabilityStatus']?['status'] ?? 'no audio') : 'links refused'}');
    } catch (e) {
      why.add('$name: $e');
    }
  }
  throw why.join(' | ');
}
