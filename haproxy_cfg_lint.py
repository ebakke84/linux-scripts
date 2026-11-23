#!/usr/bin/env python3
"""Independent static lint for generated haproxy.cfg files.

Written separately from the configurator's JS validator, from the HAProxy 2.8
configuration manual's keyword/section matrix, so the two can cross-check.
Usage: haproxy_cfg_lint.py file.cfg [...]   -> exit 1 if any file has errors.
"""
import re
import sys

SECTION_KW = {
    "global": {"log", "chroot", "stats", "user", "group", "maxconn", "daemon",
               "ssl-default-bind-ciphers", "ssl-default-bind-ciphersuites",
               "ssl-default-bind-options", "ssl-default-server-options",
               "ssl-default-server-ciphers"},
    "defaults": {"log", "mode", "option", "retries", "timeout", "default-server", "balance"},
    "frontend": {"bind", "mode", "option", "http-request", "http-response", "default_backend",
                 "acl", "use_backend", "tcp-request", "log", "timeout", "maxconn"},
    "backend": {"mode", "balance", "option", "http-check", "stick-table", "stick", "acl",
                "use-server", "server", "default-server", "timeout", "log", "http-request"},
    "listen": {"bind", "mode", "stats", "option", "server", "balance", "acl", "timeout", "log"},
}
OPTION_SECTIONS = {  # option -> sections where it is allowed
    "dontlognull": {"defaults", "frontend", "listen"},
    "redispatch": {"defaults", "backend", "listen"},
    "log-health-checks": {"defaults", "backend", "listen"},
    "httplog": {"defaults", "frontend", "listen"},
    "tcplog": {"defaults", "frontend", "listen"},
    "forwardfor": {"defaults", "frontend", "listen", "backend"},
    "httpchk": {"defaults", "backend", "listen"},
    "mysql-check": {"defaults", "backend", "listen"},
    "pgsql-check": {"defaults", "backend", "listen"},
}
SERVER_KW_FLAG = {"check", "check-ssl", "ssl", "backup"}
SERVER_KW_ARG = {"weight", "verify", "ca-file", "on-marked-down", "inter", "fall", "rise"}
TIME = re.compile(r"^\d+(us|ms|s|m|h|d)?$")
IPV4 = re.compile(r"^(\d{1,3})(\.\d{1,3}){3}$")


def lint(text):
    errors = []
    sections = []  # dicts: type, name, lines
    cur = None
    for no, raw in enumerate(text.splitlines(), 1):
        line = raw.split("#", 1)[0].rstrip() if not raw.lstrip().startswith("http-response set-header") else raw.rstrip()
        if not line.strip():
            continue
        if not raw.startswith((" ", "\t")):
            parts = line.split()
            if parts[0] not in SECTION_KW:
                errors.append(f"L{no}: unknown section '{parts[0]}'")
                cur = None
                continue
            cur = {"type": parts[0], "name": parts[1] if len(parts) > 1 else "", "lines": [], "no": no}
            sections.append(cur)
            continue
        if cur is None:
            errors.append(f"L{no}: directive outside a section")
            continue
        cur["lines"].append((no, line.split()))

    seen = set()
    for s in sections:
        key = (s["type"], s["name"])
        if s["type"] in ("frontend", "backend", "listen"):
            if not s["name"]:
                errors.append(f"L{s['no']}: {s['type']} without name")
            if key in seen:
                errors.append(f"duplicate {s['type']} {s['name']}")
            seen.add(key)

    backends = {s["name"]: s for s in sections if s["type"] in ("backend", "listen")}
    defaults_mode = next((ln[1] for s in sections if s["type"] == "defaults"
                          for _, ln in s["lines"] if ln[0] == "mode"), "tcp")
    binds = {}

    def mode_of(sec):
        for _, ln in sec["lines"]:
            if ln[0] == "mode":
                return ln[1]
        return defaults_mode

    for s in sections:
        t, name = s["type"], s["name"]
        mode = mode_of(s)
        acls = set()
        servers = set()
        for no, ln in s["lines"]:
            kw = ln[0]
            where = f"L{no} [{t} {name}]"
            if kw not in SECTION_KW[t]:
                errors.append(f"{where}: '{kw}' not allowed in {t}")
                continue
            if kw == "option":
                opt = ln[1]
                allowed = OPTION_SECTIONS.get(opt)
                if allowed is None:
                    errors.append(f"{where}: unknown option {opt}")
                elif t not in allowed:
                    errors.append(f"{where}: option {opt} not allowed in {t}")
                if t != "defaults":
                    if opt == "httplog" and mode != "http":
                        errors.append(f"{where}: httplog in tcp proxy")
                    if opt == "tcplog" and mode != "tcp":
                        errors.append(f"{where}: tcplog in http proxy")
                    if opt == "forwardfor" and mode != "http":
                        errors.append(f"{where}: forwardfor in tcp proxy")
                    if opt in ("mysql-check", "pgsql-check") and mode != "tcp":
                        errors.append(f"{where}: {opt} needs mode tcp")
                    if opt in ("mysql-check", "pgsql-check") and (len(ln) < 4 or ln[2] != "user"):
                        errors.append(f"{where}: {opt} needs 'user <name>'")
            elif kw == "timeout":
                if len(ln) != 3 or not TIME.match(ln[2]):
                    errors.append(f"{where}: bad timeout line {' '.join(ln)}")
            elif kw == "bind":
                addr = ln[1]
                host, _, port = addr.rpartition(":")
                if not port.isdigit() or not 1 <= int(port) <= 65535:
                    errors.append(f"{where}: bad bind port in {addr}")
                if addr in binds:
                    errors.append(f"{where}: bind {addr} already used by {binds[addr]}")
                binds[addr] = f"{t} {name}"
                if "ssl" in ln and ("crt" not in ln or not ln[ln.index("crt") + 1].startswith("/")):
                    errors.append(f"{where}: ssl bind without absolute crt")
            elif kw == "acl":
                acls.add(ln[1])
            elif kw == "server":
                sname, addr = ln[1], ln[2]
                if sname in servers:
                    errors.append(f"{where}: duplicate server {sname}")
                servers.add(sname)
                host, _, port = addr.rpartition(":")
                if not port.isdigit() or not 1 <= int(port) <= 65535:
                    errors.append(f"{where}: bad server port {addr}")
                if IPV4.match(host) and any(int(o) > 255 for o in host.split(".")):
                    errors.append(f"{where}: bad IPv4 {host}")
                i = 3
                while i < len(ln):
                    a = ln[i]
                    if a in SERVER_KW_FLAG:
                        i += 1
                    elif a in SERVER_KW_ARG:
                        if i + 1 >= len(ln):
                            errors.append(f"{where}: {a} needs an argument")
                        i += 2
                    else:
                        errors.append(f"{where}: unknown server keyword {a}")
                        i += 1
                if "check-ssl" in ln and "check" not in ln:
                    errors.append(f"{where}: check-ssl without check")
                if "ssl" in ln and "check-ssl" in ln:
                    errors.append(f"{where}: both ssl and check-ssl")
                if "verify" in ln and ln[ln.index("verify") + 1] == "required" and "ca-file" not in ln:
                    errors.append(f"{where}: verify required without ca-file")
            elif kw == "use-server":
                target = ln[1]
                if target not in {l[1] for _, l in s["lines"] if l[0] == "server"}:
                    errors.append(f"{where}: use-server target {target} not defined in this backend")
                if len(ln) < 4 or ln[2] != "if" or ln[3] not in acls:
                    errors.append(f"{where}: use-server condition must reference an acl defined above")
            elif kw == "stick" and "stick-table" not in {l[0] for _, l in s["lines"]}:
                errors.append(f"{where}: stick without stick-table")
            elif kw == "default_backend":
                target = ln[1]
                if target not in backends:
                    errors.append(f"{where}: default_backend {target} does not exist")
                elif mode_of(backends[target]) != mode:
                    errors.append(f"{where}: mode {mode} frontend -> mode {mode_of(backends[target])} backend")
                else:
                    be = backends[target]
                    passthrough = mode == "tcp" and not any(l[0] == "bind" and "ssl" in l for _, l in s["lines"])
                    for _, l in be["lines"]:
                        if l[0] == "server" and passthrough and "ssl" in l:
                            errors.append(f"{where}: passthrough frontend but server {l[1]} re-encrypts (double TLS)")
        if t in ("frontend",) and not any(l[0] == "default_backend" for _, l in s["lines"]):
            errors.append(f"[frontend {name}]: no default_backend")
        if t in ("frontend", "listen") and not any(l[0] == "bind" for _, l in s["lines"]):
            errors.append(f"[{t} {name}]: no bind")
        if t == "backend" and not any(l[0] == "server" for _, l in s["lines"]):
            errors.append(f"[backend {name}]: no servers")

    for need in ("global", "defaults"):
        if not any(s["type"] == need for s in sections):
            errors.append(f"missing {need} section")
    d = next((s for s in sections if s["type"] == "defaults"), None)
    if d:
        tos = {l[1] for _, l in d["lines"] if l[0] == "timeout"}
        for need in ("connect", "client", "server"):
            if need not in tos:
                errors.append(f"defaults: missing timeout {need}")
    return errors


if __name__ == "__main__":
    bad = 0
    for path in sys.argv[1:]:
        errs = lint(open(path).read())
        status = "OK " if not errs else "ERR"
        print(f"{status} {path}")
        for e in errs:
            print("    " + e)
        bad += bool(errs)
    sys.exit(1 if bad else 0)
