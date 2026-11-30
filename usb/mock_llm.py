#!/usr/bin/env python3
"""Mock OpenAI-compatible chat-completions server for pixie-cachy local-agent tests.

Serves a scripted PLAN (the local-agent now asks the LLM for a proposed plan, not a
stream of commands). Each POST /chat/completions returns the next turn based on how
many user messages the client has sent so far. Every request is logged to stdout.
Stdlib only.

Usage: python3 usb/mock_llm.py [port]   (default 8901)
"""
import json
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

# One JSON object per turn — exactly the format local-agent.sh's Phase B expects.
# The agent asks for a plan; we propose one (disk + hostname). On this sandbox the
# target is /dev/vda with boot medium /dev/sr0, so /dev/vda is the clean choice.
TURNS = [
    {"plan": {"disk": "/dev/vda", "hostname": "wisp"},
     "summary": "Target /dev/vda is clean (boot medium is /dev/sr0). Partition it and "
                "install CachyOS on btrfs with the standard subvolume layout; hostname 'wisp'."},
    # If the agent asks again (e.g. after a nudge), just re-assert the plan.
    {"plan": {"disk": "/dev/vda", "hostname": "wisp"},
     "summary": "Plan unchanged: /dev/vda, hostname 'wisp'."},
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
