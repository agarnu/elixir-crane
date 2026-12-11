---
id: json-validator
type: service
capabilities:
  - json-validation
  - structure-checking
  - schema-compliance
tags:
  - json
  - validation
  - quality
neighborhood:
  - file-read
  - file-write
agency_level: 0
status: active
version: "1.0"
stable: true
votes: {}
agency_votes: {}
---

Patterns for validating JSON output before and after writing, without assuming python or jq are installed.

## Pre-write validation checklist

Before calling file_write with JSON content, verify:
1. Every `{` has a matching `}` — count them mentally as you generate
2. Every `[` has a matching `]`
3. No trailing commas before `}` or `]`
4. All string values are quoted
5. Numbers and booleans are NOT quoted
6. The last field in an object has NO trailing comma

## Common nesting errors

The most frequent JSON error: closing a nested object and the parent object with `}}`, then trying to add more fields with `,`. Plan the full structure BEFORE generating:

```
{                          ← level 0
  "scope": {},             ← level 1, closes back to 0
  "checks": [              ← level 1
    {"name": "..."}        ← level 2, closes back to 1
  ],                       ← closes back to 0
  "summary": {}            ← level 1, closes back to 0
}                          ← closes level 0
```

## Post-write verification

After writing JSON, read it back and check structure:
```
cat OUTPUT.json | head -1 | grep -c '^{'
cat OUTPUT.json | tail -1 | grep -c '}$'
```

Count braces (should be equal):
```
cat OUTPUT.json | grep -o '{' | wc -l
cat OUTPUT.json | grep -o '}' | wc -l
```

## Building JSON with shell_exec

For small JSON: generate inline in file_write content param.
For large JSON: build incrementally with file_write in append mode.
