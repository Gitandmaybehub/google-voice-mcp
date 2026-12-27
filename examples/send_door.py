#!/usr/bin/env python3
"""A simple send door for gvoice.

gvoice hands every text to a door before it goes out. The door decides, sends the text with
"gvoice send --direct" when it is allowed, and prints one line of JSON:
{"decision": "sent", "blocked" or "uncertain", "reason_code": "..."}

This door only lets texts go to numbers listed in ~/.config/gvoice/allowed_numbers.txt,
one number per line, written any common way. Copy it, then add your own rules:

    mkdir -p ~/.config/gvoice
    cp examples/send_door.py ~/.config/gvoice/send_door
"""
import argparse
import json
import os
import re
import shutil
import subprocess
import sys

ALLOWED = os.path.expanduser("~/.config/gvoice/allowed_numbers.txt")


def ten_digits(number):
    text = number.split("#", 1)[0].strip()
    if not text or not re.fullmatch(r"[\d\s()+.-]+", text):
        return None
    digits = re.sub(r"\D", "", text)
    if len(digits) == 10:
        return digits
    if len(digits) == 11 and digits.startswith("1"):
        return digits[1:]
    return None


def load_allowed(path):
    allowed = set()
    with open(path, encoding="utf-8") as f:
        for line in f:
            entry = line.split("#", 1)[0].strip()
            if not entry:
                continue
            num = ten_digits(entry)
            if num:
                allowed.add(num)
    return allowed


def parse_json_output(raw):
    text = raw.strip()
    if not text:
        return None
    try:
        obj = json.loads(text)
        return obj if isinstance(obj, dict) else None
    except ValueError:
        pass
    decoder = json.JSONDecoder()
    for idx, ch in enumerate(text):
        if ch == "{" and (idx == 0 or text[idx - 1] == "\n"):
            try:
                obj, end = decoder.raw_decode(text, idx)
                if isinstance(obj, dict) and not text[end:].strip():
                    return obj
            except ValueError:
                continue
    return None


def answer(decision, reason):
    print(json.dumps({"decision": decision, "reason_code": reason}))
    sys.exit(0)


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--phone", required=True)
    p.add_argument("--text", required=True)
    p.add_argument("--key", default="")
    p.add_argument("--source", default="")
    a = p.parse_args()

    try:
        allowed = load_allowed(ALLOWED)
    except FileNotFoundError:
        answer("blocked", "no_allowed_numbers_file")
    phone = ten_digits(a.phone)
    if not phone or phone not in allowed:
        answer("blocked", "number_not_allowed")

    gvoice = shutil.which("gvoice") or "/opt/homebrew/bin/gvoice"
    # --text=VALUE keeps a text that starts with a dash from being read as an option.
    cmd = [gvoice, "send", "--to", phone, "--text=" + a.text, "--direct"]
    if a.key:
        cmd.append("--key=" + a.key)
    r = subprocess.run(cmd, capture_output=True, text=True)
    out = parse_json_output(r.stdout)
    if out is None:
        # gvoice ran but gave no answer, so the text may have gone out.
        answer("uncertain", "send_error")
    if out.get("ok"):
        answer("sent", "allowed")
    code = (out.get("error") or {}).get("code", "send_error")
    answer("uncertain" if code == "SEND_UNCERTAIN" else "blocked", code.lower())


if __name__ == "__main__":
    main()
