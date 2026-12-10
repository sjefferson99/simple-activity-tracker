/// Named paces (issue #277, docs/RUN-PACES-PLAN.md): the user's four core
/// paces and a run plan's own named paces. A split's target can name one
/// instead of holding a number; the number is filled in from these.
library;

/// The four core paces, set in Settings. [key] is the wire and storage name.
enum CorePace {
  walk('walk', 'Walk'),
  slowRun('slow_run', 'Slow run'),
  fastRun('fast_run', 'Fast run'),
  sprint('sprint', 'Sprint');

  final String key;
  final String label;

  const CorePace(this.key, this.label);

  /// The core pace a stored name means, or null for a run plan pace.
  static CorePace? fromKey(String? key) {
    for (final pace in values) {
      if (pace.key == key) return pace;
    }
    return null;
  }
}

/// Most paces one run plan may define, and the longest name (as the server).
const int runPacesMax = 20;
const int paceNameMaxLength = 40;

/// How a pace name reads: a core pace's label, else the name itself.
String paceLabel(String name) => CorePace.fromKey(name)?.label ?? name;

/// The user's core paces in m/s; an unset one is absent.
class CorePaces {
  final Map<CorePace, double> _values;

  const CorePaces._(this._values);

  static const CorePaces none = CorePaces._({});

  /// [values] with anything not a finite, positive speed left out.
  factory CorePaces(Map<CorePace, double?> values) => CorePaces._(
    Map.unmodifiable({
      for (final MapEntry(:key, :value) in values.entries)
        if (_validSpeed(value)) key: value!,
    }),
  );

  /// Read tolerantly from the wire or storage: `{"walk": 1.67, ...}`.
  /// Unknown keys and anything that isn't a positive number are ignored.
  factory CorePaces.fromJson(Object? json) {
    if (json is! Map) return none;
    return CorePaces({
      for (final pace in CorePace.values)
        pace: switch (json[pace.key]) {
          final num value => value.toDouble(),
          _ => null,
        },
    });
  }

  double? of(CorePace pace) => _values[pace];

  bool get isEmpty => _values.isEmpty;

  /// A copy with [pace] set to [mps], or cleared with null.
  CorePaces withValue(CorePace pace, double? mps) =>
      CorePaces({for (final p in CorePace.values) p: p == pace ? mps : of(p)});

  /// All four keys, null where unset: the PATCH body replaces them all.
  Map<String, double?> toJson() => {for (final pace in CorePace.values) pace.key: of(pace)};

  @override
  bool operator ==(Object other) =>
      other is CorePaces && CorePace.values.every((p) => other.of(p) == of(p));

  @override
  int get hashCode => Object.hashAll(CorePace.values.map(of));
}

bool _validSpeed(double? mps) => mps != null && mps.isFinite && mps > 0;

/// One of a run plan's own named paces.
class RunPace {
  final String name;
  final double targetMps;

  const RunPace({required this.name, required this.targetMps});

  Map<String, Object?> toJson() => {'name': name, 'target_mps': targetMps};

  /// Null for anything malformed.
  static RunPace? fromJson(Object? json) {
    if (json is! Map) return null;
    final name = json['name'];
    final target = json['target_mps'];
    if (name is! String || name.trim().isEmpty || target is! num) return null;
    if (!_validSpeed(target.toDouble())) return null;
    return RunPace(name: name.trim(), targetMps: target.toDouble());
  }

  RunPace copyWith({String? name, double? targetMps}) =>
      RunPace(name: name ?? this.name, targetMps: targetMps ?? this.targetMps);

  @override
  bool operator ==(Object other) =>
      other is RunPace && other.name == name && other.targetMps == targetMps;

  @override
  int get hashCode => Object.hash(name, targetMps);
}

/// Why [name] can't be a run plan pace's name, or null when it can. [others]
/// are the run plan's other pace names. Same rules as the server: 1–40
/// characters, not a core pace's key or label, unique ignoring case.
String? paceNameError(String name, Iterable<String> others) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return 'Give the pace a name';
  if (trimmed.length > paceNameMaxLength) {
    return 'At most $paceNameMaxLength characters';
  }
  final lower = trimmed.toLowerCase();
  for (final pace in CorePace.values) {
    if (lower == pace.key || lower == pace.label.toLowerCase()) {
      return '"${pace.label}" is a core pace, set in Settings';
    }
  }
  if (others.any((other) => other.trim().toLowerCase() == lower)) {
    return 'This run plan already has a pace with that name';
  }
  return null;
}

/// The number a pace name stands for: a core pace from [core], else the run
/// plan pace of that name from [runPaces]. Null when it isn't set or isn't
/// defined.
double? paceValue(String name, CorePaces core, List<RunPace> runPaces) {
  final corePace = CorePace.fromKey(name);
  if (corePace != null) return core.of(corePace);
  for (final pace in runPaces) {
    if (pace.name == name) return pace.targetMps;
  }
  return null;
}

/// Why a run plan can't start with the paces it names (P4): one message per
/// missing pace, in the order first used. Empty when every name resolves.
List<String> missingPaceMessages(
  Iterable<String> usedNames,
  CorePaces core,
  List<RunPace> runPaces,
) {
  final messages = <String>[];
  final seen = <String>{};
  for (final name in usedNames) {
    if (!seen.add(name)) continue;
    if (paceValue(name, core, runPaces) != null) continue;
    final corePace = CorePace.fromKey(name);
    messages.add(
      corePace != null
          ? 'Set your ${corePace.label} pace in Settings'
          : 'This run plan uses a pace called "$name" that it doesn\'t define',
    );
  }
  return messages;
}
