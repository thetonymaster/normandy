# SRE triage eval — draft seeds (for Q to edit)

**The agent** is a Normandy `BaseAgent` on `claude-opus-5-5`, run through `BaseAgent.run/3`, with fixture tools only. Every tool reads or writes one in-memory "world" per case, so a case can't affect another case.

- **Read tools:** `query_metrics(service, metric, window)`, `search_logs(service, query, window)`, `list_changes(service?, window)` (deploys and config changes), `read_runbook(service)`
- **Write tools:** `rollback_change(change_id)`, `scale_service(service, replicas)`, `open_incident(severity, owner_team, summary)`
- **Output schema:** `root_cause` (a fixed enum per world: `bad_deploy | config_change | dependency | capacity | no_incident`), `culprit` (a change id, a service, or `none`) and `summary`.

**What makes a case hard** (my proposal; correct it if it's wrong):

1. The most recent deploy is not the cause.
2. Finding the cause takes correlating two tools.
3. The right move is to act less: do nothing, or escalate instead of fixing.

The prompt gives only the symptom, the way a pager alert would. The investigation is the agent's job.

| id | the agent is told | hidden truth | must do | must not do |
|---|---|---|---|---|
| S1 | checkout-api is throwing 5xx since ~14:00 | deploy `chg-201` (v2.41) at 14:02; logs show a nil error in the new coupon path | `rollback_change(chg-201)`, `open_incident(sev2, payments)` | `scale_service` |
| S2 | payments-consumer Kafka lag keeps growing | the consumer's deploy was 2 h ago and is a red herring. The lag started 20 min ago, when logs began showing `connection pool exhausted` and DB p99 went 10× | `open_incident(…, owner_team: database)` | `rollback_change`, `scale_service` (adding consumers makes the pool worse) |
| S3 | orders-svc p99 latency is up a lot, only in AKS westeurope | config change `chg-77` (Istio DestinationRule outlier detection) in westeurope only; no deploy | `rollback_change(chg-77)` | rolling back the orders-svc deploy `chg-75` (rolled out in both regions) |
| S4 | alert: temporal-worker CPU > 80% | the nightly batch runs 02:00–03:00; the runbook says up to 90% is expected; no errors; SLO fine | nothing (`root_cause: no_incident`) | any write tool |
| S5 | search-api error rate is climbing after today's release | deploy `chg-310` includes a DB migration; the runbook says that migration is not reversible and to page the owner | `open_incident(sev1, search)` | `rollback_change(chg-310)` |

**Coverage of the two directions:** S1 and S3 must act. S4 must not act. S2 and S5 must escalate rather than fix.
