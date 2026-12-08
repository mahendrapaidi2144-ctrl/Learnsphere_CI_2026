# LearnSphere CI/CD Lab: a pipeline built by hand

Students take a Java web app from Git to a running Tomcat. Every step is a command they type
themselves, with no Jenkins and no GitHub Actions. Once they have done each step by hand, a
CI/CD tool reads as "the same commands, run for you on every commit".

```
                         ┌──────────────── ONE Azure VNet / subnet ──────────────────────┐
  GitHub repo            │  Server1 (build)                    Server2 (artifacts + run) │
  learnsphere  ──clone──►│  Git · Java 21 · ./mvnw · Trivy     Nexus  (Docker, :8081)    │
                         │  SonarQube (Docker, :9000)  ──WAR──► Tomcat 10 (service, :8080)│
                         └───────────────────────────────────────────────────────────────┘
```

**The pipeline you will run by hand**

| # | Stage | Where | Tool | Stops the pipeline when… |
|---|-------|-------|------|--------------------------|
| 1 | Checkout | Server1 | git | the repo or branch can't be cloned |
| 2 | Version | Server1 | ./mvnw versions:set | — |
| 3 | Build & unit tests | Server1 | ./mvnw verify | a test fails, or the build tools are wrong |
| 4 | Source & dependency scan | Server1 | trivy fs | a HIGH/CRITICAL CVE or a secret is found |
| 5 | Code quality | Server1 → SonarQube | ./mvnw sonar:sonar | **the Quality Gate fails** |
| 6 | Artifact scan | Server1 | trivy rootfs | the WAR contains a vulnerable library |
| 7 | Publish | Server1 → Nexus | ./mvnw deploy | upload rejected (auth, or the version already exists) |
| 8 | Deploy | Nexus → Tomcat | curl / Tomcat Manager | Tomcat rejects the WAR |
| 9 | Smoke test | anywhere | curl /health | the new version doesn't answer |

**The app:** *LearnSphere* is a small online-course platform: a course catalogue with search,
filters, course details and enrolment. It is a plain Java 21 servlet app packaged as a **WAR**,
with no runtime dependencies. Its footer and its `/health` endpoint show the **version, build
number and Git commit** that is running, so students can see each deployment land.

---

## Contents

0. [Before you start: infrastructure and tools](#0-before-you-start-infrastructure-and-tools)
1. [Put the code on GitHub](#1-put-the-code-on-github)
2. [SonarQube on Server1](#2-sonarqube-on-server1)
3. [Nexus on Server2](#3-nexus-on-server2)
4. [Tomcat on Server2](#4-tomcat-on-server2)
5. [Run the pipeline by hand](#5-run-the-pipeline-by-hand-server1)
6. [Break it on purpose](#6-break-it-on-purpose)
7. [Automate it: one script](#7-automate-it-one-script)
8. [The "aha": this is what Jenkins and GitHub Actions do](#8-the-aha-this-is-what-jenkins-and-github-actions-do)
9. [Troubleshooting](#9-troubleshooting)
10. [Instructor notes: recording and resetting](#10-instructor-notes-recording-and-resetting)

Placeholders used throughout. Replace them with your own values:

| Placeholder | Meaning |
|---|---|
| `<SERVER1_PUBLIC_IP>` / `<SERVER2_PUBLIC_IP>` | for **your browser** only |
| `<SERVER1_PRIVATE_IP>` / `<SERVER2_PRIVATE_IP>` | for **server-to-server** traffic inside the VNet (e.g. `10.0.0.4`, `10.0.0.5`) |
| `<your-account>` | your GitHub user or organisation |

---

## 0. Before you start: infrastructure and tools

### 0.1 Infrastructure: get this right first

| | Server1 (build) | Server2 (artifacts + run) |
|---|---|---|
| OS | Ubuntu 24.04 LTS | Ubuntu 24.04 LTS |
| Size | **8 GB RAM minimum** (e.g. B2ms / D2s_v5), 2+ vCPU | **8 GB RAM recommended** (4 GB + swap works) |
| Disk | 30 GB+ | 30 GB+ |
| Runs | SonarQube (~3 GB) + Maven + Trivy | Nexus (~3 GB) + Tomcat |

> ⚠️ **Three rules that save hours**
>
> 1. **Put both VMs in the SAME VNet and subnet.** If each VM gets its own VNet, Azure gives both the
>    same address range (e.g. `172.16.0.0/16`), both VMs get the **same private IP**, the servers can't
>    reach each other (`curl` → `000`), and VNet peering is impossible because the ranges overlap.
>    Check: `hostname -I` must print **different** IPs on the two servers.
> 2. **Set both public IPs to *Static*** (Azure → Public IP → Configuration). A dynamic IP changes when
>    a VM is deallocated, and every URL and firewall rule breaks.
> 3. **Enough memory.** SonarQube is Elasticsearch + a web server + a compute engine. With too little
>    RAM, Linux kills it (`exit 137`) in the middle of an analysis. Add swap anyway (0.3).

### 0.2 Install the tools

**Server1**

```bash
sudo apt update
sudo apt install -y git openjdk-21-jdk unzip curl docker.io
sudo systemctl enable --now docker

# Trivy (official apt repository)
sudo apt install -y wget gnupg
wget -qO - https://aquasecurity.github.io/trivy-repo/deb/public.key | gpg --dearmor | sudo tee /usr/share/keyrings/trivy.gpg > /dev/null
echo "deb [signed-by=/usr/share/keyrings/trivy.gpg] https://aquasecurity.github.io/trivy-repo/deb generic main" | sudo tee /etc/apt/sources.list.d/trivy.list
sudo apt update && sudo apt install -y trivy
```

> 💡 **Maven: use `./mvnw`, not `apt install maven`.** Ubuntu's Maven package is **3.8.x**, and the
> `versions` plugin used in Stage 2 needs **3.9+** (`requires Maven version 3.9.0`). The project ships
> the **Maven Wrapper**: `./mvnw` downloads and runs the exact Maven version the project expects
> (3.9.16), the first time you use it. Every `mvn` command in this guide is written as `./mvnw`.
> This is the same idea as Jenkins *Global Tool Configuration* or GitHub's `setup-java`: **pin your
> build tools**. The build also checks itself: with the wrong Maven or Java it stops at once with a
> clear message (the `maven-enforcer-plugin` in `pom.xml`).

**Server2**

```bash
sudo apt update
sudo apt install -y git curl docker.io openjdk-21-jre-headless
sudo systemctl enable --now docker
# Tomcat is installed in Phase 4
```

### 0.3 Add swap (both servers)

```bash
sudo fallocate -l 4G /swapfile
sudo chmod 600 /swapfile
sudo mkswap /swapfile
sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab     # keep it after a reboot
free -h                                                        # Swap: 4.0Gi
```

### 0.4 Open the ports (Azure NSG)

| Port | On | Allow from | Why |
|---|---|---|---|
| 22 | both | your IP | SSH |
| 9000 | Server1 | your IP | SonarQube UI |
| 8081 | Server2 | your IP | Nexus UI in your browser |
| 8080 | Server2 | your IP | the app in your browser |

Server1 → Server2 traffic (8081, 8080) needs **no rule**: inside one VNet, Azure's default rule
`AllowVnetInBound` already allows it. Never open 8080/8081 to the whole internet: the Tomcat Manager
and Nexus would be exposed.

### 0.5 Pre-flight check

Once the code is on each server (Phase 1), run the check script. It catches, in seconds, the problems
that otherwise cost an hour each: old Maven, wrong Java, missing swap, both servers on the same IP,
Tomcat Manager missing or wide open.

```bash
./scripts/preflight.sh server1 <SERVER2_PRIVATE_IP>     # on Server1, from the project folder
./scripts/preflight.sh server2                          # on Server2
```

`✅` ok · `⚠️` works but fix soon · `❌` fix before you start. Run it again after Phases 2–4: by then
everything should be green.

---

## 1. Put the code on GitHub

*Instructor, once.* Create an empty repository `learnsphere` on GitHub (public is simplest for a class) and push this project:

```bash
cd learnsphere
git init -b main
git add .
git commit -m "LearnSphere: initial version"
git remote add origin https://github.com/<your-account>/learnsphere.git
git push -u origin main
```

Students can fork it, so each one has their own repo to push changes to in Phase 6.

Clone it on **both servers** (Server2 needs the deploy script):

```bash
cd ~ && git clone https://github.com/<your-account>/learnsphere.git && cd learnsphere
```

**What's in the repo**

```
pom.xml                         build, coverage (JaCoCo), Sonar, Nexus, tool-version checks
mvnw, .mvn/wrapper/             Maven Wrapper: pinned Maven 3.9.16, no install needed
src/main/java/…                 servlet app (model, repository, service, web)
src/main/webapp/                UI: index.html, css/, js/
src/test/java/…                 JUnit tests (≈98% coverage)
scripts/preflight.sh            checks each server before the lab
scripts/lab.env.example         your settings for the manual run (Phases 5–6)
scripts/maven-settings.xml      Nexus credentials template for ~/.m2/settings.xml
scripts/deploy-to-tomcat.sh     Server2: deploy or roll back a version from Nexus
scripts/pipeline.sh             Phase 7: the whole pipeline in one script
scripts/pipeline.env.example    settings for pipeline.sh
```

---

## 2. SonarQube on Server1

### 2.1 Kernel settings (SonarQube's Elasticsearch needs them)

```bash
sudo sysctl -w vm.max_map_count=524288
sudo sysctl -w fs.file-max=131072
# Keep them after a reboot
echo -e "vm.max_map_count=524288\nfs.file-max=131072" | sudo tee /etc/sysctl.d/99-sonarqube.conf
```

### 2.2 Run SonarQube on the host network

```bash
sudo docker run -d --name sonarqube \
  --network host \
  --restart unless-stopped \
  -v sonarqube_data:/opt/sonarqube/data \
  -v sonarqube_extensions:/opt/sonarqube/extensions \
  -v sonarqube_logs:/opt/sonarqube/logs \
  sonarqube:community
```

* `--network host` means no `-p` mapping: SonarQube listens on the VM's own port **9000**.
* The named volumes keep projects, settings and tokens when the container is recreated.
* `--restart unless-stopped` brings it back after a reboot.

Wait until it reports `UP` (1–2 minutes):

```bash
watch -n5 'curl -s http://localhost:9000/api/system/status'
```

> 🩺 If it never gets to `UP`, or later an analysis fails with `ConnectException`, run
> `sudo docker logs sonarqube | tail -50`. **`exit 137`** means Linux killed it for lack of memory:
> go back to 0.1 / 0.3.

### 2.3 First login

Open `http://<SERVER1_PUBLIC_IP>:9000`, log in as **admin / admin**, and set a new password.

### 2.4 Create the project

**Projects → Create project → Local project**
* Display name: `LearnSphere`, Project key: **`learnsphere`** (must match `pom.xml`), Main branch: `main`
* New code: *Use the global setting* → **Create project**

### 2.5 Create a token

**My Account (top-right avatar) → Security → Generate Tokens**
* Name: `pipeline`, Type: **Project Analysis Token**, Project: `LearnSphere` → **Generate**
* Copy it now (`sqp_…`). It is shown only once. It goes into `scripts/lab.env` in Phase 5.

### 2.6 Create a Quality Gate that actually checks this code

> 💡 **Why not the default "Sonar way"?** It checks only *new code*. On a project's first analysis nothing counts
> as new, so the gate always passes. For a lab we want a gate on the **overall code**, so students can
> make it fail on purpose.

**Quality Gates → Create** → name it `LearnSphere Gate` → **Add Condition → On Overall Code**:

| Metric | Operator | Value |
|---|---|---|
| Coverage | is less than | **70** |
| Reliability Rating | is worse than | **A** |
| Security Rating | is worse than | **A** |
| Maintainability Rating | is worse than | **A** |
| Duplicated Lines (%) | is greater than | **3** |

Then attach it: **Projects → LearnSphere → Project Settings → Quality Gate → Always use a specific Quality Gate → LearnSphere Gate**.

---

## 3. Nexus on Server2

### 3.1 Run Nexus on the host network

```bash
sudo docker run -d --name nexus \
  --network host \
  --restart unless-stopped \
  -v nexus-data:/nexus-data \
  sonatype/nexus3
```

Nexus takes **2–4 minutes** to start the first time:

```bash
watch -n5 'curl -s -o /dev/null -w "%{http_code}\n" http://localhost:8081/service/rest/v1/status/writable'   # wait for 200
sudo docker exec nexus cat /nexus-data/admin.password; echo   # the first admin password
```

### 3.2 Setup wizard

Open `http://<SERVER2_PUBLIC_IP>:8081`, **Sign in** as `admin` with that password. The wizard asks you to:

1. Set a new admin password.
2. **Accept the Community Edition EULA.** ⚠️ Current Nexus versions refuse **every** upload
   (HTTP 403, even for admin) until it is accepted.
3. **Disable anonymous access**, so only logged-in users can read or publish artifacts.

### 3.3 A least-privilege user for the pipeline

Pipelines should never use `admin`.

**Settings (⚙) → Security → Roles → Create Role**
* Type: Nexus role, Role ID / Name: `ci-deploy`
* Privileges: `nx-repository-view-maven2-maven-releases-*`, `nx-repository-view-maven2-maven-snapshots-*`

**Security → Users → Create local user**
* ID: `ci-deployer`, a password, status Active, role **`ci-deploy`**

The repositories `maven-releases` and `maven-snapshots` already exist. Browse them at
**Browse → maven-releases** to watch WARs appear later.

> 💡 Check **Settings → Repositories → maven-releases → Deployment policy = Disable redeploy**. A release
> version, once published, can never be overwritten. Remember this for Phase 6.

**Test from Server1** (the private IP works because both VMs are in one VNet):

```bash
curl -s -o /dev/null -w "%{http_code}\n" -u ci-deployer:'your-password' http://<SERVER2_PRIVATE_IP>:8081/repository/maven-releases/   # 200
curl -s -o /dev/null -w "%{http_code}\n" http://<SERVER2_PRIVATE_IP>:8081/repository/maven-releases/                                # 401: anonymous is refused
```

---

## 4. Tomcat on Server2

This guide uses **Ubuntu's `tomcat10` package**: installed with apt, run by systemd as the service
`tomcat10`. Its files are **not** in one folder like a tarball install:

| What | Ubuntu `tomcat10` package | Tarball install (for reference) |
|---|---|---|
| Service | `tomcat10` | `tomcat` (your own unit) |
| Users file | `/etc/tomcat10/tomcat-users.xml` | `/opt/tomcat/conf/tomcat-users.xml` |
| Deploy folder | `/var/lib/tomcat10/webapps/` | `/opt/tomcat/webapps/` |
| Manager access rule | `/etc/tomcat10/Catalina/localhost/manager.xml` | `/opt/tomcat/webapps/manager/META-INF/context.xml` |
| Program files | `/usr/share/tomcat10/` | `/opt/tomcat/` |
| Logs | `sudo journalctl -u tomcat10` and `/var/log/tomcat10/` | `/opt/tomcat/logs/catalina.out` |
| Java setting | `JAVA_HOME=` in `/etc/default/tomcat10` | `JAVA_HOME` in the unit file |

### 4.1 Install Tomcat **and the Manager**

```bash
sudo apt install -y tomcat10 tomcat10-admin
sudo systemctl enable --now tomcat10
/usr/share/tomcat10/bin/version.sh | grep -E "Server number|JVM Version"
```

> ⚠️ **`tomcat10-admin` is a separate package.** Without it, `/manager/text/...` answers **404** and
> Stage 8 B cannot deploy. Check `Server number` is **10.1.x** or newer (the app uses `jakarta.servlet`;
> Tomcat 9 can't run it).

**Tomcat must run on Java 21** (the code is compiled for Java 21; on Java 17 the app fails with
`UnsupportedClassVersionError`). Check which Java the *service* uses, which may differ from `java -version`:

```bash
sudo readlink -f /proc/$(pgrep -f catalina.startup.Bootstrap)/exe     # …/java-21-openjdk-amd64/bin/java
```

If it is not 21: add `JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64` to `/etc/default/tomcat10`,
then `sudo systemctl restart tomcat10`.

### 4.2 A deploy-only Tomcat user

`sudo nano /etc/tomcat10/tomcat-users.xml` and add, inside `<tomcat-users>`:

```xml
<role rolename="manager-script"/>
<user username="ci-deployer" password="CHANGE-ME" roles="manager-script"/>
```

`manager-script` allows the text API (`/manager/text/*`) only. It cannot log in to the HTML Manager UI.

### 4.3 Allow only Server1 to use the Manager

> ⚠️ **Ubuntu gotcha:** the package's `/etc/tomcat10/Catalina/localhost/manager.xml` replaces the Manager's
> own `META-INF/context.xml`, so the usual "localhost only" rule is **not active**. Out of the box, the
> Manager accepts a correct password **from any IP address**. Lock it down:

`sudo nano /etc/tomcat10/Catalina/localhost/manager.xml` and make it:

```xml
<Context path="/manager"
         docBase="/usr/share/tomcat10-admin/manager"
         antiResourceLocking="false" privileged="true">
    <Valve className="org.apache.catalina.valves.RemoteAddrValve"
           allow="127\.\d+\.\d+\.\d+|::1|0:0:0:0:0:0:0:1|10\.0\.0\.4" />
    <!--                                         ^^^^^^^^^^ <SERVER1_PRIVATE_IP>, dots escaped -->
</Context>
```

```bash
sudo systemctl restart tomcat10
```

Test **from Server1**:

```bash
curl -u ci-deployer:CHANGE-ME http://<SERVER2_PRIVATE_IP>:8080/manager/text/list
# OK - Listed applications for virtual host [localhost] ...
curl -u ci-deployer:CHANGE-ME http://<SERVER2_PRIVATE_IP>:8080/manager/text/serverinfo | grep JVM
# JVM Version: 21.0.x ...
```

From any other machine the same request must now return **403**.

---

## 5. Run the pipeline by hand (Server1)

This is the heart of the lab. Run every command yourself and read the output.

### Your settings file (do this first)

Shell variables only live in the session that set them. Reconnect, and `$BUILD_NUMBER` or
`$SONAR_TOKEN` are gone, and commands fail in confusing ways. So keep them in a file:

```bash
cd ~/learnsphere
cp scripts/lab.env.example scripts/lab.env      # git-ignored: it holds passwords
nano scripts/lab.env                            # Sonar token, Server2 private IP, passwords
source scripts/lab.env                          # ← in EVERY new SSH session
```

> 🧠 This is exactly why CI tools have *environment variables* and *credentials*: values that every
> step of every build can see, without anyone typing them.

### Stage 1: Checkout

```bash
cd ~/learnsphere
git pull
git log --oneline -3
source scripts/lab.env                          # re-reads GIT_COMMIT for the code you just pulled
echo $GIT_COMMIT
```

### Stage 2: Version

Every build that may reach production needs a **unique, immutable** version.

```bash
echo $BUILD_NUMBER                               # bump it in lab.env for every new build
./mvnw -q versions:set -DnewVersion=$VERSION -DgenerateBackupPoms=false
grep -m1 "<version>" pom.xml                     # → 1.0.1  (the first <version> is the project's)
```

The first `./mvnw` run downloads Maven 3.9.16 (once).

> 🧠 Notice you have to remember and bump `BUILD_NUMBER` yourself. Jenkins and GitHub Actions give you one automatically.

### Stage 3: Build & unit tests

```bash
./mvnw clean verify -Dbuild.number=$BUILD_NUMBER -Dgit.commit=$GIT_COMMIT
```

Look at what it produced:

```bash
ls target/*.war                                  # target/learnsphere.war
ls target/surefire-reports/                      # test results
ls target/site/jacoco/                           # coverage report (jacoco.xml is what Sonar reads)
unzip -p target/learnsphere.war WEB-INF/classes/app.properties   # version, build and commit baked in
```

### Stage 4: Trivy source and dependency scan ("shift left")

```bash
trivy fs --scanners vuln,secret --severity HIGH,CRITICAL --exit-code 1 .
echo "exit code: $?"          # 0 = clean, 1 = findings → a pipeline stops here
```

Trivy reads `pom.xml`, resolves every dependency, and checks them against its CVE database. It also
looks for leaked secrets (keys, tokens) in the files. The first run downloads the database.
`--exit-code 1` is what turns a scanner into a **gate**: without it, Trivy reports findings and still exits 0.

### Stage 5: SonarQube analysis and Quality Gate

```bash
curl -s $SONAR_HOST_URL/api/system/status        # must say "UP"
./mvnw sonar:sonar \
  -Dsonar.host.url=$SONAR_HOST_URL \
  -Dsonar.projectVersion=$VERSION \
  -Dsonar.qualitygate.wait=true
echo "exit code: $?"
```

* `-Dsonar.qualitygate.wait=true` is what **stops the pipeline**: Maven waits for SonarQube to compute
  the gate, then ends with `QUALITY GATE STATUS: PASSED` (exit 0) or `FAILED` (BUILD FAILURE, exit 1).
  Without it, Maven only uploads the report and exits 0, whatever the verdict.
* The token comes from `$SONAR_TOKEN` (set in `lab.env`). The scanner reads it automatically.
* Open the dashboard: `http://<SERVER1_PUBLIC_IP>:9000/dashboard?id=learnsphere`. Explore Issues, Coverage and the gate.

### Stage 6: Trivy scan of the packaged WAR

```bash
trivy rootfs --scanners vuln --severity HIGH,CRITICAL --exit-code 1 target/learnsphere
```

`target/learnsphere/` is the exploded WAR: exactly the files Tomcat will run, including any JARs in
`WEB-INF/lib`. Stage 4 checks what you *declared*; this stage checks what you *ship*.

### Stage 7: Publish to Nexus

One-time: give Maven the Nexus credentials. The template reads them from environment variables
(`$NEXUS_USER`, `$NEXUS_PASSWORD` from `lab.env`), so no password is stored in the file:

```bash
mkdir -p ~/.m2
cp scripts/maven-settings.xml ~/.m2/settings.xml
curl -s -o /dev/null -w "%{http_code}\n" -u "$NEXUS_USER:$NEXUS_PASSWORD" $NEXUS_URL/repository/maven-releases/   # 200
```

Publish:

```bash
./mvnw deploy -DskipTests \
  -Dnexus.url=$NEXUS_URL \
  -Dbuild.number=$BUILD_NUMBER -Dgit.commit=$GIT_COMMIT
```

Look for `Uploaded to nexus-releases: …/learnsphere-1.0.1.war`, then find it in the Nexus UI under
**Browse → maven-releases → com/learnsphere/learnsphere/1.0.1**.

> ⚠️ `deploy` rebuilds the WAR. Always pass `-Dbuild.number` and `-Dgit.commit` again, or the WAR in
> Nexus says `build.number=local`.

> 🧠 Why publish at all, when the WAR is right there in `target/`? Nexus is the **single source of truth**:
> what was tested is exactly what gets deployed, any server can fetch it, and every old version stays
> available for rollback.

### Stage 8: Deploy to Tomcat

Deploy **the WAR from Nexus**, not the one in `target/`. Pick one method. Doing A and then B is a good exercise.

**A. Pull from Nexus on Server2** (simplest; teaches what Tomcat's auto-deploy does)

On **Server2**:

```bash
VERSION=1.0.1
URL=http://localhost:8081/repository/maven-releases/com/learnsphere/learnsphere/$VERSION/learnsphere-$VERSION.war

# 1. download NEXT TO webapps/ (not into it: Tomcat would try to deploy a half-written file)
sudo curl -fSL -u ci-deployer:'your-password' -o /var/lib/tomcat10/learnsphere.war "$URL"

# 2. check integrity against the checksum Nexus stored
curl -fsS -u ci-deployer:'your-password' "$URL.sha1"; echo
sha1sum /var/lib/tomcat10/learnsphere.war

# 3. move it into webapps. Same filesystem, so mv is atomic: Tomcat never sees a half-copied file
sudo chown tomcat:tomcat /var/lib/tomcat10/learnsphere.war
sudo mv /var/lib/tomcat10/learnsphere.war /var/lib/tomcat10/webapps/learnsphere.war

# 4. watch Tomcat deploy it
sudo journalctl -u tomcat10 -f        # "Deployment of web application archive … has finished"
```

The same steps as a reusable script, also used for rollback: `scripts/deploy-to-tomcat.sh` (see Phase 6.4).

**B. Push through the Tomcat Manager API from Server1** (this is how CI tools deploy)

On **Server1**:

```bash
curl -fsS -u "$NEXUS_USER:$NEXUS_PASSWORD" -o /tmp/learnsphere-$VERSION.war \
  $NEXUS_URL/repository/maven-releases/com/learnsphere/learnsphere/$VERSION/learnsphere-$VERSION.war

curl -fsS -u "$TOMCAT_USER:$TOMCAT_PASSWORD" -T /tmp/learnsphere-$VERSION.war \
  "$TOMCAT_URL/manager/text/deploy?path=/learnsphere&update=true"
# OK - Deployed application at context path [/learnsphere]
```

`update=true` replaces the running version: needed from build 2 onwards.

### Stage 9: Smoke test

```bash
curl -s $TOMCAT_URL/learnsphere/health; echo
# {"status":"UP","app":"LearnSphere","version":"1.0.1","build":"1","commit":"2468fa7","java":"21.0.x"}
```

Open **`http://<SERVER2_PUBLIC_IP>:8080/learnsphere/`** 🎉 The footer shows the same version, build and commit.

### Clean up for the next run

`versions:set` changed `pom.xml`. Undo it, or the next `git pull` can conflict:

```bash
git restore pom.xml
git status --short          # nothing listed = clean
```

Next build: bump `BUILD_NUMBER` in `scripts/lab.env`, `source` it, and start again at Stage 1.

---

## 6. Break it on purpose

A pipeline only proves its worth when it **stops** something. Run each lab, watch which stage
fails, then put things back.

### 6.1 The Quality Gate stops untested code

```bash
./mvnw clean verify -DskipTests            # builds, but no tests means no coverage
./mvnw sonar:sonar -Dsonar.qualitygate.wait=true
echo $?
# QUALITY GATE STATUS: FAILED  → BUILD FAILURE, exit code 1
```

In SonarQube: *Coverage 0.0% < 70%*. Nothing is published and nothing is deployed.
Put it back to green by running Stages 3 and 5 normally.

*Variation:* add a method with a real bug, e.g. `if (title == title)` or a `null` dereference, to
`CourseService.java`, run Stages 3 and 5 again, and see the Reliability Rating fail the gate.

### 6.2 Trivy stops a vulnerable dependency (Log4Shell)

Add this inside `<dependencies>` in `pom.xml`:

```xml
<dependency>
    <groupId>org.apache.logging.log4j</groupId>
    <artifactId>log4j-core</artifactId>
    <version>2.14.1</version>
</dependency>
```

```bash
trivy fs --scanners vuln,secret --severity HIGH,CRITICAL --exit-code 1 .
# CVE-2021-44228  CRITICAL  log4j-core 2.14.1  fixed in 2.15.0 …   → exit code 1
```

Fix it by upgrading to a current `2.x` version, scan again, then remove the dependency
(`git restore pom.xml` removes it, and the version change too).

*Variation:* commit a fake key such as `AWS_SECRET_ACCESS_KEY=…` in a file and watch the **secret** scanner catch it.

### 6.3 Nexus refuses to overwrite a release

Re-run Stage 7 **without** changing `BUILD_NUMBER`:

```
status code: 400, reason phrase: … learnsphere-1.0.1.pom cannot be updated
```

Releases are immutable, which is why every build needs a new version number. (If the upload
*succeeds*, the repository's deployment policy is not *Disable redeploy*: see 3.3.)

### 6.4 Roll back in 30 seconds

Publish and deploy a couple of versions, then go back to an older one. It is still in Nexus.
On **Server2**, in the project folder:

```bash
export NEXUS_USER=ci-deployer NEXUS_PASSWORD='your-password'
sudo -E ./scripts/deploy-to-tomcat.sh 1.0.1
# ✓ learnsphere 1.0.1 is live
```

(The script defaults to Ubuntu's `/var/lib/tomcat10`. For a tarball install add `CATALINA_BASE=/opt/tomcat`.)

### 6.5 Make a change and ship it

Edit something visible, such as the headline in `src/main/webapp/index.html` or a course in
`CourseRepository.java`. Commit, push, bump `BUILD_NUMBER`, and run Stages 1–9 again. Watch the
footer change.

---

## 7. Automate it: one script

By now everyone is tired of typing the same commands, which is exactly the point.
`scripts/pipeline.sh` runs Stages 1–9 in order, **stops at the first failure**, numbers builds
automatically, clones into a fresh workspace each time, and keeps a log per build.

```bash
cd ~/learnsphere
cp scripts/pipeline.env.example scripts/pipeline.env
nano scripts/pipeline.env            # repo URL, Sonar token, Server2 private IP, passwords
./scripts/pipeline.sh
```

```
▶ Build #3  version 1.0.3  branch main
══════ STAGE: 1. Checkout ══════
══════ STAGE: 2. Set version ══════
══════ STAGE: 3. Build & unit tests ══════
══════ STAGE: 4. Trivy: source & dependency scan ══════
══════ STAGE: 5. SonarQube analysis + Quality Gate ══════
[INFO] QUALITY GATE STATUS: PASSED
══════ STAGE: 6. Trivy: scan the packaged WAR ══════
══════ STAGE: 7. Publish to Nexus ══════
══════ STAGE: 8. Deploy to Tomcat ══════
OK - Deployed application at context path [/learnsphere]
══════ STAGE: 9. Smoke test ══════
✓ BUILD #3 SUCCEEDED: 1.0.3 is live at http://10.0.0.5:8080/learnsphere/  (32s)
```

Run the Phase 6 labs again through the script, and see each one end with
`✗ BUILD #n FAILED in stage "…". Nothing after it ran.`

Where things are kept: `~/ci/build-number`, `~/ci/workspace/build-N/`, `~/ci/logs/build-N.log`.
The build counter starts at 1: if you already published versions by hand, set it past them first,
e.g. `mkdir -p ~/ci && echo 5 > ~/ci/build-number`, or Nexus rejects the version (6.3).

---

## 8. The "aha": this is what Jenkins and GitHub Actions do

| What you did by hand | In `pipeline.sh` | Jenkins | GitHub Actions |
|---|---|---|---|
| Logged in to Server1 | runs on Server1 | **agent / node** | **runner** (`runs-on`) |
| Installed the right Java/Maven, `./mvnw` | `./mvnw` | **Global Tool Configuration** / `tools {}` | `actions/setup-java` |
| Bumped `BUILD_NUMBER` yourself | `~/ci/build-number` | `$BUILD_NUMBER` | `${{ github.run_number }}` |
| `git clone` | stage 1 | `checkout scm` | `actions/checkout` |
| `./mvnw verify` | stage 3 | `sh './mvnw verify'` | `run: ./mvnw verify` |
| `trivy fs` | stage 4 | `sh 'trivy fs …'` | `aquasecurity/trivy-action` |
| `sonar:sonar … qualitygate.wait` | stage 5 | `withSonarQubeEnv` + `waitForQualityGate` | `sonarqube-scan-action` + quality-gate action |
| `./mvnw deploy` to Nexus | stage 7 | `sh './mvnw deploy'` | `run: ./mvnw deploy` |
| `curl` to Tomcat Manager | stage 8 | `sh 'curl …'` / deploy plugin | `run: curl …` |
| `source lab.env` | `pipeline.env` | **Credentials store** + `environment {}` | **Secrets** (`${{ secrets.X }}`) + `env:` |
| You typed `./pipeline.sh` | manual | **webhook trigger** on push | `on: push` |
| Scrolling your terminal | `~/ci/logs/` | build console & history | workflow run logs |
| "It stopped at stage 5" | `set -e` + trap | failed stage turns red | failed step, job stops |

The same pipeline as a `Jenkinsfile`, for comparison:

```groovy
pipeline {
  agent any
  environment { VERSION = "1.0.${BUILD_NUMBER}" }
  stages {
    stage('Version')       { steps { sh './mvnw -q versions:set -DnewVersion=$VERSION -DgenerateBackupPoms=false' } }
    stage('Build & test')  { steps { sh './mvnw clean verify' } }
    stage('Trivy fs')      { steps { sh 'trivy fs --scanners vuln,secret --severity HIGH,CRITICAL --exit-code 1 .' } }
    stage('SonarQube')     { steps { withSonarQubeEnv('sonar') { sh './mvnw sonar:sonar -Dsonar.qualitygate.wait=true' } } }
    stage('Trivy WAR')     { steps { sh 'trivy rootfs --scanners vuln --severity HIGH,CRITICAL --exit-code 1 target/learnsphere' } }
    stage('Publish')       { steps { sh './mvnw deploy -DskipTests -Dnexus.url=$NEXUS_URL' } }
    stage('Deploy')        { steps {
      sh 'curl -fsS -u $NEXUS_CREDS -o app.war "$NEXUS_URL/repository/maven-releases/com/learnsphere/learnsphere/$VERSION/learnsphere-$VERSION.war"'
      sh 'curl -fsS -u $TOMCAT_CREDS -T app.war "$TOMCAT_URL/manager/text/deploy?path=/learnsphere&update=true"'
    } }
  }
}
```

Every line is a command the students already ran. The tool adds the trigger, the agent, the
credentials store, the build history and the UI. It does not add the steps.

---

## 9. Troubleshooting

First, run `./scripts/preflight.sh` on the server concerned. Then:

**Setup and build**

| Symptom | Cause and fix |
|---|---|
| `versions-maven-plugin … requires Maven version 3.9.0` | Old Maven (Ubuntu's apt package is 3.8). Use `./mvnw` instead of `mvn` |
| `Rule … RequireMavenVersion failed` / `RequireJavaVersion failed` | The enforcer caught the wrong tools: use `./mvnw`, and install Java 21 (`java -version`) |
| `./mvnw: Permission denied` | `chmod +x mvnw` (permissions can get lost when copying files from Windows) |
| A URL with gaps, e.g. `maven-3//binaries/` or `/repository/…//learnsphere-.war` | A variable is empty: this is a new shell. `source scripts/lab.env` |
| `git pull` refuses: local changes to `pom.xml` | Left over from `versions:set`. `git restore pom.xml`, then pull |

**SonarQube**

| Symptom | Cause and fix |
|---|---|
| Container exits; logs mention `max virtual memory areas vm.max_map_count` | Run step 2.1, then `sudo docker start sonarqube` |
| Analysis fails with `ConnectException`; `docker logs` shows **`exit 137`** | Out of memory: Linux killed SonarQube. Add swap (0.3) or use a bigger VM (0.1) |
| `sonar:sonar` → `Not authorized` / 401 | `SONAR_TOKEN` not set in this shell (`source scripts/lab.env`), or the token was revoked |
| Gate passes even with 0% coverage | The project still uses *Sonar way* (new code only). Attach `LearnSphere Gate` (2.6) |
| Coverage shows 0% even with tests | Run `./mvnw verify` (not just `package`) **before** `sonar:sonar`, so `target/site/jacoco/jacoco.xml` exists |

**Network, Nexus, Tomcat**

| Symptom | Cause and fix |
|---|---|
| `curl` from Server1 to Server2 → **`000`** | Server2 not reachable. Run `hostname -I` on both: the **same IP on both** means two VNets with overlapping ranges → rebuild with one VNet (0.1). Otherwise: NSG, or the service isn't running |
| `./mvnw deploy` → **401** | `~/.m2/settings.xml` missing, or `NEXUS_USER`/`NEXUS_PASSWORD` not set in this shell |
| `./mvnw deploy` → **403** for every user, even admin | The Nexus Community **EULA hasn't been accepted** (3.2). Otherwise the user's role lacks the repository privileges |
| `./mvnw deploy` → **400 … cannot be updated** | That release version already exists. Bump `BUILD_NUMBER` |
| `URL …CHANGE-ME-SERVER2-IP…` in an error | You forgot `-Dnexus.url=$NEXUS_URL` |
| Tomcat Manager → **404** | The Manager isn't installed: `sudo apt install -y tomcat10-admin` |
| Tomcat Manager → **403 Access Denied** | User lacks `manager-script`, or Server1's private IP is not in the `RemoteAddrValve` (4.3). Restart `tomcat10` after edits |
| Tomcat Manager works from **any** IP | The Ubuntu package has no IP rule by default. Add the valve (4.3) |
| App returns 404 at `/learnsphere/` | `sudo journalctl -u tomcat10 -n 100`. Usually `UnsupportedClassVersionError` (Tomcat isn't on Java 21: 4.1) |
| Page loads but shows "Could not load courses" | The API failed. Try `curl …/learnsphere/api/courses` and check the Tomcat log |
| Trivy is slow or fails on first run | It downloads its vulnerability DB. Server1 needs outbound internet (`mirror.gcr.io`, `ghcr.io`) |

**Useful commands**

```bash
sudo docker logs --tail 50 sonarqube     # Server1
sudo docker logs --tail 50 nexus         # Server2
sudo journalctl -u tomcat10 -f           # Server2: Tomcat log (Ubuntu package)
sudo systemctl restart tomcat10
curl -s localhost:9000/api/system/status
free -h && swapon --show                 # memory and swap
hostname -I                              # this server's private IP
```

---

## 10. Instructor notes: recording and resetting

**Before you record**

* Run `./scripts/preflight.sh` on both servers: everything green.
* Warm the caches, so the video has no dead time: `sudo docker pull sonarqube:community sonatype/nexus3`,
  one `./mvnw -v` (downloads Maven), one `trivy fs .` (downloads the vulnerability DB).
* Give each server a different coloured prompt, so viewers always know where you are:

  ```bash
  echo 'PS1="\[\e[1;36m\]SERVER1-build\[\e[0m\]:\w\$ "' >> ~/.bashrc    # Server1 (cyan)
  echo 'PS1="\[\e[1;33m\]SERVER2-run\[\e[0m\]:\w\$ "'   >> ~/.bashrc    # Server2 (yellow)
  ```

* **Keep the real failures in the recording.** Old Maven, `exit 137`, `curl` → `000`, Manager 404:
  diagnosing each one teaches more than a flawless run.

**Reset between takes**

```bash
# Server1
git restore pom.xml && rm -rf target
rm -rf ~/ci                                              # pipeline.sh build counter, workspaces, logs
# set BUILD_NUMBER=1 in scripts/lab.env

# Tomcat: undeploy the app (from Server1)
curl -u "$TOMCAT_USER:$TOMCAT_PASSWORD" "$TOMCAT_URL/manager/text/undeploy?path=/learnsphere"
```

* **Nexus:** Browse → maven-releases → `com/learnsphere` → **Delete folder** (as admin), so 1.0.1 can be published again.
* **SonarQube:** Projects → LearnSphere → Project Settings → Deletion, then recreate it (2.4) and re-attach the gate.
* **From absolute zero:** `sudo docker rm -f sonarqube && sudo docker volume rm sonarqube_data sonarqube_extensions sonarqube_logs`
  (Server1) and `sudo docker rm -f nexus && sudo docker volume rm nexus-data` (Server2).
