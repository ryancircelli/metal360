# SPDX-License-Identifier: 0BSD
"""Drive Fallout 3 from a fresh profile through the Vault 101 nursery."""
from pathlib import Path
import re
import time


def drive_nursery(game, driving):
    out = Path(game.out)
    deadline = game.t0 + 810
    observations = out / "observations.txt"
    recognize = driving.recognize
    fallout3_hud = driving.fallout3_hud
    verify = driving.verify

    def note(message):
        with observations.open("a") as log:
            print(f"{time.monotonic() - game.t0:6.1f}s {message}", file=log)


    def capture(name):
        image, _ = game.shot(name)
        for _ in range(6):
            if image or not game.alive():
                break
            time.sleep(2)
            image, _ = game.shot(name)
        if not image:
            raise RuntimeError("capture failed after waiting for the first presented frame")
        ppm = Path(image).with_suffix(".ppm")
        words = " ".join(word["text"] for word in recognize(str(ppm))).lower()
        note(f"{name}: {words[:350]}")
        return ppm, words


    def wait_text(pattern, name=None, attempts=None):
        count = 0
        while time.monotonic() < deadline and game.alive():
            path, words = capture("candidate")
            if re.search(pattern, words):
                if name:
                    for ext in (".ppm", ".png"):
                        path.with_suffix(ext).replace(path.with_name(name).with_suffix(ext))
                return words
            count += 1
            if attempts is not None and count >= attempts:
                return None
            time.sleep(2)
        raise RuntimeError(f"missing scene matching {pattern}")


    def ctl(command):
        reply = game.ctl(command, 12)
        note(f"{command}: {reply}")
        if not reply.startswith("ok"):
            raise RuntimeError(f"{command} failed: {reply}")
        return reply


    def press(button):
        ctl(f"press {button} 600")
        time.sleep(1)


    title_or_menu = r"press.*start|\bnew\b"
    words = wait_text(title_or_menu, attempts=12)
    if not words:
        press("b")
        words = wait_text(title_or_menu)
    if re.search(r"press.*start", words):
        press("start")
        wait_text(r"\bnew\b")
    press("a")
    if wait_text(r"start a new|start new|sure.*(new|start)|\byes\b", attempts=3):
        press("up")
        press("a")
    wait_text(r"choose sex|\bboy\b|\bgirl\b", "choose-sex")
    if not wait_text(r"gene project", "creator-sex", attempts=1):
        press("a")
        if wait_text(r"choose sex|\bboy\b|\bgirl\b", attempts=1):
            press("a")
        wait_text(r"gene project", "creator-sex")
    for selection, heading in enumerate(("race", "face", "hair"), start=2):
        page = rf"\b{selection}\.?\s*{heading}\b"
        if not wait_text(page, attempts=1):
            press("rt")
            if not wait_text(page, attempts=5):
                raise RuntimeError(f"did not reach the {heading} tab")
    press("rt")
    confirmation = r"sure you want|your character"
    if not wait_text(confirmation, "creator-confirm", attempts=5):
        raise RuntimeError("character confirmation did not appear")
    choices = {word["text"].lower().strip(): word
               for word in recognize(str(out / "shots/creator-confirm.ppm"))}
    no, yes = choices.get("no"), choices.get("yes")
    if not no or not yes:
        raise RuntimeError("could not locate both character confirmation choices")
    dx, dy = yes["x"] - no["x"], yes["y"] - no["y"]
    if abs(dx) > abs(dy):
        direction = "right" if dx > 0 else "left"
    else:
        direction = "down" if dy > 0 else "up"
    press(direction)
    capture("creator-confirm-selected")
    press("a")
    if wait_text(confirmation, attempts=1):
        raise RuntimeError("character confirmation did not close")

    while time.monotonic() < deadline and game.alive():
        before, _ = capture("drive-nursery")
        if fallout3_hud(before, recognize(str(before))):
            ctl("stick r 0.7 0 1000")
            time.sleep(1.3)
            ctl("stick r off")
            capture("drive-camera-right")
            proof = verify("fallout3", str(out), game.log_text())
            pair = next((pair for pair in proof["pairs"] if pair["passed"]), None)
            if pair:
                return f"gameplay True, nursery camera movement, mean scene delta {pair['mean_delta']:.2f}"
        time.sleep(3)
    raise RuntimeError("no rendered nursery with verified camera movement")
