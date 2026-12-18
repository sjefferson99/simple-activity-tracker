# Run plan and training plan templates

Every Simple Activity Tracker server subscribes its users to this folder by
default. Each subfolder shows up as a group on the Run plans page (and, for
training plans, the Training plans page) and on the phone, and users can
switch groups on or off under **Plans → Library**. Users can edit a run plan
template in place; a training plan template is copied to change it.

You can publish your own templates the same way: put a folder like this one in
any GitHub, GitLab, Gitea or Forgejo repo (public, or private with an access
token) and add the repo on the Library page.

## Layout

```
splits/
  couch-to-5k/
    _folder.json          optional: {"name": "Couch to 5K", "description": "…"}
    week-1.json           one run plan per file
    training-plan.json    optional: training plans built from this folder's run plans
  intervals/
    …
```

A file directly under `splits/` goes in a "General" group. Without
`_folder.json`, a group is named after its directory.

## A run plan file

Each file is one run plan: a list of splits (sections of the run), each with
a size and a target. It's the same format the web app's **Export** gives you
for one run plan, so the easiest way to write one is to build it in the
editor and export it:

```json
{
  "format": "sat-split-config",
  "version": 1,
  "uid": "a UUID, so the template keeps its identity if you rename or move the file",
  "name": "Couch to 5K week 1",
  "plan": {
    "split_type": "time_min",
    "split_value": 1,
    "rolling_target_mps": null,
    "custom_splits": [[300, null], [60, null], [90, 2.5], [300, null]],
    "custom_target_paces": ["walk", "slow_run", "C25K stride", "walk"],
    "paces": [{"name": "C25K stride", "target_mps": 2.5}],
    "targets_as": "pace"
  }
}
```

- `split_type`: `distance_km`, `distance_mi` or `time_min`. Custom split sizes
  are metres for distance plans and seconds for time plans.
- A target is a speed in metres per second (`1000 / seconds per km`), `null`
  for no target, or a **pace name**. `targets_as` says whether the app shows
  targets as pace or speed.
- **Pace names** (`custom_target_paces`, one entry per split, `null` for a
  plain number; `rolling_target_pace` for a rolling plan) let each user run
  the plan at their own speed:
  - `walk`, `slow_run`, `fast_run` and `sprint` are the user's **core
    paces**, which they set in Settings. Nothing is set for them, so a
    template using these never prescribes a speed. Leave the number `null`.
  - Any other name must be defined in the plan's own `paces` list (up to 20,
    names up to 40 characters, not a core pace's name). Prefix names with the
    plan's name (`C25K stride`) to keep them apart from others. Put the same
    number in `custom_splits`, so older servers still have it.
  - A file that uses a name it doesn't define is skipped when the repo syncs.
- **Heart rate targets** (optional): `custom_hr_targets` (one entry per
  split, `null` for none) or `rolling_hr_target` for a rolling plan. An
  entry is a zone, `{"zone": 2, "bound": "in"}` (`bound` is `in`, `at_most`
  or `at_least`; zones 1–5), or a range in whole bpm,
  `{"min_bpm": 130, "max_bpm": 148}`, with either end left out for "at
  least" or "at most" (30–240, lowest below highest). Prefer zones in a
  template: each runner's own zones turn them into bpm when they start, just
  as core paces do. For example
  `"custom_hr_targets": [{"zone": 2, "bound": "in"}, null, {"max_bpm": 162}]`.
  Servers and apps older than heart rate targets ignore them.
- An optional `layout` groups `custom_splits` into repeat blocks
  (`{"repeat": 8, "splits": [[60, null], [90, null]], "paces": ["slow_run", "walk"]}`;
  a single split is `{"split": [300, null], "pace": "walk"}`). Heart rate
  targets go beside them the same way: `"hr_targets"` on a block (one per
  split in it), `"hr_target"` on a single split. It must expand to exactly
  `custom_splits`, `custom_target_paces` and `custom_hr_targets`. Up to 50
  splits after repeats.
- Change a template by editing its file; servers pick the change up on their
  next sync (about daily). Delete the file to withdraw it.

## A training plan file

A training plan is a list of steps, each one of the folder's run plans and
how many times to run it, worked through in order (Couch to 5K: week 1 three
times, then week 2 three times, …). A file whose `format` is
`sat-training-plan` is read as one; it sits in the folder beside the run
plans it uses, and is hidden and shown with that folder. Users start it as
it is and their progress is kept on their server; to change it, they copy
it.

```json
{
  "format": "sat-training-plan",
  "version": 1,
  "uid": "a UUID, so the training plan keeps its identity",
  "name": "Couch to 5K",
  "description": "Optional, shown under the name.",
  "steps": [
    {"uid": "a UUID", "label": "Week 1", "run_plan_uid": "the week 1 run plan's uid", "repeats": 3},
    {"uid": "a UUID", "label": "Week 2", "run_plan_uid": "the week 2 run plan's uid", "repeats": 3}
  ]
}
```

- `run_plan_uid` is the `uid` of a run plan file **in the same repo**. A step
  whose run plan isn't there shows as "run plan missing" and the sync lists a
  warning.
- `repeats` is 1–50; `label` (optional) up to 100 characters; up to 200
  steps.
- Give every step a `uid`: it's how a runner's ticks stay with the right
  step when you reorder, add or remove steps later.
- Servers older than training plan templates show one warning for this file
  and otherwise ignore it.
