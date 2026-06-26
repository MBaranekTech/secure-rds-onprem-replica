# Runbook: Enable TLS on AWS RDS → On-Prem Replication Channel

**Purpose:** Encrypt the replication stream from a production AWS RDS instance to a local on-premise replica (TLS), and verify the server's identity against the RDS CA.

**Applies to:**
- Source (master): AWS RDS MySQL endpoint, e.g. `<instance>.<id>.eu-central-1.rds.amazonaws.com:3306`
- Target (replica): local MySQL 8.0+
- Replication user: `repl`

**Starting state:** `Source_SSL_Allowed: No` — replication runs unencrypted over the public internet.

**Target state:** `Source_SSL_Allowed: Yes`, `Source_SSL_Verify_Server_Cert: Yes`, replication running without interruption.

> **MySQL version note:** This runbook uses MySQL 8.0.22+ syntax (`CHANGE REPLICATION SOURCE`, `STOP/START REPLICA`). For older versions substitute: `CHANGE MASTER TO` + `MASTER_SSL*`, `STOP SLAVE` / `START SLAVE`, `SHOW SLAVE STATUS`.

---

## 0. Prerequisites & window

- Root / `sudo` shell access on the replica, plus a `mysql` client with `REPLICATION SLAVE ADMIN` / `SUPER`.
- A brief replication pause (seconds) during `STOP/START REPLICA` is expected and harmless — position is held in `mysql.slave_master_info`; the replica catches up after restart.
- Run this **BEFORE** enforcing `require_secure_transport=ON` on the RDS source. The reverse order will break the unencrypted channel.

---

## 1. Pre-check

In the `mysql` client on the replica:

```sql
SELECT VERSION();
SHOW REPLICA STATUS\G
```

Record for potential rollback:
- `Source_SSL_Allowed:` (expected `No`)
- `Replica_IO_Running:` and `Replica_SQL_Running:` (both must be `Yes`)
- `Source_Log_File:` / `Read_Source_Log_Pos:` (current position — FOR THE RECORD ONLY, do **not** put it in the command)
- `Seconds_Behind_Source:` (ideally `0`)

> If replication is already broken (`Running: No`), STOP — fix that first, then do SSL.

---

## 2. Download the RDS CA bundle (shell, root/sudo)

The global bundle contains all current RDS CAs and is valid for decades.

```bash
sudo wget https://truststore.pki.rds.amazonaws.com/global/global-bundle.pem \
  -O /etc/mysql/rds-global-bundle.pem
```

Region-specific alternative (eu-central-1):

```bash
sudo wget https://truststore.pki.rds.amazonaws.com/eu-central-1/eu-central-1-bundle.pem \
  -O /etc/mysql/rds-global-bundle.pem
```

If `wget` is blocked by egress rules, download on a host with access and transfer via `scp`, or try `curl -sS <url> -o <dest>`.

---

## 3. Validate the file and permissions

```bash
sudo head -1 /etc/mysql/rds-global-bundle.pem        # expect: -----BEGIN CERTIFICATE-----
grep -c "BEGIN CERTIFICATE" /etc/mysql/rds-global-bundle.pem   # expect > 1
sudo chown mysql:mysql /etc/mysql/rds-global-bundle.pem
sudo chmod 644 /etc/mysql/rds-global-bundle.pem
sudo ls -l /etc/mysql/rds-global-bundle.pem
```

> **AppArmor/SELinux:** If `mysqld` is confined and `/etc/mysql/` is not readable, move the cert under `/var/lib/mysql/` (always allowed) and adjust the path in step 4.

---

## 4. Enable TLS on the replication channel (mysql client)

```sql
STOP REPLICA;

CHANGE REPLICATION SOURCE TO
  SOURCE_SSL = 1,
  SOURCE_SSL_CA = '/etc/mysql/rds-global-bundle.pem',
  SOURCE_SSL_VERIFY_SERVER_CERT = 1;

START REPLICA;
```

> **Important:** Specify ONLY the SSL parameters. Do NOT pass binlog file/position (`SOURCE_LOG_FILE` / `SOURCE_LOG_POS`) — `CHANGE REPLICATION SOURCE TO` only changes the named parameters; the position is preserved. Setting a position manually would break replication (skipped/duplicate transactions).
>
> A client certificate (`SOURCE_SSL_CERT` / `SOURCE_SSL_KEY`) is NOT needed — the replica is the TLS client and verifies the server against the CA. A client cert is only required for mutual TLS (`repl` with `REQUIRE X509`).

---

## 5. Verify (post-check)

```sql
SHOW REPLICA STATUS\G
```

Acceptance criteria — ALL must hold:

| Field | Expected |
|---|---|
| `Source_SSL_Allowed` | `Yes` |
| `Source_SSL_Verify_Server_Cert` | `Yes` |
| `Source_SSL_CA_File` | `/etc/mysql/rds-global-bundle.pem` |
| `Replica_IO_Running` | `Yes` |
| `Replica_SQL_Running` | `Yes` |
| `Last_IO_Error` | (empty) |
| `Last_IO_Errno` | `0` |
| `Seconds_Behind_Source` | `0` after catch-up |

> If `Replica_IO_Running: Connecting`/`No` with a message in `Last_IO_Error` → the channel did not come up over TLS. Go to Troubleshooting; do NOT proceed to enforcement on RDS.

---

## 6. (Follow-up — separate) Enforce TLS on the RDS source

Once step 5 is green, TLS can be enforced on the source so nothing connects in plaintext:

- **Globally:** set `require_secure_transport = ON` in the parameter group (value `ON`, NOT `1`); the parameter group must be attached to the instance.
- **Replication user only:** on the source, `ALTER USER 'repl'@'%' REQUIRE SSL;`

> Not part of this replica runbook — perform only after confirmed working TLS replication. After enforcing, verify `Replica_IO_Running` stays `Yes`.

---

## 7. Rollback

If the channel fails after step 4 and service must be restored quickly (temporarily accepting an unencrypted channel):

```sql
STOP REPLICA;
CHANGE REPLICATION SOURCE TO
  SOURCE_SSL = 0,
  SOURCE_SSL_VERIFY_SERVER_CERT = 0;
START REPLICA;
SHOW REPLICA STATUS\G   -- confirm Replica_IO_Running: Yes
```

> Emergency step, not the target state. Restore service, find the root cause (Troubleshooting), then re-enable TLS.

---

## 8. Troubleshooting

**`Last_IO_Error: ... SSL certificate verification` / hostname mismatch**
- You connect to the RDS endpoint (`...rds.amazonaws.com`) — usually passes with the global bundle. If not, ensure `SOURCE_HOST` matches the cert hostname (a CNAME/IP instead of the endpoint causes a mismatch).
- Temporary compromise: `SOURCE_SSL_VERIFY_SERVER_CERT = 0` (encrypts but does not verify identity — better than plaintext, not the target state).

**`Last_IO_Error: ... could not open SSL CA` / cannot read file**
- Wrong path or permissions → recheck step 3.
- AppArmor/SELinux blocking reads → `dmesg | grep -i apparmor` or `/var/log/audit/audit.log`; move the cert under `/var/lib/mysql/` and update `SOURCE_SSL_CA`.

**Bundle downloaded as HTML/empty**
- `head -1` does not show `-----BEGIN CERTIFICATE-----` → egress issue; download elsewhere and transfer.

**Replication breaks after enforcing `require_secure_transport=ON`**
- The source rejects the unencrypted channel — meaning step 4/5 wasn't actually active. Set `require_secure_transport=OFF`, fix TLS on the replica, then re-enable.

---

## 9. Maintenance / certificate lifecycle

- **CA bundle on replica:** effectively maintenance-free. Current RDS CAs last decades (rsa2048-g1 ≈ 2061, rsa4096/ecc384-g1 ≈ 2121). Re-download only when AWS issues a new CA generation.
- **RDS server certificate:** auto-rotated by AWS (~1 year on engines supporting rotation without restart). Since the replica verifies against the CA, rotation does not break the channel — no action.
- **Legacy `rds-ca-2019`:** expired 2024-08-22 and is NOT auto-rotated. Check the source CA:

  ```bash
  aws rds describe-db-instances \
    --db-instance-identifier <your-instance> \
    --query 'DBInstances[].CACertificateIdentifier'
  ```

  Expected `rds-ca-rsa2048-g1`. If `rds-ca-2019`, migrate:

  ```bash
  aws rds modify-db-instance \
    --db-instance-identifier <your-instance> \
    --ca-certificate-identifier rds-ca-rsa2048-g1 \
    --apply-immediately
  ```

---

## Appendix: Checklist

- [ ] Pre-check: replication running, baseline recorded
- [ ] CA bundle downloaded to `/etc/mysql/rds-global-bundle.pem`
- [ ] `head -1` shows `-----BEGIN CERTIFICATE-----`
- [ ] Ownership `mysql:mysql`, mode `644`
- [ ] `CHANGE REPLICATION SOURCE` with SSL params applied (no binlog position)
- [ ] `Source_SSL_Allowed: Yes` + `Source_SSL_Verify_Server_Cert: Yes`
- [ ] `Replica_IO_Running: Yes` + `Replica_SQL_Running: Yes`, `Last_IO_Error` empty
- [ ] `Seconds_Behind_Source` caught up to `0`
- [ ] Source CA verified (not `rds-ca-2019`)
- [ ] (Follow-up) `require_secure_transport=ON` on the source — after confirming the above
