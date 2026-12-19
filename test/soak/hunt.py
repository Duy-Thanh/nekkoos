#!/usr/bin/env python3
"""H0: săn lỗi hiếm (reset im lặng, Ring-3 page fault với ngữ cảnh hỏng) và GIỮ LẠI trạng thái máy.
Mỗi lượt: boot -> login -> workload (memtest, stress, top) trong khi một vòng theo dõi đọc serial 0.2 s/lần.
Khi gặp dấu hiệu (FAULT IN RING 3, PANIC, hoặc QEMU tạm dừng vì shutdown/triple fault):
  `stop` máy, lưu `info registers -a`, `info lapic`, `info status`, và `dump-guest-memory` (nén) vào test/soak/hunt/<ts>/.
Chế độ:
  (mặc định)  KVM, nhanh, gần điều kiện thật.
  --rr        TCG + -icount rr=record. CHƯA DÙNG ĐƯỢC (2026-12-18): TCG thường boot tới login trong 16 s (-m 1G),
              nhưng thêm rr=record thì sau 200 s serial vẫn trống. Cần tìm nguyên nhân (pflash/SMM/net/SMP với rr).
Dùng: python3 test/soak/hunt.py [--rr] [N lượt]"""
import os, re, sys, time, subprocess
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'automation'))
import smoke_test as st

OUT = os.path.join(os.path.dirname(__file__), 'hunt')
SIGNS = re.compile(r'=== HV|SEGMENTATION FAULT IN RING 3|KERNEL PANIC|PANIC|SCHED ALARM|freed frame was written|use-after-free')

def qemu_args(rr, rrfile):
    a = list(st.QEMU_ARGS)
    a += ['-action', 'shutdown=pause', '-action', 'panic=pause']   # triple fault không reset: máy dừng, còn nguyên trạng thái
    if rr:
        i = a.index('kvm'); a[i] = 'tcg'
        a += ['-icount', 'shift=auto,rr=record,rrfile=' + rrfile]
    return a

def status():
    return st.mon_send(['info status'])

def clean(t):
    t = re.sub(r'\x1b\[[0-9;]*[A-Za-z]', '', t)
    return t.replace('\r', '')

def capture(tag, why, rr_file):
    d = os.path.join(OUT, time.strftime('%Y%m%d-%H%M%S') + '-' + tag)
    os.makedirs(d, exist_ok=True)
    st.mon_send(['stop'])
    for name, cmd in (('status', 'info status'), ('registers', 'info registers -a'), ('lapic', 'info lapic')):
        open(os.path.join(d, name + '.txt'), 'w').write(clean(st.mon_send([cmd], 0.5)))
    st.mon_send(['dump-guest-memory -z ' + os.path.join(d, 'guest.dump.z')], 1.0)
    time.sleep(8)   # cho dump xong
    open(os.path.join(d, 'why.txt'), 'w').write(why + '\n')
    st.archive_serial_log('hunt-' + tag)
    if rr_file and os.path.exists(rr_file):
        os.replace(rr_file, os.path.join(d, 'record.rr'))
    return d

def workload_step(i):
    if os.environ.get('HUNT_SELFTEST'):
        st.type_text(['run stress~1.exe\n', 'f'][min(i, 1)]); return   # tự kiểm: ép một page fault để thử đường bắt
    steps = ['run memtest.exe\n', 'run stress~1.exe\n', 'q', 'run top.exe\n', 'q', 'ls\n']
    st.type_text(steps[i % len(steps)])

def one(n, rr):
    open(st.SERIAL_LOG, 'wb').close()
    rrfile = '/tmp/nekko-hunt.rr'
    p = subprocess.Popen(qemu_args(rr, rrfile), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    found = None
    try:
        res = st.Result()
        if not st.step_boot_to_login(res):
            return 'no-boot'
        if not st.step_login(res):
            return 'no-login'
        t0 = time.time(); k = 0
        while time.time() - t0 < (240 if rr else 12):
            log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
            m = SIGNS.search(log)
            if m: found = ('log', m.group(0)); break
            if 'paused' in status() and 'shutdown' in status(): found = ('triple-fault', 'QEMU paused on shutdown'); break
            if log.count('BdsDxe: starting') > 1: found = ('reset', 'guest rebooted'); break
            if int(time.time() - t0) // 6 > k: workload_step(k); k += 1
            time.sleep(0.2)
        if found:
            d = capture('%d-%s' % (n, found[0]), found[1], rrfile if rr else None)
            print('CAUGHT', found, d, flush=True)
            return 'caught'
        return 'clean'
    finally:
        p.kill(); p.wait()
        subprocess.run(['pkill', '-9', '-x', 'qemu-system-x86'])
        for f in ('hdd.img.lock',):
            try: os.remove(os.path.join(os.path.dirname(st.HDD), f))
            except OSError: pass

if __name__ == '__main__':
    rr = '--rr' in sys.argv
    nums = [a for a in sys.argv[1:] if a.isdigit()]
    N = int(nums[0]) if nums else 20
    tally = {}
    for n in range(1, N + 1):
        r = one(n, rr); tally[r] = tally.get(r, 0) + 1
        print(n, r, flush=True)
    print('SUMMARY', tally)
