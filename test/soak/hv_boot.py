#!/usr/bin/env python3
"""Boot một lần với HV bật (-cpu host, fw_cfg opt/nekko_hv); in các dòng HV và trạng thái. Dùng: python3 test/soak/hv_boot.py [giây]"""
import os, sys, time, subprocess
sys.path.insert(0, os.path.join(os.path.dirname(__file__), '..', 'automation'))
import smoke_test as st
def hv_args():
    a = list(st.QEMU_ARGS)
    a += ['-cpu', 'host', '-fw_cfg', 'name=opt/nekko_hv,string=1',
          '-action', 'shutdown=pause', '-action', 'panic=pause']
    return a
if __name__ == '__main__':
    wait = int(sys.argv[1]) if len(sys.argv) > 1 else 40
    st.cleanup(); open(st.SERIAL_LOG, 'wb').close()
    p = subprocess.Popen(hv_args(), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    t = time.time(); login = False
    try:
        while time.time() - t < wait:
            log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
            if 'Username:' in log: login = True; break
            if '=== HV' in log or 'HV: VM' in log: break
            time.sleep(0.5)
        log = open(st.SERIAL_LOG, 'rb').read().decode('latin1')
        print('\n'.join(l for l in log.splitlines() if 'HV' in l or '===' in l or l.startswith(('exit','guest','RAX','RCX','RDX','RBX','RBP','RSI','RDI','instr','qualif','last','total')) or l[:1] in '0123456789ABCDEF' and len(l) > 30)[:3000])
        print('LOGIN REACHED' if login else 'NO LOGIN', 'in', int(time.time() - t), 's')
        print(st.mon_send(['info status']).replace('\x1b[K','')[-60:])
    finally:
        p.kill(); p.wait(); subprocess.run(['pkill', '-9', '-x', 'qemu-system-x86'])
        try: os.remove(os.path.join(os.path.dirname(st.HDD), 'hdd.img.lock'))
        except OSError: pass
