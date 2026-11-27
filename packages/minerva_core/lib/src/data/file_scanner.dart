/// Filesystem access: directory scanning and streaming ROM hashing.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive_io.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import 'azahar_bundle.dart';
import 'chd_header.dart';
import 'dolphin_tool.dart';
import 'hash_cache.dart';
import 'z3ds_header.dart';

final class ScannedFile {
  const ScannedFile({required this.file, required this.relativePath});

  final File file;

  /// Relative to the scanned root.
  final String relativePath;
}

abstract interface class FileScanner {
  /// Every file under [root], links not followed.
  ///
  /// [maxDepth] bounds how many folders deep a file may sit: 0 is the root
  /// itself, null is unbounded. Top-level folders named in [skip] are not
  /// entered.
  Stream<ScannedFile> scan(
    Directory root, {
    int? maxDepth,
    Set<String> skip = const {},
  });
}

final class DirectoryFileScanner implements FileScanner {
  const DirectoryFileScanner();

  @override
  Stream<ScannedFile> scan(
    Directory root, {
    int? maxDepth,
    Set<String> skip = const {},
  }) async* {
    if (!await root.exists()) return;
    yield* _walk(root, root, 0, maxDepth, skip);
  }

  Stream<ScannedFile> _walk(
    Directory root,
    Directory directory,
    int depth,
    int? maxDepth,
    Set<String> skip,
  ) async* {
    await for (final entity in directory.list(followLinks: false)) {
      switch (entity) {
        case File():
          yield ScannedFile(
            file: entity,
            relativePath: p.relative(entity.path, from: root.path),
          );
        case Directory()
            when (maxDepth == null || depth < maxDepth) &&
                !(depth == 0 && skip.contains(p.basename(entity.path))):
          yield* _walk(root, entity, depth + 1, maxDepth, skip);
        default:
      }
    }
  }
}

/// The digests computed for a file, plus its byte size.
final class FileHashes {
  const FileHashes({
    required this.size,
    this.crc32,
    this.md5,
    this.sha1,
    this.sha256,
    this.altSha1,
    this.name,
  });

  /// Bytes hashed: for a container identified by its contents, the size of
  /// the original dump rather than of the file.
  final int size;
  final String? crc32;
  final String? md5;
  final String? sha1;
  final String? sha256;

  /// A second SHA-1 identity to check when [sha1] finds no match.
  ///
  /// Only ever set for a `.chd`, whose header carries two distinct hashes: one
  /// that identifies the compressed container itself (surfaced as [sha1]) and
  /// one for its raw, uncompressed payload alone (surfaced here) — see
  /// [ChdHeader.rawSha1]. The raw one can match a plain Redump dump directly,
  /// for the disc formats chdman stores as a flat byte stream.
  final String? altSha1;

  /// The file name of the dump these hashes describe, when a container stands
  /// in for it: `Game (USA).3ds` for `Game (USA).zcci`. `null` for a file that
  /// is the dump itself.
  final String? name;
}

/// Computes ROM digests. Implementations should stream each source once and
/// derive all requested digests in a single pass.
abstract interface class Hasher {
  /// Digests of the dump [file] holds. A compressed image this understands
  /// (`.chd`, a Z3DS `.zcci`, a Dolphin `.rvz`) is identified by the dump
  /// inside it, so the hashes line up with the DAT and [FileHashes.name] says
  /// what that dump is called.
  Future<FileHashes> hashFile(
    File file, {
    bool crc32 = true,
    bool md5 = true,
    bool sha1 = true,
    bool sha256 = false,
  });

  /// Identifies every entry of an archive, keyed by entry name.
  ///
  /// For a `.zip`, by the CRC-32 and size its central directory records,
  /// without decompressing anything; entries [digest] accepts are decompressed
  /// for their MD5 and SHA-1 as well. For an Azahar bundle, every member is
  /// hashed in full, through its Z3DS compression when it has one.
  ///
  /// Empty when [archive] is neither.
  Future<Map<String, FileHashes>> hashArchive(
    File archive, {
    bool Function(FileHashes entry)? digest,
  });

  /// Extensions [hashArchive] reads.
  static const archiveExtensions = {'.zip', ...AzaharBundle.extensions};
}

/// Streams each source once, deriving CRC32/MD5/SHA-1/SHA-256 together.
///
/// Containers that only yield their dump by decompressing all of it — Z3DS,
/// Azahar bundles and, through [dolphinTool], Dolphin's RVZ/WIA/GCZ — are
/// remembered in [cache] when one is given.
final class StreamingHasher implements Hasher {
  const StreamingHasher({this.cache, this.dolphinTool});

  final HashCache? cache;

  /// Reads `.rvz`, `.wia` and `.gcz`; without it they are hashed as plain
  /// files, which matches no DAT.
  final DolphinTool? dolphinTool;

  static const _z3dsExtensions = {'.zcci', '.zcxi', '.zcia', '.z3dsx'};

  @override
  Future<FileHashes> hashFile(
    File file, {
    bool crc32 = true,
    bool md5 = true,
    bool sha1 = true,
    bool sha256 = false,
  }) async {
    final ext = p.extension(file.path).toLowerCase();
    if (ext == '.chd') {
      final fromHeader = await _hashChd(file);
      if (fromHeader != null) return fromHeader;
    }
    if (_z3dsExtensions.contains(ext)) {
      final header = await Z3dsHeader.read(file);
      if (header != null) {
        return _cachedSingle(
          file,
          () => _hashZ3ds(file, header, p.basenameWithoutExtension(file.path)),
        );
      }
    }
    if (DolphinTool.extensions.contains(ext) && dolphinTool != null) {
      final hashes = await _cachedSingle(file, () => _hashDolphin(file));
      if (hashes.sha1 != null) return hashes;
    }

    return _digest(
      file.openRead(),
      crc32: crc32,
      md5: md5,
      sha1: sha1,
      sha256: sha256,
    );
  }

  /// Hashes the image a Z3DS container at [offset] of [file] expands to, by
  /// streaming its zstd frames: nothing is written to disk.
  static Future<FileHashes> _hashZ3ds(
    File file,
    Z3dsHeader header,
    String stem, {
    int offset = 0,
  }) async {
    final hashes = await _digest(
      _z3dsPayload(file, header, offset),
      crc32: true,
      md5: false,
      sha1: true,
      name: '$stem${header.underlyingExtension}',
    );
    if (hashes.size != header.uncompressedSize) {
      throw FileSystemException(
        'Z3DS payload expands to ${hashes.size} bytes, '
        'not the ${header.uncompressedSize} its header declares',
        file.path,
      );
    }
    return hashes;
  }

  /// The decompressed payload of the Z3DS container at [offset].
  ///
  /// Z3DS writes seekable zstd: independent frames followed by a skippable
  /// frame listing their sizes. Decoding frame by frame from that table runs
  /// about twenty times faster than `archive`'s streaming decoder, which stays
  /// as the fallback for a payload without one.
  static Stream<List<int>> _z3dsPayload(
    File file,
    Z3dsHeader header,
    int offset,
  ) async* {
    final start = offset + header.payloadOffset;
    final end = start + header.compressedSize;
    final raf = await file.open();
    try {
      final frames = await _seekTable(raf, start, end);
      if (frames == null) {
        yield* const ZstdCodec(
          verify: false,
        ).decoder.bind(file.openRead(start, end));
        return;
      }
      final decoder = ZstdDecoder();
      await raf.setPosition(start);
      for (final size in frames) {
        yield decoder.decodeBytes(await raf.read(size), verify: false);
      }
    } finally {
      await raf.close();
    }
  }

  /// Compressed sizes of the frames a seekable zstd stream between [start]
  /// and [end] lists in its trailing seek table, or `null` when it has none.
  static Future<List<int>?> _seekTable(
    RandomAccessFile raf,
    int start,
    int end,
  ) async {
    const footerSize = 9, footerMagic = 0x8f92eab1;
    if (end - start < footerSize) return null;
    await raf.setPosition(end - footerSize);
    final footer = ByteData.sublistView(await raf.read(footerSize));
    if (footer.getUint32(5, Endian.little) != footerMagic) return null;
    final count = footer.getUint32(0, Endian.little);
    final entrySize = footer.getUint8(4) & 0x80 != 0 ? 12 : 8;
    final tableStart = end - footerSize - count * entrySize;
    if (tableStart < start) return null;
    await raf.setPosition(tableStart);
    final table = ByteData.sublistView(await raf.read(count * entrySize));
    return [
      for (var i = 0; i < count; i++)
        table.getUint32(i * entrySize, Endian.little),
    ];
  }

  Future<FileHashes> _hashDolphin(File file) async => FileHashes(
    size: await file.length(),
    sha1: await dolphinTool!.sha1(file),
    name: '${p.basenameWithoutExtension(file.path)}.iso',
  );

  /// [compute]'s hashes for [file], from [cache] while the file is unchanged.
  Future<FileHashes> _cachedSingle(
    File file,
    Future<FileHashes> Function() compute,
  ) async {
    final cached = await cache?.lookup(file);
    if (cached != null && cached.length == 1) return cached.values.single;
    final hashes = await compute();
    if (hashes.sha1 != null) await cache?.store(file, {file.path: hashes});
    return hashes;
  }

  /// Every member of an Azahar bundle, a Z3DS one under the name of the image
  /// it expands to.
  Future<Map<String, FileHashes>> _hashBundle(File bundle) async {
    if (await cache?.lookup(bundle) case final cached?) return cached;
    final result = <String, FileHashes>{};
    for (final m in await AzaharBundle.members(bundle)) {
      final name = p.basename(m.name);
      final header = Z3dsHeader.parse(
        await _readRange(bundle, m.offset, Z3dsHeader.size),
      );
      final hashes = header != null
          ? await _hashZ3ds(
              bundle,
              header,
              p.withoutExtension(name),
              offset: m.offset,
            )
          : await _digest(
              bundle.openRead(m.offset, m.offset + m.size),
              crc32: true,
              md5: true,
              sha1: true,
            );
      result[hashes.name ?? name] = hashes;
    }
    await cache?.store(bundle, result);
    return result;
  }

  static Future<Uint8List> _readRange(File file, int offset, int length) async {
    final raf = await file.open();
    try {
      await raf.setPosition(offset);
      return await raf.read(length);
    } finally {
      await raf.close();
    }
  }

  static Future<FileHashes> _digest(
    Stream<List<int>> bytes, {
    required bool crc32,
    required bool md5,
    required bool sha1,
    bool sha256 = false,
    String? name,
  }) async {
    final crc = crc32 ? Crc32() : null;
    final md5d = md5 ? _ChunkedDigest(crypto.md5) : null;
    final sha1d = sha1 ? _ChunkedDigest(crypto.sha1) : null;
    final sha256d = sha256 ? _ChunkedDigest(crypto.sha256) : null;

    var size = 0;
    await for (final chunk in bytes) {
      size += chunk.length;
      crc?.add(chunk);
      md5d?.add(chunk);
      sha1d?.add(chunk);
      sha256d?.add(chunk);
    }

    return FileHashes(
      size: size,
      crc32: crc?.hex,
      md5: md5d?.close(),
      sha1: sha1d?.close(),
      sha256: sha256d?.close(),
      name: name,
    );
  }

  /// Reads a `.chd`'s embedded identity hashes instead of streaming its
  /// (compressed) bytes — see [ChdHeader]. `null` when [file] isn't a CHD this
  /// understands, so the caller falls back to hashing it as a plain file.
  Future<FileHashes?> _hashChd(File file) async {
    final header = await ChdHeader.read(file);
    if (header == null) return null;
    return FileHashes(
      size: await file.length(),
      sha1: header.sha1,
      altSha1: header.rawSha1,
      md5: header.md5,
    );
  }

  @override
  Future<Map<String, FileHashes>> hashArchive(
    File archive, {
    bool Function(FileHashes entry)? digest,
  }) async {
    final ext = p.extension(archive.path).toLowerCase();
    if (AzaharBundle.extensions.contains(ext)) return _hashBundle(archive);
    if (ext != '.zip') return const {};
    final input = InputFileStream(archive.path);
    try {
      final result = <String, FileHashes>{};
      for (final entry in ZipDecoder().decodeStream(input)) {
        if (!entry.isFile) continue;
        final listed = FileHashes(
          size: entry.size,
          crc32: entry.crc32?.toRadixString(16).padLeft(8, '0'),
        );
        if (digest == null || !digest(listed)) {
          result[entry.name] = listed;
          continue;
        }
        final bytes = entry.readBytes();
        result[entry.name] = bytes == null
            ? listed
            : FileHashes(
                size: listed.size,
                crc32: listed.crc32,
                md5: crypto.md5.convert(bytes).toString(),
                sha1: crypto.sha1.convert(bytes).toString(),
              );
        entry.clear();
      }
      return result;
    } finally {
      await input.close();
    }
  }
}

/// Wraps a crypto [crypto.Hash] in a streaming sink and captures the result.
class _ChunkedDigest {
  _ChunkedDigest(crypto.Hash hash) {
    _input = hash.startChunkedConversion(
      ChunkedConversionSink<crypto.Digest>.withCallback(
        (digests) => _result = digests.single,
      ),
    );
  }

  late final ByteConversionSink _input;
  crypto.Digest? _result;

  void add(List<int> chunk) => _input.add(chunk);

  String close() {
    _input.close();
    return _result!.toString();
  }
}

/// Streaming CRC-32 (IEEE 802.3 / zlib polynomial `0xEDB88320`) — the CRC used
/// by DAT files and ZIP central directories. Self-contained so the core has no
/// hard dependency on a third-party CRC implementation.
class Crc32 {
  Crc32();

  static final List<int> _table = _buildTable();
  int _crc = 0xffffffff;

  static List<int> _buildTable() {
    final table = List<int>.filled(256, 0);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? 0xedb88320 ^ (c >> 1) : c >> 1;
      }
      table[n] = c;
    }
    return table;
  }

  void add(List<int> chunk) {
    var c = _crc;
    for (var i = 0; i < chunk.length; i++) {
      c = _table[(c ^ chunk[i]) & 0xff] ^ (c >> 8);
    }
    _crc = c;
  }

  int get value => (_crc ^ 0xffffffff) & 0xffffffff;

  String get hex => value.toRadixString(16).padLeft(8, '0');
}
