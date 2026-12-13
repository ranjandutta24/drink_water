"""Run: python3 tool/ledgercheck.py  (try TZ=Europe/London too).

A line-by-line Python port of StepLedger.record / distribute, exercised on the
cases that matter: first reading, reboots, midnight, glitches, and the claim in
the PERSIST_EVERY_MS comment that throttled writes can neither lose nor double
count steps when the process dies with memory ahead of disk.
"""
import copy
import random
from datetime import datetime, timedelta

PERSIST_EVERY_MS = 15_000
MAX_PER_MIN = 200
ALLOWANCE = 1000
MIN = 60_000
H = 3_600_000


def ms(dt):
    return int(dt.timestamp() * 1000)


def day_key(millis):
    return datetime.fromtimestamp(millis / 1000).strftime('%Y-%m-%d')


def start_of_next_day(millis):
    d = datetime.fromtimestamp(millis / 1000)
    d = datetime(d.year, d.month, d.day) + timedelta(days=1)
    return ms(d)


def distribute(days, delta, frm, to):
    if to <= frm or day_key(frm) == day_key(to):
        days[day_key(to)] = days.get(day_key(to), 0) + delta
        return
    span = float(to - frm)
    cursor, remaining, guard = frm, delta, 1102
    while cursor < to and guard > 0:
        guard -= 1
        boundary = start_of_next_day(cursor)
        seg_end = boundary if boundary < to else to
        if seg_end >= to:
            share = remaining
        else:
            # Kotlin Math.round(double) rounds half up.
            share = min(max(int(delta * ((seg_end - cursor) / span) + 0.5), 0), remaining)
        if share > 0:
            days[day_key(cursor)] = days.get(day_key(cursor), 0) + share
        remaining -= share
        cursor = seg_end
    if remaining > 0:
        days[day_key(to)] = days.get(day_key(to), 0) + remaining


class Ledger:
    """memory = cached State; disk = what the prefs file holds."""

    def __init__(self):
        self.disk = None
        self.memory = None
        self.persisted_at = 0

    def state(self):
        if self.memory is None:
            self.memory = copy.deepcopy(self.disk) or {'counter': -1, 'boot': -1, 'at': 0, 'days': {}}
        return self.memory

    def write(self, now):
        self.disk = copy.deepcopy(self.memory)
        self.persisted_at = now

    def record(self, counter, boot, now, durable=False):
        s = self.state()
        if s['counter'] < 0:
            s.update(counter=counter, boot=boot, at=now)
            self.write(now)
            return
        rebooted = (boot >= 0 and s['boot'] >= 0 and boot != s['boot']) or counter < s['counter']
        delta = counter if rebooted else counter - s['counter']
        minutes = max((now - s['at']) // MIN, 1)
        if delta < 0 or delta > ALLOWANCE + minutes * MAX_PER_MIN:
            delta = 0
        day_changed = day_key(s['at']) != day_key(now)
        if delta > 0:
            distribute(s['days'], delta, s['at'], now)
        s.update(counter=counter, boot=boot, at=now)
        if durable or rebooted or day_changed or now - self.persisted_at >= PERSIST_EVERY_MS:
            self.write(now)

    def die(self):
        """The process is killed: memory is gone, disk survives."""
        self.memory = None
        self.persisted_at = 0


def total(days):
    return sum(days.values())


def main():
    base = ms(datetime(2026, 12, 13, 9, 0))

    # 1. The first reading only sets the baseline: weeks of pre-install steps
    #    on the counter must not land on today.
    led = Ledger()
    led.record(48_211, 3, base)
    assert total(led.state()['days']) == 0
    led.record(48_311, 3, base + 2 * MIN)
    assert led.state()['days'] == {'2026-12-13': 100}
    print('first reading sets the baseline; the next 100 steps count')

    # 2. Reboot: counter restarts at zero and the boot count changes. Everything
    #    on the counter after boot is new.
    led.record(250, 4, base + 30 * MIN)
    assert led.state()['days']['2026-12-13'] == 350, led.state()['days']
    # And on Android 6 with no boot count, a backwards counter means the same.
    led2 = Ledger()
    led2.record(9000, -1, base)
    led2.record(40, -1, base + 10 * MIN)
    assert led2.state()['days'] == {'2026-12-13': 40}
    print('a reboot counts the post-boot counter in full, with or without BOOT_COUNT')

    # 3. Midnight: a span 23:50 -> 00:10 splits evenly, nothing lost to rounding.
    led = Ledger()
    t0 = ms(datetime(2026, 12, 13, 23, 50))
    led.record(1000, 1, t0)
    led.record(1601, 1, t0 + 20 * MIN)
    d = led.state()['days']
    assert d == {'2026-12-13': 301, '2026-12-14': 300} or d == {'2026-12-13': 300, '2026-12-14': 301}, d
    assert total(d) == 601
    # Multi-day gap: proportional over three calendar days, total preserved.
    led.record(1601 + 5000, 1, t0 + 20 * MIN + 50 * H)
    assert total(led.state()['days']) == 5601
    print('midnight splits in proportion and the total is exact:', led.state()['days'])

    # 4. Glitch: a jump far beyond 200/min for the elapsed time is dropped, and
    #    the baseline moves so the next real reading is measured from there.
    led = Ledger()
    led.record(100, 1, base)
    led.record(100 + 2_000_000, 1, base + 1 * MIN)
    assert total(led.state()['days']) == 0
    led.record(100 + 2_000_050, 1, base + 2 * MIN)
    assert total(led.state()['days']) == 50
    print('a sensor glitch is dropped without poisoning the next reading')

    # 5. DST: Europe/London is not the sandbox zone, so check the key logic on
    #    the local calendar only — start_of_next_day must always land on 00:00.
    t = base
    for _ in range(400):
        nxt = start_of_next_day(t)
        assert datetime.fromtimestamp(nxt / 1000).strftime('%H:%M') == '00:00'
        t = nxt + 5 * H
    print('day boundaries are local midnights across 400 consecutive days')

    # 6. The throttling claim. Random walks, random kills, random reboots. Ground
    #    truth is the sum of real step increments; the ledger must equal it except
    #    for steps taken between the last write and a reboot that followed a kill
    #    (the documented 15-second exposure), which the model tracks separately.
    random.seed(20261213)
    worst = 0
    for trial in range(3000):
        led = Ledger()
        now = base
        counter, boot = random.randint(0, 50_000), 7
        led.record(counter, boot, now)
        truth = 0
        exposed = 0
        for _ in range(random.randint(5, 120)):
            now += random.randint(1_000, 40_000)
            event = random.random()
            if event < 0.06:
                led.die()
                if random.random() < 0.5:
                    # Rebooted while dead: the counter restarts, so whatever the
                    # disk baseline had not yet absorbed is gone with the old
                    # counter. Measured from the disk itself rather than tracked,
                    # because a kill *without* a reboot loses nothing — the steps
                    # are still on the counter — and stays exposed until a write.
                    disk = led.disk
                    if disk['boot'] == boot and disk['counter'] <= counter:
                        exposed += counter - disk['counter']
                    counter, boot = 0, boot + 1
                continue
            step = random.randint(0, 60)
            counter += step
            truth += step
            led.record(counter, boot, now)
        # The next reading, whenever it comes: a kill with no reboot loses
        # nothing, because the steps are still on the hardware counter.
        led.record(counter, boot, now + 1_000)
        counted = total(led.state()['days'])
        # Exact: never double counted, and the only loss is the documented one —
        # steps not yet on disk when a kill was followed by a reboot.
        assert counted == truth - exposed, (trial, counted, truth, exposed)
        worst = max(worst, exposed)
    print('3000 random lifetimes with kills and reboots: the count is exact '
          'apart from steps inside the write window before a reboot '
          f'(worst case {worst} steps in one lifetime)')


main()
