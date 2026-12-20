#!/usr/bin/env python3
"""Kiểm kênh lệnh COM2 của nekkohv (opt/nekko_hvdebug): status/regs/trace/translate/dump/stop/go,
và kênh phải KHÔNG hoạt động khi thiếu opt/nekko_hvdebug. Cần KVM lồng (-cpu host)."""
import os, sys, time, socket, subprocess, re
sys.path.insert(0, os.path.dirname(__file__))
import smoke_test as st

SOCK = os.path.join(os.path.dirname(st.SERIAL_LOG), 'hv-com2.sock')

def start(debug):
    st.cleanup(); open(st.SERIAL_LOG, 'wb').close()
    try: os.remove(SOCK)
    except OSError: pass
    a = list(st.QEMU_ARGS) + ['-cpu', 'host', '-fw_cfg', 'name=opt/nekko_hv,string=1',
                              '-serial', f'unix:{SOCK},server=on,wait=off']
    if debug: a += ['-fw_cfg', 'name=opt/nekko_hvdebug,string=1']
    p = subprocess.Popen(a, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    for _ in range(100):
        if os.path.exists(SOCK): break
        time.sleep(0.1)
    return p

def wait_login(t=60):
    t0 = time.time()
    while time.time() - t0 < t:
        if 'Username:' in open(st.SERIAL_LOG, 'rb').read().decode('latin1'): return True
        time.sleep(0.5)
    return False

def ask(s, cmd, wait=3.0):
    s.sendall(cmd.encode() + b'\n')
    buf = b''; t0 = time.time(); s.settimeout(0.5)
    while time.time() - t0 < wait:
        try:
            d = s.recv(4096)
            if not d: break
            buf += d
            if buf.rstrip().endswith(b'hv>') and time.time() - t0 > 0.3: break
        except socket.timeout:
            if buf.rstrip().endswith(b'hv>'): break
    return buf.decode('latin1').replace('\r', '')

def stop(p):
    p.kill(); p.wait(); subprocess.run(['pkill', '-9', '-x', 'qemu-system-x86'])
    for f in (SOCK, os.path.join(os.path.dirname(st.HDD), 'hdd.img.lock')):
        try: os.remove(f)
        except OSError: pass

res = []
def run_hvtest():
    """Chạy hvtest.exe và chờ nó báo sẵn sàng, đo trên log từ mốc trước lệnh."""
    off = os.path.getsize(st.SERIAL_LOG)
    st.type_text('run hvtest.exe\n')
    for _ in range(60):
        if 'hvtest ready' in st.tail_since_bytes(off): return True
        time.sleep(0.5)
    return False


def check(name, ok, info=''):
    ok = bool(ok)
    if not ok:
        import shutil; os.makedirs('test/automation/logs', exist_ok=True)
        shutil.copy(st.SERIAL_LOG, 'test/automation/logs/hv_debug-fail-%d.log' % len(res))
    res.append(ok); print(('  [PASS] ' if ok else '  [FAIL] ') + name + (' - ' + info[:120].replace('\n', ' | ') if not ok else ''))

p = start(True)
try:
    check('boot to login with debug channel', wait_login())
    s = socket.socket(socket.AF_UNIX); s.connect(SOCK)
    ask(s, '')
    out = ask(s, 'help');       check('help', 'status' in out and 'translate' in out, out)
    out = ask(s, 'status');     m = re.search(r'cores\s*:\s*0*([0-9A-F]+)', out); mu = re.search(r'cores up\s*:\s*0*([0-9A-F]+)', out)
    check('status shows 2 cores planned and 2 actually running under the HV', m is not None and m.group(1) == '2' and mu is not None and mu.group(1) == '2' and 'exits' in out, out)
    out = ask(s, 'regs');       check('regs', 'guest RIP' in out and 'guest CR3' in out, out)
    out = ask(s, 'trace 8');    check('trace lists CR3 loads (reason 1C)', re.search(r'^0*1C ', out, re.M) is not None, out)
    cr3 = re.search(r'guest CR3\s*:\s*([0-9A-F]+)', ask(s, 'regs'))
    out = ask(s, 'translate 0x1000')
    check('translate walks the guest tables', re.search(r'^L0*4 ', out, re.M) and ('phys' in out or 'not present' in out), out)
    out = ask(s, 'dump 0x100000 16'); check('dump guest memory', '0000000000100000:' in out, out)
    arena = re.search(r'arena base\s+([0-9A-F]+)', open(st.SERIAL_LOG, 'rb').read().decode('latin1'))
    if arena:
        out = ask(s, 'dump 0x%x 16' % int(arena.group(1), 16)); check('dump of HV memory refused', 'refused' in out, out)
    out = ask(s, 'threads');    check('thread table registered and listed', re.search(r'slots\s+0*100', out) and re.search(r'^0+\d: ', out, re.M), out)
    out = ask(s, 'notes', 6)
    check('kernel annotation (hypercall 1) reaches the trace', re.search(r'note "kernel: "\s+note "memory r"\s+note "eady"', out), out[-300:])
    out = ask(s, 'regions');    check('kernel stacks registered (hypercall 2)', re.search(r'regions\s*:\s*0*[1-9A-F]', out) and 'kind 0000000000000001' in out, out)
    out = ask(s, 'stop');       check('stop', 'stopped' in out, out)
    time.sleep(1.5)
    n1 = open(st.SERIAL_LOG, 'rb').read().decode('latin1').count('\n'); time.sleep(2)
    n2 = open(st.SERIAL_LOG, 'rb').read().decode('latin1').count('\n')
    out = ask(s, 'status');     check('status answers while stopped', 'stopped' in out, out)
    out = ask(s, 'go');         check('go', 'running' in out, out)
    out = ask(s, 'bogus');      check('unknown command', 'unknown' in out, out)
    # flight dump: một #PF Ring-3 cố ý (phím 'f' của stresstest) phải ra dump đầy đủ và máy vẫn chạy tiếp
    time.sleep(3); st.type_text('root\n'); st.wait_for(r'Password:', timeout=20, window=200)
    st.type_text('nekko123\n'); st.wait_for(r'root@nekkoOS#', timeout=25, window=400)
    st.type_text('run stress~1.exe\n'); time.sleep(4); st.type_text('f')
    for _ in range(40):
        log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
        if 'stack at RSP' in log and 'EXCEPTION 0x0E' in log: break
        time.sleep(0.5)
    time.sleep(1)
    log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
    check('user #PF produces a flight dump', 'HV flight dump: user page fault' in log and re.search(r'vector\s*: 0*0?E\b', log) and 'fault addr   : 00007FFFFFFFF000' in log and 'R15' in log and 'code at RIP' in log, log[-300:])
    st.type_text('\n'); time.sleep(2)
    alive = st.wait_for(r'root@nekkoOS#', timeout=20, window=600)
    check('system still alive after the injected fault', alive, open(st.SERIAL_LOG, 'rb').read().decode('latin1')[-400:])
    # COM2 bị giấu khỏi guest
    check('hvtest started', run_hvtest()); st.type_text('p')
    check('COM2 is hidden from the guest (reads 0xFF)', st.wait_for(r'hvtest: PORT HIDDEN', timeout=15, window=200))
    # guest đọc bộ nhớ của HV: bị chặn, HV báo và tiêm #GP, hệ thống còn sống
    arena = re.search(r'arena base\s+([0-9A-F]{16})', open(st.SERIAL_LOG, 'rb').read().decode('latin1'))
    st.type_text('\n'); time.sleep(1)
    check('hvtest started', run_hvtest()); st.type_text('m' + arena.group(1)[8:].lower())
    for _ in range(40):
        log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
        if 'guest touched HV memory' in log and 'stack at RSP' in log.split('guest touched HV memory')[-1] and 'EXCEPTION 0x0D' in log.split('guest touched HV memory')[-1]: break
        time.sleep(0.5)
    time.sleep(1)
    log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
    check('guest read of HV memory is refused and reported', 'guest touched HV memory' in log and 'hvtest: MEM READ' not in log, log[-300:])
    st.type_text('\n'); time.sleep(1)
    check('system alive after the HV-memory fault', st.wait_for(r'root@nekkoOS#', timeout=20, window=600))
    # đầu vào xấu từ ring 3 không được làm gì HV: XSETBV phải #GP cho guest, VMCALL phải #UD và KHÔNG được thi hành
    out = ask(s, 'threads'); base_stride = re.search(r'stride\s+([0-9A-F]{16})', out)
    check('baseline thread table has the real stride', base_stride is not None and int(base_stride.group(1), 16) >= 56, out[-200:])
    for key, tag, name in (('x', 'XSETBV', 'XSETBV from ring 3'), ('v', 'VMCALL', 'VMCALL from ring 3')):
        check('hvtest started (' + tag + ')', run_hvtest())
        off = os.path.getsize(st.SERIAL_LOG); st.type_text(key)
        for _ in range(30):
            seg = st.tail_since_bytes(off)
            if 'App Killed' in seg: break
            time.sleep(0.5)
        time.sleep(1); seg = st.tail_since_bytes(off)
        check(name + ': killed by a fault, never returns', ('hvtest: ' + name) in seg and 'App Killed' in seg and ('hvtest: ' + tag + ' RETURNED') not in seg, seg[-300:])
        st.type_text('\n'); time.sleep(1)
        check(name + ': system alive', st.wait_for(r'root@nekkoOS#', timeout=20, window=600))
    out = ask(s, 'threads'); now_stride = re.search(r'stride\s+([0-9A-F]{16})', out)
    check('ring-3 VMCALL did not change the thread table', now_stride is not None and base_stride is not None and now_stride.group(1) == base_stride.group(1), out[-200:])
    # đường lỗi của chính HV: ud2 trong host phải ra đúng vector 6, RIP thật, không treo vì lệch stack
    ask(s, 'hostfault', 3)
    time.sleep(1)
    log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
    check('fault inside the HV reports vector 6 and a RIP', 'exception inside the hypervisor' in log and re.search(r'vector\s*: 0*6\n', log.replace('\r', '')) and re.search(r'RIP\s*: [0-9A-F]{16}', log), log[-300:])
finally:
    stop(p)

p = start(False)
try:
    ok = wait_login()
    s = socket.socket(socket.AF_UNIX); s.connect(SOCK); s.settimeout(2)
    s.sendall(b'status\n'); time.sleep(1.5)
    try: d = s.recv(100)
    except socket.timeout: d = b''
    check('boot + channel silent without opt/nekko_hvdebug', ok and d == b'', repr(d))
    time.sleep(3); st.type_text('root\n'); st.wait_for(r'Password:', timeout=20, window=200)
    st.type_text('nekko123\n'); st.wait_for(r'root@nekkoOS#', timeout=25, window=400)
    check('hvtest started', run_hvtest()); st.type_text('p')
    check('without the debug channel COM2 is not hidden', st.wait_for(r'hvtest: PORT VISIBLE', timeout=15, window=200))
finally:
    stop(p)
print(f'  {sum(res)}/{len(res)} passed')
sys.exit(0 if all(res) else 1)
