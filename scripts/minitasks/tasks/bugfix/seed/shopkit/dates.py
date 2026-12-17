import datetime


def _is_business_day(day, holidays):
    return day.weekday() < 6 and day not in holidays


def business_days_between(start, end, holidays=()):
    count = 0
    day = start
    while day <= end:
        if _is_business_day(day, holidays):
            count += 1
        day += datetime.timedelta(days=1)
    return count


def parse_period(text):
    year, rest = text.split("-")
    year = int(year)
    if rest.startswith("Q"):
        quarter = int(rest[1:])
        first_month = 3 * quarter - 2
        first = datetime.date(year, first_month, 1)
        last = datetime.date(year, first_month + 3, 1) - datetime.timedelta(days=1)
        return first, last
    month = int(rest)
    first = datetime.date(year, month, 1)
    last = datetime.date(year, month + 1, 1) - datetime.timedelta(days=1)
    return first, last


def add_business_days(start, n, holidays=()):
    day = start
    while n > 0:
        day += datetime.timedelta(days=1)
        if _is_business_day(day, holidays):
            n -= 1
    return day
