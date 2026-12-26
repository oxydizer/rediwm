#!/usr/bin/env python3
"""Optional GStreamer counterpart to portal_consumer.c, on a portal remote."""
import sys
import gi

gi.require_version("Gst", "1.0")
gi.require_version("GstVideo", "1.0")
from gi.repository import Gst, GstVideo


def main(fd, node, width, height, left, right, y, alpha):
    Gst.init(None)
    formats = "{BGRA,RGBA}" if alpha else "{RGBx,BGRx,RGB,BGR}"
    pipeline = Gst.parse_launch(
        f"pipewiresrc fd={fd} path={node} min-buffers=6 ! video/x-raw,format=(string){formats} ! "
        "videoconvert ! video/x-raw,format=RGB ! "
        "appsink name=frames max-buffers=2 drop=true enable-last-sample=false sync=false async=false")
    # Pull frames immediately. The first buffer after renegotiation may
    # have no usable timestamp, and this test checks pixels, not playback.
    pipeline.use_clock(None)
    try:
        assert pipeline.set_state(Gst.State.PLAYING) != Gst.StateChangeReturn.FAILURE
        frames = pipeline.get_by_name("frames")
        while True:
            sample = frames.emit("try-pull-sample", Gst.SECOND)
            if sample is None:
                message = pipeline.get_bus().pop_filtered(Gst.MessageType.ERROR | Gst.MessageType.EOS)
                if message:
                    raise RuntimeError(message.parse_error() if message.type == Gst.MessageType.ERROR else "early EOS")
                continue
            info = GstVideo.VideoInfo.new_from_caps(sample.get_caps())
            assert (info.width, info.height) == (width, height)
            data = sample.get_buffer()
            row = info.offset[0] + y * info.stride[0]
            colors = data.extract_dup(row + left * 3, 3) + data.extract_dup(row + right * 3, 3)
            if not data.has_flags(Gst.BufferFlags.CORRUPTED):
                print(*colors, flush=True)
            del sample, data
    finally:
        pipeline.set_state(Gst.State.NULL)


if __name__ == "__main__":
    main(*map(int, sys.argv[1:]))
