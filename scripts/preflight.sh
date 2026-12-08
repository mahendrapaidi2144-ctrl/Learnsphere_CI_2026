#!/usr/bin/env bash
# =============================================================================
#  Pre-flight check: run it BEFORE the lab, on each server. Every check here is a
#  problem that has already cost someone an hour.
#
#     ./scripts/preflight.sh server1 <SERVER2_PRIVATE_IP>     # on the build server
#     ./scripts/preflight.sh server2                          # on the Nexus/Tomcat server
#
#  ✅ ok   ⚠️  works, but fix it soon   ❌ fix it before you start
# =============================================================================
set -uo pipefail

ROLE="${1:-}"
SERVER2_IP="${2:-}"
FAILS=0; WARNS=0

ok()   { printf '  ✅ %s\n' "$*"; }
warn() { printf '  ⚠️  %s\n' "$*"; WARNS=$((WARNS+1)); }
bad()  { printf '  ❌ %s\n' "$*"; FAILS=$((FAILS+1)); }
hint() { printf '       → %s\n' "$*"; }
section() { printf '\n\033[1m%s\033[0m\n' "$*"; }
have() { command -v "$1" >/dev/null 2>&1; }
http_code() { curl -s -o /dev/null -m 5 -w '%{http_code}' "$@" 2>/dev/null || true; }

# version_ge 3.8.7 3.9.0  → false
version_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" = "$2" ]; }

java_major() {   # java_major /path/to/java  → 21
  "${1:-java}" -version 2>&1 | awk -F'"' '/version/ {split($2,v,"."); print (v[1]=="1") ? v[2] : v[1]; exit}'
}

check_memory() {
  local need_gb=$1 mem_kb swap_kb total_gb
  mem_kb=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
  swap_kb=$(awk '/SwapTotal/ {print $2}' /proc/meminfo)
  total_gb=$(( (mem_kb + swap_kb) / 1024 / 1024 ))
  printf '  ℹ️  RAM %s GB, swap %s GB\n' "$((mem_kb/1024/1024))" "$((swap_kb/1024/1024))"
  if (( total_gb + 1 < need_gb )); then
    bad "RAM + swap is below ${need_gb} GB: the container will be OOM-killed (exit 137)"
    hint "use a bigger VM, or add swap: see section 0.3 of the lab guide"
  elif (( swap_kb == 0 )); then
    warn "no swap configured (a memory spike will kill a container)"
    hint "see section 0.3 of the lab guide"
  else
    ok "memory looks sufficient"
  fi
  if (( swap_kb > 0 )) && ! grep -qs swap /etc/fstab; then
    warn "swap is on, but not in /etc/fstab: it disappears after a reboot"
  fi
}

check_disk() {
  local free_gb
  free_gb=$(df -BG --output=avail "$HOME" | tail -1 | tr -dc '0-9')
  if (( free_gb < 10 )); then bad "only ${free_gb} GB free disk (need 10+)"; else ok "${free_gb} GB free disk"; fi
}

check_docker_container() {   # check_docker_container sonarqube
  if ! have docker; then bad "docker not installed"; return; fi
  ok "docker $(docker --version | awk '{print $3}' | tr -d ,)"
  local state
  state=$(sudo docker inspect -f '{{.State.Status}}' "$1" 2>/dev/null || true)
  case "$state" in
    running) ok "container '$1' is running" ;;
    "")      warn "container '$1' does not exist yet (fine before you create it)" ;;
    *)       bad "container '$1' is $state"; hint "sudo docker start $1 && sudo docker logs --tail 50 $1" ;;
  esac
  local policy
  policy=$(sudo docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$1" 2>/dev/null || true)
  if [[ -n "$policy" && "$policy" != "unless-stopped" && "$policy" != "always" ]]; then
    warn "container '$1' will not come back after a reboot (restart policy: ${policy:-none})"
    hint "sudo docker update --restart unless-stopped $1"
  fi
}

# -----------------------------------------------------------------------------
server1() {
  section "Server1 (build server)"

  section "Tools"
  if have git; then ok "git $(git --version | awk '{print $3}')"; else bad "git not installed"; fi

  if have java; then
    local jm; jm=$(java_major java)
    if [[ "$jm" == "21" ]]; then ok "java $jm"; else bad "java is $jm, need 21"; hint "sudo apt install -y openjdk-21-jdk"; fi
  else bad "java not installed"; hint "sudo apt install -y openjdk-21-jdk"; fi

  if [[ -x ./mvnw ]]; then
    ok "Maven Wrapper found: use ./mvnw (it downloads Maven $(grep -o 'apache-maven/[0-9.]*' .mvn/wrapper/maven-wrapper.properties | cut -d/ -f2))"
  else
    warn "run this from the project folder to check ./mvnw"
  fi
  if have mvn; then
    local mv; mv=$(mvn -v 2>/dev/null | awk '/Apache Maven/ {print $3; exit}')
    if version_ge "$mv" 3.9.0; then ok "system mvn $mv"
    else warn "system mvn is $mv (Ubuntu's apt version). Too old for versions:set: use ./mvnw"; fi
  fi

  if have trivy; then ok "trivy $(trivy --version 2>/dev/null | awk '/Version/ {print $2; exit}')"
  else bad "trivy not installed"; hint "https://trivy.dev/latest/getting-started/installation/"; fi

  section "SonarQube"
  local mmc; mmc=$(sysctl -n vm.max_map_count 2>/dev/null || echo 0)
  if (( mmc >= 524288 )); then ok "vm.max_map_count=$mmc"
  else bad "vm.max_map_count=$mmc (SonarQube needs 524288)"; hint "lab guide 2.1"; fi
  if [[ -f /etc/sysctl.d/99-sonarqube.conf ]]; then ok "kernel settings persist after reboot"
  else warn "/etc/sysctl.d/99-sonarqube.conf missing: settings are lost on reboot"; fi
  check_docker_container sonarqube
  local st; st=$(curl -s -m 5 http://localhost:9000/api/system/status 2>/dev/null || true)
  if [[ "$st" == *'"UP"'* ]]; then ok "SonarQube is UP on :9000"
  elif [[ -n "$st" ]]; then warn "SonarQube answers but is not UP yet: $st"
  else warn "SonarQube not answering on :9000 (fine before step 2.2)"; fi

  section "Resources"
  check_memory 8
  check_disk

  section "Network to Server2"
  if [[ -z "$SERVER2_IP" ]]; then
    warn "pass Server2's private IP to test it: ./scripts/preflight.sh server1 10.0.0.5"
  else
    local mine; mine=$(hostname -I | awk '{print $1}')
    if [[ "$mine" == "$SERVER2_IP" ]]; then
      bad "Server2's IP ($SERVER2_IP) is THIS server's own IP"
      hint "the VMs are in different VNets with overlapping address space. Put both in ONE VNet (lab guide 0.1)"
    fi
    local c
    c=$(http_code "http://$SERVER2_IP:8081/service/rest/v1/status")
    case "$c" in
      200) ok "Nexus reachable at $SERVER2_IP:8081" ;;
      000) bad "Nexus NOT reachable at $SERVER2_IP:8081"; hint "same VNet? NSG? is Nexus running? (curl -v to see more)" ;;
      *)   warn "Nexus at $SERVER2_IP:8081 answered HTTP $c" ;;
    esac
    c=$(http_code "http://$SERVER2_IP:8080/")
    case "$c" in
      000) bad "Tomcat NOT reachable at $SERVER2_IP:8080"; hint "same VNet? NSG? sudo systemctl status tomcat10 on Server2" ;;
      *)   ok "Tomcat reachable at $SERVER2_IP:8080 (HTTP $c)" ;;
    esac
    c=$(http_code "http://$SERVER2_IP:8080/manager/text/list")
    case "$c" in
      401) ok "Tomcat Manager answers (401 = asks for a password, as it should)" ;;
      403) bad "Tomcat Manager refuses this server (403)"; hint "add Server1's private IP to the RemoteAddrValve (lab guide 4.2)" ;;
      404) bad "Tomcat Manager is not installed (404)"; hint "on Server2: sudo apt install -y tomcat10-admin" ;;
      000) ;;
      *)   warn "Tomcat Manager answered HTTP $c" ;;
    esac
  fi
}

# -----------------------------------------------------------------------------
server2() {
  section "Server2 (Nexus + Tomcat)"

  section "Nexus"
  check_docker_container nexus
  local c; c=$(http_code http://localhost:8081/service/rest/v1/status/writable)
  if [[ "$c" == "200" ]]; then ok "Nexus is up and writable on :8081"
  else warn "Nexus not ready on :8081 (HTTP $c). It takes 2-4 minutes to start"; fi

  section "Tomcat"
  local svc=""
  for s in tomcat10 tomcat11 tomcat; do
    if systemctl list-unit-files "$s.service" 2>/dev/null | grep -q "^$s.service"; then svc=$s; break; fi
  done
  if [[ -z "$svc" ]]; then
    bad "no tomcat service found"; hint "sudo apt install -y tomcat10 tomcat10-admin"
  else
    if systemctl is-active --quiet "$svc"; then ok "service $svc is running"; else bad "service $svc is not running"; hint "sudo systemctl start $svc"; fi
    if systemctl is-enabled --quiet "$svc"; then ok "service $svc starts on boot"; else warn "service $svc does not start on boot"; hint "sudo systemctl enable $svc"; fi
  fi

  local home="" pid=""
  pid=$(pgrep -f 'org.apache.catalina.startup.Bootstrap' | head -1 || true)
  if [[ -n "$pid" ]]; then
    local tjava; tjava=$(readlink -f "/proc/$pid/exe" 2>/dev/null || sudo readlink -f "/proc/$pid/exe")
    local jm; jm=$(java_major "$tjava")
    if [[ "$jm" == "21" ]]; then ok "Tomcat runs on Java $jm ($tjava)"
    else bad "Tomcat runs on Java $jm, the app needs 21 (UnsupportedClassVersionError)"; hint "set JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64 in /etc/default/$svc, then restart"; fi
    home=$(tr '\0' '\n' < "/proc/$pid/cmdline" 2>/dev/null | sed -n 's/^-Dcatalina.home=//p' | head -1)
  fi
  if [[ -n "$home" && -x "$home/bin/version.sh" ]]; then
    local tv; tv=$("$home/bin/version.sh" 2>/dev/null | awk '/Server number/ {print $3}')
    if version_ge "$tv" 10.1; then ok "Tomcat $tv"
    else bad "Tomcat $tv: the app needs 10.1+ (jakarta.servlet)"; fi
  fi

  c=$(http_code http://localhost:8080/manager/text/list)
  case "$c" in
    401) ok "Tomcat Manager installed" ;;
    404) bad "Tomcat Manager not installed"; hint "sudo apt install -y tomcat10-admin" ;;
    *)   warn "Tomcat Manager answered HTTP $c" ;;
  esac

  if grep -qs 'manager-script' /etc/tomcat10/tomcat-users.xml "$home/conf/tomcat-users.xml" 2>/dev/null \
     || sudo grep -qs 'manager-script' /etc/tomcat10/tomcat-users.xml "$home/conf/tomcat-users.xml" 2>/dev/null; then
    ok "a manager-script user exists"
  else
    warn "no manager-script user yet (lab guide 4.1)"
  fi

  local desc=/etc/tomcat10/Catalina/localhost/manager.xml
  if [[ -f "$desc" ]]; then
    if grep -q RemoteAddrValve "$desc"; then ok "Manager is locked to allowed IPs ($desc)"
    else warn "Manager accepts logins from ANY IP: $desc has no RemoteAddrValve"; hint "lab guide 4.2"; fi
  fi

  section "Resources"
  check_memory 6
  check_disk
}

case "$ROLE" in
  server1) server1 ;;
  server2) server2 ;;
  *) echo "Usage: $0 server1 <SERVER2_PRIVATE_IP>   |   $0 server2"; exit 2 ;;
esac

printf '\n'
if (( FAILS > 0 )); then
  printf '\033[1;31m%s problem(s) to fix, %s warning(s).\033[0m\n' "$FAILS" "$WARNS"; exit 1
elif (( WARNS > 0 )); then
  printf '\033[1;33mReady, with %s warning(s).\033[0m\n' "$WARNS"
else
  printf '\033[1;32mAll checks passed. Ready for the lab.\033[0m\n'
fi
