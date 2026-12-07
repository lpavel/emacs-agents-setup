"""Archive one local Codex thread using the Codex app-server protocol."""
import json
import signal
import subprocess
import sys
from uuid import UUID


class ActiveWriter(RuntimeError):
    pass


def request(server, request_id, method, params):
    server.stdin.write(json.dumps(dict(id=request_id, method=method, params=params)) + "\n")
    server.stdin.flush()
    for line in server.stdout:
        response = json.loads(line)
        if response.get("id") == request_id and "method" not in response:
            if "error" in response or "result" not in response:
                message = response.get("error", {}).get("message", "").lower()
                if method == "thread/archive" and "active" in message and "writ" in message:
                    raise ActiveWriter()
                raise RuntimeError(method + " failed")
            return response["result"]
    raise RuntimeError("Codex disconnected")


def timeout(*_):
    raise RuntimeError("Codex request timed out")


def run(thread_id, history=False):
    UUID(thread_id)
    signal.signal(signal.SIGALRM, timeout)
    server = subprocess.Popen(["codex", "app-server", "--stdio"], text=True,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              stderr=subprocess.DEVNULL)
    try:
        signal.alarm(20)
        request(server, 1, "initialize", {"clientInfo": {"name": "emacs", "version": "1"}})
        server.stdin.write('{"method":"initialized"}\n')
        if history:
            thread = request(server, 2, "thread/read", {"threadId": thread_id, "includeTurns": True})["thread"]
            for turn in thread["turns"]:
                for item in turn.get("items", []):
                    if item["type"] == "userMessage":
                        parts = [part.get("text", "") if part["type"] == "text" else
                                 "[" + part["type"] + "]" for part in item["content"]]
                        print("You\n" + "\n".join(parts) + "\n")
                    elif item["type"] == "agentMessage":
                        print("Codex\n" + item["text"] + "\n")
        else:
            request(server, 2, "thread/archive", {"threadId": thread_id})
    finally:
        signal.alarm(0)
        server.stdin.close()
        try:
            server.wait(timeout=2)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()


if __name__ == "__main__":
    try:
        run(sys.argv[1], history=sys.argv[2:] == ["--history"])
    except ActiveWriter:
        sys.exit(3)
    except (OSError, RuntimeError, ValueError):
        sys.exit(1)
