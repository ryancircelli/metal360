# SPDX-License-Identifier: 0BSD
"""Fail-closed gameplay proof, independent of process survival and menu animation."""
import glob
import json
import math
import os
import re
import subprocess

HERE = os.path.dirname(os.path.abspath(__file__))
MENU = re.compile(r'safe\s*house|resume free roam|select car|career menu|pause menu|leave.*safe|main menu|photo mode|sponsor challenges|resume game|restart level|quit game', re.I)
CAMPAIGN_GAMES = ('gears', 'me2')

# Adventure games do not have a numeric speed or race timer.  Require a
# title-specific gameplay label on both endpoints, then require real scene
# movement just as the vehicle gates do.  These deliberately avoid generic
# words such as "continue" that also occur in front-end menus.
GAMEPLAY_TEXT = {
    'gears': re.compile(r'\b(?:active reload|lancer|chainsaw|grenade|curb stomp|marcus fenix)\b', re.I),
    'ac1': re.compile(r'\b(?:animus version|memory complete|memory incomplete|puppeteering concept|first person)\b', re.I),
}


def gameplay_signature(game, words):
    """Positive OCR signature for games without a driving HUD."""
    pattern = GAMEPLAY_TEXT.get(game)
    return bool(pattern and pattern.search(' '.join(w['text'] for w in words)))


def recognize(path):
    p = subprocess.Popen(['osascript', '-l', 'JavaScript', os.path.join(HERE, 'recognize_text.js'), path],
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    try:
        out, err = p.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        # run(timeout=) waits for the killed child; an osascript stuck exiting (AppleEvent under load) then holds the job forever
        p.kill()
        try:
            p.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            pass
        raise ValueError('text recognition timed out after 30 s')
    if p.returncode:
        raise ValueError(err.strip())
    return json.loads(out)


def hud_present(words):
    if MENU.search(' '.join(w['text'] for w in words)):
        return False
    return any(re.search(r'\b(?:MPH|KM/?H)\b', w['text'], re.I)
               and w['x'] > .55 and w['y'] > .5 for w in words)


def hud_speed(words):
    """Only accept a speed reading beside a lower-right HUD unit, never a car specification."""
    if MENU.search(' '.join(w['text'] for w in words)):
        return None
    units = [w for w in words if re.search(r'\b(?:MPH|KM/?H)\b', w['text'], re.I)
             and w['x'] > .55 and w['y'] > .5]
    for unit in units:
        for word in words:
            # Some OCR results combine the number and unit into one observation.
            number = re.fullmatch(r'\s*(\d{1,3})(?:\s*(?:MPH|KM/?H))?\s*', word['text'], re.I)
            if number and abs(word['x'] - unit['x']) < .18 and abs(word['y'] - unit['y']) < .15:
                speed = int(number[1])
                if 5 <= speed <= 400:
                    return speed
    return None


def forza_speed(words):
    """FH1's large three-digit speed, including leading zeroes, in the driving HUD."""
    if MENU.search(' '.join(w['text'] for w in words)):
        return None
    for word in words:
        if (.80 <= word['x'] <= .91 and .75 <= word['y'] <= .84
                and .04 <= word.get('w', 0) <= .1 and .03 <= word.get('h', 0) <= .08
                and re.fullmatch(r'\d{3}', word['text'])):
            speed = int(word['text'])
            if 5 <= speed <= 400:
                return speed
    return None


def forza_distance(words):
    """FH1's distance to the route marker under the minimap ('2.5 MI'; OCR often cuts the I)."""
    if MENU.search(' '.join(w['text'] for w in words)):
        return None
    for word in words:
        m = re.search(r'(\d{1,2}\.\d)\s*M', word['text'])
        if m and word['x'] < .3 and word['y'] > .75:
            return float(m.group(1))
    return None


def race_progress(words):
    """Hot Pursuit's HUD has no speed unit: use its timer and distance remaining."""
    if MENU.search(' '.join(w['text'] for w in words)):
        return None
    distance = elapsed = None
    for word in words:
        if word['x'] < .7 or word['y'] > .3:
            continue
        m = re.fullmatch(r'(\d+(?:\.\d+)?)\s*Miles', word['text'], re.I)
        if m:
            distance = float(m[1])
        m = re.fullmatch(r'(\d+):(\d{2})[.:](\d{2})', word['text'])
        if m and int(m[2]) < 60:
            elapsed = int(m[1]) * 60 + int(m[2]) + int(m[3]) / 100
    return {'miles': distance, 'elapsed_s': elapsed} if distance is not None and elapsed is not None else None


def read_capture(path):
    """Read a gate P6 capture."""
    with open(path, 'rb') as f:
        magic = f.readline().strip()
        dimensions = f.readline()
        while dimensions.startswith(b'#'):
            dimensions = f.readline()
        width, height = map(int, dimensions.split())
        maximum = int(f.readline())
        data = f.read()
    if magic != b'P6' or maximum != 255 or len(data) != width * height * 3:
        raise ValueError('unsupported or incomplete PPM capture')
    return width, height, data


def fallout3_hud(path, words):
    """Recognize the green HP/compass and AP bars at the bottom of the Vault view."""
    text = " ".join(word["text"] for word in words)
    if MENU.search(text) or re.search(r"gene project|choose sex|press.*start|hair style", text, re.I):
        return False

    width, height, data = read_capture(path)

    def bar_present(left, right):
        start_x, end_x = int(width * left), int(width * right)
        for y in range(int(height * .83), int(height * .93)):
            green_pixels = 0
            for x in range(start_x, end_x):
                offset = (y * width + x) * 3
                red, green, blue = data[offset:offset + 3]
                green_pixels += green > 100 and green > 1.6 * max(red, blue)
            if green_pixels >= width * .04:
                return True
        return False

    return bar_present(.06, .28) and bar_present(.70, .94)


def scene_pixels(path):
    """Sample the center world, excluding the HUD edges."""
    width, height, data = read_capture(path)
    return [data[(int(height * y / 100) * width + int(width * x / 100)) * 3 + c]
            for y in range(25, 76, 2) for x in range(15, 86, 2) for c in range(3)]


def scene_change(before, after):
    a, b = scene_pixels(before), scene_pixels(after)
    if len(a) != len(b):
        return None
    # Both frames must contain scene detail; black loading transitions cannot pass.
    def spread(p):
        mean = sum(p) / len(p)
        return math.sqrt(sum((v - mean) ** 2 for v in p) / len(p))
    if min(spread(a), spread(b)) < 12:
        return None
    return sum(abs(x - y) for x, y in zip(a, b)) / len(a)


def campaign_pause(game, text, support):
    if game == 'gears':
        saves = glob.glob(os.path.join(support, '*', '4D5307D5', '00000001', 'default_checkpoint.sav', 'Use'))
        checkpoint = any(os.path.isfile(path) and os.path.getsize(path) > 0 for path in saves)
        return bool(checkpoint and re.search(r'resume|restart checkpoint|load checkpoint', text, re.I))
    if game == 'me2':
        entries = set(re.findall(r'\b(?:squad|journal|map|codex|save|load|options)\b', text.lower()))
        return len(entries) >= 3 and bool(entries & {'squad', 'journal', 'map', 'codex'})
    return False


def campaign_motion(shots):
    """Require camera changes above idle motion and a return toward the starting view."""
    before, idle, right, left = (
        os.path.join(shots, f'campaign-{tag}.ppm') for tag in ('before', 'idle', 'right', 'left')
    )
    pairs = ((before, idle), (idle, right), (right, left), (idle, left))
    try:
        noise, turn, reverse, residual = (scene_change(*pair) for pair in pairs)
    except (OSError, ValueError) as error:
        return False, f'camera evidence unavailable: {error}'
    if None in (noise, turn, reverse, residual):
        return False, 'camera captures have insufficient scene detail'
    threshold = max(5, noise + 3)
    return (min(turn, reverse) >= threshold and residual < turn,
            f'camera deltas idle={noise:.2f} right={turn:.2f} reverse={reverse:.2f} return={residual:.2f}')


def verify(game, out, log):
    proof = {'game': game, 'passed': False, 'samples': [], 'pairs': [], 'errors': []}
    paths = sorted(glob.glob(os.path.join(out, 'shots', 'drive*.ppm')), key=os.path.getmtime)
    shooter = game in ('bo2', 'bo1')
    in_match = game == 'bo2' and any("the game's client is in a match" in line
                  and not re.search(r"waiting|timed out|wait_log|no .*log line", line, re.I)
                  for line in log.splitlines())
    bo1_loaded = bool(re.search(r'\[zone\] open .*zombie_theater\.ff', log, re.I))
    for path in paths:
        sample = {'path': path, 'speed': None, 'hud_present': False, 'race_progress': None,
                  'gameplay_signature': False}
        sample['valid_scene'] = False
        try:
            sample['words'] = recognize(path)
            sample['valid_scene'] = not bool(MENU.search(' '.join(w['text'] for w in sample['words'])))
            sample['gameplay_signature'] = gameplay_signature(game, sample['words'])
            sample['bo1_hud'] = any(re.fullmatch(r'\d{1,3}\s*/\s*\d{1,3}', w['text'])
                                     and w['x'] > .65 and w['y'] > .7 for w in sample['words'])
            sample['speed'] = hud_speed(sample['words'])
            sample['hud_present'] = hud_present(sample['words'])
            if game == 'fallout3':
                sample['hud_present'] = fallout3_hud(path, sample['words'])
            if game == 'fh1':
                sample['speed'] = forza_speed(sample['words'])
                sample['distance'] = forza_distance(sample['words'])
                sample['hud_present'] = sample['speed'] is not None or sample['distance'] is not None
            if game == 'nfshp':
                sample['race_progress'] = race_progress(sample['words'])
        except (ValueError, OSError, subprocess.TimeoutExpired) as error:
            proof['errors'].append(str(error))
        proof['samples'].append(sample)
    # Apps without the fork's zone-open log (metal360 builds) prove the map by the in-map ammo counter.
    bo1_loaded = bo1_loaded or sum(bool(s.get('bo1_hud')) for s in proof['samples']) >= 2
    # OCR may miss the unit during a single frame. Compare consecutive positively
    # identified gameplay captures as well as immediate neighbors; never substitute
    # a menu or a loading capture for either endpoint.
    eligible = [s for s in proof['samples'] if s['hud_present'] or s.get('bo1_hud')
                or (game == 'nfshp' and s['race_progress'])]
    candidates = list(zip(proof['samples'], proof['samples'][1:]))
    candidates += list(zip(eligible, eligible[1:]))
    seen = set()
    for a, b in candidates:
        key = (a['path'], b['path'])
        if key in seen:
            continue
        seen.add(key)
        try:
            delta = scene_change(a['path'], b['path'])
        except (ValueError, OSError) as error:
            proof['errors'].append(str(error))
            continue
        moving = delta is not None and delta >= 8
        state = (in_match and a['valid_scene'] and b['valid_scene']) if shooter else a['hud_present'] and b['hud_present']
        if game in GAMEPLAY_TEXT:
            state = (a['gameplay_signature'] and b['gameplay_signature']
                     and a['valid_scene'] and b['valid_scene'])
        if game == 'bo1':
            state = (bo1_loaded and a['valid_scene'] and b['valid_scene']
                     and a.get('bo1_hud', False) and b.get('bo1_hud', False))
        if game == 'fh1' and a.get('distance') is not None and b.get('distance') is not None:
            # The speed reads 000 whenever a capture lands while the car is stopped; a shrinking distance to the
            # route marker proves it drove between the captures.
            state = state and a['distance'] - b['distance'] >= .1
        if game == 'nfshp' and a['race_progress'] and b['race_progress']:
            state = (a['race_progress']['miles'] - b['race_progress']['miles'] >= .05
                     and b['race_progress']['elapsed_s'] > a['race_progress']['elapsed_s'])
        proof['pairs'].append({'before': a['path'], 'after': b['path'], 'mean_delta': delta,
                               'gameplay_state': state, 'passed': bool(moving and state)})
    proof['passed'] = any(pair['passed'] for pair in proof['pairs'])
    proof['reason'] = 'gameplay and scene movement observed' if proof['passed'] else 'no verified gameplay movement'
    with open(os.path.join(out, 'driving.json'), 'w') as f:
        json.dump(proof, f, indent=2)
    return proof
