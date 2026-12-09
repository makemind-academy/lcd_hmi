#!/usr/bin/env python3
"""lcd-hmi: a C panel exposes its abilities as tools; the screen is a definition the bridge serves; the runtime draws it and the setpoint moves the heater."""
import os
import sys
import time

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), "tools"))
from appplayer import AppPlayer  # noqa: E402
from mcpclient import Server  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
CAP = os.path.join(HERE, "captures")

BRIDGE = os.path.join(HERE, "bridge_server")
with Server(["dart", "run", "bin/server.dart"], cwd=BRIDGE) as s:
    st = s.call("panel.state")
    assert "temp" in st and "target" in st, st
    for _ in range(3):
        s.call("device.set_target", {"delta": 1})
    up = s.call("panel.state")
    assert float(up["target"]) > float(st["target"]), (st, up)

ap = AppPlayer()
ap.register_server("com.makemind.sample.lcd_hmi", "TH-100 panel", server_dir=BRIDGE)
ap.restart()
ap.open_server("com.makemind.sample.lcd_hmi")
# Wait for text only the panel has: the launcher behind it also lists an "Oven Setpoint" app.
ap.wait_text("Line 2 · mixer jacket")
ap.shot(f"{CAP}/still_idle.png")
for _ in range(3):
    ap.tap("Setpoint +1 °C")
    time.sleep(0.4)
ap.wait_text("HEATING")
os.makedirs(f"{CAP}/video", exist_ok=True)
for i in range(12):                     # the climb, one frame every 0.4 s
    ap.shot(f"{CAP}/video/v{i:03d}.png")
    if i == 6:
        ap.shot(f"{CAP}/still_heating.png")
    time.sleep(0.4)
ap.tap("Dim 30 %")
ap.wait_exact("30 %")          # the readout, not the button that says the same
ap.shot(f"{CAP}/still_dim.png")
print("lcd-hmi: panel served and drawn, setpoint raised from the screen, heater climbing, backlight dimmed")
