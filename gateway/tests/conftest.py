import sys
from pathlib import Path

GATEWAY = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(GATEWAY), str(GATEWAY / "tenants")]
