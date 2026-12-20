"""Lab 4: X-Request-ID в каждом ответе (клиент показывает его на экране ошибки).

    from app.middleware.request_id import RequestIdMiddleware
    app.add_middleware(RequestIdMiddleware)
"""
import uuid

from starlette.middleware.base import BaseHTTPMiddleware
from starlette.requests import Request


class RequestIdMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):
        rid = request.headers.get("x-request-id") or uuid.uuid4().hex[:16]
        request.state.request_id = rid
        response = await call_next(request)
        response.headers["X-Request-ID"] = rid
        return response
