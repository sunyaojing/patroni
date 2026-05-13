# etcd-failover.sh

A small Bash helper that triggers a Patroni manual failover or
switchover by writing the `failover` key directly into etcd through its
REST API. Useful when you want to fail over from a script or CI step
without installing `patronictl` on the calling host.

## What it writes

Patroni stores manual failover/switchover requests at:

```
/<namespace>/<scope>/failover
```

with a JSON value such as:

```json
{"leader":"node1","member":"node2","scheduled_at":"2026-05-13T03:00:00+00:00"}
```

This script builds that document for you and `PUT`s it through the etcd
v2 (`/v2/keys/...`) or v3 (`/v3/kv/put`) HTTP API using `curl`.

## Requirements

* `bash` 4+
* `curl`
* `base64` (only required for the v3 API)

## Quick start

```bash
# Failover — promote node2, no constraint on current leader
./etcd-failover.sh \
    --endpoint http://etcd:2379 \
    --scope my-cluster \
    --candidate node2

# Switchover — fail from node1 to node2 only if node1 is leader
./etcd-failover.sh \
    --endpoint http://etcd:2379 \
    --scope my-cluster \
    --leader node1 --candidate node2

# Scheduled switchover over TLS + basic auth (etcd v3)
./etcd-failover.sh \
    --api-version v3 \
    --endpoint https://etcd:2379 \
    --ca-cert /etc/ssl/etcd-ca.pem \
    --user root --password s3cret \
    --scope my-cluster \
    --leader node1 --candidate node2 \
    --scheduled-at 2026-05-13T03:00:00+00:00

# Cancel any pending request
./etcd-failover.sh \
    --endpoint http://etcd:2379 \
    --scope my-cluster --delete
```

Run `./etcd-failover.sh --help` for the full list of options.

## Notes

* `--scope` must match the `scope` value in `patroni.yml`.
* `--namespace` defaults to `service`, matching Patroni's default.
* If you supply multiple endpoints (comma-separated), the script tries
  each one in order and stops at the first 2xx response.
* The script does **not** validate that the candidate is actually a
  member of the cluster — Patroni performs that check itself when it
  picks up the new key, and will simply ignore an invalid request.
