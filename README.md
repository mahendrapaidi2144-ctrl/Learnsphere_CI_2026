# LearnSphere

A small online-course platform (Java 21, Servlet 6, WAR) built to teach CI/CD **by hand**:
Git → Maven → Trivy → SonarQube Quality Gate → Nexus → Tomcat, with no Jenkins or GitHub Actions.

👉 **Start here: [docs/LAB-GUIDE.md](docs/LAB-GUIDE.md)**

## Before the lab

* Both VMs in **one VNet**, **8 GB RAM** on the build server, swap on both, static public IPs (guide 0.1).
* Run the pre-flight check on each server: `./scripts/preflight.sh server1 <SERVER2_PRIVATE_IP>` / `./scripts/preflight.sh server2`.
* Use **`./mvnw`**, not `mvn`: Ubuntu's Maven 3.8 is too old; the wrapper brings Maven 3.9.16.

## Quick facts

| | |
|---|---|
| Build | `./mvnw clean verify` → `target/learnsphere.war` |
| Needs | Java 21 (Maven comes from `./mvnw`; the build refuses Maven < 3.9 or Java < 21) |
| Runs on | Tomcat **10.1+** on **Java 21** (guide uses Ubuntu's `tomcat10` + `tomcat10-admin`) |
| URL | `http://<server>:8080/learnsphere/` |
| Health | `/learnsphere/health` → status, version, build number, Git commit |
| API | `/learnsphere/api/courses?q=&category=&level=`, `/api/courses/{id}`, `/api/stats` |
| Tests | JUnit 6, JaCoCo coverage ≈ 98% |
| Runtime dependencies | none (the servlet API is provided by Tomcat) |

## Scripts

| Script | Runs on | Purpose |
|---|---|---|
| `scripts/preflight.sh server1\|server2` | both | checks tools, memory, network and Tomcat before the lab |
| `scripts/lab.env.example` | Server1 | your settings for the manual run: `source scripts/lab.env` |
| `scripts/maven-settings.xml` | Server1 | template for `~/.m2/settings.xml` (Nexus credentials from env vars) |
| `scripts/deploy-to-tomcat.sh <version>` | Server2 | deploy or roll back a version from Nexus |
| `scripts/pipeline.sh` | Server1 | the full pipeline, stage by stage, stopping at the first failure |
