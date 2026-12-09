"""Drop stops outside Finland, and every trip that touches one, from a GTFS dir in place.

Valhalla cannot connect transit stops that lie outside the OSM extract
(e.g. Tallinn ferry terminals), and its tile build can crash on them.
Usage: python3 filter_foreign_stops.py <gtfs_dir>
"""
import csv
import os
import sys

# Generous bounding box around Finland, including Åland.
MIN_LAT, MAX_LAT = 59.6, 70.2
MIN_LON, MAX_LON = 19.0, 31.7


def inside(lat, lon):
    return MIN_LAT <= lat <= MAX_LAT and MIN_LON <= lon <= MAX_LON


def read(d, name):
    path = os.path.join(d, name)
    if not os.path.exists(path):
        return None, []
    with open(path, encoding="utf-8-sig", newline="") as fh:
        reader = csv.DictReader(fh)
        return reader.fieldnames, list(reader)


def write(d, name, fields, rows):
    with open(os.path.join(d, name), "w", encoding="utf-8", newline="") as fh:
        writer = csv.DictWriter(fh, fieldnames=fields)
        writer.writeheader()
        writer.writerows(rows)


def main(d):
    stop_fields, stops = read(d, "stops.txt")
    bad = set()
    for s in stops:
        try:
            if not inside(float(s["stop_lat"]), float(s["stop_lon"])):
                bad.add(s["stop_id"])
        except (KeyError, ValueError):
            continue
    # Child stops of a removed parent station go too.
    bad |= {s["stop_id"] for s in stops if s.get("parent_station") in bad}
    if not bad:
        return

    st_fields, stop_times = read(d, "stop_times.txt")
    bad_trips = {r["trip_id"] for r in stop_times if r["stop_id"] in bad}

    write(d, "stops.txt", stop_fields, [s for s in stops if s["stop_id"] not in bad])
    write(d, "stop_times.txt", st_fields, [r for r in stop_times if r["trip_id"] not in bad_trips])
    fields, trips = read(d, "trips.txt")
    write(d, "trips.txt", fields, [t for t in trips if t["trip_id"] not in bad_trips])
    for name in ("transfers.txt", "pathways.txt"):
        fields, rows = read(d, name)
        if fields:
            write(d, name, fields, [r for r in rows
                                    if r.get("from_stop_id") not in bad and r.get("to_stop_id") not in bad])
    print(f"{os.path.basename(os.path.normpath(d))}: removed {len(bad)} foreign stops, {len(bad_trips)} trips")


if __name__ == "__main__":
    main(sys.argv[1])
