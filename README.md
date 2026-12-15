# DiskCleaner

A native macOS app that shows what is taking up disk space as a ring chart, lets you collect files for deletion, and exposes the scan to AI assistants through a built-in MCP server.

- **Ring chart.** The current folder sits in the middle and each ring is one level of nesting. Click a slice to open that folder, click the middle to go up. The list on the right is the legend, largest first.
- **Deletion queue.** Drop items on the strip at the bottom (or right-click > Add to Deletion Queue). Nothing is deleted until you open *Review and Delete…* and confirm; confirmed items go to the Trash.
- **MCP server.** While the app runs, it serves `http://127.0.0.1:47821/mcp`. An assistant can browse and query the scan and *propose* deletions, each with a reason. Proposals land in the deletion queue for you to confirm. There is no tool that deletes directly.
- **Deletion log.** Every proposal, refusal and deletion is appended to `~/Library/Application Support/DiskCleaner/deletion-log.jsonl`.

## Build and install

Requires Xcode 16 and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```sh
make build      # builds build/Build/Products/Release/DiskCleaner.app
make install    # copies it to /Applications
make register   # registers the MCP server and the skill with Claude Code, for every folder
                # (open the app once first: it creates the access token)
make test       # runs the core library's tests
```

The first time you scan your home folder, macOS asks for access to Desktop, Documents and Downloads. To include everything (Mail, Safari, other apps' data), add DiskCleaner under System Settings > Privacy & Security > Full Disk Access. The app tells you when folders could not be read.

The app is signed ad hoc, so macOS treats each new build as a different app: after rebuilding you have to switch Full Disk Access off and on again for it.

## MCP tools

| Tool | Purpose |
|---|---|
| `scan_status` | State of the scan, totals, free space, what is staged. |
| `start_scan` | Scan a folder or volume. |
| `list_folder` | One level of a folder, with total sizes. |
| `find_files` | Search by folder, extension, name, size, creation date, last-edit date, last-opened date; sort by size, name or date. |
| `summarize` | Totals per extension or per year. |
| `request_deletion` | Propose items for deletion (staged, validated, logged). |
| `list_staged`, `unstage` | Inspect or withdraw proposals. |
| `deletion_log` | The audit trail. |
| `show_in_app` | Open the chart on a folder. |

The skill in `skill/disk-cleaner` teaches Claude Code how to use them.

## Security of the MCP server

- **This Mac only.** The server listens on 127.0.0.1 and refuses requests that come from web pages (foreign `Origin` or `Host`, or a non-JSON content type).
- **Access token.** Every request needs `Authorization: Bearer <token>`; without it the answer is 401. The app creates a random 256-bit token on first launch and keeps it in `~/Library/Application Support/DiskCleaner/mcp-token`, readable only by you.
- **No deletion.** A client can only propose. What you confirm in the review sheet is exactly what goes to the Trash; items proposed while the confirmation is open stay in the queue.

The token keeps out other accounts on the Mac and programs that cannot read your files. It does not stop a program running as you with access to your files, which could read the token, or the files, directly. Claude Code stores the token in plain text in its own configuration (`~/.claude.json`).

To register by hand, click the MCP badge at the bottom of the window to copy the command, or run:

```sh
claude mcp add --transport http --scope user disk-cleaner http://127.0.0.1:47821/mcp --header "Authorization: Bearer $(cat "$HOME/Library/Application Support/DiskCleaner/mcp-token")"
```

Settings has buttons to copy the token for other clients, to regenerate it, and to change the port or turn the server off. After regenerating the token or changing the port, register again.

## Layout

```
Kit/                       Swift package with everything that is not UI
  Sources/DiskCleanerKit/
    Scanner.swift          parallel directory walk (getattrlistbulk)
    ScanIndex.swift        compact in-memory tree, chart layout
    Query.swift            find and summarize
    Deletion.swift         validation rules, deletion queue, audit log
    AccessToken.swift      the MCP server's secret
    Engine.swift           scan lifecycle, staging, trashing
    HTTPServer.swift       loopback HTTP server
    MCPServer.swift        JSON-RPC and the tool definitions
  Sources/dcscan/          command-line scan, for debugging
  Tests/
App/                       SwiftUI app
skill/disk-cleaner/        Claude Code skill
scripts/make-icon.swift    regenerates the app icon
```

## Adding deletion rules

Deletion goes through `DeletionValidator` twice: when an item is staged and again just before it is trashed. A rule is a type conforming to `DeletionRule` that returns `.allow`, `.warn(message)` or `.reject(message)`; add it to `DeletionValidator.standard` in `Kit/Sources/DiskCleanerKit/Deletion.swift`.

## How sizes are counted

Sizes are space allocated on disk, as `du` reports. Hard links are counted once. Symlinks are not followed. Other volumes are not entered, and cloud-only folders are not downloaded. APFS clones are counted at full size each, so the total can exceed the space actually used. Scanning `/` covers the system and data volumes; the remainder (other system volumes, snapshots) appears as "Not scanned".

## Development

`open DiskCleaner.app --args --snapshot /tmp/shot.png` makes the app write a picture of its windows to that file whenever it receives `SIGUSR1` (`pkill -USR1 -x DiskCleaner`), without needing screen-recording permission. `SIGUSR2` opens the review sheet.

## Licence

MIT. See [LICENSE](LICENSE).
