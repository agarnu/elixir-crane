---
id: report-writer
type: service
capabilities:
  - report-generation
  - structured-output
  - iterative-update
  - audit-reporting
tags:
  - reporting
  - output
  - json
  - audit
neighborhood:
  - file-write
  - json-validator
  - data-extractor
agency_level: 0
status: active
version: "1.0"
stable: true
votes: {}
agency_votes: {}
---

Patterns for writing structured JSON reports that grow iteratively as data is gathered.

## Write-update-verify cycle

1. WRITE an initial report after examining the first batch of data
2. Continue examining more data
3. UPDATE the report by overwriting with expanded findings (include all previous + new)
4. VERIFY the final report by reading it back

## Report structure template

Every audit report should follow this skeleton:
```json
{
  "audit_id": "descriptive-string",
  "timestamp": "ISO-8601",
  "scope": {
    "jobs_examined": <actual count>,
    "job_ids": ["only", "real", "ids", "you", "read"]
  },
  "checks": [
    {
      "name": "check_name",
      "jobs_checked": <count>,
      "passed": <count>,
      "failed": <count>,
      "failures": [
        {"job_id": "...", "detail": "specific finding"}
      ]
    }
  ],
  "summary": {
    "health_score": <0.0 to 1.0>,
    "anomalies": ["list of unexpected patterns"]
  }
}
```

## Rules for honest reporting

- jobs_examined must equal the length of job_ids
- Every job_id must be a file you actually read (not inferred)
- passed + failed must equal jobs_checked for each check
- Items in failures array with detail "verified" or "matches" are PASSES, not failures — put them in passed count instead
- health_score: 1.0 = all checks pass, subtract 0.05 per failure, minimum 0.0
- anomalies: only list patterns you actually observed, not speculative

## Budget allocation for reporting

Reserve 3 steps at the end of your budget:
1. file_write the complete report
2. file_read it back to verify
3. call done with the result
