"""Seeder Lambda: writes the synthetic customers and orders (mock_tools/data.py) into DynamoDB.

Invoked once by Terraform (aws_lambda_invocation) and again whenever the data changes. Idempotent: items are
overwritten with the same values. Its role may only BatchWriteItem on these two tables.
"""

from __future__ import annotations

import json
import os
from decimal import Decimal

from mock_tools.data import CUSTOMERS, ORDERS


def _ddb(obj):
    return json.loads(json.dumps(obj), parse_float=Decimal)  # DynamoDB wants Decimal, not float


def lambda_handler(event=None, context=None):
    import boto3

    ddb = boto3.resource("dynamodb")
    counts = {}
    for env, items in (("CUSTOMERS_TABLE", CUSTOMERS.values()), ("ORDERS_TABLE", ORDERS.values())):
        table = ddb.Table(os.environ[env])
        with table.batch_writer() as batch:
            for item in items:
                batch.put_item(Item=_ddb(item))
        counts[table.name] = len(items)
    return {"seeded": counts}
