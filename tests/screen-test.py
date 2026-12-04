#!/usr/bin/env python3
"""Tests the parts of the guard and the screen agent that need no machine:
which devices the guard holds, what counts as someone using them, whether a
Remote Desktop client is connected, and the layout the agent asks GNOME for.

    screen-test.py LIBEXEC-DIRECTORY
"""

import importlib.machinery
import importlib.util
import os
import struct
import sys
import tempfile

failures = 0


def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    module = importlib.util.module_from_spec(importlib.util.spec_from_loader(name, loader))
    loader.exec_module(module)
    return module


def expect(area, test, got, wanted):
    global failures
    if got == wanted:
        print(f"ok   {area}: {test}")
    else:
        print(f"FAIL {area}: {test} (got {got!r}, wanted {wanted!r})")
        failures += 1


libexec = sys.argv[1]
sys.dont_write_bytecode = True
guard = load("guard", os.path.join(libexec, "guard"))

# sysfs prints capability masks as words, the highest first
expect("guard", "capability bits", guard.bits("3"), {0, 1})
expect("guard", "capability bits across words", guard.bits("1 0", word=64), {64})
expect("guard", "32-bit words", guard.bits("1 80000000", word=32), {31, 32})
keyboard = guard.bits("120013"), guard.bits("402000000 3803078f800d001 feffffdfffefffff fffffffffffffffe")
mouse = guard.bits("17"), guard.bits("30000 0 0 0 0")
power_button = guard.bits("3"), guard.bits("10000000000000 0")
lid_switch = guard.bits("21"), set()
expect("guard", "a keyboard is held", guard.is_input(*keyboard), True)
expect("guard", "a mouse is held", guard.is_input(*mouse), True)
expect("guard", "a touchscreen is held", guard.is_input({0, 1, 3}, {330}), True)
expect("guard", "the power button is left alone", guard.is_input(*power_button), False)
expect("guard", "a lid switch is left alone", guard.is_input(*lid_switch), False)


def events(*triples):
    return b"".join(guard.EVENT.pack(0, 0, *triple) for triple in triples)


expect("guard", "a key going down takes the screen back", guard.pressed(events((4, 4, 30), (1, 30, 1), (0, 0, 0))), True)
expect("guard", "a key coming up doesn't", guard.pressed(events((1, 30, 0), (0, 0, 0))), False)
expect("guard", "nor a key held down", guard.pressed(events((1, 30, 2), (0, 0, 0))), False)
expect("guard", "nor the mouse moving", guard.pressed(events((2, 0, 5), (2, 1, -3), (0, 0, 0))), False)
expect("guard", "a mouse button does", guard.pressed(events((2, 0, 5), (1, 272, 1))), True)
expect("guard", "half an event is no event", guard.pressed(events((1, 30, 1))[:-1]), False)

HEADER = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n"
with tempfile.TemporaryDirectory() as work:
    tcp, tcp6 = os.path.join(work, "tcp"), os.path.join(work, "tcp6")
    with open(tcp, "w", encoding="ascii") as file:
        file.write(HEADER)
        # 21000 listening, 22 connected, and 21001 (0x5209) just closed
        file.write("   0: 00000000:5208 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 1 1\n")
        file.write("   1: 0100007F:0016 0100007F:D431 01 00000000:00000000 00:00000000 00000000     0        0 2 1\n")
        file.write("   2: 0100007F:5209 0100007F:D432 06 00000000:00000000 00:00000000 00000000  1000        0 3 1\n")
    with open(tcp6, "w", encoding="ascii") as file:
        file.write(HEADER)
        file.write(
            "   0: 00000000000000000000000001000000:520A 00000000000000000000000001000000:D433 01 "
            "00000000:00000000 00:00000000 00000000  1000        0 4 1\n"
        )
    tables = (tcp, tcp6, os.path.join(work, "missing"))
    expect("guard", "a listening port has no client", guard.connected(21000, tables), False)
    expect("guard", "a closed connection is no client", guard.connected(21001, tables), False)
    expect("guard", "a client over IPv6", guard.connected(21002, tables), True)
    expect("guard", "a client over IPv4", guard.connected(22, tables), True)
    expect("guard", "the client's own port isn't the desktop's", guard.connected(0xD431, tables), False)

try:
    agent = load("screen_agent", os.path.join(libexec, "screen-agent"))
except ImportError as error:
    print(f"skip agent: {error}")
    sys.exit(1 if failures else 0)


def monitor(connector, width, height, scale=1.0, current=True):
    modes = [(f"{width}x{height}@60", width, height, 60.0, scale, [1.0, 2.0],
              {"is-current": True, "is-preferred": True} if current else {"is-preferred": True})]
    modes.append(("800x600@60", 800, 600, 60.0, 1.0, [1.0], {}))
    return ((connector, "VND", "Product", "serial"), modes, {})


def shown(x, y, scale, connectors, primary=False, transform=0):
    return (x, y, scale, transform, primary, [(c, "VND", "Product", "serial") for c in connectors], {})


def plain(wanted):
    """The layout without GLib's wrappers, to compare."""
    if wanted is None:
        return None
    layout, properties = wanted
    return layout, {key: value.unpack() for key, value in properties.items()}


LOGICAL = {"layout-mode": 1, "supports-changing-layout-mode": True}

state = (7, [monitor("DP-1", 3840, 2160, 2.0)], [shown(0, 0, 2.0, ["DP-1"], True)], LOGICAL)
expect("agent", "nothing to do without a client's monitor", agent.remote_only(state), None)

state = (
    8,
    [monitor("DP-1", 3840, 2160, 2.0), monitor("HDMI-1", 1920, 1080), monitor("Meta-0", 1920, 1200)],
    [shown(0, 0, 2.0, ["DP-1"], True), shown(1920, 0, 1.0, ["HDMI-1"]), shown(3840, 0, 1.0, ["Meta-0"])],
    LOGICAL,
)
expect(
    "agent", "the machine's monitors leave the layout",
    plain(agent.remote_only(state)),
    ([(0, 0, 1.0, 0, True, [("Meta-0", "1920x1200@60", {})])], {"layout-mode": 1}),
)

state = (9, state[1], [shown(0, 0, 1.0, ["Meta-0"], True)], LOGICAL)
expect("agent", "nothing to do once they have", agent.remote_only(state), None)

state = (
    10,
    [monitor("DP-1", 2560, 1440), monitor("Meta-0", 2560, 1440, 1.0), monitor("Meta-1", 1920, 1080, current=False)],
    [shown(0, 0, 1.0, ["DP-1"], True), shown(2560, 0, 2.0, ["Meta-0"])],
    {"layout-mode": 1},
)
expect(
    "agent", "two client monitors side by side, each at its own scale",
    plain(agent.remote_only(state)),
    (
        [(0, 0, 2.0, 0, True, [("Meta-0", "2560x1440@60", {})]),
         (1280, 0, 1.0, 0, False, [("Meta-1", "1920x1080@60", {})])],
        {},
    ),
)

state = (
    11,
    [monitor("eDP-1", 1920, 1080), monitor("Meta-0", 1080, 1920)],
    [shown(0, 0, 1.0, ["eDP-1"], True), shown(1920, 0, 1.0, ["Meta-0"], transform=1)],
    {"layout-mode": 2, "supports-changing-layout-mode": False},
)
expect(
    "agent", "a turned monitor keeps its turn",
    plain(agent.remote_only(state)),
    ([(0, 0, 1.0, 1, True, [("Meta-0", "1080x1920@60", {})])], {}),
)

state = (
    12,
    [monitor("Meta-0", 1920, 1080), monitor("Meta-1", 1920, 1080)],
    [shown(0, 0, 1.0, ["Meta-0"], True), shown(1920, 0, 1.0, ["Meta-1"])],
    LOGICAL,
)
expect(
    "agent", "a monitor named as the machine's own counts as one",
    plain(agent.remote_only(state, ("Meta-0",))),
    ([(0, 0, 1.0, 0, True, [("Meta-1", "1920x1080@60", {})])], {"layout-mode": 1}),
)

sys.exit(1 if failures else 0)
