"""Stands in for the ESP32 over a pseudo-terminal, so the board paths can be exercised with no board."""
import os, pty, select, subprocess, sys, time

master, slave = pty.openpty()
dev = os.ttyname(slave)
print(f"fake board on {dev}", flush=True)

app = subprocess.Popen([sys.argv[1], "dash", f"serial={dev}"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

got = []
def pump(seconds):
    end = time.time() + seconds
    while time.time() < end:
        r, _, _ = select.select([master], [], [], 0.2)
        if r:
            data = os.read(master, 4096).decode("latin-1", "replace")
            for line in data.splitlines():
                if line.strip():
                    got.append(line.strip())

def say(line):
    os.write(master, (line + "\n").encode("latin-1"))

try:
    pump(4)                                  # let it open the port
    print("1) on open, the app asked:", [g for g in got if g.startswith("#")], flush=True)

    got.clear()
    say("Matrack ESP32 tracker starting...")  # A5: the board rebooted
    pump(3)
    print("2) after a board reset, the app sent:", [g for g in got if g.startswith("#")], flush=True)

    got.clear()
    say("#status txpower=0 adv=on conn=0 name=ELD-MA:1A2B")   # A8
    pump(3)

    os.close(master)                          # A4: the board is unplugged
    time.sleep(3)
finally:
    app.terminate()
    try: app.wait(5)
    except Exception: app.kill()
