"""db_auth.py: which sign-in LiteLLM gets, for every state the database can be in."""

import pytest

import db_auth  # gateway/ is on sys.path (conftest.py)

PAM = Exception('FATAL: PAM authentication failed for user "litellm"')
BAD_PW = Exception('FATAL: password authentication failed for user "litellm"')
DOWN = Exception("connection timeout expired")


class FakeDb:
    """in_rds_iam: whether the master user is in rds_iam (password refused, token accepted)."""

    def __init__(self, in_rds_iam=False, password="pw", reachable_after=0, can_grant=True, token_ok=True):
        self.in_rds_iam, self.password, self.can_grant, self.token_ok = in_rds_iam, password, can_grant, token_ok
        self.calls, self.down_for = [], reachable_after

    def _up(self):
        if self.down_for > 0:
            self.down_for -= 1
            raise DOWN

    def try_iam(self):
        self.calls.append("iam")
        self._up()
        if not (self.in_rds_iam and self.token_ok):
            raise BAD_PW  # a token sent as a password to a user outside rds_iam

    def try_password_and_grant(self):
        self.calls.append("password")
        self._up()
        if self.in_rds_iam:
            raise PAM
        if self.can_grant:
            self.in_rds_iam = True
        return self.can_grant


def test_fresh_database_converges_on_iam():
    db = FakeDb(in_rds_iam=False)
    mode, _ = db_auth.decide(db, sleep=lambda s: None)
    assert mode == "iam" and db.in_rds_iam and db.calls == ["iam", "password", "iam"]


def test_database_already_on_iam():
    db = FakeDb(in_rds_iam=True)
    assert db_auth.decide(db, sleep=lambda s: None)[0] == "iam"
    assert db.calls == ["iam"]


def test_grant_not_allowed_stays_on_password():
    assert db_auth.decide(FakeDb(can_grant=False), sleep=lambda s: None)[0] == "password"


def test_token_refused_after_grant_stays_on_password():
    # e.g. the task role lacks rds-db:connect: the password worked a moment ago, the token doesn't
    db = FakeDb(token_ok=False)
    mode, reason = db_auth.decide(db, sleep=lambda s: None)
    assert mode == "password" and "refused" in reason


def test_waits_for_the_database():
    db = FakeDb(in_rds_iam=True, reachable_after=3)
    sleeps = []
    assert db_auth.decide(db, sleep=sleeps.append)[0] == "iam"
    assert sleeps == [2.0, 4.0]  # iam+password failed twice (4 calls down), then the token worked


def test_gives_up_when_unreachable():
    with pytest.raises(SystemExit, match="not reachable"):
        db_auth.decide(FakeDb(reachable_after=10**6), wait_seconds=0, sleep=lambda s: None)


def test_both_refused_fails_fast():
    db = FakeDb(in_rds_iam=True, token_ok=False)  # password: PAM, token: refused
    with pytest.raises(SystemExit, match="refused both"):
        db_auth.decide(db, sleep=lambda s: None)


def test_no_password_and_token_refused():
    with pytest.raises(SystemExit, match="no DATABASE_PASSWORD"):
        db_auth.decide(FakeDb(password=None), sleep=lambda s: None)


def test_child_env():
    env = {"DATABASE_PASSWORD": "x", "IAM_TOKEN_DB_AUTH": "True", "A": "1"}
    iam = db_auth.child_env(env, "iam")
    assert iam["IAM_TOKEN_DB_AUTH"] == "True" and "DATABASE_PASSWORD" not in iam
    pw = db_auth.child_env(env, "password")
    assert pw["DATABASE_PASSWORD"] == "x" and "IAM_TOKEN_DB_AUTH" not in pw


def test_auth_error_detection():
    assert db_auth.is_auth_error(PAM) and db_auth.is_auth_error(BAD_PW) and not db_auth.is_auth_error(DOWN)


def test_start_command():
    args = ["--port", "4000"]
    assert db_auth.start_command({"LITELLM_ENTRYPOINT": "x"}, args) == ["x", *args]
    script = "/app/docker/prod_entrypoint.sh"
    assert db_auth.start_command({}, args, exists=lambda p: p == script, executable=lambda p, m: True) == [script, *args]
    assert db_auth.start_command({}, args, exists=lambda p: p == script, executable=lambda p, m: False) == ["sh", script, *args]
    assert db_auth.start_command({}, args, exists=lambda p: False) == ["litellm", *args]


def test_one_off_command_bypasses_the_proxy(monkeypatch):
    seen = {}
    monkeypatch.setattr(db_auth.os, "execvp", lambda f, a: seen.update(f=f, a=a))
    monkeypatch.setattr(db_auth.os, "execvpe", lambda *a: seen.update(proxy=True))
    db_auth.main(["python3", "/app/tenants/provision_tenants.py"])
    assert seen["f"] == "python3" and "proxy" not in seen
