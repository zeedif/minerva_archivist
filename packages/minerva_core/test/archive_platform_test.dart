import 'package:minerva_core/minerva_core.dart';
import 'package:test/test.dart';

void main() {
  test('GameCube and Wii resolve to the RVZ folders MiNERVA publishes', () {
    expect(
      archivePlatform('Redump', 'Nintendo - GameCube'),
      'Nintendo - GameCube - NKit RVZ [zstd-19-128k]',
    );
    expect(
      archivePlatform('Redump', 'Nintendo - Wii'),
      'Nintendo - Wii - NKit RVZ [zstd-19-128k]',
    );
    expect(
      archivePlatform('Redump', 'Sony - PlayStation'),
      'Sony - PlayStation',
    );
    expect(archivePlatform('No-Intro', 'Nintendo - Wii'), 'Nintendo - Wii');
  });
}
