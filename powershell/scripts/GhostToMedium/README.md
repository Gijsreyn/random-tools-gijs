# Ghost to Medium

Copies posts of a Ghost site to Medium as drafts. Medium has no API keys anymore and Cloudflare blocks scripts, so the work is split in two: PowerShell reads Ghost, and a snippet in your own browser tab talks to Medium.

## Requirements

- PowerShell 7 and the `Ghost` module (`Install-PSResource -Name Ghost`)
- An Admin API key of the Ghost site
- A browser that is signed in to Medium

## Usage

1. Run the script. It writes `medium-stories.json` and puts the snippet on the clipboard.

   ```powershell
   ./Import-GhostToMedium.ps1 -GhostUrl https://example.ghost.io
   ```

2. Open <https://medium.com/p/import>, press F12, choose **Console**, paste and press Enter.
3. In the panel that appears, choose `medium-stories.json`.
4. The panel shows which posts Medium already has and which are new. Press the button to create the drafts.

Nothing is published and no tags are set. Use `-Slug` for a single post and `-WhatIf` to see what would be written. `Get-Help ./Import-GhostToMedium.ps1 -Full` has the details.

## Files

| File                       | What it does                                                                     |
|----------------------------|----------------------------------------------------------------------------------|
| `Import-GhostToMedium.ps1` | Reads the posts and converts them to what Medium's editor expects.               |
| `Import-GhostToMedium.js`  | The snippet for the browser console. Keep it next to the script.                 |
| `medium-stories.json`      | Generated on each run. It holds the full text of the posts and is not committed. |

This uses addresses of Medium that are not documented, so it can stop working without notice.
