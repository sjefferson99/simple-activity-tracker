import logging
import sys
import uuid

from fastapi import FastAPI, HTTPException, Request
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, RedirectResponse, Response
from fastapi.staticfiles import StaticFiles
from pydantic import ValidationError

from app.api.v1 import activities as activities_api
from app.api.v1 import admin as admin_api
from app.api.v1 import auth as auth_api
from app.api.v1 import live as live_api
from app.api.v1 import longest_activity as longest_activity_api
from app.api.v1 import me_settings as me_settings_api
from app.api.v1 import server_info as server_info_api
from app.api.v1 import sharing as sharing_api
from app.api.v1 import split_configs as split_configs_api
from app.api.v1 import split_sources as split_sources_api
from app.api.v1 import training_plans as training_plans_api
from app.api_compat import API_LEVEL
from app.config import get_settings
from app.db import check_db_connection
from app.security_headers import SecurityHeadersMiddleware
from app.version import APP_VERSION
from app.web import activities as activities_web
from app.web import admin as admin_web
from app.web import devices as devices_web
from app.web import live as live_web
from app.web import login as login_web
from app.web import progress as progress_web
from app.web import register as register_web
from app.web import settings as settings_web
from app.web import shared_activities as shared_activities_web
from app.web import sharing as sharing_web
from app.web import split_configs as split_configs_web
from app.web import split_library as split_library_web
from app.web import training_plans as training_plans_web
from app.web.paths import STATIC_DIR
from app.web.templating import templates

_logger = logging.getLogger("app.errors")


def create_app() -> FastAPI:
    try:
        settings = get_settings()
    except ValidationError as exc:
        sys.exit(f"Invalid configuration: {exc}")

    app = FastAPI(
        title="Simple Activity Tracker Server",
        # The OpenAPI document versions the API contract, not the release —
        # CI's API-level check reads it (docs/VERSIONING.md §2).
        version=str(API_LEVEL),
        docs_url="/api/docs" if settings.enable_api_docs else None,
        openapi_url="/api/openapi.json" if settings.enable_api_docs else None,
    )
    app.add_middleware(SecurityHeadersMiddleware, settings=settings)

    @app.get("/healthz")
    def healthz() -> dict[str, str]:
        body = {
            "status": "ok",
            "db": "ok" if check_db_connection() else "error",
        }
        # Version disclosure is only useful for debugging, same as the docs —
        # see SR_ENABLE_API_DOCS and S7 in docs/SERVER-PRODUCTION-PLAN.md.
        if settings.enable_api_docs:
            body["version"] = APP_VERSION
        return body

    app.include_router(auth_api.router)
    app.include_router(auth_api.me_router)
    app.include_router(server_info_api.router)
    app.include_router(activities_api.router)
    app.include_router(admin_api.router)
    app.include_router(split_configs_api.router)
    app.include_router(split_sources_api.router)
    app.include_router(training_plans_api.router)
    app.include_router(training_plans_api.attempts_router)
    app.include_router(live_api.router)
    app.include_router(sharing_api.users_router)
    app.include_router(sharing_api.me_router)
    app.include_router(me_settings_api.router)
    app.include_router(longest_activity_api.router)

    app.include_router(login_web.router)
    app.include_router(activities_web.router)
    app.include_router(devices_web.router)
    app.include_router(settings_web.router)
    app.include_router(register_web.router)
    app.include_router(admin_web.router)
    app.include_router(split_library_web.router)
    app.include_router(split_configs_web.router)
    app.include_router(training_plans_web.router)
    app.include_router(sharing_web.router)
    app.include_router(shared_activities_web.router)
    app.include_router(live_web.router)
    app.include_router(progress_web.router)

    app.mount("/static", StaticFiles(directory=str(STATIC_DIR)), name="static")

    @app.exception_handler(HTTPException)
    def api_error_handler(request: Request, exc: HTTPException) -> Response:
        # app.web.deps.get_web_user() raises a bare 303 + Location to send a
        # signed-out browser to /login — that must stay a plain redirect, not
        # get wrapped in the JSON/HTML error bodies below.
        if exc.status_code == 303 and exc.headers and "Location" in exc.headers:
            return RedirectResponse(url=exc.headers["Location"], status_code=303)

        if not _wants_json(request):
            template = "not_found.html" if exc.status_code == 404 else "error.html"
            return templates.TemplateResponse(
                request, template, {"user": None}, status_code=exc.status_code, headers=exc.headers
            )

        # app.api.v1.errors.api_error() builds detail={"error": {...}} to
        # match the plan's flat error shape — FastAPI's default handler
        # would otherwise nest it one level deeper as {"detail": {"error":
        # ...}}. A plain HTTPException (detail=str, from framework/validation
        # code we don't control) is wrapped into the same shape here so
        # every error response has one consistent contract.
        if isinstance(exc.detail, dict) and "error" in exc.detail:
            body = exc.detail
        else:
            body = {"error": {"code": "http_error", "message": str(exc.detail)}}
        return JSONResponse(status_code=exc.status_code, content=body, headers=exc.headers)

    @app.exception_handler(RequestValidationError)
    def validation_error_handler(request: Request, exc: RequestValidationError) -> Response:
        message = "; ".join(
            f"{'.'.join(str(p) for p in err['loc'])}: {err['msg']}" for err in exc.errors()
        )
        if not _wants_json(request):
            return templates.TemplateResponse(
                request, "error.html", {"user": None}, status_code=422
            )
        body = {"error": {"code": "validation_error", "message": message}}
        return JSONResponse(status_code=422, content=body)

    @app.exception_handler(Exception)
    def unhandled_error_handler(request: Request, exc: Exception) -> Response:
        correlation_id = uuid.uuid4().hex[:12]
        _logger.exception("unhandled error correlation_id=%s", correlation_id)
        if not _wants_json(request):
            return templates.TemplateResponse(
                request,
                "error.html",
                {"user": None, "correlation_id": correlation_id},
                status_code=500,
                headers={"X-Correlation-Id": correlation_id},
            )
        body = {
            "error": {
                "code": "internal_error",
                "message": "An unexpected error occurred.",
                "correlation_id": correlation_id,
            }
        }
        return JSONResponse(
            status_code=500, content=body, headers={"X-Correlation-Id": correlation_id}
        )

    return app


def _wants_json(request: Request) -> bool:
    """API routes and htmx fragment requests always get the JSON error
    contract; a plain browser navigation gets an HTML error page instead —
    see R6 in docs/SERVER-PRODUCTION-PLAN.md."""
    if request.url.path.startswith("/api/"):
        return True
    return request.headers.get("hx-request") == "true"


app = create_app()
