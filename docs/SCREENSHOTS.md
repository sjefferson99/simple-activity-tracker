# README screenshots

The images in `docs/images/` are taken by scripts, from a throwaway server running generic demo data:

- `docs/images/web/`: the web app, taken by `scripts/screenshots.py` with Playwright.
- `docs/images/mobile/`: the phone app on an Android emulator, taken by `scripts/mobile-screenshots.sh`, which runs `mobile/integration_test/screenshots_test.dart`.

**Retake only the images a change visibly altered.** Every image stays in git history for good, so don't regenerate the set for a small change: a tweak to spacing or wording doesn't warrant a retake. Retake an image when a change substantially alters what that screen looks like, and look at each result before committing it.

## The demo data

None of it is real. The first run of `scripts/screenshots.py` seeds the empty throwaway database with:

- **Alex Morgan**, the athlete in every image, and **Sam Lee**, who shares live runs with Alex. Their addresses end in `.invalid`.
- Alex's core paces and heart rate zones, four run plans (one with heart rate targets, one with a repeat block and named paces), and about three months of runs, walks and rides. Each track is a computed loop in a public London park (Hyde Park, Regent's Park, Richmond Park), never a recorded one, with a synthetic heart rate.
- Two training plans: Couch to 5K from the library, started, with weeks 1 to 3 marked done and two of week 4's runs counted from activities (one short of the plan), and 10K base, built from Alex's own run plans and not started.

Sam's live run in the `live` image is started for that image and ended straight after it.

## One-time setup

- **Web:** [uv](https://docs.astral.sh/uv/) runs the script with its own Playwright, so there's nothing to `pip install`. Download its browser once:

  ```sh
  uv run --with playwright==1.65.1 playwright install chromium
  ```

- **Mobile:** an Android emulator. Images are taken on a Pixel 8 one (`Pixel8_API36`, 1080 × 2400), so retaken images match the others. To create it on a Mac (on Windows, use Android Studio's Device Manager):

  ```sh
  sdkmanager "system-images;android-36;google_apis;arm64-v8a"   # x86_64 on an Intel machine
  avdmanager create avd -n Pixel8_API36 -k "system-images;android-36;google_apis;arm64-v8a" -d pixel_8
  ```

## Taking screenshots

1. Start the throwaway stack. It builds the server from this checkout and keeps everything in memory, on `127.0.0.1:8099`, so it can run beside the dev stack. Nothing is written to any `data/` folder. It does fetch one thing: the run plan library, this repo's `splits/` folder on `main`, from GitHub, as a real server would.

   ```sh
   docker compose -f deploy/compose.screenshots.yml up -d --build --wait
   ```

2. Take the web images you need. The first run seeds the database; the phone images need that too.

   ```sh
   uv run scripts/screenshots.py --list
   uv run scripts/screenshots.py activity activity_splits
   ```

3. For phone images, start the emulator and take the images you need. The script works only on an emulator. It refuses a real phone.

   ```sh
   emulator -avd Pixel8_API36 -no-window -no-audio &   # or start it from Android Studio
   scripts/mobile-screenshots.sh                       # every image
   scripts/mobile-screenshots.sh live_run              # only this one
   ```

   On Windows, run the script from Git Bash. It finds adb and Flutter in their usual places (`%LOCALAPPDATA%\Android\Sdk`, `C:\git\flutter`); otherwise set `ADB` and `FLUTTER` to their paths.

   The phone images are `training_plans`, `training_plan`, `training_plan_assign`, `training_plan_editor`, `training_plan_run`, `training_plan_finish`, `run_plan`, `history`, `activity`, `live_run` and `connected_devices` (the list is in `screenshots_test.dart`). Each run installs a debug build on the emulator. The app runs in a sandbox, so it doesn't read or change anything saved on the emulator. Nothing it records is uploaded: the `training_plan_finish` run stays on the emulator, so the demo data is the same for the next run.

4. Look at each image, then stop the stack. The demo data is lost when it stops.

   ```sh
   docker compose -f deploy/compose.screenshots.yml down
   ```

Both scripts sign in as the demo athlete, which only the throwaway stack has, so they can't photograph a server with real data. `scripts/screenshots.py` also refuses to run if the demo account holds activities it didn't make. To use another address for the web script, set `SAT_SCREENSHOT_URL`.

## Adding an image

- **Web:** add a function with the `@shot` decorator to `scripts/screenshots.py`. Its name is the image name. Use the people, plans and activities from the seed functions there, and keep any new demo data generic and synthetic.
- **Mobile:** add a step to `screenshots_test.dart` that ends with `take(tester, '<name>')`, and add the name to `shots`.

Then put the image in the README under the feature bullet it illustrates (phone images as `<img ... width="260">`, so they don't fill the page), with alt text saying what it shows.
