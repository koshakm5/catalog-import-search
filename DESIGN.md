# Design: catalog import and search on AWS

Frankfurt (eu-central-1), three zones; backup copies in Ireland (eu-west-1). List prices of 2026-12-20. "Assumed" marks my own values.

## 1. Numbers

| What | Value |
|---|---|
| Search index | 60M x 4 KB = 240 GB per copy in 9 shards; three copies x 1.45 overhead = 1,050 GB, provisioned twice for reindexing |
| Vectors in memory | 384 dimensions at 1 byte (assumed): 34 GB per copy |
| Normal day | 4M changes = 46/s on average; burst of 500k in 15 minutes (assumed) = 556/s |
| Peak night | 36M in 10 h = 1,000/s needed; built for 2,000/s, so a failed night can be rerun |
| Embeddings | normal day 400k = 17 GPU-minutes; peak night 3.6M = 2.5 GPU-hours; all 60M = 42 GPU-hours |
| Files | 200 GB per normal day (assumed: suppliers resend unchanged records); 7 TB over 35 days; ceiling 1,000 x 5 GB = 5 TB a night |
| Article store | 60M x 5.5 KB (document plus vector) = 330 GB |
| Search | 100 searches/s, p95 300 ms: 900 shard queries/s x 10 ms CPU (assumed) = 9 of 32 active vCPUs; 99.9% allows 43 minutes down per month |

The 15 minutes for the largest file (5 GB, about 1M records): 2 for queue and pod start, 8 parsing at 2,000 records/s (assumed), 1 for indexing and refresh, 4 spare.

## 2. Architecture

```mermaid
flowchart LR
  SUP["Suppliers"] -->|"SFTP"| TF["AWS Transfer Family"]
  SUP -->|"HTTPS: ask for upload URLs"| UP
  SUP -->|"HTTPS: presigned file parts"| S3
  BUY["Buyers"] --> ALB["Load balancer + WAF"] --> API

  subgraph EKS["EKS: stateless workloads on Karpenter nodes"]
    UP["Upload API"]
    PAR["Parser jobs<br/>KEDA ScaledJob on queue depth"]
    EMB["Embedding worker<br/>one reserved GPU"]
    IDX["Indexers<br/>KEDA on Kafka lag, Spot"]
    API["Search API"]
  end

  TF --> S3[("S3 landing bucket<br/>versioned, locked, KMS")]
  S3 -->|"object created"| SQS["SQS file queue"]
  SQS -.->|"after 5 failures"| DLQ["Dead-letter queue"]
  SQS --> PAR
  PAR --> PG[("PostgreSQL, RDS Multi-AZ<br/>articles, vectors, file ledger, outbox")]
  PG -->|"outbox"| KAF["Kafka, MSK<br/>article changes"]
  KAF -->|"new text"| EMB
  EMB --> PG
  KAF --> IDX
  IDX --> OS[("OpenSearch Service<br/>three zones with standby")]
  API --> OS
  S3 -.->|"replica"| DR[("eu-west-1<br/>file replica, database snapshots")]
  PG -.->|"snapshots"| DR
```

1. **Intake.** SFTP ends at AWS Transfer Family (no hosts to patch); HTTPS uploads use presigned multipart URLs from a small upload API. Both write to one S3 bucket. A file is accepted when S3 confirms the complete object; only then does the supplier see success. Versioning and a 7-day Object Lock stop every supplier, workload and engineer role from deleting or overwriting it.
2. **Parsing.** S3 notifies SQS. One parser job per file streams it, compares record hashes with PostgreSQL and writes changed articles. The change notice goes into an outbox table in the same transaction, so a crash between database and Kafka cannot drop a change.
3. **Stream.** Kafka carries article ID and version, not documents. Changes with new text go to a separate topic for the embedding worker first; the vector is stored in PostgreSQL.
4. **Indexing.** Indexers read the current row and write it to OpenSearch with the row version as document version, so replays and reordering are harmless.
5. **Search.** A stateless API queries OpenSearch.

## 3. Decisions

**OpenSearch Service, not Elasticsearch on EKS.** Search is the largest stateful system and has the only availability target. A managed domain gives two people zone failover, hourly snapshots and upgrades, and keeps search independent of the cluster that runs the import. Three zones with standby: 99.99% SLA, one third idle. The price: OpenSearch forked from Elasticsearch 7.10, so application queries need a compatibility check. Assumed: no Elasticsearch cluster is already paid for.

**SQS for files, Kafka (MSK) for changes.** A file is one long task: it needs its own retry counter, an extendable timeout and a dead-letter queue. A Kafka consumer busy for 8 minutes with one message exceeds `max.poll.interval.ms` (default 5 minutes) and stalls its partition. Article changes are a stream: two consumer groups, replay after an index restore, lag as scaling signal.

**PostgreSQL (RDS Multi-AZ), not MongoDB.** One transactional store holds file ledger, articles, vectors and outbox; the index can always be rebuilt from it. A second database type is a second thing to patch, back up and restore.

**EKS, Karpenter, KEDA: stateless work only.** Parsers are a KEDA ScaledJob on queue depth: one job per file, never killed by scale-in. Indexers are a Deployment scaled on Kafka lag, on Spot.

**One GPU, always on.** A g6.xlarge under a Capacity Reservation and Savings Plan. Scale-to-zero is rejected: on-demand GPU capacity may not come back, and a reserved GPU costs the same idle. If the node dies, Karpenter may take g5 or g4dn in any zone.

## 4. Scale

**At the peak** PostgreSQL is the first limit: 2,000 upserts/s on an instance sized for normal days. The peak night is therefore a planned change: more database and indexer capacity the day before, back afterwards. Second is search latency under heavy indexing: indexer replicas are capped at a load-tested level and changes wait in Kafka.

**At ten times the articles** search breaks first. 600M articles are 2.4 TB per copy and 340 GB of vectors in memory; 9 shards must become about 90, which means a full reindex behind an alias, and vectors move to disk-based mode.

**A tenfold peak night** (10,000 changes/s) hits PostgreSQL writes again: a larger instance first, then partitioning by supplier. The topic starts with 24 partitions, because KEDA cannot run more consumers than partitions. Embeddings need 25 GPU-hours: three GPUs for one night, reserved ahead because the date is known.

Tenfold search traffic only adds data nodes and API pods.

## 5. Reliability

- **Zone loss.** Search fails over in under a minute, RDS in 60 to 120 seconds; Kafka keeps three replicas, two in sync. RPO 0.
- **Accepted file.** Versioned, locked, replicated to eu-west-1. Its event waits in SQS up to 7 days; after 5 failed parses it moves to the dead-letter queue. Every 5 minutes a job compares bucket and file ledger and re-queues anything missed. RPO 0 in-region.
- **Database damage.** Point-in-time recovery: RPO 5 minutes, RTO about 2 hours (assumed; measured by a monthly restore test). Snapshots are copied to eu-west-1.
- **Index lost or corrupt.** Restore the hourly snapshot, replay Kafka from that hour (72 hours retained). Worst case: rebuild from PostgreSQL, 60M at 5,000/s (assumed) = 3.3 hours. Mapping changes go to a new index; rollback moves the alias back.
- **GPU lost.** Only the 10% with new text wait in Kafka.
- **Deploy and roll back.** Applications: ArgoCD from Git, rollback by Git revert. Terraform: plan on the pull request; on main a fresh plan is saved, approved in a protected environment and applied unchanged; state in S3 with locking.
- **Region loss.** No warm second region: an accepted risk at 99.9%. Copies in eu-west-1 are asynchronous: the newest uploads may be missing; Terraform rebuilds in about a day.

## 6. Security and compliance

- **EU only.** Two EU regions; an organization policy denies all others.
- **Encryption.** Customer-managed KMS keys per store, TLS or SSH on every hop. The bucket refuses plain HTTP and foreign keys.
- **Access.** A supplier sees only its own folder. Each workload has its own IAM role bound to one service account (EKS Pod Identity). People use SSO with short sessions. CI uses GitHub OIDC: a read-only role for plans, apply only from main. No long-lived keys.
- **Prices.** OpenSearch accepts only the indexers and the search API, which applies the buyer's filter.
- **Personal data.** Raw files and backups expire within 35 days. Erasure requests run against PostgreSQL, the index and, with a separately logged role, both buckets: that is why the lock mode is GOVERNANCE. Logs carry IDs, not content.
- **ISO 27001 evidence.** Every change is a reviewed pull request. CloudTrail, S3 access logs and database audit logs reach a separate log account under Object Lock. Restore tests and quarterly access reviews leave records.
- **Network.** Private subnets and VPC endpoints; only the load balancer (with WAF) and the SFTP endpoint face the internet.

## 7. Operations

Two engineers alternate on-call, so only three alerts page, all on symptoms:

1. search availability or p95 burning the monthly budget;
2. freshness: the oldest unparsed file or unindexed change is older than 10 minutes (peak night: projected finish past 10 hours);
3. a synthetic supplier that uploads by SFTP and HTTPS every 5 minutes and searches for its article.

Everything else (dead-letter queue not empty, disk above 70%, cost anomaly) is a ticket. An external heartbeat watches Prometheus.

Every month: review the automated restore test, merge update pull requests (EKS, add-ons, node images, providers), let service patches run in maintenance windows, check cost and capacity trends.

## 8. Cost

USD per month, on demand, 730 hours.

| Item | Cost |
|---|---|
| OpenSearch: 3 x r7g.4xlarge, 3 managers, 2,100 GB | 4,420 |
| RDS PostgreSQL db.r7g.xlarge Multi-AZ, 600 GB, backups | 1,050 |
| EKS: control plane, 3 x m7g.xlarge, Spot workers | 750 |
| GPU node g6.xlarge | 730 |
| MSK: 3 x kafka.m7g.large | 570 |
| File intake: S3 7 TB with replica, Transfer Family | 800 |
| Network, logs, keys, security services | 490 |
| **Total** | **8,810** |

Top three: search (50%), EKS compute with the GPU (17%), PostgreSQL (12%).

To reduce:

- One-year commitments on search, database, baseline nodes and GPU: about 7,100 in total.
- Give up the search standby and use disk-based vectors: 3 x r7g.2xlarge, about 1,900 less, but the SLA drops to 99.9% and latency needs proof.
