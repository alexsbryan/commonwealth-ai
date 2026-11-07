"""Fill a running llama-server's context to a token target and prove it read it.

A canary is planted at the very START of the prompt and asked for at the END,
so a pass needs the first tokens to survive into the last decode: an allocated
context that silently truncated or shifted fails here. The token count comes
from the server's own /tokenize and timings, never an estimate.

usage: fill.py <port> <fill_tokens> <result.json> <repo root>
fill_tokens == 0 sends a short prompt: the "does it run" check.
"""
import json
import pathlib
import secrets
import sys
import time
import urllib.request

PORT, FILL, OUT, ROOT = sys.argv[1], int(sys.argv[2]), sys.argv[3], pathlib.Path(sys.argv[4])
BASE = f"http://127.0.0.1:{PORT}"


def post(path, body):
    req = urllib.request.Request(
        BASE + path, json.dumps(body).encode(), {"Content-Type": "application/json"}
    )
    return urllib.request.urlopen(req, timeout=1200)


def tokens(text):
    return json.load(post("/tokenize", {"content": text}))["tokens"]


def count(text):
    return len(tokens(text))


def corpus():
    """Distinct source text, stable order: real tokens, no repetition to cache."""
    for sub in ("serve", "shared", "svrn", "code", "ingest", "bench"):
        for p in sorted((ROOT / sub).rglob("*.rs")):
            if "target" in p.parts:
                continue
            try:
                yield p.read_text()
            except (UnicodeDecodeError, OSError):
                continue


canary = secrets.token_hex(4)
head = f"<|im_start|>user\nThe codeword is {canary}. Remember it. Source files follow.\n\n"
tail = (
    "\n\nEnd of source files. What was the codeword given at the very start?"
    " Reply with only the codeword.<|im_end|>\n<|im_start|>assistant\n<think>\n\n</think>\n\n"
)
body_text = "Say hello in one short sentence." if FILL == 0 else ""
if FILL:
    target = FILL - count(head) - count(tail)
    parts, have = [], 0
    for text in corpus():
        n = count(text)
        if have + n > target:
            parts.append(text)  # overshoots; the slice below lands it exactly
            break
        parts.append(text)
        have += n
    body_text = "".join(parts)

prompt = head + body_text + tail
if FILL:
    # Exact, not estimated: slice the body at the token, then send token ids.
    head_ids, tail_ids = tokens(head), tokens(tail)
    body_ids = tokens(body_text)[: FILL - len(head_ids) - len(tail_ids)]
    prompt = head_ids + body_ids + tail_ids
n_prompt = len(prompt) if FILL else count(prompt)
print(f"prompt tokens by /tokenize: {n_prompt} (target {FILL}) canary={canary}", flush=True)


def run(ids, n_predict, ignore_eos):
    """One streamed decode. A stop event is required: a server that dies mid-decode
    ends the stream without one, and that must read as a failure, not a reply."""
    t0, text, out_ids, final, first_pp, last = time.time(), "", [], None, None, 0.0
    resp = post(
        "/completion",
        {
            "prompt": ids,
            "n_predict": n_predict,
            "stream": True,
            "return_progress": True,
            "return_tokens": True,
            "temperature": 0,
            "ignore_eos": ignore_eos,
            "cache_prompt": True,
        },
    )
    resp.fp.raw._sock.settimeout(7200)
    for raw in resp:
        if not raw.startswith(b"data: "):
            continue
        ev = json.loads(raw[6:])
        pp = ev.get("prompt_progress")
        if pp:
            first_pp = first_pp or pp
            if time.time() - last > 60:
                last = time.time()
                print(f"  t={time.time()-t0:.0f}s processed {pp['processed']}/{pp['total']}", flush=True)
        text += ev.get("content", "")
        if not pp:  # progress events echo a stale token; only real output counts
            out_ids += ev.get("tokens") or []
        if ev.get("stop"):
            final = ev
    if final is None:
        raise SystemExit("stream ended with no stop event: the server died mid-decode")
    t = final["timings"]
    return {
        "sent": len(ids) if isinstance(ids, list) else n_prompt,
        "decoded": t["prompt_n"],
        "cache_n": t.get("cache_n"),
        "first_progress": first_pp,
        "prompt_tok_s": t["prompt_per_second"],
        "gen_n": t["predicted_n"],
        "gen_tok_s": t["predicted_per_second"],
        "wall_s": round(time.time() - t0, 1),
        "stop_type": final.get("stop_type"),
        "truncated": final.get("truncated"),
        "text": text[:300],
    }, out_ids


turn1, out = run(prompt, 48, bool(FILL))
turns = [turn1]
print(turn1, flush=True)
if FILL:
    # Keep the prefill first: it cost an hour and everything after it can fail.
    t = time.time()
    try:
        saved = json.load(post("/slots/0?action=save", {"filename": f"fill-{FILL}.bin"}))
        print(f"slot saved in {time.time()-t:.0f}s: {saved}", flush=True)
    except Exception as e:  # reported, and the verdict above stands
        print(f"slot save FAILED after {time.time()-t:.0f}s: {e}", flush=True)
if FILL:
    # An append-only second turn on the live server: does it pay for the new tokens
    # only? cache_n is the server's own count of what it did not decode.
    ask = tokens(
        "<|im_end|>\n<|im_start|>user\nGive the codeword once more.<|im_end|>\n"
        "<|im_start|>assistant\n<think>\n\n</think>\n\n"
    )
    assert len(out) == turn1["gen_n"], (len(out), turn1["gen_n"])
    pad = max(0, FILL + 80 - (len(prompt) + len(out) + len(ask)))
    next_ids = prompt + out + tokens(body_text)[-pad - 1 : -1][:pad] + ask if pad else prompt + out + ask
    turn2, _ = run(next_ids, 4, False)
    turns.append(turn2)
    print(turn2, flush=True)

recalled = canary in turn1["text"]
json.dump({"canary": canary, "canary_recalled": recalled, "turns": turns}, open(OUT, "w"), indent=1)
sys.exit(0 if turn1["text"].strip() and (FILL == 0 or recalled) else 1)
