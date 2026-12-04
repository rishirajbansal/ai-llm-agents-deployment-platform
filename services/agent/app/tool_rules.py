"""Argument rules for the tools, checked in the agent before any tool call.

They mirror services/mock-tools/mock_tools/validation.py (the authoritative server-side check; a unit test
keeps the two in sync). Validating here too means a malformed or injected argument never leaves the agent,
and the model gets a precise error to correct.
"""

CUSTOMER_ID = r"^C\d{4}$"
ORDER_ID = r"^O\d{4,8}$"
EMAIL = r"^[A-Za-z0-9._%+-]{1,64}@[A-Za-z0-9.-]{1,190}\.[A-Za-z]{2,24}$"
ORDER_STATUSES = ("processing", "shipped", "delivered", "returned", "cancelled")
PRIORITIES = ("low", "normal", "high", "urgent")

QUERY_LEN = (3, 500)
K_RANGE = (1, 8)
SUBJECT_LEN = (3, 120)
BODY_LEN = (10, 2000)
