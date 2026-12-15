---
name: disk-cleaner
description: Find what is taking up disk space on this Mac and help decide what to delete, using the DiskCleaner app's MCP server (tools named mcp__disk-cleaner__*). Use when the user asks what is filling their disk, wants to free up space, asks about large, old or duplicate-looking files, wants a folder cleaned up, or mentions DiskCleaner.
---

# DiskCleaner

DiskCleaner is a native macOS app that scans a disk or folder and keeps the result in memory. Its MCP server lets you query that scan and propose deletions. You never delete anything yourself: you put proposals in the app's **deletion queue**, and the user confirms them in the app, which moves them to the Trash.

## Before you start

The tools only exist while the app is running. If the `mcp__disk-cleaner__*` tools are missing or a call fails to connect:

1. Start the app: `open -a DiskCleaner`
2. Wait a couple of seconds and call `scan_status` again. If the tools are still not listed, ask the user to run `/mcp` and reconnect `disk-cleaner`.

The server listens on `http://127.0.0.1:47821/mcp`. It requires an access token, which the app creates on first launch. If the server was never registered, or it answers 401 (the token was regenerated, or the registration predates it), ask the user to click the MCP badge at the bottom of the app's window, which copies the registration command, run it, and reconnect with `/mcp`. Never print the token or the contents of its file.

## Tools

| Tool | Use it to |
|---|---|
| `scan_status` | See what is scanned, its total size, free space on the volume, and how much is staged. Always call first. `wait_seconds` (max 55) waits for a running scan. |
| `start_scan` | Scan a folder (`"~"` by default, `"/"` for the whole startup disk). Returns immediately. |
| `list_folder` | One level of a folder with the total size of each child, largest first. This is how you walk the tree. |
| `find_files` | Search at any depth with filters, sorted by size or date. Returns the count and total size of all matches as well as the page of items. |
| `summarize` | Totals grouped by `extension`, `modified_year`, `created_year` or `accessed_year`, with the same filters. |
| `request_deletion` | Propose items, each with a reason. Stages them in the deletion queue. Deletes nothing. |
| `list_staged` / `unstage` | Read the deletion queue, or withdraw proposals. |
| `deletion_log` | The audit trail: staged, rejected, unstaged, trashed, failed. Tells you what the user did. |
| `show_in_app` | Open the app's chart on a folder so the user can see it. |

Filters shared by `find_files` and `summarize`: `folder`, `kind` (`file`, `folder`, `any`), `extensions`, `name`, `name_contains`, `min_size`, `max_size`, and `created_` / `modified_` / `accessed_` + `after` / `before`.

- Sizes accept bytes or strings such as `"500MB"`, `"1.5GB"`.
- Dates accept `"2024-03-01"` or an age: `"90d"`, `"8w"`, `"6m"`, `"2y"`. So `modified_before: "1y"` means not edited for over a year.
- `kind: "folder"` with `name` finds whole folders and reports their total size, without descending into a match. Use it for `node_modules`, `.venv`, `DerivedData`, `target`, `build`, `.git`.
- `size` is space on disk in bytes; `size_h` is the same value for humans. Quote `size_h` to the user.
- `accessed` dates are updated lazily by macOS. Treat them as a hint, never as proof that something is unused.

## How to investigate

1. `scan_status`. If the state is `idle`, or the scan does not cover what the user asked about, `start_scan` and then `scan_status` with `wait_seconds: 55`, repeating until `ready`. A home folder usually takes under a minute. If the existing scan is old (see `scanned_at`) and the user has changed things since, rescan.
2. Walk down from the top with `list_folder`, following the largest items. Three or four levels are usually enough to explain most of the space.
3. Run the searches that tend to pay off (below) with `find_files` and `summarize`.
4. Tell the user what you found, grouped by how safe it is to remove, with sizes. Lead with the total that could be freed.
5. Only after the user agrees to a group, call `request_deletion` for it.

If `scan_status` reports `unreadable_folders`, totals are too low: tell the user to give DiskCleaner Full Disk Access (System Settings > Privacy & Security > Full Disk Access) and rescan.

### Searches that usually pay off

- Old installers and archives: `find_files` with `folder: "~/Downloads"`, `extensions: ["dmg","pkg","zip","iso","tar","gz","xip"]`.
- What fills a folder: `summarize` with `folder` and `group_by: "extension"`.
- Big files anywhere: `find_files` with `min_size: "1GB"`.
- Stale big files: `find_files` with `min_size: "200MB"`, `modified_before: "2y"`.
- Rebuildable developer folders: `find_files` with `kind: "folder"` and `name` set to `node_modules`, `.venv`, `venv`, `target`, `DerivedData`, `.gradle`, `Pods`, `.next`, `dist`, `build`. Add `modified_before: "6m"` to pick out projects that are not active.
- Caches: `list_folder` on `~/Library/Caches`, `~/.cache`, `~/.npm`, `~/Library/Developer/Xcode/DerivedData`, `~/Library/Developer/CoreSimulator`.
- AI model stores, which are often tens of GB: `~/.ollama`, `~/.cache/huggingface`, `~/models`, ComfyUI folders.

## Judging what is safe

Sort every candidate into one of these and say which it is.

**Regenerated automatically, safe to remove.** Caches (`~/Library/Caches/*`, `~/.cache/*`, `~/.npm/_cacache`, pip, Homebrew and Gradle caches), Xcode `DerivedData`, `node_modules`, `.venv`, `target`, `build` and `dist` folders of projects that still have their source and lock files. The cost is a re-download or rebuild.

**Re-downloadable, the user decides.** Installers and disk images for software that is already installed, downloaded models, Docker images, Xcode simulators and device support files, old iOS backups (`~/Library/Application Support/MobileSync/Backup`). Say what it would take to get each back.

**Personal and irreplaceable, propose only on explicit request.** Documents, photos, videos, recordings, mail, messages, project source, anything in `~/Documents`, `~/Desktop`, `~/Pictures`, `~/Movies`. Size and age alone are never a reason. Present these as questions, not proposals.

**Never propose.**
- Anything under `~/Library` that is not clearly a cache: `Application Support`, `Preferences`, `Containers`, `Group Containers`, `Keychains`, `Mail`, `Messages`. Removing these loses app data and settings.
- Photo, Music and TV libraries (`*.photoslibrary`, `*.musiclibrary`), or files inside them.
- `/System`, `/usr`, `/bin`, `/sbin`, `/Library/Apple`, and application bundles in `/Applications` (uninstalling an app is the user's call and is best done by the app's own uninstaller).
- Files inside a git repository's working tree that are not build output: they may be uncommitted work.
- A whole folder when you have only looked at part of it. Look inside before proposing a folder.

Items in `~/Library/Mobile Documents` or `~/Library/CloudStorage` are synced: deleting them here deletes them in the cloud and on the user's other devices. The tool returns a warning for these. Repeat it to the user.

When unsure what something is, look at its neighbours with `list_folder`, or read a small text file with your normal file tools, before giving an opinion. Do not guess from the name.

## Proposing deletions

```json
{
  "items": [
    {"path": "/Users/me/Downloads/Xcode_15.xip", "reason": "Installer for Xcode 15; Xcode 16 is installed in /Applications"},
    {"path": "/Users/me/repos/old-site/node_modules", "reason": "Dependencies of a project last edited in 2022; npm install restores them"}
  ]
}
```

- Give every item its own specific `reason`. The user reads it in the review sheet, next to the item, when deciding. "Large file" is not a reason; say what the item is and what removing it costs.
- Propose a folder rather than hundreds of files inside it when the whole folder goes.
- Check each result's `status`. `rejected` means a safety rule refused it (the message says why): tell the user, and do not look for another way to remove it. `covered` means a parent folder is already staged.
- Afterwards, tell the user plainly: the items are waiting in DiskCleaner's deletion queue at the bottom of its window; nothing is deleted until they click **Review and Delete…** and confirm; confirmed items go to the Trash, and the space is freed when the Trash is emptied (File > Empty Trash… in DiskCleaner, or in Finder).
- To learn what they decided, call `deletion_log` (events `trashed`, `unstaged`) or `list_staged`. Do not assume a proposal was accepted.
- If the user changes their mind about something you staged, `unstage` it.

There is no tool that deletes directly, and that is deliberate. Do not delete files the user asked you to clean up through `rm` or other shell commands as a shortcut: use the deletion queue so that the deletion is validated, confirmed and logged. The log lives at `~/Library/Application Support/DiskCleaner/deletion-log.jsonl`.
