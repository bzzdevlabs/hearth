import datetime
import re


def _is_business_day(day, holidays):
    return day.weekday() < 5 and day not in holidays


def business_days_between(start, end, holidays=()):
    if end < start:
        raise ValueError("end before start")
    holidays = set(holidays)
    count, day = 0, start
    while day < end:
        if _is_business_day(day, holidays):
            count += 1
        day += datetime.timedelta(days=1)
    return count


def _month_end(year, month):
    nxt = datetime.date(year + 1, 1, 1) if month == 12 else datetime.date(year, month + 1, 1)
    return nxt - datetime.timedelta(days=1)


def parse_period(text):
    m = re.fullmatch(r"(\d{4})-(Q[1-4]|\d{2})", text if isinstance(text, str) else "")
    if not m:
        raise ValueError(f"bad period: {text!r}")
    year, rest = int(m.group(1)), m.group(2)
    if rest.startswith("Q"):
        first_month = 3 * int(rest[1]) - 2
        return datetime.date(year, first_month, 1), _month_end(year, first_month + 2)
    month = int(rest)
    if not 1 <= month <= 12:
        raise ValueError(f"bad month: {text!r}")
    return datetime.date(year, month, 1), _month_end(year, month)


def add_business_days(start, n, holidays=()):
    holidays = set(holidays)
    day = start
    while not _is_business_day(day, holidays):
        day += datetime.timedelta(days=1)
    while n > 0:
        day += datetime.timedelta(days=1)
        if _is_business_day(day, holidays):
            n -= 1
    return day
