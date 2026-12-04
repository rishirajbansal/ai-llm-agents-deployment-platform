"""Synthetic customers, orders and tickets for the support agent.

Generated from a fixed seed, so every Lambda cold start (and every test run) sees the same data
without a database. Nothing here is real: names, e-mails and orders are invented.
"""

from __future__ import annotations

import random
from datetime import date, timedelta

SEED = 42
N_CUSTOMERS = 40

FIRST = ["Ava", "Liam", "Maya", "Noah", "Zara", "Omar", "Ivy", "Leo", "Nia", "Kai", "Aria", "Ezra", "Mila", "Ravi"]
LAST = ["Patel", "Garcia", "Nguyen", "Kim", "Okafor", "Silva", "Novak", "Haddad", "Larsen", "Moreau", "Tanaka"]
PLANS = ["free", "starter", "pro", "enterprise"]
PRODUCTS = [
    ("SKU-ROUTER-01", "Edge Router X1", 129.00),
    ("SKU-MESH-02", "Mesh Node (2-pack)", 199.00),
    ("SKU-CAM-03", "Indoor Camera", 59.00),
    ("SKU-HUB-04", "Smart Hub", 89.00),
    ("SKU-SUB-05", "Cloud Backup (12 months)", 48.00),
    ("SKU-CBL-06", "Cat6 Cable 5m", 12.50),
]
ORDER_STATUSES = ["delivered", "delivered", "delivered", "shipped", "processing", "returned", "cancelled"]
TICKET_SUBJECTS = [
    "Device keeps disconnecting",
    "Refund for returned item",
    "Cannot log in to the app",
    "Invoice shows the wrong plan",
    "Firmware update failed",
]

BASE_DAY = date(2026, 11, 1)


def _build():
    rng = random.Random(SEED)
    customers, orders, tickets = {}, {}, {}
    order_seq, ticket_seq = 1000, 500

    for i in range(1, N_CUSTOMERS + 1):
        cid = f"C{i:04d}"
        first, last = rng.choice(FIRST), rng.choice(LAST)
        customers[cid] = {
            "customer_id": cid,
            "name": f"{first} {last}",
            "email": f"{first.lower()}.{last.lower()}{i}@example.com",
            "plan": rng.choice(PLANS),
            "country": rng.choice(["US", "DE", "IN", "GB", "BR", "JP"]),
            "since": str(BASE_DAY - timedelta(days=rng.randint(30, 1500))),
        }

        for _ in range(rng.randint(1, 4)):
            order_seq += 1
            items = []
            for sku, name, price in rng.sample(PRODUCTS, rng.randint(1, 3)):
                qty = rng.randint(1, 2)
                items.append({"sku": sku, "name": name, "qty": qty, "unit_price": price})
            orders[f"O{order_seq}"] = {
                "order_id": f"O{order_seq}",
                "customer_id": cid,
                "status": rng.choice(ORDER_STATUSES),
                "ordered_on": str(BASE_DAY - timedelta(days=rng.randint(1, 120))),
                "items": items,
                "total": round(sum(it["qty"] * it["unit_price"] for it in items), 2),
            }

        if rng.random() < 0.4:
            ticket_seq += 1
            tickets[f"T{ticket_seq}"] = {
                "ticket_id": f"T{ticket_seq}",
                "customer_id": cid,
                "subject": rng.choice(TICKET_SUBJECTS),
                "status": rng.choice(["open", "pending", "closed"]),
                "priority": rng.choice(["low", "normal", "high"]),
                "created_on": str(BASE_DAY - timedelta(days=rng.randint(1, 60))),
            }

    return customers, orders, tickets


CUSTOMERS, ORDERS, TICKETS = _build()
