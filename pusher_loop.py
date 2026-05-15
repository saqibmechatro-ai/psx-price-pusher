"""
PSX Price Pusher — Loop version
Ek baar trigger hone ke baad 25 minute tak khud loop karta hai.
Har 5 minute mein prices fetch aur push karta hai.
Market closed ho to bhi chalata rehta hai (taake koi miss na ho).
"""

import asyncio
import aiohttp
import json
import os
import logging
import time
from datetime import datetime
from zoneinfo import ZoneInfo

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s")
logger = logging.getLogger(__name__)

PKT           = ZoneInfo("Asia/Karachi")
CLOUD_API_URL = os.environ.get("CLOUD_API_URL", "").rstrip("/")
API_KEY       = os.environ.get("API_KEY", "")
PSX_URL       = "https://dps.psx.com.pk/market-watch"

LOOP_DURATION = 25 * 60   # 25 minute tak chalao
INTERVAL      = 5  * 60   # har 5 minute mein

HEADERS = {
    "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/124.0.0.0 Safari/537.36",
    "Accept": "text/html,application/xhtml+xml,*/*;q=0.8",
    "Accept-Language": "en-US,en;q=0.9",
    "Referer": "https://dps.psx.com.pk/",
}


def is_market_open() -> bool:
    from datetime import time as dtime
    now = datetime.now(PKT)
    wd  = now.weekday()
    if wd > 4:
        return False
    close = dtime(16, 30) if wd == 4 else dtime(15, 30)
    return dtime(9, 0) <= now.time() <= close


def f(v) -> float:
    try:
        return float(str(v).replace(",", "").replace("%", "").strip())
    except Exception:
        return 0.0

def i(v) -> int:
    try:
        return int(str(v).replace(",", "").strip())
    except Exception:
        return 0


async def fetch_from_psx() -> dict:
    connector = aiohttp.TCPConnector(ssl=False)
    async with aiohttp.ClientSession(connector=connector, headers=HEADERS) as session:
        try:
            async with session.get("https://dps.psx.com.pk",
                                   timeout=aiohttp.ClientTimeout(total=10)):
                pass
        except Exception:
            pass

        try:
            async with session.get(PSX_URL,
                                   timeout=aiohttp.ClientTimeout(total=20)) as r:
                if r.status != 200:
                    logger.warning(f"PSX returned HTTP {r.status}")
                    return {}
                text = await r.text()

                try:
                    raw = json.loads(text)
                    return parse_json(raw)
                except Exception:
                    pass

                return parse_html(text)

        except Exception as e:
            logger.error(f"PSX fetch error: {e}")
            return {}


def parse_json(raw) -> dict:
    items = raw if isinstance(raw, list) else (
        raw.get("data") or raw.get("quotes") or []
    )
    results = {}
    for item in items:
        if not isinstance(item, dict):
            continue
        sym = (item.get("SYMBOL") or item.get("symbol") or "").upper().strip()
        if not sym or len(sym) > 10:
            continue
        cur  = f(item.get("CURRENT") or item.get("current") or item.get("LAST") or 0)
        ldcp = f(item.get("LDCP")    or item.get("ldcp")    or 0)
        chg  = f(item.get("CHANGE")  or item.get("change")  or
                 (round(cur - ldcp, 4) if cur and ldcp else 0))
        results[sym] = {
            "symbol":     sym,
            "ldcp":       ldcp,
            "open":       f(item.get("OPEN")  or item.get("open")  or 0),
            "high":       f(item.get("HIGH")  or item.get("high")  or 0),
            "low":        f(item.get("LOW")   or item.get("low")   or 0),
            "current":    cur,
            "change":     chg,
            "change_pct": f(item.get("CHANGE_PCT") or
                            (round((chg / ldcp) * 100, 2) if ldcp else 0)),
            "volume":     i(item.get("VOLUME") or item.get("volume") or 0),
            "status":     "live",
            "updated_at": datetime.now(PKT).isoformat(),
        }
    return results


def parse_html(html: str) -> dict:
    from bs4 import BeautifulSoup
    soup  = BeautifulSoup(html, "html.parser")
    table = soup.find("table")
    if not table:
        return {}
    results = {}
    for row in (table.find("tbody") or table).find_all("tr"):
        cells = [td.get_text(strip=True) for td in row.find_all("td")]
        if len(cells) < 6:
            continue
        try:
            sym  = cells[0].upper().strip()
            if not sym or len(sym) > 10:
                continue
            wide = len(cells) > 7
            ldcp = f(cells[2] if wide else cells[1])
            cur  = f(cells[6] if wide else cells[5])
            chg  = round(cur - ldcp, 4) if cur and ldcp else 0
            results[sym] = {
                "symbol":     sym,
                "ldcp":       ldcp,
                "open":       f(cells[3] if wide else cells[2]),
                "high":       f(cells[4] if wide else cells[3]),
                "low":        f(cells[5] if wide else cells[4]),
                "current":    cur,
                "change":     chg,
                "change_pct": round((chg / ldcp) * 100, 2) if ldcp else 0,
                "volume":     i(cells[9] if len(cells) > 9 else 0),
                "status":     "live",
                "updated_at": datetime.now(PKT).isoformat(),
            }
        except Exception:
            continue
    return results


async def push_to_cloud(quotes: dict) -> bool:
    if not quotes or not CLOUD_API_URL:
        return False
    url     = f"{CLOUD_API_URL}/api/v1/stocks/internal/push-prices"
    headers = {"X-API-Key": API_KEY, "Content-Type": "application/json"}
    try:
        async with aiohttp.ClientSession() as session:
            async with session.post(
                url,
                json={"quotes": quotes},
                headers=headers,
                timeout=aiohttp.ClientTimeout(total=15)
            ) as r:
                if r.status == 200:
                    resp = await r.json()
                    logger.info(f"✓ Pushed {resp.get('symbols_updated', 0)} symbols")
                    return True
                else:
                    text = await r.text()
                    logger.warning(f"Push failed: {r.status} — {text[:100]}")
                    return False
    except Exception as e:
        logger.error(f"Push error: {e}")
        return False


async def run_once():
    now_str = datetime.now(PKT).strftime("%H:%M PKT")
    if not is_market_open():
        logger.info(f"[{now_str}] Market CLOSED — skipping fetch")
        return
    logger.info(f"[{now_str}] Market OPEN — fetching...")
    quotes = await fetch_from_psx()
    if quotes:
        logger.info(f"Fetched {len(quotes)} symbols from PSX")
        await push_to_cloud(quotes)
    else:
        logger.warning("No data from PSX")


async def main():
    logger.info("=" * 50)
    logger.info("PSX Price Pusher LOOP started")
    logger.info(f"Will run for {LOOP_DURATION // 60} minutes")
    logger.info(f"Interval: every {INTERVAL // 60} minutes")
    logger.info("=" * 50)

    start_time = time.time()
    run_count  = 0

    while True:
        elapsed = time.time() - start_time

        # Stop after LOOP_DURATION
        if elapsed >= LOOP_DURATION:
            logger.info(f"Loop complete — ran {run_count} times in {elapsed/60:.1f} minutes")
            break

        run_count += 1
        logger.info(f"--- Run #{run_count} ---")
        await run_once()

        # Wait 5 minutes before next run (unless time is up)
        remaining = LOOP_DURATION - (time.time() - start_time)
        wait      = min(INTERVAL, remaining)
        if wait > 10:
            logger.info(f"Waiting {wait/60:.1f} minutes for next run...")
            await asyncio.sleep(wait)
        else:
            break

    logger.info("PSX Pusher loop finished.")


if __name__ == "__main__":
    asyncio.run(main())
