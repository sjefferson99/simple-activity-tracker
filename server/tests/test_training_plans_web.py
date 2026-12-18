"""Training plan web pages (issue #311, docs/TRAINING-PLANS-PLAN.md §3.3): the
list, the editor, a training plan's page and the activity page's "Count
toward a training plan"."""

import re
import uuid
from datetime import UTC, datetime, timedelta

from tests.conftest import HTMX, upload_sample_activity, web_login
from tests.test_training_plans_api import _create, _run_plan, _start, _tick

_ADMIN = ("admin@example.com", "admin-password-123")


def _login(client) -> None:
    web_login(client, *_ADMIN)


def _form(**fields):
    data = {"plan_id": "", "name": "C25K", "description": ""}
    data.update(fields)
    return data


class TestAccess:
    def test_signed_out_redirects(self, app_client):
        for path in ("/training-plans", "/training-plans/new"):
            response = app_client.get(path, follow_redirects=False)
            assert response.status_code == 303
            assert response.headers["location"] == "/login"

    def test_mutations_need_the_htmx_header(self, app_client, auth_headers):
        _login(app_client)
        assert app_client.post("/training-plans", data=_form()).status_code == 403
        assert app_client.delete("/training-plans/x").status_code == 403
        assert app_client.post("/training-plans/x/start").status_code == 403
        assert app_client.delete("/training-plans/completions/x").status_code == 403
        assert app_client.post("/activities/x/training-plans", data={}).status_code == 403

    def test_nav_has_training_plans(self, app_client, auth_headers):
        _login(app_client)
        assert 'href="/training-plans"' in app_client.get("/training-plans").text

    def test_another_users_plan_is_not_found(self, app_client, auth_headers):
        from tests.conftest import OTHER_USER_PASSWORD, create_user

        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        create_user("other@example.com", "Other")
        web_login(app_client, "other@example.com", OTHER_USER_PASSWORD)
        assert app_client.get(f"/training-plans/{plan['id']}").status_code == 404
        response = app_client.delete(f"/training-plans/{plan['id']}", headers=HTMX)
        assert response.status_code == 404


class TestEditor:
    def test_create(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        _login(app_client)
        page = app_client.get("/training-plans/new")
        assert page.status_code == 200
        assert f'value="{w1}"' in page.text
        assert '<optgroup label="My run plans">' in page.text
        response = app_client.post(
            "/training-plans",
            headers=HTMX,
            data=_form(
                description="Nine weeks",
                step_id=["", ""],
                step_config=[w1, w1],
                step_repeats=["3", "2"],
                step_label=["Week 1", ""],
            ),
        )
        assert response.status_code == 200, response.text
        location = response.headers["HX-Redirect"]
        assert re.fullmatch(r"/training-plans/[0-9a-f-]{36}", location)
        page = app_client.get(location).text
        assert "Nine weeks" in page
        assert "Week 1" in page
        assert "Step 2" in page
        assert "Not started" in page

    def test_errors_rerender_with_what_was_typed(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        _login(app_client)
        bad_repeats = app_client.post(
            "/training-plans",
            headers=HTMX,
            data=_form(step_id=[""], step_config=[w1], step_repeats=["x"], step_label=["Wk"]),
        )
        assert bad_repeats.status_code == 400
        assert "Step 1: repeat it between 1 and 50 times." in bad_repeats.text
        assert 'value="Wk"' in bad_repeats.text
        no_run_plan = app_client.post(
            "/training-plans",
            headers=HTMX,
            data=_form(step_id=[""], step_config=[""], step_repeats=["1"], step_label=[""]),
        )
        assert no_run_plan.status_code == 400
        assert "Step 1: choose a run plan." in no_run_plan.text
        no_name = app_client.post("/training-plans", headers=HTMX, data=_form(name=" "))
        assert no_name.status_code == 400

    def test_name_conflict(self, app_client, auth_headers):
        _create(app_client, auth_headers, [])
        _login(app_client)
        response = app_client.post("/training-plans", headers=HTMX, data=_form())
        assert response.status_code == 409
        assert "already exists" in response.text

    def test_add_remove_and_move_steps(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        _login(app_client)
        base = {
            "step_id": ["", ""],
            "step_config": [w1, ""],
            "step_repeats": ["3", "1"],
            "step_label": ["A", "B"],
        }

        def labels(op: str) -> list[str]:
            response = app_client.post(
                "/training-plans/editor/steps", headers=HTMX, data={"op": op, **base}
            )
            assert response.status_code == 200
            return re.findall(r'name="step_label" value="([^"]*)"', response.text)

        assert labels("add") == ["A", "B", ""]
        assert labels("remove-0") == ["B"]
        assert labels("up-1") == ["B", "A"]
        assert labels("down-0") == ["B", "A"]
        assert labels("down-1") == ["A", "B"]  # already last

    def test_edit_saves_the_step_list(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        w2 = _run_plan(app_client, auth_headers, "5k")
        plan = _create(
            app_client,
            auth_headers,
            [{"split_config_id": w1, "repeats": 1}, {"split_config_id": w2, "repeats": 1}],
        )
        _start(app_client, auth_headers, plan["id"])
        _login(app_client)
        page = app_client.get(f"/training-plans/{plan['id']}/edit").text
        assert 'data-testid="active-note"' in page
        first, second = (s["id"] for s in plan["steps"])
        response = app_client.post(
            "/training-plans",
            headers=HTMX,
            data=_form(
                plan_id=plan["id"],
                name="C25K",
                step_id=[second],
                step_config=[w2],
                step_repeats=["2"],
                step_label=["Only"],
            ),
        )
        assert response.status_code == 200, response.text
        got = app_client.get(f"/api/v1/training-plans/{plan['id']}", headers=auth_headers).json()
        assert [(s["id"], s["repeats"], s["label"]) for s in got["steps"]] == [(second, 2, "Only")]
        assert first not in {s["id"] for s in got["steps"]}

    def test_editor_has_no_attempt_dates(self, app_client, auth_headers):
        # They moved to the attempt on the plan's page (issue #335).
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        _start(app_client, auth_headers, plan["id"])
        _login(app_client)
        assert 'name="started_on"' not in app_client.get(f"/training-plans/{plan['id']}/edit").text

    def test_missing_run_plan_asks_for_one(self, app_client, auth_headers):
        w1 = _run_plan(app_client, auth_headers, "3k")
        plan = _create(app_client, auth_headers, [{"split_config_id": w1, "repeats": 1}])
        app_client.delete(f"/api/v1/split-configs/{w1}", headers=auth_headers)
        _login(app_client)
        assert (
            "Run plan missing: choose one"
            in app_client.get(f"/training-plans/{plan['id']}/edit").text
        )
        assert (
            'data-testid="run-plan-missing"' in app_client.get(f"/training-plans/{plan['id']}").text
        )


class TestPlanPage:
    def _plan(self, app_client, auth_headers, size: str = "5k"):
        run_plan = _run_plan(app_client, auth_headers, size)
        plan = _create(
            app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 2, "label": "Wk 1"}]
        )
        _login(app_client)
        return plan, plan["steps"][0]["id"]

    def test_start_mark_a_run_done_and_uncheck(self, app_client, auth_headers):
        plan, step_id = self._plan(app_client, auth_headers)
        started = app_client.post(f"/training-plans/{plan['id']}/start", headers=HTMX)
        assert started.status_code == 200
        assert "In progress" in started.text
        assert 'data-testid="next"' in started.text
        # One row per run, each with its own buttons.
        assert started.text.count('data-testid="run"') == 2
        assert 'data-testid="extra-runs-help"' in started.text
        attempt_id = re.search(r"/training-plans/attempts/([0-9a-f-]{36})/", started.text)[1]
        run2 = f"/training-plans/attempts/{attempt_id}/steps/{step_id}/runs/2"
        done = app_client.post(f"{run2}/done", headers=HTMX)
        assert "Marked done" in done.text
        assert ">1 of 2 runs<" in done.text
        assert ">1 of 2 done<" in done.text
        assert 'aria-label="Wk 1, run 2 done"' in done.text
        assert 'aria-label="Wk 1, run 1 not done"' in done.text
        # A marked-done run is unchecked (red button, the app's own dialog).
        assert 'data-confirm-label="Uncheck"' in done.text
        assert '<button class="danger small"' in done.text
        # Done again: an extra run, kept with it.
        again = app_client.post(f"{run2}/done", headers=HTMX)
        assert 'data-testid="extra-run"' in again.text
        assert ">1 of 2 runs<" in again.text
        completion_id = re.search(r"/training-plans/completions/([0-9a-f-]{36})", done.text)[1]
        unchecked = app_client.delete(f"/training-plans/completions/{completion_id}", headers=HTMX)
        assert 'data-testid="extra-run"' not in unchecked.text
        assert ">1 of 2 runs<" in unchecked.text
        assert (
            app_client.post(
                f"/training-plans/attempts/{attempt_id}/steps/{step_id}/runs/3/done", headers=HTMX
            ).status_code
            == 422
        )
        restart = app_client.post(f"/training-plans/{plan['id']}/start", headers=HTMX)
        assert restart.status_code == 409
        assert "already been started" in restart.text

    def test_assign_shows_the_tolerance_first(self, app_client, auth_headers, sample_gpx_bytes):
        plan, step_id = self._plan(app_client, auth_headers)
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        activity_id = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes).json()[
            "id"
        ]
        run1 = f"/training-plans/attempts/{attempt_id}/steps/{step_id}/runs/1"
        panel = app_client.get(f"{run1}/assign")
        # A list in the page with distance and time, not a select.
        assert f'name="activity_id" value="{activity_id}"' in panel.text
        assert '<select name="activity_id"' not in panel.text
        assert "3.02 km" in panel.text
        assert "14:59" in panel.text
        check = app_client.post(f"{run1}/check", headers=HTMX, data={"activity_id": activity_id})
        assert check.status_code == 200
        assert "didn&#39;t match the plan (40% short)" in check.text
        assert "Wk 1, run 1 of 2?" in check.text
        assert "warning-banner" in check.text
        # Assign with no activity is refused, not taken as marked done.
        empty = app_client.post(f"{run1}/assign", headers=HTMX, data={"activity_id": ""})
        assert empty.status_code == 422
        assert "Choose an activity." in empty.text
        assert ">0 of 2 runs<" in empty.text
        assigned = app_client.post(
            f"{run1}/assign", headers=HTMX, data={"activity_id": activity_id}
        )
        assert assigned.status_code == 200
        assert 'data-testid="tick-warning"' in assigned.text
        assert f'href="/activities/{activity_id}"' in assigned.text
        # An activity's tick is unlinked, not unchecked.
        assert 'data-confirm-label="Unlink"' in assigned.text
        # Once counted, it isn't offered again for this attempt.
        panel = app_client.get(f"{run1}/assign")
        assert f'value="{activity_id}"' not in panel.text
        listing = app_client.get("/training-plans").text
        assert 'data-testid="warnings"' in listing
        assert "1 of 2" in listing
        assert "Wk 1, run 2 of 2" in listing

    def test_abandon_and_previous_attempts(self, app_client, auth_headers):
        plan, step_id = self._plan(app_client, auth_headers)
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        _tick(app_client, auth_headers, attempt_id, step_id)
        abandoned = app_client.post(f"/training-plans/attempts/{attempt_id}/abandon", headers=HTMX)
        assert "Not started" in abandoned.text
        assert 'data-testid="previous-attempts"' in abandoned.text
        previous = app_client.get(f"/training-plans/{plan['id']}?attempt={attempt_id}")
        assert 'data-testid="previous-attempt"' in previous.text
        assert "Abandoned" in previous.text
        assert "Marked done" in previous.text
        # An abandoned attempt offers no new ticks.
        assert "/done" not in previous.text

    def test_edit_the_start_date(self, app_client, auth_headers):
        plan, _step_id = self._plan(app_client, auth_headers)
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        today = datetime.now(UTC).date()
        page = app_client.get(f"/training-plans/{plan['id']}").text
        assert f'name="started_on" value="{today.isoformat()}"' in page
        # In progress: no finish date to edit.
        assert 'name="ended_on"' not in page
        url = f"/training-plans/attempts/{attempt_id}/dates"

        def started() -> str:
            got = app_client.get(
                f"/api/v1/training-plan-attempts/{attempt_id}", headers=auth_headers
            )
            return str(got.json()["started_at"])

        unchanged = started()
        # The same date keeps the time it was started.
        assert app_client.post(url, headers=HTMX, data={"started_on": today}).status_code == 200
        assert started() == unchanged
        saved = app_client.post(url, headers=HTMX, data={"started_on": "2026-01-05"})
        assert saved.status_code == 200
        assert 'value="2026-01-05"' in saved.text
        assert started().startswith("2026-01-05T12:00:00")
        future = app_client.post(
            url, headers=HTMX, data={"started_on": (today + timedelta(days=5)).isoformat()}
        )
        assert future.status_code == 400
        assert "can&#39;t be in the future" in future.text
        assert 'class="tp-dates" open' in future.text
        assert 'class="tp-dates" open' not in saved.text
        assert app_client.post(url, headers=HTMX, data={"started_on": "soon"}).status_code == 400
        assert started().startswith("2026-01-05")

    def test_edit_a_previous_attempts_dates(self, app_client, auth_headers):
        plan, step_id = self._plan(app_client, auth_headers)
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        _tick(app_client, auth_headers, attempt_id, step_id)
        app_client.post(f"/training-plans/attempts/{attempt_id}/abandon", headers=HTMX)
        page = app_client.get(f"/training-plans/{plan['id']}?attempt={attempt_id}").text
        assert 'name="ended_on"' in page
        assert "Abandoned on" in page
        url = f"/training-plans/attempts/{attempt_id}/dates"

        def dates() -> tuple[str, str]:
            got = app_client.get(
                f"/api/v1/training-plan-attempts/{attempt_id}", headers=auth_headers
            ).json()
            return str(got["started_at"]), str(got["ended_at"])

        saved = app_client.post(
            url, headers=HTMX, data={"started_on": "2026-01-05", "ended_on": "2026-03-01"}
        )
        assert saved.status_code == 200
        # Still showing the attempt that was edited.
        assert 'data-testid="previous-attempt"' in saved.text
        assert dates()[0].startswith("2026-01-05T12:00:00")
        assert dates()[1].startswith("2026-03-01T12:00:00")
        # A finish before the start, or none at all, is refused and changes neither.
        before = app_client.post(
            url, headers=HTMX, data={"started_on": "2026-02-01", "ended_on": "2026-01-10"}
        )
        assert before.status_code == 400
        assert "before the start date" in before.text
        missing = app_client.post(url, headers=HTMX, data={"started_on": "2026-02-01"})
        assert missing.status_code == 400
        assert dates()[0].startswith("2026-01-05")
        assert dates()[1].startswith("2026-03-01")
        # Finished the day it started.
        same = app_client.post(
            url, headers=HTMX, data={"started_on": "2026-03-01", "ended_on": "2026-03-01"}
        )
        assert same.status_code == 200

    def test_dates_of_an_unknown_attempt_are_not_found(self, app_client, auth_headers):
        self._plan(app_client, auth_headers)
        missing = app_client.post(
            f"/training-plans/attempts/{uuid.uuid4()}/dates",
            headers=HTMX,
            data={"started_on": "2026-01-05"},
        )
        assert missing.status_code == 404

    def test_delete(self, app_client, auth_headers):
        plan, _step_id = self._plan(app_client, auth_headers)
        _start(app_client, auth_headers, plan["id"])
        page = app_client.get(f"/training-plans/{plan['id']}").text
        assert "and its 1 attempt?" in page
        response = app_client.delete(f"/training-plans/{plan['id']}", headers=HTMX)
        assert response.headers["HX-Redirect"] == "/training-plans"
        assert app_client.get(f"/training-plans/{plan['id']}").status_code == 404


class TestAssignPicker:
    """Issue #332: every activity reachable a page at a time, with filters,
    a date sort and tags."""

    def _setup(self, app_client, auth_headers):
        run_plan = _run_plan(app_client, auth_headers, "3k")
        plan = _create(
            app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 2, "label": "Wk 1"}]
        )
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        _login(app_client)
        step_id = plan["steps"][0]["id"]
        return f"/training-plans/attempts/{attempt_id}/steps/{step_id}/runs/1/assign"

    @staticmethod
    def _ids(html: str) -> list[str]:
        return re.findall(r'name="activity_id" value="([^"]+)"', html)

    def test_pages_through_every_activity(self, app_client, auth_headers):
        from app.web.training_plans import ASSIGN_PAGE_SIZE

        url = self._setup(app_client, auth_headers)
        made = _insert_activities(
            [datetime(2026, 1, 1, 7, tzinfo=UTC) + timedelta(days=i) for i in range(55)]
        )
        panel = app_client.get(url).text
        first = self._ids(panel)
        assert len(first) == ASSIGN_PAGE_SIZE
        # Newest first, the newest picked.
        assert first[0] == made[-1]
        assert "checked" in panel.split(first[1])[0]
        assert 'data-testid="assign-more"' in panel
        assert "offset=50" in panel
        rows = app_client.get(url, params={"offset": 50, "part": "rows"}).text
        rest = self._ids(rows)
        assert rest == list(reversed(made[:5]))
        assert "assign-more" not in rows
        assert "checked" not in rows
        assert "tp-filter" not in rows

    def test_filters_sort_and_tags(self, app_client, auth_headers):
        url = self._setup(app_client, auth_headers)
        day = datetime(2026, 3, 1, 7, tzinfo=UTC)
        run1, ride, run2, old = _insert_activities(
            [day, day + timedelta(days=1), day + timedelta(days=2), day - timedelta(days=60)],
            types=["running", "cycling", "running", "running"],
            tags={0: "strava", 1: "strava"},
        )
        panel = app_client.get(url).text
        assert self._ids(panel) == [run2, ride, run1, old]
        assert '<span class="badge">strava</span>' in panel
        tag_id = re.search(r'<option value="([^"]+)" >strava</option>', panel).group(1)
        assert f'<option value="not:{tag_id}" >Not strava</option>' in panel
        # The type is a column.
        assert '<span class="badge type-cycling">Cycle</span>' in panel
        assert 'aria-sort="descending"' in panel

        def ids(**params):
            response = app_client.get(url, params={"part": "list", **params})
            assert response.status_code == 200
            # Only the list: the filters stay as the user left them.
            assert "tp-filter-type" not in response.text
            return self._ids(response.text)

        assert ids(activity_type="running") == [run2, run1, old]
        assert ids(tag=tag_id) == [ride, run1]
        assert ids(tag=tag_id, activity_type="running") == [run1]
        # Without the tag: leaving out the Strava imports, say.
        assert ids(tag=f"not:{tag_id}") == [run2, old]
        assert ids(tag=f"not:{tag_id}", activity_type="cycling") == []
        assert ids(date_from="2026-03-01", date_to="2026-03-02") == [ride, run1]
        assert ids(date_to="2026-02-28") == [old]
        # A date input allows the year 9999: no day after its last one.
        assert ids(date_from="0001-01-01", date_to="9999-12-31") == [run2, ride, run1, old]
        assert ids(dir="asc") == [old, run1, ride, run2]
        # Nonsense is no filter, not an error.
        assert ids(activity_type="x", tag="nope", date_from="soon", dir="up") == [
            run2,
            ride,
            run1,
            old,
        ]
        empty = app_client.get(url, params={"part": "list", "date_from": "2027-01-01"}).text
        assert 'data-testid="assign-none-match"' in empty
        # The whole panel shows the filters it was opened with.
        panel = app_client.get(url, params={"activity_type": "cycling", "tag": tag_id}).text
        assert '<option value="cycling" selected>' in panel
        assert f'<option value="{tag_id}" selected>' in panel
        assert self._ids(panel) == [ride]
        panel = app_client.get(url, params={"tag": f"not:{tag_id}"}).text
        assert f'<option value="not:{tag_id}" selected>' in panel
        assert "data-tp-reset" in panel

    def test_another_users_tag_is_no_filter(self, app_client, auth_headers):
        from tests.conftest import create_user

        url = self._setup(app_client, auth_headers)
        mine = _insert_activities([datetime(2026, 3, 1, 7, tzinfo=UTC)])
        other = create_user("other@example.com", "Other")
        _insert_activities([datetime(2026, 3, 2, 7, tzinfo=UTC)], user_id=other, tags={0: "x"})
        from app.db import get_session_factory
        from app.models.tag import Tag

        with get_session_factory()() as session:
            other_tag = session.query(Tag).filter_by(user_id=other).one().id
        assert self._ids(app_client.get(url, params={"tag": other_tag}).text) == mine


def _insert_activities(starts, *, types=None, tags=None, user_id=None) -> list[str]:
    """Activity rows straight into the database (no GPX or analysis): the
    picker only needs dates, types and tags. Owned by the admin unless
    `user_id` says otherwise; `tags` maps an index to a tag name."""
    from app.db import get_session_factory
    from app.models.activity import Activity
    from app.models.user import User
    from app.repositories.tags import SqlAlchemyTagRepository

    ids = []
    with get_session_factory()() as session:
        if user_id is None:
            user_id = session.query(User).filter_by(email=_ADMIN[0]).one().id
        repo = SqlAlchemyTagRepository(session)
        for i, started in enumerate(starts):
            activity = Activity(
                user_id=user_id,
                client_activity_id=str(uuid.uuid4()),
                activity_type=(types or [])[i] if types else "running",
                started_at=started,
                ended_at=started + timedelta(minutes=30),
                client_summary={},
                gpx_blob_key=f"{user_id}/{i}.gpx",
                gpx_sha256="0" * 64,
                gpx_bytes=1,
                source_platform="android",
                source_app_version="1.0.0+1",
                created_at=started,
                updated_at=started,
            )
            session.add(activity)
            session.flush()
            if tags and i in tags:
                activity.tags.append(repo.get_or_create(user_id, tags[i]))
            ids.append(activity.id)
        session.commit()
    return ids


class TestActivityPage:
    def test_count_toward_a_training_plan(self, app_client, auth_headers, sample_gpx_bytes):
        run_plan = _run_plan(app_client, auth_headers, "3k")
        plan = _create(
            app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 3, "label": "Wk 1"}]
        )
        attempt_id = _start(app_client, auth_headers, plan["id"]).json()["id"]
        step_id = plan["steps"][0]["id"]
        activity_id = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes).json()[
            "id"
        ]
        _login(app_client)
        page = app_client.get(f"/activities/{activity_id}").text
        target = f"{attempt_id}:{step_id}"
        assert f'value="{target}" selected' in page
        assert "Wk 1 (0 of 3 done)" in page
        check = app_client.post(
            f"/activities/{activity_id}/training-plans/check", headers=HTMX, data={"target": target}
        )
        assert "matched the plan" in check.text
        assert "Wk 1, run 1 of 3?" in check.text
        assert "info-banner" in check.text
        counted = app_client.post(
            f"/activities/{activity_id}/training-plans",
            headers=HTMX,
            data={"attempt_id": attempt_id, "step_id": step_id, "repeat": "1"},
        )
        assert counted.status_code == 200
        assert "Wk 1, run 1 of 3" in counted.text
        assert 'data-confirm-label="Unlink"' in counted.text
        assert 'data-testid="activity-tick"' in counted.text
        assert "C25K" in counted.text
        # Already counted in that attempt, so the picker has nothing left.
        assert 'name="target"' not in counted.text
        completion_id = re.search(
            rf"/activities/{activity_id}/training-plans/([0-9a-f-]{{36}})", counted.text
        )[1]
        unchecked = app_client.delete(
            f"/activities/{activity_id}/training-plans/{completion_id}", headers=HTMX
        )
        assert 'data-testid="activity-tick"' not in unchecked.text
        assert 'name="target"' in unchecked.text

    def test_no_training_plan_in_progress(self, app_client, auth_headers, sample_gpx_bytes):
        activity_id = upload_sample_activity(app_client, auth_headers, sample_gpx_bytes).json()[
            "id"
        ]
        _login(app_client)
        assert "No training plan in progress." in app_client.get(f"/activities/{activity_id}").text


def test_confirmations_use_the_apps_own_dialog(app_client, auth_headers):
    _login(app_client)
    page = app_client.get("/training-plans").text
    assert '<dialog id="confirm-dialog"' in page
    assert "htmx:confirm" in page


def test_editor_inputs_are_styled_like_the_rest(app_client, auth_headers):
    _login(app_client)
    page = app_client.get("/training-plans/new").text
    assert '<input type="text" id="tp-name"' in page
    assert '<input type="text" name="step_label"' in page
    assert '<input type="number" name="step_repeats"' in page


def test_run_plans_page_says_which_training_plans_use_one(app_client, auth_headers):
    run_plan = _run_plan(app_client, auth_headers, "3k")
    _create(app_client, auth_headers, [{"split_config_id": run_plan, "repeats": 1}])
    _login(app_client)
    page = app_client.get("/split-configs").text
    assert "Used by training plan: C25K" in page
    assert "C25K will show &quot;run plan missing&quot; for it." in page
    deleted = app_client.delete(f"/split-configs/{run_plan}", headers=HTMX)
    assert deleted.status_code == 200
