#!/usr/bin/env python3
"""Run XRouter 505p with an AX.25 KISS interface on TCP for radio recordings.

Usage:
    radio-bridge.py <xrouter-host-dir> [port]

<xrouter-host-dir> holds the extracted XRouter binary as xrouter and its skel
directory. The bridge copies the test XRouter config into a fresh temp data
directory, replaces the loopback interface with an ASYNC KISS interface on a
pty, starts XRouter, and listens on 127.0.0.1 (port 18101 by default), relaying
raw KISS bytes to and from the pty. It accepts one client at a time and keeps
state across sequential clients until interrupted.
"""

import os
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import termios
import time

STOP = False


def stop(_signum, _frame):
    global STOP
    STOP = True


def main():
    if len(sys.argv) < 2:
        sys.exit('usage: radio-bridge.py <xrouter-host-dir> [port]')
    host_dir = os.path.abspath(sys.argv[1])
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 18101
    here = os.path.dirname(os.path.abspath(__file__))
    binary = os.path.join(host_dir, 'xrouter')
    skel = os.path.join(host_dir, 'skel')
    if not os.path.isfile(binary) or not os.path.isdir(skel):
        sys.exit('xrouter-host-dir must contain xrouter and skel/')

    data = tempfile.mkdtemp(prefix='xrouter-radio-')
    for item in os.listdir(skel):
        src = os.path.join(skel, item)
        dst = os.path.join(data, item)
        if os.path.isdir(src):
            shutil.copytree(src, dst)
        else:
            shutil.copy2(src, dst)
    os.makedirs(os.path.join(data, 'LOG'), exist_ok=True)
    os.makedirs(os.path.join(data, 'PMS'), exist_ok=True)

    master, slave = pty.openpty()
    pty_name = os.ttyname(slave)
    attrs = termios.tcgetattr(slave)
    attrs[0] = attrs[1] = attrs[3] = 0
    attrs[2] = termios.CS8 | termios.CREAD | termios.CLOCAL
    attrs[4] = attrs[5] = termios.B1200
    termios.tcsetattr(slave, termios.TCSANOW, attrs)
    os.set_blocking(master, False)

    cfg = open(os.path.join(here, 'XROUTER.CFG')).read()
    cfg = cfg.replace('TELNETPORT=23', 'TELNETPORT=18223')
    old = '''INTERFACE=1
    TYPE=LOOPBACK
    PROTOCOL=KISS
    MTU=256
ENDINTERFACE

PORT=1
    ID=Loopback
    INTERFACENUM=1
ENDPORT'''
    new = f'''INTERFACE=1
    TYPE=ASYNC
    ID=KissTnc
    COM={pty_name}
    SPEED=1200
    PROTOCOL=KISS
    MTU=256
ENDINTERFACE

PORT=1
    ID=Radio
    INTERFACENUM=1
    FRACK=3000
    RESPTIME=200
    RFBAUDS=1200
    PACLEN=256
    MAXFRAME=4
ENDPORT'''
    if old not in cfg:
        sys.exit('XROUTER.CFG no longer has the expected loopback interface block')
    open(os.path.join(data, 'XROUTER.CFG'), 'w').write(cfg.replace(old, new))
    for name in ('ACCESS.SYS', 'USERPASS.SYS'):
        shutil.copy2(os.path.join(here, name), os.path.join(data, name))

    log = open(os.path.join(data, 'stdout.log'), 'wb')
    proc = subprocess.Popen([binary], cwd=data, stdout=log, stderr=subprocess.STDOUT)
    time.sleep(2)

    server = socket.socket()
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(('127.0.0.1', port))
    server.listen(1)
    server.setblocking(False)

    print(f'XRouter data: {data}', flush=True)
    print(f'KISS TCP on 127.0.0.1:{port} (Ctrl-C to stop)', flush=True)

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    conn = None
    try:
        while not STOP and proc.poll() is None:
            rlist = [server, master] + ([conn] if conn else [])
            ready, _, _ = select.select(rlist, [], [], 0.2)
            if server in ready:
                client, _addr = server.accept()
                client.setblocking(False)
                conn = client
                print('client connected', flush=True)
            if conn and conn in ready:
                try:
                    chunk = conn.recv(65536)
                except BlockingIOError:
                    chunk = b''
                if not chunk:
                    conn.close()
                    conn = None
                    print('client closed', flush=True)
                else:
                    os.write(master, chunk)
            if master in ready:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    chunk = b''
                if chunk and conn:
                    try:
                        conn.sendall(chunk)
                    except OSError:
                        pass
    finally:
        if conn:
            conn.close()
        server.close()
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
        log.close()
        print(f'XRouter log directory: {data}/LOG', flush=True)


if __name__ == '__main__':
    main()
