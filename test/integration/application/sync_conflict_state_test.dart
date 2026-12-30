import 'dart:io';

import 'package:omnydrive/omnydrive.dart';
import 'package:test/test.dart';

import '../../support/fixed_clock.dart';
import '../../support/temp_dir.dart';

/// What a refused sync leaves behind, and the addresses drives are served at.
void main() {
  final now = DateTime.utc(2026);
  late TempDir dir;
  late LocalDriveHub hub;

  EndpointIdentity identity(String id, {String? baseUrl}) => EndpointIdentity(
    id: EndpointId(id),
    displayName: id,
    baseUrl: baseUrl ?? 'http://$id',
    capabilities: CapabilitySet(Capability.values),
    registeredAt: now,
  );

  setUp(() async {
    dir = await TempDir.create('omnydrive_conflict_');
    addTearDown(dir.cleanup);
    hub = LocalDriveHub(clock: FixedClock(now));
    await hub.enroll(identity: identity('alpha'));
    await hub.enroll(identity: identity('beta'));
  });

  /// Publishes `src` and clones it to `mirror` with [provider].
  Future<(LocalDriveEndpoint, MountInfo)> cloned(DriveProvider provider) async {
    await dir.writeFile('src/a.txt', 'base');
    final publisher = LocalDriveEndpoint(
      identity: identity('alpha'),
      hub: hub,
      serveUrl: (_, drive) => drive.originUri.value,
    );
    await publisher.publishDirectory(path: dir.resolve('src'), name: 'docs');
    final cloner = LocalDriveEndpoint(
      identity: identity('beta'),
      hub: hub,
      clock: FixedClock(now),
      providers: ProviderRegistry([provider]),
    );
    final mount = await cloner.cloneDrive(
      driveId: 'alpha/docs',
      dest: dir.resolve('mirror'),
    );
    return (cloner, mount);
  }

  /// Syncs in vain; the mount and the sync state must then agree on it.
  Future<void> expectConflict(
    LocalDriveEndpoint cloner,
    MountInfo mount,
  ) async {
    await expectLater(
      cloner.syncMount(mount.id.value),
      throwsA(isA<ConflictDetectedException>()),
    );
    final state = (await cloner.syncStates.load(mount.id))!;
    expect(state.status, SyncStatus.conflicted);
    expect(state.lastSyncedAt, now);
    // The baseline must stay, or the next sync would overwrite one side.
    expect(state.baselineRef, mount.syncState.baselineRef);
    final saved = (await cloner.mounts.findById(mount.id))!;
    expect(saved.syncState.toJson(), state.toJson());
  }

  test('changes on both sides are recorded as a conflict', () async {
    final (cloner, mount) = await cloned(
      DirectoryProvider(endpoint: EndpointId('beta')),
    );
    await dir.writeFile('src/a.txt', 'theirs');
    await dir.writeFile('mirror/a.txt', 'mine');
    await expectConflict(cloner, mount);
  });

  test('so is an origin that changes at the last moment', () async {
    final (cloner, mount) = await cloned(
      _LateChangeProvider(
        endpoint: EndpointId('beta'),
        change: () => dir.writeFile('src/a.txt', 'theirs'),
      ),
    );
    await dir.writeFile('mirror/a.txt', 'mine');
    await expectConflict(cloner, mount);
    expect(File(dir.resolve('src/a.txt')).readAsStringSync(), 'theirs');
    expect(File(dir.resolve('mirror/a.txt')).readAsStringSync(), 'mine');
  });

  test('a drive is served below the address of its endpoint', () async {
    await dir.writeFile('src/a.txt', 'A');
    for (final baseUrl in ['http://nas:8080', 'http://nas:8080/']) {
      final endpoint = LocalDriveEndpoint(
        identity: identity('alpha', baseUrl: baseUrl),
        hub: hub,
      );
      final drive = await endpoint.publishDirectory(
        path: dir.resolve('src'),
        name: 'docs',
      );
      expect(
        (await hub.getDrive(drive.id)).serveUrl,
        'http://nas:8080/drives/alpha/docs',
      );
    }
  });

  group('the content server', () {
    late InMemoryDriveRegistry published;
    late String url;

    setUp(() async {
      published = InMemoryDriveRegistry();
      final server = await ContentServer(
        published,
      ).serve(address: '127.0.0.1', port: 0);
      addTearDown(server.stop);
      url = 'http://127.0.0.1:${server.port}/drives/alpha/docs';
    });

    Future<void> publish(DriveProvider provider, String origin) async {
      final described = await provider.describe(
        OriginUri(origin),
        accessMode: AccessMode.readWrite,
      );
      final json = described.toJson()
        ..addAll({'id': 'alpha/docs', 'name': 'docs'});
      await published.save(
        DriveRegistration(
          drive: Drive.fromJson(json),
          servingEndpoint: EndpointId('alpha'),
          serveUrl: url,
          registeredAt: now,
        ),
      );
    }

    test('serves a drive with a file:// address', () async {
      await dir.writeFile('a folder/a.txt', 'A');
      await publish(
        DirectoryProvider(endpoint: EndpointId('alpha')),
        '${Uri.directory(dir.resolve('a folder'))}',
      );
      expect(await HttpContentSource(url).readBytes('a.txt'), 'A'.codeUnits);
    });

    test('refuses to serve a git repository as files', () async {
      await publish(GitProvider(endpoint: EndpointId('alpha')), dir.path);
      await expectLater(
        HttpContentSource(url).manifest(),
        throwsA(
          isA<ValidationException>().having(
            (e) => e.message,
            'message',
            contains('not a directory drive'),
          ),
        ),
      );
    });
  });
}

/// Calls [change] right before a sync is carried out, after it was decided.
class _LateChangeProvider extends DirectoryProvider {
  final Future<void> Function() change;

  _LateChangeProvider({required super.endpoint, required this.change});

  @override
  Synchronizer synchronizer(Drive drive) =>
      _LateChange(super.synchronizer(drive), change);
}

class _LateChange implements Synchronizer {
  final Synchronizer _inner;
  final Future<void> Function() _change;

  _LateChange(this._inner, this._change);

  @override
  Future<SyncPlan> plan({
    required MountInfo mount,
    required SyncRef baseline,
    required SyncDirection direction,
  }) => _inner.plan(mount: mount, baseline: baseline, direction: direction);

  @override
  Future<SyncResult> apply({
    required MountInfo mount,
    required SyncPlan plan,
    required SyncRef baseline,
    ProgressReporter? progress,
  }) async {
    await _change();
    return _inner.apply(
      mount: mount,
      plan: plan,
      baseline: baseline,
      progress: progress,
    );
  }
}
