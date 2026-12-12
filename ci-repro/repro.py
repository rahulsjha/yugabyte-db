# /// script
# requires-python = ">=3.10"
# dependencies = ["psycopg[binary]>=3.2"]
# ///
"""Repro for yugabyte/yugabyte-db#38543: a dropped role is missed when the
server closes through od_router_detach.

Session A and session B log in as role R through Connection Manager. An admin
drops R. B then runs one query whose last row looks up R (session_user), so the
backend sends YbObjectDropped, followed by ErrorResponse and ReadyForQuery.

- control: B reads the whole reply. ConnMgr applies YbObjectDropped at
  ReadyForQuery, R's routes go inactive, and A's next query is refused.
- detach:  B has a tiny receive buffer, does not read, and closes its socket.
  ConnMgr has parsed YbObjectDropped but is stuck flushing to B before it
  reaches ReadyForQuery, so it closes the server through od_router_detach.
  Without the fix the flag is dropped there, R's routes stay active, and A's
  next query still runs.

Usage: uv run repro.py --host 127.0.0.1 --port 5433 [--tries 40]
Exit code 1 if the bug reproduced (A still served after a detach trial).
"""
import argparse
import socket
import struct
import sys
import time

import psycopg

ADMIN = dict(user="yugabyte", dbname="yugabyte")


def admin(args):
    return psycopg.connect(host=args.host, port=args.port, autocommit=True, **ADMIN)


def startup(sock, user, db):
    body = struct.pack("!I", 196608)
    for k, v in (("user", user), ("database", db)):
        body += k.encode() + b"\0" + v.encode() + b"\0"
    body += b"\0"
    sock.sendall(struct.pack("!I", len(body) + 4) + body)
    buf = b""
    while True:
        while len(buf) < 5:
            chunk = sock.recv(65536)
            if not chunk:
                raise RuntimeError("closed during startup")
            buf += chunk
        typ, ln = buf[0:1], struct.unpack("!I", buf[1:5])[0]
        while len(buf) < 1 + ln:
            buf += sock.recv(65536)
        if typ == b"E":
            raise RuntimeError("startup error: %r" % buf[5:1 + ln])
        if typ == b"R" and struct.unpack("!I", buf[5:9])[0] != 0:
            raise RuntimeError("needs a password; run with trust auth")
        buf = buf[1 + ln:]
        if typ == b"Z":
            return


def query_msg(sql):
    b = sql.encode() + b"\0"
    return b"Q" + struct.pack("!I", len(b) + 4) + b


def read_until_ready(sock):
    """Read a whole reply; return the message types seen."""
    seen, buf = [], b""
    while True:
        while len(buf) < 5:
            chunk = sock.recv(1 << 20)
            if not chunk:
                return seen
            buf += chunk
        typ, ln = buf[0:1], struct.unpack("!I", buf[1:5])[0]
        while len(buf) < 1 + ln:
            chunk = sock.recv(1 << 20)
            if not chunk:
                return seen
            buf += chunk
        seen.append(typ.decode())
        buf = buf[1 + ln:]
        if typ == b"Z":
            return seen


def a_is_served(conn):
    try:
        conn.execute("SELECT 1").fetchone()
        return True
    except psycopg.Error as e:
        return "refused: " + str(e).strip().splitlines()[0]


def trial(args, mode, rows, width):
    role = "r38543"
    with admin(args) as c:
        c.execute(f"DROP ROLE IF EXISTS {role}")
        c.execute(f"CREATE ROLE {role} LOGIN")
    a = psycopg.connect(host=args.host, port=args.port, user=role, dbname="yugabyte", autocommit=True)
    a.execute("SELECT 1").fetchone()  # A's backend is now an idle server in R's pool

    b = socket.socket()
    if mode == "detach":
        b.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024)
    b.connect((args.host, args.port))
    startup(b, role, "yugabyte")

    with admin(args) as c:
        c.execute(f"DROP ROLE {role}")
    time.sleep(args.settle)

    sql = (f"SELECT CASE WHEN g < {rows} THEN repeat('x', {width}) "
           f"ELSE session_user::text END FROM generate_series(1, {rows}) g")
    b.sendall(query_msg(sql))
    if mode == "control":
        read_until_ready(b)
        b.close()
    else:
        time.sleep(args.stall)  # backend finishes; ConnMgr stalls flushing to B
        b.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
        b.close()  # RST, with ConnMgr's write to B still pending
    time.sleep(args.settle)
    served = a_is_served(a)
    a.close()
    return served


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=5433)
    p.add_argument("--tries", type=int, default=40)
    p.add_argument("--settle", type=float, default=1.5)
    p.add_argument("--stall", type=float, default=1.0)
    args = p.parse_args()

    ctl = trial(args, "control", 20, 100)
    print(f"control (B reads the reply): A served after DROP ROLE -> {ctl}")
    if ctl is True:
        print("control did not refuse A; ConnMgr does not apply YbObjectDropped here at all")
        return 2

    reproduced = 0
    for i in range(args.tries):
        rows = 200 + 37 * i
        width = 8000 + 211 * i
        served = trial(args, "detach", rows, width)
        print(f"detach try {i:2d} rows={rows:5d} width={width:5d}: A served -> {served}")
        if served is True:
            reproduced += 1
    print(f"\n{reproduced}/{args.tries} detach trials left the dropped role's session A served")
    return 1 if reproduced else 0


if __name__ == "__main__":
    sys.exit(main())
