import 'dart:convert';
import 'dart:io' as io;
import 'dart:math' as math;
import 'package:audio_service/audio_service.dart';
import 'package:audio_session/audio_session.dart';
import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' show CookieManager, InAppWebView, InAppWebViewSettings, URLRequest, WebUri;
import 'package:image_picker/image_picker.dart';
import 'package:just_audio/just_audio.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:youtube_explode_dart/youtube_explode_dart.dart' hide Container;
import 'disk.dart';
import 'ytm.dart';

final yt = YoutubeExplode();

late final Player player;
const seed = Color(0xFFBBA6EE);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // these don't depend on each other, so start them together
  await Future.wait([Prefs.load(), _openDisk(), _configureAudioSession()]);
  player = await AudioService.init(builder: Player.new, config: const AudioServiceConfig());
  runApp(MaterialApp(
    title: 'Briars Music',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(colorSchemeSeed: seed, brightness: Brightness.dark, scaffoldBackgroundColor: Colors.transparent),
    home: const Shell(),
  ));
}

Future<void> _openDisk() async {
  try {
    await Disk.init(await getApplicationSupportDirectory());
  } catch (e) {
    debugPrint('offline storage unavailable: $e'); // the app still works, it just can't save covers and lists
  }
}

Future<void> _configureAudioSession() async => (await AudioSession.instance).configure(const AudioSessionConfiguration.music());

/// Every page sits on its own solid gradient. Pages are transparent by design, so without this the page underneath
/// shows through while a new one slides in (and for as long as the new one is slow to draw).
class Backdrop extends StatelessWidget {
  const Backdrop({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => DecoratedBox(
      decoration: const BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF251946), Color(0xFF130F20)])),
      child: child);
}

class Prefs {
  static late SharedPreferences sp;
  static final wave = ValueNotifier(true), tint = ValueNotifier(true), saver = ValueNotifier(false);
  static final account = ValueNotifier<String?>(null);
  static final look = ValueNotifier<Map<String, dynamic>>({});
  static final liked = ValueNotifier<List<Track>>([]), recent = ValueNotifier<List<Track>>([]);
  static List<Track> _read(String k) {
    final out = <Track>[];
    for (final s in sp.getStringList(k) ?? const <String>[]) {
      try {
        out.add(Track.fromJson(jsonDecode(s) as Map<String, dynamic>));
      } catch (_) {} // skip an entry that can't be read instead of crashing at launch
    }
    return out;
  }

  static void _save(String k, List<Track> l) => sp.setStringList(k, l.map((t) => jsonEncode(t.toJson())).toList());
  static Future<void> load() async {
    sp = await SharedPreferences.getInstance();
    for (final e in {'wave': wave, 'tint': tint, 'saver': saver}.entries) {
      e.value.value = sp.getBool(e.key) ?? e.value.value;
      e.value.addListener(() => sp.setBool(e.key, e.value.value));
    }
    account.value = cookie = sp.getString('cookie');
    try {
      look.value = Map<String, dynamic>.from(jsonDecode(sp.getString('look') ?? '{}') as Map);
    } catch (_) {}
    liked.value = _read('liked');
    recent.value = _read('recent');
  }
  static void signIn(String c) {
    sp.setString('cookie', c);
    account.value = cookie = c;
  }
  static void signOut() {
    sp.remove('cookie');
    account.value = cookie = null;
  }
  static void setLook(String id, Map<String, dynamic>? v) {
    final m = Map<String, dynamic>.from(look.value);
    v == null ? m.remove(id) : m[id] = v;
    look.value = m;
    sp.setString('look', jsonEncode(m));
  }
  static bool isLiked(Track t) => liked.value.any((x) => x.id == t.id);
  static void toggleLike(Track t) {
    liked.value = isLiked(t) ? liked.value.where((x) => x.id != t.id).toList() : [t, ...liked.value];
    _save('liked', liked.value);
  }
  static void played(Track t) {
    recent.value = [t, ...recent.value.where((x) => x.id != t.id)].take(30).toList();
    _save('recent', recent.value);
  }
  static void clearHistory() {
    recent.value = [];
    _save('recent', []);
  }
}

class Player extends BaseAudioHandler with SeekHandler {
  Player() {
    audio.playbackEventStream.listen((_) => _push(), onError: (Object e) => _fail(e));
    audio.playingStream.listen((_) => _push());
    audio.processingStateStream.listen((s) {
      if (s != ProcessingState.completed) return;
      if (index + 1 < tracks.length) {
        skipToNext();
      } else {
        // end of the queue: stop cleanly instead of leaving the button on "playing"
        audio.pause();
        audio.seek(Duration.zero);
      }
    });
    // learn the real length once the stream is loaded, so the lock-screen scrubber is right
    audio.durationStream.listen((d) {
      final m = mediaItem.value;
      if (d != null && m != null && m.duration != d) mediaItem.add(m.copyWith(duration: d));
    });
  }
  // Headers go straight to the system player. The default routes them through a local web server that iOS blocks.
  final audio = AudioPlayer(useProxyForRequestHeaders: false);
  final changed = ValueNotifier(0);
  final error = ValueNotifier<String?>(null);
  List<Track> tracks = [];
  int index = 0, _load = 0;
  Track? get now => tracks.isEmpty ? null : tracks[index];

  final _links = <String, ({DateTime at, Future<StreamLink> link})>{};

  /// A playable link for [id]. Links are reused for a while (they expire), and a failure is never kept.
  Future<StreamLink> _link(String id) {
    final hit = _links[id];
    if (hit != null && DateTime.now().difference(hit.at) < const Duration(minutes: 30)) return hit.link;
    final f = _resolve(id);
    _links[id] = (at: DateTime.now(), link: f);
    f.then<void>((_) {}, onError: (Object _) {
      if (identical(_links[id]?.link, f)) _links.remove(id);
    });
    return f;
  }

  Future<StreamLink> _resolve(String id) async {
    try {
      return await audioLink(id, saver: Prefs.saver.value);
    } catch (first) {
      try {
        final m = await yt.videos.streams.getManifest(id).timeout(const Duration(seconds: 20));
        return (url: m.audioOnly.where((s) => s.container == StreamContainer.mp4).withHighestBitrate().url, ua: '', via: 'youtube_explode');
      } catch (second) {
        throw '$first | youtube_explode: $second';
      }
    }
  }

  void _fail(Object e) {
    _links.remove(now?.id);
    final why = '$e'.replaceAll('\n', ' ');
    error.value = 'Couldn’t play: ${why.length > 260 ? why.substring(0, 260) : why}';
    debugPrint('$e');
  }

  Future<void> start(List<Track> list, int i) {
    tracks = List.of(list);
    return jump(i);
  }

  /// The picture for the lock screen: the saved file when we have one (works offline), else the web address.
  Uri? _artUri(Track t) {
    final f = Disk.cachedCover(t.bigArt) ?? Disk.cachedCover(t.art);
    if (f != null) return f.uri;
    return t.art.isEmpty ? null : Uri.parse(t.art);
  }

  Future<void> jump(int i) async {
    final load = ++_load;
    index = i;
    final t = tracks[i];
    error.value = null;
    Prefs.played(t);
    changed.value++;
    mediaItem.add(MediaItem(id: t.id, title: t.title, artist: t.artist, artUri: _artUri(t), duration: t.length));

    final StreamLink link;
    try {
      await audio.pause();
      link = await _link(t.id);
    } catch (e) {
      if (load == _load) _fail(e);
      return;
    }
    if (load != _load) return;

    try {
      // 1st try: let the system player stream it
      await audio.setUrl(link.url.toString(), headers: link.ua.isEmpty ? null : {'User-Agent': link.ua});
    } catch (streamError) {
      if (load != _load) return;
      debugPrint('streaming failed ($streamError), downloading the song instead');
      try {
        // 2nd try: download the song ourselves and play the file, which avoids every streaming quirk
        final file = await Disk.song(t.id, link.url, link.ua);
        if (load != _load) return;
        await audio.setFilePath(file.path);
      } catch (downloadError) {
        _links.remove(t.id); // next time ask YouTube for a fresh link
        if (load == _load) _fail('$downloadError (streaming said: $streamError; link from ${link.via})');
        return;
      }
    }
    if (load != _load) return;
    audio.play();
    // fetch the next link early so it can start while the app is in the background
    if (i + 1 < tracks.length) _link(tracks[i + 1].id).ignore();
  }

  void _push() => playbackState.add(PlaybackState(
        controls: [MediaControl.skipToPrevious, audio.playing ? MediaControl.pause : MediaControl.play, MediaControl.skipToNext],
        systemActions: const {MediaAction.seek},
        processingState: AudioProcessingState.values.byName(audio.processingState.name),
        playing: audio.playing,
        updatePosition: audio.position,
        bufferedPosition: audio.bufferedPosition,
      ));

  @override
  Future<void> play() async => audio.play();
  @override
  Future<void> pause() => audio.pause();
  @override
  Future<void> seek(Duration position) => audio.seek(position);
  @override
  Future<void> skipToNext() async {
    if (index + 1 < tracks.length) await jump(index + 1);
  }

  @override
  Future<void> skipToPrevious() async {
    if (audio.position.inSeconds > 3 || index == 0) return audio.seek(Duration.zero);
    await jump(index - 1);
  }
}

/// A cover picture that is saved on the phone the first time it is shown, so it appears instantly afterwards and offline.
Widget cover(String url, {double? size, double radius = 16, String? fallback}) => CachedCover(url, size: size, radius: radius, fallback: fallback);

class CachedCover extends StatefulWidget {
  const CachedCover(this.url, {super.key, this.size, this.radius = 16, this.fallback});
  final String url;
  final double? size;
  final double radius;
  final String? fallback; // a smaller picture to show while (or instead of) loading the real one
  @override
  State<CachedCover> createState() => _CachedCoverState();
}

class _CachedCoverState extends State<CachedCover> {
  io.File? file;

  @override
  void initState() {
    super.initState();
    _find();
  }

  @override
  void didUpdateWidget(CachedCover old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) _find();
  }

  void _find() {
    final want = widget.url;
    final exact = Disk.cachedCover(want);
    file = exact ?? (widget.fallback == null ? null : Disk.cachedCover(widget.fallback!));
    if (exact != null) return;
    Disk.cover(want).then((f) {
      if (f != null && mounted && widget.url == want) setState(() => file = f);
    });
  }

  @override
  Widget build(BuildContext context) {
    const blank = ColoredBox(color: Color(0xFF2B2440), child: Center(child: Icon(Icons.music_note, color: Colors.white24)));
    final f = file;
    final px = widget.size == null ? null : (widget.size! * MediaQuery.devicePixelRatioOf(context)).round();
    return ClipRRect(
        borderRadius: BorderRadius.circular(widget.radius),
        child: SizedBox(
            width: widget.size,
            height: widget.size,
            // decode at the size it is shown, not at full size: much lighter on memory and faster to scroll
            child: f == null ? blank : Image.file(f, fit: BoxFit.cover, cacheWidth: px, gaplessPlayback: true, errorBuilder: (_, __, ___) => blank)));
  }
}

final _schemes = <String, Future<ColorScheme>>{};

/// Colours picked from a cover (from the saved copy, so it works offline). Cached per picture.
Future<ColorScheme> coverScheme(String url) {
  final f = _schemes[url] ??= () async {
    final file = Disk.cachedCover(url) ?? await Disk.cover(url);
    if (file == null) throw 'cover not available';
    return ColorScheme.fromImageProvider(provider: FileImage(file), brightness: Brightness.dark);
  }();
  f.then<void>((_) {}, onError: (Object _) {
    _schemes.remove(url);
  });
  return f;
}

Widget trackList(List<Track> list, {bool queue = false, Widget? header}) => ListenableBuilder(
    listenable: player.changed,
    builder: (context, _) => ListView.builder(
        padding: EdgeInsets.fromLTRB(0, header == null ? 8 : 0, 0, 8),
        itemCount: list.length + (header == null ? 0 : 1),
        itemBuilder: (context, k) {
          if (header != null && k == 0) return header;
          final i = header == null ? k : k - 1;
          final t = list[i];
          final on = player.now?.id == t.id;
          return Padding(
              padding: const EdgeInsets.fromLTRB(12, 1.5, 12, 1.5),
              child: Material(
                  color: on ? seed.withValues(alpha: 0.28) : const Color(0xFF241D38),
                  clipBehavior: Clip.antiAlias,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(i == 0 ? 28 : 8), bottom: Radius.circular(i == list.length - 1 ? 28 : 8))),
                  child: ListTile(
            selected: on,
            leading: cover(t.art, size: 52, radius: 12),
            title: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () => queue ? player.jump(i) : player.start(list, i),
          )));
        }));

Widget heading(String s) => Padding(padding: const EdgeInsets.fromLTRB(20, 12, 20, 8), child: Text(s, style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w900, letterSpacing: -1)));

Widget shelf(BuildContext context, String title, List<Object> l) {
  if (l.isEmpty) return const SizedBox.shrink();
  final songs = l.whereType<Track>().toList();
  return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
    Padding(padding: const EdgeInsets.fromLTRB(20, 14, 20, 8), child: Text(title, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w700))),
    SizedBox(
        height: 200,
        child: ListView.separated(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 16),
            itemCount: l.length,
            separatorBuilder: (_, __) => const SizedBox(width: 12),
            itemBuilder: (_, i) {
              final it = l[i];
              final (name, sub, art) = it is Track ? (it.title, it.artist, it.art) : (it as Coll).let3;
              return Bouncy(
                  onTap: () => it is Track
                      ? player.start(songs, songs.indexOf(it))
                      : Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PlaylistPage(it as Coll))),
                  child: SizedBox(
                      width: 140,
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        cover(art, size: 140, radius: 24),
                        const SizedBox(height: 8),
                        Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                        Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white60, fontSize: 12)),
                      ])));
            })),
  ]);
}

extension on Coll {
  (String, String, String) get let3 => (title, sub, art);
}

class Shell extends StatefulWidget {
  const Shell({super.key});
  @override
  State<Shell> createState() => _ShellState();
}

class _ShellState extends State<Shell> {
  int tab = 0;
  List<Shelf> shelves = [];
  List<Coll> mine = [];
  String? problem;
  bool offline = false; // we're showing saved music because the network failed
  int _gen = 0; // lets a newer refresh win over an older, slower one

  String get _homeKey => Prefs.account.value == null ? 'home-out' : 'home-in';

  void _showError() {
    final e = player.error.value;
    if (e != null && mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e), duration: const Duration(seconds: 10), showCloseIcon: true));
  }

  @override
  void initState() {
    super.initState();
    _load();
    Prefs.account.addListener(_load);
    player.error.addListener(_showError);
  }

  @override
  void dispose() {
    Prefs.account.removeListener(_load);
    player.error.removeListener(_showError);
    super.dispose();
  }

  /// What was saved last time, so the screen is full immediately and works offline.
  Future<void> _showSaved(int gen, bool signed) async {
    try {
      final h = await Disk.readJson(_homeKey);
      final l = signed ? await Disk.readJson('library') : null;
      if (!mounted || gen != _gen) return;
      final sh = h is List ? [for (final e in h) Shelf.fromJson(e as Map<String, dynamic>)] : <Shelf>[];
      final co = l is List ? [for (final e in l) Coll.fromJson(e as Map<String, dynamic>)] : <Coll>[];
      setState(() {
        shelves = sh;
        mine = co;
      });
    } catch (_) {} // a damaged save is just ignored
  }

  /// Shows the saved page at once (unless [showSaved] is false, as when pulling to refresh), then fetches a fresh one.
  Future<void> _load([bool showSaved = true]) async {
    final gen = ++_gen;
    final signed = Prefs.account.value != null;
    final key = _homeKey;
    if (showSaved) await _showSaved(gen, signed);
    if (!mounted || gen != _gen) return;
    setState(() => problem = null);
    try {
      var found = <Shelf>[];
      try {
        found = await homeShelves();
      } catch (_) {} // fall back to plain searches below
      if (found.isEmpty) found = [Shelf('Quick picks', await searchSongs('popular songs')), Shelf('Chill', await searchSongs('chill vibes'))];
      var lib = <Coll>[];
      if (signed) {
        lib = mine.isNotEmpty ? mine : [Coll('VLLM', 'Liked songs', 'Playlist', '')];
        try {
          lib = [Coll('VLLM', 'Liked songs', 'Playlist', ''), ...(await libraryColls()).where((c) => c.id != 'VLLM')];
          Disk.writeJson('library', [for (final c in lib) c.toJson()]);
        } catch (_) {} // the home page is still useful without the playlist list; keep the saved one
      }
      if (!mounted || gen != _gen) return;
      setState(() {
        shelves = found;
        mine = lib;
        offline = false;
      });
      Disk.writeJson(key, [for (final sh in found) sh.toJson()]);
      // save the pictures in the background so they are there offline
      Disk.prefetch([
        for (final sh in found)
          for (final o in sh.items) o is Track ? o.art : (o as Coll).art,
        for (final c in lib) c.art,
      ]);
    } catch (e) {
      if (!mounted || gen != _gen) return;
      setState(() {
        if (shelves.isEmpty) {
          problem = '$e';
        } else {
          offline = true;
        }
      });
    }
  }

  String get greeting {
    final h = DateTime.now().hour;
    return h < 12 ? 'Good Morning' : h < 18 ? 'Good Afternoon' : 'Good Evening';
  }

  void open(Widget page) => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  Widget get topBar => Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 8, 4),
      child: Row(children: [
        Expanded(
            child: Material(
                color: const Color(0xFF2B2440).withValues(alpha: 0.8),
                borderRadius: BorderRadius.circular(28),
                child: InkWell(
                    borderRadius: BorderRadius.circular(28),
                    onTap: () => open(const SearchPage()),
                    child: const Padding(padding: EdgeInsets.symmetric(horizontal: 18, vertical: 15), child: Row(children: [Icon(Icons.search, size: 22), SizedBox(width: 12), Text('Search YouTube Music', style: TextStyle(color: Colors.white70, fontSize: 16))]))))),
        IconButton(onPressed: () => open(const SettingsPage()), icon: const Icon(Icons.settings_outlined), style: IconButton.styleFrom(backgroundColor: const Color(0xFF2B2440).withValues(alpha: 0.8))),
      ]));

  Widget get homeTab => RefreshIndicator(
      onRefresh: () => _load(false),
      child: ListView(physics: const AlwaysScrollableScrollPhysics(), children: [
        heading(greeting),
        if (offline) const ListTile(leading: Icon(Icons.cloud_off_outlined), title: Text('You’re offline'), subtitle: Text('Showing what was saved last time.')),
        if (problem != null)
          ListTile(
              title: const Text('Couldn’t load music'),
              subtitle: Text(problem!, maxLines: 3, overflow: TextOverflow.ellipsis),
              trailing: TextButton(onPressed: _load, child: const Text('Retry'))),
        if (problem == null && shelves.isEmpty) const Padding(padding: EdgeInsets.all(24), child: Center(child: Loader())),
        if (Prefs.account.value == null) Card(margin: const EdgeInsets.fromLTRB(16, 4, 16, 4), color: const Color(0xFF2E2547), child: ListTile(leading: const Icon(Icons.account_circle_outlined), title: const Text('Sign in for your playlists and recommendations'), trailing: const Icon(Icons.chevron_right), onTap: () => open(const SignInPage()))),
        for (final sh in shelves) shelf(context, sh.title, sh.items),
        const SizedBox(height: 12),
      ]));

  Widget get exploreTab => ListView(children: [
        heading('Explore'),
        Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Wrap(spacing: 10, runSpacing: 10, children: [
              for (final g in ['Pop', 'Hip hop', 'Rock', 'Chill', 'Workout', 'Focus', 'K-pop', 'Anime', 'Latin', 'Electronic', 'R&B', 'Study']) ActionChip(label: Text(g), shape: const StadiumBorder(), onPressed: () => open(SearchPage(query: '$g music'))),
            ])),
      ]);

  Widget get libraryTab => ListenableBuilder(
      listenable: Listenable.merge([Prefs.liked, Prefs.recent, Prefs.account]),
      builder: (_, __) => ListView(children: [
            heading('Library'),
            if (Prefs.account.value == null) ListTile(leading: const Icon(Icons.account_circle_outlined), title: const Text('Sign in to see your playlists'), trailing: const Icon(Icons.chevron_right), onTap: () => open(const SignInPage())),
            for (final c in mine)
              ListTile(
                  leading: c.art.isEmpty ? const CircleAvatar(radius: 26, child: Icon(Icons.favorite)) : cover(c.art, size: 52, radius: 14),
                  title: Text(c.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text(c.sub, maxLines: 1, overflow: TextOverflow.ellipsis),
                  onTap: () => open(PlaylistPage(c))),
            shelf(context, 'Hearted on this device', Prefs.liked.value),
            shelf(context, 'Recently played', Prefs.recent.value),
          ]));

  // IndexedStack keeps all three tabs alive, so switching tabs never loses your place or reloads anything.
  Widget page() => IndexedStack(index: tab, children: [homeTab, exploreTab, libraryTab]);

  static const items = [(Icons.home_outlined, Icons.home, 'Home'), (Icons.explore_outlined, Icons.explore, 'Explore'), (Icons.library_music_outlined, Icons.library_music, 'Library')];

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).shortestSide >= 600;
    return Backdrop(
        child: Scaffold(
      body: SafeArea(
          bottom: false,
          child: Row(children: [
            if (wide)
              NavigationRail(
                  backgroundColor: Colors.transparent,
                  selectedIndex: tab,
                  labelType: NavigationRailLabelType.all,
                  leading: const Padding(padding: EdgeInsets.only(top: 12, bottom: 16), child: CircleAvatar(radius: 24, backgroundColor: Color(0xFFD0BCFF), child: Icon(Icons.music_note, color: Color(0xFF1D1B20)))),
                  onDestinationSelected: (i) => setState(() => tab = i),
                  destinations: [for (final d in items) NavigationRailDestination(icon: Icon(d.$1), selectedIcon: Icon(d.$2), label: Text(d.$3))]),
            Expanded(child: Column(children: [topBar, Expanded(child: page())])),
          ])),
      bottomNavigationBar: Column(mainAxisSize: MainAxisSize.min, children: [
        SafeArea(top: false, bottom: wide, child: const MiniPlayer()),
        if (!wide)
          SafeArea(
              top: false,
              child: Padding(
                  padding: const EdgeInsets.fromLTRB(14, 2, 14, 4),
                  child: Material(
                      color: const Color(0xFF2B2440),
                      borderRadius: BorderRadius.circular(36),
                      child: Padding(
                          padding: const EdgeInsets.all(6),
                          child: Row(children: [for (var n = 0; n < items.length; n++) Expanded(child: NavPill(items[n].$1, items[n].$2, items[n].$3, n == tab, () => setState(() => tab = n)))]))))),
      ]),
    ));
  }
}

class SearchPage extends StatefulWidget {
  const SearchPage({super.key, this.query});
  final String? query;
  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final ctl = TextEditingController(text: widget.query);
  List<Track> res = [];
  bool busy = false;
  String? err;

  @override
  void initState() {
    super.initState();
    if (widget.query != null) go(widget.query!);
  }

  @override
  void dispose() {
    ctl.dispose();
    super.dispose();
  }

  Future<void> go(String q) async {
    if (q.trim().isEmpty) return;
    setState(() {
      busy = true;
      err = null;
    });
    try {
      final r = await searchSongs(q);
      if (mounted) setState(() => res = r);
    } catch (e) {
      if (mounted) setState(() => err = '$e');
    }
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) => Backdrop(
          child: Scaffold(
        appBar: AppBar(
            scrolledUnderElevation: 0,
            surfaceTintColor: Colors.transparent,
            backgroundColor: Colors.transparent,
            title: TextField(controller: ctl, autofocus: widget.query == null, textInputAction: TextInputAction.search, onSubmitted: go, decoration: const InputDecoration(hintText: 'Search YouTube Music', border: InputBorder.none))),
        body: Column(children: [
          if (busy) const Padding(padding: EdgeInsets.all(8), child: Loader(size: 36)),
          if (err != null) ListTile(title: const Text('Search failed'), subtitle: Text(err!, maxLines: 3)),
          if (!busy && err == null && res.isEmpty && ctl.text.isNotEmpty) const Padding(padding: EdgeInsets.all(24), child: Text('No songs found.', style: TextStyle(color: Colors.white60))),
          Expanded(child: trackList(res)),
        ]),
        bottomNavigationBar: SafeArea(top: false, child: const MiniPlayer()),
      ));
}

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key});
  @override
  Widget build(BuildContext context) {
    Widget sw(String t, String sub, ValueNotifier<bool> n) => ValueListenableBuilder<bool>(valueListenable: n, builder: (_, v, __) => SwitchListTile(title: Text(t), subtitle: Text(sub), value: v, onChanged: (x) => n.value = x));
    Widget group(String t) => Padding(padding: const EdgeInsets.fromLTRB(20, 20, 20, 4), child: Text(t, style: TextStyle(color: Theme.of(context).colorScheme.primary, fontWeight: FontWeight.w700)));
    return Backdrop(
        child: Scaffold(
      appBar: AppBar(scrolledUnderElevation: 0, surfaceTintColor: Colors.transparent, backgroundColor: Colors.transparent, title: const Text('Settings')),
      body: ListView(children: [
        group('Account'),
        ValueListenableBuilder<String?>(
            valueListenable: Prefs.account,
            builder: (_, c, __) => c == null
                ? ListTile(leading: const Icon(Icons.login), title: const Text('Sign in with Google'), onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => const SignInPage())))
                : ListTile(leading: const Icon(Icons.logout), title: const Text('Sign out'), subtitle: const Text('Signed in to YouTube Music'), onTap: Prefs.signOut)),
        group('Appearance'),
        sw('Colours from the cover', 'Tint the player with the song’s colours', Prefs.tint),
        sw('Wavy seek bar', 'Turn off for a plain straight line', Prefs.wave),
        group('Playback'),
        sw('Data saver', 'Use smaller audio files. Applies to the next song.', Prefs.saver),
        group('Library'),
        ListTile(
            title: const Text('Clear saved covers and lists'),
            subtitle: const Text('Frees space. They are saved again as you browse.'),
            leading: const Icon(Icons.delete_outline),
            onTap: () async {
              final mb = await Disk.clear();
              if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Freed ${mb.toStringAsFixed(1)} MB')));
            }),
        ListTile(title: const Text('Clear recently played'), leading: const Icon(Icons.history), onTap: () {
          Prefs.clearHistory();
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Cleared')));
        }),
        group('About'),
        const ListTile(title: Text('Briars Music'), subtitle: Text('YouTube Music client for iPhone and iPad')),
      ]),
    ));
  }
}

/// The play button morphs from a circle to a rounded square with a springy curve.
class PlayButton extends StatelessWidget {
  const PlayButton({super.key, this.size = 52});
  final double size;
  @override
  Widget build(BuildContext context) => StreamBuilder<PlayerState>(
      stream: player.audio.playerStateStream,
      builder: (context, _) {
        final on = player.audio.playing;
        return GestureDetector(
            onTap: () => on ? player.pause() : player.play(),
            child: AnimatedContainer(
                duration: const Duration(milliseconds: 450),
                curve: Curves.easeOutBack,
                width: size,
                height: size,
                decoration: BoxDecoration(color: Theme.of(context).colorScheme.primary, borderRadius: BorderRadius.circular(on ? size * 0.3 : size / 2)),
                child: Icon(on ? Icons.pause : Icons.play_arrow, size: size * 0.55, color: Theme.of(context).colorScheme.onPrimary)));
      });
}

class MiniPlayer extends StatelessWidget {
  const MiniPlayer({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: player.changed,
      builder: (context, _) {
        final t = player.now;
        if (t == null) return const SizedBox.shrink();
        return Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 8),
            child: Material(
                color: const Color(0xFF2E2547),
                borderRadius: BorderRadius.circular(24),
                child: InkWell(
                    borderRadius: BorderRadius.circular(24),
                    onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(fullscreenDialog: true, builder: (_) => const NowPlaying())),
                    child: Padding(
                        padding: const EdgeInsets.all(10),
                        child: Row(children: [
                          cover(t.art, size: 52, radius: 14),
                          const SizedBox(width: 12),
                          Expanded(
                              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                            Text(t.artist, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white60, fontSize: 13)),
                          ])),
                          const PlayButton(),
                          IconButton(onPressed: player.skipToNext, icon: const Icon(Icons.skip_next)),
                        ])))));
      });
}

class NowPlaying extends StatelessWidget {
  const NowPlaying({super.key});
  @override
  Widget build(BuildContext context) => ListenableBuilder(
      listenable: player.changed,
      builder: (context, _) {
        final t = player.now!;
        return FutureBuilder<ColorScheme>(
            future: Prefs.tint.value ? coverScheme(t.art) : null,
            builder: (context, snap) {
              final c = snap.data ?? Theme.of(context).colorScheme;
              return Theme(
                  data: Theme.of(context).copyWith(colorScheme: c),
                  child: AnimatedContainer(
                      duration: const Duration(milliseconds: 500),
                      decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color.lerp(c.primaryContainer, Colors.black, 0.35)!, const Color(0xFF0D0B12)])),
                      child: Scaffold(
                        appBar: AppBar(scrolledUnderElevation: 0, surfaceTintColor: Colors.transparent, backgroundColor: Colors.transparent, leading: IconButton(icon: const Icon(Icons.keyboard_arrow_down), onPressed: () => Navigator.pop(context)), actions: [
                          ValueListenableBuilder<List<Track>>(valueListenable: Prefs.liked, builder: (_, __, ___) => IconButton(icon: Icon(Prefs.isLiked(t) ? Icons.favorite : Icons.favorite_border), onPressed: () => Prefs.toggleLike(t))),
                          if (MediaQuery.sizeOf(context).width < 700) IconButton(icon: const Icon(Icons.queue_music), onPressed: () => showModalBottomSheet<void>(context: context, showDragHandle: true, builder: (_) => trackList(player.tracks, queue: true))),
                        ]),
                        body: SafeArea(child: LayoutBuilder(builder: (context, box) {
                          final side = box.maxWidth > box.maxHeight;
                          final art = Center(child: Padding(padding: const EdgeInsets.all(24), child: AspectRatio(aspectRatio: 1, child: LayoutBuilder(builder: (_, b) => cover(t.bigArt, size: b.maxWidth, radius: 32, fallback: t.art)))));
                          final controls = Column(mainAxisSize: MainAxisSize.min, children: [
                            Padding(padding: const EdgeInsets.symmetric(horizontal: 28), child: Text(t.title, maxLines: 2, overflow: TextOverflow.ellipsis, textAlign: TextAlign.center, style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w800))),
                            Text(t.artist, maxLines: 1, style: const TextStyle(color: Colors.white60)),
                            const Padding(padding: EdgeInsets.symmetric(horizontal: 28, vertical: 8), child: WavySeek()),
                            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                              IconButton.filledTonal(iconSize: 32, onPressed: player.skipToPrevious, icon: const Icon(Icons.skip_previous)),
                              const SizedBox(width: 20),
                              const PlayButton(size: 84),
                              const SizedBox(width: 20),
                              IconButton.filledTonal(iconSize: 32, onPressed: player.skipToNext, icon: const Icon(Icons.skip_next)),
                            ]),
                            const SizedBox(height: 16),
                          ]);
                          return side
                              ? Row(children: [Expanded(child: Column(children: [Expanded(child: art), controls])), Expanded(child: trackList(player.tracks, queue: true))])
                              : Column(children: [Expanded(child: art), controls]);
                        })),
                      )));
            });
      });
}

class WavySeek extends StatefulWidget {
  const WavySeek({super.key});
  @override
  State<WavySeek> createState() => _WavySeekState();
}

class _WavySeekState extends State<WavySeek> {
  double? drag;
  String clock(Duration d) => '${d.inMinutes}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  @override
  Widget build(BuildContext context) => StreamBuilder<Duration>(
      stream: player.audio.positionStream,
      builder: (context, snap) {
        final total = player.audio.duration ?? player.now?.length ?? Duration.zero;
        final double at = drag ?? (total.inMilliseconds == 0 ? 0.0 : ((snap.data ?? Duration.zero).inMilliseconds / total.inMilliseconds).clamp(0.0, 1.0).toDouble());
        return LayoutBuilder(builder: (context, box) {
          void move(double x) => setState(() => drag = (x / box.maxWidth).clamp(0.0, 1.0).toDouble());
          void done() {
            if (drag != null) player.seek(total * drag!);
            setState(() => drag = null);
          }

          return Column(children: [
            GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapDown: (d) => move(d.localPosition.dx),
                onTapUp: (_) => done(),
                onHorizontalDragUpdate: (d) => move(d.localPosition.dx),
                onHorizontalDragEnd: (_) => done(),
                child: CustomPaint(size: Size(box.maxWidth, 36), painter: WavePainter(at.toDouble(), Theme.of(context).colorScheme.primary, Prefs.wave.value ? 4 : 0))),
            Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [Text(clock(total * at.toDouble())), Text(clock(total))]),
          ]);
        });
      });
}

class WavePainter extends CustomPainter {
  WavePainter(this.at, this.color, this.amp);
  final double at, amp;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final y = size.height / 2, end = size.width * at;
    final line = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5
      ..strokeCap = StrokeCap.round;
    final wave = Path()..moveTo(0, y);
    for (double x = 0; x <= end; x += 2) {
      wave.lineTo(x, y + amp * math.sin(x / 7));
    }
    canvas.drawLine(Offset(end, y), Offset(size.width, y), line..color = color.withValues(alpha: 0.25));
    canvas.drawPath(wave, line..color = color);
    canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromCenter(center: Offset(end, y), width: 6, height: 28), const Radius.circular(3)), Paint()..color = color);
  }

  @override
  bool shouldRepaint(WavePainter old) => old.at != at || old.color != color || old.amp != amp;
}

class SignInPage extends StatelessWidget {
  const SignInPage({super.key});
  @override
  Widget build(BuildContext context) => Backdrop(
      child: Scaffold(
      appBar: AppBar(scrolledUnderElevation: 0, surfaceTintColor: Colors.transparent, title: const Text('Sign in to YouTube Music')),
      body: InAppWebView(
          initialUrlRequest: URLRequest(url: WebUri('https://accounts.google.com/ServiceLogin?ltmpl=music&service=youtube&continue=https%3A%2F%2Fmusic.youtube.com%2F')),
          initialSettings: InAppWebViewSettings(userAgent: 'Mozilla/5.0 (iPhone; CPU iPhone OS 18_3 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.3 Mobile/15E148 Safari/604.1'),
          onLoadStop: (c, url) async {
            if (url?.host != 'music.youtube.com') return;
            final cs = await CookieManager.instance().getCookies(url: WebUri('https://music.youtube.com'));
            if (cs.any((x) => x.name == 'SAPISID' || x.name == '__Secure-3PAPISID')) {
              Prefs.signIn(cs.map((x) => '${x.name}=${x.value}').join('; '));
              if (context.mounted) Navigator.pop(context);
            }
          })));
}

const swatches = [0xFFBBA6EE, 0xFFEF8FB0, 0xFFFF8A65, 0xFFFFD54F, 0xFF81C784, 0xFF4DB6AC, 0xFF64B5F6, 0xFF9575CD, 0xFFE57373, 0xFF90A4AE];

/// A playlist keeps your songs on the normal background; the look only tints a soft header.
class PlaylistPage extends StatefulWidget {
  const PlaylistPage(this.c, {super.key});
  final Coll c;
  @override
  State<PlaylistPage> createState() => _PlaylistPageState();
}

class _PlaylistPageState extends State<PlaylistPage> {
  List<Track>? tracks;
  String? err;
  bool offline = false;
  late final Future<ColorScheme>? auto = widget.c.art.isEmpty ? null : coverScheme(widget.c.art);

  @override
  void initState() {
    super.initState();
    _go();
  }

  /// Shows the saved copy at once (so it opens instantly, even offline), then refreshes it from YouTube.
  Future<void> _go() async {
    final key = 'pl-${widget.c.id}';
    try {
      final j = await Disk.readJson(key);
      if (j is List && mounted && tracks == null) {
        final saved = [for (final e in j) Track.fromJson(e as Map<String, dynamic>)];
        if (saved.isNotEmpty) setState(() => tracks = saved);
      }
    } catch (_) {}
    try {
      final t = await playlistTracks(widget.c.id, widget.c.art);
      if (!mounted) return;
      setState(() {
        tracks = t;
        err = null;
        offline = false;
      });
      if (t.isNotEmpty) {
        Disk.writeJson(key, [for (final x in t) x.toJson()]);
        Disk.prefetch(t.map((x) => x.art));
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        if (tracks == null) {
          err = '$e';
        } else {
          offline = true;
        }
      });
    }
  }

  void _patch(Map<String, dynamic> p, {List<String> drop = const []}) {
    final m = Map<String, dynamic>.from((Prefs.look.value[widget.c.id] as Map?) ?? {})..addAll(p);
    drop.forEach(m.remove);
    Prefs.setLook(widget.c.id, m.isEmpty ? null : m);
  }

  void _customize() => showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (_) => SafeArea(
              child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('Playlist look', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700)),
              const SizedBox(height: 12),
              Wrap(spacing: 12, runSpacing: 12, children: [
                ActionChip(label: const Text('Auto'), onPressed: () => _patch({}, drop: ['c'])),
                for (final c in swatches) GestureDetector(onTap: () => _patch({'c': c}), child: CircleAvatar(radius: 18, backgroundColor: Color(c))),
              ]),
              ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.photo_outlined),
                  title: const Text('Choose cover photo'),
                  onTap: () async {
                    final f = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 900, imageQuality: 80);
                    if (f != null) _patch({'img': base64Encode(await f.readAsBytes())});
                    if (mounted) Navigator.pop(context);
                  }),
              ListTile(contentPadding: EdgeInsets.zero, leading: const Icon(Icons.restore), title: const Text('Reset to original'), onTap: () {
                Prefs.setLook(widget.c.id, null);
                Navigator.pop(context);
              }),
            ]),
          )));

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<Map<String, dynamic>>(
      valueListenable: Prefs.look,
      builder: (context, look, _) {
        final mine = look[widget.c.id] as Map?;
        final img = mine?['img'] as String?;
        return FutureBuilder<ColorScheme>(
            future: auto,
            builder: (context, snap) {
              final accent = mine?['c'] != null ? Color(mine!['c'] as int) : snap.data?.primary ?? seed;
              final list = tracks ?? [];
              final top = MediaQuery.paddingOf(context).top + kToolbarHeight;
              return Backdrop(
                  child: Scaffold(
                extendBodyBehindAppBar: true,
                appBar: AppBar(scrolledUnderElevation: 0, surfaceTintColor: Colors.transparent, backgroundColor: Colors.transparent, actions: [IconButton(icon: const Icon(Icons.palette_outlined), onPressed: _customize)]),
                bottomNavigationBar: SafeArea(top: false, child: const MiniPlayer()),
                body: trackList(list,
                    header: Container(
                        padding: EdgeInsets.fromLTRB(20, top + 4, 20, 16),
                        decoration: BoxDecoration(gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [accent.withValues(alpha: 0.5), accent.withValues(alpha: 0)])),
                        child: Column(children: [
                          ClipRRect(
                              borderRadius: BorderRadius.circular(28),
                              child: SizedBox(width: 190, height: 190, child: img != null ? Image.memory(base64Decode(img), fit: BoxFit.cover) : widget.c.art.isEmpty ? Container(color: accent, child: const Icon(Icons.favorite, size: 72)) : cover(widget.c.art, size: 190, radius: 0))),
                          const SizedBox(height: 14),
                          Text(widget.c.title, textAlign: TextAlign.center, style: const TextStyle(fontSize: 26, fontWeight: FontWeight.w800)),
                          if (widget.c.sub.isNotEmpty) Text(widget.c.sub, style: const TextStyle(color: Colors.white60)),
                          const SizedBox(height: 14),
                          if (tracks == null && err == null) const Padding(padding: EdgeInsets.all(8), child: Loader(size: 36)),
                          if (err != null) Text(err!, maxLines: 3),
                          if (offline) const Text('Offline. Showing the saved songs.', style: TextStyle(color: Colors.white60)),
                          if (tracks != null && tracks!.isEmpty && err == null) const Text('No songs here yet.', style: TextStyle(color: Colors.white60)),
                          if (list.isNotEmpty)
                            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                              FilledButton.icon(onPressed: () => player.start(list, 0), icon: const Icon(Icons.play_arrow), label: const Text('Play')),
                              const SizedBox(width: 10),
                              FilledButton.tonalIcon(onPressed: () => player.start((List.of(list)..shuffle()), 0), icon: const Icon(Icons.shuffle), label: const Text('Shuffle')),
                            ]),
                        ]))),
              ));
            });
      });
}

/// Cards and buttons that squish when pressed and spring back.
class Bouncy extends StatefulWidget {
  const Bouncy({super.key, required this.child, required this.onTap});
  final Widget child;
  final VoidCallback onTap;
  @override
  State<Bouncy> createState() => _BouncyState();
}

class _BouncyState extends State<Bouncy> {
  bool down = false;
  @override
  Widget build(BuildContext context) => GestureDetector(
      onTapDown: (_) => setState(() => down = true),
      onTapCancel: () => setState(() => down = false),
      onTapUp: (_) => setState(() => down = false),
      onTap: widget.onTap,
      child: AnimatedScale(scale: down ? 0.92 : 1, duration: Duration(milliseconds: down ? 120 : 500), curve: down ? Curves.easeOut : Curves.elasticOut, child: widget.child));
}

/// Bottom navigation item: the selected one grows into a labelled pill with a springy ease.
class NavPill extends StatelessWidget {
  const NavPill(this.icon, this.activeIcon, this.label, this.on, this.onTap, {super.key});
  final IconData icon, activeIcon;
  final String label;
  final bool on;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) => GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onTap,
      child: AnimatedContainer(
          duration: const Duration(milliseconds: 450),
          curve: Curves.easeOutBack,
          height: 54,
          decoration: BoxDecoration(color: on ? const Color(0xFFD0BCFF) : Colors.transparent, borderRadius: BorderRadius.circular(on ? 27 : 20)),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(on ? activeIcon : icon, color: on ? const Color(0xFF381E72) : Colors.white70),
            AnimatedSize(
                duration: const Duration(milliseconds: 350),
                curve: Curves.easeOutBack,
                child: on ? Padding(padding: const EdgeInsets.only(left: 6), child: Text(label, style: const TextStyle(color: Color(0xFF381E72), fontWeight: FontWeight.w700))) : const SizedBox.shrink()),
          ])));
}

/// A blob that keeps morphing between shapes: the Material 3 Expressive loading indicator.
class Loader extends StatefulWidget {
  const Loader({super.key, this.size = 44});
  final double size;
  @override
  State<Loader> createState() => _LoaderState();
}

class _LoaderState extends State<Loader> with SingleTickerProviderStateMixin {
  late final c = AnimationController(vsync: this, duration: const Duration(seconds: 5))..repeat();
  @override
  void dispose() {
    c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Center(
      child: AnimatedBuilder(animation: c, builder: (_, __) => CustomPaint(size: Size.square(widget.size), painter: BlobPainter(c.value, Theme.of(context).colorScheme.primary))));
}

class BlobPainter extends CustomPainter {
  BlobPainter(this.t, this.color);
  final double t;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final r = size.width / 2, w = 0.5 + 0.5 * math.cos(t * 4 * math.pi);
    final path = Path();
    for (var i = 0; i <= 120; i++) {
      final a = i / 120 * 2 * math.pi, spin = a + t * 2 * math.pi;
      final rad = r * (0.78 + 0.16 * (w * math.cos(3 * spin) + (1 - w) * math.cos(6 * spin)));
      final p = Offset(r + rad * math.cos(a), r + rad * math.sin(a));
      i == 0 ? path.moveTo(p.dx, p.dy) : path.lineTo(p.dx, p.dy);
    }
    canvas.drawPath(path..close(), Paint()..color = color);
  }

  @override
  bool shouldRepaint(BlobPainter old) => old.t != t || old.color != color;
}
