import 'dart:io';

import 'package:omnydrive/omnydrive.dart';
import 'package:omnydrive/src/infrastructure/providers/directory/manifest_cache.dart';
import 'package:test/test.dart';

import '../../support/temp_dir.dart';

/// The rules every store follows, whether it keeps its data in memory or in a
/// file. The CLI relies on the file ones, most tests on the ones in memory.
void main() {
  final now = DateTime.utc(2026);
  late TempDir dir;

  setUp(() async {
    dir = await TempDir.create('omnydrive_persistence_');
    addTearDown(dir.cleanup);
  });

  EndpointIdentity identity(String id) => EndpointIdentity(
    id: EndpointId(id),
    displayName: id,
    baseUrl: 'http://$id',
    capabilities: CapabilitySet([Capability.read]),
    registeredAt: now,
  );

  DriveRegistration drive(String id, {String url = 'http://x'}) {
    final driveId = DriveId(id);
    return DriveRegistration(
      drive: Drive(
        id: driveId,
        name: driveId.name,
        provider: ProviderType.directory,
        originEndpoint: driveId.endpoint,
        originUri: OriginUri('/data'),
        accessMode: AccessMode.readWrite,
        capabilities: DriveCapabilities.forProvider(
          ProviderType.directory,
          AccessMode.readWrite,
        ),
        createdAt: now,
      ),
      servingEndpoint: driveId.endpoint,
      serveUrl: url,
      registeredAt: now,
    );
  }

  MountInfo mount(String id, {String drive = 'nas/docs', String? path}) =>
      MountInfo(
        id: MountId(id),
        driveId: DriveId(drive),
        localPath: LocalPath(path ?? '/work/$id'),
        accessMode: AccessMode.readWrite,
        mountType: MountType.mirror,
        mountedAt: now,
        syncState: SyncState(baselineRef: SyncRef.directory('a')),
      );

  /// Runs [body] for both kinds of a store. [open] opens the same file again.
  void forBoth<T>(
    String what, {
    required T Function() inMemory,
    required T Function(String path) inFile,
    required void Function(T Function() open) body,
  }) {
    group('$what in memory', () {
      late T store;
      setUp(() => store = inMemory());
      body(() => store);
    });
    // A new object for every step, as each run of the CLI has its own.
    group('$what in a file', () => body(() => inFile(dir.resolve('s/x.json'))));
  }

  forBoth<DriveRegistry>(
    'drives',
    inMemory: InMemoryDriveRegistry.new,
    inFile: FileDriveRegistry.new,
    body: (open) {
      List<String> ids(List<DriveRegistration> drives) => [
        for (final drive in drives) drive.id.value,
      ];

      test('are empty at first', () async {
        expect(await open().findAll(), isEmpty);
        expect(await open().findById(DriveId('nas/docs')), isNull);
        await open().delete(DriveId('nas/docs'));
      });

      test('are found by id, by endpoint, and in order', () async {
        for (final id in ['nas/b', 'pc/c', 'nas/a']) {
          await open().save(drive(id));
        }
        expect(ids(await open().findAll()), ['nas/a', 'nas/b', 'pc/c']);
        expect(
          ids(await open().findByEndpoint(EndpointId('nas'))),
          unorderedEquals(['nas/a', 'nas/b']),
        );
        expect(await open().findByEndpoint(EndpointId('none')), isEmpty);
        expect((await open().findById(DriveId('pc/c')))!.id.value, 'pc/c');
      });

      test('are replaced when saved again, and deleted alone', () async {
        await open().save(drive('nas/a', url: 'http://old'));
        await open().save(drive('nas/b'));
        await open().save(drive('nas/a', url: 'http://new'));
        expect(await open().findAll(), hasLength(2));
        final saved = await open().findById(DriveId('nas/a'));
        expect(saved!.serveUrl, 'http://new');

        await open().delete(DriveId('nas/a'));
        expect(ids(await open().findAll()), ['nas/b']);
      });

      test('are returned as lists that cannot be changed', () async {
        final all = await open().findAll();
        expect(() => all.add(drive('nas/a')), throwsUnsupportedError);
      });
    },
  );

  forBoth<MountRegistry>(
    'mounts',
    inMemory: InMemoryMountRegistry.new,
    inFile: FileMountRegistry.new,
    body: (open) {
      test('are found by id, path and drive, and in order', () async {
        await open().save(mount('m2', path: '/work/two'));
        await open().save(mount('m1', path: '/work/one'));
        await open().save(mount('m3', drive: 'nas/music'));
        expect(
          [for (final m in await open().findAll()) m.id.value],
          ['m1', 'm2', 'm3'],
        );
        expect(
          (await open().findByPath(LocalPath('/work/x/../two')))!.id.value,
          'm2',
        );
        expect(await open().findByPath(LocalPath('/work')), isNull);
        expect(await open().findByDrive(DriveId('nas/docs')), hasLength(2));
        expect(await open().findById(MountId('m4')), isNull);
      });

      test('are replaced when saved again, and deleted alone', () async {
        await open().save(mount('m1'));
        await open().save(mount('m2'));
        await open().save(
          mount(
            'm1',
          ).copyWith(syncState: SyncState(baselineRef: SyncRef.directory('b'))),
        );
        final saved = (await open().findById(MountId('m1')))!;
        expect(saved.syncState.baselineRef, SyncRef.directory('b'));
        await open().delete(MountId('m1'));
        expect((await open().findAll()).single.id.value, 'm2');
      });
    },
  );

  forBoth<SyncStateStore>(
    'sync states',
    inMemory: InMemorySyncStateStore.new,
    inFile: FileSyncStateStore.new,
    body: (open) {
      test('are kept for each mount', () async {
        final one = MountId('m1'), two = MountId('m2');
        expect(await open().load(one), isNull);
        final state = SyncState(
          baselineRef: SyncRef.git('abc'),
          currentRef: SyncRef.git('def'),
          status: SyncStatus.conflicted,
          lastSyncedAt: now,
          lastError: 'why',
        );
        await open().save(one, state);
        await open().save(two, SyncState(baselineRef: SyncRef.git('0')));
        expect((await open().load(one))!.toJson(), state.toJson());

        await open().delete(one);
        await open().delete(one);
        expect(await open().load(one), isNull);
        expect((await open().load(two))!.baselineRef, SyncRef.git('0'));
      });
    },
  );

  test('endpoints are sorted, replaced and deleted', () async {
    final registry = InMemoryEndpointRegistry();
    for (final (id, secret) in [('pc', 'a'), ('nas', 'b'), ('pc', 'c')]) {
      await registry.save(
        EndpointRegistration(identity: identity(id), secretHash: secret),
      );
    }
    expect(
      [for (final e in await registry.findAll()) e.identity.id.value],
      ['nas', 'pc'],
    );
    expect((await registry.findById(EndpointId('pc')))!.secretHash, 'c');
    await registry.delete(EndpointId('pc'));
    expect(await registry.findById(EndpointId('pc')), isNull);
    expect(await registry.findAll(), hasLength(1));
  });

  group('AtomicFile', () {
    test('a write that fails leaves nothing behind', () async {
      // A folder cannot be replaced by a file.
      await dir.writeFile('taken/inside.txt', 'kept');
      await expectLater(
        AtomicFile.writeString(dir.resolve('taken'), 'new'),
        throwsA(isA<FileSystemException>()),
      );
      expect(
        [for (final e in dir.dir.listSync(recursive: true)) e.path],
        unorderedEquals([
          dir.resolve('taken'),
          dir.resolve('taken/inside.txt'),
        ]),
      );
    });

    test('an empty file reads as none', () async {
      final file = await dir.writeFile('empty.json', ' \n');
      expect(await AtomicFile.readJson(file.path), isNull);
    });
  });

  group('ManifestCache', () {
    test('without a time trusts none of its entries', () async {
      final cache = File(ManifestCache.pathFor(dir.path));
      await AtomicFile.writeJson(cache.path, {
        'version': ManifestCache.currentVersion,
        'entries': {
          'a.txt': {
            'size': 1,
            'mtime': now.toIso8601String(),
            'hash': 'sha256:ab',
          },
          'broken': {'size': 'big'},
          'worse': 7,
        },
      });
      final loaded = await ManifestCache.load(dir.path);
      expect(loaded.builtAt, ManifestCache.empty.builtAt);
      expect(loaded.entries.keys, ['a.txt']);

      // So the manifest has the real hash and not the one in the cache.
      await dir.writeFile('a.txt', 'A');
      final manifest = await LocalContentSource(dir.path).manifest();
      expect(manifest.entries['a.txt']!.hash.hex, isNot('ab'));
    });
  });

  test('an unreadable ignore file counts as none', () async {
    // Not UTF-8, as an editor on Windows may save it.
    await File(
      dir.resolve(omnyIgnoreFileName),
    ).writeAsBytes([0xff, 0xfe, 0x61, 0x00]);
    expect(await loadOmnyIgnore(dir.path), isEmpty);
  });
}
