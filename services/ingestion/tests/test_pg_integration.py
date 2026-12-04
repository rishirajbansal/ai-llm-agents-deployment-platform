"""Optional: runs only where the `pgserver` package (embedded Postgres + pgvector) is installed.
Checks the bootstrap grants for real: reader can't write, writer can't run DDL, agent_app can use its database,
and a master user left inheriting rds_iam by the old bootstrap is repaired."""

import tempfile

import pytest

pgserver = pytest.importorskip("pgserver")
psycopg = pytest.importorskip("psycopg")


@pytest.fixture(scope="module")
def server():
    srv = pgserver.get_server(tempfile.mkdtemp(), cleanup_mode="stop")
    host = srv.get_uri().split("host=")[1]
    with psycopg.connect(host=host, user="postgres", dbname="postgres", autocommit=True) as c:
        c.execute("DO $$ BEGIN CREATE ROLE rds_iam; EXCEPTION WHEN duplicate_object THEN NULL; END $$")
        c.execute("CREATE DATABASE agent")
    with psycopg.connect(host=host, user="postgres", dbname="agent", autocommit=True) as c:
        c.execute("CREATE TABLE checkpoints (id int)")  # left over from Phase 4, owned by the master user
    yield host


def as_user(host, user, db):
    return psycopg.connect(host=host, user=user, dbname=db, autocommit=True)


def test_bootstrap_grants(server, monkeypatch):
    monkeypatch.setenv("DATABASE_HOST", server)
    monkeypatch.setenv("DATABASE_USER", "postgres")
    monkeypatch.setenv("DATABASE_PASSWORD", "unused")
    monkeypatch.setenv("DATABASE_SSLMODE", "disable")
    import bootstrap

    first = bootstrap.bootstrap(dimensions=3)
    assert "created database rag" in first["changes"] and "created user rag_reader" in first["changes"]
    assert any("1 existing checkpoint table" in c for c in first["changes"])
    assert bootstrap.bootstrap(dimensions=3)["ok"]  # idempotent

    with as_user(server, "rag_writer", "rag") as w:
        w.execute("INSERT INTO doc_chunks (source, chunk_index, content, embedding) VALUES ('s3://b/a', 0, 'x', '[1,0,0]')")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            w.execute("CREATE TABLE evil (id int)")
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            w.execute("DROP TABLE doc_chunks")
    with as_user(server, "rag_reader", "rag") as r:
        assert r.execute("SELECT count(*) FROM doc_chunks").fetchone()[0] == 1
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            r.execute("DELETE FROM doc_chunks")
    with pytest.raises(psycopg.OperationalError):  # PUBLIC CONNECT revoked: the agent can't read the RAG db
        as_user(server, "agent_app", "rag")
    with as_user(server, "agent_app", "agent") as a:
        a.execute("CREATE TABLE IF NOT EXISTS checkpoint_writes (id int)")
        a.execute("INSERT INTO checkpoints VALUES (1)")
    with pytest.raises(psycopg.OperationalError):
        as_user(server, "rag_reader", "agent")


def test_bootstrap_repairs_master_membership(server, monkeypatch):
    """The old bootstrap made the master user a member of agent_app (so of rds_iam) and gave agent_app the database."""
    with psycopg.connect(host=server, user="postgres", dbname="postgres", autocommit=True) as c:
        c.execute("DO $$ BEGIN CREATE ROLE master LOGIN CREATEDB CREATEROLE; EXCEPTION WHEN duplicate_object THEN NULL; END $$")
        # what RDS gives the master user: ADMIN on the roles it created, no inheritance
        c.execute("GRANT rds_iam, agent_app, rag_reader, rag_writer TO master WITH ADMIN TRUE, INHERIT FALSE, SET FALSE")
        c.execute("GRANT CREATE ON DATABASE postgres TO master")
        c.execute("ALTER DATABASE rag OWNER TO master")
        c.execute("ALTER DATABASE agent OWNER TO agent_app")
    with psycopg.connect(host=server, user="master", dbname="postgres", autocommit=True) as c:
        c.execute("GRANT agent_app TO CURRENT_USER")  # the old bootstrap's grant: master now inherits rds_iam
    with psycopg.connect(host=server, user="postgres", dbname="rag", autocommit=True) as c:
        c.execute("ALTER TABLE doc_chunks OWNER TO master")
    with psycopg.connect(host=server, user="postgres", dbname="agent", autocommit=True) as c:
        c.execute("ALTER SCHEMA public OWNER TO master")
    monkeypatch.setenv("DATABASE_HOST", server)
    monkeypatch.setenv("DATABASE_USER", "master")
    monkeypatch.setenv("DATABASE_PASSWORD", "unused")
    monkeypatch.setenv("DATABASE_SSLMODE", "disable")
    import bootstrap

    changes = bootstrap.bootstrap(dimensions=3)["changes"]
    assert "database agent owner agent_app -> master" in changes
    assert "removed master membership in agent_app granted by master (restores password login)" in changes
    with psycopg.connect(host=server, user="master", dbname="postgres") as c:
        assert not c.execute("SELECT count(*) FROM pg_auth_members WHERE member = 'master'::regrole AND inherit_option").fetchone()[0]
    with as_user(server, "agent_app", "agent") as a:
        a.execute("INSERT INTO checkpoints VALUES (2)")


def test_bootstrap_recreates_user_it_cannot_revoke(server, monkeypatch):
    """A membership granted by someone else (here the superuser) can't be revoked: the user is recreated."""
    with psycopg.connect(host=server, user="postgres", dbname="postgres", autocommit=True) as c:
        c.execute("GRANT agent_app TO master WITH INHERIT TRUE GRANTED BY postgres")
    with psycopg.connect(host=server, user="postgres", dbname="agent", autocommit=True) as c:
        # on RDS every grant comes from the master user; drop the ones the first test made as superuser
        c.execute("REVOKE ALL ON SCHEMA public FROM agent_app")
        c.execute("REVOKE ALL ON ALL TABLES IN SCHEMA public FROM agent_app")
        c.execute("CREATE TABLE IF NOT EXISTS checkpoint_blobs (id int)")
        c.execute("ALTER TABLE checkpoint_blobs OWNER TO agent_app")
    monkeypatch.setenv("DATABASE_HOST", server)
    monkeypatch.setenv("DATABASE_USER", "master")
    monkeypatch.setenv("DATABASE_PASSWORD", "unused")
    monkeypatch.setenv("DATABASE_SSLMODE", "disable")
    import bootstrap

    result = bootstrap.bootstrap(dimensions=3)
    assert "recreated user agent_app to remove the master user's membership in it" in result["changes"]
    assert "created user agent_app" in result["changes"]
    assert not any("agent_app" in m and "inherit=True" in m for m in result["master_memberships_after"])
    with as_user(server, "agent_app", "agent") as a:  # its old table is usable again
        a.execute("INSERT INTO checkpoint_blobs VALUES (1)")


def test_bootstrap_keeps_master_in_rds_iam_when_litellm_uses_iam_tokens(server, monkeypatch):
    monkeypatch.setenv("DATABASE_HOST", server)
    monkeypatch.setenv("DATABASE_USER", "master")
    monkeypatch.setenv("DATABASE_PASSWORD", "unused")
    monkeypatch.setenv("DATABASE_SSLMODE", "disable")
    import bootstrap

    monkeypatch.setattr(bootstrap, "MASTER_IAM_AUTH", True)
    assert "granted rds_iam to master (IAM token sign-in)" in bootstrap.bootstrap(dimensions=3)["changes"]
    again = bootstrap.bootstrap(dimensions=3)  # idempotent, and nothing is revoked
    assert not any("rds_iam" in c or "removed" in c or "recreated" in c for c in again["changes"])
    assert any(m.startswith("rds_iam ") and "inherit=True" in m for m in again["master_memberships_after"])


def test_ingestion_store_runs_as_rag_writer_without_ddl(server, monkeypatch):
    monkeypatch.setenv("DATABASE_HOST", server)
    monkeypatch.setenv("DATABASE_USER", "rag_writer")
    monkeypatch.setenv("DATABASE_SSLMODE", "disable")
    monkeypatch.setenv("DATABASE_IAM_AUTH", "true")
    from ingestion import store

    monkeypatch.setattr(store, "_password", lambda: "token-not-checked-locally")
    s = store.PgVectorStore(dimensions=3)
    assert s.replace_document("s3://b/new.md", "e1", ["one", "two"], [[1, 0, 0], [0, 1, 0]], {}) == 2
    assert s.current_etag("s3://b/new.md") == "e1"
    assert s.delete_document("s3://b/new.md") == 2
