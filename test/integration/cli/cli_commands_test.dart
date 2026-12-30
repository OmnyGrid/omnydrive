import 'dart:async';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:omnydrive/omnydrive.dart';
import 'package:omnydrive/omnydrive_cli.dart';
import 'package:omnydrive/src/cli/cli.dart'
    show ServeContentCommand, ServeHubCommand;
import 'package:omnydrive/src/cli/endpoint_config.dart';
import 'package:omnyhub/omnyhub.dart' show OmnyHub;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../support/captured_output.dart';
import '../../support/temp_dir.dart';

/// What each command prints and returns. `cli_test.dart` covers what they do to
/// the files.
void main() {
  late TempDir dir;
  late OmnyHub hub;
  late OmnyHub content;
  late String hubUrl;
  late String publisher;
  late String cloner;

  setUp(() async {
    dir = await TempDir.create('omnydrive_cli_commands_');
    addTearDown(dir.cleanup);
    publisher = dir.resolve('publisher');
    cloner = dir.resolve('cloner');
    hub = await HubServer(LocalDriveHub()).serve(address: '127.0.0.1', port: 0);
    addTearDown(hub.stop);
    hubUrl = 'http://127.0.0.1:${hub.port}';
    content = await ContentServer(
      FileDriveRegistry(EndpointConfig.drivesPath(publisher)),
    ).serve(address: '127.0.0.1', port: 0);
    addTearDown(content.stop);
  });

  Future<({int result, CapturedOutput out, CapturedOutput err})> cli(
    String state,
    List<String> args,
  ) => captureOutput(() => runOmnydrive(['--state', state, ...args]));

  Future<({int result, CapturedOutput out, CapturedOutput err})> login(
    String state,
    String id, [
    List<String> more = const [],
  ]) => cli(state, [
    ...['login', '--hub', hubUrl, '--id', id],
    ...['--serve-url', 'http://127.0.0.1:${content.port}', ...more],
  ]);

  /// Publishes `src` with [files] and clones it to `mirror`; returns the mount.
  Future<MountInfo> cloned(
    Map<String, String> files, {
    List<String> cloneFlags = const [],
  }) async {
    await login(publisher, 'alpha');
    await login(cloner, 'beta');
    for (final MapEntry(:key, :value) in files.entries) {
      await dir.writeFile('src/$key', value);
    }
    await cli(publisher, ['publish', dir.resolve('src'), '--name', 'docs']);
    await cli(cloner, [
      ...['clone', 'alpha/docs', dir.resolve('mirror'), ...cloneFlags],
    ]);
    final mounts = FileMountRegistry(EndpointConfig.mountsPath(cloner));
    return (await mounts.findAll()).single;
  }

  group('login', () {
    test('a second time renews the token and keeps everything else', () async {
      expect((await login(publisher, 'alpha')).result, 0);
      final before = (await EndpointConfig.load(publisher))!;

      final again = await cli(publisher, ['login']);
      expect(again.result, 0);
      expect(again.out.lines, ['Re-authenticated as alpha.']);
      final after = (await EndpointConfig.load(publisher))!;
      expect(after.token, isNot(before.token));
      expect(after.secret, before.secret);
      expect(after.hubUrl, before.hubUrl);
      expect(after.identity.toJson(), before.identity.toJson());
      // The hub takes the new token.
      expect((await cli(publisher, ['drives'])).result, 0);
    });

    test('--force enrolls again, as someone else if asked', () async {
      await login(publisher, 'alpha');
      final forced = await login(publisher, 'gamma', ['--force']);
      expect(forced.out.lines, ['Enrolled as gamma with hub $hubUrl.']);
      expect(
        (await EndpointConfig.load(publisher))!.identity.id,
        EndpointId('gamma'),
      );
    });

    test('uses the given secret and name', () async {
      await login(publisher, 'alpha', ['--secret', 's3', '--name', 'My NAS']);
      final config = (await EndpointConfig.load(publisher))!;
      expect(config.secret, 's3');
      expect(config.identity.displayName, 'My NAS');
    });

    test('names the option that is missing', () async {
      final result = await cli(publisher, ['login', '--hub', hubUrl]);
      expect(result.result, 1);
      expect(result.err.text, contains('Missing required option --id'));
    });

    test('exits with 4 once the hub no longer knows the endpoint', () async {
      await login(publisher, 'alpha');
      final config = (await EndpointConfig.load(publisher))!;
      await EndpointConfig(
        hubUrl: config.hubUrl,
        identity: config.identity,
        secret: 'wrong',
      ).save(publisher);
      final result = await cli(publisher, ['login']);
      expect(result.result, 4);
      expect(result.err.text, startsWith('Error [unauthorized]: '));
    });

    test('refuses a hub that is not a web address', () async {
      for (final url in ['hub', 'hub.local:7070', 'ftp://hub', 'http://']) {
        final result = await cli(publisher, [
          ...['login', '--hub', url, '--id', 'a', '--serve-url', 'http://a'],
        ]);
        expect(result.result, 64, reason: url);
        expect(result.err.text, contains('--hub must be a URL'), reason: url);
      }
    });
  });

  group('a hub that cannot be reached', () {
    test('is one line and exit code 1, not a stack trace', () async {
      await login(publisher, 'alpha');
      await hub.stop();
      for (final args in [
        ['drives'],
        ['login'],
        ['clone', 'alpha/docs', dir.resolve('mirror')],
      ]) {
        final result = await cli(publisher, args);
        expect(result.result, 1, reason: '$args');
        expect(result.err.lines, hasLength(1), reason: '$args');
        expect(result.err.text, startsWith('Error: '), reason: '$args');
        expect(result.err.text, contains(hubUrl), reason: '$args');
      }
    });
  });

  group('mounts', () {
    test('says so when there are none', () async {
      expect((await cli(cloner, ['mounts'])).out.lines, ['No mounts.']);
    });

    test('lists each mount, and whether it is in conflict', () async {
      final mount = await cloned({'a.txt': 'base'});
      Future<String> listed() async =>
          (await cli(cloner, ['mounts'])).out.lines.single;
      final path = mount.localPath;
      expect(
        await listed(),
        '${mount.id}  alpha/docs  readWrite  clean  $path',
      );

      await dir.writeFile('src/a.txt', 'theirs');
      await dir.writeFile('mirror/a.txt', 'mine');
      expect((await cli(cloner, ['sync', '${mount.id}'])).result, 6);
      expect(
        await listed(),
        '${mount.id}  alpha/docs  readWrite  conflicted  $path',
      );

      // Settled by taking over the origin's version.
      await dir.writeFile('src/a.txt', 'base');
      expect((await cli(cloner, ['sync', '${mount.id}'])).result, 0);
      expect(await listed(), contains('  clean  '));
    });

    test('shows a read-only mount as such', () async {
      await cloned({'a.txt': 'A'}, cloneFlags: ['--read-only']);
      final listed = (await cli(cloner, ['mounts'])).out.text;
      expect(listed, contains('  readOnly  clean  '));
    });
  });

  group('drives', () {
    test('says so when there are none', () async {
      await login(publisher, 'alpha');
      expect((await cli(publisher, ['drives'])).out.lines, [
        'No drives registered.',
      ]);
    });

    test('lists what everyone published', () async {
      await login(publisher, 'alpha');
      await login(cloner, 'beta');
      await dir.writeFile('src/a.txt', 'A');
      await cli(publisher, [
        ...['publish', dir.resolve('src'), '--name', 'docs', '--read-only'],
      ]);
      expect((await cli(cloner, ['drives'])).out.lines, [
        'alpha/docs  directory  readOnly  '
            'http://127.0.0.1:${content.port}/drives/alpha/docs',
      ]);
    });
  });

  group('sync', () {
    test('reports each file, and lists them again with --verbose', () async {
      final mount = await cloned({'gone.txt': 'old', 'same.txt': 'same'});
      await dir.writeFile('mirror/new.txt', 'brand new');
      await dir.writeFile('mirror/twin.txt', 'same');
      await File(dir.resolve('mirror/gone.txt')).delete();

      final result = await cli(cloner, ['sync', '-v', '${mount.id}']);
      expect(result.result, 0);
      expect(
        result.out.lines,
        containsAll([
          '  transferred  new.txt (9 B)',
          '  copied  twin.txt (4 B)',
          '  removed  gone.txt',
          startsWith('Synced: 3 change(s), now at directoryManifestHash:'),
          '  transferred: 1 file(s)  (9 B raw, 9 B on-wire)',
          '  copied (dedup): 1 file(s)',
          '  removed: 1 file(s)',
        ]),
      );
      expect(result.out.text, endsWith('  removed:\n    gone.txt\n'));
    });

    test('of an unknown mount exits with 3', () async {
      await login(cloner, 'beta');
      final result = await cli(cloner, ['sync', 'mount_none']);
      expect(result.result, 3);
      expect(result.err.text, contains('[mount_not_found]'));
    });
  });

  test('a clone keeps programs executable', () async {
    await dir.writeFile('src/run.sh', 'echo');
    await Process.run('chmod', ['+x', dir.resolve('src/run.sh')]);
    final mount = await cloned({'a.txt': 'A'});
    bool executable(String path) =>
        File(dir.resolve(path)).statSync().mode & 0x49 != 0;
    expect(executable('mirror/run.sh'), isTrue);
    expect(executable('mirror/a.txt'), isFalse);
    // Otherwise the first sync would report it as a change.
    await dir.writeFile('mirror/a.txt', 'B');
    final result = await cli(cloner, ['sync', '${mount.id}']);
    expect(result.out.text, contains('Synced: 1 change(s)'));
  }, testOn: '!windows');

  test('publishes and clones a git repository, and pulls from it', () async {
    if (!await GitCli.isAvailable()) {
      markTestSkipped('git binary not available');
      return;
    }
    const git = GitCli();
    final repository = dir.resolve('repo');
    await git.init(repository);
    await dir.writeFile('repo/a.txt', 'A');
    await git.addAll(repository);
    await git.commit(repository, 'first');
    await login(publisher, 'alpha');
    await login(cloner, 'beta');

    final published = await cli(publisher, [
      ...['publish', repository, '--git', '--name', 'code'],
    ]);
    expect(published.out.lines, ['Published alpha/code (git).']);
    final clone = await cli(cloner, [
      ...['clone', 'alpha/code', dir.resolve('mirror')],
    ]);
    expect(clone.out.text, startsWith('Cloned alpha/code -> '));

    for (final name in ['b.txt', 'c.txt']) {
      await dir.writeFile('repo/$name', name);
      await git.addAll(repository);
      await git.commit(repository, name);
    }
    final mounts = FileMountRegistry(EndpointConfig.mountsPath(cloner));
    final mount = (await mounts.findAll()).single;
    final synced = await cli(cloner, ['sync', '${mount.id}']);
    expect(synced.out.text, contains('Synced: 2 change(s), now at git'));
    expect(File(dir.resolve('mirror/c.txt')).readAsStringSync(), 'c.txt');
  });

  group('credential', () {
    test('stores each kind, hides the secrets, and removes them', () async {
      expect((await cli(cloner, ['credential', 'list'])).out.lines, [
        'No git credentials.',
      ]);
      final added = {
        'pat.example': ['--pat', 'SECRET1'],
        'user.example': ['--username', 'ann', '--password', 'SECRET2'],
        'ssh.example': ['--ssh-key', '/keys/id', '--passphrase', 'SECRET3'],
      };
      for (final MapEntry(:key, :value) in added.entries) {
        final result = await cli(cloner, ['credential', 'add', key, ...value]);
        expect(result.result, 0, reason: key);
        expect(result.out.text, startsWith('Stored '), reason: key);
        expect(result.out.text, isNot(contains('SECRET')), reason: key);
      }
      final listed = (await cli(cloner, ['credential', 'list'])).out;
      expect(listed.lines, hasLength(3));
      expect(listed.text, isNot(contains('SECRET')));
      expect(listed.text, contains('ann'));

      final store = await GitCredentialStore.load(cloner);
      expect((store.get('pat.example') as GitPat).token, 'SECRET1');
      expect((store.get('pat.example') as GitPat).username, 'x-access-token');
      expect((store.get('user.example') as GitUserPass).password, 'SECRET2');
      expect((store.get('ssh.example') as GitSshKey).keyPath, '/keys/id');

      final removed = await cli(cloner, [
        'credential',
        'remove',
        'pat.example',
      ]);
      expect(removed.out.lines, ['Removed credential for pat.example.']);
      expect(
        (await cli(cloner, ['credential', 'list'])).out.text,
        isNot(contains('pat.example')),
      );
    });

    test('says what is wrong', () async {
      for (final (args, message) in [
        (['add'], 'Usage: omnydrive credential add <host>'),
        (['add', 'h', '--username', 'ann'], 'Provide one of: --pat'),
        (['remove'], 'Usage: omnydrive credential remove <host>'),
        (['remove', 'h'], 'No credential stored for h.'),
      ]) {
        final result = await cli(cloner, ['credential', ...args]);
        expect(result.result, 1, reason: '$args');
        expect(result.err.text, contains(message), reason: '$args');
      }
    });
  });

  test('commands without their arguments explain how to use them', () async {
    for (final command in ['publish', 'clone', 'sync']) {
      final result = await cli(cloner, [command]);
      expect(result.result, 1, reason: command);
      expect(result.err.text, contains('Usage: omnydrive $command <'));
    }
  });

  group('serve and serve-content', () {
    test('refuse a port that is none', () async {
      for (final command in ['serve', 'serve-content']) {
        for (final port in ['http', '-1', '65536', '']) {
          final result = await cli(publisher, [command, '--port=$port']);
          expect(result.result, 64, reason: '$command $port');
          expect(result.err.text, contains('--port must be a number'));
        }
      }
    });

    test('an address that cannot be bound is one line, exit 1', () async {
      // Reserved for documentation, so no machine has it.
      final result = await cli(publisher, [
        ...['serve', '--host', '192.0.2.1', '--port', '0'],
      ]);
      expect(result.result, 1);
      expect(result.err.text, startsWith('Error: Failed to bind'));
    });

    /// Runs [create]'s command as `runOmnydrive` does, calls [use] with its URL
    /// and interrupts it. Ctrl-C itself is tested in `cli_test.dart`.
    Future<void> serving(
      Command<int> Function(Stream<Object?> interrupts) create,
      List<String> flags,
      Future<void> Function(String url) use,
    ) async {
      final interrupts = StreamController<void>();
      final command = create(interrupts.stream);
      final runner = CommandRunner<int>('omnydrive', '')
        ..argParser.addOption('state')
        ..addCommand(command);
      final out = CapturedOutput();
      final exitCode = IOOverrides.runZoned(
        () => runner.run([
          ...['--state', publisher, command.name],
          ...['--host', '127.0.0.1', '--port', '0', ...flags],
        ]),
        stdout: () => out,
      );
      final started = await out.waitFor('(Ctrl-C to stop)');
      final url = RegExp(r'http://\S+').stringMatch(started)!;
      await use(url);

      interrupts.add(null);
      expect(await exitCode, 0);
      final refused = HttpContentSource('$url/drives/alpha/docs').manifest();
      await expectLater(refused, throwsA(isA<Exception>()));
    }

    test('serve runs a hub until interrupted', () async {
      await serving(
        (interrupts) => ServeHubCommand(interrupts: interrupts),
        const [],
        (url) async {
          final result = await cli(publisher, [
            ...['login', '--hub', url, '--id', 'alpha'],
            ...['--serve-url', 'http://alpha'],
          ]);
          expect(result.result, 0);
        },
      );
    });

    test(
      'serve-content serves the published drives, up to the limit',
      () async {
        await cloned({'a.txt': 'A'});
        await serving(
          (interrupts) => ServeContentCommand(interrupts: interrupts),
          ['--max-upload-mb', '1'],
          (url) async {
            final drive = HttpContentSource(
              '$url/drives/alpha/docs',
              isWritable: true,
              compression: GzipPolicy.disabled,
            );
            expect(await drive.readBytes('a.txt'), 'A'.codeUnits);
            await drive.writeBytes('fits', List.filled(1024 * 1024, 0));
            await expectLater(
              drive.writeBytes('large', List.filled(1024 * 1024 + 1, 0)),
              throwsA(isA<ProviderException>()),
            );
          },
        );
      },
    );
  });

  test('state is kept in the home directory by default', () async {
    final help = await captureOutput(
      () => runZoned(
        () => runOmnydrive(['--help']),
        zoneSpecification: ZoneSpecification(
          print: (_, _, _, line) => stdout.writeln(line),
        ),
      ),
    );
    final home =
        Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    // Long paths are wrapped in the help, so compare without spaces.
    expect(
      help.out.text.replaceAll(RegExp(r'\s'), ''),
      contains(p.join(home!, '.omnydrive').replaceAll(' ', '')),
    );
  });
}
