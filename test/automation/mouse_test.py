#!/usr/bin/env python3
"""Mouse path end to end: QEMU PS/2 motion -> IRQ 12 -> kernel forwards the
bytes -> mouse daemon assembles packets -> display server moves its cursor.

The display server is started after boot (a late start must still get the
events), the screen is dumped, the mouse is moved, and the screen must change
while an untouched screen must not.

Run after ./build.sh (needs KVM).
"""
import os
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke_test as st
import subprocess

SHOT_DIR = os.path.join(st.REPO, "test", "automation", "logs")


def dump(name):
    """Screendump through the monitor; returns raw pixel bytes of the PPM."""
    path = os.path.join(SHOT_DIR, name)
    if os.path.exists(path):
        os.remove(path)
    st.mon_send([f"screendump {path}"])
    for _ in range(50):
        if os.path.exists(path) and os.path.getsize(path) > 1000:
            time.sleep(0.2)
            break
        time.sleep(0.1)
    data = open(path, "rb").read()
    # P6\n<w> <h>\n255\n then pixels
    parts = data.split(b"\n", 3)
    return parts[3]


def differing(a, b):
    n = min(len(a), len(b)) // 3
    return sum(1 for i in range(n) if a[3 * i:3 * i + 3] != b[3 * i:3 * i + 3])


def main():
    print("=" * 60)
    print(" NekkoOS mouse test")
    print("=" * 60)
    st.require(st.OVMF, "OVMF firmware")
    st.require(st.HDD, "disk image (hdd.img)")
    st.cleanup()
    os.makedirs(SHOT_DIR, exist_ok=True)

    res = st.Result()
    qemu = None
    try:
        with open(st.SERIAL_LOG, "wb"):
            pass
        qemu = subprocess.Popen(st.QEMU_ARGS, stdout=subprocess.DEVNULL,
                                stderr=subprocess.DEVNULL)
        if not st.step_boot_to_login(res):
            st.die("OS did not reach login prompt within timeout")
        if not st.step_login(res):
            st.die("Login flow failed")
        time.sleep(4)   # the mouse daemon is still initialising the 8042

        st.type_text("daemon dsrv.exe\n")
        time.sleep(5)
        a = dump("mouse-a.ppm")
        b = dump("mouse-b.ppm")
        quiet = differing(a, b)
        res.record("screen is still without input", quiet < 50, f"{quiet} pixels differ")

        for _ in range(8):
            st.mon_send(["mouse_move 40 25"])
            time.sleep(0.1)
        time.sleep(1.5)
        c = dump("mouse-c.ppm")
        moved = differing(b, c)
        res.record("mouse motion reaches the display server", moved > 100,
                   f"{moved} pixels differ")
    finally:
        try:
            st.archive_serial_log("mouse")
        except Exception as exc:
            print(f"[!] could not archive serial log: {exc}")
        if qemu and qemu.poll() is None:
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
        st.cleanup()
    for name, status, detail in res.steps:
        print(f"  [{status}] {name} {detail}")
    print(f"\n  {res.passed}/{res.passed + res.failed} passed, {res.failed} failed")
    sys.exit(0 if res.failed == 0 else 1)


if __name__ == "__main__":
    main()
