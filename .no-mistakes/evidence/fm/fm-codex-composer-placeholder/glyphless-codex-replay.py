#!/usr/bin/env python3
"""Synthetic replay of the REPORTED glyph-less codex composer, for live Herdr reads.

Not codex. It redraws the transcript rows of a real codex-cli styled capture
(argv[1], read byte for byte) and beneath them the composer in the form the
fleet reported: a background-filled block (48;2;45;45;45) whose input row
holds the SGR-2 dim `Ask Codex to do anything` placeholder with NO `›` glyph.
Keys: printable -> draft at normal intensity, Enter -> submit (a bright `›`
transcript row), Ctrl+U -> clear draft, Esc -> show the `esc again to edit
previous message` footer hint, Ctrl+T -> toggle a dim transcript row reading
exactly the placeholder (adversarial), Ctrl+C -> quit.
"""
import os, sys, termios, tty, struct, fcntl, select

ESC = "\x1b"
CBG = ESC + "[0;48;2;45;45;45m"
src = open(sys.argv[1], "rb").read().decode("utf-8", "replace").replace("\r", "").split("\n")
start = next(i for i, l in enumerate(src) if "Reply with just the word ok" in l)
end = next(i for i, l in enumerate(src) if "Worked for" in l)
transcript = src[start:end + 1]
status = next(l for l in src if "GPT-" in l)
SHORT = ESC + "[0m  " + ESC + "[0;1;38;2;221;221;221m←" + ESC + "[0;38;2;139;139;139m for agents · " + ESC + "[0;1;38;2;221;221;221m?" + ESC + "[0;38;2;139;139;139m for shortcuts" + ESC + "[0m"
HINT = ESC + "[0m  " + ESC + "[0;1;38;2;221;221;221mesc" + ESC + "[0;38;2;139;139;139m again to edit previous message" + ESC + "[0m"
draft, hint, dimrow, submitted = "", False, False, []

def size():
    r, c, _, _ = struct.unpack("HHHH", fcntl.ioctl(1, termios.TIOCGWINSZ, b"\0" * 8))
    return r or 40, c or 120

def draw():
    rows, cols = size()
    out = [ESC + "[0m" + ESC + "[2J"]
    body = list(transcript)
    for s in submitted:
        body += ["", ESC + "[0;1m› " + ESC + "[0m" + s + ESC + "[0m"]
    if dimrow:
        body += ["", ESC + "[0;2m  Ask Codex to do anything" + ESC + "[0m"]
    body = body[-(rows - 7):]
    for i, l in enumerate(body):
        out.append("%s[%d;1H%s" % (ESC, i + 1, l))
    pad = CBG + " " * cols + ESC + "[0m"
    if draft:
        inp = CBG + "  " + draft + " " * max(0, cols - 2 - len(draft)) + ESC + "[0m"
    else:
        inp = CBG + "  " + ESC + "[0;2;48;2;45;45;45mAsk Codex to do anything" + CBG + " " * (cols - 26) + ESC + "[0m"
    for off, l in ((5, pad), (4, inp), (3, pad), (2, status), (1, HINT if hint else SHORT)):
        out.append("%s[%d;1H%s" % (ESC, rows - off, l))
    out.append("%s[%d;%dH" % (ESC, rows - 4, 3 + len(draft)))
    sys.stdout.write("".join(out)); sys.stdout.flush()

old = termios.tcgetattr(0)
tty.setraw(0)
try:
    draw()
    while True:
        select.select([0], [], [])
        data = os.read(0, 4096).decode("utf-8", "replace")
        i = 0
        while i < len(data):
            ch = data[i]; i += 1
            if ch == "\x03": raise KeyboardInterrupt
            elif ch in "\r\n":
                if draft: submitted.append(draft)
                draft, hint = "", False
            elif ch == "\x15": draft = ""
            elif ch == "\x14": dimrow = not dimrow
            elif ch == "\x7f": draft = draft[:-1]
            elif ch == ESC:
                if i < len(data) and data[i] == "[":   # swallow a CSI sequence
                    i += 1
                    while i < len(data) and not data[i].isalpha() and data[i] != "~": i += 1
                    i += 1
                else: hint = True
            elif ch >= " ": draft += ch; hint = False
        draw()
except KeyboardInterrupt:
    pass
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, old)
    sys.stdout.write(ESC + "[0m\n")
