#!/usr/bin/env python3
"""Helpers for live.sh that are awkward in zsh. Run with python3 -I.

  live.py times <YYYY-MM-DD or ""> <HH:MM> <weekday 1-7> <live tz> <audience tz> <minutes>
      When the live is: the given date, or else the next <weekday> whose <HH:MM> in <live tz> is still ahead.
      Prints JSON: start/end (RFC 3339 with offset, live tz), start_utc/end_utc, epoch, date (live tz),
      day_min/day_max (that whole day in the live tz, for calendar searches), and the human strings
      when_live ("Tue 1 Dec 2026, 11:00 (America/Vancouver)"), when_audience ("20:00 in Chisinau") and date_ro/time_ro (audience tz, Romanian: "marți, 1 decembrie", "21:00").

  live.py diff <current json> <wanted json>
      Both are flat objects of comparable fields. Prints the fields that differ (multi-line text as a diff)
      and exits 1 if any differ, 0 if they're the same. Times are compared as instants, text after
      turning Calendar HTML into plain text and trimming whitespace. A field missing from <wanted> is ignored.
"""
import difflib
import html
import json
import re
import sys
from datetime import date, datetime, timedelta
from zoneinfo import ZoneInfo

WEEKDAYS_RO = ["luni", "marți", "miercuri", "joi", "vineri", "sâmbătă", "duminică"]
MONTHS_RO = ["ianuarie", "februarie", "martie", "aprilie", "mai", "iunie", "iulie", "august",
             "septembrie", "octombrie", "noiembrie", "decembrie"]


def times(day, hhmm, weekday, live_tz, audience_tz, minutes):
    tz = ZoneInfo(live_tz)
    hour, minute = map(int, hhmm.split(":"))
    now = datetime.now(tz)
    if day:
        start = datetime.combine(date.fromisoformat(day), datetime.min.time(), tz).replace(hour=hour, minute=minute)
    else:
        start = now.replace(hour=hour, minute=minute, second=0, microsecond=0)
        start += timedelta(days=(int(weekday) - start.isoweekday()) % 7)
        if start <= now:
            start += timedelta(days=7)
    end = start + timedelta(minutes=int(minutes))
    day_start = start.replace(hour=0, minute=0)
    aud = start.astimezone(ZoneInfo(audience_tz))
    utc = lambda d: d.astimezone(ZoneInfo("UTC")).strftime("%Y-%m-%dT%H:%M:%SZ")
    print(json.dumps({
        "start": start.isoformat(), "end": end.isoformat(),
        "start_utc": utc(start), "end_utc": utc(end),
        "epoch": int(start.timestamp()), "date": start.date().isoformat(),
        "day_min": utc(day_start), "day_max": utc(day_start + timedelta(days=1)),
        "when_live": start.strftime("%a %-d %b %Y, %H:%M") + f" ({live_tz})",
        "when_audience": aud.strftime("%H:%M") + f" in {audience_tz.split('/')[-1]}",
        "date_ro": f"{WEEKDAYS_RO[aud.weekday()]}, {aud.day} {MONTHS_RO[aud.month - 1]}",
        "time_ro": aud.strftime("%H:%M"),
        "in_past": start <= now,
    }, ensure_ascii=False))


def as_text(value):
    if value is None:
        return ""
    if isinstance(value, (list, dict)):
        return json.dumps(value, ensure_ascii=False, sort_keys=True)
    text = str(value)
    if re.search(r"<(br|a |/a>|p>|/p>|div|/div>|b>|i>|u>|span)", text):    # Calendar keeps edits made in its UI as HTML
        text = re.sub(r"<br\s*/?>|</p>|</div>", "\n", text)
        text = re.sub(r"<[^>]+>", "", text)
        text = html.unescape(text)
    return "\n".join(line.rstrip() for line in text.strip().splitlines())


def as_instant(value):
    try:
        return datetime.fromisoformat(str(value).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def diff(current, wanted):
    current, wanted = json.loads(current), json.loads(wanted)
    changed = False
    for key, new in wanted.items():
        old = current.get(key)
        a, b = as_instant(old), as_instant(new)
        if a is not None and b is not None:
            if a == b:
                continue
        elif as_text(old) == as_text(new):
            continue
        changed = True
        old_t, new_t = as_text(old), as_text(new)
        if "\n" in old_t or "\n" in new_t:
            print(f"  {key}:")
            for line in difflib.unified_diff(old_t.splitlines(), new_t.splitlines(), lineterm="", n=1):
                if not line.startswith(("---", "+++")):
                    print(f"    {line}")
        else:
            print(f"  {key}: {old_t or '(empty)'}  →  {new_t or '(empty)'}")
    sys.exit(1 if changed else 0)


if __name__ == "__main__":
    command, args = sys.argv[1], sys.argv[2:]
    if command == "times":
        times(*args)
    elif command == "diff":
        diff(*args)
    else:
        sys.exit(f"Unknown command {command}")
