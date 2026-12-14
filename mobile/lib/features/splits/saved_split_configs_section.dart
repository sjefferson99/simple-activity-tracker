import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/api/api_client.dart';
import '../../core/api/api_exception.dart';
import '../../core/api/dto/split_config_dto.dart';
import '../../core/auth/auth_state.dart';
import '../../core/auth/auth_state_controller.dart';
import '../../core/tracking/split_plan_controller.dart';
import '../../core/version/api_compat.dart';
import '../../domain/tracking/split_plan.dart';
import '../../domain/tracking/split_preference.dart';
import '../settings/settings_screen.dart';
import 'split_library_screen.dart';

/// The signed-in server credentials a saved-configs call needs, or null when
/// not signed in / no server configured — used by both sections below to
/// decide whether to show their real content or a "sign in" prompt.
class _ServerCreds {
  final String baseUrl;
  final String token;

  const _ServerCreds({required this.baseUrl, required this.token});
}

_ServerCreds? _credsFrom(AsyncValue<AuthState> authState) {
  final auth = authState.value;
  if (auth == null) return null;
  final baseUrl = auth.serverUrl;
  final token = auth.token;
  if (baseUrl == null || token == null) return null;
  return _ServerCreds(baseUrl: baseUrl, token: token);
}

/// Saved split configs arrived in server v1.2.4, which is still API level 0,
/// so the app can't gate on the level — a 404 from the list/save endpoint
/// means "this server is too old", not a failure (docs/VERSIONING.md §3.2).
/// Only for those two calls: a 404 from delete means the config is gone.
String _describeConfigsError(Object error) {
  if (error is ApiRejectedException && error.statusCode == 404) {
    return 'this server is too old for saved run plans — update the server to use them.';
  }
  return error is ApiException ? error.message : '$error';
}

/// Fetches the signed-in user's saved split configs fresh every time it's
/// read — never cached locally (docs/SPLIT-CONFIGS-PLAN.md O3), same
/// reasoning as [activityDetailProvider]. `autoDispose` so leaving the
/// screen and coming back re-fetches rather than showing a stale list.
final _savedSplitConfigsProvider =
    FutureProvider.autoDispose<List<SplitConfigDto>>((ref) async {
      final auth = await ref.watch(authStateControllerProvider.future);
      final baseUrl = auth.serverUrl;
      final token = auth.token;
      if (baseUrl == null || token == null) {
        return const [];
      }
      final configs = await ref
          .read(apiClientProvider)
          .listSplitConfigs(baseUrl: baseUrl, token: token);
      // A fetch superseded meanwhile (invalidated, e.g. by a save) may
      // predate a config that was just remembered: only the latest fetch
      // reconciles. (Riverpod would also throw on this unmounted ref.)
      if (ref.mounted) await _reconcileLoadedConfig(ref, configs);
      return configs;
    });

/// Keeps the remembered "loaded from" config (issue #256) in step with the
/// server: renamed or moved on the web updates it, gone (deleted, or a
/// different server or account) forgets it, so Save is never offered for a
/// config that isn't there.
Future<void> _reconcileLoadedConfig(Ref ref, List<SplitConfigDto> configs) async {
  final loaded = ref.read(loadedSplitConfigProvider);
  if (loaded == null) return;
  final match = configs.where((c) => c.id == loaded.id && _saveable(c)).firstOrNull;
  final current = match == null ? null : _loadedFrom(match);
  if (current == loaded) return;
  await ref.read(loadedSplitConfigProvider.notifier).set(current);
}

/// Whether Save can write back to [config]: an own config, or a template a
/// newer server lets the user change in place (issue #298).
bool _saveable(SplitConfigDto config) => !config.readOnly || config.customisable;

LoadedSplitConfig _loadedFrom(SplitConfigDto config) => LoadedSplitConfig(
  id: config.id,
  name: config.name,
  folder: config.folderName,
  template: config.isTemplate,
  modified: config.modified,
);

/// Re-fetches the saved split configs list from the server — used by the
/// Splits screen's pull-to-refresh gesture (`RefreshIndicator`) so "reload
/// from server" isn't limited to the small in-section retry icon shown on
/// error. Awaiting the invalidated provider's `.future` lets the
/// RefreshIndicator's spinner stay up for the actual duration of the
/// refetch, not just until the invalidation itself returns.
Future<void> refreshSavedSplitConfigs(WidgetRef ref) {
  ref.invalidate(_savedSplitConfigsProvider);
  ref.invalidate(_serverApiLevelProvider);
  return ref.read(_savedSplitConfigsProvider.future);
}

/// The signed-in server's API level, which decides whether the split
/// library (folders, the Library screen; issue #143) is offered. Level 0
/// when not signed in or it can't be fetched: the section then works
/// exactly as it does against an older server.
final _serverApiLevelProvider = FutureProvider.autoDispose<int>((ref) async {
  final auth = await ref.watch(authStateControllerProvider.future);
  final baseUrl = auth.serverUrl;
  final token = auth.token;
  if (baseUrl == null || token == null) return kLegacyServerApiLevel;
  try {
    return await _serverApiLevel(ref.read(apiClientProvider), baseUrl, token);
  } on ApiException {
    return kLegacyServerApiLevel;
  }
});

bool _hasLibrary(WidgetRef ref) =>
    (ref.watch(_serverApiLevelProvider).value ?? kLegacyServerApiLevel) >=
    ApiLevels.splitLibrary;

/// "Load from saved", "Save" and "Save as..." — issues #126 and #256.
/// Picking a saved config copies its plan into the current one
/// (SplitPlanController) and remembers which of the user's own configs it
/// came from ([loadedSplitConfigProvider]), so Save can update that config
/// after the plan is tweaked. Save as… always makes a new one (or replaces
/// a same-named one, after asking).
class SavedSplitConfigsSection extends ConsumerWidget {
  const SavedSplitConfigsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final authState = ref.watch(authStateControllerProvider);
    final creds = _credsFrom(authState);

    final hasLibrary = creds != null && _hasLibrary(ref);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text('Saved run plans', style: Theme.of(context).textTheme.titleMedium),
            ),
            if (hasLibrary)
              TextButton.icon(
                onPressed: () async {
                  await Navigator.of(
                    context,
                  ).push(MaterialPageRoute(builder: (_) => const SplitLibraryScreen()));
                  ref.invalidate(_savedSplitConfigsProvider);
                },
                icon: const Icon(Icons.library_books_outlined),
                label: const Text('Library'),
              ),
          ],
        ),
        const SizedBox(height: 8),
        if (creds == null)
          TextButton(
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute(builder: (_) => const SettingsScreen())),
            child: const Text('Sign in to load or save run plans'),
          )
        else ...[
          const _LoadFromSavedList(),
          const SizedBox(height: 12),
          const _SaveButtons(),
        ],
      ],
    );
  }
}

class _LoadFromSavedList extends ConsumerWidget {
  const _LoadFromSavedList();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final configs = ref.watch(_savedSplitConfigsProvider);

    return configs.when(
      loading: () => const Padding(
        padding: EdgeInsets.symmetric(vertical: 8),
        child: LinearProgressIndicator(),
      ),
      error: (error, _) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            Expanded(
              child: Text(
                'Could not load saved run plans: ${_describeConfigsError(error)}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
            IconButton(
              icon: const Icon(Icons.refresh),
              tooltip: 'Retry',
              onPressed: () => ref.invalidate(_savedSplitConfigsProvider),
            ),
          ],
        ),
      ),
      data: (list) {
        if (list.isEmpty) {
          return const Padding(
            padding: EdgeInsets.symmetric(vertical: 4),
            child: Text(
              'No saved run plans yet — build one below, then Save as…',
            ),
          );
        }
        final groups = groupSplitConfigs(list);
        // An older server has no folders or templates: the flat list, as before.
        if (groups.length == 1 && groups.single.title == null) {
          return Column(children: [for (final config in list) _tile(context, ref, config)]);
        }
        return Column(
          children: [
            for (final group in groups)
              ExpansionTile(
                key: PageStorageKey('split-group-${group.key}'),
                tilePadding: EdgeInsets.zero,
                childrenPadding: const EdgeInsets.only(left: 8),
                initiallyExpanded: !group.isTemplate,
                title: Text(group.title ?? 'My run plans'),
                subtitle: Text(
                  [
                    '${group.configs.length} run plan${group.configs.length == 1 ? '' : 's'}',
                    if (group.sourceName != null) 'templates from ${group.sourceName}',
                  ].join(' · '),
                ),
                children: [for (final config in group.configs) _tile(context, ref, config)],
              ),
          ],
        );
      },
    );
  }

  Widget _tile(BuildContext context, WidgetRef ref, SplitConfigDto config) => ListTile(
    contentPadding: EdgeInsets.zero,
    dense: true,
    title: Row(
      children: [
        Flexible(child: Text(config.name, overflow: TextOverflow.ellipsis)),
        if (config.modified) ...[const SizedBox(width: 6), const TemplateModifiedBadge()],
      ],
    ),
    subtitle: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          config.isTemplate && !config.modified
              ? 'Template · ${_summarize(config.plan)}'
              : _summarize(config.plan),
        ),
        // Issue #298: the notes the web shows too.
        if (config.originalUpdated)
          const Text('The original has been updated since you changed it.'),
        if (config.templateNote != null) Text(config.templateNote!),
      ],
    ),
    trailing: config.customisable
        ? _TemplateActions(config: config, onLoad: () => _load(context, ref, config))
        : const Icon(Icons.download_outlined),
    onTap: () => _load(context, ref, config),
  );

  Future<void> _load(BuildContext context, WidgetRef ref, SplitConfigDto config) async {
    // A template from an older server is load-only, so there's nothing for
    // Save to update. A newer one saves the changes on top of it (#298).
    await ref
        .read(splitPlanControllerProvider.notifier)
        .load(config.plan, source: _saveable(config) ? _loadedFrom(config) : null);
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Loaded "${config.name}"')));
    }
  }

  String _summarize(SplitPlan plan) {
    if (plan.isCustom) {
      final count = plan.customSplits.length;
      return 'Custom, $count split${count == 1 ? '' : 's'}';
    }
    final unit = switch (plan.base.kind) {
      SplitKind.distanceKm => 'km',
      SplitKind.distanceMi => 'mi',
      SplitKind.timeMin => 'min',
    };
    return 'Rolling, every ${plan.base.value} $unit'
        '${plan.rollingTargetSpeedMps != null ? ' with a target' : ''}';
  }
}

/// "Template, modified" (issue #298): a template with the user's changes
/// saved on top of its original, as the web marks it.
class TemplateModifiedBadge extends StatelessWidget {
  const TemplateModifiedBadge({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: scheme.tertiaryContainer,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        'Template, modified',
        style: Theme.of(
          context,
        ).textTheme.labelSmall?.copyWith(color: scheme.onTertiaryContainer),
      ),
    );
  }
}

enum _TemplateAction { load, reset, copyOriginal, copyCurrent }

/// A template's menu (issue #298): Load, and like the web, Reset to
/// original and Copy current once it's modified, and Copy (the original).
class _TemplateActions extends ConsumerWidget {
  final SplitConfigDto config;
  final Future<void> Function() onLoad;

  const _TemplateActions({required this.config, required this.onLoad});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return PopupMenuButton<_TemplateAction>(
      tooltip: 'Template actions',
      icon: const Icon(Icons.more_vert),
      onSelected: (action) => switch (action) {
        _TemplateAction.load => onLoad(),
        _TemplateAction.reset => _reset(context, ref),
        _TemplateAction.copyOriginal => _copy(context, ref, original: true),
        _TemplateAction.copyCurrent => _copy(context, ref, original: false),
      },
      itemBuilder: (_) => [
        const PopupMenuItem(value: _TemplateAction.load, child: Text('Load')),
        if (config.modified)
          const PopupMenuItem(value: _TemplateAction.reset, child: Text('Reset to original')),
        PopupMenuItem(
          value: _TemplateAction.copyOriginal,
          child: Text(config.modified ? 'Copy original' : 'Copy'),
        ),
        if (config.modified)
          const PopupMenuItem(value: _TemplateAction.copyCurrent, child: Text('Copy current')),
      ],
    );
  }

  Future<_ServerCreds?> _creds(WidgetRef ref) async =>
      _credsFrom(AsyncData(await ref.read(authStateControllerProvider.future)));

  void _snack(BuildContext context, String message) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _reset(BuildContext context, WidgetRef ref) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Reset to original?'),
        content: Text(
          'Your changes to "${config.name}" will be lost, and it goes back to the '
          'template "${config.originalName ?? config.name}" as its repo has it.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Reset'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final creds = await _creds(ref);
    if (creds == null) return;
    try {
      final reset = await ref
          .read(apiClientProvider)
          .resetSplitConfig(baseUrl: creds.baseUrl, token: creds.token, configId: config.id);
      // Save keeps pointing at it, now unmodified; the plan being edited
      // stays as it is until the template is loaded again.
      if (ref.read(loadedSplitConfigProvider)?.id == config.id) {
        await ref.read(loadedSplitConfigProvider.notifier).set(_loadedFrom(reset));
      }
      ref.invalidate(_savedSplitConfigsProvider);
      if (context.mounted) _snack(context, 'Reset "${reset.name}" to the original');
    } on Object catch (e) {
      if (context.mounted) {
        _snack(context, 'Could not reset: ${e is ApiException ? e.message : e}');
      }
    }
  }

  Future<void> _copy(BuildContext context, WidgetRef ref, {required bool original}) async {
    final creds = await _creds(ref);
    if (creds == null) return;
    try {
      final copy = await ref
          .read(apiClientProvider)
          .copySplitConfig(
            baseUrl: creds.baseUrl,
            token: creds.token,
            configId: config.id,
            original: original,
          );
      ref.invalidate(_savedSplitConfigsProvider);
      if (context.mounted) _snack(context, 'Copied as "${copy.name}" to My run plans');
    } on Object catch (e) {
      if (context.mounted) {
        _snack(context, 'Could not copy: ${e is ApiException ? e.message : e}');
      }
    }
  }
}

/// One group in the saved-config picker (issue #143).
class SplitConfigGroup {
  /// Null for the user's own configs that aren't in a folder.
  final String? title;
  final String? sourceName;
  final List<SplitConfigDto> configs;

  const SplitConfigGroup({required this.title, required this.configs, this.sourceName});

  bool get isTemplate => sourceName != null;

  String get key => '${sourceName ?? ''}/${title ?? ''}';
}

/// Own configs first (unfiled, then by folder), then templates by repo and
/// folder, each in natural order ("week 2" before "week 10"). A list with
/// no folders or templates (an older server) is one untitled group.
List<SplitConfigGroup> groupSplitConfigs(List<SplitConfigDto> configs) {
  final own = <String?, List<SplitConfigDto>>{};
  final templates = <(String, String), List<SplitConfigDto>>{};
  for (final config in configs) {
    if (config.isTemplate) {
      final key = (config.sourceName ?? 'Templates', config.folderName ?? 'General');
      templates.putIfAbsent(key, () => []).add(config);
    } else {
      own.putIfAbsent(config.folderName, () => []).add(config);
    }
  }
  int byName(SplitConfigDto a, SplitConfigDto b) => naturalCompare(a.name, b.name);
  final groups = <SplitConfigGroup>[
    if (own.containsKey(null)) SplitConfigGroup(title: null, configs: own[null]!..sort(byName)),
    for (final folder in own.keys.whereType<String>().toList()..sort(naturalCompare))
      SplitConfigGroup(title: folder, configs: own[folder]!..sort(byName)),
    for (final key in templates.keys.toList()
      ..sort((a, b) {
        final bySource = naturalCompare(a.$1, b.$1);
        return bySource != 0 ? bySource : naturalCompare(a.$2, b.$2);
      }))
      SplitConfigGroup(
        title: key.$2,
        sourceName: key.$1,
        configs: templates[key]!..sort(byName),
      ),
  ];
  return groups;
}

/// Case-insensitive, with runs of digits compared as numbers.
int naturalCompare(String a, String b) {
  final pattern = RegExp(r'\d+|\D+');
  final left = pattern.allMatches(a.toLowerCase()).map((m) => m[0]!).toList();
  final right = pattern.allMatches(b.toLowerCase()).map((m) => m[0]!).toList();
  for (var i = 0; i < left.length && i < right.length; i++) {
    final l = int.tryParse(left[i]);
    final r = int.tryParse(right[i]);
    final order = l != null && r != null ? l.compareTo(r) : left[i].compareTo(right[i]);
    if (order != 0) return order;
  }
  return left.length.compareTo(right.length);
}

/// The server's API level, decided per save (issue #233). If it can't be
/// fetched, assume level 0 and send the flat plan every server accepts.
Future<int> _serverApiLevel(ApiClient api, String baseUrl, String token) async {
  try {
    final info = await api.getServerInfo(baseUrl: baseUrl, token: token);
    return info.apiLevel;
  } on ApiUnauthorizedException {
    rethrow;
  } on ApiException {
    return kLegacyServerApiLevel;
  }
}

/// "Save" (issue #256), shown only when the current plan was loaded from one
/// of the user's own configs, and "Save as…".
class _SaveButtons extends ConsumerStatefulWidget {
  const _SaveButtons();

  @override
  ConsumerState<_SaveButtons> createState() => _SaveButtonsState();
}

class _SaveButtonsState extends ConsumerState<_SaveButtons> {
  bool _saving = false;

  @override
  Widget build(BuildContext context) {
    final loaded = ref.watch(loadedSplitConfigProvider);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (loaded != null) ...[
          Wrap(
            spacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                [
                  loaded.template
                      ? 'Loaded from template "${loaded.name}"'
                      : 'Loaded from "${loaded.name}"',
                  if (loaded.folder != null) 'in ${loaded.folder}',
                ].join(' '),
                style: Theme.of(context).textTheme.bodySmall,
              ),
              if (loaded.modified) const TemplateModifiedBadge(),
            ],
          ),
          if (loaded.template)
            Text(
              'Save keeps the original template: your changes are saved on top of it.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: 8),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            if (loaded != null)
              FilledButton.icon(
                onPressed: _saving ? null : () => _update(context, loaded),
                icon: const Icon(Icons.save),
                label: const Text('Save'),
              ),
            OutlinedButton.icon(
              onPressed: _saving ? null : () => _promptAndSave(context),
              icon: const Icon(Icons.save_as_outlined),
              label: const Text('Save as…'),
            ),
          ],
        ),
      ],
    );
  }

  Future<void> _promptAndSave(BuildContext context) async {
    final withFolder = _hasLibrary(ref);
    final answer = await showDialog<({String name, String? folder})>(
      context: context,
      builder: (_) => _SaveAsDialog(
        folders: withFolder ? _ownFolders() : null,
        initialFolder: ref.read(loadedSplitConfigProvider)?.folder,
      ),
    );
    if (answer == null || answer.name.trim().isEmpty) return;
    if (!context.mounted) return;
    await _save(context, answer.name.trim(), overwrite: false, folder: answer.folder);
  }

  /// The folders the user's own configs are filed in, for the Save as…
  /// dropdown (issue #257). Empty when the list hasn't loaded: the user
  /// can still pick the default or type a new folder.
  List<String> _ownFolders() {
    final configs = ref.read(_savedSplitConfigsProvider).value ?? const [];
    return {
      for (final c in configs)
        if (!c.isTemplate && c.folderName != null) c.folderName!,
    }.toList()..sort(naturalCompare);
  }

  /// The plan to send, shaped for the server's API level: repeat groups and
  /// target modes (issue #226) are only kept by a newer server, so ask it.
  /// Otherwise a folder only ever comes from a dialog that knew the server
  /// has the library, so that level stands in for asking again.
  Future<SplitConfigSaveRequestDto> _request(
    ApiClient api,
    String baseUrl,
    String token,
    String name, {
    bool overwrite = false,
    String? folder,
  }) async {
    final plan = ref.read(splitPlanControllerProvider);
    return SplitConfigSaveRequestDto(
      name: name,
      plan: plan,
      overwrite: overwrite,
      serverApiLevel:
          plan.hasRepeatBlocks ||
              plan.hasBoundTargets ||
              plan.targetsOnGap ||
              plan.usesPaces ||
              plan.hasHrTargets
          ? await _serverApiLevel(api, baseUrl, token)
          : folder != null
          ? ApiLevels.splitLibrary
          : kLegacyServerApiLevel,
      folder: folder,
    );
  }

  Future<_ServerCreds> _signedIn() async {
    final auth = await ref.read(authStateControllerProvider.future);
    final baseUrl = auth.serverUrl;
    final token = auth.token;
    if (baseUrl == null || token == null) {
      throw StateError('Not signed in');
    }
    return _ServerCreds(baseUrl: baseUrl, token: token);
  }

  void _showSaved(BuildContext context, SplitConfigSaveRequestDto request, String name) {
    // An older server keeps the splits but not how they're grouped.
    final note = request.plan.hasRepeatBlocks && !request.sendsLayout
        ? ' (without its repeat groups: this server is too old to store them)'
        : request.plan.usesPaces && !request.sendsPaces
        // Issue #277 (P7): the numbers are kept, the names aren't.
        ? ' (with numbers, not pace names: this server is too old to store them)'
        : '';
    _snack(context, 'Saved "$name"$note');
  }

  void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  /// Save (issue #256): writes the current plan over the config it was
  /// loaded from, keeping that config's name and folder. For a template
  /// (issue #298) that's the user's customisation of it; the repo's
  /// original is kept.
  Future<void> _update(BuildContext context, LoadedSplitConfig loaded) async {
    setState(() => _saving = true);
    try {
      final creds = await _signedIn();
      final api = ref.read(apiClientProvider);
      final request = await _request(api, creds.baseUrl, creds.token, loaded.name);
      if (request.losesHrTargets) {
        if (context.mounted) _snack(context, SplitConfigSaveRequestDto.hrTargetsUnsupportedMessage);
        return;
      }
      final saved = loaded.template
          ? await api.customiseSplitConfig(
              baseUrl: creds.baseUrl,
              token: creds.token,
              configId: loaded.id,
              request: request,
            )
          : await api.updateSplitConfigPlan(
              baseUrl: creds.baseUrl,
              token: creds.token,
              configId: loaded.id,
              request: request,
            );
      await ref.read(loadedSplitConfigProvider.notifier).set(_loadedFrom(saved));
      ref.invalidate(_savedSplitConfigsProvider);
      if (context.mounted) _showSaved(context, request, saved.name);
    } on ApiRejectedException catch (e) {
      if (e.statusCode == 404) {
        // Deleted since it was loaded (e.g. on the web): forget it.
        await ref.read(loadedSplitConfigProvider.notifier).set(null);
        ref.invalidate(_savedSplitConfigsProvider);
        if (context.mounted) {
          _snack(
            context,
            '"${loaded.name}" no longer exists on the server. Use Save as… to save it again.',
          );
        }
      } else if (e.statusCode == 409 && loaded.template && context.mounted) {
        // Issue #298 (T9): a modified template's name must be free, and an
        // older Copy kept the template's name. The phone can't rename, so
        // say how to get unstuck.
        _snack(
          context,
          'Could not save: another of your run plans is already called "${loaded.name}". '
          'Rename one of them on the web, or use Save as… to save a copy.',
        );
      } else if (context.mounted) {
        _snack(context, 'Could not save: ${e.message}');
      }
    } on Object catch (e) {
      if (context.mounted) {
        _snack(context, 'Could not save: ${e is ApiException ? e.message : e}');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _save(
    BuildContext context,
    String name, {
    required bool overwrite,
    String? folder,
  }) async {
    setState(() => _saving = true);
    try {
      final creds = await _signedIn();
      final api = ref.read(apiClientProvider);
      final request = await _request(
        api,
        creds.baseUrl,
        creds.token,
        name,
        overwrite: overwrite,
        folder: folder,
      );
      if (request.losesHrTargets) {
        if (context.mounted) _snack(context, SplitConfigSaveRequestDto.hrTargetsUnsupportedMessage);
        return;
      }
      final saved = await api.saveSplitConfig(
        baseUrl: creds.baseUrl,
        token: creds.token,
        request: request,
      );
      // The plan now matches the config just saved, so Save updates that.
      await ref.read(loadedSplitConfigProvider.notifier).set(_loadedFrom(saved));
      ref.invalidate(_savedSplitConfigsProvider);
      if (context.mounted) _showSaved(context, request, name);
    } on ApiRejectedException catch (e) {
      if (e.statusCode == 409 && context.mounted) {
        final replace = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Config already exists'),
            content: Text(
              'A run plan named "$name" already exists. Replace it?',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(true),
                child: const Text('Replace'),
              ),
            ],
          ),
        );
        if (replace == true && context.mounted) {
          await _save(context, name, overwrite: true, folder: folder);
          return;
        }
      } else if (context.mounted) {
        _snack(context, 'Could not save: ${_describeConfigsError(e)}');
      }
    } on Object catch (e) {
      if (context.mounted) {
        _snack(context, 'Could not save: ${e is ApiException ? e.message : e}');
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }
}

/// The "New folder…" choice in [_SaveAsDialog]'s dropdown. NUL can't be in
/// a folder name anyone types, so it can't clash with a real folder.
const _newFolderChoice = '\u0000new';

/// Asks for the name, and the folder when [folders] is given (a server
/// with folders, issue #143): a dropdown of the user's folders, the default
/// ("My splits", stored as no folder) and "New folder…", which shows a name
/// box (issue #257). Pops the name and the folder: null means "don't send
/// one" (an older server), blank means the default.
class _SaveAsDialog extends StatefulWidget {
  final List<String>? folders;
  final String? initialFolder;

  const _SaveAsDialog({required this.folders, this.initialFolder});

  @override
  State<_SaveAsDialog> createState() => _SaveAsDialogState();
}

class _SaveAsDialogState extends State<_SaveAsDialog> {
  final _name = TextEditingController();
  final _newFolder = TextEditingController();
  late String _folderChoice;

  @override
  void initState() {
    super.initState();
    final initial = widget.initialFolder;
    _folderChoice = initial != null && (widget.folders?.contains(initial) ?? false)
        ? initial
        : '';
  }

  @override
  void dispose() {
    _name.dispose();
    _newFolder.dispose();
    super.dispose();
  }

  String? get _folder {
    if (widget.folders == null) return null;
    return _folderChoice == _newFolderChoice ? _newFolder.text : _folderChoice;
  }

  void _submit() => Navigator.of(context).pop((name: _name.text, folder: _folder));

  @override
  Widget build(BuildContext context) {
    final folders = widget.folders;
    return AlertDialog(
      title: const Text('Save run plan as'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: _name,
            autofocus: true,
            decoration: const InputDecoration(labelText: 'Name'),
            onSubmitted: (_) => _submit(),
          ),
          if (folders != null) ...[
            DropdownButtonFormField<String>(
              key: const ValueKey('save-as-folder'),
              initialValue: _folderChoice,
              isExpanded: true,
              decoration: const InputDecoration(labelText: 'Folder'),
              items: [
                const DropdownMenuItem(value: '', child: Text('Default (My run plans)')),
                for (final folder in folders)
                  DropdownMenuItem(
                    value: folder,
                    child: Text(folder, overflow: TextOverflow.ellipsis),
                  ),
                const DropdownMenuItem(value: _newFolderChoice, child: Text('New folder…')),
              ],
              onChanged: (value) => setState(() => _folderChoice = value ?? ''),
            ),
            if (_folderChoice == _newFolderChoice)
              TextField(
                controller: _newFolder,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'New folder name'),
                onSubmitted: (_) => _submit(),
              ),
          ],
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(onPressed: _submit, child: const Text('Save')),
      ],
    );
  }
}
