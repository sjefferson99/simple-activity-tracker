import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/display/orientation_lock_settings.dart';
import '../core/sync/sync_service.dart';
import '../core/training_plans/training_plan_service.dart';
import '../features/live_run/live_run_screen.dart';
import '../features/training_plans/training_plans_providers.dart';

class SimpleActivityTrackerApp extends ConsumerStatefulWidget {
  const SimpleActivityTrackerApp({super.key});

  @override
  ConsumerState<SimpleActivityTrackerApp> createState() =>
      _SimpleActivityTrackerAppState();
}

class _SimpleActivityTrackerAppState
    extends ConsumerState<SimpleActivityTrackerApp>
    with WidgetsBindingObserver {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // Re-applied on every change, so flipping the Settings switch takes
    // effect at once, including mid-run (issue #150). Not fireImmediately:
    // main() already applied the saved value, and the provider's initial
    // `false` (before its load completes) would briefly undo that.
    ref.listenManual(
      portraitLockProvider,
      (_, locked) => applyPortraitLock(locked),
    );
    // Training plan ticks queued offline (issue #312) are sent as their
    // runs upload: the service listens from launch, and sends anything left
    // from last time.
    ref.read(trainingPlanServiceProvider).onAppResumed();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A queued run may have finished uploading only partway (or not at all)
    // while the app was backgrounded — resume is one of SyncService's retry
    // triggers alongside connectivity regained and "Retry now" (§6.3).
    if (state == AppLifecycleState.resumed) {
      ref.read(syncServiceProvider).onAppResumed();
      ref.read(trainingPlanServiceProvider).onAppResumed();
      // The home screen's Training plans row: hidden when the server
      // couldn't be reached at start, until it's asked again.
      if (ref.read(trainingPlansAvailableProvider).value != true) {
        ref.invalidate(trainingPlansAvailableProvider);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Simple Activity Tracker',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal),
      ),
      home: const LiveRunScreen(),
    );
  }
}
