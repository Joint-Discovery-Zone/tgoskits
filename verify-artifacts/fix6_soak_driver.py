#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# fix3 round driver — clone of /tmp/soak_fix.py (= /tmp/soak.py) with fix3 naming
# and probe8 fix3 judges. Archive verify-artifacts/fix3_rNN_<variant>.log(+.sig),
# NN from 01, never overwrite fix_r*/fix2_r*/soak_r*/.baseline*.
# Robustness fixes learned (from soak.py):
#   (1) every send() is prefixed with Ctrl-C (0x03) to clear the guest shell's
#       stuck '>' continuation state caused by garbled multi-line uploads.
#   (2) the storm is launched as self-contained `nohup sh -c "while true; do ...; done" &`
#       loops (they survive after the launching shell exits; plain `(...) &` loops get reaped).
import os, time, subprocess, base64

ROOT = '/workspace/tgoskits'
SER_IN = '/tmp/serial_in'
SER_OUT = '/tmp/serial_out.log'
RESULTS = '/tmp/soak_fix6_results.log'
BOOT = '/tmp/boot_instr.sh'
MIXED = '/tmp/mixed.c'
FORK = '/tmp/fork200.c'
SOAK_MAX_ROUNDS = int(os.environ.get('SOAK_MAX_ROUNDS', '12'))
ROUND_TIMEOUT = int(os.environ.get('ROUND_TIMEOUT', '900'))

def log(msg):
    line = time.strftime('%H:%M:%S') + ' ' + msg
    with open(RESULTS, 'a') as f:
        f.write(line + '\n')
    print(line, flush=True)

def sh(cmd, t=30):
    try:
        return subprocess.run(['bash','-c',cmd], capture_output=True, text=True, timeout=t).stdout
    except Exception as e:
        return 'ERR:'+str(e)

def send(cmd):
    # HARNESS-HARDEN (fix6 2): FIFO open() hangs forever on a dead bridge
    # (fix5-R7 lesson: caller must FAIL explicitly); wrap in a timeout shell.
    try:
        with open('/tmp/soak_cmd.tmp', 'w') as f:
            f.write('\003' + cmd + '\n')
    except Exception as e:
        log('send tmp err '+str(e)); return
    out = sh("cat /tmp/soak_cmd.tmp > %s" % SER_IN, t=8)
    if out.startswith('ERR:'):
        log('send FAIL (bridge dead/timeout): %s' % out[:80])

def upload_singleline(local_path, guest_path):
    b = open(local_path,'rb').read()
    b64 = base64.b64encode(b).decode()
    send("echo '%s' | base64 -d > %s && echo UPLOAD_OK_%s" % (b64, guest_path, os.path.basename(guest_path)))
    time.sleep(2 + len(b64)//600)

def ser_tail(n=400):
    return sh("tail -%d %s" % (n, SER_OUT))

def boot():
    sh("pkill -9 -f qemu-system; pkill -9 -f serial_bridge; sleep 1")
    sh("rm -f %s %s; touch %s" % (SER_OUT, SER_IN, SER_IN))
    sh("nohup %s > /tmp/qemu_soak.log 2>&1 &" % BOOT)
    for _ in range(60):
        time.sleep(2)
        out = ser_tail(200)
        if 'root@starry' in out or 'WTRACE' in out or 'NSCTOR' in out or '/ #' in out:
            time.sleep(2)
            return True
    return False

def qemu_alive():
    return sh("pgrep -f qemu-system-x86_64 | wc -l").strip() not in ('0','')

# fix3 judges (PROBE8-DESIGN.md 5.2 + :268-269):
#   panic=0; [IDXTREE] BAD node=0; [IDXTREE] BAD-ENTRY=0; [SLOTHANDLE] BAD slot=0;
#   [SLOTHANDLE] BAD-USERVAL counted (non-gate); [SHADOW] MISMATCH=0;
#   probe self-trap #PF=0; storm_delta in fix2 baseline band (checked offline).
def scan_signature():
    out = sh("cat %s" % SER_OUT)
    asv = {}
    for line in out.splitlines():
        if 'ASV] BRANCH=' in line:
            br = line.split('ASV] BRANCH=')[1].split()[0]
            asv[br] = asv.get(br,0)+1
    keys = ('panic','RuntimeFailure','InvalidHandle','Multiple Errors','drop_slow','reason')
    panic = any(k in out for k in keys)
    runa = 'drop_slow' in out
    judges = {
        'slothandle_bad': out.count('[SLOTHANDLE] BAD slot='),
        'slothandle_userval': out.count('BAD-USERVAL'),
        'shadow_mismatch': out.count('[SHADOW] MISMATCH'),
        'idxtree_bad': out.count('[IDXTREE] BAD'),
        'idxtree_badentry': out.count('[IDXTREE] BAD-ENTRY'),
        'cowanchor_bad': out.count('[COWANCHOR] BAD'),
        # probe batch (b): the IrqWaitNode state-word sentinel line
        'irqcell_bad': out.count('[IRQCELL] BAD'),
        # fix6 probes: reap-signal write-point watch + IrqWaitCell read points
        'reapwatch_lines': out.count('[REAPWATCH]'),
        'reapwatch_suspect': sum(1 for l in out.splitlines() if '[REAPWATCH]' in l and 'old=(true,' in l),
        'irqcell_rp': out.count('[IRQCELL] READ'),
        'pddrop_out': out.count('[PDDROP]'),
    }
    return asv, panic, runa, judges

def archive(variant, rnd, asv, panic, runa, judges):
    dest = '/workspace/tgoskits/verify-artifacts/fix6_r%02d_%s.log' % (rnd, variant)
    sh("cp %s %s 2>/dev/null" % (SER_OUT, dest))
    sh("grep -i 'ASV] BRANCH\\|panic\\|drop_slow\\|RuntimeFailure\\|InvalidHandle\\|Multiple Errors\\|NSDROP\\|reason\\|SLOTHANDLE\\|SHADOW\\|IDXTREE\\|COWANCHOR\\|REAPWATCH\\|IRQCELL' %s > %s.sig 2>/dev/null" % (SER_OUT, dest))
    sh("grep -a '\[PDDROP\]' %s | sed 's/^/[PDDROP-OUTEVT] /' >> %s.sig 2>/dev/null" % (SER_OUT, dest))
    log("ARCHIVE rnd=%d variant=%s panic=%s runA=%s asv=%s judges=%s -> %s" % (rnd, variant, panic, runa, asv, judges, dest))

def launch_storm(variant):
    # kill any old, then spawn self-contained nohup loops (survive after this shell exits)
    send("pkill -9 -f fork200; pkill -9 -f /tmp/mixed; sleep 1")
    time.sleep(2)
    if variant == 'mixed':
        for _ in range(6):
            send("nohup sh -c 'while true; do /tmp/mixed 6 >/dev/null 2>&1; done' >/dev/null 2>&1 &")
            time.sleep(0.4)
        for _ in range(3):
            send("nohup sh -c 'while true; do /tmp/fork200 >/dev/null 2>&1; done' >/dev/null 2>&1 &")
            time.sleep(0.4)
    else:
        for _ in range(8):
            send("nohup sh -c 'while true; do /tmp/fork200 >/dev/null 2>&1; done' >/dev/null 2>&1 &")
            time.sleep(0.4)
    send("echo STORM_LAUNCHED_%s" % variant)
    time.sleep(3)

def run_round(rnd, variant):
    log("ROUND %d start variant=%s" % (rnd, variant))
    if not boot():
        log("ROUND %d boot timeout" % rnd); return
    time.sleep(3)
    # build workloads
    upload_singleline(FORK, '/tmp/fork200.c')
    if variant == 'mixed':
        upload_singleline(MIXED, '/tmp/mixed.c')
        send("cc -O2 -pthread -o /tmp/mixed /tmp/mixed.c && echo BUILT_mix")
        time.sleep(12)
    send("cc -O2 -o /tmp/fork200 /tmp/fork200.c && echo BUILT_fork")
    time.sleep(12)
    launch_storm(variant)
    # verify storm active
    a = int(sh("grep -c PDDROP %s" % SER_OUT).strip() or 0)
    time.sleep(10)
    b = int(sh("grep -c PDDROP %s" % SER_OUT).strip() or 0)
    log("ROUND %d storm_delta=%d" % (rnd, b-a))
    # monitor: fix3 HIT = legacy panic/ASV OR any probe8 judge hit
    start = time.time()
    while time.time() - start < ROUND_TIMEOUT:
        time.sleep(20)
        asv, panic, runa, judges = scan_signature()
        judge_hit = (judges['slothandle_bad'] > 0 or judges['shadow_mismatch'] > 0
                     or judges['idxtree_bad'] > 0 or judges['idxtree_badentry'] > 0
                     or judges['cowanchor_bad'] > 0
                     or judges['irqcell_bad'] > 0
                     or judges['reapwatch_suspect'] > 0)
        if asv or panic or judge_hit or not qemu_alive():
            log("ROUND %d HIT asv=%s panic=%s runA=%s alive=%s judges=%s" % (rnd, asv, panic, runa, qemu_alive(), judges))
            archive(variant, rnd, asv, panic, runa, judges); return
    asv, panic, runa, judges = scan_signature()
    log("ROUND %d timeout asv=%s panic=%s runA=%s judges=%s" % (rnd, asv, panic, runa, judges))
    archive(variant, rnd, asv, panic, runa, judges)

def main():
    log("FIX6 SOAK start max_rounds=%d round_timeout=%d" % (SOAK_MAX_ROUNDS, ROUND_TIMEOUT))
    for rnd in range(1, 13):
        # fix5: fork200-heavy (3/3 HITs so far were fork200 rounds)
        variant = 'mixed' if (rnd % 3 == 0) else 'fork200'
        try:
            run_round(rnd, variant)
        except Exception as e:
            log("ROUND %d EXC %s" % (rnd, e))
        time.sleep(5)
    log("FIX6 SOAK complete")

if __name__ == '__main__':
    main()
