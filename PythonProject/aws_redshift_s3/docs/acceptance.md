# Deployment acceptance checklist

Run in an isolated nonproduction AWS environment with representative data before
promotion. Offline unit tests check orchestration logic, not Redshift semantics,
actual IAM authorization, restores, service quotas, or production capacity.

| Scenario | Required outcome |
|---|---|
| Bootstrap twice | Both runs succeed without dropping data |
| First sample shard | One history record; expected fact-line count and net revenue |
| Duplicate S3/SQS delivery | No duplicate facts or successful-history rows |
| Overwrite same source key | New version has a different batch identity; exact version is loaded |
| Newer order-line correction | Quantity/price/discount change once; net revenue reconciles |
| Older correction arrives late | Current line and dimension attributes do not regress |
| Conflicting equal-timestamp snapshots | Explicit rejection according to model conflict rules |
| Invalid quantity, missing key, negative price, excess discount | Entire transaction fails; no partial dimensions/facts/history |
| Missing COPY object or KMS denial | Workflow fails with actionable error; no success ledger |
| Dispatcher throttling | SQS message retries; other successful messages are acknowledged |
| Poison source notification | DLQ receives it after bounded retries; alert is delivered |
| Failed load replay | New statement attempt; correct ledger identity retained |
| Replay after successful commit | No double application, including after execution-name retention |
| Long-running SQL | Lambda exits promptly; workflow polls to a terminal state |
| Workflow timeout | Incident procedure finds/cancels any remaining SQL before replay |
| Reporting identity | Can read permitted views; cannot modify warehouse or read master secret |
| Private SQL endpoint | No public ingress; approved BI/private path works with TLS |
| Node/slice skew | Within agreed threshold on real customer distributions |
| Concurrent BI and loads | Meets latency/freshness/throughput SLOs without excessive spills |
| Maintenance under load | Bounded impact and correct totals after VACUUM/ANALYZE |
| Snapshot restore | Measured RPO/RTO; restored data, roles, COPY, and BI verified |
| Retention boundary | Sources for unresolved incidents and required history are not expired |

Save execution ARNs, statement IDs, data sizes, reconciliation totals, plans,
cluster sizing, WLM configuration, latency percentiles, throughput, and cost in
your organization's release evidence. Use synthetic data, not personal records,
for development examples.
