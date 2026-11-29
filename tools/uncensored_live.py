"""The providers of config/omnigate.uncensored.json against the real services.

    python tools/uncensored_live.py

Starts the control plane and the data plane with that config, plus one
route per target (`probe:<upstream>:<model>`), and sends each target one
short chat completion through the gateway:

- for a provider whose key variable is set (NEAR_AI_API_KEY, PHALA_API_KEY,
  LEBREL_API_KEY, NANOGPT_API_KEY, UNLID_API_KEY, SILK_API_KEY), a real
  completion is expected, with usage metered;
- for one whose key is not set, the provider's own refusal (401 or 403) is
  expected to come back through the gateway, from that upstream: proof that
  the base URL and path in the config reach the provider's API.

The NEAR targets are attested: the control plane has to verify them first,
and the check says so. Uses the network, so it is not part of
tools/check.py or CI. Spends a few tokens per provider with a key.
"""
import json
import os
import secrets
import sys
import tempfile
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import near_live  # noqa: E402  (its Stack starts the two planes)
from e2e import ROOT, jcall, wait_until  # noqa: E402

CONFIG = os.path.join(ROOT, "config", "omnigate.uncensored.json")

results = []


def check(name, ok, detail=""):
    results.append((name, bool(ok)))
    print(f"  {'PASS' if ok else 'FAIL'}  {name}" + ("" if ok else f"\n        {str(detail)[:600]}"), flush=True)


def probe_config(work):
    """The config with one route per target, written into `work`."""
    with open(CONFIG, encoding="utf-8") as f:
        cfg = json.load(f)
    seen, probes = set(), []
    for route in cfg["routes"]:
        for t in route["targets"]:
            name = f"probe:{t['upstream']}:{t['model']}"
            if name not in seen:
                seen.add(name)
                probes.append({"model": name, "targets": [t]})
    cfg["routes"] = cfg["routes"] + probes
    path = os.path.join(work, "config.json")
    with open(path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2)
    return cfg, probes, path


def main():
    work = tempfile.mkdtemp(prefix="omnigate-uncensored-")
    cfg, probes, path = probe_config(work)
    key_env = {u["name"]: u["api_key_env"] for u in cfg["upstreams"]}
    stack = near_live.Stack(work, 4317, 8317, secrets.token_urlsafe(18))
    stack.env["OMNIGATE_CONFIG"] = path
    print(f"config: {CONFIG} with {len(probes)} probe routes; work folder {work}", flush=True)
    stack.start()
    try:
        print("\n== attested targets (NEAR AI Cloud)", flush=True)
        attested = {t["targets"][0]["model"] for t in probes if t["targets"][0]["upstream"] == "near-ai"}

        def settled():
            _, _, body = stack.admin("GET", "/admin/attestations")
            rows = {a["model"]: a for a in body.get("attestations", [])}
            return rows if attested <= set(rows) and all(rows[m]["state"] != "pending" for m in attested) else None

        rows = wait_until(settled, 180, 1) or {}
        for model in sorted(attested):
            row = rows.get(model) or {}
            check(f"{model}: verified by the control plane", row.get("verified") is True, row.get("reason") or row)

        status, _, made = stack.admin("POST", "/admin/keys", {"name": "uncensored-live"})
        key = made.get("key")
        check("a gateway key for this run", status == 201 and bool(key), (status, made))
        wait_until(lambda: jcall("GET", stack.gateway + "/v1/models", key=key)[0] == 200, 20)
        status, _, listed = jcall("GET", stack.gateway + "/v1/models", key=key)
        names = {m.get("id") for m in listed.get("data", [])}
        wanted = {r["model"] for r in cfg["routes"] if not r["model"].startswith("probe:")}
        check("the gateway lists the config's routes", wanted <= names, sorted(wanted - names))

        print("\n== one short completion per target", flush=True)
        for probe in probes:
            target = probe["targets"][0]
            upstream, model = target["upstream"], target["model"]
            have = bool(os.environ.get(key_env[upstream]))
            body = {"model": probe["model"], "messages": [{"role": "user", "content": "Reply with the single word: ready"}], "max_tokens": 400}
            headers = {"x-omnigate-privacy": "attested"} if upstream == "near-ai" else {}
            started = time.time()
            status, got, answer = jcall("POST", stack.gateway + "/v1/chat/completions", key=key, body=body, headers=headers, timeout=240)
            took = time.time() - started
            via = got.get("x-omnigate-upstream")
            if have:
                said = ((answer.get("choices") or [{}])[0].get("message") or {}).get("content") or ""
                usage = answer.get("usage") or {}
                check(f"{upstream} {model}: answered ({took:.1f} s, {usage.get('prompt_tokens')} in / {usage.get('completion_tokens')} out): {said.strip()[:40]!r}",
                      status == 200 and via == upstream and usage.get("completion_tokens"), (status, via, answer))
            else:
                err = answer.get("error") if isinstance(answer.get("error"), dict) else {"message": answer.get("error") or answer.get("detail") or answer}
                check(f"{upstream} {model}: no {key_env[upstream]}, and it is the provider that refuses ({status}, from {via}): {str(err.get('message'))[:70]!r}",
                      status in (401, 403) and via == upstream, (status, via, answer))
    finally:
        stack.stop()
    failed = [n for n, ok in results if not ok]
    print(f"\n{len(results) - len(failed)} of {len(results)} passed")
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
