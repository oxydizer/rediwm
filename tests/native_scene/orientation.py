"""Compare native scanout with the production output transform convention."""
import struct

from seat import Observer

# The production device-box mapping of the client's logical (40,40,4,3)
# rectangle and points at (91,67) and (41,41) on the 320x240 connector.
REFERENCE = {
    "normal": (40, 40, 4, 3, 91, 67, 41, 41),
    "90": (40, 196, 3, 4, 67, 148, 41, 198),
    "180": (276, 197, 4, 3, 228, 172, 278, 198),
    "270": (277, 40, 3, 4, 252, 91, 278, 41),
    "flipped": (276, 40, 4, 3, 228, 67, 278, 41),
    "flipped_90": (40, 40, 3, 4, 67, 91, 41, 41),
    "flipped_180": (40, 197, 4, 3, 91, 172, 41, 198),
    "flipped_270": (277, 196, 3, 4, 252, 148, 278, 198),
}


def check(display, launch, env, binary, source, front, arrow_color):
    transform = display.scenario.removeprefix("rotation-")
    index = list(REFERENCE).index(transform)
    x, y, width, height, px, py, inside_x, inside_y = REFERENCE[transform]
    client = Observer(launch([binary, "scaled"], env=env))
    client.expect("mapped")
    logical = "240 320" if width == 3 else "320 240"
    assert f"transform NATIVE-1 {index}" in client.events, client.events
    assert "mode NATIVE-1 0 320 240 60000" in client.events, client.events
    assert f"logical NATIVE-1 {logical}" in client.events, client.events

    def red_rectangle(handle):
        for row in range(y, y + height):
            for column in range(x, x + width):
                assert display.pixel(handle, column, row) == 0xffff0000, (transform, column, row)

    front = display.settle(front)
    red_rectangle(front)
    assert display.pixel(front, x + width, y) != 0xffff0000, transform
    assert display.pixel(front, x, y + height) != 0xffff0000, transform
    underneath = display.pixel(front, px, py)
    source.sendall(struct.pack("=iii", ord("a"), 0, 0))
    client.expect("focus 0")
    front = display.settle(front)
    # Move back and forth so both scanout slots must remove old cursors.
    for _ in range(2):
        source.sendall(struct.pack("=iii", ord("p"), 91, 67))
        front = display.event("queued")
        assert display.pixel(front, px, py) == arrow_color, transform
        red_rectangle(front)
        display.complete()
        source.sendall(struct.pack("=iii", ord("p"), 41, 41))
        client.expect("enter 1 1")
        front = display.event("queued")
        assert display.pixel(front, px, py) == underneath, transform
        assert display.pixel(front, inside_x, inside_y) == arrow_color, transform
        display.complete()
    # The same point touched in connector coordinates must reach the upright
    # client at (42,41), not an unrotated desktop coordinate. These are
    # physical edge coordinates (not the pixel indices in REFERENCE).
    physical_touch = {
        "normal": (42, 41), "90": (41, 198), "180": (278, 199),
        "270": (279, 42), "flipped": (278, 41), "flipped_90": (41, 42),
        "flipped_180": (42, 199), "flipped_270": (279, 198),
    }
    source.sendall(struct.pack("=iii", ord("p"), 91, 67))
    client.expect("leave")
    front = display.settle(front)
    tx, ty = physical_touch[transform]
    source.sendall(struct.pack("=iii", ord("d"), tx, ty))
    client.expect("enter 2 1")
    client.expect("button 272 1")
    source.sendall(struct.pack("=iii", ord("u"), 0, 0))
    client.expect("button 272 0")
    client.expect("leave")
    front = display.settle(front)
    source.sendall(struct.pack("=iii", ord("r"), 0, 0))
    client.expect("blur")
    front = display.settle(front)
    red_rectangle(front)
    assert display.pixel(front, px, py) == underneath, transform
    display.server.terminate()
    assert display.server.wait(timeout=6) == 0
