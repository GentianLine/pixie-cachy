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
TURNS = [
    {"thought": "Survey the target disk before touching anything.",
     "command": "lsblk -o NAME,SIZE,TYPE,MODEL,REMovable"},
    {"thought": "Partition /dev/vda (BIOS layout) the way provision.sh would.",
     "command": "D=/dev/vda; printf 'label: gpt\\nname=BOOT,size=+16M,type=8300\\nname=BTRFS,size=-,type=8300\\n' | sfdisk $D && blockdev --rereadpt $D 2>/dev/null || true; sleep 1; lsblk $D"},
    {"thought": "Format btrfs and create the standard subvolume layout.",
     "command": "mkfs.btrfs -q /dev/vda2 && mount /dev/vda2 /mnt && for sv in @ @home @root @srv @cache @log @tmp; do btrfs subvolume create /mnt/$sv; done && btrfs subvolume list /mnt | head -10; umount /mnt"},
    {"done": True,
     "summary": "Machine set up: disk partitioned, btrfs + standard subvolumes created. A real run would continue with pacstrap."},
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
