"""Sync tenants/tenants.yaml to LiteLLM teams and virtual keys (idempotent).

Runs inside a gateway task (the ALB is internal), where LITELLM_MASTER_KEY and TENANT_SECRET_PREFIX are set:

    python3 /app/tenants/provision_tenants.py                # apply
    python3 /app/tenants/provision_tenants.py --dry-run      # show what would change
    python3 /app/tenants/provision_tenants.py --report       # spend vs budget per tenant and key

Creates missing teams/keys and updates limits on existing ones. Never deletes: keys that exist in LiteLLM but not
in the file are reported as unmanaged. A new key's secret value is shown by LiteLLM only once, so it is written to
Secrets Manager (<prefix><tenant>/<alias>) immediately; with no prefix configured it is printed instead.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Callable

import yaml

TENANT_ID = re.compile(r"^[a-z0-9][a-z0-9-]{1,30}$")
LIMIT_FIELDS = ("max_budget", "budget_duration", "rpm_limit", "tpm_limit", "models")
ALLOWED_CACHE_CONTROLS = ["use-cache", "no-cache", "no-store", "ttl", "s-maxage"]  # never "namespace"


class ConfigError(ValueError):
    pass


def load_tenants(path: str) -> list[dict]:
    """Read and validate the file; apply defaults. Returns tenants with fully resolved keys."""
    with open(path) as f:
        doc = yaml.safe_load(f) or {}
    defaults = doc.get("defaults", {})
    tenants = doc.get("tenants") or []
    seen_ids, seen_aliases = set(), set()
    resolved = []
    for t in tenants:
        tid = t.get("id", "")
        if not TENANT_ID.match(tid):
            raise ConfigError(f"tenant id {tid!r}: use 2-31 chars of a-z, 0-9 and -")
        if tid in seen_ids:
            raise ConfigError(f"duplicate tenant id {tid}")
        seen_ids.add(tid)
        team = {k: t.get(k, defaults.get(k)) for k in LIMIT_FIELDS}
        if team["max_budget"] is None:
            raise ConfigError(f"{tid}: max_budget is required (no unlimited tenants)")
        keys = []
        for k in t.get("keys") or []:
            alias = k.get("alias", "")
            if not alias.startswith(f"{tid}-"):
                raise ConfigError(f"{tid}: key alias {alias!r} must start with '{tid}-'")
            if alias in seen_aliases:
                raise ConfigError(f"duplicate key alias {alias}")
            seen_aliases.add(alias)
            key = {f: k.get(f, team[f] if f in ("budget_duration", "models") else None) for f in LIMIT_FIELDS}
            if key["max_budget"] is not None and key["max_budget"] > team["max_budget"]:
                raise ConfigError(f"{alias}: key max_budget exceeds the tenant's max_budget")
            if not set(key["models"]) <= set(team["models"]):
                raise ConfigError(f"{alias}: models {key['models']} not all allowed for tenant {tid}")
            keys.append({"alias": alias, **key})
        resolved.append({"id": tid, "name": t.get("name", tid), "team": team, "keys": keys})
    return resolved


class LiteLLM:
    def __init__(self, base_url: str, master_key: str, timeout: int = 30):
        self.base = base_url.rstrip("/")
        self.key = master_key
        self.timeout = timeout

    def _call(self, method: str, path: str, body: dict | None = None, query: dict | None = None):
        url = self.base + path + ("?" + urllib.parse.urlencode(query) if query else "")
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(url, data=data, method=method, headers={
            "Authorization": f"Bearer {self.key}", "Content-Type": "application/json"})
        with urllib.request.urlopen(req, timeout=self.timeout) as resp:
            return json.load(resp)

    def wait_until_ready(self, timeout: float = 300, interval: float = 5, sleep=time.sleep) -> None:
        """Wait for the proxy to accept requests. On a fresh database LiteLLM runs its migrations before it opens
        the port, and ECS can report the service stable before that, so the first calls would be refused."""
        deadline = time.monotonic() + timeout
        while True:
            try:
                with urllib.request.urlopen(self.base + "/health/liveliness", timeout=5) as resp:
                    if resp.status == 200:
                        return
            except (urllib.error.URLError, ConnectionError, TimeoutError):
                pass
            if time.monotonic() >= deadline:
                raise TimeoutError(f"LiteLLM at {self.base} not ready after {timeout:.0f}s")
            print(f"waiting for LiteLLM at {self.base} ...", file=sys.stderr, flush=True)
            sleep(interval)

    def get_team(self, team_id: str) -> dict | None:
        try:
            return self._call("GET", "/team/info", query={"team_id": team_id})
        except urllib.error.HTTPError as err:
            if err.code in (400, 404):
                return None
            raise

    def create_team(self, body: dict):
        return self._call("POST", "/team/new", body)

    def update_team(self, body: dict):
        return self._call("POST", "/team/update", body)

    def list_keys(self, team_id: str) -> list[dict]:
        keys, page = [], 1
        while True:
            out = self._call("GET", "/key/list", query={
                "team_id": team_id, "return_full_object": "true", "page": page, "size": 100})
            keys += [k for k in out.get("keys", []) if isinstance(k, dict)]
            if page >= (out.get("total_pages") or 1):
                return keys
            page += 1

    def generate_key(self, body: dict) -> str:
        return self._call("POST", "/key/generate", body)["key"]

    def update_key(self, body: dict):
        return self._call("POST", "/key/update", body)


def secrets_manager_store(prefix: str) -> Callable[[str, str, dict], str]:
    import boto3  # in the LiteLLM image (needed for Bedrock)

    client = boto3.client("secretsmanager")
    kms_key = os.environ.get("TENANT_SECRET_KMS_KEY")  # Phase 5: platform customer-managed key

    def store(tenant: str, alias: str, payload: dict) -> str:
        name = f"{prefix}{tenant}/{alias}"
        value = json.dumps(payload)
        try:
            client.create_secret(Name=name, SecretString=value, **({"KmsKeyId": kms_key} if kms_key else {}),
                                 Description=f"LiteLLM virtual key {alias} for tenant {tenant}")
        except client.exceptions.ResourceExistsException:
            client.put_secret_value(SecretId=name, SecretString=value)
        return name

    return store


def print_store(tenant: str, alias: str, payload: dict) -> str:
    print(f"    !! store this now, it can't be shown again: {alias} = {payload['key']}")
    return "(printed)"


def _limits(d: dict) -> dict:
    return {k: v for k, v in d.items() if k in LIMIT_FIELDS and v is not None}


def sync(api: LiteLLM, tenants: list[dict], store: Callable[[str, str, dict], str], dry_run: bool = False) -> dict:
    stats = {"teams_created": 0, "teams_updated": 0, "keys_created": 0, "keys_updated": 0, "unmanaged_keys": []}
    for t in tenants:
        tid = t["id"]
        team_body = {"team_id": tid, "team_alias": t["name"], **_limits(t["team"]),
                     "metadata": {"tenant": tid, "managed_by": "tenants.yaml"}}
        exists = api.get_team(tid) is not None
        print(f"{'update' if exists else 'create'} team {tid}: {_limits(t['team'])}")
        if not dry_run:
            (api.update_team if exists else api.create_team)(team_body)
        stats["teams_updated" if exists else "teams_created"] += 1

        current = {k.get("key_alias"): k for k in (api.list_keys(tid) if exists else [])}
        for k in t["keys"]:
            body = {"team_id": tid, "key_alias": k["alias"], **_limits(k),
                    "metadata": {"tenant": tid, "managed_by": "tenants.yaml"},
                    "allowed_cache_controls": ALLOWED_CACHE_CONTROLS}
            if k["alias"] in current:
                print(f"  update key {k['alias']}: {_limits(k)}")
                if not dry_run:
                    api.update_key({"key": current[k["alias"]]["token"], **body})
                stats["keys_updated"] += 1
            else:
                print(f"  create key {k['alias']}: {_limits(k)}")
                if not dry_run:
                    secret = api.generate_key(body)
                    where = store(tid, k["alias"], {"key": secret, "alias": k["alias"], "tenant": tid})
                    print(f"    stored in {where}")
                stats["keys_created"] += 1
        wanted = {k["alias"] for k in t["keys"]}
        for alias in sorted(a for a in current if a not in wanted):
            print(f"  unmanaged key {alias} (not in tenants.yaml; block or delete it in LiteLLM if unused)")
            stats["unmanaged_keys"].append(alias)
    return stats


def report(api: LiteLLM, tenants: list[dict]) -> None:
    print(f"{'tenant / key':<28}{'spend $':>10}{'budget $':>10}{'used':>7}  resets")
    for t in tenants:
        info = api.get_team(t["id"]) or {}
        team = info.get("team_info", info)
        _row(t["id"], team.get("spend"), team.get("max_budget"), team.get("budget_reset_at"))
        for k in api.list_keys(t["id"]):
            _row("  " + str(k.get("key_alias")), k.get("spend"), k.get("max_budget"), k.get("budget_reset_at"))


def _row(name, spend, budget, reset):
    spend = float(spend or 0)
    used = f"{spend / budget:.0%}" if budget else "-"
    print(f"{name:<28}{spend:>10.4f}{(budget if budget is not None else '-'):>10}{used:>7}  {reset or '-'}")


def main(argv: list[str] | None = None) -> int:
    here = os.path.dirname(os.path.abspath(__file__))
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--file", default=os.path.join(here, "tenants.yaml"))
    p.add_argument("--url", default=os.environ.get("LITELLM_URL", "http://127.0.0.1:4000"))
    p.add_argument("--dry-run", action="store_true")
    p.add_argument("--report", action="store_true", help="print spend vs budget and exit")
    p.add_argument("--wait", type=float, default=300, help="seconds to wait for LiteLLM to accept requests (0 = no wait)")
    args = p.parse_args(argv)

    master_key = os.environ.get("LITELLM_MASTER_KEY")
    if not master_key:
        print("LITELLM_MASTER_KEY is not set", file=sys.stderr)
        return 2
    try:
        tenants = load_tenants(args.file)
    except ConfigError as err:
        print(f"invalid {args.file}: {err}", file=sys.stderr)
        return 2

    api = LiteLLM(args.url, master_key)
    try:
        if args.wait > 0:
            api.wait_until_ready(args.wait)
        if args.report:
            report(api, tenants)
            return 0
        prefix = os.environ.get("TENANT_SECRET_PREFIX")
        store = secrets_manager_store(prefix) if prefix and not args.dry_run else print_store
        stats = sync(api, tenants, store, dry_run=args.dry_run)
    except urllib.error.HTTPError as err:
        print(f"LiteLLM API error {err.code}: {err.read().decode()[:500]}", file=sys.stderr)
        return 1
    except TimeoutError as err:
        print(f"{err}: check the gateway logs (make gateway-logs)", file=sys.stderr)
        return 1
    print(json.dumps({k: v for k, v in stats.items()}, indent=None))
    return 0


if __name__ == "__main__":
    sys.exit(main())
