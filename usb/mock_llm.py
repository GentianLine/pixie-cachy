#!/usr/bin/env python3
"""Mock OpenAI-compatible chat-completions server for pixie-cachy local-agent tests.

Serves a scripted conversation: each POST /chat/completions returns the next
turn based on how many user messages the client has sent so far. Every request
is logged to stdout as the transcript. Stdlib only.

Usage: python3 usb/mock_llm.py [port]   (default 8901)
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# One JSON object per turn — exactly the format local-agent.sh expects.
# The commands below are written to GENUINELY succeed in the sandbox:
# a 96M raw target disk (no qemu-img, 100MiB per-file cap) where btrfs cannot
# fit (needs >=109M), so we MBR-partition and use ext4 + the standard pixie
# directory layout — the same path e2e-selftest.sh takes for small disks. On a
# real/larger machine the agent would instead create btrfs subvolumes.
TURNS = [
    {"thought": "Survey the target disk and network before touching anything.",
     "command": "lsblk; echo ---; ip -4 -o addr show | awk '{print $2, $4}'"},
    {"thought": "Partition /dev/vda with a BIOS/MBR layout (BOOT + data), like provision.sh would on this size.",
     "command": 'D=/dev/vda; printf "label: dos\\nname=BOOT,size=+16M,type=83\\nname=BTRFS,size=-,type=83\\n" | sfdisk $D && blockdev --rereadpt $D 2>/dev/null || true; sleep 1; lsblk $D'},
    {"thought": "Format the data partition. btrfs needs >=109M so on this small sandbox disk I use ext4 and lay out the standard pixie directories.",
     "command": 'M=/mnt; mkfs.ext4 -q -F /dev/vda2 && mount /dev/vda2 $M && for sv in @ @home @root @srv @cache @log @tmp; do mkdir -p $M/$sv; done && ls $M && umount $M'},
    {"thought": "Verify the layout is intact after a remount before declaring success.",
     "command": 'mount /dev/vda2 /mnt && echo "layout:" && ls /mnt && umount /mnt'},
    {"done": True,
     "summary": "Machine set up: /dev/vda MBR-partitioned (BOOT + data), data volume formatted and the standard pixie layout (@, @home, @root, @srv, @cache, @log, @tmp) created and verified. On a larger machine this step uses btrfs subvolumes instead of ext4, then continues with pacstrap."},
]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # quiet http logging; we print our own
        pass

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        try:
            req = json.loads(body)
            n_user = sum(1 for m in req.get("messages", []) if m.get("role") == "user")
        except Exception:
            n_user = 0
        turn = TURNS[min(n_user, len(TURNS) - 1)]
        print(f"[mock-llm] turn {n_user}: {json.dumps(turn)}", flush=True)
        resp = json.dumps({
            "id": "mock-1", "object": "chat.completion", "model": req.get("model", "mock"),
            "choices": [{"index": 0, "message": {"role": "assistant",
                        "content": json.dumps(turn)}, "finish_reason": "stop"}],
        }).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(resp)))
        self.end_headers()
        self.wfile.write(resp)


if __name__ == "__main__":
    port = int(sys.argv[1]) if len(sys.argv) > 1 else 8901
    print(f"[mock-llm] listening on 127.0.0.1:{port}", flush=True)
    HTTPServer(("127.0.0.1", port), Handler).serve_forever()
