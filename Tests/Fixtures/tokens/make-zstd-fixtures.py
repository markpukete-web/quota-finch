#!/usr/bin/env python3
"""Generate zstd decoder test fixtures in Tests/Fixtures/tokens/."""

from compression import zstd
import hashlib
from pathlib import Path

OUT_DIR = Path(__file__).resolve().parent


def compress_one(data: bytes) -> bytes:
    return zstd.compress(data)


def write_fixture(name: str, data: bytes) -> None:
    path = OUT_DIR / name
    path.write_bytes(data)
    digest = hashlib.sha256(data).hexdigest()
    print(f"{digest}  {name} ({len(data)} bytes)")


def main() -> None:
    lines_zst = compress_one(b"a\nb\nc\n")
    write_fixture("lines.jsonl.zst", lines_zst)

    two_frames = compress_one(b"a\n") + compress_one(b"b\n")
    write_fixture("two-frames.jsonl.zst", two_frames)

    write_fixture("unterminated.jsonl.zst", compress_one(b"a\nb"))
    write_fixture("truncated.jsonl.zst", lines_zst[:-4])

    bad_magic = bytearray(lines_zst)
    bad_magic[0] = 0x00
    write_fixture("bad-magic.jsonl.zst", bytes(bad_magic))

    # Stream without revealing content size so zstd keeps window_log = 24 in the header.
    comp = zstd.ZstdCompressor(
        options={zstd.CompressionParameter.window_log: 24}
    )
    frame = comp.compress(b"a\n", zstd.ZstdCompressor.CONTINUE)
    frame += comp.flush(zstd.ZstdCompressor.FLUSH_FRAME)
    assert len(frame) >= 6, f"frame too short: {frame.hex()}"
    assert frame[:4] == b"\x28\xb5\x2f\xfd", f"unexpected magic: {frame[:4].hex()}"
    fhd = frame[4]
    single_segment = (fhd >> 5) & 1
    assert single_segment == 0, f"expected Single_Segment 0, got {single_segment} (fhd={fhd:#x})"
    wd = frame[5]
    window_log = (wd >> 3) + 10
    assert window_log == 24, f"expected window_log 24, got {window_log} (wd={wd:#x})"
    write_fixture("window-24.jsonl.zst", frame)

    long_line = (b"x" * 1_048_576) + b"\n"
    write_fixture("long-line.jsonl.zst", compress_one(long_line))

    # Decodes to exactly 131,072 bytes, the size of LogLines' output buffer (ZSTD_DStreamOutSize).
    write_fixture("exact-buffer.jsonl.zst", compress_one((b"x" * 131_071) + b"\n"))
    # Two frames, the last of exactly that size (Codex F1).
    write_fixture("exact-buffer-two-frames.jsonl.zst", compress_one(b"a\n") + compress_one((b"x" * 131_071) + b"\n"))

    codex_lines = (
        '{"timestamp":"2026-11-01T00:00:00.000Z","type":"session_meta","payload":{}}\n'
        '{"timestamp":"2026-11-01T00:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":10,"cached_input_tokens":4,"output_tokens":2,"total_tokens":12},"last_token_usage":{"input_tokens":10,"cached_input_tokens":4,"output_tokens":2,"total_tokens":12}}}}\n'
        '{"timestamp":"2026-11-01T00:00:00.000Z","type":"token_usage_record","payload":{"response_id":"resp_fixture","usage":{"input_tokens":20,"cached_input_tokens":8,"output_tokens":3,"total_tokens":23}}}\n'
    ).encode("utf-8")
    write_fixture("codex-session.jsonl.zst", compress_one(codex_lines))


if __name__ == "__main__":
    main()
