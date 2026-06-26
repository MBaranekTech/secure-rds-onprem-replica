# Secure RDS → On-Prem Replica (TLS)

> **Encrypting MySQL replication from AWS RDS to an on-premise replica — because `mysql_native_password` is not encryption.**

A practical playbook for hardening a hybrid-cloud database topology: production sits on **AWS RDS**, a **local on-premise server** runs as a read replica, and the binlog stream travels across the **public internet**. This repo documents the common silent failure — replication running in **plaintext** despite SSL being "available" — and the steps to fix it.

**Topics / keywords:** `aws` · `rds` · `mysql` · `mariadb` · `database-replication` · `tls` · `ssl` · `encryption-in-transit` · `on-premise` · `hybrid-cloud` · `database-security` · `devops` · `sre` · `runbook` · `binlog` · `require-secure-transport`

---

## The Problem

A widespread misconception conflates two **orthogonal** concepts:

| Concept | What it controls | Example values |
|---|---|---|
| **Authentication plugin** | *How* the client proves its password during handshake | `mysql_native_password`, `caching_sha2_password` |
| **Transport encryption (TLS)** | *Whether* the connection itself is encrypted on the wire | on / off, cipher suite |

Using `mysql_native_password` says **nothing** about whether traffic is encrypted. You can run `native_password` over a fully encrypted TLS tunnel, or `caching_sha2_password` in cleartext. They are independent.

The danger in a hybrid topology:

- AWS RDS **allows both encrypted and unencrypted connections by default**.
- A replica that connects without explicitly requesting TLS will silently fall back to **plaintext**.
- With **public access + IP whitelisting**, that plaintext binlog stream — including data and, at handshake, credentials — crosses the **public internet** readable by anyone on the path.

The tell-tale sign on the replica:

```sql
SHOW REPLICA STATUS\G
-- Source_SSL_Allowed: No   <-- replication is NOT encrypted
```

```sql
SHOW STATUS LIKE 'Ssl_cipher';
-- empty value             <-- this session is NOT encrypted
```

---

## The Topology

```
            ┌──────────────────────────────┐
            │        AWS (eu-central-1)     │
            │  ┌────────────────────────┐   │
            │  │  RDS MySQL (Source)     │   │
            │  │  public endpoint        │   │
            │  └───────────┬────────────┘   │
            └──────────────┼────────────────┘
                           │  binlog stream
                           │  (public internet)
          ════════════════ │ ════════════════  ◀── must be TLS-encrypted
                           │
            ┌──────────────▼────────────────┐
            │     On-Premise data center     │
            │  ┌────────────────────────┐    │
            │  │  MySQL Replica          │    │
            │  │  (verifies RDS via CA)  │    │
            │  └────────────────────────┘    │
            └────────────────────────────────┘
```

- **RDS = TLS server.** Holds a server certificate, managed and auto-rotated by AWS. Nothing to install.
- **On-prem replica = TLS client.** Needs only the **RDS CA bundle** to verify the server. No client certificate required (unless the source enforces mutual TLS via `REQUIRE X509`).

---

## The Fix (in short)

1. **Download the RDS CA bundle** onto the on-prem replica (valid for decades; effectively maintenance-free).
2. **Enable TLS on the replication channel** with server-certificate verification.
3. **Verify** `Source_SSL_Allowed: Yes` and that replication still runs.
4. **(Then, separately)** enforce TLS on the RDS source via `require_secure_transport=ON`.

Full step-by-step with pre-checks, rollback, and troubleshooting:
→ [`docs/runbook-enable-tls.md`](docs/runbook-enable-tls.md)

Quick verification helper:
→ [`scripts/verify-replication-tls.sh`](scripts/verify-replication-tls.sh)

```sql
-- The essence, on the replica (MySQL 8.0.22+):
STOP REPLICA;
CHANGE REPLICATION SOURCE TO
  SOURCE_SSL = 1,
  SOURCE_SSL_CA = '/etc/mysql/rds-global-bundle.pem',
  SOURCE_SSL_VERIFY_SERVER_CERT = 1;
START REPLICA;
```

> **Order matters:** encrypt the replica channel *first*, confirm it works, *then* enforce `require_secure_transport` on the source. Reversing this stops replication.

---

## Why It Matters

- **Confidentiality.** Plaintext replication exposes every row and statement — and handshake credentials — to anyone able to observe the network path.
- **Compliance.** Encryption in transit is a baseline requirement under GDPR, PCI-DSS, SOC 2, ISO 27001. A cleartext cross-internet DB stream is an audit finding.
- **Defense in depth.** IP whitelisting controls *who* can connect; it does **not** protect the data *in transit*. TLS is the layer that does.
- **It's nearly free.** No client cert, no app changes, no measurable performance cost — and the CA bundle is good for decades.

---

## Certificate Lifecycle (don't get caught out)

| Layer | Who manages it | Cadence |
|---|---|---|
| **CA bundle** on replica | You (download once) | ~Decades (rsa2048-g1 ≈ 2061; rsa4096/ecc384-g1 ≈ 2121) |
| **RDS server certificate** | AWS (automatic) | ~1 year, rotated automatically, signed by the same CA |
| **Legacy `rds-ca-2019`** | ⚠️ You — **expired 2024-08-22**, NOT auto-rotated | One-time migration to `rds-ca-rsa2048-g1` |

Check which CA your RDS instance uses:

```bash
aws rds describe-db-instances \
  --db-instance-identifier <your-instance> \
  --query 'DBInstances[].CACertificateIdentifier'
```

If it returns `rds-ca-2019`, migrate to `rds-ca-rsa2048-g1` (same RSA2048/SHA256 config — best compatibility).

---

## Repository Layout

```
secure-rds-onprem-replica/
├── README.md                      # this file
├── LICENSE
├── .gitignore
├── docs/
│   └── runbook-enable-tls.md      # full operational runbook
└── scripts/
    └── verify-replication-tls.sh  # one-shot TLS / replication health check
```

---

## Scope & Disclaimer

This material is operational guidance, not a turnkey solution — review and test in a staging environment before touching production. Engine versions and AWS behavior change over time; verify current details against the [official RDS SSL/TLS documentation](https://docs.aws.amazon.com/AmazonRDS/latest/UserGuide/UsingWithRDS.SSL.html). Syntax shown targets MySQL 8.0.22+; for older versions use the `MASTER_*` / `SLAVE` equivalents.

## License

MIT — see [`LICENSE`](LICENSE).
