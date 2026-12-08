#!/usr/bin/env python3
"""Re-runs the Finnish summarisation check against the local OpenAI-compatible gateway.

Usage:
  python3 run_eval.py                      # run all samples listed in samples/*.expected.json
  python3 run_eval.py meeting_10min        # run one sample
  python3 run_eval.py --out DIR --runs 2   # keep outputs in DIR, repeat each sample
Environment:
  OBSERVER_LLM_BASE_URL  default http://127.0.0.1:11434/v1
  OBSERVER_LLM_MODEL     required: a chat model the gateway serves
  OBSERVER_LLM_KEY_FILE  default ~/.config/observer/llm.api-key
The key is read from the file at call time and never printed. Requests run strictly one at a time.
Standard library only.
"""
import argparse, json, os, re, sys, time, urllib.request, urllib.error

HERE = os.path.dirname(os.path.abspath(__file__))
BASE = os.environ.get("OBSERVER_LLM_BASE_URL", "http://127.0.0.1:11434/v1")
MODEL = os.environ.get("OBSERVER_LLM_MODEL") or sys.exit("set OBSERVER_LLM_MODEL to a chat model the gateway serves")
KEY_FILE = os.path.expanduser(os.environ.get("OBSERVER_LLM_KEY_FILE", "~/.config/observer/llm.api-key"))

# Recommended request parameters (see README.md)
PARAMS = {
    "temperature": 0.2,
    "top_p": 0.8,
    "max_tokens": 4096,
    "chat_template_kwargs": {"enable_thinking": False},
}

def read(p):
    with open(os.path.join(HERE, p), encoding="utf-8") as f:
        return f.read()

def render(tpl, **kw):
    for k, v in kw.items():
        tpl = tpl.replace("{{%s}}" % k, v)
    return tpl

def chat(messages, schema, timeout=1800, **over):
    body = {"model": MODEL, "messages": messages, **PARAMS, **over}
    if schema is not None:
        body["response_format"] = {"type": "json_schema",
                                   "json_schema": {"name": "observer_notes", "strict": True, "schema": schema}}
    key = open(KEY_FILE).read().strip()
    req = urllib.request.Request(BASE + "/chat/completions", json.dumps(body).encode(),
                                 {"Authorization": "Bearer " + key, "Content-Type": "application/json"})
    t = time.time()
    try:
        d = json.load(urllib.request.urlopen(req, timeout=timeout))
    except urllib.error.HTTPError as e:
        raise SystemExit("HTTP %s: %s" % (e.code, e.read().decode()[:500]))
    d["_wall"] = time.time() - t
    return d

# ---------- minimal JSON schema validator (enough for schema.json) ----------
def validate(v, s, path="$"):
    errs = []
    t = s.get("type")
    types = t if isinstance(t, list) else [t]
    def ok(tp):
        return {"string": isinstance(v, str), "null": v is None, "array": isinstance(v, list),
                "object": isinstance(v, dict), "integer": isinstance(v, int), "number": isinstance(v, (int, float))}[tp]
    if t and not any(ok(x) for x in types):
        return ["%s: expected %s got %s" % (path, t, type(v).__name__)]
    if isinstance(v, dict):
        for r in s.get("required", []):
            if r not in v: errs.append("%s: missing %s" % (path, r))
        if s.get("additionalProperties") is False:
            for k in v:
                if k not in s.get("properties", {}): errs.append("%s: extra key %s" % (path, k))
        for k, sub in s.get("properties", {}).items():
            if k in v: errs += validate(v[k], sub, path + "." + k)
    if isinstance(v, list) and "items" in s:
        for i, x in enumerate(v): errs += validate(x, s["items"], "%s[%d]" % (path, i))
    return errs

# ---------- grounding checks ----------
def norm(x): return re.sub(r"\s+", " ", x.lower())

def all_strings(o):
    if isinstance(o, str): yield o
    elif isinstance(o, list):
        for x in o: yield from all_strings(x)
    elif isinstance(o, dict):
        for x in o.values(): yield from all_strings(x)

NUMWORDS = ["nolla","yksi","kaksi","kolme","neljä","viisi","kuusi","seitsemän","kahdeksan","yhdeksän","kymmen","sata","tuhat","tonni","miljoon"]

def grounding(out, src):
    """Heuristics only: flags digits and names in the output that never occur in the source."""
    s = norm(src)
    issues = []
    for text in all_strings({k: v for k, v in out.items() if k != "title"}):
        text = re.sub(r"\d{4}-\d{2}-\d{2}", " ", text)
        for num in re.findall(r"\d+(?:[.,]\d+)?", text):
            if re.fullmatch(r"\d{4}-\d{2}-\d{2}", num): continue
            if num not in s and not any(w in s for w in NUMWORDS):
                issues.append("number %s not in source" % num)
            elif num not in s:
                issues.append("number %s only as word? (check)" % num)
    names = [p["name"] for p in out.get("people", [])] + [a["owner"] for a in out.get("action_items", []) if a.get("owner")]
    for n in names:
        if n == "Muut": issues.append("owner/person is the anonymous label Muut"); continue
        if n == "Minä": continue
        for part in n.split():
            if norm(part)[:3] not in s: issues.append("name %r not in source" % n)
    return sorted(set(issues))

def check_expected(out, exp):
    res = []
    blob = {k: norm(json.dumps(v, ensure_ascii=False)) for k, v in out.items()}
    for cat, items in exp.get("expect", {}).items():
        for it in items:
            kws = [norm(k) for k in it["any"]]
            pool = blob.get(cat, "")
            if cat == "action_items" and "owner" in it:
                hit = any(any(k in norm(a["task"]) for k in kws) and norm(it["owner"]) in norm(a.get("owner") or "")
                          for a in out.get("action_items", []))
            elif cat == "action_items" and "due" in it:
                hit = any(any(k in norm(a["task"]) for k in kws) and norm(it["due"]) in norm((a.get("due_text") or "") + " " + (a.get("due_date") or ""))
                          for a in out.get("action_items", []))
            else:
                hit = any(k in pool for k in kws)
            res.append((cat, it["any"][0], hit))
    for bad in exp.get("forbidden", []):
        res.append(("forbidden", bad, norm(bad) not in norm(json.dumps(out, ensure_ascii=False))))
    return res

def split_lines(src, chunk_words):
    parts, cur, n = [], [], 0
    for line in src.strip().split("\n"):
        w = len(line.split())
        if cur and n + w > chunk_words:
            parts.append("\n".join(cur)); cur, n = [], 0
        cur.append(line); n += w
    if cur: parts.append("\n".join(cur))
    return parts

def chunked(src, exp, sysmsg, schema, chunk_words):
    """Map: one call per chunk with the normal prompt; reduce: one call merging the partial JSON notes."""
    parts = split_lines(src, chunk_words)
    t0 = time.time(); partial = []; ptok = ctok = 0
    for i, part in enumerate(parts):
        note = "This is part %d of %d of a longer meeting. Extract only what is in this part; do not guess what the other parts contain." % (i + 1, len(parts))
        usr = render(read("prompts/meeting.user.txt"), DATE=exp["date"], WEEKDAY=exp["weekday"], TRANSCRIPT=part, PART_NOTE=note)
        d = chat([{"role": "system", "content": sysmsg}, {"role": "user", "content": usr}], schema)
        partial.append(json.loads(d["choices"][0]["message"]["content"]))
        ptok += d["usage"]["prompt_tokens"]; ctok += d["usage"]["completion_tokens"]
        print("  map %d/%d: %ss, %d prompt tok, %d gen tok" % (i + 1, len(parts), round(d["_wall"]), d["usage"]["prompt_tokens"], d["usage"]["completion_tokens"]), file=sys.stderr)
    rsys = read("prompts/reduce.system.txt")
    ru = render(read("prompts/reduce.user.txt"), DATE=exp["date"], WEEKDAY=exp["weekday"],
                PARTS="\n".join("<part %d>\n%s\n</part %d>" % (i + 1, json.dumps(p, ensure_ascii=False), i + 1) for i, p in enumerate(partial)))
    d = chat([{"role": "system", "content": rsys}, {"role": "user", "content": ru}], schema)
    print("  reduce: %ss, %d prompt tok, %d gen tok" % (round(d["_wall"]), d["usage"]["prompt_tokens"], d["usage"]["completion_tokens"]), file=sys.stderr)
    d["usage"] = {"prompt_tokens": ptok + d["usage"]["prompt_tokens"], "completion_tokens": ctok + d["usage"]["completion_tokens"]}
    d["_wall"] = time.time() - t0
    return d

def summarise(sample, runs, outdir, schema_mode=True, chunk_words=0):
    exp = json.load(open(os.path.join(HERE, "samples", sample + ".expected.json"), encoding="utf-8"))
    kind = exp["kind"]
    src = read("samples/" + exp["file"])
    sysmsg = read("prompts/%s.system.txt" % kind)
    usr = render(read("prompts/%s.user.txt" % kind), DATE=exp["date"], WEEKDAY=exp["weekday"], TRANSCRIPT=src.strip(), PART_NOTE="")
    schema = json.load(open(os.path.join(HERE, "schema.json")))
    results = []
    for r in range(runs):
        if chunk_words:
            d = chunked(src, exp, sysmsg, schema, chunk_words)
        else:
            d = chat([{"role": "system", "content": sysmsg}, {"role": "user", "content": usr}], schema if schema_mode else None)
        u = d["usage"]; tm = d.get("timings", {})
        content = d["choices"][0]["message"].get("content") or ""
        row = {"sample": sample, "run": r, "wall_s": round(d["_wall"], 1), "prompt_tokens": u["prompt_tokens"],
               "completion_tokens": u["completion_tokens"], "finish": d["choices"][0]["finish_reason"],
               "prompt_tps": round(tm.get("prompt_per_second", 0)), "gen_tps": round(tm.get("predicted_per_second", 0), 1)}
        try:
            out = json.loads(content)
        except Exception as e:
            row["json_error"] = str(e); print(json.dumps(row)); results.append(row); continue
        row["schema_errors"] = validate(out, schema)
        row["grounding"] = grounding(out, src)
        ex = check_expected(out, exp)
        row["expected_hit"] = "%d/%d" % (sum(1 for x in ex if x[2]), len(ex))
        row["expected_miss"] = [x[:2] for x in ex if not x[2]]
        print(json.dumps(row, ensure_ascii=False))
        if outdir:
            os.makedirs(outdir, exist_ok=True)
            with open(os.path.join(outdir, "%s.%d.json" % (sample, r)), "w", encoding="utf-8") as f:
                json.dump(out, f, ensure_ascii=False, indent=2)
        results.append(row)
    return results

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("samples", nargs="*")
    ap.add_argument("--out")
    ap.add_argument("--runs", type=int, default=1)
    ap.add_argument("--chunk-words", type=int, default=0, help="map-reduce with chunks of about this many words")
    ap.add_argument("--json-object", action="store_true", help="skip json_schema, rely on prompt only")
    a = ap.parse_args()
    names = a.samples or sorted(f[:-len(".expected.json")] for f in os.listdir(os.path.join(HERE, "samples")) if f.endswith(".expected.json"))
    for n in names:
        summarise(n, a.runs, a.out, not a.json_object, a.chunk_words)

if __name__ == "__main__":
    main()
