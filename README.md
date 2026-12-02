# scripts

Collection of operational scripts. **One directory per script / solution**, each with its
own `README.md` (purpose, usage, pitfalls). This file is the index.

| Directory | Purpose |
|---|---|
| [`docker-overlay2-reconcile/`](docker-overlay2-reconcile/) | `--whois`: map an overlay2 path (e.g. from a security scanner) to the image/container that owns it. Find and quarantine Docker `overlay2` layers that belong to non-existent containers or unreferenced images – the stuff `docker system prune` cannot see. Dry-run + `--apply` with quarantine and `RESTORE.sh`. |

## Conventions

- Scripts, variables, comments and log messages in **English**.
- Header comment lists the steps the script performs.
- Destructive scripts have a **dry-run** default and an explicit `--apply`; they move to a
  quarantine directory instead of deleting.
- Run artefacts (reports, lists) go to an `audit/` directory next to the script – it is
  git-ignored.
