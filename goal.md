# Goal of this repo

## Why This Exists

**The goal: Scalable Stability.** Keep the fleet stable while it grows, without growing the
team. A change must not take down the fleet.

**The root cause: change.** Change is the biggest source of instability. A misconfigured
policy landing on 50 clusters is not a cluster problem — it is a change problem that escaped
pre-merge review.

**The toil today**: before merging a config PR, an engineer must manually check which clusters
are in scope, verify the apiVersion is correct for this hub, and confirm no other controller
already manages that object etc. This is dashboard context-switching and tribal knowledge. It does
not scale. Growing the fleet 10x must not grow operations headcount at the same rate.

**The approach: progressive autonomy.** AI analysis at PR time removes the manual pre-flight
check without removing human judgment. The engineer reads the analysis, decides, clicks merge.
AI grows the team's reach without growing the team.

**The platform: change intelligence.** change-first is Phase 1 — pre-merge risk analysis.
change-sentinel (Phase 2) closes the loop post-deploy: detect anomalies, correlate them back
to the change that caused them, learn from every outcome. Together they address the full
change lifecycle — catch it before merge, correlate it after deploy.

> **This repo is Phase 1 only.** See [change-sentinel](https://github.com/bjoydeep/change-sentinel) for Phase 2.

---

## How It Works — Conceptual Overview

```mermaid
flowchart TD
    User("👤 Platform Engineer")
    PR("🔀 Pull Request\nGitHub")

    subgraph Hub["Hub Cluster"]
        SkillCM("📄 Skill ConfigMap\nuser-editable instructions")
        Agent("pr-analyzer\nAgent")
        DB[("SQLite DB\nPR history · cluster state cache")]
        LLM("LLM")
    end

    User -->|"opens / amends PR"| PR
    PR -->|"webhook"| Agent
    SkillCM -->|"instructions"| Agent
    Agent <-->|"reasoning"| LLM
    Agent <-->|"read history · write findings"| DB
    Agent -->|"PR comment:\nblast radius · schema errors\nconflicts · payload risk"| PR
    PR -->|"reads analysis"| User
    User -->|"amend or merge"| PR
```

> Re-runs on every PR update. Bypassed on merge — change-sentinel picks up post-deploy.

```mermaid
flowchart TD
    Diff("PR diff + metadata")

    subgraph Fixed["Fixed Pipeline — always runs, every PR"]
        CL("classify(diff)\n→ pr_types")
        BR("parse_placement + resolve_clusters\n→ blast_radius + cluster list")
        SV("validate_schemas\n→ schema_report")
        RC("check_relationships_pre_agent\n→ relationship_report")
    end

    HubAPI("Hub k8s API\n+ cluster-proxy")
    ManagedClusters("🖥️  Managed Clusters")

    subgraph Reasoning["AI Reasoning — adaptive"]
        SK("reads skill instructions")
        LLM("LLM reasons over enriched context\ncalls tools as needed")
    end

    DB[("SQLite DB")]
    Comment("PR comment")

    Diff --> Fixed
    CL --> BR --> SV --> RC
    Fixed <-->|"Placement · schema · object state"| HubAPI
    HubAPI <-->|"live state"| ManagedClusters
    Fixed -->|"enriched context"| Reasoning
    DB -->|"past PR history"| Reasoning
    SK --> LLM
    Reasoning -->|"findings"| DB
    Reasoning -->|"risk · blast radius\nschema errors · conflicts"| Comment
    Fixed -.->|"LLM_ENABLED=false"| Comment
```

1. A PR open or push triggers a webhook call to the handler with the full PR contents.
1. The agent reads past PR history from the DB to enrich its context, then runs analysis.
1. Findings are written back to the DB and posted as a PR comment for the engineer to act on.
1. This is the minimal loop — it re-runs automatically on every push to the branch.

The engineer may also trigger an on-demand re-analysis by mentioning the bot in a PR comment
(`@pr-analyzer re-check`). This requires listening for `issue_comment` webhook events in
addition to `pull_request` events — not yet designed.

**Graceful degradation.** If the LLM is unreachable, the system falls back to deterministic
findings only — blast radius, schema errors, and relationship conflicts are still posted as a
PR comment. No silent failure. Set `LLM_ENABLED=false` in the ConfigMap to intentionally run
in this mode (provider maintenance windows, cost control, air-gapped environments).

## Scope Boundary

- **In scope**: Any activity on an open PR before it is merged — open, push to branch, comment, review submission, re-request, etc.
- **Out of scope**: Post-merge. Once a PR is merged, this system has no role. A separate agent will pick up when the change is actually deployed and track it from there.

## Github Handler

- **Platform**: GitHub only (GitLab is out of scope for now).
- Runs as a container in the hub cluster.
- Listens for GitHub webhook events on open PRs (all pre-merge activity).
- Calls the AI agent with PR contents and posts the analysis back as a PR comment.

### How GitHub calls this app

**v1 (first pass): Repository or Org Webhook + PAT**
- In GitHub repo/org → Settings → Webhooks → Add webhook
- Payload URL = the OCP Route URL (e.g. `https://pr-analyzer.apps.your-cluster.com/webhook`)
- Secret = value stored in `GITHUB_WEBHOOK_SECRET` (used for HMAC-SHA256 signature verification)
- Events: Pull requests, Pull request reviews
- The app posts comments back using a Personal Access Token (`GITHUB_TOKEN`) — comments appear as the token owner's account

**v2 (production): GitHub App**
- Register a GitHub App with its own identity; install it org-wide
- Uses App ID + Private Key → JWT → Installation Token flow for API calls
- Comments appear as `app-name[bot]` — clean bot identity, not tied to any user account
- Code change is isolated to `github/client.py` auth logic only; everything else stays the same

## AI Agent Analysis

- Analysis is **skill-driven** — the specific checks the agent performs are defined as pluggable skills/tools. Customers can add their own skill files to extend the analysis without code changes. Multiple skills loaded conditionally based on PR type. `*`
- The agent may also connect to **MCP servers** to pull in additional context (e.g., cluster state, policy databases). `*`
- **SDK**: [OpenAI Agents SDK](https://github.com/openai/openai-agents-python) (open source, MIT). Chosen because:
  - Works with any OpenAI-compatible API endpoint — models can be hosted anywhere, no lock-in.
  - Native tool/function calling maps cleanly to the skills model.
  - First-class MCP server support.
  - Simpler and more focused than alternatives (LangGraph, CrewAI) for this use case.
- **Models**: Hosted externally (model provider is separate and interchangeable).

## Layout

Currently a single pod. The natural split is two pods: one for the webhook + fixed pipeline
(stateful, owns the DB), one for the LLM agent (stateless, ephemeral, runs under OpenShell
governance). The seam already exists in the code — `runner.py` is the boundary. Split when
the OpenShell credential brokering and egress policy are worth the operational cost. `*`

---

`*` Future state — not yet implemented.
