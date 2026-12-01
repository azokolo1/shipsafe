# M7D live session: canary deploys and alarm-based rollback

Session evidence for ADR-0008. Filled in after the session from the logs in `~/m7d/`.

## 1. Up
## 2. Faulty canary (hand-registered revision, FAULT_JOBS_5XX_RATE=0.5)
## 3. Good canary through the pipeline (also the FAULT_* inheritance check)
## 4. Down and leftover checks
