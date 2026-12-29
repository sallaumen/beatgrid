# compare.py <before dir> <after dir>: every row, by id, in the columns both versions have.
import json, pathlib, sys
before, after = map(pathlib.Path, sys.argv[1:3])
lost = 0
for old in sorted(before.glob("*.json")):
    new = after / old.name
    a = {r["id"]: r for r in map(json.loads, old.read_text().splitlines())}
    b = {r["id"]: r for r in map(json.loads, new.read_text().splitlines())} if new.exists() else {}
    gone, changed = [k for k in a if k not in b], {}
    for key in a.keys() & b.keys():
        for column, value in a[key].items():
            if column not in b[key]: changed.setdefault(column + " (coluna saiu)", []).append(value)
            elif b[key][column] != value: changed.setdefault(column, []).append((value, b[key][column]))
    print(f"  {old.stem}: {len(a)} linhas antes, {len(b)} depois, {len(gone)} perdidas" + "".join(f"\n      {c}: {len(v)} mudaram, ex. {str(v[0])[:160]}" for c, v in changed.items()))
    lost += len(gone)
sys.exit(1 if lost else 0)
