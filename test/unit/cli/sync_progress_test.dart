import 'package:omnydrive/omnydrive.dart';
import 'package:omnydrive/src/cli/sync_progress.dart';
import 'package:test/test.dart';

import '../../support/captured_output.dart';

/// Moves the cursor up [lines] and clears from there, as a redraw does first.
String up(int lines) => '\x1b[${lines}A\x1b[0J';

void main() {
  late CapturedOutput out;
  setUp(() => out = CapturedOutput());

  ProgressEvent item(
    String path,
    ProgressItemState state, {
    ProgressItemKind? kind = ProgressItemKind.transferred,
    int? sent,
    int? wire,
    int? size,
    int completed = 0,
    int total = 1,
    int bytes = 0,
  }) => ProgressEvent(
    phase: ProgressPhase.transferring,
    completed: completed,
    total: total,
    bytes: bytes,
    path: path,
    itemKind: kind,
    itemState: state,
    itemBytes: sent,
    itemTotalBytes: wire,
    itemSize: size,
  );

  group('on a terminal', () {
    late ProgressReporter progress;
    late SyncProgressRenderer renderer;
    setUp(() {
      renderer = SyncProgressRenderer(out: out, live: true);
      progress = renderer.reporter;
    });

    /// What the last redraw left on screen.
    List<String> screen() =>
        out.text.split('\x1b[0J').last.trimRight().split('\n');

    test('draws a bar for each file in flight, and the totals', () {
      progress
        ..report(
          item(
            'a.bin',
            ProgressItemState.started,
            sent: 512,
            wire: 1024,
            size: 2048,
            total: 3,
          ),
        )
        ..report(
          item(
            'b.bin',
            ProgressItemState.started,
            kind: ProgressItemKind.copied,
            sent: 5,
            wire: 10,
            total: 3,
          ),
        )
        ..report(
          item(
            'c.bin',
            ProgressItemState.started,
            completed: 1,
            total: 3,
            bytes: 1536,
          ),
        );
      expect(screen(), [
        '  xfer [##########----------]  50%  a.bin (2.0 KB)',
        // A copy sends nothing, so it has no progress to show.
        '  copy [--------------------]  --%  b.bin',
        '  xfer [--------------------]  --%  c.bin',
        '  1/3 files  •  1.5 KB sent',
      ]);
    });

    test('redraws over what it drew before', () {
      progress
        ..report(item('a', ProgressItemState.started, total: 2))
        ..report(item('b', ProgressItemState.started, total: 2));
      expect(out.text, startsWith('\x1b[0J'), reason: 'nothing to go up over');
      expect(up(2).allMatches(out.text), hasLength(1));

      progress.report(
        item('a', ProgressItemState.completed, completed: 1, total: 2),
      );
      expect(out.text, contains(up(3)));
      expect(screen(), hasLength(2));
      expect(screen().first, endsWith('  b'));
    });

    test('does not redraw for every chunk', () {
      progress.report(item('a', ProgressItemState.started, wire: 1000));
      final once = out.text;
      for (var sent = 1; sent < 100; sent++) {
        progress.report(
          item('a', ProgressItemState.progress, sent: sent, wire: 1000),
        );
      }
      // At most one redraw per 80 ms; this loop takes far less than a second.
      expect(
        'sent'.allMatches(out.text.substring(once.length)).length,
        lessThan(12),
      );
    });

    test('shows 12 bars at most, and how many more there are', () {
      void start(int from, int to) {
        for (var i = from; i < to; i++) {
          progress.report(item('f$i', ProgressItemState.started, total: 15));
        }
      }

      start(0, 12);
      expect(screen(), hasLength(13));
      expect(screen()[11], endsWith('  f11'));
      start(12, 15);
      expect(screen(), hasLength(14));
      expect(screen()[12], '  …and 3 more');
    });

    test('starts from nothing, and fills a bar from empty to full', () {
      progress.report(
        const ProgressEvent(phase: ProgressPhase.done, message: 'Up to date'),
      );
      expect(screen(), ['  0/0 files  •  0 B sent']);
      for (final (sent, size, bar) in [
        (0, 1, '[--------------------]   0%'),
        (1, 1, '[####################] 100%'),
        (3, 1, '[####################] 100%'), // more than announced
        (0, 0, '[--------------------]  --%'), // an empty file
      ]) {
        progress.report(
          item('a', ProgressItemState.started, sent: sent, wire: size),
        );
        expect(screen().first, '  xfer $bar  a', reason: '$sent of $size');
      }
    });

    test('shortens a path only if it is too long', () {
      final fits = 'x' * 44;
      progress.report(item(fits, ProgressItemState.started));
      expect(screen().first, endsWith('  $fits'));
    });

    test('shortens a long path from the left', () {
      final path = '${'folder/' * 10}name.txt';
      progress.report(item(path, ProgressItemState.started));
      final shown = screen().first.split('  ').last;
      expect(shown, hasLength(44));
      expect(shown, startsWith('…'));
      expect(shown, endsWith('/name.txt'));
    });

    test('removes the bars before the report', () {
      progress
        ..report(item('a', ProgressItemState.started))
        ..phase(ProgressPhase.done, 'Synchronized');
      expect(screen(), ['  0/1 files  •  0 B sent']);
      final before = out.text;
      renderer.printReport(
        SyncResult(
          newRef: SyncRef.git('abc'),
          appliedChanges: 1,
          status: SyncStatus.clean,
        ),
      );
      expect(out.text.substring(before.length), startsWith('${up(1)}Synced: '));
    });
  });

  group('without a terminal', () {
    test('prints a line per finished file, without control codes', () {
      final progress = SyncProgressRenderer(out: out, live: false).reporter;
      progress
        ..report(item('a', ProgressItemState.started, size: 10))
        ..report(item('a', ProgressItemState.progress, sent: 5, size: 10))
        ..report(item('a', ProgressItemState.completed, size: 10))
        ..report(
          item(
            'b',
            ProgressItemState.completed,
            kind: ProgressItemKind.copied,
            size: 3 * 1024 * 1024,
          ),
        )
        ..report(
          item(
            'c',
            ProgressItemState.completed,
            kind: ProgressItemKind.removed,
          ),
        )
        ..report(item('d', ProgressItemState.completed, kind: null))
        ..phase(ProgressPhase.done, 'Synchronized');
      expect(out.lines, [
        '  transferred  a (10 B)',
        '  copied  b (3.0 MB)',
        '  removed  c',
        '  transferred  d',
      ]);
    });
  });

  group('the report', () {
    SyncResult result({
      SyncMetrics metrics = const SyncMetrics(),
      String? to,
    }) => SyncResult(
      newRef: SyncRef.git('abc'),
      appliedChanges: 4,
      status: SyncStatus.clean,
      metrics: metrics,
      publishedBranch: to,
    );

    test('names the branch and the time', () {
      SyncProgressRenderer(out: out, live: false).printReport(
        result(
          to: 'omnydrive/update-1',
          metrics: const SyncMetrics(duration: Duration(milliseconds: 2340)),
        ),
      );
      expect(out.lines, [
        'Synced: 4 change(s), now at gitCommitSha:abc '
            '(branch omnydrive/update-1)  (2.3s).',
      ]);
    });

    const metrics = SyncMetrics(
      bytesTransferred: 1024,
      bytesOnWire: 1023,
      transferredPaths: ['a'],
      copiedPaths: ['b'],
      removedPaths: ['c'],
    );

    test('lists the paths only if asked', () {
      SyncProgressRenderer(
        out: out,
        live: false,
      ).printReport(result(metrics: metrics));
      final summary = [
        startsWith('Synced: '),
        '  transferred: 1 file(s)  (1.0 KB raw, 1023 B on-wire)',
        '  copied (dedup): 1 file(s)',
        '  removed: 1 file(s)',
      ];
      expect(out.lines, summary);

      out = CapturedOutput();
      SyncProgressRenderer(
        out: out,
        live: false,
        verbose: true,
      ).printReport(result(metrics: metrics));
      expect(out.lines, [
        ...summary,
        ...['  transferred:', '    a', '  copied:', '    b'],
        ...['  removed:', '    c'],
      ]);
    });

    test('gives sizes in the unit that fits', () {
      const tib = 1024 * 1024 * 1024 * 1024;
      for (final (bytes, text) in [
        (0, '0 B'),
        (1023, '1023 B'),
        (1024, '1.0 KB'),
        (100 * 1024 * 1024, '100.0 MB'),
        (5 * tib ~/ 1024, '5.0 GB'),
        (2 * tib, '2.0 TB'),
        (3000 * tib, '3000.0 TB'),
      ]) {
        out = CapturedOutput();
        SyncProgressRenderer(out: out, live: false).printReport(
          result(
            metrics: SyncMetrics(
              bytesTransferred: bytes,
              transferredPaths: const ['a'],
            ),
          ),
        );
        expect(out.text, contains('($text raw, '));
      }
    });
  });
}
