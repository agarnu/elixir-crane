---
id: file-read
type: tool
tags:
  - file
  - io
  - read
neighborhood:
  - file-write
agency_level: 0
status: active
module: Crane.Tools.FileRead
votes: {}
agency_votes: {}
---

Reads a text file: give `path`. Returns path, size and content.

Handed a directory instead of a file, it lists that directory's entries with
size and date. That is the way to find out which files exist rather than
guessing a filename.

A file too long to take whole can be read in part. `max_bytes` smaller than
the file returns its first whole lines; `from_line` and `lines` return that
window of it, from any text file. A partial result says so on its first line
(which lines, of how many bytes, and how to move the window) and carries
`truncated: true`; `size` is always the size of the file. Text only: an
image, a PDF or an archive is refused, and the refusal names what to use
instead.
