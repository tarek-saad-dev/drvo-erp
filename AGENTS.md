# DRVO Tech engineering requirements — DRVO ERP

- Inspect existing architecture before changes; prefer lightweight, maintainable implementations and avoid redundant services, files and dependencies.
- Build on GitHub-hosted CI, not the shared VPS. Use reproducible lockfiles and self-contained releases.
- After a successful deployment, verify both managed service health checks, database connectivity and applicable application smoke tests. Record disk usage before and after; clean failed builds and obsolete artifacts.
- Retain the active release and a verified rollback predecessor while offsite rollback is unavailable. Reduce to a single active local release only after an independently tested external recovery method exists. Use the existing deployment lock and root-approved retention procedure; never remove in-use or unknown paths.
- Never delete production data, SQL data/log files, credentials, uploads, sessions or the only recovery copy. Never perform destructive database maintenance without explicit authorization.
- Give temporary environments and backup artifacts explicit purpose, owner and expiration. Verify offsite restore and the complete recovery chain before local backup deletion. No recurring unbounded backup or cache accumulation.
- Do not modify the unrelated clinics staging service or other shared VPS projects as part of ERP deployment.
- Fix recurring storage problems in deployment automation rather than relying on manual cleanup. Fail closed on uncertain dependencies. Report verification evidence, remaining blockers and actual results; never claim a deployment or cleanup succeeded without evidence.
