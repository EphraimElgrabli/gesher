# Freeform

`freeform-cli` reads, authors and edits Apple Freeform boards: native text boxes, shapes, sticky
notes, bound connectors, structured diagrams, board lifecycle and media/file imports. Every command
is also an MCP tool in `freeform-cli mcp`.

```sh
freeform-cli doctor                                         # Freeform version, build UUID, FDA, authoring status
freeform-cli boards list [--include-deleted] [--favorites]
freeform-cli boards get 'Trip ideas'                        # details, revision, coordinate system, counts per type
freeform-cli boards create 'Architecture'
freeform-cli boards rename 'Architecture' --title 'System Architecture'
freeform-cli boards favorite 'System Architecture' [--off]
freeform-cli boards appearance 'System Architecture' --dot-grid false --connector-mode true
freeform-cli boards delete 'Draft'                          # moves to Recently Deleted
freeform-cli boards restore 'Draft'                         # restores from Recently Deleted
freeform-cli boards export 'System Architecture' --output ~/Desktop/arch.pdf --kind pdf
freeform-cli boards sync                                    # quietly launch Freeform hidden for iCloud sync
freeform-cli folders list [--include-deleted]
freeform-cli scenes list 'System Architecture'
freeform-cli scenes create 'System Architecture' --name 'Overview' --x 0 --y 0 --width 1200 --height 800
freeform-cli scenes update 'System Architecture' --scene <id> --name 'Backend'
freeform-cli scenes delete 'System Architecture' --scene <id>
freeform-cli items list 'System Architecture' [--type shape] [--limit 50] [--offset 0]
freeform-cli search 'gateway' [--type shape] [--include-deleted]
freeform-cli items add-text 'System Architecture' --text 'Overview' --x 100 --y 60 --width 260 --font-size 24 --bold
freeform-cli items add-shape 'System Architecture' --shape rounded_rectangle --text 'API' --x 100 --y 180 --fill '#3B82F6'
freeform-cli items add-sticky 'System Architecture' --text 'Note' --x 420 --y 180 --fill yellow --bold
freeform-cli items add-table 'System Architecture' --cells '[["Task","Status"],["Auth","Done"]]' --x 100 --y 360
freeform-cli items table-get 'System Architecture' --item <tableId>
freeform-cli items table-add-row 'System Architecture' --item <tableId> --cell 'Search' --cell 'Open'
freeform-cli items table-attach-image 'System Architecture' --item <tableId> --image <imageId> --row 1 --column 0
freeform-cli items table-set-cell 'System Architecture' --item <tableId> --row 1 --column 1 --text 'Shipped'
freeform-cli items connect 'System Architecture' --from <id1> --to <id2> --style orthogonal
freeform-cli items update 'System Architecture' --item <id1> --x 140 --y 200 --fill green --text 'API Gateway' --shape star --description 'Core API'
freeform-cli items delete 'System Architecture' --item <id1>
freeform-cli items duplicate 'System Architecture' --item <id1> --dx 260 --dy 0
freeform-cli items group 'System Architecture' --item <id1> --item <id2>
freeform-cli items ungroup 'System Architecture' --group <groupId>
freeform-cli items align 'System Architecture' --item <id1> --item <id2> --mode top
freeform-cli diagram create 'System Architecture' --spec '{"direction":"left-right","nodes":[...],"edges":[...]}'
freeform-cli items add 'Trip ideas' --url https://www.apple.com --file ~/Pictures/map.png
```

- **How it reads.** Each call copies `boards.db` (+ `-wal`, `-shm`) into a new temporary
  directory, reads the copy with SQLite and deletes it. The live store is never opened for reads.
  Blobs are Coherence CRDT documents decoded by Coherence's exported `CRDT.init(serializedData:)`
  into Freeform's own Swift model types and read with Swift reflection.
- **How native authoring works.** `items add-text`, `add-shape`, `add-sticky`, `connect`,
  `update`, `delete`, `duplicate`, `group`, `ungroup`, `align`, `diagram create` and board
  lifecycle commands (`boards rename`, `favorite`, `delete`, `restore`, and empty `boards create`)
  run through Freeform's own in-process store and command engine (`CRLBoardDataStore`, `CRLBoard`,
  `CRLBoardItemFactory`, `CRLCommandController`, `CRLCommand*`) and save through
  `CRLBoard -asyncSavePendingChangesWithCompletionHandler:`. No raw SQLite writes are made.
  - **Strict ABI gating:** the small set of unexported Swift bootstrap entry points is gated on the
    exact Mach-O `LC_UUID` of the verified Freeform build plus ObjC class, selector and ivar checks.
    An unrecognized Freeform build fails cleanly with `unsupported_private_api` while reads and the
    import inbox continue to work.
  - **Concurrency, Quick Refresh & safety:** if Freeform is closed or running idle in the background
    with no visible windows, native writes run silently without opening a window. If Freeform has an
    open window, **Quick Refresh** (enabled by default; disable with `GESHER_FREEFORM_LIVE_REFRESH=0`
    or `{"freeform": {"liveRefresh": "off"}}` in `~/.config/gesher/config.json`) validates the board
    on a read-only copy first, gracefully closes Freeform, writes natively, and immediately reopens
    the edited board (`freeform://board?id=<UUID>`) without stealing focus (`sync: "live_refreshed"`).
    Writes also
    refuse participant-shared boards (`read_only`), refuse locked items unless explicitly unlocking
    (`item_locked`), support optimistic concurrency via `--if-revision`, and verify every mutation
    by reading back from a fresh store snapshot. Changes sync to iCloud the next time Freeform opens
    (`sync: "pending_until_app_launch"`), or immediately in the background via `boards sync`.
- `items table-add-row` appends by default. Pass `--row` to insert before a zero-based index and
  repeat `--cell` in column order. Insertion preserves the table and existing row IDs. The row
  insertion ABI is verified for Freeform 5.2 (656.60.8).
- `items table-attach-image` moves an existing top-level image into a zero-based cell on the
  same board (Freeform 5.2, build 656.60.8). For a new file, import it with `items add --file`
  first and use its item UUID. Resize with `items update` before attaching if necessary. Neither
  the table nor the image may be locked. A cell with an image rejects another one. The command
  preserves cell text and verifies the saved anchor. `items table-get` lists image IDs and their
  current row and column in `table.images`.
- **How media/file imports work.** `items add` (and `boards create` with `--file`, `--url`,
  `--folder`, or while Freeform is running) uses Freeform's import inbox (`Import/<UUID>/Manifest.plist`).
  Hidden files, `~/Library` (iCloud Drive excepted), system files and key/credential files are refused;
  files for a board you share need `--confirm-shared`.
- **Out of scope / blocked:** participant writes to boards shared with you, collaboration invites
  and live collaborator presence, freehand drawing authoring,
  folder write operations, and live iCloud push while Freeform is closed.
