#!/usr/bin/env python3
"""Gives a short name to every route in a GTFS feed that has none.

The OneBusAway phone apps label a route by its short name. The MBTA leaves
the short name empty for the subway lines, commuter rail and ferries, and the
apps then fall back to the kind of vehicle ("Subway", "Rail", "Ferry").

Run by infra/image/Dockerfile on the feed before the bundle is built:

    python3 route_short_names.py mbta_gtfs.zip           # rewrites routes.txt in the zip
    python3 route_short_names.py mbta_gtfs.zip --check   # changes nothing, prints the names
    python3 route_short_names.py mbta_gtfs.zip --check --report names.csv

To change what the names look like, edit short_name_for() or OVERRIDES below
and rebuild the image (infra/scripts/Update-Bundle.ps1). Nothing else knows
the rule. Routes that already have a short name are never touched.
"""

import argparse
import csv
import io
import os
import shutil
import sys
import tempfile
import zipfile

# GTFS route_type for ferries.
FERRY = "4"

# route_id -> short name. An entry here wins over the rule.
OVERRIDES = {}


def short_name_for(route):
    """The rule. Returns the short name for a route that has none."""
    name = route["route_long_name"].strip()
    # Ferries keep their whole name: "Lynn Ferry".
    if route["route_type"].strip() == FERRY:
        return name
    # "Orange Line" -> "Orange", "Foxboro Event Service" -> "Foxboro Event".
    for ending in (" Line", " Service"):
        if name.endswith(ending):
            return name[: -len(ending)]
    return name


def assign(routes):
    """Fills empty short names in place. Returns the rows that were changed."""
    changed = []
    for route in routes:
        if route["route_short_name"].strip():
            continue
        name = OVERRIDES.get(route["route_id"]) or short_name_for(route)
        if not name:
            raise SystemExit("route %s has neither a short nor a long name" % route["route_id"])
        route["route_short_name"] = name
        changed.append(route)

    # A new name must not be one that another route of the same agency goes
    # by, whether that route had its name already or was given it just now.
    # (The MBTA's own short names repeat, for shuttles; those are left alone.)
    new_ids = {route["route_id"] for route in changed}
    for route in changed:
        key = route["route_short_name"].casefold()
        for other in routes:
            if other is route or other.get("agency_id") != route.get("agency_id"):
                continue
            if other["route_short_name"].strip().casefold() == key:
                raise SystemExit(
                    "short name %r for route %s is already used by route %s%s; change the rule or add an override"
                    % (route["route_short_name"], route["route_id"], other["route_id"],
                       " (also new)" if other["route_id"] in new_ids else ""))
    return changed


def read_routes(archive):
    raw = archive.read("routes.txt")
    text = raw.decode("utf-8-sig")
    newline = "\r\n" if "\r\n" in text else "\n"
    reader = csv.DictReader(io.StringIO(text, newline=""))
    return list(reader), reader.fieldnames, newline, raw.startswith(b"\xef\xbb\xbf")


def write_routes(routes, fieldnames, newline, bom):
    out = io.StringIO(newline="")
    writer = csv.DictWriter(out, fieldnames=fieldnames, lineterminator=newline)
    writer.writeheader()
    writer.writerows(routes)
    return (b"\xef\xbb\xbf" if bom else b"") + out.getvalue().encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("feed", help="GTFS zip file")
    parser.add_argument("--check", action="store_true", help="print the names, change nothing")
    parser.add_argument("--report", help="also write the names to this CSV file")
    args = parser.parse_args()

    with zipfile.ZipFile(args.feed) as archive:
        routes, fieldnames, newline, bom = read_routes(archive)
        changed = assign(routes)
        if not args.check:
            # Every other file is copied across untouched.
            handle, temporary = tempfile.mkstemp(suffix=".zip", dir=os.path.dirname(os.path.abspath(args.feed)))
            os.close(handle)
            with zipfile.ZipFile(temporary, "w", zipfile.ZIP_DEFLATED) as rewritten:
                for item in archive.infolist():
                    data = write_routes(routes, fieldnames, newline, bom) if item.filename == "routes.txt" else archive.read(item.filename)
                    rewritten.writestr(item, data, zipfile.ZIP_DEFLATED)

    if not args.check:
        shutil.move(temporary, args.feed)

    print("route_short_names: %d of %d routes had no short name%s" % (
        len(changed), len(routes), "" if not args.check else " (check only, nothing changed)"))
    for route in changed:
        print("  %-3s %-16s %-30s -> %s" % (route.get("agency_id", ""), route["route_id"], route["route_long_name"], route["route_short_name"]))

    if args.report:
        with open(args.report, "w", newline="", encoding="utf-8") as report:
            writer = csv.writer(report)
            writer.writerow(["agency_id", "route_id", "route_long_name", "route_type", "new_short_name", "length"])
            for route in changed:
                writer.writerow([route.get("agency_id", ""), route["route_id"], route["route_long_name"], route["route_type"],
                                 route["route_short_name"], len(route["route_short_name"])])
    return 0


if __name__ == "__main__":
    sys.exit(main())