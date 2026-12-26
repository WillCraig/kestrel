#!/usr/bin/env python3
"""Fake DAP adapter for Kestrel daemon tests (issue #194).

Speaks real Debug Adapter Protocol framed JSON over stdio: answers
initialize (plus initialized event), launch/attach, setBreakpoints,
configurationDone (then a stopped event), threads, stackTrace, scopes,
variables (nested reference 1001 under scope 1000), continue (response
then exited + terminated events), step requests (response then stopped),
pause, and disconnect (response then exit 0). It is a test fixture, not a
debugger: stack frames come from the launch program / breakpoint path and
variables are canned.
"""
import json
import sys


def read_message(stream):
    header = b""
    while not header.endswith(b"\r\n\r\n"):
        byte = stream.read(1)
        if not byte:
            return None
        header += byte
    length = None
    for line in header.decode("ascii").split("\r\n"):
        if ":" not in line:
            continue
        name, value = line.split(":", 1)
        if name.strip().lower() == "content-length":
            length = int(value.strip())
    if length is None:
        return None
    body = b""
    while len(body) < length:
        chunk = stream.read(length - len(body))
        if not chunk:
            return None
        body += chunk
    return json.loads(body.decode("utf-8"))


def write_message(stream, message):
    body = json.dumps(message, separators=(",", ":")).encode("utf-8")
    stream.write(b"Content-Length: " + str(len(body)).encode("ascii") + b"\r\n\r\n" + body)
    stream.flush()


class Adapter:
    def __init__(self):
        self.seq = 1
        self.program = ""
        self.breakpoints = {}
        self.current_line = 3
        self.initialized_sent = False
        self.terminated = False

    def send(self, out, message):
        message["seq"] = self.seq
        self.seq += 1
        write_message(out, message)

    def respond(self, out, request, success=True, body=None, message=None):
        payload = {
            "type": "response",
            "request_seq": request["seq"],
            "command": request.get("command", ""),
            "success": success,
        }
        if body is not None:
            payload["body"] = body
        if message is not None:
            payload["message"] = message
        self.send(out, payload)

    def event(self, out, name, body=None):
        payload = {"type": "event", "event": name}
        if body is not None:
            payload["body"] = body
        self.send(out, payload)

    def stack_path(self):
        if self.program:
            return self.program
        for path in self.breakpoints:
            if self.breakpoints[path]:
                return path
        return "/remote/ws/main.py"

    def stack_line(self):
        for path, lines in self.breakpoints.items():
            if lines:
                return lines[0]
        return self.current_line

    def handle(self, inp, out, request):
        command = request.get("command", "")
        arguments = request.get("arguments") or {}
        if command == "initialize":
            self.respond(out, request, body={
                "supportsConfigurationDoneRequest": True,
                "supportsConditionalBreakpoints": True,
                "supportsTerminateRequest": True,
            })
            self.event(out, "initialized")
            self.initialized_sent = True
        elif command in ("launch", "attach"):
            self.program = arguments.get("program") or self.program
            self.respond(out, request)
        elif command == "setBreakpoints":
            source = arguments.get("source") or {}
            path = source.get("path", "")
            lines = [bp.get("line") for bp in (arguments.get("breakpoints") or [])]
            lines = [line for line in lines if isinstance(line, int)]
            self.breakpoints[path] = lines
            self.respond(out, request, body={
                "breakpoints": [
                    {"id": index + 1, "verified": True, "line": line}
                    for index, line in enumerate(lines)
                ]
            })
        elif command == "configurationDone":
            self.respond(out, request)
            reason = "breakpoint" if any(self.breakpoints.values()) else "entry"
            self.event(out, "stopped", {
                "reason": reason, "threadId": 1, "allThreadsStopped": True,
            })
        elif command == "threads":
            self.respond(out, request, body={
                "threads": [{"id": 1, "name": "main"}],
            })
        elif command == "stackTrace":
            self.respond(out, request, body={
                "stackFrames": [{
                    "id": 100,
                    "name": "main",
                    "source": {
                        "name": self.stack_path().rsplit("/", 1)[-1],
                        "path": self.stack_path(),
                    },
                    "line": self.stack_line(),
                    "column": 1,
                }],
                "totalFrames": 1,
            })
        elif command == "scopes":
            self.respond(out, request, body={
                "scopes": [{
                    "name": "Locals",
                    "variablesReference": 1000,
                    "expensive": False,
                    "namedVariables": 2,
                }],
            })
        elif command == "variables":
            reference = arguments.get("variablesReference")
            if reference == 1000:
                self.respond(out, request, body={
                    "variables": [
                        {"name": "x", "value": "42", "type": "int", "variablesReference": 0},
                        {"name": "obj", "value": "Object", "type": "Obj", "variablesReference": 1001},
                    ],
                })
            elif reference == 1001:
                self.respond(out, request, body={
                    "variables": [
                        {"name": "field", "value": "hello", "type": "String", "variablesReference": 0},
                    ],
                })
            else:
                self.respond(out, request, success=False, message="unknown variablesReference")
        elif command == "continue":
            self.respond(out, request, body={"allThreadsContinued": True})
            self.terminated = True
            self.event(out, "exited", {"exitCode": 0})
            self.event(out, "terminated")
        elif command in ("next", "stepIn", "stepOut"):
            self.current_line += 1
            self.respond(out, request)
            self.event(out, "stopped", {
                "reason": "step", "threadId": 1, "allThreadsStopped": True,
            })
        elif command == "pause":
            self.respond(out, request)
            self.event(out, "stopped", {
                "reason": "pause", "threadId": 1, "allThreadsStopped": True,
            })
        elif command == "disconnect":
            self.respond(out, request)
            sys.exit(0)
        else:
            self.respond(out, request, success=False, message="unsupported command " + command)


def main():
    # Adapter diagnostics go to stderr; the daemon forwards them as
    # dap_stderr frames (issue #194 phase 2).
    sys.stderr.write("fake-dap: adapter started\n")
    sys.stderr.flush()
    adapter = Adapter()
    inp = sys.stdin.buffer
    out = sys.stdout.buffer
    while True:
        message = read_message(inp)
        if message is None:
            return
        try:
            adapter.handle(inp, out, message)
        except BrokenPipeError:
            return


if __name__ == "__main__":
    main()
