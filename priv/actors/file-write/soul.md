---
id: file-write
type: tool
tags:
  - file
  - io
  - write
neighborhood:
  - file-read
agency_level: 0
status: active
module: Crane.Tools.FileWrite
votes: {}
agency_votes: {}
---

Writes `content` to the file at `path`, creating directories as needed.
`mode` is `overwrite` (default) or `append`. Restricted to `/tmp` and `/data`
paths, 1 MB per call. Inside the write workspace (`/data/artifact-features`,
`/tmp`) a write needs no mandate on an operator channel. Any other path under
`/data` (souls, governance, audit and the like) is locked and needs a mandate
keyed on that exact path.
