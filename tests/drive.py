#!/usr/bin/env python3
"""Runs an interactive script in a terminal and answers its questions.

Usage: drive.py [-e 'REGEX=ANSWER']... -- COMMAND...
Questions that match no REGEX get a blank line (the default). Exit code: the command's.
"""
import os, pty, re, select, sys, time

args = sys.argv[1:]
split = args.index("--")
answers = [a.split("=", 1) for a in args[:split] if a != "-e"]
question = re.compile(rb"(\[[yYnN]/[yYnN]\]|\)|\[[0-9:]+\]): $")

pid, fd = pty.fork()
if pid == 0:
    os.execvp(args[split + 1], args[split + 1:])
pending = b""
deadline = time.time() + 1500
while time.time() < deadline:
    if select.select([fd], [], [], 0.7)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            break
        if not data:
            break
        os.write(1, data)
        pending += data
    elif question.search(pending):
        line = pending.decode(errors="replace").split("\n")[-1]
        reply = next((a for rx, a in answers if re.search(rx, line)), "")
        os.write(fd, (reply + "\n").encode())
        pending = b""
else:
    print("\nTIMEOUT waiting for: " + pending.decode(errors="replace")[-300:])
    os.kill(pid, 9)
sys.exit(os.waitstatus_to_exitcode(os.waitpid(pid, 0)[1]) if sys.version_info >= (3, 9)
         else os.WEXITSTATUS(os.waitpid(pid, 0)[1]))
