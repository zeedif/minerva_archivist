import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:minerva_core/minerva_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// A Z3DS container around [image], laid out as Azahar and rom-converto write
/// it: header, a metadata block, then the zstd payload — as seekable frames
/// with their trailing seek table unless [seekable] is false.
Uint8List z3ds(List<int> image, {String magic = 'NCSD', bool seekable = true}) {
  final payload = seekable
      ? _seekableZstd(image, frameSize: 65536)
      : const ZstdCodec().encode(image);
  final metadata = Uint8List(16)..[0] = 1;
  final header = ByteData(0x20)
    ..setUint16(10, 0x20, Endian.little)
    ..setUint32(12, metadata.length, Endian.little)
    ..setUint64(16, payload.length, Endian.little)
    ..setUint64(24, image.length, Endian.little)
    ..setUint8(8, 1);
  final bytes = header.buffer.asUint8List()
    ..setAll(0, ascii.encode('Z3DS'))
    ..setAll(4, ascii.encode(magic.padRight(4, '\x00')));
  return Uint8List.fromList([...bytes, ...metadata, ...payload]);
}

/// Independent zstd frames of [frameSize] bytes each, then the skippable frame
/// of the seekable format listing their sizes.
Uint8List _seekableZstd(List<int> data, {required int frameSize}) {
  final out = BytesBuilder();
  final sizes = <(int, int)>[];
  for (var at = 0; at < data.length; at += frameSize) {
    final chunk = data.sublist(at, (at + frameSize).clamp(0, data.length));
    final frame = const ZstdCodec().encode(chunk);
    out.add(frame);
    sizes.add((frame.length, chunk.length));
  }
  final table = ByteData(8 + sizes.length * 8 + 9)
    ..setUint32(0, 0x184d2a5e, Endian.little)
    ..setUint32(4, sizes.length * 8 + 9, Endian.little);
  for (final (i, (compressed, plain)) in sizes.indexed) {
    table
      ..setUint32(8 + i * 8, compressed, Endian.little)
      ..setUint32(12 + i * 8, plain, Endian.little);
  }
  final footer = 8 + sizes.length * 8;
  table
    ..setUint32(footer, sizes.length, Endian.little)
    ..setUint32(footer + 5, 0x8f92eab1, Endian.little);
  return (out..add(table.buffer.asUint8List())).toBytes();
}

/// A ustar archive of [members], as an Azahar bundle stores them.
Uint8List tar(Map<String, List<int>> members) {
  final out = BytesBuilder();
  for (final MapEntry(:key, :value) in members.entries) {
    final h = Uint8List(512);
    void put(int at, String text) => h.setAll(at, ascii.encode(text));
    put(0, key);
    put(100, '0000644\x00');
    put(108, '0000000\x00');
    put(116, '0000000\x00');
    put(124, '${value.length.toRadixString(8).padLeft(11, '0')}\x00');
    put(136, '00000000000\x00');
    put(148, '        ');
    h[156] = 0x30;
    put(257, 'ustar\x00');
    put(263, '00');
    final sum = h.fold<int>(0, (a, b) => a + b);
    put(148, '${sum.toRadixString(8).padLeft(6, '0')}\x00 ');
    out
      ..add(h)
      ..add(value)
      ..add(Uint8List((512 - value.length % 512) % 512));
  }
  out.add(Uint8List(1024));
  return out.toBytes();
}

void main() {
  late Directory root;
  final image = List<int>.generate(300000, (i) => (i * 7) % 253);
  final sha1 = crypto.sha1.convert(image).toString();
  final update = List<int>.generate(5000, (i) => i % 13);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('minerva_compressed_');
  });
  tearDown(() => root.delete(recursive: true));

  DatFile dat() => DatFile(
    header: const DatHeader(name: '3DS', flavor: DatFlavor.noIntro),
    games: [
      DatGame(
        name: 'Game (USA)',
        metadata: const GameMetadata(),
        roms: [
          RomEntry(
            name: 'Game (USA).3ds',
            size: image.length,
            format: RomFormat.cartridge,
            sha1: sha1,
          ),
        ],
      ),
    ],
  );

  test('a .zcci is identified by the image it expands to', () async {
    final file = File(p.join(root.path, 'Game (USA).zcci'))
      ..writeAsBytesSync(z3ds(image));

    final hashes = await const StreamingHasher().hashFile(file);
    expect(hashes.sha1, sha1);
    expect(hashes.size, image.length);
    expect(hashes.name, 'Game (USA).3ds');
  });

  test('a payload without a seek table is still decoded', () async {
    final file = File(p.join(root.path, 'Game (USA).zcci'))
      ..writeAsBytesSync(z3ds(image, seekable: false));

    expect((await const StreamingHasher().hashFile(file)).sha1, sha1);
  });

  test('a .zcci answers for its DAT entry and is not misnamed', () async {
    File(p.join(root.path, 'Game (USA).zcci')).writeAsBytesSync(z3ds(image));

    final report = await const RomAuditor().audit(dat: dat(), romRoot: root);
    expect(report.present.single.status, RomStatus.present);
    expect(report.unknownFiles, isEmpty, reason: 'must not be pruned');
  });

  test(
    'a file whose hash cannot match counts by name only when asked',
    () async {
      final other = List<int>.generate(1000, (i) => i % 7);
      File(p.join(root.path, 'Game (USA).zcci')).writeAsBytesSync(z3ds(other));

      final byHash = await const RomAuditor().audit(dat: dat(), romRoot: root);
      expect(byHash.missing, hasLength(1));
      expect(byHash.unknownFiles, hasLength(1));

      final byName = await const RomAuditor().audit(
        dat: dat(),
        romRoot: root,
        identify: IdentifyMode.name,
      );
      expect(byName.present.single.status, RomStatus.present);
      expect(byName.unknownFiles, isEmpty, reason: 'must not be pruned');
    },
  );

  test('a bundle yields its compressed main image and its CIAs', () async {
    File(p.join(root.path, 'Game (USA).bcci')).writeAsBytesSync(
      tar({'Game (USA).zcci': z3ds(image), 'Game (USA) (Update).cia': update}),
    );

    final entries = await const StreamingHasher().hashArchive(
      File(p.join(root.path, 'Game (USA).bcci')),
    );
    expect(entries['Game (USA).3ds']?.sha1, sha1);
    expect(
      entries['Game (USA) (Update).cia']?.sha1,
      crypto.sha1.convert(update).toString(),
    );

    final report = await const RomAuditor().audit(dat: dat(), romRoot: root);
    expect(report.present.single.status, RomStatus.present);
  });

  test('cached hashes are reused while the file is unchanged', () async {
    final file = File(p.join(root.path, 'Game (USA).zcci'))
      ..writeAsBytesSync(z3ds(image));
    final cache = HashCache(File(p.join(root.path, 'cache', 'hashes.json')));
    final hasher = StreamingHasher(cache: cache);
    expect((await hasher.hashFile(file)).sha1, sha1);

    // Same size and time, payload wiped: only the cache can still say `sha1`.
    final stamp = file.lastModifiedSync();
    final bytes = file.readAsBytesSync()..fillRange(0x30, file.lengthSync(), 0);
    file
      ..writeAsBytesSync(bytes)
      ..setLastModifiedSync(stamp);
    final reread = StreamingHasher(cache: HashCache(cache.file));
    expect((await reread.hashFile(file)).sha1, sha1);

    // A newer time invalidates it, so the wiped payload is read and refused.
    file.setLastModifiedSync(stamp.add(const Duration(minutes: 1)));
    final fresh = StreamingHasher(cache: HashCache(cache.file));
    await expectLater(fresh.hashFile(file), throwsA(isA<Exception>()));
  });

  test('DolphinTool output is read from its last line', () {
    expect(
      DolphinTool.parseDigest(
        'Reading...\r\n404748B4F9ECEC10AC3616F223F9DB55D6C43A70\r\n',
      ),
      '404748b4f9ecec10ac3616f223f9db55d6c43a70',
    );
    expect(DolphinTool.parseDigest('error: unsupported'), isNull);
  });
}
