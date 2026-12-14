import 'package:flutter_test/flutter_test.dart';
import 'package:simple_activity_tracker/core/api/dto/split_config_dto.dart';
import 'package:simple_activity_tracker/core/version/api_compat.dart';
import 'package:simple_activity_tracker/domain/tracking/hr_target.dart';
import 'package:simple_activity_tracker/domain/tracking/run_paces.dart';
import 'package:simple_activity_tracker/domain/tracking/split_plan.dart';
import 'package:simple_activity_tracker/domain/tracking/split_preference.dart';

void main() {
  group('SplitConfigDto.fromJson', () {
    group('editable templates (issue #298)', () {
      Map<String, dynamic> json([Map<String, dynamic> extra = const {}]) => {
        'id': 't1',
        'name': 'My week 1',
        'plan': {
          'split_type': 'distance_km',
          'split_value': 1,
          'custom_splits': <dynamic>[],
          'targets_as': 'pace',
        },
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-02T00:00:00Z',
        'read_only': true,
        'source': {'id': 's1', 'name': 'SAT'},
        ...extra,
      };

      test('reads the level 12 fields', () {
        final dto = SplitConfigDto.fromJson(
          json({
            'customisable': true,
            'modified': true,
            'original_updated': true,
            'original_name': 'Week 1',
            'template_note': null,
          }),
        );
        expect(dto.customisable, isTrue);
        expect(dto.modified, isTrue);
        expect(dto.originalUpdated, isTrue);
        expect(dto.originalName, 'Week 1');
        expect(dto.templateNote, isNull);
        expect(dto.isTemplate, isTrue);
      });

      test('an older server (level 11) leaves a template load-only', () {
        final dto = SplitConfigDto.fromJson(json());
        expect(dto.readOnly, isTrue);
        expect(dto.customisable, isFalse);
        expect(dto.modified, isFalse);
        expect(dto.originalUpdated, isFalse);
        expect(dto.originalName, isNull);
        expect(dto.isTemplate, isTrue);
      });

      test('wrongly typed fields fall back to their defaults', () {
        final dto = SplitConfigDto.fromJson(
          json({
            'customisable': 'yes',
            'modified': 1,
            'original_name': 3,
            'template_note': ['x'],
          }),
        );
        expect(dto.customisable, isFalse);
        expect(dto.modified, isFalse);
        expect(dto.originalName, isNull);
        expect(dto.templateNote, isNull);
      });

      test('an own config with a template note', () {
        final dto = SplitConfigDto.fromJson(
          json({'read_only': false, 'source': null, 'template_note': 'Moved to My run plans'}),
        );
        expect(dto.isTemplate, isFalse);
        expect(dto.templateNote, 'Moved to My run plans');
      });
    });

    test('parses a rolling plan with a target', () {
      final dto = SplitConfigDto.fromJson({
        'id': 'c1',
        'name': '5k tempo',
        'plan': {
          'split_type': 'distance_km',
          'split_value': 1,
          'rolling_target_mps': 2.5,
          'custom_splits': <dynamic>[],
          'targets_as': 'pace',
        },
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-02T00:00:00Z',
      });

      expect(dto.id, 'c1');
      expect(dto.name, '5k tempo');
      expect(dto.plan.base.kind, SplitKind.distanceKm);
      expect(dto.plan.base.value, 1);
      expect(dto.plan.rollingTargetSpeedMps, 2.5);
      expect(dto.plan.isCustom, isFalse);
      expect(dto.plan.targetsAsPace, isTrue);
      expect(dto.createdAt, DateTime.utc(2026));
      expect(dto.updatedAt, DateTime.utc(2026, 1, 2));
    });

    test('parses a rolling plan with no target', () {
      final dto = SplitConfigDto.fromJson({
        'id': 'c1',
        'name': 'Easy',
        'plan': {
          'split_type': 'distance_mi',
          'split_value': 2,
          'rolling_target_mps': null,
          'custom_splits': <dynamic>[],
          'targets_as': 'speed',
        },
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.plan.base.kind, SplitKind.distanceMi);
      expect(dto.plan.base.value, 2);
      expect(dto.plan.rollingTargetSpeedMps, isNull);
      expect(dto.plan.targetsAsPace, isFalse);
    });

    test('parses a custom plan, including an untargeted split', () {
      final dto = SplitConfigDto.fromJson({
        'id': 'c1',
        'name': 'Intervals',
        'plan': {
          'split_type': 'time_min',
          'split_value': 1,
          'rolling_target_mps': null,
          'custom_splits': [
            [90.0, 4.0],
            [60.0, 6.0],
            [90.0, null],
          ],
          'targets_as': 'speed',
        },
        'created_at': '2026-01-01T00:00:00Z',
        'updated_at': '2026-01-01T00:00:00Z',
      });

      expect(dto.plan.isCustom, isTrue);
      expect(dto.plan.customSplits, hasLength(3));
      expect(dto.plan.customSplits[0].size, 90.0);
      expect(dto.plan.customSplits[0].targetSpeedMps, 4.0);
      expect(dto.plan.customSplits[2].targetSpeedMps, isNull);
    });

    test(
      'falls back to the default preference for an unrecognized split_type',
      () {
        final dto = SplitConfigDto.fromJson({
          'id': 'c1',
          'name': 'Weird',
          'plan': {
            'split_type': 'furlongs',
            'split_value': 1,
            'rolling_target_mps': null,
            'custom_splits': <dynamic>[],
            'targets_as': 'pace',
          },
          'created_at': '2026-01-01T00:00:00Z',
          'updated_at': '2026-01-01T00:00:00Z',
        });

        expect(dto.plan.base, SplitPreference.defaultPreference);
      },
    );
  });

  group('SplitConfigSaveRequestDto.toJson', () {
    test('a rolling plan with a target', () {
      final request = SplitConfigSaveRequestDto(
        name: '5k tempo',
        plan: SplitPlan(
          base: const SplitPreference(kind: SplitKind.distanceKm, value: 1),
          rollingTargetSpeedMps: 2.5,
        ),
      );

      expect(request.toJson(), {
        'name': '5k tempo',
        'plan': {
          'split_type': 'distance_km',
          'split_value': 1,
          'rolling_target_mps': 2.5,
          'custom_splits': <dynamic>[],
          'targets_as': 'pace',
        },
      });
    });

    test('omits rolling_target_mps entirely when null', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Easy',
        plan: const SplitPlan(
          base: SplitPreference(kind: SplitKind.distanceKm, value: 1),
        ),
      );

      expect(request.toJson()['plan'], isNot(contains('rolling_target_mps')));
    });

    test(
      'a custom plan encodes size/target pairs and omits rolling_target_mps',
      () {
        final request = SplitConfigSaveRequestDto(
          name: 'Intervals',
          plan: SplitPlan(
            base: const SplitPreference(kind: SplitKind.timeMin, value: 1),
            customSplits: const [
              PlannedSplit(size: 90.0, targetSpeedMps: 4.0),
              PlannedSplit(size: 60.0),
            ],
            targetsAsPace: false,
          ),
        );

        final json = request.toJson();
        expect(json['plan'], isNot(contains('rolling_target_mps')));
        expect(json['plan']['custom_splits'], [
          [90.0, 4.0],
          [60.0, null],
        ]);
        expect(json['plan']['targets_as'], 'speed');
      },
    );

    test('includes overwrite:true only when requested', () {
      final plan = const SplitPlan(
        base: SplitPreference(kind: SplitKind.distanceKm, value: 1),
      );
      final withoutOverwrite = SplitConfigSaveRequestDto(name: 'x', plan: plan);
      final withOverwrite = SplitConfigSaveRequestDto(
        name: 'x',
        plan: plan,
        overwrite: true,
      );

      expect(withoutOverwrite.toJson().containsKey('overwrite'), isFalse);
      expect(withOverwrite.toJson()['overwrite'], isTrue);
    });
  });

  group('repeat-block layout (issue #233)', () {
    const work = PlannedSplit(size: 180, targetSpeedMps: 2.78);
    const rest = PlannedSplit(size: 120, targetSpeedMps: 1.94);
    const warmUp = PlannedSplit(size: 600);
    final plan =
        const SplitPlan(
          base: SplitPreference(kind: SplitKind.timeMin, value: 1),
        ).copyWith(
          customEntries: const [
            SingleSplitEntry(warmUp),
            RepeatBlock(count: 3, splits: [work, rest]),
          ],
        );
    final wireLayout = [
      {
        'split': [600.0, null],
      },
      {
        'repeat': 3,
        'splits': [
          [180.0, 2.78],
          [120.0, 1.94],
        ],
      },
    ];

    Map<String, dynamic> configJson(Object? layout) => {
      'id': 'c1',
      'name': 'Reps',
      'plan': {
        'split_type': 'time_min',
        'split_value': 1,
        'rolling_target_mps': null,
        'custom_splits': [
          [600.0, null],
          for (var i = 0; i < 3; i++) ...[
            [180.0, 2.78],
            [120.0, 1.94],
          ],
        ],
        'targets_as': 'pace',
        'layout': ?layout,
      },
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

    test('sends the layout to a level-3 server', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Reps',
        plan: plan,
        serverApiLevel: ApiLevels.splitConfigLayout,
      );
      expect(request.sendsLayout, isTrue);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      expect(json['layout'], wireLayout);
      expect(json['custom_splits'], hasLength(7));
    });

    test('older servers get only the flat list', () {
      for (final level in [0, 1, 2]) {
        final request = SplitConfigSaveRequestDto(
          name: 'Reps',
          plan: plan,
          serverApiLevel: level,
        );
        expect(request.sendsLayout, isFalse);
        final json = request.toJson()['plan'] as Map<String, dynamic>;
        expect(json.containsKey('layout'), isFalse, reason: 'level $level');
        expect(json['custom_splits'], hasLength(7));
      }
    });

    test('a plan of single splits never sends a layout', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Flat',
        plan: SplitPlan(
          base: const SplitPreference(kind: SplitKind.timeMin, value: 1),
          customSplits: const [work, rest],
        ),
        serverApiLevel: kAppApiLevel,
      );
      expect(request.toJson()['plan'], isNot(contains('layout')));
    });

    test('live session metadata never carries a layout', () {
      expect(splitPlanWireJson(plan), isNot(contains('layout')));
    });

    test('reads a layout from the server back into repeat blocks', () {
      final dto = SplitConfigDto.fromJson(configJson(wireLayout));
      expect(dto.plan, plan);
      expect(dto.plan.hasRepeatBlocks, isTrue);
    });

    test('a config from an older server has no layout', () {
      final dto = SplitConfigDto.fromJson(configJson(null));
      expect(dto.plan.hasRepeatBlocks, isFalse);
      expect(dto.plan.customSplits, hasLength(7));
    });

    test('a malformed or mismatched layout costs only the grouping', () {
      for (final bad in <Object>[
        'nonsense',
        [42],
        [
          {'repeat': 'three', 'splits': <Object>[]},
        ],
        [
          {
            'split': ['x', null],
          },
        ],
        // Doesn't expand to custom_splits.
        [
          {
            'repeat': 2,
            'splits': [
              [180.0, 2.78],
            ],
          },
        ],
      ]) {
        final dto = SplitConfigDto.fromJson(configJson(bad));
        expect(dto.plan.hasRepeatBlocks, isFalse, reason: '$bad');
        expect(dto.plan.customSplits, hasLength(7));
      }
    });
  });

  group('named paces (issue #277)', () {
    const base = SplitPreference(kind: SplitKind.timeMin, value: 1);
    const walk = PlannedSplit(size: 90, targetSpeedMps: 1.6, paceName: 'walk');
    const run = PlannedSplit(size: 60, targetSpeedMps: 2.5, paceName: 'C25K stride');
    final plan = const SplitPlan(
      base: base,
      paces: [RunPace(name: 'C25K stride', targetMps: 2.5)],
    ).copyWith(
      customEntries: const [
        SingleSplitEntry(walk),
        RepeatBlock(count: 2, splits: [run, walk]),
      ],
    );

    Map<String, dynamic> configJson(Map<String, dynamic> extra) => {
      'id': 'c1',
      'name': 'C25K',
      'plan': {
        'split_type': 'time_min',
        'split_value': 1,
        'custom_splits': [
          [90.0, 1.6],
          [60.0, 2.5],
          [90.0, 1.6],
          [60.0, 2.5],
          [90.0, 1.6],
        ],
        'targets_as': 'pace',
        ...extra,
      },
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

    test('a level-11 server gets the names, layout included', () {
      final request = SplitConfigSaveRequestDto(
        name: 'C25K',
        plan: plan,
        serverApiLevel: ApiLevels.namedPaces,
      );
      expect(request.sendsPaces, isTrue);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      expect(json['paces'], [
        {'name': 'C25K stride', 'target_mps': 2.5},
      ]);
      expect(json['custom_target_paces'], ['walk', 'C25K stride', 'walk', 'C25K stride', 'walk']);
      // The numbers still go too, so the plan runs without the names.
      expect(json['custom_splits'][1], [60.0, 2.5]);
      final layout = json['layout'] as List;
      expect(layout[0]['pace'], 'walk');
      expect(layout[1]['paces'], ['C25K stride', 'walk']);
    });

    test('older servers get the numbers only', () {
      final request = SplitConfigSaveRequestDto(
        name: 'C25K',
        plan: plan,
        serverApiLevel: ApiLevels.namedPaces - 1,
      );
      expect(request.sendsPaces, isFalse);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      for (final key in ['paces', 'custom_target_paces', 'rolling_target_pace']) {
        expect(json.containsKey(key), isFalse, reason: key);
      }
      expect((json['layout'] as List)[0].containsKey('pace'), isFalse);
    });

    test('a rolling pace is sent alone, and only for a rolling plan', () {
      const rolling = SplitPlan(base: base, rollingTargetSpeedMps: 3, rollingTargetPace: 'fast_run');
      final json = SplitConfigSaveRequestDto(
        name: 'R',
        plan: rolling,
        serverApiLevel: kAppApiLevel,
      ).toJson()['plan'] as Map<String, dynamic>;
      expect(json['rolling_target_pace'], 'fast_run');
      expect(json['rolling_target_mps'], 3);
      expect(json.containsKey('custom_target_paces'), isFalse);
    });

    test('live session metadata never carries names', () {
      final json = splitPlanWireJson(plan);
      expect(json.containsKey('paces'), isFalse);
      expect(json.containsKey('custom_target_paces'), isFalse);
    });

    test('reads the names back, repeat blocks included', () {
      final dto = SplitConfigDto.fromJson(
        configJson({
          'paces': [
            {'name': 'C25K stride', 'target_mps': 2.5},
          ],
          'custom_target_paces': ['walk', 'C25K stride', 'walk', 'C25K stride', 'walk'],
          'layout': [
            {
              'split': [90.0, 1.6],
              'pace': 'walk',
            },
            {
              'repeat': 2,
              'splits': [
                [60.0, 2.5],
                [90.0, 1.6],
              ],
              'paces': ['C25K stride', 'walk'],
            },
          ],
        }),
      );
      expect(dto.plan, plan);
    });

    test('missing or mismatched names are ignored, never a throw', () {
      for (final extra in <Map<String, dynamic>>[
        {},
        {'custom_target_paces': 'walk'},
        {
          'custom_target_paces': ['walk'],
        },
        {'paces': 'nonsense', 'rolling_target_pace': 3},
        {
          'paces': [
            {'name': '', 'target_mps': 2},
            {'name': 'ok', 'target_mps': -1},
          ],
        },
      ]) {
        final dto = SplitConfigDto.fromJson(configJson(extra));
        expect(dto.plan.usesPaces, isFalse, reason: '$extra');
        expect(dto.plan.customSplits, hasLength(5));
      }
    });
  });

  group('heart rate targets (issue #308)', () {
    const base = SplitPreference(kind: SplitKind.timeMin, value: 1);
    const z2 = HrTarget.zone(2);
    const cap = HrTarget.range(maxBpm: 162);
    const work = PlannedSplit(size: 60, targetSpeedMps: 3, hrTarget: z2);
    const rest = PlannedSplit(size: 90);
    final plan = const SplitPlan(base: base).copyWith(
      customEntries: const [
        RepeatBlock(count: 2, splits: [work, rest]),
        SingleSplitEntry(PlannedSplit(size: 600, hrTarget: cap)),
      ],
    );

    Map<String, dynamic> configJson(Map<String, dynamic> extra) => {
      'id': 'c1',
      'name': 'Z2 reps',
      'plan': {
        'split_type': 'time_min',
        'split_value': 1,
        'custom_splits': [
          [60.0, 3.0],
          [90.0, null],
          [60.0, 3.0],
          [90.0, null],
          [600.0, null],
        ],
        'targets_as': 'pace',
        ...extra,
      },
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-01-01T00:00:00Z',
    };

    test('a level-14 server gets them, layout included', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Z2 reps',
        plan: plan,
        serverApiLevel: ApiLevels.hrRunPlans,
      );
      expect(request.sendsHrTargets, isTrue);
      expect(request.losesHrTargets, isFalse);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      const zone = {'zone': 2, 'bound': 'in'};
      const ceiling = {'max_bpm': 162};
      expect(json['custom_hr_targets'], [zone, null, zone, null, ceiling]);
      final layout = json['layout'] as List;
      expect(layout[0]['hr_targets'], [zone, null]);
      expect(layout[1]['hr_target'], ceiling);
    });

    test('older servers refuse the save rather than lose them (D11)', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Z2 reps',
        plan: plan,
        serverApiLevel: ApiLevels.hrRunPlans - 1,
      );
      expect(request.sendsHrTargets, isFalse);
      expect(request.losesHrTargets, isTrue);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      expect(json.containsKey('custom_hr_targets'), isFalse);
      expect((json['layout'] as List)[1].containsKey('hr_target'), isFalse);
    });

    test('a plan without them sends nothing new', () {
      final request = SplitConfigSaveRequestDto(
        name: 'Plain',
        plan: const SplitPlan(base: base, rollingTargetSpeedMps: 3),
        serverApiLevel: kAppApiLevel,
      );
      expect(request.losesHrTargets, isFalse);
      final json = request.toJson()['plan'] as Map<String, dynamic>;
      expect(json.containsKey('custom_hr_targets'), isFalse);
      expect(json.containsKey('rolling_hr_target'), isFalse);
    });

    test('a rolling target is sent alone, and only for a rolling plan', () {
      const rolling = SplitPlan(
        base: base,
        rollingHrTarget: HrTarget.zone(4, bound: HrZoneBound.atMost),
      );
      final json = SplitConfigSaveRequestDto(
        name: 'R',
        plan: rolling,
        serverApiLevel: kAppApiLevel,
      ).toJson()['plan'] as Map<String, dynamic>;
      expect(json['rolling_hr_target'], {'zone': 4, 'bound': 'at_most'});
      expect(json.containsKey('custom_hr_targets'), isFalse);
    });

    test('live session metadata never carries them', () {
      final json = splitPlanWireJson(plan, includeLayout: true);
      expect(json.containsKey('custom_hr_targets'), isFalse);
      expect((json['layout'] as List)[1].containsKey('hr_target'), isFalse);
    });

    test('reads them back, repeat blocks included', () {
      // The server's response carries every key, the unused ones null.
      const zone = {'min_bpm': null, 'max_bpm': null, 'zone': 2, 'bound': 'in'};
      const ceiling = {'min_bpm': null, 'max_bpm': 162, 'zone': null, 'bound': null};
      final dto = SplitConfigDto.fromJson(
        configJson({
          'custom_hr_targets': [zone, null, zone, null, ceiling],
          'layout': [
            {
              'repeat': 2,
              'splits': [
                [60.0, 3.0],
                [90.0, null],
              ],
              'hr_targets': [zone, null],
            },
            {
              'split': [600.0, null],
              'hr_target': ceiling,
            },
          ],
        }),
      );
      expect([for (final s in dto.plan.customSplits) s.hrTarget], [z2, null, z2, null, cap]);
      expect(dto.plan.hasRepeatBlocks, isTrue);
      final block = dto.plan.customLayout.first as RepeatBlock;
      expect(block.splits.first.hrTarget, z2);
    });

    test('reads a rolling target', () {
      final dto = SplitConfigDto.fromJson(
        configJson({
          'custom_splits': <dynamic>[],
          'rolling_hr_target': {'zone': 2, 'bound': 'at_least'},
        }),
      );
      expect(dto.plan.rollingHrTarget, const HrTarget.zone(2, bound: HrZoneBound.atLeast));
    });

    test('missing, malformed or misaligned targets are ignored, never a throw', () {
      for (final extra in <Map<String, dynamic>>[
        {},
        {'custom_hr_targets': 'z2'},
        {
          'custom_hr_targets': [
            {'zone': 2, 'bound': 'in'},
          ],
        },
        {
          'custom_hr_targets': [
            {'zone': 9, 'bound': 'in'},
            {'zone': 2, 'bound': 'sideways'},
            {'min_bpm': 150, 'max_bpm': 140},
            {'min_bpm': 130.5},
            'z2',
          ],
        },
        {'rolling_hr_target': 'z2'},
      ]) {
        final dto = SplitConfigDto.fromJson(configJson(extra));
        expect(dto.plan.hasHrTargets, isFalse, reason: '$extra');
        expect(dto.plan.customSplits, hasLength(5));
      }
    });
  });
}
