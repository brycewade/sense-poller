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

## Development

```
uv run --no-project --with-requirements requirements.in --with pytest --with ruff sh -c 'PYTHONPATH=. pytest -q tests && ruff check . && ruff format --check .'
```

`requirements.txt` is pinned with hashes for the Pi (linux/arm64, Python 3.13):
```
uv pip compile requirements.in --python-version 3.13 --python-platform aarch64-unknown-linux-gnu --generate-hashes --no-header -o requirements.txt
```
