"""Lab 4 (advanced): ETag / If-None-Match для GET /devices.

    from app.middleware.etag import etag_json
    @router.get("/devices")
    async def list_devices(request: Request, user=Depends(current_user)):
        items = await repo.list_for(user.id)
        return etag_json(request, [d.model_dump(mode="json") for d in items])
"""
import hashlib
import json

from fastapi import Request, Response
from fastapi.responses import JSONResponse


def etag_json(request: Request, payload) -> Response:
    body = json.dumps(payload, ensure_ascii=False, sort_keys=True, default=str).encode()
    etag = '"' + hashlib.sha256(body).hexdigest()[:20] + '"'
    if request.headers.get("if-none-match") == etag:
        return Response(status_code=304, headers={"ETag": etag})
    return JSONResponse(content=json.loads(body), headers={"ETag": etag})
