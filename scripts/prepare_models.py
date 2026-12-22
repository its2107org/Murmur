"""Makes the engine's model files with Liquid's own lfm.py, for the app to download.

  python scripts/prepare_models.py ENGINE_DIR OUT_DIR

Runs on a GitHub runner (the files come from Hugging Face). Writes, flat in OUT_DIR:
  text-model.bin, text-draft.bin, text-tokenizer.json, text-tokenizer_config.json
  vision-model.bin, vision-draft.bin, vision-tower.bin, vision-tokenizer.json, vision-tokenizer_config.json,
  vision-processor_config.json, vision-chat_template.jinja
  manifest.json  (each file's size and sha256)
  probe.json     (prompts rendered and tokenised by Python, which the Swift check compares against)
The drafter is optional: if Hugging Face refuses it, the app runs without it (slower).
"""
import hashlib
import json
import os
import shutil
import sys
import traceback

ENGINE, OUT = sys.argv[1], sys.argv[2]
sys.path.insert(0, ENGINE)
import lfm  # noqa: E402
import numpy as np  # noqa: E402
from huggingface_hub import hf_hub_download  # noqa: E402

os.makedirs(OUT, exist_ok=True)
lfm.MODELS = os.path.join(ENGINE, "models")
os.makedirs(lfm.MODELS, exist_ok=True)
notes = {}


def prepare(kind):
    """lfm.prepare, with the drafter optional."""
    k = lfm.KINDS[kind]
    d = os.path.join(lfm.MODELS, k["hf"].split("/")[1])
    extra = ("chat_template.jinja", "processor_config.json") if kind == "vision" else ()
    for f in ("config.json", "tokenizer.json", "tokenizer_config.json") + extra:
        hf_hub_download(k["hf"], f, local_dir=d)
    for f in ("LICENSE", "README.md"):
        try:
            hf_hub_download(k["target"][0], f, local_dir=os.path.join(d, "gguf"))
        except Exception as e:  # noqa: BLE001
            print(f"{kind}: no {f} in {k['target'][0]}: {e}")
    get = lambda part: hf_hub_download(*k[part], local_dir=lfm.MODELS)  # noqa: E731
    out = {"dir": d}
    full = json.load(open(os.path.join(d, "config.json")))
    cfg = {**full["text_config"], "tie_word_embeddings": full.get("tie_word_embeddings", True)} if "text_config" in full else full
    types = "".join({"conv": "c", "full_attention": "f", "sliding_attention": "s"}[t] for t in cfg["layer_types"])
    out["target"] = os.path.join(lfm.MODELS, k["target"][1].replace(".gguf", ".bin"))
    tensors = lfm.load_gguf_tensors(get("target"), cfg, types)
    embed = tensors["embed"]
    tensors.update(lfm.screen_head(embed, 32))
    lfm.write_model(out["target"], lfm.target_lines(cfg, types, "int4") + ["group 32", f"source {k['target'][1]}"], tensors, False)
    del tensors
    try:
        lines, dt = lfm.load_dflash2_tensors(get("draft"))
        ids = lfm.draft_vocab(np.load(os.path.join(ENGINE, "token_freq_mix.npy")), k["vocab"], d)
        dt["lm_head"], dt["sel_succ"] = embed[ids], dt["sel_succ"][ids]
        dt["dvocab"] = ids.astype(np.int32)
        out["draft"] = os.path.join(lfm.MODELS, k["draft"][1].replace(".gguf", ".bin"))
        lfm.write_model(out["draft"], ["LFM1", "kind draft", *lines, f"draft_vocab {k['vocab']}", "format int4", "group 32"], dt, True, 32)
        notes[f"{kind}-draft"] = "ok"
    except Exception:  # noqa: BLE001
        traceback.print_exc()
        notes[f"{kind}-draft"] = "missing"
        print(f"::warning::{kind}: no drafter; the app will run without it")
    if "tower" in k:
        out["tower"] = os.path.join(lfm.MODELS, k["tower"][1].replace(".gguf", ".bin"))
        lfm.convert_vision(get("tower"), out["tower"], full)
    return out


def sha(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 22), b""):
            h.update(b)
    return h.hexdigest()


probe = {}
for kind in ("text", "vision"):
    files = prepare(kind)
    names = {"target": "model.bin", "draft": "draft.bin", "tower": "tower.bin"}
    for part, name in names.items():
        if part in files:
            shutil.move(files[part], os.path.join(OUT, f"{kind}-{name}"))
    for f in os.listdir(files["dir"]):
        if f.endswith((".json", ".jinja")) and f != "config.json":
            shutil.copy(os.path.join(files["dir"], f), os.path.join(OUT, f"{kind}-{f}"))
    lic = os.path.join(files["dir"], "gguf", "LICENSE")
    if os.path.exists(lic):
        shutil.copy(lic, os.path.join(OUT, f"{kind}-LICENSE"))
    readme = os.path.join(files["dir"], "gguf", "README.md")
    if os.path.exists(readme):
        print(f"--- {kind} model card head ---")
        print(open(readme, encoding="utf-8").read()[:1500])

    tok = lfm.tokenizer(files["dir"])
    cases = []
    if kind == "text":
        convs = [
            [("user", "Write a haiku about the sea.")],
            [("user", "What's 17 × 23? Answer briefly, s'il vous plaît — merci!"), ("assistant", "391."), ("user", "Now in Roman numerals 🙂")],
        ]
        for think in (True, False):
            for c in convs:
                text = lfm.chat_template(c, think)
                cases.append({"turns": c, "thinking": think, "text": text,
                              "ids": tok.encode(text, add_special_tokens=False).ids})
    else:
        template = lfm.vl_template(files["dir"])
        msgs = [
            [{"role": "user", "content": "Hello there"}],
            [{"role": "user", "content": [{"type": "image"}, {"type": "text", "text": "What is in this photo?"}]}],
            [{"role": "user", "content": [{"type": "image"}, {"type": "text", "text": "Describe it."}]},
             {"role": "assistant", "content": "A red bicycle."},
             {"role": "user", "content": "What colour are the tyres?"}],
        ]
        grids = {}
        for w, h in ((4032, 3024), (3024, 4032), (1170, 2532), (640, 480), (100, 100)):
            grids[f"{w}x{h}"] = lfm.picture_grid(w, h, files["dir"])
        for think in (True, False):
            for m in msgs:
                n_pics = sum(1 for x in m if isinstance(x["content"], list) for y in x["content"] if y["type"] == "image")
                specs = ["x 640 480 %d %d" % grids["640x480"]] * n_pics
                rendered = template.render(messages=m, add_generation_prompt=True, bos_token="<|startoftext|>", enable_thinking=think)
                cases.append({"messages": m, "thinking": think, "rendered": rendered,
                              "ids": lfm.vl_ids(tok, template, m, specs, think), "grid": list(grids["640x480"])})
        probe["grids"] = grids
        probe["eos"] = tok.token_to_id("<|im_end|>")
    probe[kind] = cases
    probe[f"{kind}-eos"] = tok.token_to_id("<|im_end|>")
    probe[f"{kind}-think_end"] = tok.token_to_id("</think>")

json.dump(probe, open(os.path.join(OUT, "probe.json"), "w"), ensure_ascii=False, indent=1)
manifest = {"notes": notes, "files": {}}
for f in sorted(os.listdir(OUT)):
    p = os.path.join(OUT, f)
    manifest["files"][f] = {"size": os.path.getsize(p), "sha256": sha(p)}
json.dump(manifest, open(os.path.join(OUT, "manifest.json"), "w"), indent=1)
print(json.dumps(manifest, indent=1))
print("--- probe ---")
for kind in ("text", "vision"):
    for c in probe[kind]:
        print(repr(c.get("text") or c.get("rendered")))
print(json.dumps(probe["grids"]))
