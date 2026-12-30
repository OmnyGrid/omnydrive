import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('omnydrive_client.dart does not load the server code of omnyhub', () {
    // Only omnyhub's small gzip library. The whole of omnyhub made a program
    // that uses this library take a second longer to start from source.
    final seen = <String>{};
    final omnyhubLibraries = <String>{};
    void visit(String path) {
      if (!seen.add(path)) return;
      final directives = RegExp(
        r"^(?:import|export)\s+'([^']+)'",
        multiLine: true,
      );
      for (final match in directives.allMatches(
        File(path).readAsStringSync(),
      )) {
        final uri = match.group(1)!;
        if (uri.startsWith('package:omnyhub/')) omnyhubLibraries.add(uri);
        if (uri.contains(':')) continue;
        visit(p.normalize(p.join(p.dirname(path), uri)));
      }
    }

    visit(p.join('lib', 'omnydrive_client.dart'));
    expect(seen, contains(endsWith('http_content_source.dart')));
    expect(omnyhubLibraries, {'package:omnyhub/omnyhub_gzip.dart'});
  });
}
