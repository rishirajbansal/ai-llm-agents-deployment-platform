"""Database bootstrap Lambda: the only code that uses the RDS master password (besides LiteLLM itself).

Creates, idempotently:
  databases  rag (pgvector chunks), agent (LangGraph checkpoints)
  schema     extension vector, table doc_chunks + indexes in rag (owned by the master user)
  users      rag_reader  SELECT on doc_chunks                       (search_docs tool)
             rag_writer  SELECT/INSERT/DELETE on doc_chunks          (ingestion)
             agent_app   CONNECT on database agent + CREATE on its schema (creates its checkpoint tables)
Each user has no password: it is granted rds_iam and signs in with an IAM auth token, allowed by
rds-db:connect on exactly that user in the caller's IAM role.

Invoked by Terraform (aws_lambda_invocation) after the instance has IAM authentication enabled.
"""

from __future__ import annotations

import json
import logging
import os
import time

from ingestion.store import conninfo, schema_sql

log = logging.getLogger()
log.setLevel("INFO")

USERS = ("rag_reader", "rag_writer", "agent_app")


CONNECT_TIMEOUT = int(os.environ.get("DATABASE_CONNECT_TIMEOUT", "30"))
ATTEMPTS = int(os.environ.get("DATABASE_CONNECT_ATTEMPTS", "4"))
# true when LiteLLM signs in as the master user with IAM tokens: then the master user must stay in rds_iam
MASTER_IAM_AUTH = os.environ.get("MASTER_IAM_AUTH", "false").lower() == "true"


def _open(info: dict, label: str, sleep=time.sleep):
    """Connect with a longer timeout and a few retries: a small burstable instance that is short on CPU
    credits (e.g. after clients hammered it with failing logins) can take well over 10 s to answer."""
    import psycopg

    for attempt in range(1, ATTEMPTS + 1):
        started = time.monotonic()
        try:
            conn = psycopg.connect(**info, autocommit=True)
            log.info("connected to %s as %s (%s) in %.1fs", info["dbname"], info["user"], label, time.monotonic() - started)
            return conn
        except psycopg.OperationalError as e:
            if "PAM authentication failed" in str(e) or "password authentication failed" in str(e) or attempt == ATTEMPTS:
                raise
            log.warning("connect to %s:%s/%s failed after %.1fs (attempt %d/%d): %s",
                        info["host"], info["port"], info["dbname"], time.monotonic() - started, attempt, ATTEMPTS, e)
            sleep(min(5 * attempt, 15))


def _connect(dbname: str):
    """Sign in as the master user with its password; fall back to an IAM token if RDS answers with
    "PAM authentication failed", which happens when the master user (wrongly) inherits rds_iam."""
    import psycopg

    info = {**conninfo(dbname), "connect_timeout": CONNECT_TIMEOUT}
    try:
        return _open(info, "password")
    except psycopg.OperationalError as e:
        if "PAM authentication failed" not in str(e):
            raise
        import boto3

        log.info("password login refused (master user is in rds_iam): signing in with an IAM token")
        info["password"] = boto3.client("rds").generate_db_auth_token(
            DBHostname=info["host"], Port=info["port"], DBUsername=info["user"])
        return _open(info, "IAM token")


_IAM_PATHS = """
WITH RECURSIVE up(first_hop, grantor, oid) AS (
    SELECT m.roleid, m.grantor, m.roleid FROM pg_auth_members m
     WHERE m.member = (SELECT oid FROM pg_roles WHERE rolname = current_user) AND m.inherit_option
    UNION
    SELECT up.first_hop, up.grantor, m.roleid FROM pg_auth_members m JOIN up ON m.member = up.oid
     WHERE m.inherit_option)
SELECT DISTINCT pg_get_userbyid(first_hop), pg_get_userbyid(grantor) FROM up
 WHERE oid = (SELECT oid FROM pg_roles WHERE rolname = 'rds_iam')
"""


def _memberships(conn) -> list[str]:
    """The master user's role memberships, for the result (diagnostics)."""
    return [f"{r} (grantor {g}, admin={a}, inherit={i})" for r, g, a, i in conn.execute(
        """SELECT pg_get_userbyid(roleid), pg_get_userbyid(grantor), admin_option, inherit_option FROM pg_auth_members
           WHERE member = (SELECT oid FROM pg_roles WHERE rolname = current_user) ORDER BY 1""").fetchall()]


def _rebuild_role(role: str, dbs: list[str], done: list) -> None:
    """Drop and recreate an app user: the one sure way to remove every membership the master user has in it,
    whoever granted it. Objects it owns are handed to the master user first (the bootstrap grants them back)."""
    from psycopg import sql

    ident = sql.Identifier(role)
    for db in dbs:
        with _connect(db) as conn:
            conn.execute(sql.SQL("REASSIGN OWNED BY {} TO CURRENT_USER").format(ident))
            conn.execute(sql.SQL("DROP OWNED BY {}").format(ident))
    with _connect(dbs[0]) as conn:
        conn.execute(sql.SQL("DROP ROLE {}").format(ident))
    done.append(f"recreated user {role} to remove the master user's membership in it")


def _repair_master(conn, dbs: list[str], done: list) -> None:
    """The master user must never inherit rds_iam: RDS then refuses its password (this function and LiteLLM
    sign in with it). The old bootstrap caused that with GRANT agent_app TO CURRENT_USER. The ADMIN-only
    grant PostgreSQL 16+ gives a role's creator (INHERIT FALSE) is harmless and stays."""
    from psycopg import errors, sql

    for role, grantor in conn.execute(_IAM_PATHS).fetchall():
        try:
            conn.execute(sql.SQL("REVOKE {} FROM CURRENT_USER GRANTED BY {}").format(
                sql.Identifier(role), sql.Identifier(grantor)))
        except (errors.InsufficientPrivilege, errors.UndefinedObject) as e:
            log.warning("cannot revoke %s (granted by %s) from the master user: %s", role, grantor, e)
        still = any(r == role for r, _ in conn.execute(_IAM_PATHS).fetchall())
        if not still:
            done.append(f"removed master membership in {role} granted by {grantor} (restores password login)")
        elif role in USERS:
            _rebuild_role(role, dbs, done)
    left = conn.execute(_IAM_PATHS).fetchall()
    if left:
        raise RuntimeError(f"master user still inherits rds_iam via {left}; memberships: {_memberships(conn)}")


def bootstrap(dimensions: int, rag_db: str = "rag", agent_db: str = "agent") -> dict:
    from psycopg import sql

    done = []
    with _connect(os.environ.get("DATABASE_ADMIN_DB", "postgres")) as conn:
        me = conn.execute("SELECT current_user").fetchone()[0]
        before = _memberships(conn)
        for db in (rag_db, agent_db):
            if not conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (db,)).fetchone():
                conn.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(db)))
                done.append(f"created database {db}")
        # An earlier version handed the agent database to agent_app (via a membership that broke password
        # login). Take it back first, while that membership may still exist, then remove the membership.
        owner = conn.execute("SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = %s", (agent_db,)).fetchone()[0]
        if owner != me:
            conn.execute(sql.SQL("ALTER DATABASE {} OWNER TO CURRENT_USER").format(sql.Identifier(agent_db)))
            done.append(f"database {agent_db} owner {owner} -> {me}")
        if MASTER_IAM_AUTH:
            # LiteLLM signs in as the master user with IAM tokens (gateway/db_auth.py): keep it in rds_iam.
            if not conn.execute(
                    "SELECT EXISTS (SELECT 1 FROM pg_auth_members WHERE member = current_user::regrole "
                    "AND roleid = 'rds_iam'::regrole AND inherit_option)").fetchone()[0]:
                conn.execute("GRANT rds_iam TO CURRENT_USER")
                done.append(f"granted rds_iam to {me} (IAM token sign-in)")
        else:
            _repair_master(conn, [os.environ.get("DATABASE_ADMIN_DB", "postgres"), rag_db, agent_db], done)
        for user in USERS:
            if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (user,)).fetchone():
                conn.execute(sql.SQL("CREATE ROLE {} LOGIN").format(sql.Identifier(user)))
                done.append(f"created user {user}")
            if conn.execute("SELECT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'rds_iam')").fetchone()[0]:
                conn.execute(sql.SQL("GRANT rds_iam TO {}").format(sql.Identifier(user)))
        for db in (rag_db, agent_db):
            conn.execute(sql.SQL("REVOKE ALL ON DATABASE {} FROM PUBLIC").format(sql.Identifier(db)))
        conn.execute(sql.SQL("GRANT CONNECT ON DATABASE {} TO rag_reader, rag_writer").format(sql.Identifier(rag_db)))
        conn.execute(sql.SQL("GRANT CONNECT, TEMPORARY ON DATABASE {} TO agent_app").format(sql.Identifier(agent_db)))
        after = _memberships(conn)

    with _connect(rag_db) as conn:
        for stmt in schema_sql(dimensions):
            conn.execute(stmt)
        conn.execute("GRANT USAGE ON SCHEMA public TO rag_reader, rag_writer")
        conn.execute("GRANT SELECT ON doc_chunks TO rag_reader")
        conn.execute("GRANT SELECT, INSERT, DELETE ON doc_chunks TO rag_writer")
        conn.execute("GRANT USAGE, SELECT ON SEQUENCE doc_chunks_id_seq TO rag_writer")
        done.append("rag schema + grants")

    with _connect(agent_db) as conn:
        # agent_app creates (and so owns) the LangGraph checkpoint tables itself; tables left by the Phase 4
        # agent (owned by the master user) are shared with it.
        conn.execute("GRANT USAGE, CREATE ON SCHEMA public TO agent_app")
        mine = [t for (t,) in conn.execute(
            "SELECT tablename FROM pg_tables WHERE schemaname = 'public' AND tableowner = current_user").fetchall()]
        for table in mine:
            conn.execute(sql.SQL("GRANT ALL ON TABLE public.{} TO agent_app").format(sql.Identifier(table)))
        for (seq,) in conn.execute(
                "SELECT sequencename FROM pg_sequences WHERE schemaname = 'public' AND sequenceowner = current_user").fetchall():
            conn.execute(sql.SQL("GRANT ALL ON SEQUENCE public.{} TO agent_app").format(sql.Identifier(seq)))
        if mine:
            done.append(f"agent_app granted access to {len(mine)} existing checkpoint table(s)")

    return {"ok": True, "changes": done, "master_memberships_before": before, "master_memberships_after": after}


def lambda_handler(event=None, context=None):
    result = bootstrap(int(os.environ.get("EMBEDDING_DIMENSIONS", "1024")),
                       os.environ.get("RAG_DB_NAME", "rag"), os.environ.get("CHECKPOINT_DB_NAME", "agent"))
    log.info(json.dumps(result))
    return result
