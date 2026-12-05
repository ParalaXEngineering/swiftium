#!/usr/bin/env python3
"""Generate SwiftiumSession/Project/FabProfile+JLCPCB.swift from the JLCPCB stackup workbook.

Usage: tools/.venv/bin/python -I tools/gen_jlcpcb_stackups.py <JLCPCB_Stackups-YYYY-MM-DD.xlsx>

The workbook (sheets Stackups, Couches, Sources) is the JLCPCB configurator's no-surcharge impedance templates; it stays
outside the repo. Rules: docs/ai-reference/features/template-boards.md, "Fab profiles".
"""
import os
import re
import sys

import openpyxl

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "SwiftiumKit", "Sources", "SwiftiumSession", "Project", "FabProfile+JLCPCB.swift")
# Dk from JLCPCB's impedance page (owner); 2313 and 106 are not published: unknown.
PREPREG_DK = {"7628": 4.4, "3313": 4.1, "1080": 3.91, "2116": 4.16}
CORE_DK = 4.6
COPPER_GROUPS = [(1, 0.5), (1, 1), (1, 2), (2, 0.5), (2, 1), (2, 2)]


def num(x):
    return ("%.6f" % x).rstrip("0").rstrip(".")


def main(path):
    name = os.path.basename(path)
    date = re.search(r"\d{4}-\d{2}-\d{2}", name)
    if not date:
        sys.exit("the workbook name must hold its date (YYYY-MM-DD)")
    wb = openpyxl.load_workbook(path, read_only=True, data_only=True)
    source = next(r[1] for r in wb["Sources"].iter_rows(values_only=True) if r[0] == "Source technique")

    layers_by_id = {}
    for r in list(wb["Couches"].iter_rows(values_only=True))[1:]:
        if r[0] is None:
            continue
        kind, material, mm = r[7], r[9], r[10]
        if kind == "Cuivre":
            token = "c" + num(mm)
        elif kind == "Prepreg":
            assert material.endswith("*1"), material
            style = material[:-2]
            dk = PREPREG_DK.get(style)
            token = "p%s:%s:%s" % (num(mm), num(dk) if dk is not None else "?", style)
        elif kind == "Core":
            token = "k%s:%s" % (num(mm), num(CORE_DK))
        else:
            sys.exit("unknown layer type %r" % kind)
        layers_by_id.setdefault(r[0], []).append((token, mm))

    stacks, by_ref = [], {}
    for index, r in enumerate(list(wb["Stackups"].iter_rows(values_only=True))[1:]):
        if r[0] is None:
            continue
        sid, ref, choice, count, nominal, outer, inner, pressed = r[:8]
        assert re.fullmatch(r"[A-Za-z0-9-]+", ref), ref
        tokens = [t for t, _ in layers_by_id[sid]]
        assert tokens[0][0] == "c" and tokens[-1][0] == "c" and sum(t[0] == "c" for t in tokens) == count, sid
        assert abs(sum(mm for _, mm in layers_by_id[sid]) - pressed) < 1e-6, sid
        assert (outer, inner) in COPPER_GROUPS, (sid, outer, inner)
        no_req = choice == "No requirement"
        known = by_ref.get(ref)
        if known is not None and known["tokens"] == tokens:
            known["noreq"] = known["noreq"] or no_req  # the same stackup offered both ways
            continue
        stack = dict(ref=ref if known is None else ref + "-2", count=count, nominal=nominal, outer=outer, inner=inner,
                     pressed=pressed, tokens=tokens, noreq=no_req, index=index)
        assert stack["ref"] not in by_ref, "%s offered three times" % ref
        by_ref[stack["ref"]] = stack
        stacks.append(stack)

    stacks.sort(key=lambda s: (s["count"], s["nominal"], COPPER_GROUPS.index((s["outer"], s["inner"])), not s["noreq"], s["index"]))
    # The default of a (layers, thickness) is its first build-up with a known Dk everywhere; the rest keep their order.
    # When none has one, the order stays (the default is refused on write).
    groups = {}
    for s in stacks:
        groups.setdefault((s["count"], s["nominal"]), []).append(s)
    stacks = []
    for group in groups.values():
        first = next((s for s in group if not any(t.startswith("p") and ":?:" in t for t in s["tokens"])), group[0])
        stacks += [first] + [s for s in group if s is not first]
    lines = ["%s %d %s %s/%s %s %s" % (s["ref"], s["count"], num(s["nominal"]), num(s["outer"]), num(s["inner"]), num(s["pressed"]), " ".join(s["tokens"]))
             for s in stacks]
    counts = {}
    for s in stacks:
        counts[s["count"]] = counts.get(s["count"], 0) + 1
    summary = ", ".join("%dL %d" % kv for kv in sorted(counts.items()))
    header = f"""// JLCPCB's no-surcharge impedance stackups ({source}, JLCPCB configurator), read {date.group(0)}.
// One line per stackup: reference, copper layers, nominal mm, outer/inner copper oz, pressed mm, then the layers top to
// bottom: c<copper mm>, p<prepreg mm>:<Dk>:<glass style>, k<core mm>:<Dk>; Dk ? = not published (2313, 106).
// A reference offered twice ("No requirement" and explicit) with the same layers is kept once; with different layers both
// are kept, the later one named <reference>-2. Order: layer count, nominal thickness, copper oz (1/0.5, 1/1, 1/2, 2/0.5, 2/1,
// 2/2), the "No requirement" stackup first, then the workbook's order; then the first build-up of a layer count and
// thickness with every Dk known moves to the front (none: the order stays). The first of a layer count and thickness is its default.
// {len(stacks)} stackups: {summary}.

extension FabProfile {{
    static let jlcpcbStackupTable = \"\"\"
"""
    body = "".join("        " + line + "\n" for line in lines)
    with open(OUT, "w") as f:
        f.write(header + body + "        \"\"\"\n}\n")
    print("%d stackups -> %s" % (len(stacks), os.path.normpath(OUT)))
    print(summary)


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(sys.argv[1])
