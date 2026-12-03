#!/usr/bin/env python3
"""Feeds the testnet demo oracles with real prices and the real New York session.

For every market in deployments/<chain>.json it reads the latest price (extended hours included) from Yahoo Finance's
public chart data, works out the US equity session from the New York clock, pushes both to the market's oracle in
the Chainlink Data Streams v11 shape (marketStatus + mid), then pokes the hook so the liquidity follows.

This stands in for a real Chainlink Data Streams feed on testnet. It does not mirror trading halts (no public source
publishes them); halts stay with the venue's halt relay.

    RELAYER_PRIVATE_KEY=... python3 script/relay.py              # push to Unichain Sepolia
    python3 script/relay.py --dry-run                            # print what would be pushed

Needs `cast` (Foundry) on PATH. The key must be the oracles' owner (the account that deployed them).
"""
import json
import os
import subprocess
import sys
import urllib.request
from datetime import datetime
from zoneinfo import ZoneInfo

RPC = os.environ.get("RPC_URL", "https://sepolia.unichain.org")
CHAIN = os.environ.get("CHAIN_ID", "1301")
NY = ZoneInfo("America/New_York")

# Data Streams v11 marketStatus values.
PRE, REGULAR, POST, OVERNIGHT, CLOSED = 1, 2, 3, 4, 5
# Quoted spread per session, in basis points: thinner sessions quote wider.
SPREAD = {PRE: 30, REGULAR: 10, POST: 30, OVERNIGHT: 60, CLOSED: 100}


def session(now: datetime) -> int:
    """The US equity session at `now` (New York time). Exchange holidays are not modelled."""
    t = now.astimezone(NY)
    minutes = t.hour * 60 + t.minute
    day = t.weekday()  # Monday 0 .. Sunday 6
    # Weekend: Friday 20:00 to Sunday 20:00.
    if (day == 4 and minutes >= 20 * 60) or day == 5 or (day == 6 and minutes < 20 * 60):
        return CLOSED
    if minutes >= 20 * 60 or minutes < 4 * 60:
        return OVERNIGHT
    if minutes < 9 * 60 + 30:
        return PRE
    if minutes < 16 * 60:
        return REGULAR
    return POST


def price(symbol: str) -> float:
    """Latest traded price including pre/post-market, from Yahoo Finance's public chart data."""
    url = f"https://query1.finance.yahoo.com/v8/finance/chart/{symbol}?interval=1m&range=1d&includePrePost=true"
    req = urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"})
    with urllib.request.urlopen(req, timeout=15) as r:
        data = json.load(r)["chart"]["result"][0]
    closes = [c for c in data["indicators"]["quote"][0]["close"] if c is not None]
    return closes[-1] if closes else data["meta"]["regularMarketPrice"]


def cast(*args: str) -> str:
    out = subprocess.run(["cast", *args], capture_output=True, text=True)
    if out.returncode != 0:
        raise RuntimeError(out.stderr.strip() or out.stdout.strip())
    return out.stdout.strip()


def main() -> int:
    dry = "--dry-run" in sys.argv
    key = os.environ.get("RELAYER_PRIVATE_KEY", "")
    if not dry and not key:
        print("RELAYER_PRIVATE_KEY is not set", file=sys.stderr)
        return 1
    here = os.path.dirname(os.path.abspath(__file__))
    with open(os.path.join(here, "..", "deployments", f"{CHAIN}.json")) as f:
        dep = json.load(f)
    status = session(datetime.now(NY))
    failures = 0
    for m in dep["markets"]:
        try:
            p = price(m["symbol"])
            mid = int(round(p * 100)) * 10**16  # 18 decimals, rounded to the cent
            print(f"{m['symbol']}: ${p:.2f} status {status}")
            if dry:
                continue
            common = ["--rpc-url", RPC, "--private-key", key]
            cast("send", m["oracle"], "push(uint32,uint256,uint256)", str(status), str(mid), str(SPREAD[status]), *common)
            cast("send", m["hook"], "poke()", *common)
        except Exception as e:  # one bad market must not stop the others
            failures += 1
            print(f"{m['symbol']}: failed: {e}", file=sys.stderr)
    return 1 if failures == len(dep["markets"]) else 0


if __name__ == "__main__":
    sys.exit(main())
