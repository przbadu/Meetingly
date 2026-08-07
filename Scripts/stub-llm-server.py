#!/usr/bin/env python3
"""
A stand-in for an OpenAI-compatible server, for testing Meetingly's summarization
without a real model.

It deliberately imitates the awkward parts of real local servers rather than an
idealized API:

  * `/v1/models` lists models like Ollama does.
  * By default it *ignores* `response_format`, the way several llama.cpp builds do,
    and wraps its JSON in a ```json code fence with chatter around it - which is what
    the parser and the repair-retry path exist to survive.
  * `--flaky N` fails the first N requests with a 503 so the retry/backoff path runs.
  * `--strict-json` honors `response_format` instead, for the happy path.
  * It echoes back content drawn from the prompt, so a summary that ignored the
    transcript would be visible in the output.

Usage:
    Scripts/stub-llm-server.py [--port 11434] [--flaky 0] [--strict-json]
"""

import argparse
import json
import re
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

STATE = {"requests": 0, "failures_remaining": 0, "strict_json": False, "log": []}
LOCK = threading.Lock()

MODEL_NAME = "stub-8b-instruct"


def extract_quoted_lines(text, limit=4):
    """Pull transcript-ish lines out of the prompt so replies reflect real input."""
    lines = []
    for line in text.splitlines():
        line = line.strip()
        match = re.match(r"^\[[0-9:]+\]\s*(You|Others):\s*(.+)$", line)
        if match:
            lines.append(match.group(2))
        elif line.startswith("- ") and len(line) > 8:
            lines.append(line[2:])
        if len(lines) >= limit:
            break
    return lines


def map_reply(prompt):
    lines = extract_quoted_lines(prompt)
    if not lines:
        return "(nothing)"
    body = ["POINTS:"]
    for line in lines[:3]:
        body.append(f"- {line[:120]}")
    body.append("DECISIONS:")
    body.append("- The group agreed to proceed as discussed.")
    body.append("ACTIONS:")
    body.append("- You: follow up on the open item")
    body.append("QUESTIONS:")
    body.append("- Is the timeline still realistic?")
    return "\n".join(body)


def reduce_reply(prompt, strict):
    notes = []
    in_notes = False
    for line in prompt.splitlines():
        if "THE USER'S OWN NOTES" in line:
            in_notes = True
            continue
        if line.startswith("==="):
            in_notes = False
        if in_notes and line.strip().startswith("["):
            notes.append(re.sub(r"^\[[0-9:]+\]\s*", "", line.strip()))

    quoted = extract_quoted_lines(prompt, limit=3)
    payload = {
        "overview": "The meeting covered "
        + (quoted[0][:90] if quoted else "the items on the agenda")
        + ".",
        "key_points": quoted[:3] or ["Discussion proceeded as planned."],
        "decisions": ["Proceed as discussed."],
        "action_items": (
            [{"owner": "You", "task": note} for note in notes]
            or [{"owner": "Unassigned", "task": "Follow up after the meeting"}]
        ),
        "open_questions": ["Is the timeline still realistic?"],
    }
    body = json.dumps(payload, indent=2)
    if strict:
        return body
    # The messy shape a real local model tends to emit.
    return f"Sure! Here's the summary:\n\n```json\n{body}\n```\n\nLet me know if you'd like changes."


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def _send(self, code, payload):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        if self.path.rstrip("/").endswith("/models"):
            self._send(200, {"object": "list", "data": [{"id": MODEL_NAME, "object": "model"}]})
        else:
            self._send(404, {"error": {"message": "not found"}})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0))
        raw = self.rfile.read(length)
        try:
            request = json.loads(raw)
        except json.JSONDecodeError:
            self._send(400, {"error": {"message": "invalid JSON"}})
            return

        with LOCK:
            STATE["requests"] += 1
            index = STATE["requests"]
            if STATE["failures_remaining"] > 0:
                STATE["failures_remaining"] -= 1
                remaining = STATE["failures_remaining"]
                STATE["log"].append(("503", index))
                self._send(503, {"error": {"message": f"model loading, {remaining} more failures queued"}})
                return
            strict = STATE["strict_json"]

        messages = request.get("messages", [])
        # Only the user turn is scraped for content, so a reply that echoed the
        # system prompt would be an obvious bug rather than a plausible summary.
        prompt = "\n".join(m.get("content", "") for m in messages if m.get("role") == "user")
        system = "\n".join(m.get("content", "") for m in messages if m.get("role") == "system")
        wants_json = "response_format" in request

        if wants_json and not strict:
            # Imitate a server that rejects response_format outright, forcing the
            # client's fall-back path.
            with LOCK:
                STATE["log"].append(("400-response_format", index))
            self._send(400, {"error": {"message": "unknown parameter: response_format"}})
            return

        if "convert text into a strict JSON object" in system:
            content = reduce_reply(prompt, strict=True)
            kind = "repair"
        elif "producing the final record" in system or wants_json:
            content = reduce_reply(prompt, strict=strict)
            kind = "reduce"
        else:
            content = map_reply(prompt)
            kind = "map"

        with LOCK:
            STATE["log"].append((kind, index))

        self._send(
            200,
            {
                "id": f"chatcmpl-{index}",
                "object": "chat.completion",
                "model": request.get("model", MODEL_NAME),
                "choices": [
                    {
                        "index": 0,
                        "message": {"role": "assistant", "content": content},
                        "finish_reason": "stop",
                    }
                ],
                "usage": {"prompt_tokens": len(prompt) // 4, "completion_tokens": len(content) // 4},
            },
        )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=11434)
    parser.add_argument("--flaky", type=int, default=0, help="fail the first N requests with 503")
    parser.add_argument("--strict-json", action="store_true", help="honor response_format")
    args = parser.parse_args()

    STATE["failures_remaining"] = args.flaky
    STATE["strict_json"] = args.strict_json

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    print(f"stub LLM listening on http://127.0.0.1:{args.port}/v1 (model {MODEL_NAME})", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        print(f"handled {STATE['requests']} requests: {STATE['log']}", flush=True)


if __name__ == "__main__":
    main()
