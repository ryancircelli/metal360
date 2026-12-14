# SPDX-License-Identifier: 0BSD
"""Closed-loop route steps: drive any game by its picture and its log, not by the clock.

A .steps file is one step per line ('#' comments). Pads are the engine's script pads (hid.script verbs):

  players = 4                         number of script pads to create (header line, before the steps)
  press NAMES [ms] [pN]               tap, e.g. `press a`, `press start 150 p2`, `press lb+down`
  hold NAMES [pN] | release NAMES|all [pN] | stick l|r X Y [ms] [pN] | trigger l|r V [ms] [pN]
  sleep S                             host seconds
  wait change [BOX] [threshold=6] [timeout=30]       region differs from how it looked when the step began
  wait stable [BOX] [for=2] [threshold=1.5] [timeout=60]   region unchanged (frame to frame) for `for` seconds
  wait log "TEXT" [timeout=30]        a log line containing TEXT, written after the step began
  wait text "REGEX" [BOX] [timeout=30]  wait for case-insensitive text using macOS Vision OCR
  tap NAMES [every=1.5] [gap=1.5] [pN] until <wait ...>        tap until the wait is met; comma-separated presses use the gap
  shot NAME [screen]                  capture -> shots/NAME.png
  exec COMMAND...                     any test-control command (savepoint save PATH = a file; savepoint save, then savepoint load = in-process rewind); gate.py play puts the run folder in {OUT}
  optional <step>                     a wait that may time out without failing the run

BOX = X,Y,W,H as fractions of the frame (default 0,0,1,1). Thresholds are mean absolute channel difference 0..255.
The runner only needs `ctl(text, timeout) -> reply` (the Metal test control folder), `log_text() -> str` and
`capture() -> ppm path`, so the same file runs in a gate job (gate.py play) and in a live session (runq live play).
"""
import json, math, os, re, shlex, subprocess, time

OCR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'gates', 'recognize_text.js')
PAD_VERBS = ('press', 'hold', 'release', 'stick', 'trigger')


def read_ppm(path):
    """(width, height, rgb bytes) of a binary P6 file."""
    with open(path, 'rb') as f:
        data = f.read()
    parts, pos = [], 0
    while len(parts) < 4:   # magic, width, height, maxval; '#' comments skipped
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b'#':
            pos = data.index(b'\n', pos)
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        parts.append(data[pos:end])
        pos = end
    if parts[0] != b'P6' or parts[3] != b'255':
        raise ValueError(f'{path}: not a P6/255 image')
    w, h = int(parts[1]), int(parts[2])
    return w, h, data[pos + 1:pos + 1 + w * h * 3]


def region_diff(a, b, box):
    """Mean absolute channel difference (0..255) of two read_ppm images inside box (fractions); 255 if sizes differ."""
    w, h = a[0], a[1]
    if (w, h) != (b[0], b[1]):
        return 255.0
    x0, y0 = int(box[0] * w), int(box[1] * h)
    x1, y1 = max(x0 + 1, int((box[0] + box[2]) * w)), max(y0 + 1, int((box[1] + box[3]) * h))
    stride = max(1, int(((x1 - x0) * (y1 - y0) / 40000) ** 0.5))   # ~40k samples: fast enough in pure Python
    total = n = 0
    pa, pb = a[2], b[2]
    for y in range(y0, y1, stride):
        row = y * w * 3
        for x in range(x0, x1, stride):
            i = row + x * 3
            total += abs(pa[i] - pb[i]) + abs(pa[i + 1] - pb[i + 1]) + abs(pa[i + 2] - pb[i + 2])
            n += 3
    return total / max(n, 1)


def parse(text):
    """(header dict, [(line_no, tokens)]); raises ValueError naming the line of a bad step."""
    header, steps = {}, []
    for no, raw in enumerate(text.splitlines(), 1):
        lexer = shlex.shlex(raw, posix=True)
        lexer.whitespace_split = True
        lexer.commenters = '#'
        line = ' '.join(shlex.quote(token) for token in lexer).strip()
        if not line:
            continue
        m = re.match(r'(\w+)\s*=\s*(.+)$', line)
        if m and not steps:
            header[m.group(1)] = m.group(2).strip()
            continue
        toks = shlex.split(line)
        check(toks, no)
        steps.append((no, toks))
    return header, steps


def check(toks, no):
    t = toks[1:] if toks[0] == 'optional' else toks
    if not t:
        raise ValueError(f'line {no}: empty optional')
    verb = t[0]
    if verb == 'tap':
        if 'until' not in t or t.index('until') < 2:
            raise ValueError(f'line {no}: tap NAMES ... until wait ...')
        if t.index('until') + 1 >= len(t):
            raise ValueError(f'line {no}: tap until needs a wait target')
        _, tap_opts = options(t[2:t.index('until')])
        for key in ('every', 'gap'):
            if key in tap_opts and (not math.isfinite(tap_opts[key]) or tap_opts[key] <= 0):
                raise ValueError(f'line {no}: tap {key} must be greater than 0')
        if not all(t[1].split(',')):
            raise ValueError(f'line {no}: tap needs a button in each position')
        return check(t[t.index('until') + 1:], no)
    if verb == 'wait':
        if len(t) < 2 or t[1] not in ('change', 'stable', 'log', 'text') or (t[1] in ('log', 'text') and len(t) < 3):
            raise ValueError(f'line {no}: wait change|stable|log|text ...')
        pos, kv = options(t[2:])
        if t[1] in ('log', 'text') and (not pos or not pos[0]):
            raise ValueError(f'line {no}: wait {t[1]} needs a non-empty target')
        if t[1] == 'text':
            try:
                re.compile(pos.pop(0))
            except re.error as e:
                raise ValueError(f'line {no}: wait text pattern: {e}') from None
        timeout = kv.get('timeout', 60 if t[1] == 'stable' else 30)
        if not math.isfinite(timeout) or timeout <= 0:
            raise ValueError(f'line {no}: wait timeout must be greater than 0')
        if t[1] == 'stable':
            hold = kv.get('for', 2)
            if not math.isfinite(hold) or hold < 0:
                raise ValueError(f'line {no}: wait stable for must be non-negative')
        if t[1] in ('change', 'stable', 'text'):
            threshold = kv.get('threshold', 6 if t[1] == 'change' else 1.5)
            if not math.isfinite(threshold) or not 0 <= threshold <= 255:
                raise ValueError(f'line {no}: wait threshold must be between 0 and 255')
            if pos and re.match(r'[\d.]+,[\d.]+,[\d.]+,[\d.]+$', pos[0]):
                box = [float(value) for value in pos[0].split(',')]
                x, y, width, height = box
                if (not all(math.isfinite(value) for value in box) or x < 0 or y < 0 or width <= 0 or height <= 0
                        or x + width > 1 or y + height > 1):
                    raise ValueError(f'line {no}: wait box must fit within 0..1')
        return
    if verb in PAD_VERBS + ('sleep', 'shot', 'exec'):
        if len(t) < 2:
            raise ValueError(f'line {no}: {verb} needs an argument')
        return
    raise ValueError(f'line {no}: unknown step {verb!r}')


def options(args):
    """Positional args and key=value options of a wait."""
    pos, kv = [], {}
    for x in args:
        k, eq, v = x.partition('=')
        if eq and re.match(r'[a-z]+$', k):
            kv[k] = float(v)
        else:
            pos.append(x)
    return pos, kv


def box_of(pos):
    if pos and re.match(r'[\d.]+,[\d.]+,[\d.]+,[\d.]+$', pos[0]):
        return [float(v) for v in pos.pop(0).split(',')]
    return [0.0, 0.0, 1.0, 1.0]


class Runner:
    def __init__(self, ctl, log_text, capture, shots_dir, say=print, now=time.monotonic, nap=time.sleep, alive=lambda: True):
        self.ctl, self.log_text, self.capture, self.shots = ctl, log_text, capture, shots_dir
        self.say, self.now, self.nap, self.alive = say, now, nap, alive

    def tick(self, s):
        """Every wait and sleep naps here: a game that exited ends the step at once, not at its timeout."""
        if not self.alive():
            raise RuntimeError('game exited')
        self.nap(s)

    def grab(self, timeout=30, deadline=None, *, screen=False):
        """A capture path; retried because the first frames of a boot (or a relaunch) have nothing to capture."""
        end = min(self.now() + timeout, deadline) if deadline is not None else self.now() + timeout
        while True:
            remain = max(0.0, end - self.now())
            if remain <= 0:
                return None
            try:
                ppm = self.capture(remain, screen=True) if screen else self.capture(remain)
            except TypeError:
                if screen:
                    raise RuntimeError("screen capture is unavailable") from None
                ppm = self.capture()
            if self.now() > end:
                return None
            if ppm or self.now() >= end:
                return ppm
            self.tick(0.5)

    def image(self, deadline=None):
        ppm = self.grab(deadline=deadline)
        if not ppm:
            if deadline is not None and self.now() >= deadline:
                raise TimeoutError('wait deadline expired during capture')
            raise RuntimeError('capture failed')
        try:
            return read_ppm(ppm)
        finally:
            try:
                os.unlink(ppm)
            except OSError:
                pass

    def words(self, deadline):
        ppm = self.grab(deadline=deadline)
        if not ppm:
            return []
        try:
            remaining = max(0.01, min(30, deadline - self.now())) if deadline is not None else 30
            result = subprocess.run(['osascript', '-l', 'JavaScript', OCR, ppm],
                                    capture_output=True, text=True, timeout=remaining)
            return json.loads(result.stdout) if result.returncode == 0 and result.stdout.strip() else []
        except subprocess.TimeoutExpired:
            return []
        finally:
            os.unlink(ppm)

    def waiter(self, t, deadline=None):
        """A started wait: returns poll() -> None (not yet) or a fact string; and its timeout."""
        kind, (pos, kv) = t[1], options(t[2:])
        if kind == 'log':
            needle, start = pos[0], len(self.log_text())
            def poll():
                text = self.log_text()[start:]
                i = text.find(needle)
                if i < 0:
                    return None
                line = text[text.rfind('\n', 0, i) + 1:].split('\n', 1)[0]
                return 'log ' + line.strip()[-160:]
            return poll, kv.get('timeout', 30)
        if kind == 'text':
            pattern = re.compile(pos.pop(0), re.IGNORECASE)
            x, y, width, height = box_of(pos)

            def poll():
                words = [word['text'] for word in self.words(deadline)
                         if x <= word['x'] <= x + width and y <= word['y'] <= y + height]
                match = pattern.search(' | '.join(words))
                return f'text {match.group(0)!r}' if match else None

            return poll, kv.get('timeout', 30)
        box = box_of(pos)
        if kind == 'change':
            first, thr = self.image(deadline), kv.get('threshold', 6)
            def poll():
                if deadline is not None and self.now() >= deadline:
                    return None
                current = self.image(deadline)
                if deadline is not None and self.now() > deadline:
                    return None
                d = region_diff(first, current, box)
                return f'change {d:.1f}' if d > thr else None
            return poll, kv.get('timeout', 30)
        hold, thr = kv.get('for', 2), kv.get('threshold', 1.5)
        state = {'last': self.image(deadline), 'since': self.now()}
        def poll():
            if deadline is not None and self.now() >= deadline:
                return None
            img = self.image(deadline)
            if deadline is not None and self.now() > deadline:
                return None
            d = region_diff(state['last'], img, box)
            state['last'] = img
            if d > thr:
                state['since'] = self.now()
            return f'stable {self.now() - state["since"]:.1f} s' if self.now() - state['since'] >= hold else None
        return poll, kv.get('timeout', 60)

    def pad(self, t, timeout=10):
        reply = self.ctl(' '.join(t), timeout)
        if not reply.startswith('ok'):
            raise RuntimeError(f'{t[0]}: {reply or "no reply"}')
        return reply

    def step(self, t):
        verb = t[0]
        if verb in PAD_VERBS:
            return self.pad(t)
        if verb == 'sleep':
            end = self.now() + float(t[1])
            while self.now() < end:
                self.tick(min(1.0, end - self.now()))
            return f'slept {t[1]} s'
        if verb == 'exec':
            reply = self.ctl(' '.join(t[1:]), 180)
            if not reply.startswith('ok'):
                raise RuntimeError(f'exec: {reply or "no reply"}')
            return reply[:160]
        if verb == 'shot':
            ppm = self.grab(screen=t[2:] == ['screen'])
            if not ppm:
                raise RuntimeError('capture failed')
            os.makedirs(self.shots, exist_ok=True)
            dest = os.path.join(self.shots, t[1] + '.ppm')
            os.replace(ppm, dest)
            return dest
        if verb == 'wait':
            end = self.now() + options(t[2:])[1].get('timeout', 60 if t[1] == 'stable' else 30)
            poll, timeout = self.waiter(t, end)
            while True:
                if self.now() >= end:
                    raise TimeoutError(f'not met in {timeout:g} s')
                got = poll()
                if got and self.now() <= end:
                    return got
                if self.now() >= end:
                    raise TimeoutError(f'not met in {timeout:g} s')
                self.tick(0.1)
        if verb == 'tap':
            u = t.index('until')
            names, (pos, kv) = t[1], options(t[2:u])
            names = names.split(',')
            every, gap = kv.get('every', 1.5), kv.get('gap', 1.5)
            index = 0
            timeout = options(t[u + 2:])[1].get('timeout', 60 if t[u + 1] == 'stable' else 30)
            end, taps, next_tap = self.now() + timeout, 0, self.now()
            poll, timeout = self.waiter(t[u + 1:], end)
            while True:
                if self.now() >= end:
                    raise TimeoutError(f'not met in {timeout:g} s ({taps} taps)')
                got = poll()
                if got and self.now() <= end:
                    return f'{got} after {taps} taps'
                if self.now() >= end:
                    raise TimeoutError(f'not met in {timeout:g} s ({taps} taps)')
                if self.now() >= next_tap:
                    self.pad(['press', names[index]] + pos, min(10, end - self.now()))
                    taps += 1
                    index = (index + 1) % len(names)
                    next_tap = self.now() + (gap if index else every)
                self.tick(min(0.1, max(0, end - self.now())))
        raise ValueError(verb)

    def run(self, steps):
        """Runs every step; returns (ok, [result lines]). Stops at the first failed step that is not optional."""
        lines, t0 = [], self.now()
        for no, toks in steps:
            opt = toks[0] == 'optional'
            t = toks[1:] if opt else toks
            s = self.now()
            try:
                fact, ok = self.step(t), True
            except (RuntimeError, TimeoutError, OSError, ValueError) as e:
                fact, ok = f'{type(e).__name__}: {e}', False
            line = f'{"ok  " if ok else ("skip" if opt else "FAIL")} {self.now() - t0:7.1f} s  line {no}: {" ".join(t)} -> {fact} ({self.now() - s:.1f} s)'
            lines.append(line)
            self.say(line)
            if not ok and not opt:
                try:   # what the screen showed when the run stopped
                    self.step(['shot', f'fail-line{no}'])
                except (RuntimeError, OSError):
                    pass
                return False, lines
        return True, lines


def selftest():
    """No game: parse errors, waits and tap-until against a fake clock, log and picture."""
    import tempfile
    d = tempfile.mkdtemp()
    clock = [0.0]
    frames = {'n': 0}
    def ppm(value):
        p = os.path.join(d, f'f{frames["n"]}.ppm')
        frames['n'] += 1
        with open(p, 'wb') as f:
            f.write(b'P6\n4 4\n255\n' + bytes([value]) * 48)
        return p
    log = ['']
    sent = []
    pic = {'v': 10}
    def ctl(text, timeout):
        sent.append(text)
        if text.startswith('press') and len(sent) == 3:
            pic['v'] = 200   # the third tap changes the screen
        return 'ok ' + text
    r = Runner(ctl, lambda: log[0], lambda: ppm(pic['v']), d, say=lambda s: None,
               now=lambda: clock[0], nap=lambda s: clock.__setitem__(0, clock[0] + s))
    h, steps = parse('players = 2\npress a\ntap a every=1 until wait change timeout=10\nwait stable for=1\n'
                     'optional wait log "never" timeout=1\nshot end\n')
    assert h == {'players': '2'} and len(steps) == 5, (h, steps)
    real = r.capture
    fails = [2]
    def flaky():   # a boot: the first captures have no frame
        fails[0] -= 1
        return None if fails[0] >= 0 else real()
    r.capture = flaky
    ok, lines = r.run(steps)
    assert ok, lines
    assert 'after 2 taps' in lines[1] and lines[3].startswith('skip'), lines
    assert os.path.isfile(os.path.join(d, 'end.ppm'))
    log[0] = 'boot\n'
    reads = [0]
    def later():   # the line is written after the wait began (second read onward)
        reads[0] += 1
        if reads[0] == 2:
            log[0] += 'x [fs] opened zm_transit.ff\n'
        return log[0]
    r.log_text = later
    ok, lines = r.run(parse('shot a\nwait log "zm_transit" timeout=5\n')[1])
    assert ok and 'zm_transit.ff' in lines[1], lines
    ok, lines = r.run(parse('wait log "absent" timeout=2\npress b\n')[1])
    assert not ok and len(lines) == 1 and 'FAIL' in lines[0], lines
    log[0] = ''
    sent.clear()

    def early_match(text, timeout):
        sent.append(text)
        if text.startswith('press a'):
            log[0] += 'Town is ready\n'
        return 'ok ' + text

    r.log_text = lambda: log[0]
    r.ctl = early_match
    ok, lines = r.run(parse('tap a,b gap=3 until wait log "Town is ready" timeout=10\n')[1])
    assert ok and len(sent) == 1, (sent, lines)
    r.alive = lambda: False
    start = clock[0]
    ok, lines = r.run(parse('wait log "never" timeout=900\n')[1])
    assert not ok and 'game exited' in lines[0] and clock[0] - start < 1, lines
    ok, lines = r.run(parse('sleep 600\n')[1])
    assert not ok and 'game exited' in lines[0], lines
    for bad in ('jump', 'wait soon', 'tap a', 'press'):
        try:
            parse(bad)
            raise AssertionError(bad)
        except ValueError:
            pass
    print('steps selftest ok')


if __name__ == '__main__':
    selftest()
