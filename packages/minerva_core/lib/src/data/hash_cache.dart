/// Remembers the hashes of images that are slow to identify.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'file_scanner.dart';

/// A JSON file of the hashes worked out for compressed images, keyed by path
/// and trusted while the file keeps the size and modification time it had.
///
/// Identifying a `.zcci` or `.rvz` means decompressing all of it, which takes
/// minutes for a large collection; with this the cost is paid once per file.
/// Only those containers are cached: a plain file is hashed as fast as it can
/// be checked.
final class HashCache {
  HashCache(this.file);

  final File file;

  Map<String, Object?>? _files;

  /// The hashes stored for [image], or `null` when there are none or the file
  /// changed since they were taken.
  Future<Map<String, FileHashes>?> lookup(File image) async {
    final files = await _load();
    final entry = files[_key(image)];
    if (entry is! Map<String, Object?>) return null;
    final stat = await image.stat();
    if (entry['size'] != stat.size ||
        entry['modified'] != stat.modified.millisecondsSinceEpoch) {
      return null;
    }
    final entries = entry['entries'];
    if (entries is! Map<String, Object?>) return null;
    return {
      for (final MapEntry(:key, :value) in entries.entries)
        if (value is Map<String, Object?>) key: _hashes(value),
    };
  }

  /// Records [entries] as what [image] holds, and saves the cache.
  Future<void> store(File image, Map<String, FileHashes> entries) async {
    final files = await _load();
    final stat = await image.stat();
    files[_key(image)] = {
      'size': stat.size,
      'modified': stat.modified.millisecondsSinceEpoch,
      'entries': {
        for (final MapEntry(:key, :value) in entries.entries) key: _json(value),
      },
    };
    await file.parent.create(recursive: true);
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      const JsonEncoder.withIndent(' ').convert({'version': 1, 'files': files}),
    );
    await temporary.rename(file.path);
  }

  Future<Map<String, Object?>> _load() async {
    if (_files case final files?) return files;
    var files = <String, Object?>{};
    if (await file.exists()) {
      try {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded case {'files': final Map<String, Object?> stored}) {
          files = stored;
        }
      } on FormatException {
        // A damaged cache is rebuilt, not trusted.
      }
    }
    return _files = files;
  }

  static String _key(File image) =>
      p.canonicalize(image.absolute.path).replaceAll(r'\', '/');

  static Map<String, Object?> _json(FileHashes h) => {
    'name': ?h.name,
    'size': h.size,
    'crc32': ?h.crc32,
    'md5': ?h.md5,
    'sha1': ?h.sha1,
  };

  static FileHashes _hashes(Map<String, Object?> json) => FileHashes(
    name: json['name'] as String?,
    size: json['size'] as int? ?? 0,
    crc32: json['crc32'] as String?,
    md5: json['md5'] as String?,
    sha1: json['sha1'] as String?,
  );
}
