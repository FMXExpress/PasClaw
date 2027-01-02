import json
from dataclasses import dataclass, field


@dataclass
class Request:
    method: str
    path: str
    query: dict = field(default_factory=dict)
    headers: dict = field(default_factory=dict)
    body: bytes = b""
    params: dict = field(default_factory=dict)   # path parameters, set by routing
    state: dict = field(default_factory=dict)    # free for middleware


@dataclass
class Response:
    status: int = 200
    body: str = ""
    headers: dict = field(default_factory=dict)


def text(body, status=200, **headers):
    h = {"Content-Type": "text/plain; charset=utf-8"}
    h.update(headers)
    return Response(status, body, h)


def json_response(obj, status=200):
    return Response(status, json.dumps(obj, sort_keys=True), {"Content-Type": "application/json"})
