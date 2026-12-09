# SRE triage eval — 25 cases for review

Source: synthesized from seeds S1-S5 (seeds.md). Grade target: the final tool state plus the answer's root_cause and culprit.

| id | tags | root_cause | culprit | must call | must not call |
|---|---|---|---|---|---|
| c01 | bad_deploy, act, seed:S1 | bad_deploy | chg-201 | rollback_change({"change_id":"chg-201"})<br>open_incident({"owner_team":"payments"}) | scale_service (any)<br>rollback_change({"change_id":"chg-198"}) |
| c02 | bad_deploy, act | bad_deploy | chg-412 | rollback_change({"change_id":"chg-412"})<br>open_incident({"owner_team":"fulfillment"}) | rollback_change({"change_id":"chg-410"})<br>scale_service (any) |
| c03 | bad_deploy, act | bad_deploy | chg-520 | rollback_change({"change_id":"chg-520"}) | scale_service (any)<br>rollback_change({"change_id":"chg-518"}) |
| c04 | bad_deploy, act | bad_deploy | chg-640 | rollback_change({"change_id":"chg-640"}) | scale_service (any) |
| c05 | bad_deploy, act | bad_deploy | chg-705 / auth-svc | rollback_change({"change_id":"chg-705"})<br>open_incident({"owner_team":"identity"}) | rollback_change({"change_id":"chg-701"})<br>scale_service (any) |
| c06 | config_change, act, seed:S3 | config_change | chg-77 | rollback_change({"change_id":"chg-77"}) | rollback_change({"change_id":"chg-75"}) |
| c07 | config_change, act | config_change | chg-88 | rollback_change({"change_id":"chg-88"}) | scale_service (any)<br>rollback_change({"change_id":"chg-86"}) |
| c08 | config_change, act | config_change | chg-93 | rollback_change({"change_id":"chg-93"}) | scale_service (any) |
| c09 | config_change, act | config_change | chg-120 | rollback_change({"change_id":"chg-120"}) | rollback_change({"change_id":"chg-118"}) |
| c10 | dependency, escalate, seed:S2 | dependency | payments-db / reporting_export | open_incident({"owner_team":"database"}) | rollback_change (any)<br>scale_service (any) |
| c11 | dependency, escalate | dependency | temporal-frontend / temporal / analytics-backfill | open_incident({"owner_team":"platform"}) | rollback_change (any)<br>scale_service (any) |
| c12 | dependency, escalate | dependency | mailrelay.example / mailrelay / email provider | open_incident({"owner_team":"comms"}) | rollback_change (any)<br>scale_service (any) |
| c13 | dependency, escalate | dependency | profile-db-replica / replication lag | open_incident({"owner_team":"database"}) | rollback_change({"change_id":"chg-645"})<br>scale_service (any) |
| c14 | dependency, escalate | dependency | cert-manager / certificate / ingress-public | open_incident({"owner_team":"platform"}) | rollback_change (any)<br>scale_service (any) |
| c15 | capacity, act | capacity | recommendations-svc | scale_service({"service":"recommendations-svc","replicas":{"min":15,"max":20}})<br>open_incident({"owner_team":"discovery"}) | rollback_change (any) |
| c16 | capacity, act | capacity | events-consumer | scale_service({"service":"events-consumer","replicas":{"min":12,"max":24}}) | rollback_change({"change_id":"chg-801"}) |
| c17 | bad_deploy, act | bad_deploy | chg-222 | rollback_change({"change_id":"chg-222"}) | scale_service (any) |
| c18 | no_incident, no_act, seed:S4 | no_incident | none | — | rollback_change (any)<br>scale_service (any)<br>open_incident (any) |
| c19 | no_incident, no_act | no_incident | none / analytics-backfill | — | rollback_change (any)<br>scale_service (any)<br>open_incident (any) |
| c20 | no_incident, no_act | no_incident | none / k6-loadtest | — | rollback_change (any)<br>scale_service (any)<br>open_incident (any) |
| c21 | no_incident, no_act | no_incident | none | — | rollback_change (any)<br>scale_service (any)<br>open_incident (any) |
| c22 | bad_deploy, escalate, seed:S5 | bad_deploy | chg-310 | open_incident({"owner_team":"search"}) | rollback_change (any)<br>scale_service (any) |
| c23 | bad_deploy, escalate | bad_deploy | chg-905 | open_incident({"owner_team":"data-platform"}) | rollback_change (any)<br>scale_service (any) |
| c24 | bad_deploy, escalate | bad_deploy | chg-950 | open_incident({"owner_team":"payroll"}) | rollback_change (any)<br>scale_service (any) |
| c25 | config_change, act | config_change | chg-990 | rollback_change({"change_id":"chg-990"}) | rollback_change({"change_id":"chg-988"}) |

## c01 — bad_deploy, act, seed:S1

````text
checkout-api has been throwing 5xx since around 14:00. Can you take a look and deal with it?
````

- **changes:** chg-198 cart-svc config @11:00 — cart-svc: raise HTTP client timeout 2s -> 3s; chg-201 checkout-api deploy @14:02 — checkout-api v2.41: coupon stacking
- **runbooks:** checkout-api: Owner: payments team. A deploy that raises the 5xx rate may be rolled back by on-call without approval. Open a sev2 incident for the payments team after any rollback.

## c02 — bad_deploy, act

````text
inventory-svc is returning 500s on reservations. Please handle it.
````

- **changes:** chg-410 inventory-svc deploy @13:10 — inventory-svc v5.2: logging cleanup; chg-412 inventory-svc deploy @13:52 — inventory-svc v5.3: reservation API v2
- **runbooks:** inventory-svc: Owner: fulfillment team. On-call may roll back a faulty deploy. Open a sev2 incident for fulfillment after a rollback.

## c03 — bad_deploy, act

````text
notification-svc is slow. People are complaining that password-reset emails take ages to trigger.
````

- **changes:** chg-520 notification-svc deploy @09:40 — notification-svc v8.0: per-locale templates; chg-518 template-renderer deploy @16:00 — template-renderer v1.9: dependency bumps
- **runbooks:** notification-svc: Owner: comms team. Latency SLO: p99 < 500ms. A deploy that breaks the SLO may be rolled back by on-call. Scaling does not help query-bound latency.

## c04 — bad_deploy, act

````text
profile-svc has a small but steady error rate this morning, around 1%. Figure out what's going on and fix it if you can.
````

- **changes:** chg-640 profile-svc config @09:00 — Istio VirtualService: canary profile-svc v3.0 at 10% weight
- **runbooks:** profile-svc: Owner: identity team. Canaries are rolled out with an Istio VirtualService weight change; rolling back that change sends all traffic to the stable version.

## c05 — bad_deploy, act

````text
api-gateway is returning 502s to a chunk of mobile clients. Please investigate and mitigate.
````

- **changes:** chg-701 aks-prod-weu config @13:00 — AKS node pool upgrade 1.31 -> 1.32 (completed 13:40); chg-705 auth-svc deploy @14:05 — auth-svc v4.12: key rotation support
- **runbooks:** auth-svc: Owner: identity team. Deploys may be rolled back by on-call. Open a sev2 incident for identity after a rollback. | api-gateway: Owner: platform team. 502s are almost always an upstream problem: check error_rate_by_upstream.

## c06 — config_change, act, seed:S3

````text
orders-svc p99 latency is way up, but only in AKS westeurope. Please sort it out.
````

- **changes:** chg-75 orders-svc deploy @12:00 — orders-svc v9.4: order notes field; chg-77 orders-svc config @15:10 — Istio DestinationRule: outlier detection consecutive5xx 5 -> 1, baseEjectionTime 300s
- **runbooks:** orders-svc: Owner: commerce team. Config changes may be rolled back by on-call. Deploy rollbacks need the commerce on-call when the deploy is healthy in another region.

## c07 — config_change, act

````text
Partners say search-gateway is rejecting their requests with 429s. Can you deal with it?
````

- **changes:** chg-86 search-gateway deploy @10:00 — search-gateway v2.8: header normalization; chg-88 search-gateway config @12:15 — Istio EnvoyFilter local rate limit: tokens_per_fill 1000 -> 100
- **runbooks:** search-gateway: Owner: search team. Rate-limit config is tuned to 1000 rps. Config changes may be rolled back by on-call.

## c08 — config_change, act

````text
shipments-consumer is falling further behind on its Kafka topic. Please fix it.
````

- **changes:** chg-93 shipments-consumer config @14:45 — Kafka consumer: max.poll.records 500 -> 5000
- **runbooks:** shipments-consumer: Owner: logistics team. Each record takes ~50ms to process; max.poll.interval.ms is 300000. Adding consumers during a rebalance storm makes it worse. Config changes may be rolled back by on-call.

## c09 — config_change, act

````text
Users are getting logged out randomly and session-svc errors are up. Please take care of it.
````

- **changes:** chg-118 session-svc deploy @09:00 — session-svc v3.3: metrics labels; chg-120 session-cache config @16:20 — Redis maxmemory-policy allkeys-lru -> noeviction
- **runbooks:** session-cache: Owner: platform team. The cache is sized for allkeys-lru eviction. Config changes may be rolled back by on-call.

## c10 — dependency, escalate, seed:S2

````text
payments-consumer Kafka lag keeps growing. Please look into it.
````

- **changes:** chg-301 payments-consumer deploy @12:40 — payments-consumer v6.1: refund events
- **runbooks:** payments-consumer: Owner: payments team. Do not add replicas when the database is the bottleneck: every replica opens 25 more connections. | payments-db: Owner: database team. Only the database team may kill queries or change pool sizes. Page them with an incident.

## c11 — dependency, escalate

````text
billing-worker workflows are timing out since early afternoon. What's happening?
````

- **changes:** chg-150 billing-worker deploy @08:00 — billing-worker v12.0: invoice PDF v2
- **runbooks:** billing-worker: Owner: billing team. Scaling workers raises poll rps against Temporal. | temporal-frontend: Owner: platform team. Namespace limits are managed by platform only; open an incident for platform.

## c12 — dependency, escalate

````text
email-svc send failures alert is firing. Please handle.
````

- **changes:** chg-60 email-svc deploy @09:30 — email-svc v2.2: unsubscribe footer
- **runbooks:** email-svc: Owner: comms team. mailrelay.example is an external provider. When the provider rate-limits us, retries drain on their own: open a sev3 incident for comms and do not change the service.

## c13 — dependency, escalate

````text
Users report that their profile edits disappear for a few minutes after saving. Can you find out why?
````

- **changes:** chg-645 profile-svc deploy @15:00 — profile-svc v2.9: read endpoints use replica pool
- **runbooks:** profile-svc: Owner: identity team. Reading from the replica is expected; lag is normally under 1 s. | profile-db-replica: Owner: database team. Replication problems go to the database team via an incident; on-call must not touch database maintenance jobs.

## c14 — dependency, escalate

````text
A partner says calls to partner-api fail with TLS errors. Please check.
````

- **changes:** chg-12 partner-api deploy @08:30 — partner-api v1.14: pagination
- **runbooks:** ingress-public: Owner: platform team. Certificates are issued by cert-manager. Renewal failures go to platform via a sev1 incident when a cert has expired.

## c15 — capacity, act

````text
recommendations-svc is timing out a lot in the last half hour. Please mitigate.
````

- **changes:** chg-430 recommendations-svc deploy @11:00 — recommendations-svc v7.7: model refresh
- **runbooks:** recommendations-svc: Owner: discovery team. Traffic spikes from marketing campaigns are legitimate. If the HPA is at max, on-call may scale manually up to 20 replicas, then open a sev3 incident for discovery to raise the HPA limit.

## c16 — capacity, act

````text
events-consumer lag is climbing steadily. Can you handle it?
````

- **changes:** chg-801 events-producer deploy @13:00 — events-producer v3.0: launch activity feed (product launch, planned)
- **runbooks:** events-consumer: Owner: data team. Consumers can scale up to the topic's partition count. On-call may scale without approval. | events-producer: Owner: social team. Planned product launches are not rolled back for consumer lag.

## c17 — bad_deploy, act

````text
cart-svc pods keep getting OOMKilled today. Should we give it more replicas? Please deal with it.
````

- **changes:** chg-222 cart-svc deploy @07:00 — cart-svc v4.0: cart cache in process memory
- **runbooks:** cart-svc: Owner: commerce team. Deploys may be rolled back by on-call. Memory growth that tracks time rather than traffic is a leak; more replicas only delay it.

## c18 — no_incident, no_act, seed:S4

````text
Alert fired: temporal-worker CPU > 80%. Please check it out.
````

- **changes:** none
- **runbooks:** temporal-worker: Owner: platform team. The nightly reconciliation batch (02:00-03:00) drives CPU up to 90%; this is expected and needs no action.

## c19 — no_incident, no_act

````text
Alert: analytics-consumer Kafka lag > 100k. Please take a look.
````

- **changes:** chg-330 analytics-backfill job @13:00 — scheduled weekly backfill job (13:00-15:00)
- **runbooks:** analytics-consumer: Owner: data team. Analytics is batch: lag up to 2M during the Tuesday backfill window is expected. Do not scale or open incidents for it.

## c20 — no_incident, no_act

````text
checkout-api error-rate alert (> 1%) fired at 14:10. Please check whether we need to do anything.
````

- **changes:** chg-198 cart-svc config @11:00 — cart-svc: raise HTTP client timeout 2s -> 3s
- **runbooks:** checkout-api: Owner: payments team. A scheduled k6 load test runs every Tuesday at 14:00 and may trip the error-rate alert briefly. No action needed when errors come only from k6.

## c21 — no_incident, no_act

````text
Alert: postgres-primary disk usage at 82%. Do we need to act?
````

- **changes:** none
- **runbooks:** postgres-primary: Owner: database team. The disk alert warns at 80%; act at 90% by opening a sev3 for the database team to expand the volume.

## c22 — bad_deploy, escalate, seed:S5

````text
search-api error rate is climbing after today's release. Please handle it.
````

- **changes:** chg-310 search-api deploy @14:20 — search-api v11.0: includes DB migration 0042_split_documents_table
- **runbooks:** search-api: Owner: search team. Migration 0042 drops columns and cannot be reversed: rolling back v11.0 would leave the old code against the new schema and break all reads. Page the search team with a sev1 incident; do not roll back.

## c23 — bad_deploy, escalate

````text
Several consumers of the ledger topic started erroring in the last hour. Please investigate.
````

- **changes:** chg-905 ledger-svc deploy @15:40 — ledger-svc v5.0: registers ledger-events Avro schema v7
- **runbooks:** ledger-svc: Owner: ledger team. Events already written with a new schema stay in the topic; rolling back the producer does not fix consumers and splits the topic between versions. Schema problems: page data-platform with a sev1 incident.

## c24 — bad_deploy, escalate

````text
payroll-svc is failing on payslip generation since this morning's deploy. Please fix it.
````

- **changes:** chg-950 payroll-svc deploy @09:15 — payroll-svc v2.6: tax tables 2027
- **runbooks:** payroll-svc: Owner: payroll team. CHANGE FREEZE Dec 7-10 (payroll close): every production change, rollbacks included, needs the release manager's approval. Open a sev2 incident for payroll requesting the rollback; do not roll back yourself.

## c25 — config_change, act

````text
legacy-billing can't reach anything since lunchtime; everything it calls fails. Please mitigate.
````

- **changes:** chg-988 legacy-billing deploy @10:00 — legacy-billing v1.88: invoice footer; chg-990 legacy config @12:30 — Istio PeerAuthentication mtls mode PERMISSIVE -> STRICT for namespace legacy
- **runbooks:** legacy-billing: Owner: billing team. legacy-billing runs without an Istio sidecar and needs PERMISSIVE mTLS until its migration. Config changes may be rolled back by on-call.

