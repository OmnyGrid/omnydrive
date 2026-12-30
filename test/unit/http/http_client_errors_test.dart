import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:omnydrive/omnydrive.dart';
import 'package:test/test.dart';

/// How the HTTP clients report what a server answers. Servers of other versions
/// and proxies in between answer in ways that ours would not.
void main() {
  String envelope(String code, String message) => jsonEncode({
    'success': false,
    'error': {'code': code, 'message': message},
  });

  group('throwApiError', () {
    DomainException error(int status, String body) {
      try {
        throwApiError(status, body);
      } on DomainException catch (e) {
        return e;
      }
    }

    test('each status becomes its own kind of exception', () {
      for (final (status, type) in <(int, TypeMatcher<DomainException>)>[
        (400, isA<ValidationException>()),
        (401, isA<UnauthorizedException>()),
        (403, isA<AccessDeniedException>()),
        (404, isA<NotFoundException>()),
        (409, isA<ConflictException>()),
        (413, isA<ProviderException>()),
        (423, isA<LockHeldException>()),
        (500, isA<ProviderException>()),
        (502, isA<ProviderException>()),
      ]) {
        final thrown = error(status, envelope('x', 'why'));
        expect(thrown, type, reason: '$status');
        expect(thrown.message, 'why', reason: '$status');
      }
    });

    test('keeps the code where the kind has several', () {
      expect(
        error(403, envelope(ErrorCodes.readOnlyViolation, '')).code,
        ErrorCodes.readOnlyViolation,
      );
      expect(
        error(404, envelope(ErrorCodes.driveNotFound, '')).code,
        ErrorCodes.driveNotFound,
      );
      expect(error(409, envelope('taken', '')).code, 'taken');
    });

    test('copes with a body that is not the usual one', () {
      for (final (body, message) in [
        ('', 'Request failed (404)'),
        ('<h1>Not here</h1>', '<h1>Not here</h1>'),
        ('[1]', '[1]'),
        ('{"error": "text"}', '{"error": "text"}'),
        ('{"error": {}}', 'Request failed'),
        ('{"error": {"code": 7}}', '{"error": {"code": 7}}'),
      ]) {
        final thrown = error(404, body);
        expect(thrown, isA<NotFoundException>(), reason: body);
        expect(thrown.message, message, reason: body);
        expect(thrown.code, ErrorCodes.internalError, reason: body);
      }
    });
  });

  group('HttpContentSource', () {
    /// A writable source whose server gives [answer] to everything.
    HttpContentSource source(http.Response Function(http.Request) answer) =>
        HttpContentSource(
          'http://nas/drives/nas/docs/',
          isWritable: true,
          client: MockClient((request) async => answer(request)),
        );

    test('every request reports a refusal', () async {
      final refusing = source(
        (_) => http.Response(envelope('access_denied', 'no'), 403),
      );
      final hash = ContentHash(hex: 'ab');
      for (final (name, request) in <(String, Future<Object?> Function())>[
        ('manifest', refusing.manifest),
        ('read', () => refusing.readBytes('a')),
        ('write', () => refusing.writeBytes('a', [1])),
        (
          'write with progress',
          () => refusing.writeBytes('a', [1], onProgress: (_, _) {}),
        ),
        ('delete', () => refusing.delete('a')),
        ('copy', () => refusing.copy('a', 'b', hash)),
      ]) {
        await expectLater(
          request(),
          throwsA(isA<AccessDeniedException>()),
          reason: name,
        );
      }
    });

    test('a read-only source refuses writes without asking', () async {
      final readOnly = HttpContentSource(
        'http://nas/drives/nas/docs',
        client: MockClient((_) async => fail('Sent a request')),
      );
      final denied = throwsA(isA<AccessDeniedException>());
      await expectLater(readOnly.writeBytes('a', [1]), denied);
      await expectLater(readOnly.delete('a'), denied);
      await expectLater(
        readOnly.copy('a', 'b', ContentHash(hex: 'ab')),
        denied,
      );
      expect(await readOnly.supportsCopy(), isFalse);
    });

    test('deleting what is already gone is fine', () async {
      await source((_) => http.Response('', 404)).delete('a');
    });

    test('a copy the server could not make is not an error', () async {
      final hash = ContentHash(hex: 'ab');
      final outdated = source((_) => http.Response('', 409));
      expect(await outdated.copy('a', 'b', hash), isFalse);

      late Object? sent;
      final copying = source((request) {
        sent = jsonDecode(request.body);
        return http.Response('', 204);
      });
      expect(await copying.copy('a', 'b', hash, executable: true), isTrue);
      expect(sent, {
        ...{'from': 'a', 'to': 'b', 'hash': 'sha256:ab'},
        'executable': true,
      });
    });

    test('asks once whether the server can copy, and doubts it', () async {
      String version(Object? capabilities) => jsonEncode({
        'success': true,
        'data': {'capabilities': capabilities},
      });
      for (final (body, status, expected) in [
        (version(['server-side-copy']), 200, true),
        (version(['server-side-copy']), 500, false),
        (version(['other']), 200, false),
        (version('server-side-copy'), 200, false),
        ('{}', 200, false),
        ('not json', 200, false),
      ]) {
        final asked = <Uri>[];
        final probed = source((request) {
          asked.add(request.url);
          return http.Response(body, status);
        });
        expect(await probed.supportsCopy(), expected, reason: '$status $body');
        await probed.supportsCopy();
        expect(asked, [Uri.parse('http://nas/version')]);
      }
      final unreachable = source((_) => throw http.ClientException('gone'));
      expect(await unreachable.supportsCopy(), isFalse);
    });

    test('names with special characters arrive as they are', () async {
      late Uri asked;
      final reading = source((request) {
        asked = request.url;
        return http.Response('', 200);
      });
      await reading.readBytes('a b/50%?#é.txt');
      expect(asked.pathSegments, [
        ...['drives', 'nas', 'docs', 'files', 'a b', '50%?#é.txt'],
      ]);
      expect(asked.hasQuery || asked.hasFragment, isFalse);
    });
  });

  test('HttpDriveHub.registerEndpoint returns the identity it got', () async {
    final identity = EndpointIdentity(
      id: EndpointId('nas'),
      displayName: 'NAS',
      baseUrl: 'http://nas',
      capabilities: CapabilitySet([Capability.read]),
      registeredAt: DateTime.utc(2026),
    );
    final hub = HttpDriveHub(
      'http://hub/',
      token: AuthToken('t'),
      client: MockClient((request) async {
        expect(request.url, Uri.parse('http://hub/endpoints'));
        final sent = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'success': true,
            'data': {'identity': sent['identity'], 'secret': 's'},
          }),
          201,
        );
      }),
    );
    final registered = await hub.registerEndpoint(identity);
    expect(registered.toJson(), identity.toJson());
    expect(hub.token, AuthToken('t'));
  });

  test('OmnyClient has a token once it has logged in', () async {
    final client = OmnyClient(
      'http://hub',
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'success': true,
            'data': {'token': 'issued'},
          }),
          200,
        ),
      ),
    );
    expect(client.token, isNull);
    await client.login(endpointId: EndpointId('nas'), secret: 's');
    expect(client.token, AuthToken('issued'));
  });
}
