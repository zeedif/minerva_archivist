/// Lists the members of an Azahar bundle (`.bcci`, `.bcia`, `.bcxi`).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// One file stored in a bundle, located by byte range so it can be streamed
/// straight from the bundle.
typedef BundleMember = ({String name, int offset, int size});

/// An Azahar bundle is a plain, uncompressed tar holding one bootable image
/// (`.cci`/`.3ds`, `.cxi`, or their Z3DS forms) plus the CIAs of its updates
/// and DLC. Only the headers are read here; members are hashed in place.
///
/// Format: Azahar PR #2369, as implemented by rom-converto's `ctr bundle`.
abstract final class AzaharBundle {
  static const extensions = {'.bcci', '.bcia', '.bcxi'};

  /// Every regular file in [file]. Understands ustar names and the GNU (`L`)
  /// and PAX (`x`) long-name records.
  static Future<List<BundleMember>> members(File file) async {
    final raf = await file.open();
    try {
      final length = await raf.length();
      final members = <BundleMember>[];
      var position = 0;
      String? longName;
      while (position + 512 <= length) {
        await raf.setPosition(position);
        final header = await raf.read(512);
        if (header.every((b) => b == 0)) break;
        final size = _octal(header, 124, 12);
        final type = header[156];
        final data = position + 512;
        if (type == 0x4c /* L */ || type == 0x78 /* x */ ) {
          await raf.setPosition(data);
          final body = await raf.read(size);
          longName = type == 0x4c
              ? _cString(body, 0, body.length)
              : _paxPath(body) ?? longName;
        } else {
          if (type == 0 || type == 0x30 /* '0' */ ) {
            members.add((
              name: longName ?? _ustarName(header),
              offset: data,
              size: size,
            ));
          }
          longName = null;
        }
        position = data + ((size + 511) & ~511);
      }
      return members;
    } finally {
      await raf.close();
    }
  }

  static String _ustarName(Uint8List h) {
    final name = _cString(h, 0, 100);
    final isUstar = String.fromCharCodes(h, 257, 262) == 'ustar';
    final prefix = isUstar ? _cString(h, 345, 155) : '';
    return prefix.isEmpty ? name : '$prefix/$name';
  }

  static String _cString(Uint8List b, int start, int length) {
    var end = start;
    while (end < start + length && end < b.length && b[end] != 0) {
      end++;
    }
    return utf8.decode(b.sublist(start, end), allowMalformed: true);
  }

  static int _octal(Uint8List b, int start, int length) {
    final text = _cString(b, start, length).trim();
    return text.isEmpty ? 0 : int.parse(text, radix: 8);
  }

  /// The `path` record of a PAX extended header (`"<len> path=<value>\n"`).
  static String? _paxPath(Uint8List body) {
    for (final line in utf8.decode(body, allowMalformed: true).split('\n')) {
      final record = line.substring(line.indexOf(' ') + 1);
      if (record.startsWith('path=')) return record.substring(5);
    }
    return null;
  }
}
