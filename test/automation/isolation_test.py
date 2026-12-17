#!/usr/bin/env python3
"""Negative tests for process isolation: each forbidden action must be refused.

Boots hdd.img, logs in as root (the strongest case: nothing a root *app* does
may bypass memory protection or port grants) and runs isotest.exe once per case.
"""

import os
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import smoke_test as st

# key, test name, fatal (the app is killed) or not
CASES = [
    ("i", "I/O port not granted to the process faults", True),
    ("w", "writing to own code faults (W^X)", True),
    ("x", "executing data faults (NX)", True),
    ("g", "guard page faults", True),
    ("p", "syscall refuses a buffer that runs off a mapping", False),
]


def run_case(res, key, name, fatal):
    offset = st.serial_size()
    st.type_text("run isotest.exe\n")
    if not st.wait_for(r"isotest ready", timeout=20, window=20):
        res.record(name, False, "isotest.exe did not start")
        return
    st.type_text(key)
    st.wait_quiet(timeout=15, quiet_for=2)
    out = st.tail_since_bytes(offset).replace("\r", "")
    refused = "IN RING 3" in out if fatal else "OK range refused" in out
    res.record(name, refused and "BAD" not in out,
               "" if refused and "BAD" not in out else repr(out[-200:]))


def main():
    print("=" * 60)
    print(" NekkoOS isolation test")
    print("=" * 60)
    st.require(st.OVMF, "OVMF firmware")
    st.require(st.HDD, "disk image (hdd.img)")
    st.cleanup()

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
        for case in CASES:
            run_case(res, *case)
        ok, out = st.run_cmd("uname", quiet_for=1.5)
        res.record("system still works afterwards", "NekkoOS Microkernel" in out)
    finally:
        try:
            st.archive_serial_log("isolation")
        except Exception as exc:
            print(f"[!] could not archive serial log: {exc}")
        if qemu and qemu.poll() is None:
            qemu.terminate()
            try:
                qemu.wait(timeout=5)
            except subprocess.TimeoutExpired:
                qemu.kill()
        st.cleanup()

    print(f"\n  {res.passed}/{res.passed + res.failed} passed, {res.failed} failed")
    sys.exit(0 if res.failed == 0 else 1)


if __name__ == "__main__":
    main()
