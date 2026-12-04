"""Container entrypoint of the gateway: decide how LiteLLM signs in to Postgres, then start the proxy.

LiteLLM signs in as the database master user. RDS lets a user sign in EITHER with its password OR, once it is a
member of rds_iam, ONLY with an IAM token (the password then fails with "PAM authentication failed"). Which one
works depends on the database, not on the code: a fresh database accepts the password, one that went through the
Phase 4 bootstrap (or an earlier start of this script) accepts only tokens. Instead of a Terraform flag that had
to be flipped by hand at the right moment, this script finds out at every start:

  1. an IAM token works                -> IAM mode
  2. otherwise the password works      -> GRANT rds_iam TO CURRENT_USER, confirm a token works -> IAM mode
                                          (if the grant or the confirmation fails: password mode, logged)
  3. neither answers (database starting, network) -> retry with backoff, then exit 1 (ECS starts a new task)
  4. both are refused                  -> exit 1 at once with the reason

So every environment converges on IAM tokens (short-lived, nothing to rotate) on the gateway's first start, in
Phase 2 already, with no ordering between phases. DB_AUTH_MODE=iam|password forces a mode; auto is the default.
The result is one JSON log line: {"event": "db_auth", "mode": "iam", ...}.
"""

from __future__ import annotations

import json
import os
import sys
import time

AUTH_ERRORS = ("password authentication failed", "pam authentication failed")
# How the LiteLLM base image starts the proxy, most specific first: its entrypoint script (runs the Prisma
# migrations, then the CLI), else the CLI itself. LITELLM_ENTRYPOINT overrides.
ENTRYPOINT_CANDIDATES = ("/app/docker/prod_entrypoint.sh", "/app/docker/entrypoint.sh")


def log(**fields) -> None:
    print(json.dumps({"event": "db_auth", **fields}), flush=True)


def is_auth_error(exc: Exception) -> bool:
    return any(s in str(exc).lower() for s in AUTH_ERRORS)


class Db:
    """The two ways to sign in, with the connection details from the task's environment."""

    def __init__(self, env: dict):
        self.host = env["DATABASE_HOST"]
        self.port = int(env.get("DATABASE_PORT", "5432"))
        self.user = env["DATABASE_USER"]
        self.name = env.get("DATABASE_NAME", "postgres")
        self.sslmode = env.get("DATABASE_SSLMODE", "require")
        self.password = env.get("DATABASE_PASSWORD") or None
        self.region = env.get("AWS_REGION") or env.get("AWS_DEFAULT_REGION")

    def token(self) -> str:
        import boto3  # in the LiteLLM image (Bedrock); signs locally, no network call

        return boto3.client("rds", region_name=self.region).generate_db_auth_token(
            DBHostname=self.host, Port=self.port, DBUsername=self.user)

    def connect(self, secret: str):
        import psycopg  # in the LiteLLM proxy image

        return psycopg.connect(host=self.host, port=self.port, user=self.user, dbname=self.name,
                               password=secret, sslmode=self.sslmode, connect_timeout=10, autocommit=True)

    def try_iam(self) -> None:
        self.connect(self.token()).close()

    def try_password_and_grant(self) -> bool:
        """Sign in with the password; True if rds_iam was granted (or already held)."""
        with self.connect(self.password) as conn:
            try:
                conn.execute("GRANT rds_iam TO CURRENT_USER")
                return True
            except Exception as e:  # e.g. not allowed to grant: stay on the password
                log(step="grant", ok=False, error=str(e)[:200])
                return False


def decide(db: Db, wait_seconds: float = 180, sleep=time.sleep) -> tuple[str, str]:
    """Return (mode, reason). Raises SystemExit when neither way can sign in."""
    deadline = time.monotonic() + wait_seconds
    delay = 2.0
    while True:
        try:
            db.try_iam()
            return "iam", "IAM token accepted"
        except Exception as iam_err:
            iam_refused = is_auth_error(iam_err)
            iam_msg = str(iam_err).strip()[:200]

        if db.password:
            try:
                if db.try_password_and_grant():
                    try:
                        db.try_iam()
                        return "iam", "password accepted; granted rds_iam, IAM token now accepted"
                    except Exception as e:
                        return "password", f"granted rds_iam but the IAM token was refused: {str(e)[:200]}"
                return "password", "password accepted; rds_iam could not be granted"
            except Exception as pw_err:
                if iam_refused and is_auth_error(pw_err):
                    log(mode="none", iam_error=iam_msg, password_error=str(pw_err).strip()[:200])
                    raise SystemExit("db_auth: the database refused both the IAM token and the password")
        elif iam_refused:
            raise SystemExit(f"db_auth: IAM token refused and no DATABASE_PASSWORD to fall back on: {iam_msg}")

        if time.monotonic() >= deadline:
            raise SystemExit(f"db_auth: database not reachable after {wait_seconds:.0f} s: {iam_msg}")
        log(step="retry", in_seconds=delay, error=iam_msg)
        sleep(delay)
        delay = min(delay * 2, 20)


def child_env(env: dict, mode: str) -> dict:
    out = dict(env)
    if mode == "iam":
        out["IAM_TOKEN_DB_AUTH"] = "True"  # LiteLLM mints and refreshes the token itself
        out.pop("DATABASE_PASSWORD", None)  # nothing to leak once tokens work
    else:
        out.pop("IAM_TOKEN_DB_AUTH", None)
    return out


def main(argv: list[str]) -> None:
    env = dict(os.environ)
    # A one-off task with a command override (ECS can override the command, not the entrypoint), e.g.
    # ["python3", "/app/tenants/provision_tenants.py"]: run it as is. Proxy arguments always start with "--".
    if argv and not argv[0].startswith("-"):
        log(step="exec", command=argv[:2], reason="one-off command, not the proxy")
        os.execvp(argv[0], argv)
        return  # only reached when execvp is stubbed (tests)
    forced = env.get("DB_AUTH_MODE", "auto").lower()
    if not env.get("DATABASE_HOST"):
        mode, reason = "none", "no DATABASE_HOST: LiteLLM runs without a database"
    elif forced in ("iam", "password"):
        mode, reason = forced, "forced by DB_AUTH_MODE"
    else:
        mode, reason = decide(Db(env), float(env.get("DB_AUTH_WAIT_SECONDS", "180")))
    log(mode=mode, reason=reason)

    cmd = start_command(env, argv)
    log(step="exec", command=cmd[:2])
    os.execvpe(cmd[0], cmd, child_env(env, mode))


def start_command(env: dict, argv: list[str], exists=os.path.isfile, executable=os.access) -> list[str]:
    if env.get("LITELLM_ENTRYPOINT"):
        return [env["LITELLM_ENTRYPOINT"], *argv]
    for path in ENTRYPOINT_CANDIDATES:
        if exists(path):
            # run through sh when the script isn't marked executable
            return [path, *argv] if executable(path, os.X_OK) else ["sh", path, *argv]
    return ["litellm", *argv]


if __name__ == "__main__":
    main(sys.argv[1:])
