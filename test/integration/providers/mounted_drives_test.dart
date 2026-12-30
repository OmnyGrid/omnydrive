import 'dart:io';

import 'package:omnydrive/omnydrive.dart';
import 'package:test/test.dart';

import '../../support/temp_dir.dart';

/// [MountedDrive.applyRemote] and the origins that the other provider tests
/// don't use: `file://` ones, and git repositories on another host.
void main() {
  late TempDir dir;
  late List<ProgressEvent> events;
  late ProgressReporter progress;

  setUp(() async {
    dir = await TempDir.create('omnydrive_mounted_');
    addTearDown(dir.cleanup);
    events = [];
    progress = ProgressReporter(events.add);
  });

  String read(String path) => File(dir.resolve(path)).readAsStringSync();
  bool exists(String path) => File(dir.resolve(path)).existsSync();

  SyncPlan pull(MountedDrive mount) => SyncPlan(
    direction: SyncDirection.pull,
    baselineRef: mount.info.syncState.baselineRef,
    targetRef: mount.info.syncState.baselineRef,
  );

  group('a mounted directory', () {
    final provider = DirectoryProvider(endpoint: EndpointId('nas'));

    Future<MountedDrive> mounted({
      AccessMode mode = AccessMode.readWrite,
      PathFilter? filter,
      String? origin,
      ProgressReporter? progress,
    }) async => provider.materialize(
      drive: await provider.describe(
        OriginUri(origin ?? dir.resolve('src')),
        accessMode: mode,
        filter: filter,
      ),
      dest: LocalPath(dir.resolve('mirror')),
      mountType: MountType.mirror,
      progress: progress,
    );

    for (final mode in AccessMode.values) {
      test('takes over every change of its origin (${mode.name})', () async {
        await dir.writeFile('src/changed.txt', 'old');
        await dir.writeFile('src/removed.txt', 'R');
        final mount = await mounted(mode: mode);
        expect(await mount.localRef(), mount.info.syncState.baselineRef);

        await dir.writeFile('src/changed.txt', 'new');
        await dir.writeFile('src/sub/added.txt', 'A');
        await File(dir.resolve('src/removed.txt')).delete();
        await mount.applyRemote(pull(mount), progress: progress);

        expect((await mount.localManifest()).sortedPaths, [
          'changed.txt',
          'sub/added.txt',
        ]);
        expect(read('mirror/changed.txt'), 'new');
        expect(await mount.localRef(), isNot(mount.info.syncState.baselineRef));
        expect(
          [for (final e in events) (e.phase, e.completed, e.total)],
          [
            for (var done = 0; done <= 3; done++)
              (ProgressPhase.transferring, done, 3),
            (ProgressPhase.done, null, null),
          ],
        );
      });
    }

    test('leaves alone what its filter leaves out', () async {
      await dir.writeFile('src/a.txt', 'A');
      await dir.writeFile('src/a.tmp', 'never sent');
      final mount = await mounted(filter: PathFilter(exclude: ['*.tmp']));
      expect(exists('mirror/a.tmp'), isFalse);

      await dir.writeFile('mirror/mine.tmp', 'mine');
      expect(await mount.localRef(), mount.info.syncState.baselineRef);
      await dir.writeFile('src/a.txt', 'B');
      await mount.applyRemote(pull(mount));
      expect(read('mirror/a.txt'), 'B');
      expect(read('mirror/mine.tmp'), 'mine');
    });

    test('keeps programs executable', () async {
      bool executable(String path) =>
          File(dir.resolve(path)).statSync().mode & 0x49 != 0;
      Future<void> program(String path) async {
        await dir.writeFile(path, 'echo $path');
        await Process.run('chmod', ['+x', dir.resolve(path)]);
      }

      await program('src/first.sh');
      await dir.writeFile('src/plain.txt', 'A');
      final mount = await mounted();
      expect(executable('mirror/first.sh'), isTrue);
      expect(executable('mirror/plain.txt'), isFalse);

      await program('src/second.sh');
      await mount.applyRemote(pull(mount));
      expect(executable('mirror/second.sh'), isTrue);
    }, testOn: '!windows');

    test('reports each file while it is copied', () async {
      await dir.writeFile('src/a.txt', 'A');
      await dir.writeFile('src/b.txt', 'B');
      await mounted(progress: progress);
      expect(events.first.message, 'Mirroring 2 file(s)');
      expect([for (final e in events) e.completed], [0, 1, 2, null]);
      expect(events.last.phase, ProgressPhase.done);
    });

    test('can come from a file:// address, but not from a web one', () async {
      await dir.writeFile('src/a.txt', 'A');
      await mounted(origin: '${Uri.directory(dir.resolve('src'))}');
      expect(read('mirror/a.txt'), 'A');
      await expectLater(
        mounted(origin: 'https://example.com/files'),
        throwsA(isA<ProviderException>()),
      );
    });
  });

  test('a local source refuses what is outside or not there', () async {
    await dir.writeFile('secret.txt', 'S');
    await dir.writeFile('root/a.txt', 'A');
    final source = LocalContentSource(dir.resolve('root'));
    for (final path in ['../secret.txt', 'x/../../secret.txt', '/etc/hosts']) {
      final refused = throwsA(isA<ValidationException>());
      await expectLater(source.readBytes(path), refused, reason: path);
      await expectLater(source.writeBytes(path, [1]), refused, reason: path);
      await expectLater(source.delete(path), refused, reason: path);
    }
    expect(read('secret.txt'), 'S');
    await expectLater(
      source.readBytes('b.txt'),
      throwsA(isA<NotFoundException>()),
    );
  });

  group('git', () {
    const git = GitCli();
    late bool available;
    setUpAll(() async => available = await GitCli.isAvailable());

    void gitTest(String description, Future<void> Function() body) {
      test(description, () async {
        if (!available) return markTestSkipped('git binary not available');
        await body();
      });
    }

    Future<String> commit(String repo, String file, [String text = '']) async {
      await dir.writeFile('$repo/$file', text);
      await git.addAll(dir.resolve(repo));
      return git.commit(dir.resolve(repo), file);
    }

    /// Creates `origin` with one commit and returns its branch.
    Future<String> createOrigin() async {
      await git.init(dir.resolve('origin'));
      await commit('origin', 'first.txt');
      return git.currentBranch(dir.resolve('origin'));
    }

    Future<({Drive drive, MountedDrive mount})> mounted(
      GitProvider provider,
      String origin,
    ) async {
      final drive = await provider.describe(
        OriginUri(origin),
        accessMode: AccessMode.readWrite,
      );
      final mount = await provider.materialize(
        drive: drive,
        dest: LocalPath(dir.resolve('clone')),
        mountType: MountType.mirror,
        progress: progress,
      );
      return (drive: drive, mount: mount);
    }

    final provider = GitProvider(endpoint: EndpointId('nas'));

    gitTest('a mounted repository takes over new commits', () async {
      await createOrigin();
      final (drive: _, :mount) = await mounted(provider, dir.resolve('origin'));
      expect(await mount.localRef(), mount.info.syncState.baselineRef);

      final sha = await commit('origin', 'second.txt');
      events.clear();
      await mount.applyRemote(pull(mount), progress: progress);
      expect(await mount.localRef(), SyncRef.git(sha));
      expect((await mount.localManifest()).sortedPaths, [
        'first.txt',
        'second.txt',
      ]);
      expect([for (final e in events) e.message], ['Fetching', 'Pulled']);
    });

    gitTest('a branch the origin lacks has nothing to take over', () async {
      await createOrigin();
      final (drive: _, :mount) = await mounted(provider, dir.resolve('origin'));
      // Ends like the local branch, but is another one.
      await git.checkoutNewBranch(dir.resolve('origin'), 'feature/work');
      await commit('origin', 'theirs.txt');
      await git.checkoutNewBranch(dir.resolve('clone'), 'work');

      events.clear();
      await mount.applyRemote(pull(mount), progress: progress);
      expect([for (final e in events) e.message], ['Up to date']);
      expect(exists('clone/theirs.txt'), isFalse);

      final clone = dir.resolve('clone');
      expect(await git.remoteHasBranch(clone, 'work'), isFalse);
      expect(await git.remoteHasBranch(clone, 'feature/work'), isTrue);
    });

    gitTest('a pull reports the files it changed', () async {
      await createOrigin();
      final (:drive, :mount) = await mounted(provider, dir.resolve('origin'));
      await commit('origin', 'second.txt');
      await commit('origin', 'third.txt');

      final synchronizer = provider.synchronizer(drive);
      final baseline = mount.info.syncState.baselineRef;
      final plan = await synchronizer.plan(
        mount: mount.info,
        baseline: baseline,
        direction: SyncDirection.pull,
      );
      final result = await synchronizer.apply(
        mount: mount.info,
        plan: plan,
        baseline: baseline,
        progress: progress,
      );
      expect(result.appliedChanges, 2);
      expect(events.last.message, 'Fetching');
    });

    gitTest('a push takes along what is not committed yet', () async {
      await createOrigin();
      // A `file://` address this time.
      final (:drive, :mount) = await mounted(
        provider,
        '${Uri.file(dir.resolve('origin'))}',
      );
      await git.checkoutNewBranch(dir.resolve('clone'), 'work');
      await dir.writeFile('clone/draft.txt', 'D');

      final synchronizer = provider.synchronizer(drive);
      final baseline = mount.info.syncState.baselineRef;
      final plan = await synchronizer.plan(
        mount: mount.info,
        baseline: baseline,
        direction: SyncDirection.push,
      );
      final result = await synchronizer.apply(
        mount: mount.info,
        plan: plan,
        baseline: baseline,
        progress: progress,
      );
      expect(result.publishedBranch, 'work');
      final origin = dir.resolve('origin');
      expect(
        result.newRef,
        SyncRef.git((await git.branchSha(origin, 'work'))!),
      );
      final sent = await git.run([
        'show',
        'work:draft.txt',
      ], workingDirectory: origin);
      expect(sent.stdout, 'D');
      expect(
        events.map((e) => e.message),
        containsAllInOrder(['Pushing work', 'Pushed work']),
      );
    });

    gitTest('a repository on another host gets its credential', () async {
      final branch = await createOrigin();
      final remote = _RedirectingGit(
        from: 'https://git.example/app.git',
        to: dir.resolve('origin'),
      );
      final credentials = GitCredentialStore()
        ..put('git.example', GitPat(token: 'T'));
      final provider = GitProvider(
        endpoint: EndpointId('nas'),
        git: remote,
        credentials: credentials,
      );
      final (:drive, :mount) = await mounted(provider, remote.from);
      expect(drive.name, 'app');
      final sha = await commit('origin', 'second.txt');

      expect(
        await provider.currentRef(OriginUri(remote.from)),
        SyncRef.git(sha),
      );
      final plan = await provider
          .synchronizer(drive)
          .plan(
            mount: mount.info,
            baseline: mount.info.syncState.baselineRef,
            direction: SyncDirection.pull,
          );
      expect(plan.targetRef, SyncRef.git(sha));
      expect(
        [for (final (what, _) in remote.asked) what],
        ['clone', 'ls-remote HEAD', 'ls-remote refs/heads/$branch'],
      );
      for (final (what, credential) in remote.asked) {
        expect((credential as GitPat?)?.token, 'T', reason: what);
      }
    });

    gitTest('a repository without commits is an error', () async {
      await git.initBare(dir.resolve('empty'));
      await expectLater(
        provider.currentRef(OriginUri(dir.resolve('empty'))),
        throwsA(isA<ProviderException>()),
      );
    });

    gitTest('an error says what failed, without the credential', () async {
      for (final credential in [
        GitPat(token: 'SECRET'),
        GitUserPass(username: 'ann', password: 'SECRET'),
      ]) {
        await expectLater(
          git.clone(
            dir.resolve('missing'),
            dir.resolve('clone'),
            credential: credential,
          ),
          throwsA(
            isA<ProviderException>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith('git clone ${dir.resolve('missing')} '),
                contains('does not exist'),
                isNot(contains('SECRET')),
              ),
            ),
          ),
        );
      }
    });

    gitTest('divergence counts the commits of each side', () async {
      final branch = await createOrigin();
      final repo = dir.resolve('origin');
      await git.checkoutNewBranch(repo, 'work');
      final head = await commit('origin', 'mine.txt');
      await git.checkout(repo, branch);
      await commit('origin', 'theirs1.txt');
      final base = await commit('origin', 'theirs2.txt');
      final divergence = await git.divergence(repo, base: branch, head: 'work');
      expect(divergence.toJson(), {
        ...{'ahead': 1, 'behind': 2},
        ...{'baseSha': base, 'headSha': head},
      });
    });

    test('a missing git is reported as such', () async {
      expect(await GitCli.isAvailable(executable: 'no-such-git'), isFalse);
    });
  });
}

/// Runs git with the local repository [to] in place of the address [from], so
/// that no test needs a network, and notes what the address was [asked] for.
class _RedirectingGit extends GitCli {
  final String from;
  final String to;
  final List<(String, GitCredential?)> asked = [];

  _RedirectingGit({required this.from, required this.to});

  @override
  Future<GitResult> run(
    List<String> args, {
    String? workingDirectory,
    bool allowFailure = false,
    GitCredential? credential,
  }) {
    if (args.contains(from)) {
      final what = args.first == 'clone' ? '' : ' ${args.last}';
      asked.add(('${args.first}$what', credential));
    }
    return super.run(
      [for (final arg in args) arg == from ? to : arg],
      workingDirectory: workingDirectory,
      allowFailure: allowFailure,
    );
  }
}
