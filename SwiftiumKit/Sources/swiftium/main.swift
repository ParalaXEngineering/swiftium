import AltiumContainer
import AltiumFormats
import CoreGraphics
import Foundation
import SwiftiumBench
import SwiftiumDerived
import SwiftiumModel
import SwiftiumSession
import SwiftiumRender

let usage = """
    usage: swiftium <verb> <file> [options]   |   swiftium --version
      dblib <file.DbLib> [--catalog catalog.sqlite] [--json]  Safe read-only tables/mappings; optional snapshot compatibility check.
      dblib-edit <file.DbLib> [--rename-parameter FIELDMAP=NAME] [--visible FIELDMAP=true|false] [--enable TABLE=true|false] [--key TABLE=FIELDMAP] [--remap-field FIELDMAP=COLUMN] [--add-field-map TABLE=COLUMN=PARAMETER] [--remove-field-map FIELDMAP] [--connection server|port|database|user=VALUE] [--catalog file.sqlite | --output path] [--json]
                              Byte-preserving edits in order, one transaction; targets are section names (table2, fieldmap7).
      libraries <settings.json> [--action list|add|remove|enable|disable|location|clear-location|resolve|resolve-all|connection|encryption] [--path file] [--id UUID]
                [--role source|catalog|libraryRoot|catalogFolder] [--enabled-only] [--disabled] [--trust sha256] [--allow-unencrypted] [--json]
                encryption preserves certificate approval; omit --allow-unencrypted to require encryption.
      recovery [file] --directory <private-folder> --action list|recover|discard [--output <new file>] [--json]
      recover-save <file> --restore-backup|--keep-file [--json]
                              After an interrupted file-only save left <file> different from its
                              backup (opens refuse), restore the backup or keep the file as it is.
      catalog-script <catalog.sqlite> --script commands.json [--json]
                              Actions: add/edit/duplicate/delete/association/add-column {schema,table,name}/undo/redo; each committed at once.
      catalog-alter-sql --schema S --table T [--column NAME]... [--json]
                              Prints the SQL Server ALTER TABLE for the lifecycle columns (default) or the named columns.
      catalog-tables <catalog.sqlite|SQL Server DbLib> [--allow-unencrypted] [--trust sha256] [--json]
                              catalog-tables/search/check read a SQL Server DbLib live (no cache); inspect/resolve need a Local SQLite
                              (live row IDs last one session).
      dblib-connect <DbLib> [--allow-unencrypted] [--trust sha256]
                              Logs in to the DbLib's SQL Server; prints the status (rows: the enabled tables' total). Nothing is written.
      part-search <SchLib|IntLib|DbLib|sqlite> [--catalog local.sqlite | --live] [--allow-unencrypted] [--trust sha256] [--root granted-directory] [--query literal] [--table category] [--filter Column=v1,v2|Column>=16V] [--group Col1,Col2] [--sort Col[:desc]] [--json]
      catalog-search <catalog.sqlite|DbLib> [--schema S] [--table T] [--query literal] [--mode binary|unicodeFolded] [--offset 0] [--limit 200] [--sort column] [--direction ascending|descending] [--sort-mode binary|unicodeFolded] [--json]
      supplier-search --provider digikey|mouser (--mpn X | --keyword X) [--limit 10] [--json]  (env SWIFTIUM_DIGIKEY_CLIENT_ID/_SECRET, SWIFTIUM_MOUSER_API_KEY, else Keychain)
                              Binary UTF-8 substring by default; unicodeFolded approximates case/accent folding, not source SQL collation.
      catalog-inspect <catalog.sqlite> --schema S --table T (--row persisted-id | --key dblib-key) [--json]
      catalog-resolve <catalog.sqlite> --schema S --table T (--row persisted-id | --key dblib-key) --root granted-directory [--json]
      catalog-check <catalog.sqlite|DbLib> --root granted-directory [--schema S] [--table T] [--query literal] [--limit 10000] [--json]
                              Symbol pins against footprint pads per record: ok/review/error, pad role matrix, suggested footprint.
      compare-schematic-pdf <sheet> --pdf <file> --page N --output <new-directory> [--project <file>] [--variant <name>]
      export-pdf <PrjPcb|SchDoc> --out <new.pdf> [--sheet [name]] [--mono] [--json]
                              Optional --theme altium|swiftium and --variant <name> match the app's display settings.
                              --copy <channel path> prints one channel instance, with --sheet (or a lone SchDoc).
      pickplace <PcbDoc> [--project <PrjPcb>] [--variant <name>] [--units mm|mil] [--output <new.csv>]
      gerber <PcbDoc> --out <new-directory> [--project <PrjPcb>] [--solder-default-ticks INT] [--paste-default-ticks INT] [--exclude-unconnected-mid-layer-pads] [--json]  X2 Gerber, Excellon drills and Gerber job; mask fallbacks in ticks (10000 per mil).
      render <file> --output <png|pdf|svg> [--backend metal|coreGraphics] [--layer name|0xID] [--pixel-mm value] [--side top|bottom]
                              PCB .pdf/.svg: vector page at 1:1 with a 5 mm margin around the board (no --width/--height/--zoom/--pixel-mm/--center-mm).
                              Schematics accept --project <file> [--variant <name>] [--copy <sheet symbol|path>]
                              (--copy: one channel copy with its physical designators).
                              Libraries require --item name; IntLib also --library embedded-path.
                              SchLib accepts --part 1 --display-mode 0. SchDoc and PcbDoc accept --project <PrjPcb>.
                              Display settings: --palette altium|altiumSoft|realistic (PCB), --theme altium|swiftium (schematic).
      schematic-colors <directory> [--kind schdoc|schlib] [--json]
                              Every *COLOR property per schematic record kind over the SchDoc/SchLib files below,
                              with object and file counts per value (the stock defaults are the most frequent).
      list <library> [--library embedded-path] [--item name] [--json]
                              Enumerate SchLib/PcbLib/IntLib, or selected item record counts.
      extract <IntLib> --out <new-directory> [--json]
                              Write the embedded SchLib/PcbLib/PCB3DLib/MDL/CKT files and a <name>.LibPkg; each SchLib/PcbLib is reopened.
      compile-intlib <LibPkg> --out <new.IntLib> [--json]
                              Compile the LibPkg's SchLib/PcbLib members into a new IntLib, read back and checked before it is published.
      project <file.PrjPcb> [--action create|add|remove|list] [--path existing-file] [--section DocumentN] [--param NAME=VALUE ...] [--json]
      project erc list|set|matrix <file.PrjPcb> [--key TypeN --level 0...3] [--row 1...17 --column 1...17 --level N|W|E|F] [--json]
      project param list|set|remove <file.PrjPcb> [--name NAME] [--value VALUE] [--json]
      project close <file.PrjPcb> [--json]   Open and close a headless session.
      template list|check <folder.PrjTpl> [--json]   Project template resources with counts; check exits 1 on errors.
      template starter <new.PrjTpl> | template duplicate <source.PrjTpl> <new.PrjTpl>
      template create <template.PrjTpl> <parent-folder> --name <Name> [--stackup <manifest-path>|none] [--board <manifest-path>|none] [--git] [--dry-run] [--json]
                              New project folder <parent>/<Name> (all or nothing); defaults are the template's default
                              stackup and board; --dry-run prints the paths that would be created and writes nothing.
      template stackup <template.PrjTpl> include <path> | exclude <path> | default <path|none>
                              | add (--pcbdoc <file> | --starter <2-layer|4-layer|6-layer> | --copy <path>) --name <Name> [--json]
                              Edit the template's stackup list; add writes Stackups/<Name>.stackup and prints its manifest path.
      template vias <template.PrjTpl> list [--json] | add [--name <Name>] --drill mm --pad mm [--middle-pad mm --bottom-pad mm]
                              [--description <text>] [--tenting none|top|bottom|both] [--remove-unused] [--plane-clearance mm]
                              [--in-pad] [--ipc none|I-a|I-b|II-a|II-b|III-a|III-b|IV-a|IV-b|V|VI-a|VI-b|VII]
                              | set <name> [same options] [--rename <Name>|dynamic] [--middle-pad none] | remove <name>
                              | include <name> | exclude <name> | default <name|none> | convert
                              Edit the template's pad via library (.PvLib, through vias; add creates Vias/Vias.PvLib
                              when it has none; without --name the dynamic name, e.g. v60h30); an older vias.json is
                              converted at the first edit or by convert (blind and buried vias dropped); list shows each
                              via's aspect ratio per included stackup and the library's pads (read only).
      template fab list [--json] | template fab add <template.PrjTpl> <fab>-<profile> --layers n [--thickness mm] [--build-up name] [--dry-run] [--json]
                              Fab profiles (eurocircuits-6C|6D|8D|8E, jlcpcb-standard) with each value's label (sourced,
                              derived, assumed); add writes the profile's stackup, rule file (first priority) and via once,
                              printing each item new or exists; --dry-run writes nothing.
      template library <template.PrjTpl> list [--json] | add <file> [--mode link|copy] | remove <path> | mode <path> link|copy | local on|off
                              Library links: copy (default) puts the file in Library/, link keeps its absolute path;
                              list shows found / missing and "database file is not copied" for a copied .DbLib.
      template import-project <project.PrjPcb> <name> --to <parent-folder> [--content <sheet>|none]... [--dry-run] [--json]
                              New <parent>/<name>.PrjTpl from a project: sheets in project order (sizes, kinds), the sheet
                              template, stackup and rules of its first PcbDoc, OutJobs, library links. --content copies that
                              sheet's content (default: the lettered [A]..[Z] sheets); --dry-run prints the plan.
      template sheet-template <template.PrjTpl> generate [--company s] [--logo file] [--size A4] [--portrait] [--fields a,b]
                              [--font system|times] [--name file] | import <file.SchDot> [--name file] | remove
                              Set the template's sheet template (Templates/<name>.SchDot) and print its manifest path.
      resolve <project> [--json]   Resolve PrjPcb references: found, missing, ambiguous or unsupported.
      nets <PrjPcb|SchDoc> [--json]  Schematic buses, harnesses, power ports and named nets (no automatic nets).
      compile <PrjPcb> [--variant <name>] [--json] [--time] [--erc] [--check [--netlist <Wire List .NET>]] [--library-settings <settings.json>]
                              Compiled nets: members (designator.pin), the objects that name or join each net (sheet and
                              location), its PCB nets, then the PCB comparison and timings. --library-settings adds the
                              footprint names of that file's enabled PcbLibs (see libraries) to the footprint check. --time also measures a full
                              recompile (every sheet changed) and a one-sheet recompile, median of five runs each.
                              --check compares net membership partitions and names with the PCB pad nets and, with
                              --netlist, an Altium Wire List export: summary, or the full diff with --json.
      eco <PrjPcb> [--pcb <PcbDoc>] [--apply --output <new PcbDoc>] [--json]
                              ECO compare (report only): what Update PCB would change on the board the compile links (or
                              --pcb, another PcbDoc of the project): problem lines with their reason, then counts per kind
                              (PCB-only components and nets are info); --json the full list. --apply applies every
                              applicable line as one edit and saves the board as the new file --output (never in place):
                              problem lines, then applied counts per kind.
      eco-scratch <PrjPcb> [--work <dir>] [--json]
                              From-scratch Update PCB on a copy of the project: a new board added, the ECO applied, saved,
                              reopened and compared with the project's board (designators, footprints, pad nets, classes):
                              PASS, or the differences by cause, with the time. tools/eco_scratch.py runs the corpus.
      netlist <PrjPcb> [--variant <name>] [--format wirelist|json] [--output <file>]
                              The compiled nets as an Altium Wire List .NET (component list, nets of two or more pins,
                              Latin-1), or as JSON. A variant leaves its Not Fitted parts out.
      probe <PrjPcb> (--net <name> | --part <reference> … | --bom <BomDoc> --line <N> …) [--variant <name>] [--find <text>] [--kinds <kind,…>] [--match-case] [--whole-word] [--json] [--time] [--render <directory>] [--destinations]
                              Net Probe: the net's pins, aliases, and one tile per sheet instance and per copper layer with
                              the bounds it frames (mil). --time measures the modal's data and first tiles; --render
                              writes every tile as a PNG. --destinations adds a component probe's BomDoc lines and
                              Variant Manager rows (the variant's fitting).
      memory <PrjPcb> [--nets 20] [--rounds 2] [--tile-limit-mb 64] [--json]
                              Memory of the app's pattern, in rounds: every sheet and the PCB shown, the most connected nets
                              probed (tiles in a byte-bounded cache), then everything closed and evicted as under memory
                              pressure. Live allocator bytes, physical footprint and its peak, tile and scene cache bytes.
      hierarchy <PrjPcb> [--json]  Schematic sheet tree from sheet symbols; unreferenced sheets are top level.
      variant create|rename|duplicate|delete|fit|unfit|alternate|param <PrjPcb> --name NAME [--to NAME] [--designator REF --uid PATH] [--parameter NAME --value VALUE|--remove] [--library FILE --symbol NAME]
      variants <PrjPcb> [--json]   Placed schematic parts by Base and each variant: Fitted / Not Fitted, per-variant counts.
      text <SchDoc|PcbDoc> [--project <PrjPcb>] [--variant <name>] [--json]
                              Every text object of the sheet (texts, text frames): id, record, raw text and the value
                              its =Name special string resolves to (TextResolver), with the special and unresolved counts.
      pick <PcbDoc|SchDoc> --at <x,y> [--tolerance <mil>] [--layer <name|0xID>[,...]] [--project <PrjPcb>] [--variant <name>]
           [--copy <sheet symbol|path>] [--time] [--json]
                              What a click at x,y (mil) selects, in pick chooser order: id, title and the selection bar's
                              object (ObjectInfo) for each. By shape: PCB holes, hidden objects and hidden layers (--layer
                              shows only those) excluded, a component inside its footprint, a pour once; sheets topmost
                              first, net facts from the compiled project (a lone sheet compiles alone). Tolerance default 1.
                              --time adds the picker build and the median of 100 warm picks.
      inspect <PcbDoc|SchDoc> --object <id> [--project <PrjPcb>] [--variant <name>] [--copy <sheet symbol|path>] [--json]
                              One object's ObjectInfo by the id pick prints (Pad(12), Component(3), Polygon(0), Dimension(0), SchematicNode(41)).
      connected <PcbDoc> --seed <id>[,<id>...] --level <1|2> [--project <PrjPcb>] [--json]
                              The app's Tab on selected copper: 1 the connected track run (end to end or at a T, stopping
                              at pads and vias), 2 all copper touching it across layers through vias and through-hole
                              pads. By geometric contact, never by net name; uncertain contacts are excluded and counted.
      pcb fields <PcbDoc> --object <id> [--unit mil|mm] [--json]
      pcb set <PcbDoc> --object <id> --set KEY=VALUE... [--unit mil|mm] [--output PATH] [--json]
                              Properties of a track, arc, via, fill, pad, text, region, component or dimension (ids as pick
                              prints, Track(3), Dimension(0)): value, editability and why a field is read-only; set edits
                              free copper (Net, Layer, Width, Start X...) or a dimension (Units=Mils, Precision, Prefix, Suffix,
                              text and line sizes, Layer, From X/Y moves it) under a lease.
      pcb add <PcbDoc> --like <id> [--set KEY=VALUE]... [--unit mil|mm] [--output PATH] [--json]
      pcb delete <PcbDoc> --object <id>... [--output PATH] [--json]
      pcb move <PcbDoc> --object <id>... --by DX,DY [--unit mil|mm] [--output PATH] [--json]
      pcb place <PcbDoc> --tool track|arc|via|pad|fill|region|text --at X,Y [--at X,Y]... [--layer <name>] [--width W] [--net <name>] [--text <string>] [--corner 45|45arc|90|90arc] [--layer-at N=<name>]... [--unit mil|mm] [--output PATH] [--json]
                              Structural edits of free tracks, arcs, vias, fills, pads, texts and regions, one transaction each:
                              add appends a free copy of a row with set's overrides and prints its id; delete removes rows; move
                              translates them; place adds a track chain (one track per segment), an arc (centre, radius and
                              start, end), a via or a through pad (Multi-Layer, --layer optional; --width their diameter), a
                              fill (two corners), a region (3 points or more, with its shape twin) or a text (one point, --text
                              its string, default "String", stroke font) from its points on the named layer, its net from the
                              copper under the first point unless --net names one (a text has none), and prints the new ids.
                              A track is a route: --corner joins each pair of points with a 45 or 90 degree corner (default 45;
                              the arc modes round it), --layer-at N=<name> puts the route on that layer from the Nth point on
                              (0-based) with a via there; without --width each run takes its Width rule's preferred width, else
                              the width of the track under the first point, else 6 mil.
                              set, add, delete, move and place (and rules/stackup edits of a PcbDoc) then repour the pours the
                              edit left stale before saving, like the "Repour polygons after modification" setting; --no-repour
                              saves them unpoured ("Needs repour").
      pcb repour <PcbDoc> [--pour <name-or-id>]... [--all] [--output PATH] [--json]
                              Rebuilds solid and hatched pours (the stale ones by default, --pour names or Polygon(n) ids, --all
                              every live pour) and the later pours their new copper reaches, then saves. One line per pour: poured
                              with its pieces, refused (an unknown hatch style, split plane or an unmodelled rule) or cancelled, and its time.
                              Swiftium's rebuild replaces the stored copper however far it is from them.
                              Refused with a reason: component children, pour pieces, locked rows, and deletes on a board
                              with a stored Connections6 (adds work there). --json prints the change set.
      stackup <PcbDoc> [--json]   Physical layer stack from Board6 (read-only): layers top to bottom, total thickness.
      stackup read <file.stackup> [--json] | stackup extract <PcbDoc> <out.stackup> | stackup starter <folder>
      board generate <out.PcbDoc> [--width mm --height mm | --standard rpi-hat|arduino-uno|feather] [--radius mm]
                     [--holes <diameter-mm> --hole-inset mm] [--margin mm] [--stackup <file.stackup>|--starter 2-layer|4-layer|6-layer] [--rules <file.RUL>]...
                     [--fab <fab>-<profile> --layers n [--thickness mm] [--build-up name]] [--no-templates-layer] [--json]
                     (--fab: the profile's build-up, rules and copper-to-edge margin; the Templates layer is Mechanical 7)
                                  Standalone .stackup files: read (layers, impedance profiles, via spans), a board's stack to a
                                  new file, or Swiftium's 2-, 4- and 6-layer starters; never replaces an existing file.
      stackup edit <file.stackup> [--layer-name OLD=NEW]... [--thickness L=0.2mm]... [--dk L=V]... [--df L=V]...
                   [--profile P [--target OHM] [--tolerance PCT] [--layer L] [--enabled on|off]] [--add-layer L[:below][:plane][=NAME]]
                   [--remove-layer L] [--move-layer L=up|down] [--symmetric on|off] [--out <new.stackup>] [--json]
                                  Edit a .stackup in place (or to a new --out file): only the edited values change; an
                                  unknown layer or profile or a refused value writes nothing; the saved values write nothing.
                                  --enabled off removes the profile's lines (or the one on --layer), as the layer stack tool saves it.
      stackup drills <PcbDoc> [--json] | stackup layers <PcbDoc> [--json]
                                  Read-only Layer Stack facts: via types (span kind, hole, pad, saved drill pair, aspect ratio,
                                  plane clearance), saved drill pairs and back-drill data; each row's mirror, tracks and routed
                                  differential pairs, and the stack's symmetry.
      constraints <PcbDoc> [--by-rule] [--filter TEXT] [--overridden-only] [--json]
      rules <PcbDoc|file.RUL> [--json]   Design rules from Rules6 or an Export Rules file (read-only): category counts, then kind, priority, name, scopes, constraints.
      rules export <PcbDoc> --output <new.RUL> [--json] | rules merge <a.RUL> [<b.RUL>...] [--board <PcbDoc>] [--output <new.RUL>] [--json]
                                  Export a board's rules; merge files (first wins) with each rule's status, the classes
                                  their scopes need and with --board the ones that board lacks.
      rules import <PcbDoc> --rules <a.RUL> [--rules <b.RUL>...] [--replace] [--output <copy.PcbDoc>] [--json]
                                  Import merged rules in one transaction (--replace: drop the board's rules but its rooms).
      rules set <PcbDoc> --name N [--key K=V]... [--matrix A-B=V]... [--enable|--disable] [--scope1 E] [--scope2 E] [--rename X] [--comment C]
      rules add <PcbDoc> --from N --name X | rules delete <PcbDoc> --name N | rules priority <PcbDoc> --name N --to P
      rules schema [KIND] [--json] Documented fields per rule kind: control, stored keys, confidence, editable.
                                  Edit Rules6 under a lease (values native text: 12mil, TRUE); every edit command takes
                                  --output PATH (save a new copy, the file unchanged) and --json.
      rules query parse '<expr>' [--json] | rules query keywords [--group G] [--json]   Parse a rule scope; list query keywords.
      rules query eval <PcbDoc> '<expr>'|--rule <name> [--json]   Match status and counts of a scope (a rule: both scopes).
      drc <PcbDoc> [--rule <name>] [--json]   Clearance and Width check (every enabled rule, or one rule alone); other kinds not checked.
      drc waive|unwaive <PcbDoc> --rule <name> --objects <id,id> [--comment C] [--author A] [--output <copy.PcbDoc>] [--json]
                                  Waive an open violation (the objects drc --json prints) or unwaive a waived one, as the app
                                  does; --author defaults to the user's full name.
      stackup set <PcbDoc> --layer L [--name X] [--thickness 0.1mm|4mil] [--material M] [--dk N] [--df N] [--weight 1oz] [--type core|prepreg|dielectric] [--symmetric on|off]
                                  Edit a stack row (Board6 and its XML); --symmetric alone sets the stack's symmetry lock
                                  (on is refused while the stack is not symmetric).
      stackup add-layer <PcbDoc> --after|--before L [--plane] [--name N] | stackup remove-layer <PcbDoc> L
      stackup move-layer <PcbDoc> --layer L --up|--down
                                  Add a signal (or plane) copper layer with the default foil and prepreg, or remove an
                                  inner copper layer with the dielectric below it; refused while anything uses the layer;
                                  move an inner copper layer past the next inner one (the dielectrics stay).
      impedance <PcbDoc> [--json] Per profile solution: Swiftium's closed-form estimate, method, the saved value, each
                                  against the target and tolerance (pass, fail, unknown), and the rules the profile drives.
      impedance set <PcbDoc> --profile P [--target OHM] [--tolerance PCT] [--layer L [--width W] [--gap G]] [--enabled on|off]
                                  --enabled: the profile's lines (or the one on --layer), V9 ENABLED and the stack XML.
      impedance add <PcbDoc|.stackup> --target OHM [--differential --gap G] [--tolerance PCT] --layer L[:TOP:BOTTOM]...
                                  New profile S<ohm>/D<ohm>, one line per --layer (widths solved at the target; L alone: the
                                  nearest copper on each side, an outer layer's inward side; an empty TOP or BOTTOM: none).
      impedance remove <PcbDoc|.stackup> --profile P
                                  Deletes the profile and its lines.
      impedance calc --structure microstrip|embedded|stripline|asymmetric|diff-microstrip|diff-stripline --w W --h H --t T
                     --er ER [--s GAP] [--h2 H2] [--cover C] [--target OHM] [--json]
                                  Lengths in mm unless suffixed (mil, um); --target solves the width.
      bom <BomDoc> [--project <PrjPcb>] [--columns <name,...>] [--select <line,...> [--first]] [--json]
                              Use repeated --column <name> for names containing commas.
      bom <PrjPcb> --csv <new-file> [--variant <name>] [--columns <parameter,...>] [--json]
                              Compiled BOM, grouped by library reference, comment, footprint and fitted state.
                              Fixed columns plus selected part parameters (default: all); UTF-8 quoted CSV.
      bom <BomDoc> [--project <PrjPcb>] [--json]  ActiveBOM lines; designators and quantities need the project's parts.
      bom set <BomDoc> [--currency ISO] [--production-quantity N] [--json]
                              Splices only these existing header values in place. Prices are not converted; other fields are
                              refused (line numbers and notes included: they are renumbered on save).
      outjob <OutJob> [--json]    Output Job groups, media and outputs. Other keys stay raw in JSON.
      outjob generators [--json] Supported native generator types for authoring.
      outjob create <OutJob> --project <PrjPcb> [--name NAME] [--description TEXT] [--variant V] [--json]
      outjob add-output <OutJob> --project <PrjPcb> --type TYPE [--name NAME] [--source RELATIVE_PATH] [--medium N] [--json]
      outjob rename-output <OutJob> --output N --name NAME [--json]
      outjob delete-output <OutJob> --output N [--json]
      outjob move-output <OutJob> --output N --to N [--json]
      outjob add-medium <OutJob> --name NAME [--folder RELATIVE_PATH] [--json]
      outjob set-medium <OutJob> --medium N [--name NAME] [--folder PATH] [--outputs N,N,...] [--json]
      outjob delete-medium <OutJob> --medium N [--json]
      outjob move-medium <OutJob> --medium N --to N [--json]
      outjob move-in-medium <OutJob> --output N --medium N --to RANK [--json]
      outjob set-group <OutJob> [--name NAME] [--description TEXT] [--variant V|--no-variant]
                            [--target-medium N|--no-target-medium] [--project <PrjPcb>] [--json]
      outjob plan <OutJob> --project <PrjPcb> [--json]
      outjob layers <OutJob> --project <PrjPcb> --output <N> [--json]
      outjob run <OutJob> --project <PrjPcb> [--only 1,3] [--variant V] [--output DIR] [--cache FILE] [--json]
      outjob status <OutJob> --project <PrjPcb> --cache FILE [--json]
      outjob set <OutJob> [--enable N…] [--disable N…] [--variant V|--no-variant]
                          [--output-variant N=V] [--source N=PATH] [--settings N=JSON_FILE] [--project <PrjPcb>]
      scene3d <PcbDoc> [--json]   Inspect the 3D layer stack, embedded STEP meshes, fallbacks, timings and camera.
                          [--project <PrjPcb> [--variant <name>]]: the variant's Not Fitted bodies are hidden.
                          --output <png> [--metal] [--explode 0..1] [--hide 'row,row'] [--frames <n>] [--ortho top|bottom] [--orbit x,y] [--zoom f] [--pan x,y]
                          --output <pdf|svg> with --ortho: vector page of --width x --height points (painter's order; no --metal).
      PCB artwork options: --artwork (omits keep-outs and shelved pours, like Gerber) [--exclude-unconnected-mid-layer-pads] [--negative-plane-artwork]
      render-bench <file> [--frames 120] [--backend metal|coreGraphics] [--json]
                              Also accepts --synthetic 100k|1m instead of a file; --width 1440,
                              --height 900, --zoom 1, --center-mm x,y, --opacity 0.75, --mono.
                              Offscreen benchmarks do not prove sustained presentation performance.
      library-inspect <SchLib|PcbLib> [--json]  Stable item/object handles and typed values.
      library-new <new.SchLib|new.PcbLib> [--json]
      library-script <SchLib|PcbLib> --script <JSON> [--output <new file>] [--recovery-dir <private-folder>] [--recover] [--json]
        Bezier place: optional "smooth": true treats points as clicks (start, control, end, further ends); otherwise explicit cubic points.
                              Recovery: snapshot action saves privately; --recover restores before script steps.
                              properties: objects [{kind,slot}], item, fields; one transaction over the set.
                              convert: item, kind "node", slot, record case name; optional grid in ticks.
                              Font components: "Font family", "Font size" (pt), "Font bold"/"Font italic" (Yes/No).
      sample-project <new folder> --template <SchDot>
      sheet-new <new.SchDoc> [--size A4|A3|A2|A1|A0|A|B|C|D|E|Letter|Legal|Tabloid] [--template <SchDot>] [--json]
      sheet-template generate <new.SchDot> [--company <name>] [--logo <png|jpeg|bmp>] [--size A4] [--portrait] [--fields title,project,revision,author,checked,date,status,variant,sheet] [--font system|times] [--replace] [--json]
                              A sheet template with a title block (bottom-right, =Name special strings, the logo embedded in its right column) written without another tool.
      measure <SchDoc|PcbDoc|SchLib|PcbLib> --from <x,y ticks> --to <x,y ticks> [--item NAME] [--part 1] [--display-mode 0] [--unit mil|mm] [--ticks-per-point N] [--json]
      find-similar <SchDoc|PrjPcb|SchLib|PcbLib> --criteria <JSON> [--sheet <path>] [--item <name>] [--probe [--part <reference> …] [--part-mode any|same|different] [--variant <name>]] [--json]
      sheet-script <SchDoc> --script <JSON> [--output <new file>] [--recovery-dir <private-folder>] [--recover] [--json]
        Bezier place: optional "smooth": true treats points as clicks (start, control, end, further ends); otherwise explicit cubic points.
                              Binary SchDoc commands as one lease: place (record, points, text; a sheet symbol with its
                              names and file, a harness connector with its type, a directive with parameters, an entry on
                              slots[0]), place-part (library and symbol, or catalog, schema, table, row, root [, dblib];
                              part, points[0]), add/edit (typed node), move, drag (wires follow; vertex: a wire's corner),
                              convert (one slot in slots, record case name, optional grid in ticks),
                              rotate, mirror, delete (hides owned parameters), remove (permanent; slots as pick prints them),
                              size (size, portrait), sheet-options (options: SchematicSheetOptions; lengths in ticks),
                              template (file; absent removes),
                              parameters (name/value pairs), properties (slots, fields; one transaction over the set),
                              update-from-library (part slots; optional library file searched first; notes: pins moved),
                              undo, redo, discard, save. Wires split,
                              merge and get junctions at the joints each edit touches.
      annotate <PrjPcb|SchDoc> [--reset|--reset-only] [--preview] [--order ORDER] [--sheet PATH] [--save] [--json]
      find <PrjPcb|SchDoc> --text TEXT [--match-case] [--whole-word] [--sheet ABS] [--kinds text,designator,comment,parameter,netLabel,port,powerPort] [--json]
      replace <PrjPcb|SchDoc> --text TEXT --with TEXT [--match-case] [--whole-word] [--sheet ABS] [--kinds KINDS] [--preview|--save] [--json]
      params list|set|add|remove <PrjPcb|SchDoc> [--name NAME] [--value VALUE] [--parts U1,U2] [--sheet ABS] [--preview|--save] [--json]
                              Tools > Annotate: designators ending in ? get the lowest free number of their prefix, parts
                              left to right then top to bottom, sheet after sheet (--reset: every designator). Prints the
                              changes; --save writes each changed sheet in place. --reset-only proposes ?; --preview changes nothing.
                              --sheet limits edits while other project sheets reserve numbers. --order accepts "Up then across",
                              "Down then across", "Across then up", "Across then down" (default).
      preserve <file> --output <path>  Save unchanged, byte-identical (.SchDoc, binary or ASCII .PcbDoc; not libraries).
      rebuild <file> --output <path> [--json]
                              Write a compound file anew (fresh sectors, FAT and directory trees) with the same
                              entries, metadata and stream bytes, verified by rereading; for checks in other tools. Accepts OLE compound files only (binary PcbDoc/SchDoc/libraries, not ASCII PcbDoc).
      move <file> --component <designator> --delta-ticks <x,y> --output <path>
                              Translate a supported component and its children; refuse unsafe dependencies.
      info <file> [--json]    File name, container type (cfb or other), size, SHA-256 and,
                              for cfb, every stream with its size.
      stats <file> [--json]   SchDoc record counts/diagnostics or container facts and, for a binary PcbDoc (loaded to version 1):
                              rows per kind, layers in use with their primitive counts, a
                              problem summary and the load time.
      dump <file> --kind <kind> [--limit <n>] [--json]
                              The rows of one kind of a binary PcbDoc in ID order: ID, layer,
                              net, component, polygon and decoded fields, lengths in mm and mil.
                              Kinds: \(PcbDumpQuery.kinds.joined(separator: ", ")).
      query <file> --layer <layer> --rect <x0,y0,x1,y1> [--json]
                              The primitives of a binary PcbDoc on one layer (V7 id such as
                              0x01000001, or a layer list name) whose bounding box meets the
                              rectangle (corners in mm), from the spatial index, in ID order.
      bench <file> [--profile] [--json] [--history <path>] [--manifest <path>]
      bench --synthetic <100k|1m> [--json] [--history <path>] [--manifest <path>]
                              Measures, first and in a fresh process, gate G1: g1.publish (load
                              steps 1-6 to version 1 published; synthetic: generate the tables
                              and publish), g1.index (then until its spatial index is built) and
                              g1.peakMemory (peak phys_footprint above the footprint before
                              loading, MB). Then, for a file: file.read; pcb.cut: open and cut
                              a compound file into records; pcb.decode: decode the cut records
                              into tables; pcb.link: resolve references; pcb.index: build the
                              spatial index; pcb.load: steps 1-6 from the file, warm. --profile
                              adds profile.container, profile.cut and profile.decode.<stream>
                              (each decoded stream alone, serially). Appends the results to the
                              history (default <resources>/bench/history.jsonl) and fails if a metric is
                              more than 10% worse than the best on this machine. Fails, without
                              recording, when the file does not load or memory sampling fails.
                              --manifest (gate runs, resources/bench/g1-manifest.json): the case must be
                              listed by hash and its rows per kind and problems must match.
      synth --scale <100k|1m> [--seed <n>] [--json]
                              Generates a synthetic board in memory (100k primitives / 2M pour
                              points, or 1M / 20M; 50 layers, each with a board-covering pour
                              and routed tracks) and prints the generation time, rows per kind
                              and, per layer, primitives and pour points. Default seed 1.
    exit codes: 0 success, 1 error or bench regression, 64 usage error
    """

func fail(_ message: String, code: Int32 = 64) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

struct Arguments {
    /// Nil only when the verb does not require a file.
    var path: URL?
    var file: URL { path! }
    var json = false
    var flags: Set<String> = []
    /// Values of the options the verb takes (`--history`, `--kind`, `--limit`).
    var options: [String: String] = [:]
}

func parse(
    _ arguments: ArraySlice<String>, options allowed: Set<String> = [], flags allowedFlags: Set<String> = [],
    fileRequired: Bool = true
) -> Arguments {
    var json = false
    var flags: Set<String> = []
    var options: [String: String] = [:]
    var file: URL?
    var rest = arguments
    while let argument = rest.popFirst() {
        switch argument {
        case "--json": json = true
        case _ where allowedFlags.contains(argument): flags.insert(argument)
        case _ where allowed.contains(argument):
            guard let value = rest.popFirst(), options[argument] == nil else { fail(usage) }
            options[argument] = value
        case _ where argument.hasPrefix("-"): fail(usage)
        default:
            guard file == nil else { fail(usage) }
            file = URL(filePath: argument)
        }
    }
    guard file != nil || !fileRequired else { fail(usage) }
    return Arguments(path: file, json: json, flags: flags, options: options)
}

func jsonLine(_ value: some Encodable) throws -> String {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return String(decoding: try encoder.encode(value), as: UTF8.self)
}

/// Container-level facts; the importer adds parsed facts later.
struct Info: Codable {
    var file: String
    var type: ContainerKind
    var bytes: Int
    var sha256: String
    /// Every stream of a cfb file, in directory order; absent for other files.
    var streams: [StreamInfo]?
}

struct StreamInfo: Codable {
    var path: String
    var size: Int
    /// Why the stream cannot be read in full, if it cannot.
    var problem: String?
}

struct Stats: Codable {
    var file: String
    var type: ContainerKind
    var bytes: Int
    /// Rows per kind; empty for files that are not compound files.
    var counts: [String: Int]
    /// Load pipeline steps 1-6 from the file; absent for files that are not compound files.
    var loadMilliseconds: Double?
    var layers: [PcbStats.LayerUse]?
    var streams: PcbStats.Streams?
    var problems: PcbStats.Problems?
}

func info(_ arguments: ArraySlice<String>) throws {
    let arguments = parse(arguments)
    let data = try Data(contentsOf: arguments.file, options: .alwaysMapped)
    let type = ContainerKind(identifying: data.prefix(8))
    let streams = type == .cfb
        ? try CompoundFile(data: data).streams.map { StreamInfo(path: $0.path, size: $0.size, problem: $0.problem.map { "\($0)" }) }
        : nil
    let info = Info(
        file: arguments.file.lastPathComponent, type: type, bytes: data.count,
        sha256: BenchHistory.sha256(of: data), streams: streams)
    if arguments.json { return print(try jsonLine(info)) }
    print("\(info.file) \(info.type) \(info.bytes) bytes sha256 \(info.sha256)")
    for stream in streams ?? [] {
        print("  \(stream.path) \(stream.size)" + (stream.problem.map { " problem: \($0)" } ?? ""))
    }
}

/// Loads a binary PcbDoc through the pipeline and returns its session and the load time.
func load(_ url: URL) async throws -> (DocumentSession<PcbDocument>, Duration) {
    let start = ContinuousClock.now
    let session = try await PcbDocument.load(url: url)
    return (session, ContinuousClock.now - start)
}

func stats(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: libraryOptions)
    if ["pcblib","schlib","intlib"].contains(arguments.file.pathExtension.lowercased()) { return try await libraryListing(arguments) }
    if arguments.file.pathExtension.lowercased() == "prjpcb" { return try await projectResolution(arguments) }
    let data = try Data(contentsOf: arguments.file, options: .mappedIfSafe)
    let type = ContainerKind(identifying: data.prefix(8))
    if arguments.file.pathExtension.lowercased() == "schdoc" {
        let start = ContinuousClock.now
        let document = try SchematicDocument(data:data)
        let result = SchematicStatsQuery().run(on:document)
        if arguments.json { return print(try jsonLine(result)) }
        print("schematic \(document.schematic.nodes.count) records, \((ContinuousClock.now-start) / .milliseconds(1)) ms")
        for (kind,count) in result.counts.sorted(by:{$0.key<$1.key}) { print("\(kind) \(count)") }
        for problem in document.problems { print("\(problem.stream):\(problem.offset) \(problem.message)") }
        return
    }
    if arguments.file.pathExtension.lowercased() == "pcbdoc", type != .cfb {
        let document = try AsciiPcbDocument(data: data)
        print(try jsonLine(AsciiStats(file: arguments.file.lastPathComponent, counts: document.counts, sourceRecords: document.recordCounts, problems: document.problems.map(\.description))))
        return
    }
    var stats = Stats(file: arguments.file.lastPathComponent, type: type, bytes: data.count, counts: [:])
    if type == .cfb {
        let (session, elapsed) = try await load(arguments.file)
        let pcb = try await session.run(PcbStatsQuery())
        stats.counts = pcb.counts
        stats.loadMilliseconds = elapsed / .milliseconds(1)
        stats.layers = pcb.layers
        stats.streams = pcb.streams
        stats.problems = pcb.problems
    }
    if arguments.json { return print(try jsonLine(stats)) }
    print("\(stats.file) \(stats.type) \(stats.bytes) bytes" + (stats.loadMilliseconds.map { ", loaded in \($0) ms" } ?? ""))
    for (kind, count) in stats.counts.sorted(by: { $0.key < $1.key }) { print("\(kind) \(count)") }
    if let layers = stats.layers {
        print("layers in use \(layers.count)")
        for layer in layers { print("  \(layer.id) \(layer.name.isEmpty ? "-" : layer.name) \(layer.primitives)") }
    }
    if let streams = stats.streams {
        print("streams cut \(streams.cut) (\(streams.records) records), cut up to a problem \(streams.partial.count)"
            + streams.partial.map { " \($0)" }.joined() + ", opaque (kept as bytes) \(streams.opaque)")
    }
    if let problems = stats.problems {
        print("problems \(problems.total)")
        for (kind, count) in problems.byKind.sorted(by: { $0.key < $1.key }) { print("  \(kind) \(count)") }
        for problem in problems.first { print("  \(problem)") }
    }
}

func dump(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--kind", "--limit"])
    if arguments.file.pathExtension.lowercased() == "schdoc" {
        let document = try SchematicDocument(contentsOf:arguments.file)
        guard arguments.options["--kind"] == "nodes" else { fail(usage) }
        let limit = Int(arguments.options["--limit"] ?? "20") ?? -1
        guard limit >= 0 else { fail(usage) }
        let records = SchematicDumpQuery(limit:limit).run(on:document)
        print(try jsonLine(records)); return
    }
    guard let kind = arguments.options["--kind"], PcbDumpQuery.kinds.contains(kind) else { fail(usage) }
    var limit: Int?
    if let text = arguments.options["--limit"] {
        guard let n = Int(text), n >= 0 else { fail(usage) }
        limit = n
    }
    let data = try Data(contentsOf: arguments.file)
    var dump: PcbDump
    var problems: [String] = []
    if ContainerKind(identifying: data.prefix(8)) != .cfb {
        let document = try AsciiPcbDocument(data: data)
        dump = try PcbDumpQuery(kind: kind, limit: limit).run(onBoard: document.board); problems = document.problems.map(\.description)
    } else { let (session, _) = try await load(arguments.file); dump = try await session.run(PcbDumpQuery(kind: kind, limit: limit)) }
    if !problems.isEmpty { dump.problems = problems }
    if arguments.json { return print(try jsonLine(dump)) }
    print("\(dump.kind) \(dump.total)" + (dump.objects.count < dump.total ? ", first \(dump.objects.count)" : ""))
    for case .object(let object) in dump.objects {
        print(object.fields.map { $0.name == "id" ? $0.value.text : "\($0.name)=\($0.value.text)" }.joined(separator: " "))
    }
    // Diagnostics go to stderr so the rows on stdout keep their shape.
    for problem in dump.problems ?? [] { FileHandle.standardError.write(Data("problem: \(problem)\n".utf8)) }
}

struct QueryResult: Codable {
    /// V7 layer id, `0x01000001`, and its layer list name (empty when not listed).
    var layer: String
    var name: String
    /// The rectangle in ticks.
    var rect: BoundingBox
    var count: Int
    /// IDs, `Track(5)`.
    var objects: [String]
}

func query(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--layer", "--rect"])
    guard let layerText = arguments.options["--layer"], let rectText = arguments.options["--rect"] else { fail(usage) }
    // Exactly four corners in mm, each a number within the Int64 tick range; anything else
    // (a fifth field, NaN, a corner past the range) is a usage error.
    let fields = rectText.split(separator: ",", omittingEmptySubsequences: false)
    let ticks = fields.compactMap { Double($0) }.compactMap { Int64(exactly: ($0 * 1e8 / 254).rounded()) }
    guard fields.count == 4, ticks.count == 4 else { fail(usage) }
    let rect = BoundingBox(
        minX: min(ticks[0], ticks[2]), minY: min(ticks[1], ticks[3]), maxX: max(ticks[0], ticks[2]),
        maxY: max(ticks[1], ticks[3]))

    let (session, _) = try await load(arguments.file)
    let board = await session.current.document.board
    let listed = board.layers.ids.map { board.layers[$0]! }
    let layer: PcbLayer
    if layerText.lowercased().hasPrefix("0x"), let raw = UInt32(layerText.dropFirst(2), radix: 16) {
        layer = PcbLayer(raw)
    } else if let row = listed.first(where: { $0.name.caseInsensitiveCompare(layerText) == .orderedSame }) {
        layer = row.layer
    } else {
        fail("swiftium: no layer \(layerText) in \(arguments.file.lastPathComponent)", code: 1)
    }
    let found = try await session.run(derived: LayerRectQuery(layer: layer, rect: rect))
    let hex = String(layer.rawValue, radix: 16, uppercase: true)
    let result = QueryResult(
        layer: "0x" + String(repeating: "0", count: max(0, 8 - hex.count)) + hex,
        name: listed.first { $0.layer == layer }?.name ?? "", rect: rect, count: found.count, objects: found.map(\.description))
    if arguments.json { return print(try jsonLine(result)) }
    print("\(result.count) on \(result.layer) \(result.name.isEmpty ? "-" : result.name) in \(rectText) mm")
    for object in result.objects { print(object) }
}

func nets(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments)
    // A lone sheet compiles as a one-file project.
    let project = arguments.file.pathExtension.lowercased() == "prjpcb"
        ? try await ProjectSession.open(arguments.file) : try await ProjectSession.open(document: arguments.file)
    var result = try await project.compiled().netList
    for i in result.power.indices { result.power[i].key = stableKey(result.power[i].key) }
    for i in result.named.indices { result.named[i].key = stableKey(result.named[i].key) }
    if arguments.json { return print(try jsonLine(result)) }
    for (title, names) in [("Buses", result.buses), ("Harnesses", result.harnesses), ("Power ports", result.power.map(\.name)), ("Named nets", result.named.map(\.name))] {
        print("\(title) \(names.count)")
        for name in names { print("  \(name)") }
    }
}

/// A net key as the CLI prints it: the process-local document ID dropped from its identity (`|7.41|` -> `|41|`), so output is
/// the same on every run; the instance path, sheet, slot and member still tell nets apart. Live sessions keep the full key.
func stableKey(_ key: String) -> String {
    guard let separator = key.firstIndex(of: "\u{1F}") else { return key }
    var parts = key[key.index(after: separator)...].split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false).map(String.init)
    if parts.count >= 3, let dot = parts[2].firstIndex(of: ".") { parts[2] = String(parts[2][parts[2].index(after: dot)...]) }
    return key[...separator] + parts.joined(separator: "|")
}

struct CompileTimings: Codable {
    var openMS: Double, firstCompileMS: Double
    var first: CompiledProject.Timing
    /// Medians of five runs: every sheet changed, one sheet changed, nothing changed.
    var fullRecompile, oneSheetRecompile, unchanged: CompiledProject.Timing?
}

func compile(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--variant", "--netlist", "--library-settings"], flags: ["--time", "--check", "--erc"])
    // Access (a security-scoped bookmark) to the installed libraries lasts for the whole compile.
    var started: [URL] = []
    defer { for url in started { url.stopAccessingSecurityScopedResource() } }
    if let path = arguments.options["--library-settings"] {
        guard FileManager.default.fileExists(atPath: path) else { throw CommandError.invalidArgument("--library-settings: no such file: \(path)") }
        let registry = try LibraryRegistry(url: URL(filePath: path))
        var urls: [URL] = [], unavailable: [String] = []
        for entry in await registry.libraries(enabledOnly: true) where entry.kind == .pcblib {
            if let url = try? await registry.resolveLocations(entry.id).urls[.source] { urls.append(url) }
            else { unavailable.append(entry.locations[.source] ?? entry.id.uuidString) }
        }
        started = urls.filter { $0.startAccessingSecurityScopedResource() }
        await DocumentStore.shared.setInstalledPcbLibraries(urls, unavailable: unavailable)
    }
    var start = ContinuousClock.now
    let project = try await ProjectSession.open(arguments.file)
    let openMS = CompiledProject.ms(since: start)
    start = ContinuousClock.now
    let variant = arguments.options["--variant"]
    let result = try await project.compiled(variant: variant)
    if arguments.flags.contains("--erc") {
        // One line per ERC violation, as the app's Problems list: severity, message, sheet.
        for v in result.violations { print("\(v.severity)\t\(v.message)\t\(result.instances[v.instance].sheet)") }
        return
    }
    var timings = CompileTimings(openMS: openMS, firstCompileMS: CompiledProject.ms(since: start), first: result.timing)
    if arguments.flags.contains("--time") {
        func median(_ touch: [String]) async throws -> CompiledProject.Timing {
            var runs: [CompiledProject.Timing] = []
            for _ in 0..<5 {
                for path in touch {
                    // An unchanged copy as a new version (not an edit, so also on ASCII sheets): the cheapest "this sheet changed".
                    _ = try await project.schematic(at: path).refresh { $0 }
                }
                runs.append(try await project.compiled(variant: variant).timing)
            }
            return runs.sorted { $0.totalMS < $1.totalMS }[2]
        }
        let sheets = project.sheets.map(\.path)
        timings.fullRecompile = try await median(sheets)
        // The sheet with the most pins: the worst single-sheet change.
        var pins: [String: Int] = [:]
        for net in result.nets { for m in net.members { pins[result.instances[result.components[m.component].instance].sheet, default: 0] += 1 } }
        let busiest = pins.max { $0.value < $1.value }?.key
        timings.oneSheetRecompile = try await median(sheets.filter { URL(filePath: $0).lastPathComponent == busiest })
        timings.unchanged = try await median([])
    }
    if arguments.flags.contains("--check") {
        struct Checks: Codable { var pcb, netlist: NetlistCheck? }
        var checks = Checks(pcb: result.check)
        if let path = arguments.options["--netlist"] {
            guard let text = try? String(contentsOfFile: path, encoding: .isoLatin1) else { fail("cannot read \(path)") }
            checks.netlist = NetlistCheck(schematic: NetlistCheck.schematic(result), other: NetlistCheck.wireList(text))
        }
        if arguments.json { return print(try jsonLine(checks)) }
        print("\(arguments.file.lastPathComponent): \(result.components.count) components, \(result.nets.count) nets, variant \(result.variant ?? "Base")")
        if checks.pcb == nil { print("No PCB to check against") }
        for (title, check) in [("PCB " + (project.mainPCB?.lastPathComponent ?? ""), checks.pcb), ("Netlist " + (arguments.options["--netlist"].map { URL(filePath: $0).lastPathComponent } ?? ""), checks.netlist)] {
            if let check { printCheck(title, check) }
        }
        return
    }
    if arguments.json {
        struct Output: Encodable { var project: CompiledProject; var timings: CompileTimings }
        return print(try jsonLine(Output(project: result, timings: timings)))
    }
    func mil(_ p: SchematicPoint) -> String { "\(Double(p.x) / 10_000),\(Double(p.y) / 10_000) mil" }
    let automatic = result.nets.count { $0.nameSource == "automatic" }
    print("\(arguments.file.lastPathComponent): scope \(result.options.scope.rawValue) -> \(result.effectiveScope.rawValue), variant \(result.variant ?? "Base")")
    print("\(project.sheets.count) sheets, \(result.instances.count) sheet instances, \(result.components.count) components, \(result.nets.count) nets (\(automatic) automatic names)")
    for net in result.nets {
        print("\(net.name) [\(net.nameSource)] \(net.members.count) pins" + (net.pcbNets.isEmpty ? "" : "  PCB: " + net.pcbNets.joined(separator: ", ")))
        if !net.members.isEmpty { print("  pins: " + net.members.map(\.key).joined(separator: " ")) }
        for namer in net.namers { print("  \(namer.kind.rawValue) \(namer.name) (\(namer.sheet) @ \(mil(namer.location)))" + (namer.names ? "" : " joins only")) }
    }
    for i in result.instances.indices where result.instances[i].channel != nil || result.instances[i].depth > 1 {
        let inst = result.instances[i]
        print("instance \(i): \(inst.sheet) via \(inst.symbol ?? "-") path \(inst.path.isEmpty ? "-" : inst.path) channel \(inst.channel.map(String.init) ?? "-")")
    }
    if let pcb = result.pcb, let c = result.check {
        print("PCB \(project.mainPCB?.lastPathComponent ?? ""): \(pcb.nets.count) nets, \(pcb.components.count) components")
        print("Partitions: \(c.matched) nets equal a PCB net (\(c.otherNets) PCB nets, \(c.singlePinNets.count) single-pin nets), \(c.sameName) same name, "
              + "\(c.caseOnlyNames.count) case only, \(c.nameMismatches.count) other names, \(c.differences.count) differences (--check lists them)")
    }
    for issue in result.issues { print("issue: " + issue) }
    for v in result.violations { print("erc \(v.severity.rawValue): \(v.message) (\(result.instances[v.instance].sheet))") }
    func line(_ name: String, _ t: CompiledProject.Timing?) {
        guard let t else { return }
        print(String(format: "%@: total %.1f ms (connectivity %.1f ms for %d sheets, %d cached; merge %.1f ms; PCB %.1f ms)",
                     name, t.totalMS, t.connectivityMS, t.rebuiltSheets, t.cachedSheets, t.mergeMS, t.pcbMS))
    }
    print(String(format: "Timing: open %.1f ms; first compile %.1f ms wall (parsing and PCB load included)", timings.openMS, timings.firstCompileMS))
    line("first compile", timings.first)
    line("full recompile, median of 5", timings.fullRecompile)
    line("one-sheet recompile, median of 5", timings.oneSheetRecompile)
    line("unchanged, median of 5", timings.unchanged)
}

/// `netlist`: the compiled project as an Altium Wire List `.NET` (Latin-1, as Altium writes it) or its JSON, to stdout or `--output`.
func netlist(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments, options: ["--variant", "--format", "--output"])
    let format = arguments.options["--format"] ?? (arguments.json ? "json" : "wirelist")
    guard ["wirelist", "json"].contains(format) else { fail("netlist: --format wirelist|json") }
    let project = try await ProjectSession.open(arguments.file)
    let data: Data
    do { data = try await project.netlistOutput(variant: arguments.options["--variant"], format: format == "json" ? .json : .wirelist); await project.close() }
    catch { await project.close(); throw error }
    if let output = arguments.options["--output"] {
        let destination = URL(filePath: output)
        try project.validateOutputDestination(destination)
        try SafeWrite.write(data, to: destination)
    } else { FileHandle.standardOutput.write(data) }
}

func printCheck(_ title: String, _ c: NetlistCheck) {
    func list(_ items: [String]) -> String { items.count > 12 ? items.prefix(12).joined(separator: " ") + " ... (\(items.count))" : items.joined(separator: " ") }
    let kinds = Dictionary(grouping: c.differences, by: \.kind).mapValues(\.count).sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }
    print("== \(title)")
    let compared = c.schematicNets - c.singlePinNets.count
    print(String(format: "Partitions: %d of %d schematic nets (single-pin nets excluded) equal one other net (%.1f%%), %d other nets; %@",
                 c.matched, compared, compared == 0 ? 100 : 100 * Double(c.matched) / Double(compared), c.otherNets,
                 c.partitionsMatch ? "partitions match" : "differences: " + kinds.joined(separator: ", ")))
    print("Names: \(c.sameName) of \(c.matched) matched nets have the same name, \(c.caseOnlyNames.count) differ in case only, \(c.nameMismatches.count) differ")
    print("Single-pin schematic nets without an other net: \(c.singlePinNets.count)")
    print("Components only on the schematic \(c.schematicOnlyComponents.count): \(list(c.schematicOnlyComponents))")
    print("Components only on the other side \(c.otherOnlyComponents.count): \(list(c.otherOnlyComponents))")
    for m in c.nameMismatches { print("  name \(m.schematic) is \(m.other)") }
    if !c.caseOnlyNames.isEmpty { print("  case only: " + list(c.caseOnlyNames.map { "\($0.schematic)=\($0.other)" })) }
    for d in c.differences {
        func nets(_ refs: [NetlistCheck.NetRef]) -> String { refs.map { "\($0.name) (\($0.pins.count))" }.joined(separator: ", ") }
        var line = "  \(d.kind): schematic [\(nets(d.schematic))] other [\(nets(d.other))]"
        if !d.schematicOnlyPins.isEmpty { line += " pins without other net: " + list(d.schematicOnlyPins) }
        if !d.otherOnlyPins.isEmpty { line += " pins without schematic net: " + list(d.otherOnlyPins) }
        print(line)
    }
}

func hierarchy(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments)
    let tree = try await ProjectSession.open(arguments.file).hierarchy()
    if arguments.json { return print(try jsonLine(tree)) }
    func show(_ nodes: [SchematicSheetNode], depth: Int) {
        for node in nodes {
            print(String(repeating: "  ", count: depth) + node.name + (node.path == nil ? " (missing)" : ""))
            show(node.children, depth: depth + 1)
        }
    }
    show(tree, depth: 0)
}

func variants(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(arguments)
    let project = try await ProjectSession.open(arguments.file)
    let matrix = VariantMatrix(variants: project.projectVariants, compiled: try await project.compiled())
    if arguments.json { return print(try jsonLine(matrix)) }
    print("Base design: \(matrix.components.count) fitted, 0 not fitted")
    for (i, v) in matrix.variants.enumerated() {
        let alternates = matrix.components.count { $0.fitting.indices.contains(i) && $0.fitting[i] == .alternate }
        print("\(v.name): \(v.fitted) fitted, \(v.notFitted) not fitted, \(alternates) alternate parts, \(v.unmatched) unmatched NF IDs, \(v.variations) variations, "
              + "\(v.parameterVariations) parameter variations")
        for issue in v.issues { print("  \(issue)") }
    }
    print((["Designator", "Comment", "Footprint", "Sheet", "Base"] + matrix.variants.map(\.name)).joined(separator: "\t"))
    for c in matrix.components {
        let cells = c.fitting.indices.map { v in
            c.fitting[v].label + (c.alternates?[v].flatMap { $0 }.map { " " + $0 } ?? "")
                + ((c.parameterVariations?[v].count).map { $0 > 0 ? " (\($0) parameters)" : "" } ?? "")
        }
        print(([c.designator, c.comment, c.footprint, c.sheet, "Fitted"] + cells).joined(separator: "\t"))
    }
}

struct TextRow: Codable {
    var id: UInt32
    var record: String
    var raw: String
    /// Nil when unresolved.
    var resolved: String?
}

/// Every text object of a sheet (record text, and text frame/note text), raw and as `TextResolver` shows it with the
/// project's parameters and the variant (a lone sheet: built-ins only).
func text(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--project", "--variant"])
    let project: ProjectSession
    if let path = a.options["--project"] { project = try await ProjectSession.open(URL(filePath: path)) }
    else { project = try await ProjectSession.open(document: a.file) }
    if a.file.pathExtension.lowercased() == "pcbdoc" {
        guard a.options["--variant"] == nil else { throw CommandError.invalidArgument("PCB text uses the board's base parameters; --variant is unsupported") }
        let picker = try await project.pcbPicker(at: a.file.path).value, context = project.pcbTextContext(at: a.file.path)
        let rows = picker.board.texts.ids.compactMap { id -> TextRow? in
            guard let text = picker.board.texts[id] else { return nil }
            return TextRow(id: id.slot, record: "text", raw: text.text,
                resolved: context.resolver.resolve(text, in: picker.board, boardName: context.boardName))
        }
        struct Output: Codable { var board: String; var texts: [TextRow]; var specialStrings: Int; var unresolved: Int }
        let result = Output(board: a.file.lastPathComponent, texts: rows, specialStrings: rows.count { $0.raw.first == "." || $0.raw.first == "=" }, unresolved: rows.count { $0.resolved == nil })
        if a.json { print(try jsonLine(result)) }
        else { for row in rows { print([String(row.id), row.raw, row.resolved ?? "(unresolved)"].joined(separator: "\t")) } }
        return
    }
    let context = try await project.schematicContext(variant: a.options["--variant"], sheet: a.file.path)
    let resolver = context.text
    let sheet = try await project.schematic(at: a.file.path).current.document.schematic, objects = SchematicObjects(sheet)
    let rows: [TextRow] = sheet.nodes.ids.compactMap { id in
        guard let node = sheet.nodes[id] else { return nil }
        let raw: String
        if case let .text(value) = node.content { raw = value }
        else if node.record == .textFrame || node.record == .note, let value = node.properties["TEXT"] { raw = value }
        else { return nil }
        return TextRow(id: id.slot, record: node.record.map { "\($0)" } ?? "record\(node.recordKind)", raw: raw,
                       resolved: resolver.resolve(node, in: objects, document: a.file.lastPathComponent, variant: context.variant))
    }
    let special = rows.count { $0.raw.first == "=" }, unresolved = rows.count { $0.resolved == nil }
    struct Output: Codable { var sheet: String; var variant: String?; var texts: [TextRow]; var specialStrings: Int; var unresolved: Int }
    if a.json {
        return print(try jsonLine(Output(sheet: a.file.lastPathComponent, variant: a.options["--variant"], texts: rows, specialStrings: special, unresolved: unresolved)))
    }
    print("\(a.file.lastPathComponent), variant \(a.options["--variant"] ?? "Base"): \(rows.count) text objects, \(special) special strings, \(unresolved) unresolved")
    for row in rows { print([String(row.id), row.record, row.raw, row.resolved ?? "(unresolved)"].joined(separator: "\t")) }
}

func rules(_ arguments: ArraySlice<String>) async throws {
    if let first = arguments.first, ["set", "add", "delete", "priority"].contains(first) { return try await ruleEdit(arguments) }
    switch arguments.first {
    case "export": return try await ruleExport(arguments.dropFirst())
    case "merge": return try await ruleMerge(arguments.dropFirst())
    case "import": return try await ruleImport(arguments.dropFirst())
    default: break
    }
    if arguments.first == "schema" { return try printRuleSchema(arguments.dropFirst()) }
    if arguments.first == "query" { return try await ruleQuery(arguments.dropFirst()) }
    let arguments = parse(arguments)
    if arguments.file.pathExtension.lowercased() == "rul" { return try printRuleFile(arguments.file, json: arguments.json) }
    try printRules(try await binaryBoard(arguments.file), json: arguments.json)
}

func bom(_ arguments: ArraySlice<String>) async throws {
    if arguments.first == "set" { return try await bomSet(arguments.dropFirst()) }
    var rest = arguments, remaining: [String] = [], selectedColumns: [String] = []
    while let argument = rest.popFirst() {
        if argument == "--column" {
            guard let name = rest.popFirst(), !name.isEmpty, !name.hasPrefix("--") else {
                throw CommandError.invalidArgument("--column requires a column name")
            }
            selectedColumns.append(name)
        } else { remaining.append(argument) }
    }
    let arguments = parse(remaining[...], options: ["--project", "--csv", "--variant", "--columns", "--select"], flags: ["--first"])
    guard selectedColumns.isEmpty || arguments.options["--columns"] == nil else {
        throw CommandError.invalidArgument("Use --column or --columns, not both")
    }
    guard !arguments.flags.contains("--first") || arguments.options["--select"] != nil else {
        throw CommandError.invalidArgument("--first requires --select")
    }
    if arguments.file.pathExtension.lowercased() == "prjpcb" {
        guard arguments.options["--select"] == nil else { throw CommandError.invalidArgument("--select requires a BomDoc") }
        guard let output = arguments.options["--csv"], arguments.options["--project"] == nil else {
            throw CommandError.invalidArgument("bom <PrjPcb> --csv <new-file> [--variant <name>] [--columns <parameter,...>]")
        }
        let project = try await ProjectSession.open(arguments.file)
        do {
            let table = try await project.billOfMaterials(variant: arguments.options["--variant"])
            let columns = selectedColumns.isEmpty ? arguments.options["--columns"].map { $0.isEmpty ? [] : $0.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) } } : selectedColumns
            try SafeWrite.write(table.csv(columns: columns), to: URL(filePath: output), replacing: false)
            if arguments.json { print(try jsonLine(table)) } else { print("Exported \(table.lines.count) BOM groups to \(output)") }
            await project.close()
        } catch { await project.close(); throw error }
        return
    }
    guard arguments.options["--csv"] == nil, arguments.options["--variant"] == nil else {
        throw CommandError.invalidArgument("CSV and variants require a PrjPcb")
    }
    let table: BomTable
    var parts: VariantMatrix?
    var compiled: CompiledProject?
    if let path = arguments.options["--project"] {
        let project = try await ProjectSession.open(URL(filePath: path))
        do {
            let snapshot = try await project.compiled()
            compiled = snapshot; parts = VariantMatrix(variants: project.projectVariants, compiled: snapshot)
            await project.close()
        } catch { await project.close(); throw error }
    }
    table = BomTable(bom: try ActiveBom(contentsOf: arguments.file), parts: parts)
    if let selected = arguments.options["--select"] {
        guard let compiled else { throw CommandError.invalidArgument("BOM design selection requires --project") }
        let numbers = selected.split(separator: ",").compactMap { Int($0) }
        guard !numbers.isEmpty, numbers.count == selected.split(separator: ",").count,
              numbers.allSatisfy({ number in table.lines.contains { $0.number == number } }) else {
            throw CommandError.invalidArgument("Unknown BOM line number")
        }
        let ids = Set(table.lines.filter { numbers.contains($0.number) }.map(\.id))
        return print(try jsonLine(table.designSelection(ids, in: compiled, firstOnly: arguments.flags.contains("--first"))))
    }
    if !selectedColumns.isEmpty || arguments.options["--columns"] != nil {
        let names = selectedColumns.isEmpty ? (arguments.options["--columns"] ?? "").split(separator: ",").map(String.init) : selectedColumns
        let columns = try names.map { name in
            guard let column = table.columns.first(where: { $0.id.caseInsensitiveCompare(name) == .orderedSame }) else {
                throw CommandError.invalidArgument("Unknown BOM column: \(name)")
            }
            return column
        }
        guard Set(columns.map(\.id)).count == columns.count else { throw CommandError.invalidArgument("Duplicate BOM column") }
        if arguments.json {
            struct Output: Encodable { var columns: [BomTable.Column]; var rows: [[String: String]] }
            return print(try jsonLine(Output(columns: columns, rows: table.lines.map { line in
                Dictionary(uniqueKeysWithValues: columns.map { ($0.id, line.cells[$0.id] ?? "") })
            })))
        }
        print(columns.map(\.title).joined(separator: "\t"))
        for line in table.lines { print(columns.map { line.cells[$0.id] ?? "" }.joined(separator: "\t")) }
        return
    }
    let bom = table.bom
    if arguments.json { return print(try jsonLine(table)) }
    if table.hasProjectContext { print("\(table.lines.count) lines, total quantity \(table.totalQuantity), \(table.unmatched.count) placed parts without a catalog key") }
    else { print("\(table.lines.count) stored lines; open with --project for designators and quantities") }
    print((["#"] + (table.hasProjectContext ? ["Designators", "Qty"] : []) + table.variants.map { "Qty \($0)" } + ["Comment", "Footprint", "Manufacturer", "MPN", "Supplier", "SPN", "Status"]).joined(separator: "\t"))
    for line in table.lines {
        print(([String(line.number)] + (table.hasProjectContext ? [line.designators.joined(separator: ","), String(line.quantity)] : []) + table.variants.indices.map { line.quantity(inVariant: $0).map(String.init) ?? "—" }
               + [line.comment, line.footprint, line.manufacturer, line.partNumber, line.supplier, line.supplierPartNumber, line.status]).joined(separator: "\t"))
    }
    for issue in bom.issues { print(issue) }
}

func stackup(_ arguments: ArraySlice<String>) async throws {
    if let first = arguments.first, ["set", "add-layer", "remove-layer", "move-layer"].contains(first) { return try await stackupEdit(arguments) }
    if let first = arguments.first, ["extract", "starter"].contains(first) { return try await stackupFile(arguments) }
    if arguments.first == "edit" { return try await stackupFileEdit(arguments.dropFirst()) }
    if let first = arguments.first, ["drills", "layers"].contains(first) { return try await stackupFacts(arguments) }
    let reading = arguments.first == "read", arguments = parse(reading ? arguments.dropFirst() : arguments)
    let file = reading ? try StackupFile.read(arguments.file) : nil, spans = file?.text.spans ?? []
    let stack = if let file { file.stack } else { try await binaryBoard(arguments.file).layerStack }
    struct Output: Encodable { var stack: PcbLayerStack; var spans: [StackupText.Span] }
    if arguments.json { return print(reading ? try jsonLine(Output(stack: stack, spans: spans)) : try jsonLine(stack)) }
    func mil(_ ticks: Int64?) -> String { ticks.map { String(format: "%.4f mil (%.4f mm)", Double($0) / 1e4, Double($0) * 2.54e-6) } ?? "-" }
    print("\(stack.copperLayerCount) copper layers, \(stack.layers.count) stack rows, total \(mil(stack.totalThicknessTicks)), source \(stack.source ?? "none")")
    for (n, layer) in stack.layers.enumerated() {
        print([String(n + 1), layer.name, layer.kind.rawValue, layer.material ?? "-", mil(layer.thicknessTicks),
               layer.dielectricConstant.map { String($0) } ?? "-"].joined(separator: "\t"))
    }
    for pair in stack.drillPairs { print("drill pair \(pair)") }
    for span in spans { print("via span \(span.name ?? "-")\t\(span.kind)\t\(span.first ?? "-") - \(span.last ?? "-")") }
    printImpedanceProfiles(stack)
    for issue in stack.issues { print(issue) }
}

/// The board of a binary PcbDoc, with its layer stack and rules (`Board.layerStack`, `Board.rules`).
func binaryBoard(_ url: URL) async throws -> Board { try await PcbDocument(contentsOf: url).board }

func gitCommit() -> String {
    #if !os(macOS)
    return "unknown"  // The package scheme also builds this CLI for iOS, which has no Process.
    #else
    let git = Process()
    let pipe = Pipe()
    git.executableURL = URL(filePath: "/usr/bin/git")
    git.arguments = ["describe", "--always", "--dirty", "--abbrev=40"]
    git.standardOutput = pipe
    git.standardError = FileHandle.nullDevice
    guard (try? git.run()) != nil else { return "unknown" }
    let output = pipe.fileHandleForReading.readDataToEndOfFile()
    git.waitUntilExit()
    guard git.terminationStatus == 0 else { return "unknown" }
    return String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    #endif
}

func milliseconds(_ duration: Duration) -> Double { duration / .milliseconds(1) }

/// The gate view of a session that has just published version 1: its publication instant,
/// a wait for its spatial index and, after the timing, `facts` of its document.
func gateLoad<D: Sendable>(_ session: DocumentSession<D>, facts: @escaping (D) -> GateFacts) async -> GateLoad {
    GateLoad(
        published: await session.current.published,
        indexed: {
            _ = try await session.run(
                derived: LayerRectQuery(layer: PcbLayer(0), rect: BoundingBox(minX: 0, minY: 0, maxX: 0, maxY: 0)))
        },
        facts: { facts(await session.current.document) })
}

/// Rows a synthetic board was asked for (dev plan 5): live primitives and pour points.
func syntheticCounts(_ board: Board) -> [String: Int] {
    let primitives = board.primitiveTables.reduce(0) { $0 + (0..<$1.table.slotCount).count(where: $1.table.isLive) }
    let pourPoints = board.regions.ids.reduce(0) { n, id in
        n + board.regions[id]!.contours.reduce(0) { $0 + board.contours[$1].count }
    }
    return ["primitives": primitives, "pourPoints": pourPoints]
}

/// The streams `PcbImport` decodes, by storage; `Texts6` also reads `WideStrings6`.
let decodedStorages = [
    "Board6", "Nets6", "Components6", "Polygons6", "Tracks6", "Arcs6", "Vias6", "Fills6", "Pads6", "Regions6",
    "ShapeBasedRegions6", "ComponentBodies6", "Texts6",
]

/// The default bench history: `<resources>/bench/history.jsonl`, the resources root being the parent of `SWIFTIUM_CORPUS` when
/// that folder is named `boards`, else `./resources`.
func defaultBenchHistory() -> String {
    if let corpus = ProcessInfo.processInfo.environment["SWIFTIUM_CORPUS"], URL(filePath: corpus).lastPathComponent == "boards" {
        return URL(filePath: corpus).deletingLastPathComponent().appending(path: "bench/history.jsonl").path
    }
    return "resources/bench/history.jsonl"
}

func bench(_ arguments: ArraySlice<String>) async throws {
    let arguments = parse(
        arguments, options: ["--history", "--synthetic", "--manifest"], flags: ["--profile"], fileRequired: false)
    let history = URL(filePath: arguments.options["--history"] ?? defaultBenchHistory())
    let manifest = try arguments.options["--manifest"].map { try GateManifest.read(URL(filePath: $0)) }
    let profile = arguments.flags.contains("--profile")
    let result: GateRun.Result
    if let scaleName = arguments.options["--synthetic"] {
        guard arguments.path == nil, !profile, let scale = syntheticScales[scaleName] else { fail(usage) }
        let run = GateRun(file: "synthetic-\(scaleName)", manifest: manifest, history: history, commit: gitCommit())
        result = try await run.run {
            let session = DocumentSession(Board.synthetic(scale, seed: 1))
            await session.derive(DerivedKey<SpatialIndex>()) { SpatialIndex($0) }
            // The generator's input stands in for a file hash.
            let key = BenchHistory.sha256(of: Data("Board.synthetic \(scaleName) seed 1".utf8))
            return await gateLoad(session) { GateFacts(counts: syntheticCounts($0), problems: [], sha256: key) }
        } stages: { ([], nil) }
    } else {
        guard arguments.path != nil else { fail(usage) }
        let url = arguments.file
        let run = GateRun(file: url.lastPathComponent, manifest: manifest, history: history, commit: gitCommit())
        result = try await run.run {
            // The case is the bytes the timed load read: the document's retained file.
            await gateLoad(try await PcbDocument.load(url: url)) {
                GateFacts(
                    counts: $0.counts, problems: $0.problems.map { "\($0.path)@\($0.range.lowerBound)" },
                    sha256: BenchHistory.sha256(of: $0.source.container.data))
            }
        } stages: {
            var metrics: [Metric] = []
            var data = Data()
            let elapsed = try ContinuousClock().measure { data = try Data(contentsOf: url) }
            metrics.append(("file.read", milliseconds(elapsed), "ms"))
            try await fileMetrics(data, of: url, profile: profile, into: &metrics)
            return (metrics, BenchHistory.sha256(of: data))
        }
    }
    for record in result.records {
        print(arguments.json ? try BenchHistory.line(record) : "\(record.file) \(record.metric) \(record.value) \(record.unit)")
    }
    if let checked = result.checked, !arguments.json { print(checked) }
    for regression in result.regressions {
        FileHandle.standardError.write(Data(
            "regression: \(regression.record.metric) \(regression.record.value) vs best \(regression.best)\n".utf8))
    }
    if !result.regressions.isEmpty { exit(1) }
}

/// The pipeline steps of a compound file one by one, on the bytes in memory.
func fileMetrics(_ data: Data, of url: URL, profile: Bool, into metrics: inout [Metric], beforeWarmLoad: (@Sendable () async throws -> Void)? = nil) async throws {
    let clock = ContinuousClock()
    // Steps 2-3 (Architecture 6.1).
    var cut: PcbRecordCut?
    let cutTime = try clock.measure { cut = PcbRecordCut(try CompoundFile(data: data)) }
    guard let cut else { return }
    metrics.append(("pcb.cut", milliseconds(cutTime), "ms"))
    // Step 4: decode the cut records into tables.
    var start = clock.now
    let imported = await PcbImport(cut)
    metrics.append(("pcb.decode", milliseconds(clock.now - start), "ms"))
    // Step 5: resolve references.
    start = clock.now
    let linked = PcbDocument(imported)
    metrics.append(("pcb.link", milliseconds(clock.now - start), "ms"))
    // Step 7, the spatial index, as the session builds it after publication.
    start = clock.now
    _ = SpatialIndex(linked.board)
    metrics.append(("pcb.index", milliseconds(clock.now - start), "ms"))
    // Steps 1-6 from the file, as `stats` and `dump` load it.
    try await beforeWarmLoad?()
    start = clock.now
    let warm = try await PcbDocument.load(url: url)
    metrics.append(("pcb.load", milliseconds(clock.now - start), "ms"))
    guard BenchHistory.sha256(of: await warm.current.document.source.container.data) == BenchHistory.sha256(of: data) else {
        throw CommandError.refused(reason: "Benchmark input changed during warm load")
    }

    guard profile else { return }
    var file: CompoundFile?
    metrics.append(("profile.container", milliseconds(clock.measure { file = try? CompoundFile(data: data) }), "ms"))
    metrics.append(("profile.cut", milliseconds(clock.measure { _ = PcbRecordCut(file!) }), "ms"))
    for storage in decodedStorages {
        let prefixes = [storage.lowercased() + "/"] + (storage == "Texts6" ? ["widestrings6/"] : [])
        let streams = cut.streams.filter { stream in prefixes.contains { stream.path.lowercased().hasPrefix($0) } }
        start = clock.now
        _ = await PcbImport(PcbRecordCut(streams: streams, of: cut.container))
        metrics.append(("profile.decode.\(storage)", milliseconds(clock.now - start), "ms"))
    }
}

let syntheticScales = ["100k": SyntheticScale.k100, "1m": .m1]

struct SynthResult: Codable {
    var scale: String
    var seed: UInt64
    var generationMilliseconds: Double
    var counts: [String: Int]
    var primitives: Int
    var pourPoints: Int
    /// Every layer of the board's layer list, in list order.
    var layers: [SynthLayer]
}

struct SynthLayer: Codable {
    /// V7 layer id, `0x01000001`.
    var id: String
    var name: String
    var primitives: Int
    var pourPoints: Int
}

func synth(_ arguments: ArraySlice<String>) throws {
    var (options, json, rest) = ([String: String](), false, arguments)
    while let argument = rest.popFirst() {
        if argument == "--json" { json = true; continue }
        guard ["--scale", "--seed"].contains(argument), options[argument] == nil, let value = rest.popFirst() else { fail(usage) }
        options[argument] = value
    }
    guard let name = options["--scale"], let scale = syntheticScales[name], let seed = UInt64(options["--seed"] ?? "1") else { fail(usage) }

    let start = ContinuousClock.now
    let board = Board.synthetic(scale, seed: seed)
    let elapsed = ContinuousClock.now - start

    var counts = ["nets": board.nets.count, "layers": board.layers.count, "polygons": board.polygons.count,
                  "components": board.components.count]
    var primitives: [PcbLayer: Int] = [:], pourPoints: [PcbLayer: Int] = [:]
    for (kind, table) in board.primitiveTables {
        counts[kind] = (0..<table.slotCount).count(where: table.isLive)
        for s in 0..<table.slotCount where table.isLive(s) { primitives[table.header.layer[s], default: 0] += 1 }
    }
    for id in board.regions.ids {
        let region = board.regions[id]!
        pourPoints[region.header.layer, default: 0] += region.contours.reduce(0) { $0 + board.contours[$1].count }
    }
    let layers = board.layers.ids.map { board.layers[$0]! }.map {
        SynthLayer(
            id: String(format: "0x%08X", $0.layer.rawValue), name: $0.name, primitives: primitives[$0.layer] ?? 0,
            pourPoints: pourPoints[$0.layer] ?? 0)
    }
    let result = SynthResult(
        scale: name, seed: seed, generationMilliseconds: elapsed / .milliseconds(1), counts: counts,
        primitives: primitives.values.reduce(0, +), pourPoints: pourPoints.values.reduce(0, +), layers: layers)
    if json { return print(try jsonLine(result)) }
    print("synthetic \(name) seed \(seed): \(result.primitives) primitives, \(result.pourPoints) pour points, generated in \(result.generationMilliseconds) ms")
    for (kind, count) in counts.sorted(by: { $0.key < $1.key }) { print("\(kind) \(count)") }
    for layer in layers { print("  \(layer.id) \(layer.name) \(layer.primitives) primitives, \(layer.pourPoints) pour points") }
}

struct RebuiltFile: Codable { var output: String; var entries: Int; var streams: Int; var sourceBytes: Int; var bytes: Int }

func rebuild(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--output"])
    guard let output = a.options["--output"] else { fail(usage) }
    let destination = URL(filePath: output)
    guard destination.standardizedFileURL.resolvingSymlinksInPath() != a.file.standardizedFileURL.resolvingSymlinksInPath() else {
        throw CommandError.refused(reason: "rebuild output would overwrite the source")
    }
    let file: CompoundFile
    do { file = try CompoundFile(contentsOf: a.file) }
    catch CFBError.notCFB { throw CommandError.invalidArgument("rebuild accepts OLE compound files only (binary PcbDoc/SchDoc/libraries); \(a.file.lastPathComponent) is not one") }
    let bytes = try file.rebuilt()
    try await saveStaged(bytes, to: destination) { staged in
        guard try CompoundFile(data: staged).hasSameContent(as: file) else { throw StreamPatchError.verificationFailed }
    }
    let result = RebuiltFile(output: output, entries: file.entries.count, streams: file.streams.count, sourceBytes: file.data.count, bytes: bytes.count)
    if a.json { return print(try jsonLine(result)) }
    print("rebuilt \(output): \(result.entries) entries, \(result.streams) streams verified, \(result.sourceBytes) -> \(result.bytes) bytes")
}

struct SavedFile: Codable { var output: String; var component: String?; var deltaXTicks: Int64?; var deltaYTicks: Int64? }

func preserve(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--output"])
    guard let output = a.options["--output"] else { fail(usage) }
    if a.file.pathExtension.lowercased() == "schdoc" {
        let destination = URL(filePath:output)
        guard destination.standardizedFileURL.resolvingSymlinksInPath() != a.file.standardizedFileURL.resolvingSymlinksInPath() else { throw CommandError.refused(reason:"preservation output would overwrite the source design") }
        do { try SafeWrite.write(SchematicDocument(contentsOf:a.file).preservingData(), to:destination) }
        catch SchematicError.invalidHeader, SchematicError.missingSheet, CFBError.notCFB { throw CommandError.invalidArgument("preserve accepts SchDoc and PcbDoc (binary or ASCII) only; \(a.file.lastPathComponent) is not a board or schematic") }
    } else if ContainerKind(identifying: try Data(contentsOf: a.file).prefix(8)) != .cfb {
        let destination = URL(filePath: output)
        guard destination.standardizedFileURL.resolvingSymlinksInPath() != a.file.standardizedFileURL.resolvingSymlinksInPath() else { throw CommandError.refused(reason: "preservation output would overwrite the source design") }
        do { try AsciiPcbDocument(contentsOf: a.file).savePreserving(to: destination) }
        catch AsciiPcbError.notAsciiPcb { throw CommandError.invalidArgument("preserve accepts SchDoc and PcbDoc (binary or ASCII) only; \(a.file.lastPathComponent) is not a board or schematic") }
    } else {
        let document: PcbDocument
        do { document = try await PcbDocument(contentsOf: a.file) }
        catch PcbReadError.notPCB { throw CommandError.invalidArgument("preserve accepts SchDoc and PcbDoc (binary or ASCII) only; \(a.file.lastPathComponent) is not a board or schematic") }
        try await document.savePreserving(to: URL(filePath: output))
    }
    if a.json { print(try jsonLine(SavedFile(output:output))) } else { print("saved \(output)") }
}

func move(_ arguments: ArraySlice<String>) async throws {
    let a = parse(arguments, options: ["--output", "--component", "--delta-ticks"])
    guard let output = a.options["--output"], let name = a.options["--component"],
          let delta = a.options["--delta-ticks"]?.split(separator: ","), delta.count == 2,
          let x = Int64(delta[0]), let y = Int64(delta[1]) else { fail(usage) }
    let (session, _) = try await load(a.file)
    let version = await session.current
    // Physical designator first; else a unique SOURCEDESIGNATOR (G1b recipe `Something`, physically `Designator9`).
    let components = version.document.board.components
    let physical = components.ids.filter { components[$0]!.designator == name }
    let matches = physical.isEmpty ? components.ids.filter { components[$0]!.sourceDesignator == name } : physical
    guard matches.count == 1, let component = matches.first else { throw CommandError.invalidArgument("component designator missing or ambiguous") }
    let lease = try await session.acquireControl(client: "swiftium CLI")
    try await session.apply(Transaction("Move \(name)", base: version.token,
        commands: [MoveComponent(component: component, deltaX: x, deltaY: y)]), as: lease)
    let moved = await session.current.document
    try await moved.savePreserving(to: URL(filePath: output))
    try await session.releaseControl(lease)
    if a.json { print(try jsonLine(SavedFile(output:output,component:name,deltaXTicks:x,deltaYTicks:y))) } else { print("moved \(name), saved \(output)") }
}

struct RenderRun: Codable {
    var input: String
    var machine: String
    var operatingSystem: String
    var sceneMilliseconds: Double
    var objects: Int
    var sceneIssues: [SceneIssue]
    var center: ScenePoint
    var sceneBounds: SceneBounds?
    var visibleBounds: SceneBounds?
    var ticksPerPixel: Double
    var opacity: Double
    var processMemoryMB: Double?
    var processPeakMemoryMB: Double?
    var output: String?
    var benchmark: PCBRenderBenchmark?
}

func rendering(_ arguments: ArraySlice<String>, benchmark: Bool) async throws {
    let a = parse(arguments, options: ["--output","--backend","--width","--height","--layer","--zoom","--center-mm","--pixel-mm","--opacity","--frames","--synthetic","--item","--library","--part","--display-mode","--project","--variant","--copy","--palette","--theme","--side"], flags: ["--mono", "--artwork", "--exclude-unconnected-mid-layer-pads", "--negative-plane-artwork"], fileRequired:false)
    guard (a.path == nil) != (a.options["--synthetic"] == nil),
          let backend = PCBRenderBackend(rawValue:(a.options["--backend"] == "cg" ? "coreGraphics" : a.options["--backend"]) ?? "metal"),
          let width = Int(a.options["--width"] ?? "1440"), let height = Int(a.options["--height"] ?? "900"),
          (1...8192).contains(width), (1...8192).contains(height),
          let zoom = Double(a.options["--zoom"] ?? "1"), zoom.isFinite, zoom > 0,
          let opacity = Double(a.options["--opacity"] ?? "0.75"), opacity.isFinite, (0...1).contains(opacity),
          let frames = Int(a.options["--frames"] ?? "120"), (1...100000).contains(frames),
          let palette = PCBPalette(rawValue: a.options["--palette"] ?? "altium"), let theme = SchematicTheme(rawValue: a.options["--theme"] ?? "altium") else { fail(usage) }
    if !benchmark, a.options["--output"] == nil { fail(usage) }
    let composed = palette == .realistic && !a.flags.contains("--mono")  // monochrome disables the realistic composition
    let inputType = a.path?.pathExtension.lowercased() ?? ""
    let board: Board?
    let schematic: Schematic?
    var libraryFonts: [SchematicFont] = [], importProblems: [String] = [], parameters3D: PCB3DParameters?
    let input: String
    if let name = a.options["--synthetic"] {
        guard let scale = syntheticScales[name] else { fail(usage) }
        board = Board.synthetic(scale); schematic = nil
        input = "synthetic \(name)"
    } else {
        if inputType == "schdoc" { schematic = try SchematicDocument(contentsOf:a.file).schematic; board = nil }
        else if ["schlib","pcblib","intlib"].contains(inputType) {
            let selection = try await selectedLibrary(a)
            board = selection.board; schematic = selection.schematic; libraryFonts = selection.fonts; importProblems = selection.problems
        }
        else if ContainerKind(identifying: try Data(contentsOf: a.file).prefix(8)) != .cfb {
            let document = try AsciiPcbDocument(contentsOf: a.file); board = document.board; schematic = nil
            importProblems = document.problems.map(\.description) + ["ASCII read-only preview: unmodelled records and pad-stack/mask details remain in the source; typed edits are unsupported."]
        }
        else { let document = try await PcbDocument(contentsOf:a.file); board = document.board; schematic = nil; parameters3D = composed ? document.preview3DParameters() : nil }
        input = a.file.path
    }
    if schematic == nil, a.options["--variant"] != nil { throw CommandError.invalidArgument("PCB 2D rendering does not support --variant") }
    let context = schematic == nil ? SchematicProjectContext() : try await schematicContext(a)
    let pcbText: PCBTextContext
    if ["pcblib", "intlib"].contains(inputType) {
        pcbText = .init(resolveSpecialStrings: false)
    } else if schematic == nil, a.path != nil, let path = a.options["--project"] {
        pcbText = try await ProjectSession.open(URL(filePath: path)).pcbTextContext(at: a.file.path)
    } else { pcbText = .init(boardName: a.path == nil ? nil : a.file.lastPathComponent) }
    let start = ContinuousClock.now
    if (a.flags.contains("--exclude-unconnected-mid-layer-pads") || a.flags.contains("--negative-plane-artwork")), schematic != nil || !a.flags.contains("--artwork") {
        throw CommandError.invalidArgument("manufacturing plane/land options require PCB --artwork rendering")
    }
    var scene = try await sheetCopyScene(a, theme: theme) ?? schematic.map { SchematicSceneBuilder.build($0, fonts:libraryFonts,
        text:context.text, sourceName:a.path == nil ? nil : a.file.lastPathComponent,variant:context.variant,theme:theme) } ?? PCBScene(board!,includeUnconnectedMidLayerPads:!a.flags.contains("--exclude-unconnected-mid-layer-pads"),artwork:a.flags.contains("--artwork"),negativePlaneArtwork:a.flags.contains("--negative-plane-artwork"),text:pcbText)
    scene.issues += importProblems.map { SceneIssue(message:$0) }
    let elapsed = (ContinuousClock.now-start) / .milliseconds(1)
    var view = PCBViewState(showDrillHoles: !a.flags.contains("--artwork"))
    // --side bottom: the board seen from below (Flip Board).
    guard ["top", "bottom"].contains(a.options["--side"] ?? "top") else { throw CommandError.invalidArgument("--side takes top or bottom") }
    view.flipped = a.options["--side"] == "bottom"
    // .pdf/.svg output: a vector page at 1:1 around the board (or scene), so the raster sizing options do not apply.
    let vector = a.options["--output"].flatMap { PCBVectorFormat(rawValue: URL(filePath: $0).pathExtension.lowercased()) }
    if !benchmark, vector != nil, let option = ["--width", "--height", "--zoom", "--pixel-mm", "--center-mm"].first(where: { a.options[$0] != nil }) {
        throw CommandError.invalidArgument("\(option) does not apply to PDF/SVG output (a 1:1 page around the board)")
    }
    // Realistic: the near side composed over the board shape (the 3D view's outline and cutouts), which the view fits.
    let boardRings = composed ? parameters3D.flatMap(PCB3DScene.boardRings) : nil
    var boardBounds = SceneBounds.empty
    for p in boardRings?.first ?? [] { boardBounds.include(p) }
    view.fit(!boardBounds.isEmpty ? boardBounds : schematic == nil || ["schlib", "intlib"].contains(inputType) ? scene.bounds : scene.electricalBounds,width:Double(width),height:Double(height))
    view.ticksPerPixel /= zoom
    if let value = a.options["--pixel-mm"] {
        guard let pixelMM = Double(value), pixelMM.isFinite, pixelMM > 0, a.options["--zoom"] == nil else { fail(usage) }
        view.ticksPerPixel = pixelMM / 0.00000254
    }
    if let center = a.options["--center-mm"] {
        let parts = center.split(separator:",").compactMap { Double($0) }
        guard parts.count == 2, parts.allSatisfy(\.isFinite) else { fail(usage) }
        view.center = ScenePoint(x:parts[0]/0.00000254,y:parts[1]/0.00000254)
    }
    if let name = a.options["--layer"] {
        guard let board else { throw CommandError.invalidArgument("schematics have no PCB layer") }
        let listed = board.layers.ids.map { board.layers[$0]! }
        let layer: PcbLayer
        if name.lowercased().hasPrefix("0x"), let raw = UInt32(name.dropFirst(2),radix:16) { layer = PcbLayer(raw) }
        else if let row = listed.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { layer = row.layer }
        else { throw CommandError.invalidArgument("unknown layer \(name)") }
        view.hiddenLayers = PCBViewState.hiddenLayers(showingOnly: [layer], of: scene.layers.compactMap(\.pcb), copper: board.copperLayers)
    }
    var visibleBounds = SceneBounds.empty
    for object in scene.objects where object.layer.pcb.map({ !view.hiddenLayers.contains($0) }) ?? true {
        for point in object.geometry.boundsCorners { visibleBounds.include(point) }
    }
    var style = PCBRenderStyle(palette: palette)
    style.opacity = opacity
    if schematic != nil { style.background = .init(1,1,1,1) }
    style.monochrome = a.flags.contains("--mono")
    if style.monochrome { style.background = .init(0,0,0,1) }
    style.board = boardRings
    let timing: PCBRenderBenchmark?
    if benchmark {
        timing = try await PCBRendering.benchmark(scene:scene,view:view,width:width,height:height,frames:frames,backend:backend,style:style)
    } else {
        let output = URL(filePath:a.options["--output"]!)
        guard a.path?.standardizedFileURL.resolvingSymlinksInPath() != output.standardizedFileURL.resolvingSymlinksInPath() else {
            throw CommandError.refused(reason:"render output would overwrite the source design")
        }
        if let path = a.options["--project"] {
            let project = try await ProjectSession.open(URL(filePath:path))
            try project.validateOutputDestination(output, additionalSources: a.path.map { [$0] } ?? [])
        }
        if let vector {
            guard schematic == nil else { throw CommandError.invalidArgument("PDF/SVG render output is for PCB scenes; export-pdf writes schematics") }
            let page = try CoreGraphicsPCBRenderer.vectorPage(fitting: boardBounds.isEmpty ? scene.bounds : boardBounds, view: view)
            view = page.view
            try SafeWrite.write(try CoreGraphicsPCBRenderer.vector(vector, scene: scene, view: view, width: page.width, height: page.height, style: style), to: output)
        } else {
            let png = try await PCBRendering.png(scene:scene,view:view,width:width,height:height,backend:backend,style:style)
            try SafeWrite.write(png, to:output)
        }
        timing = nil
    }
    let memory = Machine.footprint()
    let result = RenderRun(input:input,machine:Machine.model,operatingSystem:Machine.os,
        sceneMilliseconds:elapsed,objects:scene.objects.count,sceneIssues:scene.issues,center:view.center,sceneBounds:scene.bounds.isEmpty ? nil : scene.bounds,visibleBounds:visibleBounds.isEmpty ? nil : visibleBounds,
        ticksPerPixel:view.ticksPerPixel,opacity:opacity,processMemoryMB:memory.map { Double($0.current)/1e6 },
        processPeakMemoryMB:memory.map { Double($0.peak)/1e6 },output:a.options["--output"],benchmark:timing)
    if a.json { return print(try jsonLine(result)) }
    print("\(input): \(scene.objects.count) scene objects, \(elapsed) ms build, \(scene.issues.count) issues")
    if let timing {
        print("\(timing.backend) \(timing.device), \(width)x\(height), \(frames) offscreen frames")
        print("CPU median \(timing.cpuMedianMilliseconds) ms, p99 \(timing.cpuP99Milliseconds) ms")
        if let build = timing.rendererMilliseconds { print("Metal renderer build \(build) ms (off the main actor in the app)") }
        print("GPU median \(timing.gpuMedianMilliseconds.map { String($0) } ?? "unmeasured") ms, p99 \(timing.gpuP99Milliseconds.map { String($0) } ?? "unmeasured") ms")
        for limit in timing.limitations { print(limit) }
    } else { print("saved \(a.options["--output"]!)") }
    for issue in scene.issues.prefix(20) { print(issue.message) }
}
func render(_ arguments:ArraySlice<String>) async throws { try await rendering(arguments,benchmark:false) }

/// `render <SchDoc> --project <PrjPcb> --copy <sheet symbol name or unique-ID path>`: one channel copy of a sheet placed
/// several times, with its physical designators and variant fitting (the app's channel tab), from the project session.
func sheetCopyScene(_ a: Arguments, theme: SchematicTheme = .altium) async throws -> PCBScene? {
    guard let copy = a.options["--copy"] else { return nil }
    guard let path = a.options["--project"], a.path?.pathExtension.lowercased() == "schdoc" else {
        throw CommandError.invalidArgument("--copy requires a SchDoc and --project")
    }
    let project = try await ProjectSession.open(URL(filePath: path)), variant = a.options["--variant"]
    await project.display(theme)
    let compiled = try await project.compiled(variant: variant)
    return try await project.sheetScene(at: a.file.path, variant: variant, copy: try channelCopy(copy, of: a.file.lastPathComponent, in: compiled)).scene
}

/// The unique-ID path of a sheet's channel copy named by its sheet symbol or path.
func channelCopy(_ copy: String, of file: String, in compiled: CompiledProject) throws -> String {
    guard let instance = compiled.instances.first(where: { $0.sheet.caseInsensitiveCompare(file) == .orderedSame && $0.channel != nil
        && ($0.path.caseInsensitiveCompare(copy) == .orderedSame || $0.symbol?.caseInsensitiveCompare(copy) == .orderedSame) }) else {
        throw CommandError.invalidArgument("no channel copy \(copy) of \(file); copies: " + compiled.instances.filter {
            $0.sheet.caseInsensitiveCompare(file) == .orderedSame && $0.channel != nil }.map { "\($0.symbol ?? "") \($0.path)" }.joined(separator: ", "))
    }
    return instance.path
}
func renderBench(_ arguments:ArraySlice<String>) async throws { try await rendering(arguments,benchmark:true) }

let verbs: [String: (ArraySlice<String>) async throws -> Void] = [
    "export-pdf": exportPDF,
    "gerber": gerber,
    "pickplace": pickPlace,
    "find": projectFind,
    "replace": projectReplace,
    "params": projectParams,
    "dblib": dbLibCommand,
    "dblib-edit": dbLibEdit,
    "libraries": librarySettingsCommand,
    "dblib-connect": dbLibConnect,
    "part-search": partSearch,
    "recovery": recoveryCommand,
    "recover-save": recoverSaveCommand,
    "catalog-script": catalogScript,
    "catalog-alter-sql": catalogAlterSQL,
    "catalog-tables": catalogTables,
    "catalog-search": catalogSearch,
    "supplier-search": supplierSearch,
    "catalog-inspect": catalogInspect,
    "catalog-resolve": catalogResolve,
    "catalog-check": catalogCheck,
    "compare-schematic-pdf": compareSchematicPDF,
    "list": libraryList,
    "extract": libraryExtract,
    "compile-intlib": libraryCompileIntLib,
    "resolve": projectResolve,
    "project": projectEdit,
    "sample-project": sampleProject,
    "nets": nets,
    "compile": compile,
    "eco": eco,
    "eco-scratch": ecoScratch,
    "netlist": netlist,
    "probe": probeCommand,
    "hierarchy": hierarchy,
    "variants": variants,
    "variant": variantEdit,
    "text": text,
    "pick": pick,
    "connected": connected,
    "measure": measure,
    "inspect": inspect,
    "stackup": stackup,
    "rules": rules,
    "impedance": impedance,
    "bom": bom,
    "outjob": outjobCommand,
    "constraints": constraints,
    "scene3d": scene3d,
    "render": render,
    "schematic-colors": schematicColors,
    "render-bench": renderBench,
    "library-inspect": libraryInspect,
    "library-new": libraryCreate,
    "library-script": libraryScript,
    "sheet-script": sheetScript,
    "find-similar": findSimilar,
    "sheet-new": sheetCreate,
    "sheet-template": sheetTemplateCommand,
    "annotate": annotate,
    "preserve": preserve,
    "rebuild": rebuild,
    "move": move,
    "pcb": pcbCommand,
    "info": info,
    "stats": stats,
    "dump": dump,
    "query": query,
    "bench": bench,
    "synth": synth,
    "memory": memory,
    "drc": drc,
    "template": templateCommand,
    "board": boardCommand,
]
SafeWrite.disableInPlaceFallback()
let arguments = CommandLine.arguments.dropFirst()
if arguments.first == "--version" { print(SwiftiumVersion.line); exit(0) }
guard let verb = arguments.first.flatMap({ verbs[$0] }) else { fail(usage) }
do { try await verb(arguments.dropFirst()) } catch { fail("swiftium: \(error)", code: 1) }

struct AsciiStats: Codable { var file: String; var counts: [String:Int]; var sourceRecords: [String:Int]; var problems: [String]; let format = "asciiPCB"; let readOnly = true }
