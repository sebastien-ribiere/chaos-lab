#!/usr/bin/env python3
"""Agrège reports/evidence/*.json (exécutions RÉELLES) en reports/validation.json, consommé par gen_inventory.py.
Règle : une faute est « testé » si une injection a produit un ChaosResult terminé (Completed*) ; le verdict (Pass/Fail des probes)
est conservé comme résultat scientifique, il ne change pas le statut de compatibilité. « en-échec » = pas de ChaosResult terminé."""
import glob, json, os
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
out = {}
for f in sorted(glob.glob(os.path.join(ROOT, "reports/evidence/*.json"))):
    d = json.load(open(f, encoding="utf-8"))
    for r in d.get("chaosResults", []):
        fault = r.get("fault")
        if not fault: continue
        ok = (r.get("phase") or "").startswith("Completed")
        e = out.setdefault(fault, {"status": "en-échec", "evidence": []})
        e["evidence"].append({"file": os.path.relpath(f, ROOT).replace("\\", "/"), "profile": d["profile"], "experiment": d["experiment"], "verdict": r.get("verdict"), "phase": r.get("phase"), "probeSuccessPercentage": r.get("probeSuccessPercentage")})
        if ok: e["status"] = "testé"
for k, v in out.items(): v["evidence"] = v["evidence"][-6:]
json.dump(out, open(os.path.join(ROOT, "reports/validation.json"), "w", encoding="utf-8"), indent=1, ensure_ascii=False)
print({k: v["status"] for k, v in out.items()})
