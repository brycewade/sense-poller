"""Poll the Sense cloud API and write readings to InfluxDB 1.8.

Uses the unofficial API through the sense-energy library. The password is
used once by `login` and never stored: only the session tokens are kept, and
the poller renews them with the refresh token.
"""

import asyncio
import getpass
import json
import logging
import os
import sys
import time
from datetime import UTC, datetime, timedelta
from pathlib import Path

import aiohttp
from sense_energy import (
    ASyncSenseable,
    Scale,
    SenseAPIException,
    SenseAPITimeoutException,
    SenseAuthenticationException,
    SenseMFARequiredException,
    SenseWebsocketException,
)

AUTH_FILE = Path(os.environ.get("SENSE_AUTH_FILE", "/data/auth.json"))
HEARTBEAT_FILE = Path(os.environ.get("HEARTBEAT_FILE", "/tmp/heartbeat"))
INFLUX_URL = os.environ.get("INFLUX_URL", "http://influxdb:8086")
INFLUX_DB = os.environ.get("INFLUX_DB", "sense")
# Only needed when InfluxDB has authentication enabled.
INFLUX_USERNAME = os.environ.get("INFLUX_USERNAME", "")
INFLUX_PASSWORD = os.environ.get("INFLUX_PASSWORD", "")
# Same cadence as Home Assistant's Sense integration: power every minute,
# energy totals every five.
REALTIME_INTERVAL = 60
TREND_INTERVAL = 300
DEVICE_LIST_INTERVAL = 3600
# Sense can post a day's last hour late, so yesterday is fetched again for
# this long after local midnight, and once at startup.
LATE_DATA_WINDOW = timedelta(hours=2)
# Wait this long after a failed token renewal; the library's README asks for
# no more than one authentication every 15-20 minutes.
AUTH_RETRY_DELAY = 900
AUTH_KEYS = ("access_token", "user_id", "device_id", "refresh_token", "monitor_id")
TRANSIENT_ERRORS = (
    SenseAPIException,
    SenseAPITimeoutException,
    SenseWebsocketException,
    aiohttp.ClientError,
    asyncio.TimeoutError,
)

log = logging.getLogger("sense-poller")


def _escape(value: str, chars: str) -> str:
    for c in "\\" + chars:
        value = value.replace(c, "\\" + c)
    return value


def line(measurement: str, tags: dict, fields: dict, ts: int) -> str | None:
    """Build one InfluxDB line-protocol point; None when it has no fields."""
    fields = {k: float(v) for k, v in fields.items() if isinstance(v, (int, float))}
    if not fields:
        return None
    out = _escape(measurement, ", ")
    for k, v in sorted(tags.items()):
        if v:
            out += f",{_escape(k, ',= ')}={_escape(str(v), ',= ')}"
    out += " " + ",".join(f"{_escape(k, ',= ')}={v}" for k, v in fields.items())
    return f"{out} {ts}"


def realtime_lines(sense, solar: bool, ts: int) -> list[str]:
    rt = sense.get_realtime()
    fields = {"power_w": rt.get("w"), "frequency_hz": rt.get("hz")}
    for i, v in enumerate(rt.get("voltage") or [], start=1):
        fields[f"voltage_l{i}"] = v
    if solar:
        fields["solar_w"] = rt.get("solar_w")
    lines = [line("sense_power", {}, fields, ts)]
    for d in sense.devices:
        lines.append(
            line("sense_device_power", {"device": d.name or d.id, "device_id": d.id}, {"power_w": d.power_w}, ts)
        )
    return [x for x in lines if x]


def trend_lines(sense, hours: dict, solar: bool) -> list[str]:
    """Daily and hourly energy, stamped at the start of their period.

    Rewriting the same timestamp replaces the point, so each day and hour ends
    up holding its latest total.
    """
    lines = []
    day = sense.trend_start(Scale.DAY)
    if day:
        ts = int(day.timestamp())
        fields = {"consumption_kwh": sense.daily_usage}
        if solar:
            fields |= {
                "production_kwh": sense.daily_production,
                "from_grid_kwh": sense.daily_from_grid,
                "to_grid_kwh": sense.daily_to_grid,
            }
        lines.append(line("sense_energy", {"period": "day"}, fields, ts))
        for d in sense.devices:
            lines.append(
                line(
                    "sense_device_energy",
                    {"period": "day", "device": d.name or d.id, "device_id": d.id},
                    {"energy_kwh": d.energy_kwh[Scale.DAY]},
                    ts,
                )
            )
    for start, h in hours.items():
        fields = {"consumption_kwh": h.consumption}
        if solar:
            fields |= {"production_kwh": h.production, "net_production_kwh": h.net_production}
        lines.append(line("sense_energy", {"period": "hour"}, fields, int(start.timestamp())))
    return [x for x in lines if x]


async def day_lines(sense, dt: datetime | None, solar: bool) -> list[str]:
    """Fetch one day's totals (the current day when dt is None) as points."""
    # The library keeps a fetch's device totals only when it looks newer than
    # the last day it kept, so clear that check before going back a day.
    sense._trend_data_updated[Scale.DAY] = datetime.min.replace(tzinfo=UTC)
    await sense.get_trend_data(Scale.DAY, dt)
    return trend_lines(sense, await sense.get_hourly_trends(dt), solar)


def save_auth(sense) -> dict:
    auth = {
        "access_token": sense.sense_access_token,
        "user_id": sense.sense_user_id,
        "device_id": sense.device_id,
        "refresh_token": sense.refresh_token,
        "monitor_id": sense.sense_monitor_id,
    }
    tmp = AUTH_FILE.with_suffix(".tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump(auth, f)
    tmp.replace(AUTH_FILE)
    return auth


async def write_influx(session: aiohttp.ClientSession, lines: list[str]) -> None:
    if not lines:
        return
    async with session.post(
        f"{INFLUX_URL}/write",
        params={"db": INFLUX_DB, "precision": "s"},
        data="\n".join(lines).encode(),
        auth=aiohttp.BasicAuth(INFLUX_USERNAME, INFLUX_PASSWORD) if INFLUX_USERNAME else None,
        timeout=aiohttp.ClientTimeout(total=10),
    ) as resp:
        if resp.status != 204:
            raise aiohttp.ClientError(f"InfluxDB write failed: {resp.status} {await resp.text()}")


async def login() -> None:
    email = input("Sense email: ")
    password = getpass.getpass("Sense password: ")
    async with aiohttp.ClientSession() as session:
        sense = ASyncSenseable(client_session=session)
        try:
            await sense.authenticate(email, password)
        except SenseMFARequiredException:
            await sense.validate_mfa(input("Sense MFA code: "))
        save_auth(sense)
    print(f"Logged in; session saved to {AUTH_FILE}. The password was not stored.")


async def poll(auth: dict) -> None:
    """Poll until the tokens can't be renewed."""
    async with aiohttp.ClientSession() as session:
        sense = ASyncSenseable(client_session=session, device_id=auth["device_id"])
        sense.load_auth(auth["access_token"], auth["user_id"], auth["device_id"], auth["refresh_token"])
        sense.set_monitor_id(auth["monitor_id"])
        # The loop paces calls itself; the library's own 60 s limit would
        # otherwise skip a call that comes a few milliseconds early and leave
        # the previous reading in place.
        sense.rate_limit = 0
        last_devices = last_trends = 0.0
        solar = False
        first_trends = True
        while True:
            started = time.monotonic()
            try:
                if started - last_devices >= DEVICE_LIST_INTERVAL:
                    await sense.fetch_devices()
                    solar = bool((await sense.get_monitor_data()).get("solar_configured"))
                    last_devices = started
                await sense.update_realtime()
                lines = realtime_lines(sense, solar, int(time.time()))
                if started - last_trends >= TREND_INTERVAL:
                    lines += await day_lines(sense, None, solar)
                    today = sense.trend_start(Scale.DAY)
                    if today and (first_trends or datetime.now(UTC) - today < LATE_DATA_WINDOW):
                        lines += await day_lines(sense, today - timedelta(hours=1), solar)
                    last_trends = started
                    first_trends = False
                await write_influx(session, lines)
                HEARTBEAT_FILE.touch()
                log.info("wrote %d points, %.0f W", len(lines), sense.active_power)
            except TRANSIENT_ERRORS as e:
                log.warning("poll failed: %s: %s", type(e).__name__, e)
            finally:
                # The library renews tokens on its own; keep the newest ones.
                if sense.refresh_token != auth["refresh_token"] or sense.sense_access_token != auth["access_token"]:
                    auth = save_auth(sense)
                    log.info("saved renewed session tokens")
            await asyncio.sleep(max(1.0, REALTIME_INTERVAL - (time.monotonic() - started)))


async def run() -> None:
    while True:
        if not AUTH_FILE.exists():
            log.warning("no session at %s; run `docker compose run --rm sense-poller login`", AUTH_FILE)
            await asyncio.sleep(60)
            continue
        auth = json.loads(AUTH_FILE.read_text())
        if not all(auth.get(k) for k in AUTH_KEYS):
            log.error("%s is missing fields; run login again", AUTH_FILE)
            await asyncio.sleep(AUTH_RETRY_DELAY)
            continue
        try:
            await poll(auth)
        except SenseAuthenticationException as e:
            log.error("session rejected (%s); retrying in %d s, or run login again", e, AUTH_RETRY_DELAY)
            await asyncio.sleep(AUTH_RETRY_DELAY)


def main() -> None:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
    asyncio.run(login() if sys.argv[1:] == ["login"] else run())


if __name__ == "__main__":
    main()
