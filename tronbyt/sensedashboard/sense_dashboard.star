"""
Applet: Sense Dashboard
Summary: Home power from Sense
Description: Live watts, today's kWh, the top devices and the last 24 hours
of hourly use, read from the InfluxDB database that sense-poller writes.
"""

load("http.star", "http")
load("render.star", "canvas", "render")
load("schema.star", "schema")
load("time.star", "time")

IS_2X = canvas.is2x()
WIDTH, HEIGHT = canvas.size()

# Readings older than this are shown greyed out; the poller writes every minute.
STALE_SECONDS = 300

# Sense's catch-all loads rather than devices.
CATCH_ALL_DEVICES = ["Always On", "Other"]

QUERY = ";".join([
    "SELECT last(power_w) FROM sense_power WHERE time > now() - 1h",
    "SELECT last(consumption_kwh) FROM sense_energy WHERE period = 'day'",
    "SELECT last(power_w) FROM sense_device_power WHERE time > now() - 10m GROUP BY device_id, device",
    "SELECT consumption_kwh FROM sense_energy WHERE period = 'hour' AND time > now() - 24h",
])

WATTS_COLOR = "#ffd23f"
STALE_COLOR = "#777777"
KWH_COLOR = "#4fc3f7"
LABEL_COLOR = "#888888"
NAME_COLOR = "#bbbbbb"
DEVICE_WATTS_COLOR = "#ffffff"
BAR_COLOR = "#2e7dd7"

# The newest hour is still in progress.
BAR_NOW_COLOR = "#3d6696"

# Time-of-day rate periods: (completed hour, hour in progress).
RATE_COLORS = {
    "saver": ("#2fb35a", "#2a6b3d"),
    "off": ("#e0a526", "#86672a"),
    "peak": ("#e0453a", "#87362f"),
}

DEFAULT_TZ = "America/Chicago"

# The database sense-poller writes to unless INFLUX_DB says otherwise.
DEFAULT_DB = "sense"

def main(config):
    url = config.str("url", "")
    if url:
        data, error = fetch(url, influx_options(config))
        if error:
            return render_error(error)
    else:
        data = sample_data()

    rates = None
    if config.bool("tod_colors", False):
        rates = {
            "tz": config.get("$tz") or DEFAULT_TZ,
            "peak": (int(config.get("peak_start", "16")), int(config.get("peak_end", "22"))),
            "saver": (int(config.get("saver_start", "22")), int(config.get("saver_end", "5"))),
        }
    data["rates"] = rates

    if not config.bool("show_catch_all", False):
        data["devices"] = [d for d in data["devices"] if d[0] not in CATCH_ALL_DEVICES]

    return render.Root(child = layout_2x(data) if IS_2X else layout_1x(data))

def influx_options(config):
    """Database and optional basic-auth credentials for InfluxDB queries."""
    options = {"db": config.str("database", "") or DEFAULT_DB}
    if config.str("username", ""):
        options["auth"] = (config.str("username", ""), config.str("password", ""))
    return options

def fetch(url, options):
    kwargs = {"auth": options["auth"]} if "auth" in options else {}
    res = http.get(
        url.rstrip("/") + "/query",
        params = {"db": options["db"], "epoch": "s", "q": QUERY},
        ttl_seconds = 30,
        **kwargs
    )
    if res.status_code in (401, 403):
        return None, "InfluxDB rejected the username or password"
    if res.status_code != 200:
        return None, "InfluxDB HTTP %d" % res.status_code
    results = res.json().get("results", [])
    for r in results:
        if r.get("error") == "not executed":
            # InfluxDB 1.x's whole answer to a multi-statement query on a missing database.
            return None, "No InfluxDB database \"%s\"" % options["db"]
        if r.get("error"):
            return None, r["error"]
    if len(results) != 4:
        return None, "Unexpected InfluxDB response"

    power = first_point(results[0])
    if not power:
        return None, "No Sense power data in the last hour"
    today = first_point(results[1])

    devices = []
    for s in results[2].get("series", []):
        watts = s["values"][0][1]
        if watts:
            devices.append((s["tags"]["device"].strip(), watts))

    hours = [(v[0], v[1]) for s in results[3].get("series", []) for v in s["values"] if v[1] != None]

    return {
        "watts": power[1],
        "stale": time.now().unix - power[0] > STALE_SECONDS,
        "today_kwh": today[1] if today else None,
        "devices": sorted(devices, key = lambda d: -d[1]),
        "hours": hours[-24:],
        "label": "today",
    }, None

def first_point(result):
    series = result.get("series", [])
    if not series or not series[0]["values"]:
        return None
    return series[0]["values"][0]

def sample_data():
    kwh = [0.8, 0.7, 0.9, 0.7, 1.3, 0.7, 0.7, 0.7, 0.7, 0.7, 0.7, 1.1, 1.0, 1.3, 2.6, 2.5, 1.5, 1.0, 1.0, 0.9, 1.0, 1.7, 1.1, 0.4]
    newest = time.now().unix // 3600 * 3600
    return {
        "watts": 984,
        "stale": False,
        "today_kwh": 22.6,
        "devices": [("Dryer", 2810), ("Samsung TV", 127), ("Fridge", 73), ("Always On", 508), ("Other", 276)],
        "hours": [(newest - (len(kwh) - 1 - i) * 3600, k) for i, k in enumerate(kwh)],
        "label": "sample data",
    }

def fmt_watts(w):
    return str(int(w + 0.5))

def fmt_kwh(kwh):
    if kwh == None:
        return "--"
    tenths = int(kwh * 10 + 0.5)
    return "%d.%d" % (tenths // 10, tenths % 10)

def watts_row(data, font, unit_font):
    color = STALE_COLOR if data["stale"] else WATTS_COLOR
    return render.Row(
        cross_align = "end",
        children = [
            render.Text(fmt_watts(data["watts"]), font = font, color = color),
            render.Text("W", font = unit_font, color = color),
        ],
    )

def in_hours(hour, span):
    start, end = span
    if start <= end:
        return start <= hour and hour < end
    return hour >= start or hour < end

def rate_period(ts, rates):
    hour = time.from_timestamp(int(ts)).in_location(rates["tz"]).hour
    if in_hours(hour, rates["peak"]):
        return "peak"
    if in_hours(hour, rates["saver"]):
        return "saver"
    return "off"

def bars(hours, rates, bar_width, gap, height):
    peak = max([kwh for _, kwh in hours]) if hours else 0
    children = []
    for i, (ts, kwh) in enumerate(hours):
        h = max(1, int(kwh / peak * height + 0.5)) if peak > 0 else 1
        now = i == len(hours) - 1
        if rates:
            color = RATE_COLORS[rate_period(ts, rates)][1 if now else 0]
        else:
            color = BAR_NOW_COLOR if now else BAR_COLOR
        children.append(render.Padding(
            pad = (0, height - h, gap, 0),
            child = render.Box(width = bar_width, height = h, color = color),
        ))
    return render.Box(width = WIDTH, height = height, child = render.Row(children = children))

def device_rows(devices, width, row_height, rows, font, char_width):
    children = []
    for name, watts in devices[:rows]:
        w = fmt_watts(watts)
        max_chars = (width - 3 - char_width * len(w)) // char_width
        children.append(render.Box(
            width = width,
            height = row_height,
            child = render.Row(
                expanded = True,
                main_align = "space_between",
                children = [
                    render.Text(name[:max_chars].strip(), font = font, color = NAME_COLOR),
                    render.Text(w, font = font, color = DEVICE_WATTS_COLOR),
                ],
            ),
        ))
    if not children:
        children.append(render.Text("nothing on", font = font, color = LABEL_COLOR))
    return render.Column(expanded = True, children = children)

def layout_2x(data):
    left = render.Padding(
        pad = (2, 1, 0, 0),
        child = render.Column(
            children = [
                watts_row(data, "10x20", "6x10"),
                render.Box(height = 3),
                render.Text(fmt_kwh(data["today_kwh"]) + " kWh", font = "6x10", color = KWH_COLOR),
                render.Text(data["label"], font = "tom-thumb", color = LABEL_COLOR),
            ],
        ),
    )
    return render.Column(
        children = [
            render.Row(
                children = [
                    render.Box(width = 56, height = 40, child = render.Row(expanded = True, children = [left])),
                    render.Box(
                        width = WIDTH - 56,
                        height = 40,
                        child = device_rows(data["devices"], WIDTH - 58, 10, 4, "5x8", 5),
                    ),
                ],
            ),
            render.Box(height = 2),
            bars(data["hours"], data["rates"], 4, 1, HEIGHT - 42),
        ],
    )

def layout_1x(data):
    return render.Column(
        children = [
            render.Box(
                width = WIDTH,
                height = 16,
                child = render.Row(
                    expanded = True,
                    main_align = "space_around",
                    cross_align = "center",
                    children = [
                        watts_row(data, "6x13", "tom-thumb"),
                        render.Text(fmt_kwh(data["today_kwh"]) + "kWh", font = "tom-thumb", color = KWH_COLOR),
                    ],
                ),
            ),
            render.Box(height = 2),
            bars(data["hours"], data["rates"], 2, 0, HEIGHT - 18),
        ],
    )

def render_error(msg):
    return render.Root(child = render.Box(child = render.WrappedText(msg, color = "#ff0000")))

def get_schema():
    return schema.Schema(
        version = "1",
        fields = [
            schema.Text(
                id = "url",
                name = "InfluxDB URL",
                desc = "InfluxDB 1.x server holding the sense database, e.g. http://192.168.1.10:8086. Leave blank for sample data.",
                icon = "server",
                default = "",
            ),
            schema.Text(
                id = "database",
                name = "Database",
                desc = "InfluxDB database to read. Leave blank for sense.",
                icon = "database",
                default = "",
            ),
            schema.Text(
                id = "username",
                name = "Username",
                desc = "Only if InfluxDB has authentication on: a user that can read the database",
                icon = "user",
                default = "",
            ),
            schema.Text(
                id = "password",
                name = "Password",
                desc = "Password for that user",
                icon = "key",
                secret = True,
                default = "",
            ),
            schema.Toggle(
                id = "show_catch_all",
                name = "Show Always On and Other",
                desc = "List Sense's Always On and Other loads among the top devices",
                icon = "eye",
                default = False,
            ),
            schema.Toggle(
                id = "tod_colors",
                name = "Color by time-of-day rate",
                desc = "Color the hourly bars by rate period: green super off-peak, amber off-peak, red on-peak",
                icon = "clock",
                default = False,
            ),
            schema.Dropdown(
                id = "peak_start",
                name = "On-peak starts",
                desc = "First hour of the on-peak period",
                icon = "arrowUp",
                default = "16",
                options = HOUR_OPTIONS,
            ),
            schema.Dropdown(
                id = "peak_end",
                name = "On-peak ends",
                desc = "Hour the on-peak period ends",
                icon = "arrowDown",
                default = "22",
                options = HOUR_OPTIONS,
            ),
            schema.Dropdown(
                id = "saver_start",
                name = "Super off-peak starts",
                desc = "First hour of the super off-peak period; set start and end equal if your rate has none",
                icon = "moon",
                default = "22",
                options = HOUR_OPTIONS,
            ),
            schema.Dropdown(
                id = "saver_end",
                name = "Super off-peak ends",
                desc = "Hour the super off-peak period ends",
                icon = "sun",
                default = "5",
                options = HOUR_OPTIONS,
            ),
        ],
    )

def hour_label(h):
    if h == 0:
        return "midnight"
    if h == 12:
        return "noon"
    return "%d %s" % (h % 12, "am" if h < 12 else "pm")

HOUR_OPTIONS = [schema.Option(display = hour_label(h), value = str(h)) for h in range(24)]
