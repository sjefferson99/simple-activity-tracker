// Host side of the README screenshots (docs/SCREENSHOTS.md):
// scripts/mobile-screenshots.sh runs integration_test/screenshots_test.dart
// on an emulator with this as its driver, then pulls the images the test
// saved on the device.

import 'package:integration_test/integration_test_driver.dart';

Future<void> main() => integrationDriver();
