# User flows

One page per thing an actor can do with Swiftium, first the first-time setup. Each page gives the goal, the
permission it needs, a diagram, and a step table: the step, the page or command, the module or service doing the work,
what is written, and the kind of step.

| Kind | Meaning |
|---|---|
| manual | The user (or script author) does it. |
| automatic | Swiftium starts it on its own (a debounce, a background rebuild, a save check). |
| deterministic | Swiftium computes it from its inputs; the same inputs give the same result. |
| external API | A call to a service outside the app: a supplier web API or a SQL Server. |
| AI | The on-device language model. |

"Permission" covers file access: on the Mac the app is not sandboxed and macOS asks once per protected location; on
the iPad every file or folder comes from a picker grant, and a single-file grant gives no access to its siblings.

| Flow | Actor |
|---|---|
| [First-time setup](first-time-setup.md) | User |
| [Open an Altium project](open-a-project.md) | User |
| [Edit a schematic](edit-a-schematic.md) | User |
| [Edit a library and build an integrated library](edit-a-library.md) | User |
| [Work with catalog records and suppliers](catalog-records.md) | User |
| [Compile and send changes to the PCB](compile-and-eco.md) | User |
| [View and edit a PCB, check rules, repour](pcb-edit-and-drc.md) | User |
| [Generate outputs from an output job](outputs.md) | User |
| [Create a project from a template](project-templates.md) | User |
| [Save, recover after a crash, resolve an interrupted save](save-and-recover.md) | User |
| [Script Swiftium from the command line](scripting-cli.md) | Developer |
