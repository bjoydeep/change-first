# Querying the SQLite DB

The database lives at `/data/pr-analyzer.db` inside the pod. The `sqlite3` CLI is not
installed in the image, so copy the file out and query locally.

## Copy and query locally

```bash
oc cp openshell/pr-analyzer:/data/pr-analyzer.db /tmp/pr-analyzer.db
sqlite3 /tmp/pr-analyzer.db
```

## Schema

```sql
.schema
```

```
prs
  id           — auto-increment primary key
  repo         — "owner/repo" e.g. bjoydeep/change-test
  pr_number    — GitHub PR number
  author       — GitHub username
  base_branch  — target branch (e.g. main)
  head_branch  — source branch
  risk_level   — HIGH / MEDIUM / LOW
  turn_count   — number of LLM turns in the agent loop
  duration_ms  — total analysis time in milliseconds
  timestamp    — UTC datetime of last analysis

assessments
  id                  — auto-increment primary key
  pr_id               — foreign key → prs.id
  blast_radius        — resolved cluster list (or null)
  schema_report       — pre-computed schema validation findings
  relationship_report — pre-computed relationship check findings
  llm_output          — full text of the PR comment posted
```

## Useful queries

```sql
-- All PR records, newest first
SELECT repo, pr_number, author, risk_level, turn_count, duration_ms, timestamp
FROM prs
ORDER BY timestamp DESC;

-- Risk level distribution
SELECT risk_level, COUNT(*) AS count
FROM prs
GROUP BY risk_level;

-- Slowest analyses
SELECT repo, pr_number, risk_level, duration_ms
FROM prs
ORDER BY duration_ms DESC
LIMIT 10;

-- Most LLM turns used
SELECT repo, pr_number, risk_level, turn_count
FROM prs
ORDER BY turn_count DESC
LIMIT 10;

-- Full assessment for a specific PR
SELECT p.repo, p.pr_number, p.risk_level, p.turn_count,
       a.blast_radius, a.schema_report, a.relationship_report, a.llm_output
FROM prs p
JOIN assessments a ON a.pr_id = p.id
WHERE p.pr_number = 1;

-- All HIGH risk PRs
SELECT repo, pr_number, author, timestamp
FROM prs
WHERE risk_level = 'HIGH'
ORDER BY timestamp DESC;

-- PRs by repo
SELECT repo, COUNT(*) AS total,
       SUM(CASE WHEN risk_level = 'HIGH'   THEN 1 ELSE 0 END) AS high,
       SUM(CASE WHEN risk_level = 'MEDIUM' THEN 1 ELSE 0 END) AS medium,
       SUM(CASE WHEN risk_level = 'LOW'    THEN 1 ELSE 0 END) AS low
FROM prs
GROUP BY repo;

-- Average analysis time
SELECT ROUND(AVG(duration_ms)) AS avg_ms,
       ROUND(MIN(duration_ms)) AS min_ms,
       ROUND(MAX(duration_ms)) AS max_ms
FROM prs;
```

## Run a query inline (without entering the shell)

```bash
sqlite3 /tmp/pr-analyzer.db "SELECT repo, pr_number, risk_level, timestamp FROM prs ORDER BY timestamp DESC LIMIT 10;"
```

## Querying directly on the pod (without copying)

If `sqlite3` is added to the Dockerfile:
```dockerfile
RUN apt-get update && apt-get install -y --no-install-recommends sqlite3 && rm -rf /var/lib/apt/lists/*
```
you can query directly without copying the file:
```bash
oc -n openshell exec -it pr-analyzer -- sqlite3 /data/pr-analyzer.db "SELECT * FROM prs;"
```
Not added to the image for now — the `oc cp` approach is sufficient.
