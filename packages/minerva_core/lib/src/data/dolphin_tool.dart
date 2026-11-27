/// Identifies GameCube and Wii images Dolphin compressed, through DolphinTool.
library;

import 'dart:io';

import 'package:path/path.dart' as p;

/// Dolphin's command-line tool, used to hash `.rvz`, `.wia` and `.gcz` images.
///
/// These containers store the disc in a form that cannot be reversed without
/// re-implementing Dolphin: Wii partitions are kept decrypted and without
/// their hash tree, and padding is regenerated from a seed. Their headers
/// carry hashes of their own structures only, never of the disc. DolphinTool
/// rebuilds the original disc on the fly and hashes it, which yields the
/// Redump SHA-1 without writing the ISO anywhere.
final class DolphinTool {
  const DolphinTool(this.executable);

  final String executable;

  static const extensions = {'.rvz', '.wia', '.gcz'};

  /// The variable naming DolphinTool when it is not on the `PATH`.
  static const environmentVariable = 'MINERVA_DOLPHIN_TOOL';

  /// Finds DolphinTool through [environmentVariable], then the `PATH`.
  static DolphinTool? locate([Map<String, String>? environment]) {
    final env = environment ?? Platform.environment;
    if (env[environmentVariable] case final path?
        when File(path).existsSync()) {
      return DolphinTool(path);
    }
    final names = Platform.isWindows
        ? ['DolphinTool.exe', 'dolphin-tool.exe']
        : ['dolphin-tool', 'DolphinTool'];
    final separator = Platform.isWindows ? ';' : ':';
    for (final dir in (env['PATH'] ?? env['Path'] ?? '').split(separator)) {
      if (dir.isEmpty) continue;
      for (final name in names) {
        final candidate = p.join(dir, name);
        if (File(candidate).existsSync()) return DolphinTool(candidate);
      }
    }
    return null;
  }

  /// SHA-1 of the disc [image] holds, or `null` when DolphinTool cannot read it.
  Future<String?> sha1(File image) async {
    final result = await Process.run(executable, [
      'verify',
      '-i',
      image.path,
      '-a',
      'sha1',
    ]);
    if (result.exitCode != 0) return null;
    return parseDigest(result.stdout as String);
  }

  /// The digest DolphinTool printed: the last line of hexadecimal output.
  static String? parseDigest(String stdout) {
    final lines = stdout.trim().split(RegExp(r'\r?\n'));
    final last = lines.isEmpty ? '' : lines.last.trim().toLowerCase();
    return RegExp(r'^[0-9a-f]{40}$').hasMatch(last) ? last : null;
  }
}
