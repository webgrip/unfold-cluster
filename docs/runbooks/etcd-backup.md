# etcd backup

The CronJob `etcd-backup/etcd-backup` takes a snapshot of etcd every six hours through the Talos API, encrypts it with age and writes it to the bucket `unfold-cluster-etcd` on garage-fsn1. The workflow `etcd-backup-check` restores the newest snapshot every day at 07:40 UTC.

## What tells you it stopped

| Signal | Says |
| --- | --- |
| `UnfoldEtcdBackupStale` | no run succeeded for 7 hours |
| `etcd-backup-check`, step "Download the newest snapshot and refuse a stale one" | the newest snapshot in the bucket is older than 7 hours |
| `etcd-backup-check`, step "Refuse a bucket with less than a day of room left" | fewer than four more snapshots fit under the bucket's quota |

The alert needs the cluster's own metrics. The workflow does not, so believe the workflow when the two disagree.

## Find the cause

Run the `infra` workflow with `diagnose`. It prints the failed Jobs with their reason, the events in `etcd-backup`, the last log lines of the failed pod, and for each control plane the size of the etcd database, its alarms and its log.

A failed run leaves its pods behind, because the Job uses `restartPolicy: Never`. With `OnFailure` Kubernetes deletes the pod, and its log, when the Job gives up. Kubernetes keeps the last three failed Jobs.

## The bucket is full

Garage refuses new objects once a bucket reaches its quota, and deletes still work. The quota is 5 GiB. It is declared in homelab-cluster's `garage-fsn1/state.yaml` and only its owner can change it; `QUOTA_MIB` in the workflow repeats it, so change both together. The lifecycle rule expires snapshots after 30 days, which is about 120 snapshots, so the quota is reached when a snapshot averages more than 42 MiB.

Two ways out:

- Keep fewer days: lower the default of `EXPIRE_DAYS` in `scripts/set-etcd-backup-lifecycle.sh`. Every `infra` apply sends the rule, and Garage expires objects once a day, at midnight UTC. Expired snapshots cannot be recovered.
- Raise the quota in homelab-cluster and run `just garage-offsite-apply` there.

RFC 0001 moves the snapshots to [Hetzner Object Storage](../rfc/0001-security-architecture.md#object-storage), after which neither the quota nor the homelab matters here.
