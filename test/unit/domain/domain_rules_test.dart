import 'dart:convert';

import 'package:omnydrive/omnydrive.dart';
import 'package:test/test.dart';

/// Rules that hold for many small domain types at once: equality, texts, and
/// what they do with JSON.
void main() {
  final invalid = throwsA(isA<ValidationException>());

  /// [json] as the other side receives it.
  Map<String, dynamic> sent(Map<String, dynamic> json) =>
      jsonDecode(jsonEncode(json)) as Map<String, dynamic>;

  group('value objects', () {
    // Of each type: how to make one, and others that must differ from it.
    final types = <String, (Object Function(), List<Object>)>{
      'DriveId': (() => DriveId('nas/a'), [DriveId('nas/b'), DriveId('pc/a')]),
      'EndpointId': (() => EndpointId('a'), [EndpointId('b')]),
      'HubId': (() => HubId('a'), [HubId('b')]),
      'MountId': (() => MountId('a'), [MountId('b')]),
      'AuthToken': (() => AuthToken('a'), [AuthToken('b')]),
      'LocalPath': (() => LocalPath('/a'), [LocalPath('/b')]),
      'BranchName': (() => BranchName('a'), [BranchName('b')]),
      'OriginUri': (() => OriginUri('/a'), [OriginUri('/b')]),
      'SyncRef': (
        () => SyncRef.git('a'),
        [SyncRef.git('b'), SyncRef.directory('a')],
      ),
      'ContentHash': (
        () => ContentHash(hex: 'aa'),
        [ContentHash(hex: 'ab'), ContentHash(algorithm: 'md5', hex: 'aa')],
      ),
      'CapabilitySet': (
        () => CapabilitySet([Capability.read, Capability.write]),
        [
          CapabilitySet.empty,
          CapabilitySet([Capability.read]),
          CapabilitySet([Capability.read, Capability.push]),
        ],
      ),
      'DriveCapabilities': (
        () => DriveCapabilities.forProvider(
          ProviderType.git,
          AccessMode.readWrite,
        ),
        [DriveCapabilities.forProvider(ProviderType.git, AccessMode.readOnly)],
      ),
      'FileManifestEntry': (
        () => FileManifestEntry(
          path: 'a',
          size: 1,
          hash: ContentHash(hex: 'aa'),
        ),
        [
          for (final (path, size, hex) in [
            ('b', 1, 'aa'),
            ('a', 2, 'aa'),
            ('a', 1, 'ab'),
          ])
            FileManifestEntry(
              path: path,
              size: size,
              hash: ContentHash(hex: hex),
            ),
        ],
      ),
    };

    for (final MapEntry(key: type, value: (create, others)) in types.entries) {
      test('$type is equal by value, also in sets', () {
        expect(create(), create());
        expect({create(), create()}, hasLength(1));
        for (final other in others) {
          expect(create(), isNot(other));
          expect({create(), other}, hasLength(2));
        }
        expect(create(), isNot('a'));
      });
    }

    test('print as their value, but not a token', () {
      for (final (object, text) in <(Object, String)>[
        (DriveId('nas/a'), 'nas/a'),
        (EndpointId('nas'), 'nas'),
        (HubId('hub'), 'hub'),
        (MountId('m'), 'm'),
        (LocalPath('/a'), '/a'),
        (BranchName('main'), 'main'),
        (OriginUri('/a'), '/a'),
        (SyncRef.git('a'), 'gitCommitSha:a'),
        (ContentHash(hex: 'AA'), 'sha256:aa'),
        (
          CapabilitySet([Capability.write, Capability.read]),
          'CapabilitySet(read, write)',
        ),
        (
          PathFilter(include: ['a'], exclude: ['b']),
          'PathFilter(include: [a], exclude: [b])',
        ),
        (AuthToken('secret'), 'AuthToken(***)'),
      ]) {
        expect('$object', text);
      }
    });

    test('refuse to be empty', () {
      for (final create in <Object Function(String)>[
        DriveId.new,
        EndpointId.new,
        HubId.new,
        MountId.new,
        AuthToken.new,
        LocalPath.new,
        BranchName.new,
        OriginUri.new,
        SyncRef.git,
      ]) {
        expect(() => create(''), invalid);
        expect(() => create('  '), invalid);
      }
    });

    test('DriveId needs a name with a letter or digit', () {
      final endpoint = EndpointId('nas');
      expect(DriveId.scoped(endpoint: endpoint, name: ' Ü 2 ').value, 'nas/2');
      expect(() => DriveId.scoped(endpoint: endpoint, name: '!?'), invalid);
    });

    test('LocalPath joins and has a last part', () {
      final path = LocalPath('/work/').join('a', '..', 'b.txt');
      expect(path, LocalPath('/work/b.txt'));
      expect(path.basename, 'b.txt');
    });

    test('ContentHash needs an algorithm and digits', () {
      for (final text in ['abcd', ':abcd', 'sha256:', 'sha256:xyz']) {
        expect(() => ContentHash.parse(text), invalid, reason: text);
      }
    });

    test('BranchName refuses what git does', () {
      expect(BranchName.main.isProtected(), isTrue);
      for (final name in ['/a', 'a/', 'a..b', 'a.lock', 'a:b', 'a b', 'a*']) {
        expect(() => BranchName(name), invalid, reason: name);
      }
    });

    test('OriginUri tells where it is and whether it is git', () {
      for (final (uri, scheme, host, remote, git) in [
        ('/data', OriginUriScheme.dir, null, false, false),
        ('file:///data', OriginUriScheme.file, null, false, false),
        ('http://h/x', OriginUriScheme.http, 'h', true, false),
        ('http://h:80/x.git', OriginUriScheme.http, 'h', true, true),
        ('https://h/x.git', OriginUriScheme.https, 'h', true, true),
        ('git://h/x', OriginUriScheme.git, 'h', true, true),
        ('ssh://git@h/x', OriginUriScheme.ssh, 'h', true, true),
        ('git@h:o/x.git', OriginUriScheme.ssh, 'h', true, true),
      ]) {
        final origin = OriginUri(uri);
        expect(origin.scheme, scheme, reason: uri);
        expect(origin.host, host, reason: uri);
        expect(origin.isRemote, remote, reason: uri);
        expect(origin.isGitUrl, git, reason: uri);
      }
    });
  });

  test('unknown names from another version are refused, not guessed', () {
    for (final parse in <Object Function(String)>[
      AccessMode.fromWire,
      Capability.fromWire,
      ConflictKind.fromWire,
      MountType.fromWire,
      ProviderType.fromWire,
      RefKind.fromWire,
      SyncStatus.fromWire,
    ]) {
      expect(() => parse('fromTheFuture'), invalid);
    }
  });

  group('entities', () {
    final now = DateTime.utc(2026);
    final drive = Drive(
      id: DriveId('nas/docs'),
      name: 'docs',
      provider: ProviderType.directory,
      originEndpoint: EndpointId('nas'),
      originUri: OriginUri('/data'),
      accessMode: AccessMode.readWrite,
      capabilities: DriveCapabilities.forProvider(
        ProviderType.directory,
        AccessMode.readWrite,
      ),
      filter: PathFilter(exclude: ['*.tmp']),
      createdAt: now,
    );

    test('Drive.copyWith changes just what it is given', () {
      expect(drive.copyWith().toJson(), drive.toJson());
      final readOnly = DriveCapabilities.forProvider(
        ProviderType.directory,
        AccessMode.readOnly,
      );
      final changed = drive.copyWith(
        name: 'papers',
        accessMode: AccessMode.readOnly,
        capabilities: readOnly,
        filter: PathFilter.empty,
      );
      expect(changed.toJson(), {
        ...drive.toJson()..remove('filter'),
        'name': 'papers',
        'accessMode': 'readOnly',
        'capabilities': readOnly.toJson(),
      });
    });

    test('SyncState.copyWith keeps the rest, and can clear the error', () {
      final state = SyncState(
        baselineRef: SyncRef.git('a'),
        currentRef: SyncRef.git('b'),
        status: SyncStatus.error,
        lastSyncedAt: now,
        lastError: 'why',
      );
      expect(state.copyWith().toJson(), state.toJson());
      final cleared = state.copyWith(clearError: true);
      expect(cleared.toJson(), state.toJson()..remove('lastError'));
      expect(SyncState.fromJson(sent(state.toJson())).toJson(), state.toJson());
    });

    test('SyncResult survives JSON, also without the newer fields', () {
      final result = SyncResult(
        newRef: SyncRef.git('a'),
        appliedChanges: 2,
        status: SyncStatus.clean,
        metrics: const SyncMetrics(retries: 1),
        publishedBranch: 'work',
      );
      final json = result.toJson();
      expect(SyncResult.fromJson(sent(json)).toJson(), json);

      final old = SyncResult.fromJson(
        sent(json)
          ..remove('metrics')
          ..remove('publishedBranch'),
      );
      expect(old.metrics.retries, 0);
      expect(old.toJson(), isNot(contains('publishedBranch')));
    });

    test('EndpointRegistration survives JSON', () {
      final registration = EndpointRegistration(
        identity: EndpointIdentity(
          id: EndpointId('nas'),
          displayName: 'NAS',
          baseUrl: 'http://nas',
          capabilities: CapabilitySet([Capability.read]),
          registeredAt: now,
        ),
        secretHash: 'hash',
      );
      final json = registration.toJson();
      expect(EndpointRegistration.fromJson(sent(json)).toJson(), json);
    });

    test('SyncPlan is empty only if nothing would change', () {
      final a = SyncRef.git('a'), b = SyncRef.git('b');
      SyncPlan plan(SyncRef target, [List<String> paths = const []]) =>
          SyncPlan(
            direction: SyncDirection.push,
            baselineRef: a,
            targetRef: target,
            changedPaths: paths,
          );
      expect(plan(a).isEmpty, isTrue);
      expect(plan(b).isEmpty, isFalse);
      expect(plan(a, ['x']).isEmpty, isFalse);
      expect(plan(b, ['x']).toJson(), {
        'direction': 'push',
        'baselineRef': a.toJson(),
        'targetRef': b.toJson(),
        'changedPaths': ['x'],
        'requiresConflictResolution': false,
      });
    });

    test('GitDivergence tells who has to move', () {
      for (final (ahead, behind, diverged, fastForward) in [
        (0, 0, false, true),
        (2, 0, false, true),
        (0, 2, false, false),
        (1, 1, true, false),
      ]) {
        final divergence = GitDivergence(
          ahead: ahead,
          behind: behind,
          baseSha: 'a',
          headSha: 'b',
        );
        expect(divergence.isDiverged, diverged);
        expect(divergence.isFastForward, fastForward);
        expect(divergence.toJson(), {
          ...{'ahead': ahead, 'behind': behind},
          ...{'baseSha': 'a', 'headSha': 'b'},
        });
      }
    });

    test('an empty manifest has a hash of its own', () {
      expect(FileManifest.empty.entries, isEmpty);
      expect(FileManifest.empty.hash(), FileManifest(const {}).hash());
    });

    test('a protected branch conflict names the branch', () {
      final conflict = const ConflictDetector().protectedBranch(
        driveId: drive.id,
        baseline: SyncRef.git('a'),
        branch: 'main',
      );
      expect(conflict.kind, ConflictKind.protectedBranch);
      expect(conflict.expectedRef, SyncRef.git('a'));
      expect(conflict.message, contains('"main"'));
    });
  });

  test('exceptions print their kind, code and message', () {
    expect(
      '${const SyncException('lost')}',
      'SyncException(${ErrorCodes.syncFailed}): lost',
    );
    expect(const SyncException('').statusCode, 500);
  });

  group('ProviderRegistry', () {
    final directory = DirectoryProvider(endpoint: EndpointId('nas'));

    test('finds the provider of a type and of a drive', () async {
      final registry = ProviderRegistry.local(endpoint: EndpointId('nas'));
      expect(registry.types, unorderedEquals(ProviderType.values));
      final drive = await directory.describe(
        OriginUri('/data'),
        accessMode: AccessMode.readOnly,
      );
      expect(registry.forDrive(drive), isA<DirectoryProvider>());
      expect(registry.forType(ProviderType.git), isA<GitProvider>());
    });

    test('says which ones there are if one is missing', () {
      final registry = ProviderRegistry([directory]);
      expect(registry.supports(ProviderType.directory), isTrue);
      expect(registry.supports(ProviderType.git), isFalse);
      expect(
        () => registry.forType(ProviderType.git),
        throwsA(
          isA<ProviderException>().having(
            (e) => e.message,
            'message',
            'No provider registered for "git" (have: directory)',
          ),
        ),
      );
      expect(() => ProviderRegistry(const []), throwsArgumentError);
    });
  });
}
