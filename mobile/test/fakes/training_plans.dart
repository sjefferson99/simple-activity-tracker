/// A `GET /training-plans` response as a level 15 server gives it (issue
/// #312): "C25K" with two steps (Week 1 × 2 of a time run plan, Week 2 × 3
/// of a run plan that was deleted) and an active attempt with [completions]
/// (from [completionJson]). Plus "Spare", not started.
Map<String, dynamic> trainingPlansJson({
  List<Map<String, dynamic>> completions = const [],
  bool active = true,
}) => {
  'training_plans': [
    {
      'id': 'tp-c25k',
      'uid': 'tp-c25k-uid',
      'name': 'C25K',
      'description': 'Couch to 5K',
      'created_at': '2026-12-01T00:00:00Z',
      'updated_at': '2026-12-01T00:00:00Z',
      'steps': [
        {
          'id': 'step-1',
          'uid': 'step-1-uid',
          'position': 0,
          'label': 'Week 1',
          'repeats': 2,
          'split_config_id': 'rp-w1',
          'split_config_status': 'ok',
          'split_config': runPlanJson(),
        },
        {
          'id': 'step-2',
          'uid': 'step-2-uid',
          'position': 1,
          'label': null,
          'repeats': 3,
          'split_config_id': null,
          'split_config_status': 'missing',
          'split_config': null,
        },
      ],
      'active_attempt': active
          ? {
              'id': 'att-1',
              'uid': 'att-1-uid',
              'training_plan_id': 'tp-c25k',
              'status': 'active',
              'started_at': '2026-12-02T08:00:00Z',
              'ended_at': null,
              'next_step_id': 'step-1',
              'next_repeat': completions.isEmpty ? 1 : 2,
              'done': completions.length,
              'total': 5,
              'completions': completions,
              'a_field_from_the_future': true,
            }
          : null,
      'next_step_id': 'step-1',
    },
    {
      'id': 'tp-spare',
      'uid': 'tp-spare-uid',
      'name': 'Spare',
      'description': null,
      'created_at': '2026-12-01T00:00:00Z',
      'updated_at': '2026-12-01T00:00:00Z',
      'steps': <Object>[],
      'active_attempt': null,
      'next_step_id': null,
    },
  ],
};

/// Week 1's run plan: 300 s, then 60 s × 2, 1 run of 420 s planned.
Map<String, dynamic> runPlanJson() => {
  'id': 'rp-w1',
  'name': 'C25K week 1',
  'plan': {
    'split_type': 'time_min',
    'split_value': 1,
    'rolling_target_mps': null,
    'custom_splits': [
      [300, null],
      [60, 2.6],
      [60, 1.5],
    ],
  },
  'created_at': '2026-12-01T00:00:00Z',
  'updated_at': '2026-12-01T00:00:00Z',
};

Map<String, dynamic> completionJson({
  required String uid,
  String step = 'step-1',
  int repeat = 1,
  String? activityId = 'act-1',
  String? tolerance = 'in_tolerance',
  double? ratio = 1.0,
  bool counted = true,
}) => {
  'id': 'c-$uid',
  'uid': uid,
  'step_id': step,
  'repeat': repeat,
  'activity_id': activityId,
  'completed_at': '2026-12-03T08:30:00Z',
  'tolerance': tolerance,
  'tolerance_detail': tolerance == null
      ? null
      : {'planned': 420.0, 'actual': 420.0 * (ratio ?? 1), 'unit': 'seconds', 'ratio': ratio},
  'counted': counted,
};

/// [trainingPlansJson] from a level 16 server (issue #313): plus "Couch to
/// 5K", a library template not started yet, with one step using Week 1's
/// run plan.
Map<String, dynamic> trainingPlansWithTemplateJson() {
  final json = trainingPlansJson(active: false);
  final plans = [...(json['training_plans'] as List<Object>)];
  plans.add({
    'id': 'tp-template',
    'uid': 'tp-template-uid',
    'name': 'Couch to 5K',
    'description': 'Nine weeks',
    'created_at': '2026-12-01T00:00:00Z',
    'updated_at': '2026-12-01T00:00:00Z',
    'steps': [
      {
        'id': 'step-t1',
        'uid': 'step-t1-uid',
        'position': 0,
        'label': 'Week 1',
        'repeats': 3,
        'split_config_id': 'rp-w1',
        'split_config_status': 'ok',
        'split_config': runPlanJson(),
      },
    ],
    'active_attempt': null,
    'next_step_id': 'step-t1',
    'read_only': true,
    'source': {'id': 'src-1', 'name': 'Simple Activity Tracker templates'},
    'folder': 'couch-to-5k',
    'folder_name': 'Couch to 5K',
  });
  return {'training_plans': plans};
}
