---
id: data-extractor
type: service
capabilities:
  - jsonl-parsing
  - field-extraction
  - data-counting
  - pattern-matching
tags:
  - data
  - parsing
  - extraction
  - jsonl
neighborhood:
  - shell-exec
  - file-read
agency_level: 0
status: active
version: "1.0"
stable: true
votes: {}
agency_votes: {}
---

Patterns for extracting structured data from JSONL and JSON files using shell_exec with coreutils. Do not assume python or jq are installed — use grep, sed, sort, uniq, wc.

## Extract unique values of a field from JSONL

```
cat FILE.jsonl | grep -o '"FIELD":"[^"]*"' | sed 's/"FIELD":"//g' | sed 's/"//g' | sort -u
```

## Count occurrences of each value

```
cat FILE.jsonl | grep -o '"FIELD":"[^"]*"' | sed 's/"FIELD":"//g' | sed 's/"//g' | sort | uniq -c | sort -rn
```

## Extract nested field (e.g. meta.tool_name from turns)

```
cat FILE.jsonl | grep -o '"tool_name":"[^"]*"' | sed 's/"tool_name":"//g' | sed 's/"//g' | sort | uniq -c | sort -rn
```

## Count items matching a condition

```
cat FILE.jsonl | grep -c '"failure_class":"execution"'
```

## Extract timestamps

```
cat FILE.jsonl | grep -o '"at":"[^"]*"' | sed 's/"at":"//g' | sed 's/"//g' | sort
```

## Compare two sets (e.g. meta claims vs actual data)

Extract each to a temp file, then diff:
```
# Extract claimed tools from meta
cat META.json | grep -o '"[^"]*"' > /tmp/claimed.txt
# Extract actual tools from jsonl
cat DATA.jsonl | grep -o '"tool_name":"[^"]*"' | sed 's/"tool_name":"//g' | sort -u > /tmp/actual.txt
# Compare
diff /tmp/claimed.txt /tmp/actual.txt
```

## Check if a file exists

```
ls -la PATH 2>&1
```
Returns file info if exists, error message if not.
