#!/usr/bin/env python3
"""Săn lỗi khởi động lõi phụ dưới HV: mỗi lần chạy lưu serial, trạng thái HV (COM2), ảnh màn hình và
trạng thái QEMU (monitor). Lần "xấu" = không tới Username:, hoặc không đủ 2 lõi online, hoặc có dòng lỗi.
Dùng: python3 test/soak/hv_hunt.py N   (log ở test/soak/hv_hunt_logs/runK/)"""
import os, sys, time, socket, subprocess, shutil, re
here = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(here, '..', 'automation'))
import smoke_test as st

OUT = os.path.join(here, 'hv_hunt_logs')
SOCK = os.path.join(os.path.dirname(st.SERIAL_LOG), 'hv-com2.sock')

def mon(cmd, wait=1.0):
    s = socket.socket(socket.AF_UNIX); s.settimeout(wait)
    try:
        s.connect(st.MON_SOCK); time.sleep(0.2)
        try: s.recv(65536)
        except Exception: pass
        s.sendall(cmd.encode() + b'\n'); time.sleep(wait); buf = b''
        try:
            while True:
                d = s.recv(65536)
                if not d: break
                buf += d
        except Exception: pass
        return buf.decode('latin1')
    except Exception as e:
        return 'monitor error: %s' % e
    finally:
        s.close()

def ask(s, cmd, wait=3.0):
    s.sendall(cmd.encode() + b'\n'); buf = b''; t0 = time.time(); s.settimeout(0.5)
    while time.time() - t0 < wait:
        try:
            d = s.recv(4096)
            if not d: break
            buf += d
            if buf.rstrip().endswith(b'hv>') and time.time() - t0 > 0.3: break
        except socket.timeout:
            if buf.rstrip().endswith(b'hv>'): break
    return buf.decode('latin1').replace('\r', '')

def one(k):
    d = os.path.join(OUT, 'run%02d' % k); os.makedirs(d, exist_ok=True)
    st.cleanup(); open(st.SERIAL_LOG, 'wb').close()
    for f in (SOCK, st.MON_SOCK):
        try: os.remove(f)
        except OSError: pass
    a = list(st.QEMU_ARGS) + ['-cpu', 'host', '-fw_cfg', 'name=opt/nekko_hv,string=1',
        '-serial', f'unix:{SOCK},server=on,wait=off', '-fw_cfg', 'name=opt/nekko_hvdebug,string=1']
    p = subprocess.Popen(a, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        if os.path.exists(SOCK): break
        time.sleep(0.1)
    hv = socket.socket(socket.AF_UNIX); hv.connect(SOCK); ask(hv, '')
    t0 = time.time(); up = False
    while time.time() - t0 < 45:
        if 'Username:' in open(st.SERIAL_LOG, 'rb').read().decode('latin1'): up = True; break
        time.sleep(0.5)
    time.sleep(2)
    ser = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
    m = re.search(r'CPU Cores online: (\d+)', ser)
    online = int(m.group(1)) if m else -1
    bad = (not up) or online != 2 or re.search(r'PANIC|EXCEPTION|FATAL|Error|SCHED ALARM|failed', ser)
    hvtxt = ''
    for c in ('status', 'regs', 'threads', 'regions', 'trace'):
        hvtxt += '=== %s ===\n%s\n' % (c, ask(hv, c, 4))
    open(os.path.join(d, 'hv.txt'), 'w').write(hvtxt)
    ppm = os.path.join(d, 'screen.ppm'); mon('screendump ' + ppm, 1.5)
    if bad:
        open(os.path.join(d, 'qemu.txt'), 'w').write('=== info registers -a ===\n' + mon('info registers -a', 2) +
            '\n=== info lapic ===\n' + mon('info lapic', 2) + '\n=== info cpus ===\n' + mon('info cpus', 1))
    shutil.copy(st.SERIAL_LOG, os.path.join(d, 'serial.log'))
    if not bad:
        try: os.remove(ppm)
        except OSError: pass
    p.kill(); p.wait(); subprocess.run(['pkill', '-9', '-x', 'qemu-system-x86'])
    for f in (SOCK, st.MON_SOCK, os.path.join(os.path.dirname(st.HDD), 'hdd.img.lock')):
        try: os.remove(f)
        except OSError: pass
    print('run %02d: %s up=%s online=%d' % (k, 'BAD' if bad else 'ok', up, online), flush=True)
    return bool(bad)

if __name__ == '__main__':
    n = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    shutil.rmtree(OUT, ignore_errors=True)
    nb = sum(one(k) for k in range(1, n + 1))
    print('done: %d bad of %d' % (nb, n))
