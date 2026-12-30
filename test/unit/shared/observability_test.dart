import 'dart:convert';

import 'package:omnydrive/omnydrive.dart';
import 'package:test/test.dart';

import '../../support/captured_output.dart';

void main() {
  group('StructuredLogger', () {
    late CapturedOutput sink;
    setUp(() => sink = CapturedOutput());

    List<Map<String, dynamic>> records() => [
      for (final line in sink.lines) jsonDecode(line) as Map<String, dynamic>,
    ];

    test('writes one JSON object per line', () {
      final before = DateTime.now().toUtc();
      StructuredLogger(sink: sink)
        ..info('first', context: {'drive': 'nas/docs'})
        ..error('second\nline');
      final [first, second] = records();
      expect(first, containsPair('level', 'info'));
      expect(first, containsPair('msg', 'first'));
      expect(first, containsPair('drive', 'nas/docs'));
      expect(DateTime.parse(first['ts'] as String).isBefore(before), isFalse);
      expect(second, containsPair('msg', 'second\nline'));
    });

    test('drops what is below the minimum level', () {
      void logAll(Logger logger) => logger
        ..debug('debug')
        ..info('info')
        ..warn('warn')
        ..error('error');
      for (final (level, expected) in [
        (LogLevel.debug, ['debug', 'info', 'warn', 'error']),
        (LogLevel.warn, ['warn', 'error']),
        (LogLevel.error, ['error']),
      ]) {
        sink = CapturedOutput();
        logAll(StructuredLogger(sink: sink, minLevel: level));
        expect([for (final r in records()) r['msg']], expected);
        expect([for (final r in records()) r['level']], expected);
      }
      sink = CapturedOutput();
      logAll(StructuredLogger(sink: sink));
      expect(records(), hasLength(3), reason: 'info is the default');
    });

    test('a child adds its context and keeps the level and sink', () {
      final parent = StructuredLogger(
        sink: sink,
        minLevel: LogLevel.warn,
        baseContext: {'endpoint': 'nas', 'step': 'none'},
      );
      parent.child({'step': 'sync'})
        ..info('dropped')
        ..warn('kept', context: {'try': 2});
      parent.warn('parent');
      final [child, own] = records();
      expect(child, containsPair('endpoint', 'nas'));
      expect(child, containsPair('step', 'sync'));
      expect(child, containsPair('try', 2));
      expect(own, containsPair('step', 'none'));
      expect(own, isNot(contains('try')));
    });

    test('logs values that JSON has no form for as text', () {
      StructuredLogger(sink: sink).error(
        'failed',
        context: {
          'error': const ProviderException('no route'),
          'took': const Duration(seconds: 1),
          'ratio': double.nan,
          'nested': [DriveId('nas/docs')],
        },
      );
      final record = records().single;
      expect(record['error'], 'ProviderException(provider_error): no route');
      expect(record['took'], '0:00:01.000000');
      expect(record['ratio'], 'NaN');
      expect(record['nested'], ['nas/docs']);
    });
  });

  test('NoopLogger can stand in for any logger', () {
    const Logger logger = NoopLogger();
    logger
      ..log(LogLevel.error, 'x')
      ..debug('x')
      ..info('x')
      ..warn('x')
      ..error('x');
    expect(logger.child({'a': 1}), same(logger));
  });

  group('EventBus', () {
    DriveEvent event(int number) =>
        DriveEvent(DriveEventKind.syncStarted, data: {'number': number});
    List<Object?> numbers(Iterable<DriveEvent> events) => [
      for (final event in events) event.data['number'],
    ];

    test('reaches every listener, and only while they listen', () async {
      final bus = EventBus();
      final first = <DriveEvent>[], second = <DriveEvent>[];
      bus.publish(event(0));
      final subscription = bus.stream.listen(first.add);
      bus.stream.listen(second.add);
      bus.publish(event(1));
      await pumpEventQueue();
      await subscription.cancel();
      bus.publish(event(2));
      await bus.close();
      expect(numbers(first), [1]);
      expect(numbers(second), [1, 2]);
    });

    test('remembers the latest events, oldest first', () {
      final bus = EventBus(historyLimit: 3);
      for (var i = 0; i < 5; i++) {
        bus.publish(event(i));
      }
      expect(numbers(bus.recent), [2, 3, 4]);
      expect(() => bus.recent.clear(), throwsUnsupportedError);

      final byDefault = EventBus();
      for (var i = 0; i < 101; i++) {
        byDefault.publish(event(i));
      }
      expect(byDefault.recent, hasLength(100));
    });

    test('ends its stream when closed, and may still be used', () async {
      final bus = EventBus();
      final done = bus.stream.toList();
      bus.publish(event(1));
      await bus.close();
      expect(numbers(await done), [1]);
      bus.publish(event(2));
      expect(numbers(bus.recent), [1, 2]);
    });

    test('events have a UTC time and a JSON form', () {
      final at = DateTime.utc(2026, 1, 2);
      final event = DriveEvent(
        DriveEventKind.driveMounted,
        at: at,
        data: {'mount': 'm1'},
      );
      expect(event.toJson(), {
        'kind': 'driveMounted',
        'at': '2026-01-02T00:00:00.000Z',
        'data': {'mount': 'm1'},
      });
      expect('$event', 'DriveEvent(driveMounted, {mount: m1})');
      expect(DriveEvent(DriveEventKind.syncStarted).at.isUtc, isTrue);
    });
  });

  group('SyncMetrics', () {
    const metrics = SyncMetrics(
      duration: Duration(milliseconds: 1500),
      filesChanged: 6,
      bytesTransferred: 100,
      bytesOnWire: 40,
      retries: 2,
      transferredPaths: ['a', 'b', 'c'],
      copiedPaths: ['d', 'e'],
      removedPaths: ['f'],
    );

    test('counts the listed paths', () {
      expect(metrics.filesTransferred, 3);
      expect(metrics.filesCopied, 2);
      expect(metrics.filesRemoved, 1);
    });

    test('survives JSON', () {
      final decoded = jsonDecode(jsonEncode(metrics.toJson()));
      expect(
        SyncMetrics.fromJson(decoded as Map<String, dynamic>).toJson(),
        metrics.toJson(),
      );
      expect(metrics.toJson()['durationMs'], 1500);
    });

    test('reads what an older version sent as zeros', () {
      expect(
        SyncMetrics.fromJson(const {}).toJson(),
        const SyncMetrics().toJson(),
      );
    });

    test('copyWith changes just what it is given', () {
      expect(metrics.copyWith().toJson(), metrics.toJson());
      final all = const SyncMetrics().copyWith(
        duration: metrics.duration,
        filesChanged: metrics.filesChanged,
        bytesTransferred: metrics.bytesTransferred,
        bytesOnWire: metrics.bytesOnWire,
        retries: metrics.retries,
        transferredPaths: metrics.transferredPaths,
        copiedPaths: metrics.copiedPaths,
        removedPaths: metrics.removedPaths,
      );
      expect(all.toJson(), metrics.toJson());
    });
  });

  group('ProgressEvent', () {
    ProgressEvent event({int? completed, int? total, int? sent, int? size}) =>
        ProgressEvent(
          phase: ProgressPhase.transferring,
          completed: completed,
          total: total,
          itemBytes: sent,
          itemTotalBytes: size,
        );

    test('knows how much is done, of all files and of one', () {
      for (final (done, total, fraction) in [
        (1, 4, 0.25),
        (0, 4, 0.0),
        (9, 4, 1.0), // more than announced
        (0, 0, null), // an empty file has no progress
        (null, 4, null),
        (1, null, null),
      ]) {
        final reason = '$done of $total';
        final all = event(completed: done, total: total);
        expect(all.fraction, fraction, reason: reason);
        expect(all.itemFraction, isNull, reason: reason);
        final item = event(sent: done, size: total);
        expect(item.itemFraction, fraction, reason: reason);
        expect(item.fraction, isNull, reason: reason);
      }
    });

    test('reaches the callback of its reporter', () {
      final events = <ProgressEvent>[];
      ProgressReporter.toSink(events.add)
        ..phase(ProgressPhase.counting, 'Counting')
        ..report(event(completed: 1, total: 2));
      expect(events.first.message, 'Counting');
      expect(events.first.phase, ProgressPhase.counting);
      expect('${events.last}', 'ProgressEvent(transferring, 1/2, "")');
    });
  });
}
