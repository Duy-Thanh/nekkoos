#!/usr/bin/env python3
"""Soak: N boots, mỗi lần boot -> login -> mem -> run memtest/stress ngắn -> mem -> shutdown.
Báo: số boot không tới login, reset bất ngờ (BdsDxe xuất hiện >1 lần), panic/INVARIANT/ALARM/fault, và RAM trống lệch giữa hai lần `mem`.
Dùng: python3 test/soak/boot_soak.py [N]"""
import os, re, sys, time, subprocess
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'automation'))
import smoke_test as st

BAD = re.compile(r'PANIC|INVARIANT|SCHED ALARM|FAULT IN RING|EXCEPTION 0x|freed frame was written|use-after-free|AUDIT')
def mem_mb(text):
    m = re.findall(r'Free memory:\s*(\d+)', text)
    return int(m[-1]) if m else None

def one(i):
    open(st.SERIAL_LOG, 'wb').close()
    p = subprocess.Popen(st.QEMU_ARGS, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    r = {'boot': False, 'login': False, 'reset': False, 'bad': [], 'leak': None}
    try:
        res = st.Result()
        if not st.step_boot_to_login(res): return r
        r['boot'] = True
        if not st.step_login(res): return r
        r['login'] = True
        st.wait_quiet(timeout=10, quiet_for=2)
        o = st.serial_size(); st.type_text("mem\n"); st.wait_quiet(timeout=8, quiet_for=1)
        a = mem_mb(st.tail_since_bytes(o))
        st.type_text("run memtest.exe\n"); st.wait_quiet(timeout=20, quiet_for=2)
        st.type_text("run stress~1.exe\n"); time.sleep(3); st.type_text("q"); st.wait_quiet(timeout=10, quiet_for=2)
        o = st.serial_size(); st.type_text("mem\n"); st.wait_quiet(timeout=8, quiet_for=1)
        b = mem_mb(st.tail_since_bytes(o))
        if a is not None and b is not None and a != b: r['leak'] = (a, b)
        log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
        r['reset'] = log.count('BdsDxe: starting') > 1
        r['bad'] = sorted(set(BAD.findall(log)))
        if r['reset'] or r['bad']: st.archive_serial_log('soak%d' % i)
    finally:
        p.kill(); p.wait()
        subprocess.run(['pkill', '-9', '-x', 'qemu-system-x86'])
        try: os.remove(os.path.join(os.path.dirname(st.HDD), 'hdd.img.lock'))
        except OSError: pass
    return r

n = int(sys.argv[1]) if len(sys.argv) > 1 else 30
tot = {'boot': 0, 'login': 0, 'reset': 0, 'bad': 0, 'leak': 0}
for i in range(1, n + 1):
    r = one(i)
    tot['boot'] += r['boot']; tot['login'] += r['login']; tot['reset'] += r['reset']
    tot['bad'] += bool(r['bad']); tot['leak'] += r['leak'] is not None
    print(i, r, flush=True)
print('SUMMARY', n, tot)
