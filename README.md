# Automatic deployment rollback on health check failure
 
Individual DevOps project. A small HTTP application exists in two versions. A GitHub Actions workflow deploys the new version, monitors its health check and, if the check fails, rolls back to the previous version automatically, with no manual command or click.
 
Everything runs locally: the application runs in Docker on my own computer, and the workflow runs on a self-hosted GitHub Actions runner on the same computer. GitHub stores only the repository and the workflow files. No hosting or cloud services are used.
 
## Contents
 
1. [Application versions](#1-application-versions)
2. [Architecture](#2-architecture)
3. [Repository structure](#3-repository-structure)
4. [Health check configuration](#4-health-check-configuration)
5. [Rollback rule](#5-rollback-rule)
6. [Workflow: who decides and who rolls back](#6-workflow-who-decides-and-who-rolls-back)
7. [How to run](#7-how-to-run)
8. [Evidence](#8-evidence)
9. [Measurements](#9-measurements)
10. [Analysis](#10-analysis)
11. [Problems and fixes](#11-problems-and-fixes)
12. [Safety and limitations](#12-safety-and-limitations)
 
## 1. Application versions
 
The application is written in Python with Flask and listens on port 8080.
 
| Endpoint | v1 (stable) | v2 (new) |
|---|---|---|
| `/` | `200`, `{"version":"v1"}` | `200`, `{"version":"v2"}` |
| `/health` | `200`, `{"status":"ok","version":"v1"}` | `200` while healthy, `503` after `/fail` |
| `/fail` | does not exist, `404` | sets internal state `healthy = False` |
 
`/fail` changes the application's internal state, so the health check reflects a real failure rather than a fake response. The state stays broken until the container is replaced.
 
Versions are fixed in two ways:
 
- Docker image tags: `app:v1`, `app:v2`
- Git tags: `v1`, `v2`
 
## 2. Architecture
 
```mermaid
flowchart LR
    Dev[Developer] -- "Run workflow (v2)" --> GH[GitHub repository<br/>.github/workflows/deploy.yml]
    GH -- job --> Runner[Self-hosted runner<br/>on local computer]
    subgraph Local computer
        Runner -- docker run / rm --> Docker[(Docker<br/>app:v1, app:v2)]
        Docker --> App[Container 'app'<br/>localhost:8080]
        Runner -- "curl /health every 2s" --> App
    end
    Dev -. "curl /fail (simulated defect)" .-> App
```
 
Deployment flow:
 
```mermaid
flowchart TD
    A[Save last known good<br/>image of running container] --> B[Deploy new version<br/>replace container]
    B --> C[Health check monitoring<br/>initial delay 5s, check every 2s]
    C -- "120s window passed,<br/>no 3 failures in a row" --> D[Success: new version stays]
    C -- "3 consecutive failures<br/>exit 1" --> E["Rollback step<br/>if: failure()"]
    E --> F[Start last known good image]
    F --> G[Verify /health = 200 and /fail = 404]
    G --> H[Run marked as failed release<br/>with successful recovery]
```
 
## 3. Repository structure
 
| File or folder | Purpose |
|---|---|
| `app.py` | Application code (v1 at tag `v1`, v2 at tag `v2`) |
| `requirements.txt` | Python dependency (Flask) |
| `Dockerfile` | Image build and Docker `HEALTHCHECK` |
| `.dockerignore` | Keeps `.venv` and `.git` out of the image |
| `scripts/monitor.sh` | Health check monitoring, makes the rollback decision |
| `.github/workflows/deploy.yml` | Deployment workflow with automatic rollback |
| `docs/screenshots/` | Evidence screenshots |
 
## 4. Health check configuration
 
| Parameter | Value | Where |
|---|---|---|
| Endpoint | `GET /health` | `monitor.sh`, `Dockerfile` |
| Initial delay | 5 s | `INITIAL_DELAY` |
| Check interval | 2 s | `INTERVAL` |
| Timeout of one check | 2 s | `TIMEOUT` (`curl --max-time`) |
| Failure threshold | 3 consecutive failures | `THRESHOLD` |
| Monitoring window | 120 s | `WINDOW` |
| Step timeout | 3 min | `timeout-minutes` in workflow |
 
**Why this measures readiness and not just a running process.** A running container only means the Python process exists. `/health` returns `200` only when the application actually answers HTTP requests and its internal state is healthy. After `/fail` the process is still running, yet `/health` returns `503`, and the check catches it.
 
**Why normal startup does not cause a false rollback.** Flask starts in about 1–2 seconds. The 5 second initial delay covers it. In addition, the counter needs 3 failures in a row and resets on every success, so a single slow response during startup cannot trigger a rollback.
 
**Docker `HEALTHCHECK`** in the `Dockerfile` (interval 5 s, timeout 2 s, start period 5 s, 3 retries) only marks the container as `healthy` or `unhealthy` in `docker ps`. It does not roll anything back.
 
## 5. Rollback rule
 
A health check counts as failed when:
 
- `/health` returns any code other than `200` (for example `503`),
- the request takes longer than 2 seconds (timeout),
- the endpoint is unreachable (`curl` returns `000`).
 
**Rollback happens after 3 consecutive failed checks within the 120 second monitoring window.**
 
Why a threshold of 3: one failure could be random (a slow response, a short hiccup). Three in a row, spaced 2 seconds apart, mean the service has been broken for at least 4 seconds, which is a confirmed failure. The cost is a short delay of about 4–6 seconds before rollback.
 
## 6. Workflow: who decides and who rolls back
 
File: `.github/workflows/deploy.yml`, triggered by `workflow_dispatch` with a `version` input (default `v2`), running on `self-hosted`.
 
| Step | Role |
|---|---|
| **Save last known good** | Reads the image of the running container with `docker inspect` and stores it in `$GITHUB_ENV` as `LKG` |
| **Deploy new version** | Removes the old container, starts `app:<version>` |
| **Health check monitoring** | Runs `monitor.sh`. **This step makes the decision:** on 3 consecutive failures it exits with code `1` and the step fails |
| **Rollback to last known good** | Runs only `if: failure()`. **This step performs the rollback:** starts the `LKG` image, waits for `/health` = `200`, checks that `/fail` returns `404` |
 
Responsibilities:
 
- **Docker `HEALTHCHECK`** shows the container status.
- **`monitor.sh`** decides that the release has failed.
- **The `failure()` step** performs the rollback.
 
**Why a Docker restart policy is not enough.** `restart: always` restarts the same container from the same image. It would bring back v2, not v1, and v2 would break again after the next `/fail`. Changing the version requires replacing the container with a different image, which only the workflow does.
 
**If the rollback itself fails** (for example, the `app:v1` image no longer exists), the rollback step cannot get `200` from `/health` within 15 seconds, prints `ROLLBACK FAILED` and exits with code `1`. The run stays red, and the full log of every step remains in the GitHub Actions run log for diagnosis. In that case manual intervention is required.
 
## 7. How to run
 
Requirements: Linux, Docker (user in the `docker` group), Git, curl.
 
**Build images**
 
```bash
git checkout v1 && docker build -t app:v1 .
git checkout v2 && docker build -t app:v2 .
git checkout main
```
 
**Start the stable version**
 
```bash
docker run -d --name app -p 8080:8080 app:v1
curl localhost:8080/health
```
 
**Set up the self-hosted runner** (once): repository Settings → Actions → Runners → New self-hosted runner → Linux, then run the `config.sh` command shown there in a separate folder outside the repository. Start it with:
 
```bash
cd ~/actions-runner && ./run.sh
```
 
**Run the deployment**: Actions → *Deploy with auto-rollback* → Run workflow → version `v2`.
 
**Simulate a defect** during the monitoring window:
 
```bash
date +%T.%N | cut -c1-12; curl -i localhost:8080/fail
```
 
**Check the result**
 
```bash
curl -i localhost:8080/health
curl -i localhost:8080/fail   # 404 means v1 is running
docker ps
```
 
## 8. Evidence
 
### Stable v1
 
v1 answers `200` on `/` and `/health`, `404` on `/fail`, the container is healthy.
 
![v1 running](docs/screenshots/docker_run_1.png)
 
Git tags `v1` and `v2`:
 
![Git tags](docs/screenshots/git_tags.png)
 
### `/fail` breaks v2, Docker only reports it
 
Manual test of v2 on port 8081: after `/fail`, `/health` returns `503`.
 
![v2 fail manual](docs/screenshots/docker_run_v2_fail_manual.png)
 
Docker marks the container `unhealthy` but does not replace it:
 
![docker ps unhealthy](docs/screenshots/docker_ps.png)
 
### Self-hosted runner
 
![Runner idle](docs/screenshots/runner_idle.png)
 
![Runner listening](docs/screenshots/run_sh.png)
 
### Successful deployment of healthy v2 (run #2)
 
All steps passed, rollback skipped:
 
![Healthy run steps](docs/screenshots/healthy_run_steps.png)
 
Monitoring log, every check `OK (200)` for the whole window:
 
![Healthy monitor log](docs/screenshots/healthy_monitor_log.png)
 
v2 is active and healthy:
 
![Healthy v2](docs/screenshots/healthy_v2_curl.png)
 
### Automatic rollback after `/fail` (run #3)
 
Starting state v1, then `/fail` called on deployed v2:
 
![Before run](docs/screenshots/fail1_after_curl.png)
 
![Fail call](docs/screenshots/fail1_curl_fail.png)
 
Last known good saved before deployment:
 
![LKG](docs/screenshots/lkg_log.png)
 
Health checks fail 3 times, threshold reached:
 
![Monitor log](docs/screenshots/fail1_monitor_log.png)
 
Rollback step starts automatically, v1 is back, `/fail` returns `404`:
 
![Rollback log](docs/screenshots/fail1_rollback_log.png)
 
Monitoring step failed, rollback step succeeded:
 
![Run steps](docs/screenshots/fail1_run_steps.png)
 
Final state: v1 running and healthy. The container ID matches the one started by the rollback step.
 
![After rollback](docs/screenshots/fail1_after_rollback.png)
 
### Repeated rollback runs (#5, #6)
 
Run #5:
 
![Fail 2 call](docs/screenshots/fail2_curl_fail.png)
![Fail 2 monitor](docs/screenshots/fail2_monitor_log.png)
![Fail 2 rollback](docs/screenshots/fail2_rollback_log.png)
 
Run #6:
 
![Fail 3 call](docs/screenshots/fail3_curl_fail.png)
![Fail 3 monitor](docs/screenshots/fail3_monitor_log.png)
![Fail 3 rollback](docs/screenshots/fail3_rollback_log.png)
 
All runs:
 
![Runs list](docs/screenshots/actions_runs_list.png)
 
## 9. Measurements
 
Workflow logs have 1 second precision, the `/fail` call is timed in milliseconds, so values are accurate to about ±1 s.
 
| Run | Scenario | Failures / threshold | Rollback triggered | `/fail` → first failed check | `/fail` → rollback start | Recovery time | Final status |
|---|---|---|---|---|---|---|---|
| #2 | Healthy v2, no `/fail` | 0 / 3 | No, not needed | — | — | — | Completed, v2 active |
| #3 | v2 + `/fail` (run 1) | 3 / 3 | Yes | ≈ 0.4 s | ≈ 4.4 s | 2 s | Recovered, v1, `/fail` → 404 |
| #5 | v2 + `/fail` (run 2, early call) | 3 / 3 | Yes | ≈ 0 s | ≈ 3.3 s | 2 s | Recovered, v1, `/fail` → 404 |
| #6 | v2 + `/fail` (run 3, late call) | 3 / 3 | Yes | ≈ 1.3 s | ≈ 5.3 s | 2 s | Recovered, v1, `/fail` → 404 |
 
Raw timestamps:
 
| Run | `/fail` called | First `FAIL (503)` | Threshold reached / `ROLLBACK START` | `ROLLBACK OK` |
|---|---|---|---|---|
| #3 | 22:26:19.619 | 22:26:20 | 22:26:24 | 22:26:26 |
| #5 | 22:43:12.651 | 22:43:12 | 22:43:16 | 22:43:18 |
| #6 | 22:45:23.660 | 22:45:25 | 22:45:29 | 22:45:31 |
 
Total time from `/fail` to a healthy v1: about 6.4 s, 5.3 s and 7.3 s.
 
## 10. Analysis
 
**Which health check caused the rollback?** The HTTP check of `/health` in `monitor.sh`. It got `503` three times in a row, exited with code `1`, and the `failure()` step started the rollback.
 
**How many failures were needed?** Three consecutive failures in every run.
 
**Why the times differ.** A failure is only noticed at the next scheduled check, and checks run every 2 seconds. Depending on where in that cycle `/fail` lands, the first failed check comes 0–2 seconds later. In run #6 `/fail` arrived right after a successful check, so it waited almost a full interval; in run #5 it landed almost exactly on a check. After the first failure two more are needed, which always takes about 4 seconds. Rollback recovery is stable at 2 seconds. That gives 4–6 seconds from `/fail` to rollback start, which matches the measurements. Whether `/fail` was called early (run #5) or late (run #6) in the window did not change the result.
 
**What if the rollback step also fails?** See [section 6](#6-workflow-who-decides-and-who-rolls-back): the step prints `ROLLBACK FAILED`, the run stays red, logs are kept, and a person has to intervene. A possible improvement is to check that the `LKG` image exists (`docker image inspect`) before deploying the new version.
 
**How to tell slow startup from a permanent failure.** The initial delay of 5 seconds covers normal startup. After that, a slow start produces at most one or two failures and then `200`, which resets the counter. `/fail` produces `503` on every check, so the counter reaches 3.
 
**What if `/fail` is called after the monitoring window?** The workflow has already finished successfully and nothing watches the service anymore, so no rollback happens. Only Docker `HEALTHCHECK` marks the container `unhealthy`. This is a limitation of the design: protection works only during the post-deployment window. In a real system continuous monitoring with alerting, or an orchestrator, would cover this.
 
## 11. Problems and fixes
 
**`Permission denied`, exit code 126 (runs #1 and #4).** The runner could not execute `./scripts/monitor.sh` because the file had no executable bit in Git. The first fix (`git update-index --chmod=+x`) was later lost by another commit. The final fix was to run the script as `bash ./scripts/monitor.sh`, which does not depend on file permissions. Interestingly, in both cases the rollback step still ran automatically, because `failure()` reacts to any failed step, not only to a failed health check.
 
## 12. Safety and limitations
 
- `/fail` exists **only for educational purposes** to simulate a defect. In a real system such an endpoint must not exist, or must be protected by authentication and not exposed publicly.
- Only a local learning environment is used. No real user data, no secrets.
- No credentials or runner tokens appear in screenshots or logs.
- The only manual action in the scenario is calling `/fail`, since it simulates the defect. Deployment is started with the Run workflow button; the rollback itself is fully automatic.
- Only one previous version is remembered (last known good). There is no history of several releases.
- During container replacement there is a short downtime of about 1–2 seconds. Zero-downtime deployment (blue-green) is out of scope.
