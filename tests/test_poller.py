import asyncio
import json
from datetime import UTC, datetime
from types import SimpleNamespace

from sense_energy import ASyncSenseable, HourTrend, Scale, SenseDevice

import poller


def device(id, name, power_w=0.0, day_kwh=0.0):
    d = SenseDevice(id)
    d.name = name
    d.power_w = power_w
    d.energy_kwh[Scale.DAY] = day_kwh
    return d


def fake_sense(day_start=None):
    return SimpleNamespace(
        get_realtime=lambda: {"w": 1234.5, "hz": 60.01, "voltage": [121.2, 120.8], "solar_w": 0},
        devices=[device("always_on", "", 150.0, 3.6), device("abc", "Dryer, Main=1", 0.0, 1.25)],
        trend_start=lambda scale: day_start,
        daily_usage=12.5,
        daily_production=0,
        daily_from_grid=None,
        daily_to_grid=None,
    )


def test_line_escapes_tags_and_skips_empty_tags_and_none_fields():
    assert (
        poller.line("m", {"device": "Dryer, Main=1", "empty": ""}, {"power_w": 5, "x": None}, 10)
        == r"m,device=Dryer\,\ Main\=1 power_w=5.0 10"
    )


def test_line_without_fields_is_dropped():
    assert poller.line("m", {"a": "b"}, {"x": None}, 1) is None


def test_realtime_lines_without_solar():
    lines = poller.realtime_lines(fake_sense(), solar=False, ts=100)
    assert lines == [
        "sense_power power_w=1234.5,frequency_hz=60.01,voltage_l1=121.2,voltage_l2=120.8 100",
        "sense_device_power,device=always_on,device_id=always_on power_w=150.0 100",
        r"sense_device_power,device=Dryer\,\ Main\=1,device_id=abc power_w=0.0 100",
    ]


def test_realtime_lines_with_solar_adds_solar_w():
    assert "solar_w=0.0" in poller.realtime_lines(fake_sense(), solar=True, ts=1)[0]


def test_trend_lines_stamp_period_starts():
    day = datetime(2026, 12, 21, 6, tzinfo=UTC)
    hour = datetime(2026, 12, 21, 7, tzinfo=UTC)
    hours = {hour: HourTrend(hour, 0.8, 0.0, -0.8, 0.0)}
    lines = poller.trend_lines(fake_sense(day), hours, solar=False)
    day_ts, hour_ts = int(day.timestamp()), int(hour.timestamp())
    assert lines == [
        f"sense_energy,period=day consumption_kwh=12.5 {day_ts}",
        f"sense_device_energy,device=always_on,device_id=always_on,period=day energy_kwh=3.6 {day_ts}",
        rf"sense_device_energy,device=Dryer\,\ Main\=1,device_id=abc,period=day energy_kwh=1.25 {day_ts}",
        f"sense_energy,period=hour consumption_kwh=0.8 {hour_ts}",
    ]


def test_trend_lines_skip_day_without_trend_data():
    assert poller.trend_lines(fake_sense(None), {}, solar=True) == []


def test_save_auth_writes_private_file(tmp_path, monkeypatch):
    monkeypatch.setattr(poller, "AUTH_FILE", tmp_path / "auth.json")
    sense = SimpleNamespace(
        sense_access_token="a", sense_user_id="u", device_id="d", refresh_token="r", sense_monitor_id="m"
    )
    poller.save_auth(sense)
    assert (tmp_path / "auth.json").stat().st_mode & 0o777 == 0o600
    assert set(poller.AUTH_KEYS) <= set(json.loads((tmp_path / "auth.json").read_text()))


def day_usage(start, total_kwh, dryer_kwh):
    return {
        "start": start,
        "consumption": {"usage_total_kwh": total_kwh, "usage_breakdown_kwh": [total_kwh / 24] * 24},
        "device_breakdown": [
            {
                "id": "abc",
                "name": "Dryer",
                "icon": "",
                "consumption": {"usage_total_kwh": dryer_kwh, "usage_breakdown_kwh": [dryer_kwh / 24] * 24},
            }
        ],
    }


def test_day_lines_going_back_a_day_writes_that_days_device_totals():
    sense = ASyncSenseable(client_session=object())
    sense.set_monitor_id("m")
    sense._monitor = {"solar_configured": False}

    async def api_call(url, *args, **kwargs):
        if url.split("start=")[1] >= "2026-01-15T06":
            return day_usage("2026-01-15T06:00:00Z", 24.0, 0.5)
        return day_usage("2026-01-14T06:00:00Z", 48.0, 1.5)

    sense._api_call = api_call
    today = datetime(2026, 1, 15, 7, tzinfo=UTC)
    yesterday = datetime(2026, 1, 15, 5, tzinfo=UTC)

    asyncio.run(poller.day_lines(sense, today, solar=False))
    lines = asyncio.run(poller.day_lines(sense, yesterday, solar=False))

    ts = int(datetime(2026, 1, 14, 6, tzinfo=UTC).timestamp())
    assert f"sense_energy,period=day consumption_kwh=48.0 {ts}" in lines
    assert f"sense_device_energy,device=Dryer,device_id=abc,period=day energy_kwh=1.5 {ts}" in lines
    assert sum(x.startswith("sense_energy,period=hour") for x in lines) == 24


class FakeResponse:
    status = 204

    async def __aenter__(self):
        return self

    async def __aexit__(self, *exc):
        return False


class FakeSession:
    def __init__(self):
        self.calls = []

    def post(self, url, **kwargs):
        self.calls.append((url, kwargs))
        return FakeResponse()


def test_write_influx_without_credentials_sends_no_auth(monkeypatch):
    monkeypatch.setattr(poller, "INFLUX_USERNAME", "")
    session = FakeSession()
    asyncio.run(poller.write_influx(session, ["m v=1 1"]))
    assert session.calls[0][1]["auth"] is None


def test_write_influx_sends_basic_auth_when_configured(monkeypatch):
    monkeypatch.setattr(poller, "INFLUX_USERNAME", "writer")
    monkeypatch.setattr(poller, "INFLUX_PASSWORD", "pw")
    session = FakeSession()
    asyncio.run(poller.write_influx(session, ["m v=1 1"]))
    url, kwargs = session.calls[0]
    assert kwargs["auth"].login == "writer" and kwargs["auth"].password == "pw"
    assert "pw" not in url and "pw" not in str(kwargs["params"])
