import 'dart:async';
import 'dart:io';

/// Collects what is written to it, in place of [stdout] or [stderr].
class CapturedOutput implements Stdout {
  final StringBuffer _written = StringBuffer();
  final List<({String text, Completer<String> seen})> _waiting = [];

  String get text => _written.toString();

  /// The lines written so far, without the empty one after the last line break.
  List<String> get lines => text.trimRight().split('\n');

  /// Completes with everything written once that contains [expected].
  Future<String> waitFor(String expected) {
    if (text.contains(expected)) return Future.value(text);
    final seen = Completer<String>();
    _waiting.add((text: expected, seen: seen));
    return seen.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => throw StateError('No "$expected" in: $text'),
    );
  }

  @override
  bool get hasTerminal => false;

  @override
  void write(Object? object) {
    _written.write(object);
    _waiting.removeWhere((waiting) {
      if (!text.contains(waiting.text)) return false;
      waiting.seen.complete(text);
      return true;
    });
  }

  @override
  void writeln([Object? object = '']) => write('$object\n');

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Runs [body] and returns its result with everything it printed.
Future<({T result, CapturedOutput out, CapturedOutput err})> captureOutput<T>(
  Future<T> Function() body,
) async {
  final out = CapturedOutput();
  final err = CapturedOutput();
  final result = await IOOverrides.runZoned(
    body,
    stdout: () => out,
    stderr: () => err,
  );
  return (result: result, out: out, err: err);
}
