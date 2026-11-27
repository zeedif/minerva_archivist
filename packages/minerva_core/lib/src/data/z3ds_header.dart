/// Reads the header of a Z3DS container, Azahar's zstd-compressed 3DS image.
library;

import 'dart:io';
import 'dart:typed_data';

/// The fixed header of a Z3DS file (`.zcci`, `.zcxi`, `.zcia`, `.z3dsx`).
///
/// A Z3DS file is this 0x20-byte header, an optional metadata block (which
/// tool compressed it, when, at which zstd level, and for Azahar's own output
/// the title and icon), then the original image as seekable zstd frames. No
/// field records a hash of the original, so identifying the dump means
/// decompressing it; the header only says where the payload sits and what it
/// expands to.
///
/// Layout reference: Azahar `src/common/file_derived.h` (`Z3DSFileHeader`),
/// mirrored in rom-converto's `nintendo/ctr/z3ds/models.rs`.
final class Z3dsHeader {
  const Z3dsHeader({
    required this.underlyingMagic,
    required this.payloadOffset,
    required this.compressedSize,
    required this.uncompressedSize,
  });

  /// Magic of the original image: `NCSD` (a cartridge image), `NCCH`, `CIA`
  /// or `3DSX`.
  final String underlyingMagic;

  /// Where the zstd payload starts, relative to the header.
  final int payloadOffset;

  final int compressedSize;
  final int uncompressedSize;

  /// The extension the original image carries in No-Intro's 3DS DATs.
  String get underlyingExtension => switch (underlyingMagic) {
    'NCSD' => '.3ds',
    'NCCH' => '.cxi',
    'CIA' => '.cia',
    '3DSX' => '.3dsx',
    _ => '.bin',
  };

  static const size = 0x20;

  /// Parses the header at [offset] of [file], or `null` when the bytes there
  /// are not a Z3DS version 1 header.
  static Future<Z3dsHeader?> read(File file, {int offset = 0}) async {
    final raf = await file.open();
    try {
      await raf.setPosition(offset);
      return parse(await raf.read(size));
    } finally {
      await raf.close();
    }
  }

  /// Parses [bytes], the first [size] bytes of a Z3DS file.
  static Z3dsHeader? parse(Uint8List bytes) {
    if (bytes.length < size) return null;
    if (String.fromCharCodes(bytes, 0, 4) != 'Z3DS') return null;
    final data = ByteData.sublistView(bytes);
    if (data.getUint8(8) != 1) return null;
    final magic = String.fromCharCodes(
      bytes.sublist(4, 8).where((b) => b != 0),
    );
    return Z3dsHeader(
      underlyingMagic: magic,
      payloadOffset:
          data.getUint16(10, Endian.little) + data.getUint32(12, Endian.little),
      compressedSize: data.getUint64(16, Endian.little),
      uncompressedSize: data.getUint64(24, Endian.little),
    );
  }
}
