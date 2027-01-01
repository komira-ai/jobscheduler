# =============================================================================
# timefmt.mojo: the two time spellings the client uses: an RFC 3339 time read
# off the cloud's answers (to seconds since the Unix epoch) and the time of a
# request written as `YYYY-MM-DDTHH:MM:SSZ`.
# =============================================================================


def _days_from_civil(year: Int, month: Int, day: Int) -> Int:
    """The days since 1970-01-01 of a date of the proleptic Gregorian
    calendar."""
    var y = year
    if month <= 2:
        y -= 1
    var era = y // 400
    var yoe = y - era * 400
    var shifted = month - 3
    if month <= 2:
        shifted = month + 9
    var doy = (153 * shifted + 2) // 5 + day - 1
    var doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468


def _civil_from_days(days: Int) -> Tuple[Int, Int, Int]:
    """The year, month and day of `days` since 1970-01-01."""
    var z = days + 719468
    var era = z // 146097
    var doe = z - era * 146097
    var yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    var year = yoe + era * 400
    var doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    var mp = (5 * doy + 2) // 153
    var day = doy - (153 * mp + 2) // 5 + 1
    var month = mp + 3
    if mp >= 10:
        month = mp - 9
    if month <= 2:
        year += 1
    return (year, month, day)


def _is_leap(year: Int) -> Bool:
    return (year % 4 == 0 and year % 100 != 0) or year % 400 == 0


def _days_in(year: Int, month: Int) -> Int:
    if month == 2:
        if _is_leap(year):
            return 29
        return 28
    if month == 4 or month == 6 or month == 9 or month == 11:
        return 30
    return 31


def _digits(bytes: Span[UInt8, _], at: Int, count: Int) -> Int:
    """The number the `count` digits at `at` spell, or -1 when one is not a
    digit or the text ends first."""
    if at + count > len(bytes):
        return -1
    var n = 0
    for i in range(count):
        var b = bytes[at + i]
        if b < 0x30 or b > 0x39:
            return -1
        n = n * 10 + Int(b - 0x30)
    return n


def parse_rfc3339(text: String) -> Optional[Int]:
    """The seconds since the Unix epoch of the RFC 3339 time `text`
    (`YYYY-MM-DDTHH:MM:SS`, an optional fraction, then `Z` or an offset
    `+HH:MM` or `-HH:MM`); none when `text` is not one. The result is negative
    for a time before the epoch."""
    var b = text.as_bytes()
    var n = len(b)
    if n < 20:
        return None
    var year = _digits(b, 0, 4)
    var month = _digits(b, 5, 2)
    var day = _digits(b, 8, 2)
    var hour = _digits(b, 11, 2)
    var minute = _digits(b, 14, 2)
    var second = _digits(b, 17, 2)
    if year < 0 or month < 0 or day < 0 or hour < 0 or minute < 0 or second < 0:
        return None
    if b[4] != 0x2D or b[7] != 0x2D or (b[10] != 0x54 and b[10] != 0x74) or b[13] != 0x3A or b[16] != 0x3A:
        return None
    if month < 1 or month > 12 or day < 1 or day > _days_in(year, month):
        return None
    if hour > 23 or minute > 59 or second > 59:
        return None
    var at = 19
    if b[at] == 0x2E:
        at += 1
        var start = at
        while at < n and b[at] >= 0x30 and b[at] <= 0x39:
            at += 1
        if at == start:
            return None
    if at >= n:
        return None
    var offset = 0
    if b[at] == 0x5A or b[at] == 0x7A:
        at += 1
    elif b[at] == 0x2B or b[at] == 0x2D:
        var sign = 1
        if b[at] == 0x2D:
            sign = -1
        var oh = _digits(b, at + 1, 2)
        var om = _digits(b, at + 4, 2)
        if oh < 0 or om < 0 or at + 3 >= n or b[at + 3] != 0x3A or oh > 23 or om > 59:
            return None
        offset = sign * (oh * 3600 + om * 60)
        at += 6
    else:
        return None
    if at != n:
        return None
    return Optional[Int](_days_from_civil(year, month, day) * 86400 + hour * 3600 + minute * 60 + second - offset)


def _two(n: Int) -> String:
    if n < 10:
        return "0" + String(n)
    return String(n)


def stamp(unix_seconds: Int) -> String:
    """`unix_seconds` as the cloud takes a time in a request:
    `YYYY-MM-DDTHH:MM:SSZ`, in UTC."""
    var days = unix_seconds // 86400
    var rest = unix_seconds - days * 86400
    var date = _civil_from_days(days)
    var year = String(date[0])
    while year.byte_length() < 4:
        var joined = "0" + year
        year = joined^
    return String(
        year, "-", _two(date[1]), "-", _two(date[2]), "T", _two(rest // 3600), ":", _two((rest % 3600) // 60), ":",
        _two(rest % 60), "Z",
    )
