# Cutting a release

The checklist for publishing a `vX.Y.Z` release and confirming that it reached
every deployment. Background: README "Cutting a release" and "Image tags", and
[VERSIONING.md](VERSIONING.md) §1. Each step has a **Do** and a **Verify**. A
release isn't finished until step 5 passes.

## 1. Before tagging

**Do**
- Check that every PR merged since the last tag has a category label, and draft
  the notes (CLAUDE.md "PR labels and release notes", steps 1–3).
- Read every `breaking-change` / `upgrade-note` PR's **Release notes** section
  into the draft: migrations, `ANALYSIS_VERSION` bumps (stored activities
  re-analysed), new `.env` settings, app and server updated together.
- Decide the version: a patch for fixes only, a minor for features, a major for
  a `MIN_APP_API_LEVEL` bump.
- If the minor or major version changes, add a line to the upgrade notes:
  hosts pinned to `SR_IMAGE_TAG=X.Y` (e.g. `1.3`) stay on the old line and must
  change the tag to get this release.

**Verify**
- CI is green on `main`'s tip, which is the commit you're about to tag:
  `gh run list --branch main -L 5`.
- No Container build is still running or queued for `main`
  (`gh run list --workflow container.yml -L 3`), so the commit you tag really
  is the newest one built.

## 2. Tag and publish

**Do**
- Tag `main`'s tip: `git tag vX.Y.Z origin/main && git push origin vX.Y.Z`, or
  draft the release in the GitHub UI with a new tag targeting `main`.
- Publish the release with the rewritten notes as its body.

**Verify**
- Both workflows started for the tag:
  `gh run list -L 5 --json workflowName,headBranch,status`, filtered to
  `headBranch == "vX.Y.Z"`. You should see `Container` and `Mobile release`.
- If `Container` didn't start (its path filter can skip a tag whose commit
  touched no `server/`/`deploy/` files), run it by hand from the tag:
  `gh workflow run container.yml --ref vX.Y.Z`.

## 3. Check what was built

**Do** wait for both workflows to finish green.

**Verify**
- `:latest`, `:X.Y.Z`, `:X.Y` and (when the tag is `main`'s tip) `:edge` share
  one digest:
  ```
  for t in latest X.Y.Z X.Y edge; do
    docker buildx imagetools inspect ghcr.io/sjefferson99/simple-activity-tracker-server:$t \
      --format '{{json .Manifest.Digest}}'
  done
  ```
  For a pre-release (`-rc1`), only `:X.Y.Z-rc1` (and `:edge` at main's tip) move.
- The image reports the plain version:
  `docker run --rm --entrypoint printenv ghcr.io/sjefferson99/simple-activity-tracker-server:X.Y.Z SAT_BUILD_VERSION`
  prints `X.Y.Z`, with no `+N.g…` suffix.
- The release has `simple-activity-tracker-X.Y.Z.apk` attached
  (`gh release view vX.Y.Z --json assets`). The mobile build takes a few
  minutes longer than the release itself.

## 4. Deploy

**Do** for every deployment you run, whichever tag it follows:
- Check which tag it runs: `grep SR_IMAGE_TAG .env`, and the image line in the
  compose file if the host keeps its own copy (`docker compose images`).
  `latest` and `edge` both pick up a release cut from `main`'s tip; `X.Y` only
  picks up a patch release in the same minor line; `X.Y.Z` never moves.
- `docker compose pull <service> && docker compose up -d`.
- Install the release APK on the phones, or confirm they're on a build at least
  as new (same signing key: README "Cutting a release").

**Verify**
- `docker exec <container> printenv SAT_BUILD_VERSION` prints exactly `X.Y.Z`.
  A `+N.g…` suffix means the host is on an `:edge` build from before the tag.
  Check step 3, and if `:edge` didn't move, run the Container workflow by hand
  from `main` (`gh workflow run container.yml --ref main`). On `main`'s tagged
  tip it builds as plain `X.Y.Z`.
- The container is `(healthy)` and its logs are clean. If the release bumped
  `ANALYSIS_VERSION`, watch for `Reanalysis finished`.

## 5. Confirm in the product

**Verify**
- The web footer (signed in) reads `Simple Activity Tracker X.Y.Z · API level N`.
- The app's settings page shows the app and server versions, both `X.Y.Z`.
- One feature from the release notes works end to end against the deployed
  server.

## Known ways a release goes missing

- **A host follows `:edge` and the tag build didn't move it.** Before the fix
  for this (a tag at `main`'s tip now also publishes `:edge`), hosts on `:edge`
  showed `X.Y.Z-1+N.g…` until the next server merge. If it ever happens again,
  run the workflow by hand from `main` (step 4).
- **A parallel build moved `:edge` backwards.** Container builds now queue per
  ref, so the newest commit is always published last. If `SAT_BUILD_VERSION` on
  `:edge` names an older commit than `main`'s newest server change, check that
  the `concurrency` block in `container.yml` is still there.
- **A host is pinned to `X.Y`.** A minor release doesn't move it (step 1's
  upgrade note).
- **The host was pulled before the push finished.** `:latest` moves only when the
  tag's Container run finishes (about 2 minutes after tagging). Pull again.
