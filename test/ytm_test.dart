// Guards the YouTube Music parsing code. The home screen, library and playlist pages all depend on
// these functions, so if one is ever removed or renamed the build (and these tests) fail loudly.
import 'package:briars/ytm.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> runs(List<String> parts) => {
      'runs': [
        for (final p in parts) {'text': p}
      ]
    };

Map<String, dynamic> thumbs(String url) => {
      'musicThumbnailRenderer': {
        'thumbnail': {
          'thumbnails': [
            {'url': '${url}small=w60-h60', 'width': 60},
            {'url': '$url=w226-h226-l90-rj', 'width': 226},
          ]
        }
      }
    };

/// A song row as it appears in search results, quick picks and playlists.
Map<String, dynamic> songRow(String id, String title, List<String> sub, {String? art}) => {
      'musicResponsiveListItemRenderer': {
        'playlistItemData': {'videoId': id},
        if (art != null) 'thumbnail': thumbs(art),
        'flexColumns': [
          {
            'musicResponsiveListItemFlexColumnRenderer': {'text': runs([title])}
          },
          {
            'musicResponsiveListItemFlexColumnRenderer': {'text': runs(sub)}
          },
        ],
      }
    };

/// A square card: playlist, album, song or artist depending on the endpoint.
Map<String, dynamic> card(String title, String subtitle, Map<String, dynamic> endpoint) => {
      'musicTwoRowItemRenderer': {
        'title': runs([title]),
        'subtitle': runs([subtitle]),
        'thumbnailRenderer': thumbs('https://lh3.googleusercontent.com/abc'),
        'navigationEndpoint': endpoint,
      }
    };

Map<String, dynamic> browseTo(String id) => {
      'browseEndpoint': {'browseId': id}
    };

void main() {
  group('parseTracks', () {
    test('reads title, artist, length and cover sizes', () {
      final j = {
        'contents': [
          songRow('vid1', 'Hello', ['Song', ' • ', 'Adele', ' • ', '25', ' • ', '4:55'], art: 'https://lh3.googleusercontent.com/xyz'),
        ]
      };
      final t = parseTracks(j);
      expect(t, hasLength(1));
      expect(t.first.id, equals('vid1'));
      expect(t.first.title, equals('Hello'));
      expect(t.first.artist, equals('Adele'));
      expect(t.first.length, equals(const Duration(minutes: 4, seconds: 55)));
      expect(t.first.art, equals('https://lh3.googleusercontent.com/xyz=w300-h300-l90-rj'));
      expect(t.first.bigArt, equals('https://lh3.googleusercontent.com/xyz=w1000-h1000-l90-rj'));
    });

    test('ignores rows that are not songs and removes duplicates', () {
      final j = [
        {
          'musicResponsiveListItemRenderer': {'flexColumns': []}
        },
        songRow('a', 'One', ['Artist']),
        songRow('a', 'One again', ['Artist']),
      ];
      expect(parseTracks(j), hasLength(1));
    });

    test('album tracks without a picture borrow the album cover', () {
      final t = parseTracks([songRow('x', 'Track', ['Artist'])], 'https://lh3.googleusercontent.com/album=w544-h544-l90-rj');
      expect(t.first.art, equals('https://lh3.googleusercontent.com/album=w300-h300-l90-rj'));
    });
  });

  group('parseShelves', () {
    final home = {
      'contents': {
        'sectionListRenderer': {
          'contents': [
            {
              'musicCarouselShelfRenderer': {
                'header': {
                  'musicCarouselShelfBasicHeaderRenderer': {'title': runs(['Quick picks'])}
                },
                'contents': [
                  songRow('s1', 'Song one', ['Artist one']),
                  card('Chill mix', 'Playlist • YouTube Music', browseTo('VLPLchill')),
                  card('Some album', 'Album • Someone • 2024', browseTo('MPREb_abc')),
                  card('An artist', '1M subscribers', browseTo('UCartist')),
                  card('Radio', 'Mix', {
                    'watchPlaylistEndpoint': {'playlistId': 'RDCLAK5uy_xyz'}
                  }),
                  card('A video', 'Video • Some Band', {
                    'watchEndpoint': {'videoId': 'v123'}
                  }),
                ]
              }
            },
            {
              'musicCarouselShelfRenderer': {
                'header': {
                  'musicCarouselShelfBasicHeaderRenderer': {'title': runs(['Only artists'])}
                },
                'contents': [card('Nope', '', browseTo('UCnope'))]
              }
            },
          ]
        }
      }
    };

    test('builds shelves with songs, playlists and albums, and skips artists', () {
      final s = parseShelves(home);
      expect(s, hasLength(1)); // the artists-only shelf is dropped
      expect(s.first.title, equals('Quick picks'));
      final kinds = s.first.items.map((o) => o is Track ? 'track:${o.id}' : 'coll:${(o as Coll).id}').toList();
      expect(kinds, equals(['track:s1', 'coll:VLPLchill', 'coll:MPREb_abc', 'coll:VLRDCLAK5uy_xyz', 'track:v123']));
    });

    test('a video card gets its artist without the "Video" label', () {
      final v = parseShelves(home).first.items.last as Track;
      expect(v.artist, equals('Some Band'));
    });

    test('empty or odd input gives no shelves instead of crashing', () {
      expect(parseShelves(null), isEmpty);
      expect(parseShelves({'a': 1}), isEmpty);
      expect(parseShelves('nonsense'), isEmpty);
    });
  });

  group('parseColls', () {
    test('lists playlists once and skips the "new playlist" button', () {
      final j = {
        'gridRenderer': {
          'items': [
            {
              'musicTwoRowItemRenderer': {
                'title': runs(['New playlist']),
                'navigationEndpoint': {'createPlaylistEndpoint': {}}
              }
            },
            card('Road trip', '12 songs', browseTo('VLPLroad')),
            card('Road trip', '12 songs', browseTo('VLPLroad')),
            card('Gym', '40 songs', browseTo('VLPLgym')),
          ]
        }
      };
      final c = parseColls(j);
      expect(c.map((x) => x.id).toList(), equals(['VLPLroad', 'VLPLgym']));
      expect(c.first.art, equals('https://lh3.googleusercontent.com/abc=w544-h544-l90-rj'));
    });
  });

  group('saving for offline', () {
    test('a home page survives being saved and loaded', () {
      final shelf = Shelf('Quick picks', [
        Track(id: 'a', title: 'A', artist: 'X', art: 'small', bigArt: 'big', length: const Duration(seconds: 61)),
        Coll('VLPLmix', 'Mix', 'Playlist', 'cover'),
      ]);
      final back = Shelf.fromJson(shelf.toJson());
      expect(back.title, equals('Quick picks'));
      expect(back.items, hasLength(2));
      final t = back.items[0] as Track;
      expect(t.id, equals('a'));
      expect(t.length, equals(const Duration(seconds: 61)));
      final c = back.items[1] as Coll;
      expect(c.id, equals('VLPLmix'));
      expect(c.art, equals('cover'));
    });

    test('a track without a length survives too', () {
      final t = Track.fromJson(Track(id: 'a', title: 'A', artist: 'X', art: 's', bigArt: 'b').toJson());
      expect(t.length, isNull);
    });
  });
}
