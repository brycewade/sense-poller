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

def main(config):
    url = config.str("url", "")
    if url:
        data, error = fetch(url)
        if error:
            return render_error(error)
    else:
        data = sample_data()

    if not config.bool("show_catch_all", False):
        data["devices"] = [d for d in data["devices"] if d[0] not in CATCH_ALL_DEVICES]

    return render.Root(child = layout_2x(data) if IS_2X else layout_1x(data))

def fetch(url):
    res = http.get(
        url.rstrip("/") + "/query",
        params = {"db": "sense", "epoch": "s", "q": QUERY},
        ttl_seconds = 30,
    )
    if res.status_code != 200:
        return None, "InfluxDB HTTP %d" % res.status_code
    results = res.json().get("results", [])
    if len(results) != 4:
        return None, "Unexpected InfluxDB response"
    for r in results:
        if r.get("error"):
            return None, r["error"]

    power = first_point(results[0])
    if not power:
        return None, "No Sense power data in the last hour"
    today = first_point(results[1])

    devices = []
    for s in results[2].get("series", []):
        watts = s["values"][0][1]
        if watts:
            devices.append((s["tags"]["device"].strip(), watts))

    hours = [v[1] for s in results[3].get("series", []) for v in s["values"] if v[1] != None]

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
    return {
        "watts": 984,
        "stale": False,
        "today_kwh": 22.6,
        "devices": [("Dryer", 2810), ("Samsung TV", 127), ("Fridge", 73), ("Always On", 508), ("Other", 276)],
        "hours": [0.8, 0.7, 0.9, 0.7, 1.3, 0.7, 0.7, 0.7, 0.7, 0.7, 0.7, 1.1, 1.0, 1.3, 2.6, 2.5, 1.5, 1.0, 1.0, 0.9, 1.0, 1.7, 1.1, 0.4],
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

def bars(hours, bar_width, gap, height):
    peak = max(hours) if hours else 0
    children = []
    for i, kwh in enumerate(hours):
        h = max(1, int(kwh / peak * height + 0.5)) if peak > 0 else 1
        color = BAR_NOW_COLOR if i == len(hours) - 1 else BAR_COLOR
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
            bars(data["hours"], 4, 1, HEIGHT - 42),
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
            bars(data["hours"], 2, 0, HEIGHT - 18),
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
            schema.Toggle(
                id = "show_catch_all",
                name = "Show Always On and Other",
                desc = "List Sense's Always On and Other loads among the top devices",
                icon = "eye",
                default = False,
            ),
        ],
    )
