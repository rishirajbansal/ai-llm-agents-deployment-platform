"""Who is calling, and what may they do.

AUTH_MODE
  jwt    (Fargate, behind API Gateway) The caller sends a Cognito ID token (Authorization: Bearer ...).
         API Gateway's JWT authorizer has already checked it; the agent checks it again itself: RS256
         signature against the user pool's keys (COGNITO_JWKS, passed in by Terraform, so no internet
         access is needed), issuer, audience (app client), token_use=id, expiry, verified e-mail.
         Requests from 127.0.0.1 (ECS Exec tests inside the task) count as "service:in-task" when
         TRUST_LOCALHOST=true.
  iam    (AgentCore) AgentCore already authenticated the caller with SigV4; the caller is a trusted service.
  none   (local runs, unit tests)

Rules enforced by the service:
  * a conversation belongs to the user who started it: thread ids are namespaced by the caller's subject;
  * approving or rejecting a ticket draft needs the "approvers" group (or a trusted service identity);
  * the approver recorded on the ticket comes from the identity, never from the request body.
"""

from __future__ import annotations

import hashlib
import json
import os
from dataclasses import dataclass, field
from functools import lru_cache

APPROVER_GROUP = os.environ.get("APPROVER_GROUP", "approvers")
LEEWAY_SECONDS = 30


class Unauthenticated(Exception):
    pass


@dataclass(frozen=True)
class Identity:
    subject: str                 # namespace for thread ids
    approver_id: str             # recorded as approved_by (e-mail or service:<name>)
    groups: frozenset = field(default_factory=frozenset)
    is_service: bool = False

    @property
    def can_approve(self) -> bool:
        return self.is_service or APPROVER_GROUP in self.groups

    def thread(self, thread_id: str) -> str:
        owner = hashlib.sha256(self.subject.encode()).hexdigest()[:16]
        return f"{owner}/{thread_id}"


def service(name: str) -> Identity:
    return Identity(subject=f"service:{name}", approver_id=f"service:{name}", is_service=True)


@lru_cache
def _keys() -> dict:
    import jwt

    raw = os.environ.get("COGNITO_JWKS")
    if not raw:
        raise Unauthenticated("COGNITO_JWKS is not configured")
    return {k["kid"]: jwt.PyJWK(k).key for k in json.loads(raw)["keys"]}


def verify_token(token: str) -> dict:
    import jwt

    try:
        kid = jwt.get_unverified_header(token).get("kid")
        key = _keys().get(kid)
        if key is None:
            raise Unauthenticated("token signed with an unknown key")
        claims = jwt.decode(
            token, key, algorithms=["RS256"],
            audience=os.environ["COGNITO_CLIENT_ID"], issuer=os.environ["COGNITO_ISSUER"],
            leeway=LEEWAY_SECONDS, options={"require": ["exp", "iat", "sub", "aud", "iss"]},
        )
    except jwt.PyJWTError as e:
        raise Unauthenticated(f"invalid token: {e}") from None
    if claims.get("token_use") != "id":
        raise Unauthenticated("send the Cognito ID token (token_use=id)")
    if not claims.get("email") or claims.get("email_verified") is not True:
        raise Unauthenticated("token has no verified e-mail")
    return claims


def from_request(headers, client_host: str | None) -> Identity:
    mode = os.environ.get("AUTH_MODE", "none")
    if mode == "iam":
        return service("agentcore")
    if mode == "none":
        return service("local")
    if mode != "jwt":
        raise Unauthenticated(f"unknown AUTH_MODE {mode!r}")

    auth = headers.get("authorization", "")
    if auth.lower().startswith("bearer "):
        claims = verify_token(auth[7:].strip())
        return Identity(subject=f"user:{claims['sub']}", approver_id=claims["email"].lower(),
                        groups=frozenset(claims.get("cognito:groups") or []))
    if client_host in ("127.0.0.1", "::1") and os.environ.get("TRUST_LOCALHOST", "false").lower() == "true":
        return service("in-task")
    raise Unauthenticated("missing token: sign in with Cognito and send Authorization: Bearer <id token>")
