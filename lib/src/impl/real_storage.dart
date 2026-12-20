import 'dart:async';

import 'package:disposebag/disposebag.dart' hide Logger;
import 'package:meta/meta.dart';
import 'package:rxdart_ext/rxdart_ext.dart';

import '../async/async_memoizer.dart';
import '../async/async_queue.dart';
import '../interface/rx_storage.dart';
import '../interface/storage.dart';
import '../interface/transactional_storage.dart';
import '../logger/event.dart';
import '../logger/logger.dart';
import '../model/error.dart';
import '../model/key_and_value.dart';
import '../util.dart';

/// Default [RxStorage] implementation.
base class RealRxStorage<Key extends Object, Options,
    S extends Storage<Key, Options>> implements RxStorage<Key, Options> {
  static const _asyncQueueTimeout = Duration(seconds: 30);

  /// Null keys invalidate every observer. Diagnostics are only for logging.
  final _changesSubject = PublishSubject<
      ({Set<Key>? keys, List<KeyAndValue<Key, Object?>>? diagnostics})>();

  /// Write queue.
  /// Basic lock mechanism to prevent concurrent access to asynchronous code.
  final _writeQueueResources = <Object, AsyncQueue<Object?>>{};

  final _disposeMemo = AsyncMemoizer<void>();
  late final _bag =
      DisposeBag(const <Object>[], '( RealRxStorage ~ ${shortHash(this)} )');

  /// Logger controller. Nullable
  StreamController<RxStorageLoggerEvent<Key, Options>>? _loggerEventController;

  /// Nullable.
  S? _storage;

  late Future<S> _storageFuture;

  /// Nullable
  final void Function()? _onDispose;

  /// Construct a [RealRxStorage].
  RealRxStorage(
    FutureOr<S> storageOrFuture, [
    final RxStorageLogger<Key, Options>? logger,
    this._onDispose,
  ]) {
    if (storageOrFuture is Future<S>) {
      _storageFuture = storageOrFuture.then((value) {
        assert(_storage is! RxStorage<Key, Options>);
        return _storage = value;
      });
      // Retain failures for later operations without leaking an uncaught error
      // when initialization fails before the first operation starts.
      _storageFuture.ignore();
    } else {
      _storage = storageOrFuture;
      assert(_storage is! RxStorage<Key, Options>);
    }

    _changesSubject.disposedBy(_bag);
    logger?.let(_setupLogger);
  }

  //
  // Internal
  //

  void _setupLogger(RxStorageLogger<Key, Options> logger) {
    _loggerEventController = StreamController(sync: true)
      ..disposedBy(_bag)
      ..stream.listen(logger.log).disposedBy(_bag);

    _changesSubject
        .mapNotNull((change) => change.diagnostics)
        .map<RxStorageLoggerEvent<Key, Options>>(
            (diagnostics) => KeysChangedEvent(diagnostics))
        .listen(_loggerEventController!.add)
        .disposedBy(_bag);
  }

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  bool get _isDisposing => _disposeMemo.hasRun;

  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  bool get _isLogEnabled => !_isDisposing && _loggerEventController != null;

  /// Publishes an event.
  void _publishLog(RxStorageLoggerEvent<Key, Options> event) {
    assert(() {
      if (!_isLogEnabled) {
        throw StateError(
          'Logging is not enabled. Please check _isLogEnabled before calling _publishLog.',
        );
      }
      return true;
    }());

    _loggerEventController!.add(event);
  }

  bool _debugAssertNotDisposed() {
    assert(() {
      if (_isDisposing) {
        throw StateError('A $runtimeType was used after being disposed.\n'
            'Once you have called dispose() on a $runtimeType, it can no longer be used.');
      }
      return true;
    }());

    return true;
  }

  /// Calling [block] with [S] as argument.
  Future<R> _useStorage<R>(Future<R> Function(S) block) =>
      _storage?.let(block) ?? _storageFuture.then(block);

  Future<T> _enqueueWritingTask<T>(Object key, AsyncQueueBlock<T> block) {
    assert(_debugAssertNotDisposed());

    return _writeQueueResources
        .putIfAbsent(
          key,
          () => AsyncQueue<Object?>(
            key: key,
            timeout: _asyncQueueTimeout,
            onTimeout: () => _writeQueueResources.remove(key)?.dispose(),
          ),
        )
        .enqueue(block)
        .then((value) => value as T);
  }

  Future<void> _writeWithoutSynchronization<T extends Object>(
    Key key,
    T? value,
    Encoder<T?> encoder,
    Options? options,
  ) {
    return useStorageWithHandlers(
      (s) => s.write<T>(key, value, encoder, options),
      (_, __) {
        final keyAndValue = KeyAndValue(key, value, T);

        sendChange(keys: [key], diagnostics: [keyAndValue]);

        if (_isLogEnabled) {
          _publishLog(WriteSuccessEvent(keyAndValue, options));
        }
      },
      (error, __) {
        if (_isLogEnabled) {
          _publishLog(
              WriteFailureEvent(KeyAndValue(key, value, T), options, error));
        }
      },
    );
  }

  //
  // Protected
  //

  /// Calling [block] with [S] as argument.
  @protected
  @nonVirtual
  Future<R> useStorageWithHandlers<R>(
    Future<R> Function(S) block,
    FutureOr<void> Function(R, S)? onSuccess,
    FutureOr<void> Function(RxStorageError, S)? onFailure,
  ) async {
    // Disposal is checked at the entry point. A queued task that has already
    // started can reach this helper again after disposal (for example, update).
    final storage = _storage ?? await _storageFuture;
    if (onSuccess == null && onFailure == null) {
      return await block(storage);
    }

    try {
      final value = await block(storage);
      final futureOrVoid = onSuccess?.call(value, storage);
      if (futureOrVoid is Future<void>) {
        await futureOrVoid;
      }
      return value;
    } catch (e, s) {
      final futureOrVoid = onFailure?.call(RxStorageError(e, s), storage);
      if (futureOrVoid is Future<void>) {
        await futureOrVoid;
      }
      rethrow;
    }
  }

  /// Invalidates [keys]. Pass null to invalidate all keys.
  ///
  /// Pass [diagnostics] to include them in a [KeysChangedEvent], or null
  /// to skip that event. Observers read their values from storage.
  @protected
  @nonVirtual
  void sendChange({
    required Iterable<Key>? keys,
    required List<KeyAndValue<Key, Object?>>? diagnostics,
  }) {
    if (_isDisposing) {
      return;
    }

    try {
      _changesSubject.add((
        keys: keys == null ? null : Set.unmodifiable(keys),
        diagnostics:
            diagnostics == null ? null : List.unmodifiable(diagnostics),
      ));
    } on StateError {
      assert(_debugAssertNotDisposed());
    }
  }

  /// Log event if logging is enabled.
  @protected
  @nonVirtual
  void logIfEnabled(
      RxStorageLoggerEvent<Key, Options> Function() eventProducer) {
    if (!_isLogEnabled) {
      return;
    }

    final event = eventProducer();
    // The producer can synchronously dispose this storage.
    if (_isLogEnabled) {
      _publishLog(event);
    }
  }

  /// Enqueue writing task to a [AsyncQueue].
  @protected
  @nonVirtual
  Future<T> enqueueWritingTask<T>(Key? key, AsyncQueueBlock<T> block) =>
      _enqueueWritingTask(key ?? this, block);

  //
  // Get and set methods (implements [Storage])
  //

  @nonVirtual
  @override
  Future<bool> containsKey(Key key, [Options? options]) async {
    assert(_debugAssertNotDisposed());

    return await _useStorage((s) => s.containsKey(key, options));
  }

  @nonVirtual
  @override
  Future<T?> read<T extends Object>(Key key, Decoder<T?> decoder,
      [Options? options]) {
    assert(_debugAssertNotDisposed());

    return useStorageWithHandlers(
      (s) => s.read(key, decoder, options),
      (value, _) {
        if (_isLogEnabled) {
          _publishLog(
              ReadValueSuccessEvent(KeyAndValue(key, value, T), options));
        }
      },
      (error, _) {
        if (_isLogEnabled) {
          _publishLog(ReadValueFailureEvent(key, T, error, options));
        }
      },
    );
  }

  @nonVirtual
  @override
  Future<Map<Key, Object?>> readAll(EntryDecoder<Key> decoder,
      [Options? options]) {
    assert(_debugAssertNotDisposed());

    return useStorageWithHandlers(
      (s) => s.readAll(decoder, options),
      (value, _) {
        if (_isLogEnabled) {
          _publishLog(
              ReadAllSuccessEvent(value.toListOfKeyAndValues(), options));
        }
      },
      (error, _) {
        if (_isLogEnabled) {
          _publishLog(ReadAllFailureEvent(error, options));
        }
      },
    );
  }

  @nonVirtual
  @override
  Future<void> clear([Options? options]) {
    assert(_debugAssertNotDisposed());

    return _enqueueWritingTask(this, () async {
      // Keep the pre-clear key list for the existing KeysChangedEvent payload.
      final keys =
          (await _useStorage((s) => s.readAll((_, raw) => raw, options))).keys;

      return await useStorageWithHandlers(
        (s) => s.clear(options),
        (_, __) {
          sendChange(
            keys: null,
            diagnostics: [for (final key in keys) KeyAndValue(key, null, Null)],
          );

          if (_isLogEnabled) {
            _publishLog(ClearSuccessEvent(options));
          }
        },
        (error, _) {
          if (_isLogEnabled) {
            _publishLog(ClearFailureEvent(error, options));
          }
        },
      );
    });
  }

  @nonVirtual
  @override
  Future<void> remove(Key key, [Options? options]) {
    assert(_debugAssertNotDisposed());

    return _enqueueWritingTask(key, () {
      return useStorageWithHandlers(
        (s) => s.remove(key, options),
        (_, __) {
          sendChange(keys: [key], diagnostics: [KeyAndValue(key, null, Null)]);

          if (_isLogEnabled) {
            _publishLog(RemoveSuccessEvent(key, options));
          }
        },
        (error, _) {
          if (_isLogEnabled) {
            _publishLog(RemoveFailureEvent(key, options, error));
          }
        },
      );
    });
  }

  @nonVirtual
  @override
  Future<void> write<T extends Object>(Key key, T? value, Encoder<T?> encoder,
      [Options? options]) {
    assert(_debugAssertNotDisposed());

    return _enqueueWritingTask(key,
        () => _writeWithoutSynchronization<T>(key, value, encoder, options));
  }

  //
  // Transactional updates (implements [TransactionalStorage])
  //

  @experimental
  @nonVirtual
  @override
  Future<void> update<T extends Object>({
    required Key key,
    required Decoder<T?> decoder,
    required Transformer<T?> transformer,
    required Encoder<T?> encoder,
    Options? options,
  }) {
    assert(_debugAssertNotDisposed());

    return _enqueueWritingTask<void>(
      key,
      () async {
        // Read
        final value = await read<T>(key, decoder, options);

        // Modify
        final futureOr = transformer(value);
        final transformed = futureOr is Future<T?> ? await futureOr : futureOr;

        // Write
        await _writeWithoutSynchronization(key, transformed, encoder, options);
      },
    );
  }

  //
  // Get streams (implements [RxStorage])
  //

  @nonVirtual
  @override
  Stream<T?> observe<T extends Object>(Key key, Decoder<T?> decoder,
      [Options? options]) {
    assert(_debugAssertNotDisposed());

    final stream = _changesSubject
        .toSingleSubscriptionStream()
        .where((change) => change.keys?.contains(key) ?? true)
        .mapTo<void>(null)
        .startWith(null)
        .asyncMap((_) => _useStorage((s) => s.read<T>(key, decoder, options)));

    return _isLogEnabled
        ? stream.doOn(
            data: (value) => _isLogEnabled
                ? _publishLog(OnDataStreamEvent(KeyAndValue(key, value, T)))
                : null,
            error: (e, s) => _isLogEnabled
                ? _publishLog(OnErrorStreamEvent(RxStorageError(e, s)))
                : null,
          )
        : stream;
  }

  @nonVirtual
  @override
  Stream<Map<Key, Object?>> observeAll(EntryDecoder<Key> decoder,
      [Options? options]) {
    assert(_debugAssertNotDisposed());

    return _changesSubject
        .toSingleSubscriptionStream()
        .mapTo<void>(null)
        .startWith(null)
        .asyncMap((_) => _useStorage((s) => s.readAll(decoder, options)));
  }

  @nonVirtual
  @override
  Future<void> dispose() => _disposeMemo.runOnce(
        () => Future.wait([
          _bag.dispose(),
          ..._writeQueueResources.values.map((q) => q.dispose())
        ])
            .then((_) => _writeQueueResources.clear())
            .then((_) => _onDispose?.call()),
      );
}

/// Scope function extension
extension _ScopeFunctionExtension<T> on T {
  /// Returns result from calling [f].
  @pragma('vm:prefer-inline')
  @pragma('dart2js:tryInline')
  R let<R>(R Function(T) block) => block(this);
}
