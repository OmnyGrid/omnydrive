import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';
import 'package:omnydrive/omnydrive.dart';
import 'package:omnyhub/omnyhub.dart'
    show HttpTransport, HubResponse, OmnyHub, RouterService;
import 'package:test/test.dart';

import '../../support/temp_dir.dart';

/// What the content server and [HttpContentSource] do with gzip data that is
/// invalid, cut off, too large, or not wanted.
void main() {
  const maxUploadBytes = 100000;
  final text = 'line of text\n' * 1000;

  late TempDir origin;
  late OmnyHub server;
  late String base;
  // Sends and receives bodies exactly as they are on the wire.
  late http.Client raw;

  setUp(() async {
    origin = await TempDir.create();
    final drives = InMemoryDriveRegistry();
    final hub = LocalDriveHub();
    final endpoint = LocalDriveEndpoint(
      identity: EndpointIdentity(
        id: EndpointId('alpha'),
        displayName: 'alpha',
        baseUrl: 'http://alpha.invalid',
        capabilities: CapabilitySet([Capability.read, Capability.write]),
        registeredAt: DateTime.utc(2026),
      ),
      hub: hub,
      published: drives,
      providers: ProviderRegistry.local(endpoint: EndpointId('alpha')),
    );
    await hub.enroll(identity: endpoint.identity);
    await endpoint.publishDirectory(path: origin.path, name: 'docs');
    server = await ContentServer(
      drives,
      maxUploadBytes: maxUploadBytes,
    ).serve(address: '127.0.0.1');
    base = 'http://127.0.0.1:${server.port}/drives/alpha/docs';
    raw = IOClient(HttpClient()..autoUncompress = false);
  });

  tearDown(() async {
    raw.close();
    await server.stop();
    await origin.cleanup();
  });

  Future<http.Response> get(String path, String accept) =>
      raw.get(Uri.parse('$base/$path'), headers: {'accept-encoding': accept});

  Future<http.Response> put(
    String name,
    List<int> body, {
    String? encoding = 'gzip',
  }) => raw.put(
    Uri.parse('$base/files/$name'),
    headers: {'content-encoding': ?encoding},
    body: body,
  );

  /// A gzip file, of random data so that it does not shrink any further.
  Uint8List archive() {
    final random = Random(1);
    return Uint8List.fromList(
      gzip.encode(List.generate(5000, (_) => random.nextInt(256))),
    );
  }

  group('responses', () {
    setUp(() async {
      await origin.writeFile('a.txt', text);
      // Enough entries for the manifest to be worth compressing.
      for (var i = 0; i < 20; i++) {
        await origin.writeFile('many/$i.txt', '$i');
      }
    });

    for (final (path, content) in [
      ('files/a.txt', 'line of text'),
      ('manifest', 'many/0.txt'),
    ]) {
      test('$path: a client that refuses gzip gets plain data', () async {
        final response = await get(path, 'gzip;q=0, identity');
        expect(response.headers, isNot(contains('content-encoding')));
        expect(response.headers['vary'], 'Accept-Encoding');
        expect(utf8.decode(response.bodyBytes), contains(content));
      });

      test('$path: a cache learns that the answer varies', () async {
        final response = await get(path, 'gzip');
        expect(response.headers['content-encoding'], 'gzip');
        expect(response.headers['vary'], 'Accept-Encoding');
        // Gateways on omnyhub before 1.11.0 can not cope with one here.
        expect(response.headers, isNot(contains('content-length')));
        expect(utf8.decode(gzip.decode(response.bodyBytes)), contains(content));
      });
    }

    test(
      'a gzip file with another name arrives intact in any client',
      () async {
        final data = archive();
        await File(origin.resolve('backup.dat')).writeAsBytes(data);
        final plainClient = http.Client();
        addTearDown(plainClient.close);
        for (final (name, client) in [
          ('default', null),
          ('plain http.Client()', plainClient),
        ]) {
          final source = HttpContentSource(base, client: client);
          expect(await source.readBytes('backup.dat'), data, reason: name);
        }
      },
    );
  });

  group('uploads', () {
    void expectNothingStored(String name) =>
        expect(File(origin.resolve(name)).existsSync(), isFalse);

    String errorCode(http.Response response) =>
        ((jsonDecode(response.body) as Map)['error'] as Map)['code'] as String;

    test('valid ones are stored, compressed or not', () async {
      final data = utf8.encode(text);
      expect((await put('a.txt', gzip.encode(data))).statusCode, 204);
      expect((await put('b.txt', data, encoding: null)).statusCode, 204);
      expect(await File(origin.resolve('a.txt')).readAsString(), text);
      expect(await File(origin.resolve('b.txt')).readAsString(), text);
    });

    test('a gzip file stays what it is', () async {
      final data = archive();
      final source = HttpContentSource(base, isWritable: true);
      await source.writeBytes('backup.dat', data);
      await source.writeBytes('backup.tar.gz', data);
      for (final name in ['backup.dat', 'backup.tar.gz']) {
        expect(await File(origin.resolve(name)).readAsBytes(), data);
      }
    });

    test('a cut-off one is refused and does not touch the file', () async {
      await origin.writeFile('cut.txt', 'previous');
      final whole = gzip.encode(utf8.encode(text));
      final response = await put(
        'cut.txt',
        whole.sublist(0, whole.length ~/ 2),
      );
      expect(response.statusCode, 400);
      expect(errorCode(response), 'validation_error');
      expect(await File(origin.resolve('cut.txt')).readAsString(), 'previous');
    });

    test('invalid data and unknown encodings are refused', () async {
      expect((await put('x.txt', [1, 2, 3, 4])).statusCode, 400);
      expectNothingStored('x.txt');
      // This used to be stored as it came, still compressed.
      final response = await put('y.txt', [1, 2, 3, 4], encoding: 'br');
      expect(response.statusCode, 415);
      expectNothingStored('y.txt');
    });

    test('what is labelled gzip must be exactly one gzip stream', () async {
      final data = utf8.encode(text);
      final whole = gzip.encode(data);
      final changed = [...whole]..[whole.length ~/ 2] ^= 0xff;
      for (final (name, body) in [
        ('plain', data),
        ('zlib', zlib.encode(data)),
        ('empty', <int>[]),
        ('joined', [...whole, ...whole]),
        ('changed', changed),
        ('without-its-last-byte', whole.sublist(0, whole.length - 1)),
      ]) {
        final response = await put('$name.txt', body);
        expect(response.statusCode, 400, reason: name);
        expect(errorCode(response), 'validation_error', reason: name);
        expectNothingStored('$name.txt');
      }
    });

    test('an empty file can be uploaded, compressed or not', () async {
      expect((await put('a.txt', const [], encoding: null)).statusCode, 204);
      expect((await put('b.txt', gzip.encode(const []))).statusCode, 204);
      for (final name in ['a.txt', 'b.txt']) {
        expect(File(origin.resolve(name)).lengthSync(), 0, reason: name);
      }
    });

    test('a refused one does not harm the uploads next to it', () async {
      final good = gzip.encode(utf8.encode(text));
      final above = gzip.encode(Uint8List(maxUploadBytes + 1));
      final statuses = await Future.wait([
        for (var i = 0; i < 12; i++)
          put(
            'file$i.txt',
            i.isEven ? good : above,
          ).then((response) => response.statusCode),
      ]);
      expect(statuses, [for (var i = 0; i < 12; i++) i.isEven ? 204 : 413]);
      for (var i = 0; i < 12; i += 2) {
        expect(await File(origin.resolve('file$i.txt')).readAsString(), text);
      }
    });

    test('the default limit is 1 GiB', () {
      final standard = ContentServer(InMemoryDriveRegistry());
      expect(standard.maxUploadBytes, 1073741824);
    });

    test('the limit holds for what is sent and what it unpacks to', () async {
      final atLimit = Uint8List(maxUploadBytes);
      final above = Uint8List(maxUploadBytes + 1);
      expect((await put('ok.bin', gzip.encode(atLimit))).statusCode, 204);
      expect((await put('ok2.bin', atLimit, encoding: null)).statusCode, 204);
      for (final (body, encoding) in [
        (above, null),
        (gzip.encode(above), 'gzip'),
      ]) {
        final response = await put('big.bin', body, encoding: encoding);
        expect(response.statusCode, 413);
        expect(errorCode(response), 'payload_too_large');
        expectNothingStored('big.bin');
      }
    });

    test('the client reports a refusal, with and without progress', () async {
      final source = HttpContentSource(base, isWritable: true);
      final data = Uint8List(maxUploadBytes * 20);
      for (final name in ['big.txt', 'big.zip']) {
        for (final onProgress in [null, (int sent, int total) {}]) {
          await expectLater(
            source.writeBytes(name, data, onProgress: onProgress),
            throwsA(
              isA<ProviderException>().having(
                (e) => e.message,
                'message',
                contains('$maxUploadBytes bytes'),
              ),
            ),
            reason: '$name, progress: ${onProgress != null}',
          );
        }
        expectNothingStored(name);
      }
    });
  });

  group('downloads from another server', () {
    /// Serves [body], labelled gzip, as the file `a.dat` and as the manifest.
    Future<HttpContentSource> sourceServing(List<int> body) async {
      final other = OmnyHub(
        transports: [HttpTransport.http(address: '127.0.0.1', port: 0)],
      );
      Future<HubResponse> answer(_, _) async =>
          HubResponse.bytes(body, headers: {'content-encoding': 'gzip'});
      await other.registerService(
        RouterService(name: 'other')
          ..get('/files/a.dat', answer)
          ..get('/manifest', answer),
      );
      await other.start();
      addTearDown(other.stop);
      return HttpContentSource('http://127.0.0.1:${other.port}');
    }

    test('damaged data is an error, not a shorter file', () async {
      final whole = gzip.encode(utf8.encode(text));
      for (final (name, body) in [
        ('cut off', whole.sublist(0, whole.length ~/ 2)),
        ('changed', [...whole]..[whole.length ~/ 2] ^= 0xff),
      ]) {
        final source = await sourceServing(body);
        for (final read in [
          () => source.readBytes('a.dat'),
          () => source.manifest(),
        ]) {
          await expectLater(
            read(),
            throwsA(
              isA<ProviderException>().having(
                (e) => e.message,
                'message',
                contains(source.base),
              ),
            ),
            reason: name,
          );
        }
      }
    });

    test('a gzip file from a 1.12.4 server arrives intact', () async {
      // That version compressed it once more to send it.
      final data = archive();
      final source = await sourceServing(gzip.encode(data));
      expect(await source.readBytes('a.dat'), data);
    });
  });

  test('takes the policy of omnyhub as well as its own', () async {
    await origin.writeFile('a.txt', text);
    for (final policy in [GzipPolicy.disabled, ContentCompression.disabled]) {
      final source = HttpContentSource(base, compression: policy);
      expect(utf8.decode(await source.readBytes('a.txt')), text);
    }
  });
}
