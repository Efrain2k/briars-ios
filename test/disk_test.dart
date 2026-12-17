// The offline cache must never crash the app: damaged, missing or unavailable storage all just mean "fetch it again".
import 'dart:io';
import 'package:briars/disk.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('nothing crashes before storage is ready', () async {
    expect(Disk.cachedCover('https://example.com/a.jpg'), isNull);
    expect(await Disk.cover('https://example.com/a.jpg'), isNull);
    expect(await Disk.readJson('anything'), isNull);
    await Disk.writeJson('anything', {'a': 1}); // silently does nothing
  });

  test('saved lists round-trip, and damaged ones read as missing', () async {
    final dir = Directory.systemTemp.createTempSync('briars_disk');
    try {
      await Disk.init(dir);
      await Disk.writeJson('home-in', [
        {'title': 'Quick picks', 'items': []}
      ]);
      final back = await Disk.readJson('home-in') as List;
      expect((back.first as Map)['title'], equals('Quick picks'));

      File('${dir.path}/lists/${Disk.name('broken')}.json').writeAsStringSync('{not json');
      expect(await Disk.readJson('broken'), isNull);
      expect(await Disk.readJson('never-saved'), isNull);

      await Disk.writeJson('home-in', ['newer']); // overwriting works
      expect((await Disk.readJson('home-in') as List).first, equals('newer'));

      await Disk.clear();
      expect(await Disk.readJson('home-in'), isNull);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });

  test('file names are stable and different for different inputs', () {
    expect(Disk.name('VLPL1'), equals(Disk.name('VLPL1')));
    expect(Disk.name('VLPL1') == Disk.name('VLPL2'), isFalse);
    expect(Disk.name('https://x/a=w300') == Disk.name('https://x/a=w1000'), isFalse);
  });
}
