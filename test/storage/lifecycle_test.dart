import 'dart:async';

import 'package:rx_storage/rx_storage.dart';
import 'package:test/test.dart';

import '../fake_storage.dart';

void main() {
  group('RxStorage lifecycle', () {
    test('refresh invalidates all observers without logging key changes',
        () async {
      final adapter = FakeStorage(<String, Object?>{'count': 1});
      final logger = _RecordingLogger();
      final storage = _RefreshingRxStorage(adapter, logger);
      addTearDown(storage.dispose);

      final missing = StreamIterator(
          storage.observe<int>('missing', (raw) => raw as int? ?? 42));
      final entries = StreamIterator(storage.observeAll((_, raw) => raw));
      addTearDown(missing.cancel);
      addTearDown(entries.cancel);

      expect(await missing.moveNext(), isTrue);
      expect(missing.current, 42);
      expect(await entries.moveNext(), isTrue);
      expect(entries.current, <String, Object?>{'count': 1});

      adapter.map = <String, Object?>{'count': 2};
      await storage.refresh();

      expect(await missing.moveNext(), isTrue);
      expect(missing.current, 42);
      expect(await entries.moveNext(), isTrue);
      expect(entries.current, <String, Object?>{'count': 2});
      expect(logger.events.whereType<OnDataStreamEvent<String, void>>(),
          hasLength(2));
      expect(
          logger.events.whereType<KeysChangedEvent<String, void>>(), isEmpty);
    });

    test('reload rereads missing keys and retains change diagnostics',
        () async {
      final adapter =
          FakeStorage(<String, Object?>{'count': 1, 'removed': true});
      final logger = _RecordingReloadLogger();
      final storage = FakeRxStorage(adapter, logger);
      addTearDown(storage.dispose);

      final missing = StreamIterator(
          storage.observe<int>('missing', (raw) => raw as int? ?? 42));
      addTearDown(missing.cancel);
      expect(await missing.moveNext(), isTrue);
      expect(missing.current, 42);

      adapter.map = <String, Object?>{'count': 2};
      await storage.reload();
      // Reload queues diagnostics on an asynchronous stream.
      await Future<void>(() {});

      final diagnostics =
          logger.events.whereType<KeysChangedEvent<String, void>>().single;
      expect(
        {for (final entry in diagnostics.keyAndValues) entry.key: entry.value},
        <String, Object?>{'count': 2, 'removed': null},
      );

      final next = missing.moveNext();
      await storage.dispose();
      expect(await next, isTrue);
      expect(missing.current, 42);
    });

    test('cancel stops delivery while a started decoder finishes', () async {
      final storage = RxStorage<String, void>(InMemoryStorage<String>());
      addTearDown(storage.dispose);
      final started = Completer<void>();
      final release = Completer<void>();
      final finished = Completer<void>();
      var calls = 0;
      final subscription = storage.observe<int>('key', (raw) async {
        calls++;
        started.complete();
        await release.future;
        finished.complete();
        throw StateError('Decoder finished after cancellation');
      }).listen(
        (_) => fail('Cancelled subscription received data'),
        onError: (Object error) => fail('Unexpected stream error: $error'),
        onDone: () => fail('Cancelled subscription received done'),
      );
      addTearDown(subscription.cancel);
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      await started.future;
      await storage.write<int>('key', 1, (value) => value);
      await subscription.cancel();
      await storage.dispose();
      expect(finished.isCompleted, isFalse);
      release.complete();
      await finished.future;
      expect(calls, 1);
    });

    test('adapter failure after writing does not trigger an observer read',
        () async {
      final adapter = _WriteThenFailStorage();
      final storage = RxStorage<String, void>(adapter);
      addTearDown(storage.dispose);
      final observed = Completer<void>();
      final output = expectLater(
        storage.observe<int>('key', (raw) {
          if (!observed.isCompleted) observed.complete();
          return raw as int?;
        }),
        emitsInOrder(<Object?>[null, emitsDone]),
      );
      await observed.future;
      await expectLater(storage.write<int>('key', 1, (value) => value),
          throwsA(same(adapter.failure)));
      expect(await storage.read<int>('key', (raw) => raw as int?), 1);
      await storage.dispose();
      await output;
    });

    test('concurrent and repeated disposal runs external cleanup once',
        () async {
      var cleanups = 0;
      final storage = RxStorage<String, void>(
        InMemoryStorage<String>(),
        null,
        () => ++cleanups,
      );

      final first = storage.dispose();
      final second = storage.dispose();
      await Future.wait([first, second]);

      expect(cleanups, 1);
      expect(second, same(first));
      expect(storage.dispose(), same(first));
      await storage.dispose();
      expect(cleanups, 1);
    });

    test('disposal retains a cleanup failure without repeating the callback',
        () async {
      var cleanups = 0;
      final failure = StateError('Cannot clean up');
      final storage = RxStorage<String, void>(
        InMemoryStorage<String>(),
        null,
        () {
          ++cleanups;
          throw failure;
        },
      );

      final first = storage.dispose();
      final second = storage.dispose();
      await Future.wait([
        expectLater(first, throwsA(same(failure))),
        expectLater(second, throwsA(same(failure))),
      ]);

      expect(cleanups, 1);
      await expectLater(storage.dispose(), throwsA(same(failure)));
      expect(cleanups, 1);
    });

    test('initialization failures wait for operations without uncaught errors',
        () async {
      final failure = StateError('Cannot initialize');
      final trace = StackTrace.current;
      final uncaught = <Object>[];
      final errors = <Object>[];
      final traces = <StackTrace>[];

      await runZonedGuarded<Future<void>>(() async {
        final initialization = Completer<Storage<String, void>>();
        final storage = RxStorage<String, void>(initialization.future);
        initialization.completeError(failure, trace);
        // Let initialization fail before the first operation starts.
        await Future<void>(() {});

        try {
          await storage.read<int>('key', (raw) => raw as int?);
        } catch (error, stackTrace) {
          errors.add(error);
          traces.add(stackTrace);
        }
        try {
          await storage.observe<int>('key', (raw) => raw as int?).first;
        } catch (error, stackTrace) {
          errors.add(error);
          traces.add(stackTrace);
        }
        await storage.dispose();
      }, (error, _) => uncaught.add(error))!;

      expect(uncaught, isEmpty);
      expect(errors, [same(failure), same(failure)]);
      expect(traces, [same(trace), same(trace)]);
    });

    test('an active update can finish after disposal', () async {
      final adapter = InMemoryStorage<String>();
      await adapter.write<int>('key', 1, (value) => value);
      final logger = _RecordingLogger();
      final storage = RxStorage<String, void>(adapter, logger);
      final started = Completer<void>();
      final release = Completer<int?>();
      final result = expectLater(
        storage.update<int>(
          key: 'key',
          decoder: (raw) => raw as int?,
          transformer: (_) {
            started.complete();
            return release.future;
          },
          encoder: (value) => value,
        ),
        completes,
      );
      await started.future;
      await storage.dispose();
      final logCount = logger.events.length;
      release.complete(2);
      await result;

      expect(await adapter.read<int>('key', (raw) => raw as int?), 2);
      expect(logger.events, hasLength(logCount));
    });

    test('an active clear can finish after adapter initialization and disposal',
        () async {
      final adapter = InMemoryStorage<String>();
      await adapter.write<int>('key', 1, (value) => value);
      final initialization = Completer<Storage<String, void>>();
      final logger = _RecordingLogger();
      final storage = RxStorage<String, void>(initialization.future, logger);
      final result = expectLater(storage.clear(), completes);
      // Let the queued clear start waiting for adapter initialization.
      await Future<void>(() {});
      await storage.dispose();
      final logCount = logger.events.length;
      initialization.complete(adapter);
      await result;

      expect(await adapter.readAll((_, raw) => raw), isEmpty);
      expect(logger.events, hasLength(logCount));
    });

    for (final succeeds in <bool>[true, false]) {
      final outcome = succeeds ? 'success' : 'failure';

      test('subclass logging after disposal preserves active reload $outcome',
          () async {
        final adapter = _ControlledReloadStorage();
        final logger = _RecordingReloadLogger();
        final storage = FakeRxStorage(adapter, logger);
        final values = <String, Object?>{'key': 2};
        final failure = StateError('Cannot reload');
        final result = expectLater(
          storage.reload(),
          succeeds ? completion(same(values)) : throwsA(same(failure)),
        );
        await adapter.started.future;

        try {
          await storage.dispose();
          final logCount = logger.events.length;
          if (succeeds) {
            adapter.result.complete(values);
          } else {
            adapter.result.completeError(failure);
          }
          await result;
          expect(logger.events, hasLength(logCount));
        } finally {
          if (!adapter.result.isCompleted) {
            if (succeeds) {
              adapter.result.complete(values);
            } else {
              adapter.result.completeError(failure);
            }
          }
          await result;
        }
      });
    }

    for (final succeeds in <bool>[true, false]) {
      final outcome = succeeds ? 'success' : 'failure';

      test('disposal rejects queued writes and preserves active write $outcome',
          () async {
        final adapter = InMemoryStorage<String>();
        final logger = _RecordingLogger();
        final storage = RxStorage<String, void>(adapter, logger);
        final initial = Completer<void>();
        final events = <int?>[];
        final subscription = storage
            .observe<int>(
          'key',
          (raw) => raw as int?,
        )
            .listen((value) {
          events.add(value);
          if (!initial.isCompleted) {
            initial.complete();
          }
        });
        await initial.future;

        final started = Completer<void>();
        final release = Completer<Object?>();
        final failure = StateError('Cannot encode');
        final active = storage.write<int>('key', 1, (_) {
          started.complete();
          return release.future;
        });
        final activeResult = expectLater(
          active,
          succeeds ? completes : throwsA(same(failure)),
        );
        await started.future;
        final rejected = expectLater(
          storage
              .write<int>('key', 2, (value) => value)
              .timeout(const Duration(seconds: 1)),
          throwsStateError,
        );

        try {
          await storage.dispose();
          final logCount = logger.events.length;
          await rejected;
          if (succeeds) {
            release.complete(1);
          } else {
            release.completeError(failure);
          }
          await activeResult;

          expect(await adapter.read<int>('key', (raw) => raw as int?),
              succeeds ? 1 : null);
          expect(events, <int?>[null]);
          expect(logger.events, hasLength(logCount));
        } finally {
          if (!release.isCompleted) {
            if (succeeds) {
              release.complete(1);
            } else {
              release.completeError(failure);
            }
          }
          await activeResult;
          await subscription.cancel();
        }
      });
    }
  });
}

final class _RefreshingRxStorage
    extends RealRxStorage<String, void, FakeStorage> {
  _RefreshingRxStorage(super.storageOrFuture, super.logger);

  Future<void> refresh() async {
    await useStorageWithHandlers(
      (storage) => storage.reload(),
      (_, __) => sendChange(keys: null, diagnostics: null),
      null,
    );
  }
}

final class _ControlledReloadStorage extends FakeStorage {
  final started = Completer<void>();
  final result = Completer<Map<String, Object?>>();

  _ControlledReloadStorage() : super(<String, Object?>{'key': 1});

  @override
  Future<Map<String, Object?>> reload() {
    started.complete();
    return result.future;
  }
}

final class _RecordingReloadLogger implements FakeLogger {
  final events = <RxStorageLoggerEvent<String, void>>[];

  @override
  void log(RxStorageLoggerEvent<String, void> event) => events.add(event);
}

final class _RecordingLogger implements RxStorageLogger<String, void> {
  final events = <RxStorageLoggerEvent<String, void>>[];

  @override
  void log(RxStorageLoggerEvent<String, void> event) => events.add(event);
}

final class _WriteThenFailStorage extends FakeStorage {
  final failure = StateError('Adapter failed after writing');

  _WriteThenFailStorage() : super({});

  @override
  Future<void> write<T extends Object>(
      String key, T? value, Encoder<T?> encoder,
      [void options]) async {
    await super.write<T>(key, value, encoder, options);
    throw failure;
  }
}
