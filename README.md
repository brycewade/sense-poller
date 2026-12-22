# sense-poller

Polls the Sense energy monitor's cloud API and writes readings to InfluxDB 1.8.

It uses the unofficial API through [sense-energy](https://github.com/scottbonline/sense). Sense doesn't document or support this API, so it can change without notice.

## Setup

1. Create the database once:
   ```
   docker exec influxdb influx -execute 'CREATE DATABASE sense'
   ```
2. Build and start the poller:
   ```
   docker compose up -d --build
   ```
3. Log in once:
   ```
   docker compose run --rm sense-poller login
   ```

The password is used only for that login and is never stored. `data/auth.json` keeps just the session tokens, with mode 600. The poller renews the tokens itself and saves the new ones.

If renewal ever fails, the log says so and the poller retries every 15 minutes; run the login command again to fix it. Logging out of Sense or changing the password revokes the session.

The database name is set by `INFLUX_DB` in `compose.yaml`. If InfluxDB has authentication enabled, put `INFLUX_USERNAME` and `INFLUX_PASSWORD` for a user that can write to that database in a `.env` file beside `compose.yaml`, with mode 600; they're sent as HTTP basic auth.

## Data

| Measurement | Tags | Fields | Time | Every |
|---|---|---|---|---|
| `sense_power` | none | `power_w`, `frequency_hz`, `voltage_l1`, `voltage_l2`, `solar_w`¹ | poll time | 60 s |
| `sense_device_power` | `device`, `device_id` | `power_w` | poll time | 60 s |
| `sense_energy` | `period=day` | `consumption_kwh`, `production_kwh`¹, `from_grid_kwh`¹, `to_grid_kwh`¹ | start of the monitor's local day | 5 min |
| `sense_energy` | `period=hour` | `consumption_kwh`, `production_kwh`¹, `net_production_kwh`¹ | start of the hour (UTC) | 5 min |
| `sense_device_energy` | `period=day`, `device`, `device_id` | `energy_kwh` | start of the monitor's local day | 5 min |

¹ Written only when the monitor has solar configured.

Energy points are rewritten at the same timestamp, so each day and hour holds its latest total. Sense can post a day's last hour late, so yesterday is fetched again for two hours after local midnight, and once at startup. Device values are Sense's estimates; keep them apart from billing-grade meter data.

Example query:
```
SELECT last(power_w) FROM sense_power
SELECT consumption_kwh FROM sense_energy WHERE period = 'hour' AND time > now() - 24h
```

## Tronbyt app

`tronbyt/sensedashboard` is a Tronbyt app showing live watts, today's kWh, the top devices that are on, and the last 24 hours as hourly bars. The bar for the hour still in progress is dimmer. At 64x32 it leaves out the device list.

Upload the folder's files to Tronbyt as a zip, with `manifest.yaml` at the zip's root, then set **InfluxDB URL** to the server that holds the `sense` database, e.g. `http://192.168.1.10:8086`. Leave the URL blank to see sample data. If the poller writes to a database with another name, set **Database** to match; if InfluxDB has authentication on, set **Username** and **Password** for a user that can read it. Sense's "Always On" and "Other" loads are left out of the device list unless **Show Always On and Other** is on.

For a time-of-day electric rate, turn on **Color by time-of-day rate** and set the on-peak and super off-peak hours: bars are green for super off-peak, amber for off-peak and red for on-peak, by each hour's start in the device's time zone. The defaults (on-peak 4 pm–10 pm, super off-peak 10 pm–5 am, every day) are one co-op's schedule; rates that differ by weekday or season aren't supported.

The Tronbyt server must be allowed to reach LAN addresses (`PIXLET_HTTP_BLOCK_PRIVATE_IPS=false`).

## Development

```
uv run --no-project --with-requirements requirements.in --with pytest --with ruff sh -c 'PYTHONPATH=. pytest -q tests && ruff check . && ruff format --check .'
```

`requirements.txt` is pinned with hashes for the Pi (linux/arm64, Python 3.13):
```
uv pip compile requirements.in --python-version 3.13 --python-platform aarch64-unknown-linux-gnu --generate-hashes --no-header -o requirements.txt
```
