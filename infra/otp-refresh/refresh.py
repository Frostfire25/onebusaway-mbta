#!/usr/bin/env python3
"""Keeps the trip planner on the MBTA's current schedule.

Run once a day by the Container Apps job in infra/otp-refresh.bicep, from the
image in this folder. When the MBTA has published nothing new it says so and
stops. Otherwise it:

  1. downloads the feed and gives short names to the routes that have none
     (infra/image/route_short_names.py);
  2. builds the graph from it and the street file in this image;
  3. starts the trip planner on the new graph here, inside the job, with the
     Java settings production uses, and plans real transit trips for today
     and for a week from today;
  4. adds the graph to the base image in the registry and changes the trip
     planner's image. Azure moves traffic only once the new revision reports
     healthy;
  5. plans the same trips on the public address, and puts the previous image
     back if they fail;
  6. removes trip planner images older than the newest few from the registry.

A step that fails before 4 leaves the trip planner untouched. Every run ends
with one line that the alert rule reads:

    OTP_REFRESH_STATUS {"ok":true,"result":"unchanged","days_left":101,...}

Arguments, for a run started by hand (infra/scripts/Start-TripPlannerRefresh.ps1):
    force              rebuild and publish even though feed and recipe are unchanged
    measure            build and check, report time and memory, publish nothing
    rehearse-put-back  a forced run that treats the check after the switch as
                       failed, to prove the way back works. It ends as a
                       failed run with the trip planner on the image it had.
"""

import copy
import csv
import datetime
import gzip
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import time
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from email.utils import parsedate_to_datetime

MARKER = "OTP_REFRESH_STATUS"
ARM = "https://management.azure.com"
ARM_API = "2025-01-01"
LABEL = "org.onebusaway.mbta."
JAVA = ["-cp", "@/app/jib-classpath-file", "@/app/jib-main-class-file"]  # as the image's own entrypoint
WORK = "/work"
STREETS = "/opt/refresh/boston.osm.pbf"
SHORT_NAMES = "/opt/refresh/route_short_names.py"
CONFIG_DIR = "/var/opentripplanner"

# What the published feed must still cover on the day it goes live.
MINIMUM_DAYS_AHEAD = 7
KEEP_IMAGES = 3

# Subway trips, because the subway runs every day of the year.
TRIPS = [
    ("Park Street to Harvard Square", (42.35640, -71.06240), (42.37340, -71.11890)),
    ("Forest Hills to Kendall Square", (42.30050, -71.11370), (42.36250, -71.08620)),
]

# The plan the iPhone app asks for, with its date and time formats, cut down
# to the fields checked here.
PLAN_QUERY = """
query($from: InputCoordinates!, $to: InputCoordinates!, $date: String!, $time: String!) {
  plan(from: $from, to: $to, date: $date, time: $time, transportModes: [{mode: TRANSIT}, {mode: WALK}]) {
    routingErrors { code }
    itineraries { legs { mode transitLeg route { shortName } } }
  }
}
"""


class Failure(Exception):
    """A step did not work. The message goes into the status line and the email."""


def log(message):
    print(message, flush=True)


# --- Decisions, kept free of the network so they can be tested ---------------

def feed_tag(last_modified, recipe):
    """The image tag for a feed, from its Last-Modified header."""
    stamp = parsedate_to_datetime(last_modified).astimezone(datetime.timezone.utc)
    return "feed-%s-%s" % (stamp.strftime("%Y%m%dT%H%M%SZ"), recipe)


def is_current(running_tag, wanted_tag):
    """True when the running image already holds this feed and recipe. A forced
    rebuild carries a further suffix and still counts."""
    return running_tag == wanted_tag or running_tag.startswith(wanted_tag + "-")


def days_until(yyyymmdd, today):
    if not yyyymmdd or len(yyyymmdd) != 8 or not yyyymmdd.isdigit():
        return None
    return (datetime.date(int(yyyymmdd[:4]), int(yyyymmdd[4:6]), int(yyyymmdd[6:])) - today).days


def plan_problem(response):
    """Why a plan answer is not good enough to go live; empty when it is."""
    if response.get("errors"):
        return "the trip planner rejected the query: %s" % response["errors"][0].get("message", "")
    plan = (response.get("data") or {}).get("plan")
    if not plan:
        return "the answer holds no plan"
    codes = [error.get("code") for error in plan.get("routingErrors") or []]
    if codes:
        return "routing error %s" % ", ".join(str(code) for code in codes)
    transit = [leg for itinerary in plan.get("itineraries") or [] for leg in itinerary.get("legs") or [] if leg.get("transitLeg")]
    if not transit:
        return "no itinerary uses transit"
    unnamed = [leg for leg in transit if not ((leg.get("route") or {}).get("shortName") or "").strip()]
    if unnamed:
        return "%d of %d transit legs have no route short name" % (len(unnamed), len(transit))
    return ""


def tags_to_remove(tags, keep, keep_newest=KEEP_IMAGES):
    """Trip planner image tags that can go: all but the newest few by feed
    date and the ones named in keep. Tags not made by the build are left."""
    feed_tags = sorted(tag for tag in tags if tag.startswith("feed-"))
    kept = set(feed_tags[-keep_newest:]) | set(keep)
    return [tag for tag in feed_tags if tag not in kept]


# --- Plumbing -------------------------------------------------------------------

def http(method, url, headers=None, body=None, timeout=60):
    data = body
    headers = dict(headers or {})
    if body is not None and not isinstance(body, bytes):
        data = json.dumps(body).encode()
        headers.setdefault("Content-Type", "application/json")
    request = urllib.request.Request(url, data=data, method=method, headers=headers)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            return response.status, response.headers, response.read()
    except urllib.error.HTTPError as error:
        return error.code, error.headers, error.read()


def run(command, secret_input=None, what=None):
    """Runs a tool and returns its output; a failure names the tool and shows
    the end of what it said."""
    result = subprocess.run(command, input=secret_input, capture_output=True, text=True)
    if result.returncode != 0:
        tail = " ".join((result.stderr or result.stdout or "").split())[-400:]
        raise Failure("%s failed: %s" % (what or command[0], tail))
    return result.stdout


def peak_memory_mib():
    for path in ("/sys/fs/cgroup/memory.peak", "/sys/fs/cgroup/memory/memory.max_usage_in_bytes"):
        try:
            with open(path) as handle:
                return round(int(handle.read().strip()) / 1048576)
        except (OSError, ValueError):
            continue
    return None


# --- Azure ----------------------------------------------------------------------

_arm_token = {}


def arm_token():
    """A token for Azure's management API, as the job's managed identity.
    ARM_TOKEN replaces it when the script is run by hand outside Azure."""
    if os.environ.get("ARM_TOKEN"):
        return os.environ["ARM_TOKEN"]
    if _arm_token.get("expires", 0) > time.time() + 300:
        return _arm_token["value"]
    query = urllib.parse.urlencode({
        "resource": ARM + "/", "api-version": "2019-08-01", "client_id": os.environ["AZURE_CLIENT_ID"]})
    status, _, body = http("GET", os.environ["IDENTITY_ENDPOINT"] + "?" + query,
                           {"X-IDENTITY-HEADER": os.environ["IDENTITY_HEADER"]})
    if status != 200:
        raise Failure("no token for the job's identity (HTTP %s): %s" % (status, body[:200].decode(errors="replace")))
    token = json.loads(body)
    _arm_token.update(value=token["access_token"], expires=int(token["expires_on"]))
    return _arm_token["value"]


def arm(method, path, body=None):
    status, headers, raw = http(method, "%s%s?api-version=%s" % (ARM, path, ARM_API),
                                {"Authorization": "Bearer " + arm_token()}, body, timeout=120)
    return status, (json.loads(raw) if raw else {})


def get_app(app_id):
    status, app = arm("GET", app_id)
    if status != 200:
        raise Failure("could not read the trip planner app (HTTP %s): %s" % (status, json.dumps(app)[:300]))
    return app


def public_url(app):
    ingress = app["properties"]["configuration"]["ingress"]
    domains = ingress.get("customDomains") or []
    return "https://" + (domains[0]["name"] if domains else ingress["fqdn"])


def serving_java_options(app):
    """The Java settings production runs with, so the check here is a fair one."""
    for entry in app["properties"]["template"]["containers"][0].get("env") or []:
        if entry.get("name") == "JAVA_TOOL_OPTIONS" and entry.get("value"):
            return [option for option in entry["value"].split() if not option.startswith("-javaagent")]
    return ["-Xmx1400m", "-Xmn220m", "-XX:MetaspaceSize=128m"]


def set_image(app_id, image, suffix, wait_minutes=10):
    """Changes the app's image, which makes a new revision, and waits until
    Azure has made it the one that serves. Only the template is sent: the
    domain, the scale rules and everything else stay as they are."""
    app = get_app(app_id)
    previous = app["properties"].get("latestReadyRevisionName")
    template = {key: value for key, value in copy.deepcopy(app["properties"]["template"]).items() if value is not None}
    template["containers"][0]["image"] = image
    template["revisionSuffix"] = suffix
    status, answer = arm("PATCH", app_id, {"properties": {"template": template}})
    if status not in (200, 202):
        raise Failure("Azure refused the change of image (HTTP %s): %s" % (status, json.dumps(answer)[:400]))
    revision = "%s--%s" % (app["name"], suffix)
    deadline = time.time() + wait_minutes * 60
    while time.time() < deadline:
        time.sleep(10)
        properties = get_app(app_id)["properties"]
        if properties.get("latestReadyRevisionName") == revision and properties.get("provisioningState") == "Succeeded":
            break
        if properties.get("provisioningState") == "Failed":
            raise Failure("Azure could not start revision %s" % revision)
    else:
        raise Failure("revision %s was not ready after %d minutes" % (revision, wait_minutes))
    # The old revision answers for a little longer; wait until it has stopped,
    # so that the check which follows asks the new one.
    for _ in range(18):
        if not previous or previous == revision:
            break
        code, old = arm("GET", "%s/revisions/%s" % (app_id, previous))
        if code != 200 or not (old.get("properties") or {}).get("active"):
            break
        time.sleep(10)
    return revision


# --- Registry -------------------------------------------------------------------

def registry_login(registry):
    """Signs crane in to the registry as the job's identity."""
    token = os.environ.get("ACR_REFRESH_TOKEN")
    if not token:
        form = urllib.parse.urlencode({"grant_type": "access_token", "service": registry, "access_token": arm_token()})
        status, _, body = http("POST", "https://%s/oauth2/exchange" % registry,
                               {"Content-Type": "application/x-www-form-urlencoded"}, form.encode())
        if status != 200:
            raise Failure("the registry refused the job's identity (HTTP %s)" % status)
        token = json.loads(body)["refresh_token"]
    run(["crane", "auth", "login", registry, "-u", "00000000-0000-0000-0000-000000000000", "--password-stdin"],
        secret_input=token, what="signing in to the registry")


def image_labels(reference):
    try:
        config = json.loads(run(["crane", "config", reference]))
    except (Failure, ValueError):
        return None
    return (config.get("config") or {}).get("Labels") or {}


def publish_image(graph, base_image, reference, labels):
    """Adds the graph to the base image as one more layer, the way the
    Dockerfile's COPY does, and pushes the result."""
    layer = os.path.join(WORK, "graph-layer.tar.gz")
    with gzip.open(layer, "wb", compresslevel=6) as compressed:
        with tarfile.open(fileobj=compressed, mode="w") as archive:
            entry = archive.gettarinfo(graph, arcname="var/opentripplanner/graph.obj")
            entry.uid = entry.gid = 0
            entry.uname = entry.gname = "root"
            entry.mode = 0o644
            with open(graph, "rb") as handle:
                archive.addfile(entry, handle)
    size_mb = round(os.path.getsize(layer) / 1048576)
    run(["crane", "append", "--base", base_image, "--new_layer", layer, "--new_tag", reference], what="adding the graph to the image")
    command = ["crane", "mutate", reference, "--tag", reference]
    for name, value in labels.items():
        command += ["--label", "%s%s=%s" % (LABEL, name, value)]
    run(command, what="labelling the image")
    os.remove(layer)
    return size_mb


def prune_images(registry, repository, keep_tags):
    """Removes old trip planner images. Uses a registry token that can read
    and delete in this one repository and nowhere else; without it, nothing
    is removed. Returns the tags removed."""
    user, password = os.environ.get("PRUNE_USER"), os.environ.get("PRUNE_PASSWORD")
    if not user or not password:
        return []
    run(["crane", "auth", "login", registry, "-u", user, "--password-stdin"], secret_input=password,
        what="signing in to the registry to remove old images")
    name = "%s/%s" % (registry, repository)
    tags = run(["crane", "ls", name]).split()
    digest = {tag: run(["crane", "digest", "%s:%s" % (name, tag)]).strip() for tag in tags}
    doomed = tags_to_remove(tags, keep_tags)
    kept_digests = {digest[tag] for tag in tags if tag not in doomed}
    removed = []
    for tag in doomed:
        if digest[tag] in kept_digests:
            continue
        # An image built by Docker Desktop is a list of manifests; remove its
        # members too, or their layers stay behind.
        manifest = json.loads(run(["crane", "manifest", "%s@%s" % (name, digest[tag])]))
        run(["crane", "delete", "%s@%s" % (name, digest[tag])], what="removing %s" % tag)
        for member in manifest.get("manifests") or []:
            subprocess.run(["crane", "delete", "%s@%s" % (name, member["digest"])], capture_output=True)
        removed.append(tag)
    return removed


# --- Feed -----------------------------------------------------------------------

def published_last_modified(feed_url):
    status, headers, _ = http("HEAD", feed_url, timeout=60)
    if status != 200 or not headers.get("Last-Modified"):
        raise Failure("could not read the MBTA feed's publication time (HTTP %s)" % status)
    return headers["Last-Modified"]


def download_feed(feed_url, path):
    request = urllib.request.Request(feed_url)
    with urllib.request.urlopen(request, timeout=300) as response, open(path, "wb") as out:
        last_modified = response.headers.get("Last-Modified")
        while True:
            block = response.read(1 << 20)
            if not block:
                break
            out.write(block)
    if not last_modified:
        raise Failure("the MBTA feed came without a publication time")
    with zipfile.ZipFile(path) as archive:
        info = next(csv.DictReader(io.StringIO(archive.read("feed_info.txt").decode("utf-8-sig"))))
    return last_modified, info["feed_start_date"], info["feed_end_date"]


def name_routes(feed):
    """Gives a short name to routes without one. A clash between a new name
    and another route's stops the run here, before anything is built."""
    output = run([sys.executable, SHORT_NAMES, feed], what="naming the routes")
    log(output.strip())
    first = output.splitlines()[0] if output else ""
    # "route_short_names: 28 of 384 routes had no short name"
    words = first.split()
    return int(words[1]) if len(words) > 1 and words[1].isdigit() else None


# --- Graph and check --------------------------------------------------------------

def build_graph(directory, heap):
    started = time.time()
    process = subprocess.Popen(["java", "-Xmx" + heap] + JAVA + [directory, "--build", "--save"],
                               stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    tail = []
    shown = 0
    for line in process.stdout:
        line = line.rstrip()
        tail = (tail + [line])[-15:]
        if "Graph built" in line or "Graph written" in line or "OutOfMemory" in line or " ERROR " in line or (" WARN " in line and shown < 30):
            shown += 1
            log(line[:300])
    if process.wait() != 0 or not os.path.exists(os.path.join(directory, "graph.obj")):
        raise Failure("the graph build failed: %s" % " ".join(" ".join(tail).split())[-400:])
    return round(time.time() - started)


def ask(base_url, query, variables=None, timeout=90):
    status, _, body = http("POST", base_url + "/otp/gtfs/v1", body={"query": query, "variables": variables or {}}, timeout=timeout)
    if status != 200:
        return {"errors": [{"message": "HTTP %s" % status}]}
    return json.loads(body)


def wait_until_healthy(base_url, seconds, process=None):
    deadline = time.time() + seconds
    while time.time() < deadline:
        if process is not None and process.poll() is not None:
            return False
        try:
            if http("GET", base_url + "/otp/actuators/health", timeout=10)[0] == 200:
                return True
        except OSError:
            pass
        time.sleep(3)
    return False


def check_plans(base_url, today):
    """Plans each trip for 08:30 today and a week from today. Returns the
    problems found, as sentences; none means the schedule is usable."""
    problems = []
    for day in (today, today + datetime.timedelta(days=MINIMUM_DAYS_AHEAD)):
        for name, origin, destination in TRIPS:
            try:
                answer = ask(base_url, PLAN_QUERY, {
                    "from": {"lat": origin[0], "lon": origin[1]}, "to": {"lat": destination[0], "lon": destination[1]},
                    "date": day.strftime("%m-%d-%Y"), "time": "8:30 AM"})
                problem = plan_problem(answer)
            except (OSError, ValueError) as error:
                problem = "no answer (%s)" % error
            log("  plan %s, %s 08:30: %s" % (name, day.isoformat(), problem or "transit found"))
            if problem:
                problems.append("%s on %s: %s" % (name, day.isoformat(), problem))
    return problems


def check_graph_here(directory, java_options, today):
    """Runs the trip planner on the new graph inside this job and plans real
    trips on it. Nothing outside the job has changed yet."""
    for name in ("otp-config.json", "router-config.json"):
        with open(os.path.join(CONFIG_DIR, name), "rb") as source, open(os.path.join(directory, name), "wb") as target:
            target.write(source.read())
    log_path = os.path.join(WORK, "check-server.log")
    with open(log_path, "w") as server_log:
        process = subprocess.Popen(["java"] + java_options + JAVA + [directory, "--load", "--serve"],
                                   stdout=server_log, stderr=subprocess.STDOUT)
        try:
            started = time.time()
            if not wait_until_healthy("http://127.0.0.1:8080", 300, process):
                with open(log_path) as handle:
                    tail = " ".join(handle.read().split())[-400:]
                raise Failure("the trip planner did not start on the new graph with production's settings (%s): %s"
                              % (" ".join(java_options), tail))
            log("check: trip planner started on the new graph in %d s" % (time.time() - started))
            problems = check_plans("http://127.0.0.1:8080", today)
        finally:
            process.terminate()
            try:
                process.wait(timeout=60)
            except subprocess.TimeoutExpired:
                process.kill()
    if problems:
        raise Failure("the new graph failed its check before anything was published: " + "; ".join(problems))


# --- The run ------------------------------------------------------------------------

def refresh(status, force, measure, rehearse_put_back=False):
    from zoneinfo import ZoneInfo
    today = datetime.datetime.now(ZoneInfo("America/New_York")).date()  # feed dates are service dates in Boston
    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y%m%d%H%M%S")
    feed_url = os.environ.get("FEED_URL", "https://cdn.mbta.com/MBTA_GTFS.zip")
    recipe = os.environ.get("RECIPE", "measure")
    registry = os.environ.get("REGISTRY", "")
    repository = os.environ.get("IMAGE_REPOSITORY", "oba-mbta-otp")
    app_id = os.environ.get("APP_RESOURCE_ID", "")
    os.makedirs(WORK, exist_ok=True)

    java_options = ["-Xmx1400m", "-Xmn220m", "-XX:MetaspaceSize=128m"]
    running_end = None
    if not measure:
        app = get_app(app_id)
        running_image = app["properties"]["template"]["containers"][0]["image"]
        java_options = serving_java_options(app)
        registry_login(registry)
        running_labels = image_labels(running_image) or {}
        running_end = running_labels.get(LABEL + "feed-end-date")
        status.update(running_image=running_image, feed_end_date=running_end, days_left=days_until(running_end, today))

        published = published_last_modified(feed_url)
        status["published_last_modified"] = published
        wanted = feed_tag(published, recipe)
        if is_current(running_image.rsplit(":", 1)[-1], wanted) and not force:
            status.update(ok=True, result="unchanged")
            return

    # A new feed, a new recipe, or a rebuild that was asked for.
    feed = os.path.join(WORK, "mbta.gtfs.zip")
    published, feed_start, feed_end = download_feed(feed_url, feed)
    status.update(published_last_modified=published, new_feed_start_date=feed_start, new_feed_end_date=feed_end)
    log("feed published %s, covers %s to %s" % (published, feed_start, feed_end))
    tag = feed_tag(published, recipe) + ("-r" + stamp if force else "")
    reference = "%s/%s:%s" % (registry, repository, tag)

    if (days_until(feed_start, today) or 0) > 0:
        # Going live with it would leave today without transit.
        status.update(ok=True, result="waiting", reason="The published feed starts on %s; the trip planner stays on its current schedule until then." % feed_start)
        return
    days_covered = days_until(feed_end, today)
    if days_covered is None or days_covered < MINIMUM_DAYS_AHEAD:
        raise Failure("the published feed ends on %s, less than %d days from today; not published" % (feed_end, MINIMUM_DAYS_AHEAD))
    if running_end and feed_end < running_end:
        status["note"] = "The new schedule ends on %s, earlier than the one it replaces (%s)." % (feed_end, running_end)

    already_built = (not measure) and (not force) and image_labels(reference) is not None
    if already_built:
        log("%s is already in the registry; not building it again" % reference)
    else:
        status["routes_named"] = name_routes(feed)
        graph_dir = os.path.join(WORK, "graph")
        os.makedirs(graph_dir, exist_ok=True)
        os.replace(feed, os.path.join(graph_dir, "mbta.gtfs.zip"))  # OpenTripPlanner wants "gtfs" in the name
        shutil.copyfile(STREETS, os.path.join(graph_dir, "boston.osm.pbf"))
        with open(os.path.join(CONFIG_DIR, "otp-config.json"), "rb") as source, open(os.path.join(graph_dir, "otp-config.json"), "wb") as target:
            target.write(source.read())
        status["build_seconds"] = build_graph(graph_dir, os.environ.get("BUILD_HEAP", "6g"))
        status["build_peak_memory_mib"] = peak_memory_mib()
        log("graph built in %s s, peak memory %s MiB" % (status["build_seconds"], status["build_peak_memory_mib"]))

        serve_dir = os.path.join(WORK, "serve")
        os.makedirs(serve_dir, exist_ok=True)
        graph = os.path.join(serve_dir, "graph.obj")
        os.replace(os.path.join(graph_dir, "graph.obj"), graph)
        status["graph_mb"] = round(os.path.getsize(graph) / 1048576)
        check_graph_here(serve_dir, java_options, today)

        if measure:
            status.update(ok=True, result="measured", peak_memory_mib=peak_memory_mib())
            return
        status["image_layer_mb"] = publish_image(graph, os.environ["BASE_IMAGE"], reference, {
            "feed-last-modified": published, "feed-start-date": feed_start, "feed-end-date": feed_end,
            "route-short-names": "yes", "built-by": "refresh-job"})
        log("pushed %s" % reference)

    # Nothing has changed for riders until here.
    status["previous_image"] = running_image
    try:
        revision = set_image(app_id, reference, "r" + stamp)
        log("revision %s is serving; checking the public address" % revision)
        address = public_url(app)
        if not wait_until_healthy(address, 300):
            raise Failure("the public address did not answer after the change")
        problems = check_plans(address, today)
        if problems:
            raise Failure("the public address failed its check after the change: " + "; ".join(problems))
        if rehearse_put_back:
            raise Failure("REHEARSAL: the check after the change passed and was treated as failed")
    except Failure as failure:
        try:
            set_image(app_id, running_image, "b" + stamp)
        except Failure as second:
            status["put_back"] = "failed"
            raise Failure("%s. Putting the previous image back ALSO FAILED (%s): the trip planner needs attention now." % (failure, second))
        status["put_back"] = True
        raise Failure("%s. The previous image was put back: the trip planner is on its OLD timetable, which ends %s."
                      % (failure, running_end or "on an unknown date"))

    status.update(ok=True, result="updated", running_image=reference, feed_end_date=feed_end, days_left=days_until(feed_end, today))
    try:
        status["images_removed"] = prune_images(registry, repository, {tag, running_image.rsplit(":", 1)[-1]})
    except Failure as failure:
        # The schedule is live; a registry that was not tidied is not a failed run.
        status["note"] = (status.get("note", "") + " Old images were not removed: %s." % failure).strip()


def main():
    arguments = {argument.lower() for argument in sys.argv[1:]}
    rehearse = "rehearse-put-back" in arguments
    force = rehearse or "force" in arguments or os.environ.get("FORCE", "").lower() == "true"
    measure = "measure" in arguments
    status = {"ok": False, "result": "failed", "forced": force}
    if rehearse:
        status["rehearsal"] = True
    try:
        refresh(status, force, measure, rehearse)
    except Failure as failure:
        status["reason"] = str(failure)
    except Exception as error:  # the status line must be printed whatever happens
        import traceback
        traceback.print_exc()
        status["reason"] = "unexpected %s: %s" % (type(error).__name__, error)
    status["peak_memory_mib"] = peak_memory_mib()
    # Measuring is not a scheduled run and must not reach the alert.
    print("%s %s" % ("OTP_REFRESH_MEASURE" if measure else MARKER, json.dumps(status)), flush=True)
    return 0 if status["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
