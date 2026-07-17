# Changelog

## 1.0.0 (2026-07-16)

Initial release.

- Server installer: read-only package share, low-privilege share account,
  firewall rules, queue manifest publisher task, generated one-line join
  command for workstations.
- Client setup: Point and Print trust scoped to the one server, staged
  driver package install (INF and raw modes), reconcile task registration.
- Reconciler: adds new queues, removes retired ones, dedupes name/IP
  duplicates, purges connections to retired servers, optional default
  printer rule, per-user log.
- Driver package exporter for drivers that Point and Print cannot deliver.
- Uninstallers for both server and client.
