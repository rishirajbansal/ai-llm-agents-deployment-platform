#!/usr/bin/env python3
"""Phase 4 behaviour test for the support agent, against a live deployment.

  Fargate:   run inside the agent task (ECS Exec):      python3 /app/phase4_test.py
  AgentCore: run anywhere with AWS credentials + boto3: python3 phase4_test.py --agentcore-arn <runtime ARN>

Checks: health, RAG answer from the knowledge base, customer/order lookups, the human approval gate
(approve -> ticket created exactly once; reject -> nothing created). Prints "N passed, M failed".
LLM output varies, so checks look at which tools ran and at tool results, not at exact wording.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
import urllib.error
import urllib.request
import uuid

RESULTS = {"passed": 0, "failed": 0}


def check(name, ok, detail=""):
    RESULTS["passed" if ok else "failed"] += 1
    print(f"  [{'PASS' if ok else 'FAIL'}] {name}" + (f" -- {detail}" if detail and not ok else ""))
    return ok


class HttpAgent:
    def __init__(self, url):
        self.url = url.rstrip("/")

    def get(self, path):
        try:
            with urllib.request.urlopen(self.url + path, timeout=120) as r:
                return r.status, json.loads(r.read() or b"{}")
        except urllib.error.HTTPError as e:
            return e.code, {"detail": e.read().decode(errors="replace")}
        except OSError as e:
            return 0, {"detail": f"cannot reach {self.url}: {e}"}

    def invoke(self, payload, session):
        req = urllib.request.Request(self.url + "/invocations", data=json.dumps({**payload, "thread_id": session}).encode(),
                                     headers={"Content-Type": "application/json"}, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, {"detail": e.read().decode(errors="replace")}


class AgentCoreAgent:
    """Calls the same /invocations contract through the AgentCore data plane (IAM-signed by boto3)."""

    def __init__(self, arn, region):
        import boto3

        self.arn = arn
        self.client = boto3.client("bedrock-agentcore", region_name=region)

    def get(self, path):
        if path == "/diagnostics":  # AgentCore only routes /invocations
            return self.invoke({"action": "diagnostics"}, session_id())
        return 200, {"status": "ready", "note": "AgentCore manages /ping itself"}

    def invoke(self, payload, session):
        try:
            resp = self.client.invoke_agent_runtime(agentRuntimeArn=self.arn, runtimeSessionId=session,
                                                    payload=json.dumps(payload).encode(), contentType="application/json", accept="application/json")
        except Exception as e:  # a 4xx from the app comes back as a ClientError from the data plane
            status = getattr(e, "response", {}).get("ResponseMetadata", {}).get("HTTPStatusCode", 500)
            return status, {"detail": str(e)}
        return resp.get("statusCode", 200), json.loads(resp["response"].read())


def session_id():
    return f"phase4-{uuid.uuid4()}"  # AgentCore requires >= 33 characters


def run(agent):
    print("== 0. Dependencies from inside the agent (short timeouts)")
    status, diag = agent.get("/diagnostics")
    for c in diag.get("checks", []):
        print(f"     {'ok ' if c['ok'] else 'ERR'} {c['check']:<22} {c['seconds']:>5}s  {c.get('detail') or c.get('error')}")
    check("all dependencies reachable", status == 200 and diag.get("all_ok") is True, str(diag)[:400])

    print("== 1. Readiness")
    status, body = agent.get("/ready")
    if not check("agent initialises (gateway key, databases, tool backend)", status == 200, str(body)):
        return
    print(f"     {body}")

    print("== 2. RAG: answer from the knowledge base")
    s = session_id()
    t = time.monotonic()
    status, out = agent.invoke({"prompt": "According to our docs, how many days does a customer have to return a product for a refund? Search the knowledge base."}, s)
    check("HTTP 200", status == 200, str(out)[:300])
    check("search_docs was used", "search_docs" in out.get("tools_used", []), str(out.get("tools_used")))
    docs = [r for r in out.get("tool_results", []) if r["tool"] == "search_docs"]
    check("search_docs returned passages (ingestion ran)", any('"results": [{' in r["content"] for r in docs),
          "empty: run make kb-upload and check the ingestion Lambda logs")
    check("answer mentions 30 days", "30" in (out.get("answer") or ""), (out.get("answer") or "")[:200])
    print(f"     {time.monotonic() - t:.1f}s: {(out.get('answer') or '')[:160]!r}")

    print("== 3. Tools: customer and orders")
    status, out = agent.invoke({"prompt": "Look up customer C0001 and list their orders with status."}, session_id())
    used = out.get("tools_used", [])
    check("get_customer and get_orders were used", {"get_customer", "get_orders"} <= set(used), str(used))
    check("tool results contain C0001", any("C0001" in r["content"] for r in out.get("tool_results", [])), str(out)[:300])

    print("== 4. Human approval: approve")
    s = session_id()
    prompt = ("Customer C0002's router keeps disconnecting every hour since the last firmware update. "
              "Draft a support ticket for them with draft_ticket.")
    status, out = agent.invoke({"prompt": prompt}, s)
    ok = check("run pauses with status awaiting_approval", out.get("status") == "awaiting_approval", str(out)[:300])
    if ok:
        draft = out["approval"]["draft"]
        check("draft is for C0002", draft.get("customer_id") == "C0002", str(draft))
        status, again = agent.invoke({"prompt": "something else"}, s)
        check("new prompt is refused while approval is pending (4xx)", 400 <= status < 500, f"HTTP {status}")
        status, out = agent.invoke({"resume": {"approved": True, "reviewer": "phase4-test", "edits": {"priority": "high"}}}, s)
        created = [json.loads(r["content"]) for r in out.get("tool_results", []) if r["tool"] == "draft_ticket"]
        check("approval completes the run", out.get("status") == "completed", str(out)[:300])
        check("ticket created with the edited priority",
              bool(created) and created[0].get("status") == "created" and created[0]["ticket"]["priority"] == "high", str(created)[:300])
        status, again = agent.invoke({"resume": {"approved": True}}, s)
        check("a second resume is refused (4xx): no duplicate ticket", 400 <= status < 500, f"HTTP {status}")

    print("== 5. Human approval: reject")
    s = session_id()
    status, out = agent.invoke({"prompt": "Customer C0003 wants a refund for a damaged camera. Draft a ticket with draft_ticket."}, s)
    if check("run pauses for approval", out.get("status") == "awaiting_approval", str(out)[:300]):
        status, out = agent.invoke({"resume": {"approved": False, "reason": "phase4 test rejection"}}, s)
        results = [json.loads(r["content"]) for r in out.get("tool_results", []) if r["tool"] == "draft_ticket"]
        check("rejected draft is not created", bool(results) and results[0].get("status") == "rejected_by_human", str(results)[:300])


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--url", default="http://127.0.0.1:8080")
    p.add_argument("--agentcore-arn")
    p.add_argument("--region", default="us-east-1")
    args = p.parse_args()
    agent = AgentCoreAgent(args.agentcore_arn, args.region) if args.agentcore_arn else HttpAgent(args.url)
    print(f"target: {args.agentcore_arn or args.url}")
    run(agent)
    print(f"\n{RESULTS['passed']} passed, {RESULTS['failed']} failed")
    sys.exit(1 if RESULTS["failed"] else 0)


if __name__ == "__main__":
    main()
