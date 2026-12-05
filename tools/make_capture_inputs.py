"""Capture inputs for tools/capture-mac.sh: python3 tools/make_capture_inputs.py <capture-dir> <swiftium-checkout>/resources
Copies the LimeSDR board, a clean sample template (Starter.PrjTpl) and a small generic SQLite catalog (catalog/catalog.sqlite)."""
import json, shutil, sqlite3, sys, os
root = sys.argv[1]; src = sys.argv[2]
os.makedirs(root, exist_ok=True)
# optional third argument: another board folder, copied as <capture-dir>/<its name> (for SWIFTIUM_CAPTURE_PROJECT)
if len(sys.argv) > 3:
    b = root + "/" + os.path.basename(sys.argv[3].rstrip("/")); shutil.rmtree(b, ignore_errors=True)
    shutil.copytree(sys.argv[3], b, ignore=shutil.ignore_patterns("Outputs", "History", "*.zip", "*.$$$", "__Previews"))
if not os.path.exists(root + "/limesdr-usb-1v4"):
    shutil.copytree(src + "/boards/limesdr-usb-1v4", root + "/limesdr-usb-1v4", ignore=shutil.ignore_patterns("3d"))
# template: a clean copy of ParalaX2 under a generic name
t = root + "/Starter.PrjTpl"
shutil.rmtree(t, ignore_errors=True); shutil.copytree(src + "/templates/templates/ParalaX2.PrjTpl", t)
j = json.load(open(t + "/template.json")); j["name"] = "Starter"
s = json.dumps(j).replace("ParalaX Engineering", "Example Electronics"); assert "aralax" not in s.lower() and "/Users" not in s, s
open(t + "/template.json", "w").write(json.dumps(json.loads(s), indent=2))
os.makedirs(root + "/projects", exist_ok=True)
# catalog
c = root + "/catalog"; shutil.rmtree(c, ignore_errors=True); os.makedirs(c)
names = ["MPN", "Value", "Package", "SymbolPath", "Symbol", "FootprintPath", "Footprint", "Manufacturer", "Stock"]
cols = []
for i, n in enumerate(names):
    cols.append({"name": n, "ordinal": i + 1, "type": "int", "max_length": 4, "nullable": True, "collation": None, "codepage": None} if n == "Stock" else
                {"name": n, "ordinal": i + 1, "type": "varchar", "max_length": 255, "nullable": True, "collation": "SQL_Latin1_General_CP1_CI_AI", "codepage": 1252})
fm = [("MPN", "MPN"), ("Value", "Value"), ("SymbolPath", "[Library Path]"), ("Symbol", "[Library Ref]"), ("FootprintPath", "[Footprint Path 1]"), ("Footprint", "[Footprint Ref 1]")]
sections = [{"name": "OutputDatabaseLinkFile", "options": [["Version", "1.1"]]}, {"name": "DatabaseLinks", "options": [["AddMode", "3"], ["RemoveMode", "1"], ["UpdateMode", "2"]]},
            {"name": "Table1", "options": [["TableName", "Parts"], ["SchemaName", "dbo"], ["Enabled", "True"]]}]
for i, (n, p) in enumerate(fm):
    sections.append({"name": f"FieldMap{i+1}", "options": [["Options", f"FieldName=Parts.{n}|TableNameOnly=Parts|FieldNameOnly={n}|FieldType={0 if i == 0 else 1}|ParameterName={p}|Unknown=retained=x|"]]})
md = {"format": 1, "catalog_id": "16a060c9-5934-4e1e-8b94-92debd2f7444", "captured_utc": "2026-12-03T00:00:00Z", "database": "Example", "database_collation": "SQL_Latin1_General_CP1_CI_AI",
      "server_version": "example", "consistency": "example", "source_sha256": "a" * 64, "library_root": ".", "tables": [{"schema": "dbo", "name": "Parts", "columns": cols}],
      "dblib": {"encoding": "windows-1252", "retained_sha256": "b" * 64, "text": "[OutputDatabaseLinkFile]\nVersion=1.1\n", "sections": sections, "removed_sections": []}}
db = sqlite3.connect(c + "/catalog.sqlite")
db.execute("CREATE TABLE __swiftium_metadata(key TEXT PRIMARY KEY,value TEXT NOT NULL)")
db.execute("CREATE TABLE Parts(__swiftium_id INTEGER PRIMARY KEY AUTOINCREMENT," + ",".join(f'"{n}" {"INTEGER" if n=="Stock" else "TEXT"}' for n in names) + ") STRICT")
for k in sorted(md): db.execute("INSERT INTO __swiftium_metadata VALUES (?,?)", (k, json.dumps(md[k], sort_keys=True, separators=(",", ":"), ensure_ascii=False)))
rows = []
for v, mpn in [("1k", "RC0603FR-071KL"), ("4.7k", "RC0603FR-074K7L"), ("10k", "RC0603FR-0710KL"), ("47k", "RC0603FR-0747KL"), ("100k", "RC0603FR-07100KL")]:
    rows.append((mpn, v + " 1%", "0603", "Passives.SchLib", "Res", "Passives.PcbLib", "R0603", "Yageo", 12000))
for v, mpn in [("100nF", "CC0603KRX7R9BB104"), ("1uF", "CC0603KRX5R6BB105"), ("10uF", "CL10A106KP8NNNC"), ("22pF", "CC0603JRNPO9BN220")]:
    rows.append((mpn, v, "0603", "Passives.SchLib", "Cap", "Passives.PcbLib", "C0603", "Yageo" if mpn[0] == "C" and mpn[1] == "C" else "Samsung", 8000))
rows += [("BAT54S", "Schottky dual", "SOT-23", "Discrete.SchLib", "Diode2", "Discrete.PcbLib", "SOT23", "Nexperia", 3000), ("LM3480IM3-3.3", "3.3V LDO", "SOT-23", "Power.SchLib", "LDO", "Power.PcbLib", "SOT23", "TI", 950)]
db.executemany("INSERT INTO Parts(" + ",".join(names) + ") VALUES (" + ",".join("?" * 9) + ")", rows); db.commit(); db.close()
