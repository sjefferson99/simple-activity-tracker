import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../domain/training_plans/training_plan.dart';
import '../../domain/training_plans/training_plan_selection.dart';

final trainingPlanStoreProvider = Provider<TrainingPlanStore>((ref) => TrainingPlanStore());

/// What the phone keeps about training plans (issue #312, §4.3).
class TrainingPlanLocalState {
  /// Whose [cache] it is (server URL and account), so another server's or
  /// account's plans are never shown.
  final String? cacheOwner;

  /// The last `GET /training-plans` response, as it came.
  final Map<String, dynamic>? cache;
  final DateTime? cachedAt;

  /// Ticks and unchecks waiting to be sent, in order.
  final List<PendingTick> queue;

  /// What became of queued writes the server wouldn't take, to tell the
  /// user once.
  final List<String> notices;

  /// The run the next activity is for, if one was picked.
  final TrainingPlanSelection? selection;

  const TrainingPlanLocalState({
    this.cacheOwner,
    this.cache,
    this.cachedAt,
    this.queue = const [],
    this.notices = const [],
    this.selection,
  });

  static const empty = TrainingPlanLocalState();

  TrainingPlanLocalState copyWith({
    String? cacheOwner,
    Map<String, dynamic>? cache,
    DateTime? cachedAt,
    bool clearCache = false,
    List<PendingTick>? queue,
    List<String>? notices,
    TrainingPlanSelection? selection,
    bool clearSelection = false,
  }) => TrainingPlanLocalState(
    cacheOwner: clearCache ? null : (cacheOwner ?? this.cacheOwner),
    cache: clearCache ? null : (cache ?? this.cache),
    cachedAt: clearCache ? null : (cachedAt ?? this.cachedAt),
    queue: queue ?? this.queue,
    notices: notices ?? this.notices,
    selection: clearSelection ? null : (selection ?? this.selection),
  );

  Map<String, Object?> toJson() => {
    'cacheOwner': cacheOwner,
    'cache': cache,
    'cachedAt': cachedAt?.toUtc().toIso8601String(),
    'queue': [for (final op in queue) op.toJson()],
    'notices': notices,
    'selection': selection?.toJson(),
  };

  /// Anything unreadable is dropped rather than failing: at worst the
  /// cache is fetched again.
  factory TrainingPlanLocalState.fromJson(Map<String, dynamic> json) {
    final cache = json['cache'];
    final queue = json['queue'];
    final notices = json['notices'];
    return TrainingPlanLocalState(
      cacheOwner: json['cacheOwner'] as String?,
      cache: cache is Map<String, dynamic> ? cache : null,
      cachedAt: DateTime.tryParse('${json['cachedAt']}'),
      queue: [
        if (queue is List)
          for (final op in queue) ?PendingTick.fromJson(op),
      ],
      notices: [
        if (notices is List)
          for (final n in notices)
            if (n is String) n,
      ],
      selection: TrainingPlanSelection.fromJson(json['selection']),
    );
  }
}

/// One JSON file in the app's documents folder, written whole with the
/// same write-temp-then-rename as run records, so a crash mid-write leaves
/// the previous version. Updates are serialised, so two writers (the replay
/// and a tap on the screen) never lose each other's change.
class TrainingPlanStore {
  /// Tests only: where to keep the file instead of the documents folder.
  final String? _dirOverride;

  /// Tests only: keep nothing on disk.
  final bool _inMemory;

  TrainingPlanStore({String? dirOverride}) : _dirOverride = dirOverride, _inMemory = false;

  TrainingPlanStore.inMemory() : _dirOverride = null, _inMemory = true;

  Future<void> _lock = Future.value();
  TrainingPlanLocalState? _memory;

  Future<File> _file() async {
    final dir = _dirOverride ?? (await getApplicationDocumentsDirectory()).path;
    await Directory(dir).create(recursive: true);
    return File('$dir/training_plans.json');
  }

  Future<TrainingPlanLocalState> read() {
    final memory = _memory;
    if (memory != null) return Future.value(memory);
    return _serialised(_load);
  }

  /// Applies [change] to the current state and writes it.
  Future<TrainingPlanLocalState> update(
    TrainingPlanLocalState Function(TrainingPlanLocalState) change,
  ) => _serialised(() async {
    final next = change(await _load());
    if (_inMemory) return _memory = next;
    final file = await _file();
    final temp = File('${file.path}.tmp');
    await temp.writeAsString(jsonEncode(next.toJson()), flush: true);
    await temp.rename(file.path);
    _memory = next;
    return next;
  });

  Future<TrainingPlanLocalState> _load() async {
    final memory = _memory;
    if (memory != null) return memory;
    var state = TrainingPlanLocalState.empty;
    if (_inMemory) return _memory = state;
    try {
      final file = await _file();
      if (await file.exists()) {
        final json = jsonDecode(await file.readAsString());
        if (json is Map<String, dynamic>) state = TrainingPlanLocalState.fromJson(json);
      }
    } on Object {
      // Unreadable: start again (the cache is fetched again; a lost queue
      // is the worst case, and only after a corrupt write).
    }
    _memory = state;
    return state;
  }

  Future<T> _serialised<T>(Future<T> Function() action) {
    final result = _lock.then((_) => action());
    _lock = result.then<void>((_) {}, onError: (_) {});
    return result;
  }
}
