import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:minerva_core/minerva_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// Offline metadata: no clone lists, no RetroAchievements, an empty config.
final class _NoMetadata implements MetadataRepository {
  @override
  Future<InternalConfig> config() async =>
      InternalConfig(cloneListMetadataUrl: Uri());

  @override
  Future<CloneList?> cloneList(String system, DatFlavor flavor) async => null;

  @override
  Future<SystemMetadata?> metadata(String system, DatFlavor flavor) async =>
      null;

  @override
  Future<RetroAchievementsIndex?> retroAchievements(
    String system, {
    DatFile? dat,
  }) async => null;

  @override
  Future<MiaList?> mias(String system, DatFlavor flavor) async => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

String _dat(String game, String content) {
  final sha1 = crypto.sha1.convert(utf8.encode(content));
  return '<?xml version="1.0"?>\n<datafile>\n'
      '  <header><name>Nintendo - Pokemon Mini (Parent-Clone)</name><url>https://www.no-intro.org</url></header>\n'
      '  <game name="$game">\n'
      '    <rom name="$game.min" size="${content.length}" sha1="$sha1"/>\n'
      '  </game>\n</datafile>\n';
}

void main() {
  late Directory tmp;
  setUp(() async => tmp = await Directory.systemTemp.createTemp('minerva_pp_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('a profile with two DATs prunes only what neither claims', () async {
    final cache = Directory(p.join(tmp.path, 'cache'))..createSync();
    final root = Directory(p.join(tmp.path, 'roms'))..createSync();
    final first = File(p.join(tmp.path, 'first.dat'))
      ..writeAsStringSync(_dat('Alpha (World)', 'alpha'));
    final second = File(p.join(tmp.path, 'second.dat'))
      ..writeAsStringSync(_dat('Beta (World)', 'beta'));
    File(p.join(root.path, 'Alpha (World).min')).writeAsStringSync('alpha');
    File(p.join(root.path, 'Beta (World).min')).writeAsStringSync('beta');
    File(p.join(root.path, 'Stray.min')).writeAsStringSync('stray');

    final pipeline = Pipeline(cacheDir: cache.path, repository: _NoMetadata());
    final events = await pipeline
        .run(
          RunOptions(
            dats: [first.path, second.path],
            root: root.path,
            languages: const ['Unknown'],
            skip: const {
              Stage.sync,
              Stage.download,
              Stage.organize,
              Stage.playlists,
            },
          ),
          apply: false,
        )
        .toList();
    pipeline.close();

    final pruned = events.whereType<PruneFinished>().toList();
    expect(pruned, hasLength(1));
    expect(
      [for (final f in pruned.single.moved) p.basename(f.path)],
      ['Stray.min'],
    );
  });
}
