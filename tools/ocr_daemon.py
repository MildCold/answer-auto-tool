"""Persistent RapidOCR worker for answer-auto.ps1.

Protocol v3 -- binary, length prefixed, one message at a time:

    OCR <nbytes>\\n
    <nbytes bytes of PNG>

    ->  OK <json>      or      ERR <message>

    QUIT\\n
    ->  exits

Why binary instead of the earlier base64 line: base64 turned a 1 MB screenshot
into 1.3 MB of text on a single line, which put the whole transfer at the mercy
of pipe buffering and of code page handling on both ends. Two separate failures
(the request arriving as a non-"OCR" line, and mojibake in the JSON) came from
that. A length-prefixed byte count cannot be mangled by an encoding, and the
payload never passes through a text layer.

stdin is read as raw bytes only; the text wrapper is bypassed on purpose so no
decoder consumes (and silently drops) the first bytes of the image.

Prints READY 3 once the models are loaded.
"""
import io
import json
import os
import sys


def send(text):
    sys.stdout.write(text + "\n")
    sys.stdout.flush()


def build_payload(result):
    lines = []
    if result:
        for item in result:
            box = item[0]
            text = item[1]
            xs = [float(p[0]) for p in box]
            ys = [float(p[1]) for p in box]
            x0, x1 = min(xs), max(xs)
            y0, y1 = min(ys), max(ys)
            # Collapse runs of whitespace to ONE space instead of deleting them.
            # Deleting was wrong: in code a space is syntax (`int x = 5;` became
            # `intx=5;`, `return a;` became `returna;`), and in fill-in answers
            # it separates the words of the answer. Spaces that RapidOCR adds
            # between CJK glyphs are removed later by Normalize-OcrText, which
            # knows about CJK adjacency and this layer does not.
            cleaned = " ".join(str(text).split())
            if not cleaned:
                continue
            lines.append({
                "t": cleaned,
                "x": x0,
                "y": y0,
                "w": max(1.0, x1 - x0),
                "h": max(1.0, y1 - y0),
                "cy": (y0 + y1) / 2.0,
            })
    lines.sort(key=lambda a: (round(a["cy"] / 8.0), a["x"]))
    return {"text": "\n".join(a["t"] for a in lines), "lines": lines}


def main() -> int:
    import numpy as np
    from PIL import Image
    from rapidocr_onnxruntime import RapidOCR

    # The parent only ever reads stdout. Anything this process writes to stderr
    # would land in a pipe nobody drains, and once that 4 KB buffer fills the
    # write blocks forever - the worker stops reading stdin, the parent blocks
    # writing the image, and the tool freezes with no message anywhere. Send
    # diagnostics to a file instead so the pipe can never fill.
    try:
        log_dir = os.path.dirname(os.path.abspath(__file__))
        stderr_file = open(os.path.join(log_dir, "ocr_daemon.log"), "a", encoding="utf-8", errors="replace")
        sys.stderr = stderr_file
    except Exception:
        pass

    engine = RapidOCR()

    stdin = sys.stdin.buffer
    try:
        sys.stderr.write("daemon pid=%d ready\n" % os.getpid())
        sys.stderr.flush()
    except Exception:
        pass
    send("READY 3")

    while True:
        header = stdin.readline()
        try:
            sys.stderr.write("hdr %r\n" % (header[:80],))
            sys.stderr.flush()
        except Exception:
            pass
        if not header:
            break
        # .NET writes a UTF-8 byte order mark into the pipe when the console
        # code page is UTF-8 (which `chcp 65001` in the launcher causes). It is
        # invisible everywhere except here, and it turned the first header into
        # "garbage", desynchronising the whole stream.
        if header.startswith(b"\xef\xbb\xbf"):
            header = header[3:]
        header = header.strip()
        if not header:
            continue
        if header == b"QUIT":
            break

        if not header.startswith(b"OCR "):
            # Record what actually arrived before replying: if the reply itself
            # fails (the parent may already be gone) this file is the only
            # evidence of what the pipe delivered.
            try:
                sys.stderr.write("bad header: %r\n" % (header[:80],))
                sys.stderr.flush()
            except Exception:
                pass
            send("ERR bad request, header=" + repr(header[:40]))
            continue

        try:
            size = int(header[4:])
        except ValueError:
            send("ERR bad length, header=" + repr(header[:40]))
            continue

        # read() may legally return less than asked for on a pipe; keep pulling
        # until the whole frame arrived instead of declaring a short read.
        chunks = []
        got = 0
        while got < size:
            part = stdin.read(size - got)
            if not part:
                break
            chunks.append(part)
            got += len(part)
        blob = b"".join(chunks)
        if got != size:
            send("ERR short read, expected %d got %d" % (size, got))
            break

        try:
            img = Image.open(io.BytesIO(blob)).convert("RGB")
            result, _ = engine(np.array(img))
            send("OK " + json.dumps(build_payload(result), ensure_ascii=False))
        except Exception as exc:  # keep serving after a bad frame
            send("ERR " + str(exc).replace("\n", " ")[:300])

    return 0


if __name__ == "__main__":
    sys.exit(main())
