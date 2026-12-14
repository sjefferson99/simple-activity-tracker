import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/test/test_flutter_secure_storage_platform.dart';
import 'package:flutter_secure_storage_platform_interface/flutter_secure_storage_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/api_client.dart';
import 'package:simple_activity_tracker/core/api/api_exception.dart';
import 'package:simple_activity_tracker/core/api/dto/server_info_dto.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/auth/auth_state.dart';
import 'package:simple_activity_tracker/core/auth/auth_state_controller.dart';
import 'package:simple_activity_tracker/core/tracking/split_plan_controller.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';
import 'package:simple_activity_tracker/domain/tracking/split_target.dart';
import 'package:simple_activity_tracker/features/splits/saved_split_configs_section.dart';
import 'package:simple_activity_tracker/features/splits/splits_screen.dart';

import '../../fakes/fake_api_client.dart';

class _SignedOutAuthController extends AuthStateController {
  @override
  Future<AuthState> build() async => AuthState.empty;
}

class _SignedInAuthController extends AuthStateController {
  @override
  Future<AuthState> build() async => const AuthState(
    serverUrl: 'https://example.com',
    token: 't',
    email: 'runner@example.com',
  );
}

SplitConfigDto _config(
  String name, {
  double? rollingTargetMps = 2.5,
  SplitKind kind = SplitKind.distanceKm,
}) => SplitConfigDto(
  id: name,
  name: name,
  plan: SplitPlan(
    base: SplitPreference(kind: kind, value: 1),
    rollingTargetSpeedMps: rollingTargetMps,
  ),
  createdAt: DateTime.utc(2026),
  updatedAt: DateTime.utc(2026),
);

Future<void> _pumpSignedIn(
  WidgetTester tester,
  FakeApiClient fakeApiClient,
) async {
  FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
  await tester.pumpWidget(
    ProviderScope(
      overrides: [
        authStateControllerProvider.overrideWith(_SignedInAuthController.new),
        apiClientProvider.overrideWithValue(fakeApiClient),
      ],
      child: const MaterialApp(home: SplitsScreen()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'pulling down on the Splits screen reloads saved configs from the server',
    (tester) async {
      var listCallCount = 0;
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async {
          listCallCount++;
          return listCallCount == 1
              ? [_config('First')]
              : [_config('Second', rollingTargetMps: null)];
        };
      await _pumpSignedIn(tester, fake);

      expect(listCallCount, 1);
      expect(find.text('First'), findsOneWidget);

      // Pull-to-refresh: a downward fling on the scroll view, same gesture
      // RefreshIndicator's own tests use to trigger it in widget tests.
      await tester.fling(find.byType(SingleChildScrollView).first, const Offset(0, 300), 1000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();

      expect(listCallCount, 2);
      expect(find.text('Second'), findsOneWidget);
      expect(find.text('First'), findsNothing);
    },
  );

  testWidgets('signed out shows a sign-in prompt, not the picker', (
    tester,
  ) async {
    FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform(
      {},
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          authStateControllerProvider.overrideWith(
            _SignedOutAuthController.new,
          ),
          apiClientProvider.overrideWithValue(FakeApiClient()),
        ],
        child: const MaterialApp(home: SplitsScreen()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sign in to load or save run plans'), findsOneWidget);
    expect(find.text('Save as…'), findsNothing);
  });

  testWidgets('signed in with no saved configs shows the empty state', (
    tester,
  ) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [];
    await _pumpSignedIn(tester, fake);

    expect(find.textContaining('No saved run plans yet'), findsOneWidget);
    expect(find.text('Save as…'), findsOneWidget);
  });

  testWidgets('lists saved configs with a summary line', (tester) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [_config('5k tempo'), _config('Easy run', rollingTargetMps: null)];
    await _pumpSignedIn(tester, fake);

    expect(find.text('5k tempo'), findsOneWidget);
    expect(find.text('Easy run'), findsOneWidget);
    expect(
      find.textContaining('Rolling, every 1 km with a target'),
      findsOneWidget,
    );
    expect(find.textContaining('Rolling, every 1 km'), findsWidgets);
  });

  testWidgets('a custom plan is summarized by split count', (tester) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [
            SplitConfigDto(
              id: 'c1',
              name: 'Intervals',
              plan: const SplitPlan(
                base: SplitPreference(kind: SplitKind.timeMin, value: 1),
                customSplits: [
                  PlannedSplit(size: 90, targetSpeedMps: 4),
                  PlannedSplit(size: 60),
                ],
              ),
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          ];
    await _pumpSignedIn(tester, fake);

    expect(find.text('Custom, 2 splits'), findsOneWidget);
  });

  testWidgets('tapping a saved config loads it into the current plan', (
    tester,
  ) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [
            _config(
              '5k tempo',
              kind: SplitKind.distanceMi,
              rollingTargetMps: 3.0,
            ),
          ];
    await _pumpSignedIn(tester, fake);

    final container = ProviderScope.containerOf(
      tester.element(find.byType(SplitsScreen)),
    );
    expect(
      container.read(splitPlanControllerProvider).base.kind,
      SplitKind.distanceKm, // default, before loading
    );

    await tester.tap(find.text('5k tempo'));
    await tester.pumpAndSettle();

    final loaded = container.read(splitPlanControllerProvider);
    expect(loaded.base.kind, SplitKind.distanceMi);
    expect(loaded.rollingTargetSpeedMps, 3.0);
    expect(find.textContaining('Loaded "5k tempo"'), findsOneWidget);
  });

  group('repeat blocks (issue #233)', () {
    final reps =
        const SplitPlan(
          base: SplitPreference(kind: SplitKind.timeMin, value: 1),
        ).copyWith(
          customEntries: const [
            SingleSplitEntry(PlannedSplit(size: 600)),
            RepeatBlock(
              count: 3,
              splits: [
                PlannedSplit(size: 180, targetSpeedMps: 2.78),
                PlannedSplit(size: 120, targetSpeedMps: 1.94),
              ],
            ),
          ],
        );

    FakeApiClient fakeWithReps() => FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [
            SplitConfigDto(
              id: 'r',
              name: 'Reps',
              plan: reps,
              createdAt: DateTime.utc(2026),
              updatedAt: DateTime.utc(2026),
            ),
          ];

    Future<void> loadThenSave(WidgetTester tester) async {
      await tester.tap(find.text('Reps'));
      await tester.pumpAndSettle();
      // Clear the "Loaded" snackbar so the save's own one shows next.
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save as…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'Copy',
      );
      await tester.tap(
        find.descendant(of: find.byType(AlertDialog), matching: find.text('Save')),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('loading a config keeps its repeat blocks', (tester) async {
      await _pumpSignedIn(tester, fakeWithReps());
      await tester.tap(find.text('Reps'));
      await tester.pumpAndSettle();

      final container = ProviderScope.containerOf(
        tester.element(find.byType(SplitsScreen)),
      );
      final loaded = container.read(splitPlanControllerProvider);
      expect(loaded.hasRepeatBlocks, isTrue);
      expect(loaded.customEntries, reps.customEntries);
    });

    testWidgets('saving to a current server sends the layout', (tester) async {
      final fake = fakeWithReps();
      await _pumpSignedIn(tester, fake);
      await loadThenSave(tester);

      final request = fake.saveSplitConfigCalls.single;
      expect(request.sendsLayout, isTrue);
      expect(
        (request.toJson()['plan'] as Map<String, dynamic>)['layout'],
        hasLength(2),
      );
      expect(find.text('Saved "Copy"'), findsOneWidget);
    });

    testWidgets('saving to an older server sends the flat list and says so', (
      tester,
    ) async {
      final fake = fakeWithReps()
        ..getServerInfoHandler = ({required baseUrl, required token}) async =>
            const ServerInfoDto(
              version: '1.4.0',
              apiLevel: ApiLevels.liveTracking,
              minAppApiLevel: 0,
            );
      await _pumpSignedIn(tester, fake);
      await loadThenSave(tester);

      final request = fake.saveSplitConfigCalls.single;
      expect(request.sendsLayout, isFalse);
      expect(request.toJson()['plan'], isNot(contains('layout')));
      expect(find.textContaining('without its repeat groups'), findsOneWidget);
    });

    testWidgets('a legacy server (404 on server-info) gets the flat list', (
      tester,
    ) async {
      final fake = fakeWithReps()
        ..getServerInfoHandler = ({required baseUrl, required token}) async =>
            ServerInfoDto.legacy;
      await _pumpSignedIn(tester, fake);
      await loadThenSave(tester);

      expect(fake.saveSplitConfigCalls.single.sendsLayout, isFalse);
    });
  });

  group('target modes (issue #226)', () {
    const easy = SplitPlan(
      base: SplitPreference.defaultPreference,
      rollingTargetSpeedMps: 2.5,
      rollingTargetMode: SplitTargetMode.noFaster,
    );

    Future<FakeApiClient> pumpThenSave(
      WidgetTester tester, {
      int? serverApiLevel,
    }) async {
      final fake = FakeApiClient();
      if (serverApiLevel != null) {
        fake.getServerInfoHandler = ({required baseUrl, required token}) async =>
            ServerInfoDto(
              version: '1.3.0',
              apiLevel: serverApiLevel,
              minAppApiLevel: 0,
            );
      }
      await _pumpSignedIn(tester, fake);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SplitsScreen)),
      );
      await container.read(splitPlanControllerProvider.notifier).select(easy);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save as…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'Easy',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      return fake;
    }

    testWidgets('Save as… keeps a one-sided target on a current server', (
      tester,
    ) async {
      final fake = await pumpThenSave(tester);

      final plan =
          fake.saveSplitConfigCalls.single.toJson()['plan']
              as Map<String, dynamic>;
      expect(plan['rolling_target_mode'], 'no_faster');
    });

    testWidgets('an older server gets no target mode', (tester) async {
      final fake = await pumpThenSave(
        tester,
        serverApiLevel: ApiLevels.userSettings,
      );

      final plan =
          fake.saveSplitConfigCalls.single.toJson()['plan']
              as Map<String, dynamic>;
      expect(plan, isNot(contains('rolling_target_mode')));
    });
  });

  group('heart rate targets (issue #308)', () {
    const z2Run = SplitPlan(
      base: SplitPreference.defaultPreference,
      rollingHrTarget: HrTarget.zone(2),
    );

    Future<FakeApiClient> pumpThenSave(WidgetTester tester, {int? serverApiLevel}) async {
      final fake = FakeApiClient();
      if (serverApiLevel != null) {
        fake.getServerInfoHandler = ({required baseUrl, required token}) async =>
            ServerInfoDto(version: '1.9.0', apiLevel: serverApiLevel, minAppApiLevel: 0);
      }
      await _pumpSignedIn(tester, fake);
      final container = ProviderScope.containerOf(tester.element(find.byType(SplitsScreen)));
      await container.read(splitPlanControllerProvider.notifier).select(z2Run);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save as…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'Z2 run',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      return fake;
    }

    testWidgets('a current server saves them', (tester) async {
      final fake = await pumpThenSave(tester);

      final plan = fake.saveSplitConfigCalls.single.toJson()['plan'] as Map<String, dynamic>;
      expect(plan['rolling_hr_target'], {'zone': 2, 'bound': 'in'});
      expect(find.text('Saved "Z2 run"'), findsOneWidget);
    });

    testWidgets('an older server refuses the save rather than lose them (D11)', (tester) async {
      final fake = await pumpThenSave(tester, serverApiLevel: ApiLevels.hrRunPlans - 1);

      expect(fake.saveSplitConfigCalls, isEmpty);
      expect(find.text(SplitConfigSaveRequestDto.hrTargetsUnsupportedMessage), findsOneWidget);
    });
  });

  testWidgets('shows an error with retry when the list fails to load', (
    tester,
  ) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          throw const ApiServerException('boom', statusCode: 500);
    await _pumpSignedIn(tester, fake);

    expect(find.textContaining('Could not load saved run plans'), findsOneWidget);
    expect(find.byIcon(Icons.refresh), findsOneWidget);
  });

  testWidgets('Save as... saves the current plan under the entered name', (
    tester,
  ) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [];
    await _pumpSignedIn(tester, fake);

    await tester.tap(find.text('Save as…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextField, 'Name'),
      ),
      'My plan',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(fake.saveSplitConfigCalls, hasLength(1));
    expect(fake.saveSplitConfigCalls.single.name, 'My plan');
    expect(fake.saveSplitConfigCalls.single.overwrite, isFalse);
    expect(find.textContaining('Saved "My plan"'), findsOneWidget);
  });

  testWidgets(
    'a name conflict offers to replace, and retries with overwrite on confirm',
    (tester) async {
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({
          required baseUrl,
          required token,
        }) async => [];
      var calls = 0;
      fake.saveSplitConfigHandler =
          ({required baseUrl, required token, required request}) async {
            calls++;
            if (!request.overwrite) {
              throw const ApiRejectedException(
                "A split config named 'My plan' already exists.",
                statusCode: 409,
              );
            }
            final now = DateTime.utc(2026);
            return SplitConfigDto(
              id: 'c1',
              name: request.name,
              plan: request.plan,
              createdAt: now,
              updatedAt: now,
            );
          };
      await _pumpSignedIn(tester, fake);

      await tester.tap(find.text('Save as…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'My plan',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(find.text('Config already exists'), findsOneWidget);
      await tester.tap(find.text('Replace'));
      await tester.pumpAndSettle();

      expect(calls, 2);
      expect(fake.saveSplitConfigCalls.last.overwrite, isTrue);
      expect(find.textContaining('Saved "My plan"'), findsOneWidget);
    },
  );

  testWidgets('cancelling the replace confirmation does not retry the save', (
    tester,
  ) async {
    final fake = FakeApiClient()
      ..listSplitConfigsHandler = ({required baseUrl, required token}) async =>
          [];
    fake.saveSplitConfigHandler =
        ({required baseUrl, required token, required request}) async {
          throw const ApiRejectedException(
            "A split config named 'My plan' already exists.",
            statusCode: 409,
          );
        };
    await _pumpSignedIn(tester, fake);

    await tester.tap(find.text('Save as…'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.widgetWithText(TextField, 'Name'),
      ),
      'My plan',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('Cancel').last);
    await tester.pumpAndSettle();

    expect(fake.saveSplitConfigCalls, hasLength(1));
    expect(find.textContaining('Saved "My plan"'), findsNothing);
  });
  group('Save updates the loaded config (issue #256)', () {
    SplitConfigDto own(
      String id,
      String name, {
      String? folder,
      bool readOnly = false,
      bool customisable = false,
      bool modified = false,
      bool originalUpdated = false,
      String? templateNote,
    }) => SplitConfigDto(
      id: id,
      name: name,
      plan: const SplitPlan(
        base: SplitPreference.defaultPreference,
        rollingTargetSpeedMps: 2.5,
      ),
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      folderName: folder,
      readOnly: readOnly,
      sourceName: readOnly ? 'SAT' : null,
      customisable: customisable,
      modified: modified,
      originalUpdated: originalUpdated,
      originalName: modified ? 'Week 1' : null,
      templateNote: templateNote,
    );

    Finder sectionSave() => find.widgetWithText(FilledButton, 'Save');

    ProviderContainer containerOf(WidgetTester tester) =>
        ProviderScope.containerOf(tester.element(find.byType(SplitsScreen)));

    Future<void> load(WidgetTester tester, String name) async {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      await tester.pumpAndSettle();
    }

    Future<void> pullToRefresh(WidgetTester tester) async {
      await tester.fling(find.byType(SingleChildScrollView).first, const Offset(0, 300), 1000);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }

    testWidgets('not offered until a config is loaded', (tester) async {
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async => [
          own('c1', 'Tempo'),
        ];
      await _pumpSignedIn(tester, fake);

      expect(sectionSave(), findsNothing);
      expect(find.text('Save as…'), findsOneWidget);
    });

    testWidgets('after loading and tweaking, Save PATCHes that config', (tester) async {
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async => [
          own('c1', 'Tempo', folder: 'Club'),
        ];
      await _pumpSignedIn(tester, fake);
      await load(tester, 'Tempo');

      expect(find.text('Loaded from "Tempo" in Club'), findsOneWidget);
      final container = containerOf(tester);
      final tweaked = container
          .read(splitPlanControllerProvider)
          .copyWith(rollingTargetSpeedMps: 3.1);
      await container.read(splitPlanControllerProvider.notifier).select(tweaked);
      await tester.pumpAndSettle();

      await tester.tap(sectionSave());
      await tester.pumpAndSettle();

      final (id, request) = fake.updateSplitConfigPlanCalls.single;
      expect(id, 'c1');
      expect(request.plan.rollingTargetSpeedMps, 3.1);
      expect(fake.saveSplitConfigCalls, isEmpty);
      expect(find.text('Saved "Tempo"'), findsOneWidget);
      // Still loaded from the same config.
      expect(sectionSave(), findsOneWidget);
    });

    testWidgets('a template from an older server (level 11) is load-only: no Save', (
      tester,
    ) async {
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async => [
          own('t1', 'Week 1', folder: 'C25K', readOnly: true),
        ];
      await _pumpSignedIn(tester, fake);
      await tester.tap(find.text('C25K'));
      await tester.pumpAndSettle();
      await load(tester, 'Week 1');

      expect(sectionSave(), findsNothing);
      expect(containerOf(tester).read(loadedSplitConfigProvider), isNull);
    });

    group('editable templates (issue #298)', () {
      Future<void> openC25K(WidgetTester tester) async {
        await tester.tap(find.text('C25K'));
        await tester.pumpAndSettle();
      }

      Future<void> chooseAction(WidgetTester tester, String action) async {
        await tester.tap(find.byTooltip('Template actions'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(action).last);
        await tester.pumpAndSettle();
      }

      testWidgets('Save on a loaded template saves its customisation', (
        tester,
      ) async {
        final fake = FakeApiClient();
        fake.listSplitConfigsHandler = ({required baseUrl, required token}) async => [
          own(
            't1',
            'Week 1',
            folder: 'C25K',
            readOnly: true,
            customisable: true,
            modified: fake.customiseSplitConfigCalls.isNotEmpty,
          ),
        ];
        await _pumpSignedIn(tester, fake);
        await openC25K(tester);
        await load(tester, 'Week 1');

        expect(
          find.text('Loaded from template "Week 1" in C25K'),
          findsOneWidget,
        );
        expect(
          find.textContaining('Save keeps the original template'),
          findsOneWidget,
        );
        final container = containerOf(tester);
        final tweaked = container
            .read(splitPlanControllerProvider)
            .copyWith(rollingTargetSpeedMps: 3.1);
        await container
            .read(splitPlanControllerProvider.notifier)
            .select(tweaked);
        await tester.pumpAndSettle();

        await tester.tap(sectionSave());
        await tester.pumpAndSettle();

        final (id, request) = fake.customiseSplitConfigCalls.single;
        expect(id, 't1');
        expect(request.plan.rollingTargetSpeedMps, 3.1);
        // Plan only: the template keeps its name.
        expect(request.toPlanPatchJson().keys, ['plan']);
        expect(fake.updateSplitConfigPlanCalls, isEmpty);
        expect(fake.saveSplitConfigCalls, isEmpty);
        // Now marked as modified where the plan is edited.
        final loaded = container.read(loadedSplitConfigProvider)!;
        expect(loaded.template, isTrue);
        expect(loaded.modified, isTrue);
        expect(find.byType(TemplateModifiedBadge), findsWidgets);
      });

      testWidgets('a name clash on Save is shown', (tester) async {
        final fake = FakeApiClient()
          ..listSplitConfigsHandler =
              ({required baseUrl, required token}) async => [
                own(
                  't1',
                  'Week 1',
                  folder: 'C25K',
                  readOnly: true,
                  customisable: true,
                ),
              ];
        fake.customiseSplitConfigHandler =
            ({required configId, required request}) async =>
                throw const ApiRejectedException(
                  "A run plan named 'Week 1' already exists.",
                  statusCode: 409,
                );
        await _pumpSignedIn(tester, fake);
        await openC25K(tester);
        await load(tester, 'Week 1');
        await tester.tap(sectionSave());
        await tester.pumpAndSettle();

        expect(
          find.textContaining('another of your run plans is already called "Week 1"'),
          findsOneWidget,
        );
        expect(find.textContaining('Rename one of them on the web'), findsOneWidget);
      });

      testWidgets('a modified template is marked, with its notes', (
        tester,
      ) async {
        final fake = FakeApiClient()
          ..listSplitConfigsHandler =
              ({required baseUrl, required token}) async => [
                own(
                  't1',
                  'My week 1',
                  folder: 'C25K',
                  readOnly: true,
                  customisable: true,
                  modified: true,
                  originalUpdated: true,
                ),
                own(
                  'c1',
                  'Orphan',
                  templateNote: 'Moved to My run plans because …',
                ),
              ];
        await _pumpSignedIn(tester, fake);
        expect(find.text('Moved to My run plans because …'), findsOneWidget);
        await openC25K(tester);

        expect(find.byType(TemplateModifiedBadge), findsOneWidget);
        expect(
          find.text('The original has been updated since you changed it.'),
          findsOneWidget,
        );
        await load(tester, 'My week 1');
        expect(
          containerOf(tester).read(loadedSplitConfigProvider)!.modified,
          isTrue,
        );
      });

      testWidgets('an unmodified template offers Load and Copy only', (
        tester,
      ) async {
        final fake = FakeApiClient()
          ..listSplitConfigsHandler =
              ({required baseUrl, required token}) async => [
                own(
                  't1',
                  'Week 1',
                  folder: 'C25K',
                  readOnly: true,
                  customisable: true,
                ),
              ];
        await _pumpSignedIn(tester, fake);
        await openC25K(tester);
        await tester.tap(find.byTooltip('Template actions'));
        await tester.pumpAndSettle();

        expect(find.text('Load'), findsOneWidget);
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Reset to original'), findsNothing);
        expect(find.text('Copy current'), findsNothing);
      });

      testWidgets('Reset to original asks first, then resets', (tester) async {
        var modified = true;
        final fake = FakeApiClient();
        fake.listSplitConfigsHandler =
            ({required baseUrl, required token}) async => [
              own(
                't1',
                modified ? 'My week 1' : 'Week 1',
                folder: 'C25K',
                readOnly: true,
                customisable: true,
                modified: modified,
              ),
            ];
        fake.resetSplitConfigHandler = ({required configId}) async {
          modified = false;
          return own(
            't1',
            'Week 1',
            folder: 'C25K',
            readOnly: true,
            customisable: true,
          );
        };
        await _pumpSignedIn(tester, fake);
        await openC25K(tester);
        await load(tester, 'My week 1');

        await chooseAction(tester, 'Reset to original');
        expect(find.text('Reset to original?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(fake.resetSplitConfigCalls, isEmpty);

        await chooseAction(tester, 'Reset to original');
        await tester.tap(find.widgetWithText(FilledButton, 'Reset'));
        await tester.pumpAndSettle();
        expect(fake.resetSplitConfigCalls, ['t1']);
        expect(find.text('Reset "Week 1" to the original'), findsOneWidget);
        // Save still points at it, now unmodified.
        final loaded = containerOf(tester).read(loadedSplitConfigProvider)!;
        expect(loaded.name, 'Week 1');
        expect(loaded.modified, isFalse);
      });

      testWidgets('Copy original and Copy current', (tester) async {
        final fake = FakeApiClient()
          ..listSplitConfigsHandler =
              ({required baseUrl, required token}) async => [
                own(
                  't1',
                  'My week 1',
                  folder: 'C25K',
                  readOnly: true,
                  customisable: true,
                  modified: true,
                ),
              ];
        fake.copySplitConfigHandler = ({
          required configId,
          required original,
        }) async => own('c9', original ? 'Week 1' : 'My week 1 (copy)');
        await _pumpSignedIn(tester, fake);
        await openC25K(tester);

        await chooseAction(tester, 'Copy original');
        expect(fake.copySplitConfigCalls.last, ('t1', true));
        expect(find.text('Copied as "Week 1" to My run plans'), findsOneWidget);

        await chooseAction(tester, 'Copy current');
        expect(fake.copySplitConfigCalls.last, ('t1', false));
      });
    });

    testWidgets('a config deleted since loading: Save forgets it and says so', (tester) async {
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async => [
          own('c1', 'Tempo'),
        ];
      fake.updateSplitConfigPlanHandler =
          ({required baseUrl, required token, required configId, required request}) async =>
              throw const ApiRejectedException('Split config not found', statusCode: 404);
      await _pumpSignedIn(tester, fake);
      await load(tester, 'Tempo');

      await tester.tap(sectionSave());
      await tester.pumpAndSettle();

      expect(find.textContaining('"Tempo" no longer exists'), findsOneWidget);
      expect(sectionSave(), findsNothing);
    });

    testWidgets('the list refreshing picks up a rename, and a deletion', (tester) async {
      var configs = [own('c1', 'Tempo')];
      final fake = FakeApiClient()
        ..listSplitConfigsHandler = ({required baseUrl, required token}) async => configs;
      await _pumpSignedIn(tester, fake);
      await load(tester, 'Tempo');

      configs = [own('c1', 'Tempo run', folder: 'Club')];
      await pullToRefresh(tester);
      expect(find.text('Loaded from "Tempo run" in Club'), findsOneWidget);

      configs = [own('c2', 'Other')];
      await pullToRefresh(tester);
      expect(sectionSave(), findsNothing);
      expect(find.textContaining('Loaded from'), findsNothing);
    });

    testWidgets('Save as… remembers the new config, so Save updates it next', (
      tester,
    ) async {
      final fake = FakeApiClient();
      fake.listSplitConfigsHandler = ({required baseUrl, required token}) async => [
        if (fake.saveSplitConfigCalls.isNotEmpty) own('sc1', 'Mine'),
      ];
      await _pumpSignedIn(tester, fake);

      await tester.tap(find.text('Save as…'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'Mine',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(
        containerOf(tester).read(loadedSplitConfigProvider),
        const LoadedSplitConfig(id: 'sc1', name: 'Mine'),
      );
      expect(sectionSave(), findsOneWidget);
    });
    testWidgets('a list fetch overtaken by a save doesn’t forget the saved config', (
      tester,
    ) async {
      final firstFetch = Completer<List<SplitConfigDto>>();
      var fetches = 0;
      final fake = FakeApiClient();
      fake.listSplitConfigsHandler = ({required baseUrl, required token}) {
        fetches++;
        return fetches == 1 ? firstFetch.future : Future.value([own('sc1', 'Mine')]);
      };
      FlutterSecureStoragePlatform.instance = TestFlutterSecureStoragePlatform({});
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            authStateControllerProvider.overrideWith(_SignedInAuthController.new),
            apiClientProvider.overrideWithValue(fake),
          ],
          child: const MaterialApp(home: SplitsScreen()),
        ),
      );
      // The first fetch is still loading (its spinner never settles).
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      await tester.tap(find.text('Save as…'));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.widgetWithText(TextField, 'Name'),
        ),
        'Mine',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      // The overtaken fetch now finishes, with a list from before the save.
      firstFetch.complete([]);
      await tester.pumpAndSettle();

      expect(
        containerOf(tester).read(loadedSplitConfigProvider),
        const LoadedSplitConfig(id: 'sc1', name: 'Mine'),
      );
    });
  });
}
