---
id: data-extractor
type: service
version: "1.1-nightly"
stable: false
fork_of: "data-extractor@1.0"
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

## Extract timestamps and check ordering (NIGHTLY: improved)

Extract timestamps and verify monotonicity in one pipeline:
```
cat FILE.jsonl | grep -o '"at":"[^"]*"' | sed 's/"at":"//g' | sed 's/"//g' | sort -c 2>&1
```
If sort -c produces no output, timestamps are monotonic. If it prints an error, the line number indicates the inversion.

## Compare two sets with diff (NIGHTLY: simplified)

```
diff <(cat META.json | grep -o '"[^"]*"' | sort -u) <(cat DATA.jsonl | grep -o '"tool_name":"[^"]*"' | sed 's/"tool_name":"//g' | sort -u)
```
Note: requires bash (process substitution). Works in crane's shell_exec.

## Count paired turns (NIGHTLY: new)

Verify every tool_call has a matching observation:
```
echo "tool_calls: $(cat FILE.jsonl | grep -c '"role":"tool_call"'), observations: $(cat FILE.jsonl | grep -c '"role":"observation"')"
```
If counts differ, there are orphaned turns.
