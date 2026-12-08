#!/usr/bin/env bash
# =============================================================================
#  Run on Server2. Pulls one version of LearnSphere from Nexus and deploys it to
#  the local Tomcat. Use it for the first deployment, and to roll back:
#
#     sudo -E ./scripts/deploy-to-tomcat.sh 1.0.7      # deploy (or roll back to) 1.0.7
#
#  Environment (export before running):
#     NEXUS_USER  NEXUS_PASSWORD      required
#     NEXUS_URL                       default http://localhost:8081 (Nexus runs on this server)
#     CATALINA_BASE                   default /var/lib/tomcat10 (Ubuntu's tomcat10 package)
#                                     use /opt/tomcat for a Tomcat installed from the tarball
#     TOMCAT_OWNER                    default tomcat
# =============================================================================
set -Eeuo pipefail

VERSION="${1:?Usage: $0 <version>   e.g. $0 1.0.7}"
APP=learnsphere
NEXUS_URL="${NEXUS_URL:-http://localhost:8081}"
NEXUS_USER="${NEXUS_USER:?export NEXUS_USER first}"
NEXUS_PASSWORD="${NEXUS_PASSWORD:?export NEXUS_PASSWORD first}"
CATALINA_BASE="${CATALINA_BASE:-/var/lib/tomcat10}"
TOMCAT_OWNER="${TOMCAT_OWNER:-tomcat}"
WEBAPPS="$CATALINA_BASE/webapps"

[[ -d "$WEBAPPS" ]] || { echo "✗ $WEBAPPS not found. Set CATALINA_BASE (e.g. /opt/tomcat)."; exit 1; }

URL="$NEXUS_URL/repository/maven-releases/com/learnsphere/$APP/$VERSION/$APP-$VERSION.war"

# Download next to webapps/, not into it: Tomcat would try to deploy a half-written .war.
# Same filesystem as webapps/, so the final mv is atomic.
TMP=$(mktemp "$CATALINA_BASE/.$APP-$VERSION.XXXXXX")
trap 'rm -f "$TMP"' EXIT

echo "→ Downloading $URL"
curl -fsS -u "$NEXUS_USER:$NEXUS_PASSWORD" -o "$TMP" "$URL"

echo "→ Verifying checksum against Nexus"
EXPECTED=$(curl -fsS -u "$NEXUS_USER:$NEXUS_PASSWORD" "$URL.sha1" | cut -d' ' -f1)
ACTUAL=$(sha1sum "$TMP" | cut -d' ' -f1)
[[ "$EXPECTED" == "$ACTUAL" ]] || { echo "✗ Checksum mismatch!"; exit 1; }

echo "→ Deploying to $WEBAPPS/$APP.war"
chown "$TOMCAT_OWNER:$TOMCAT_OWNER" "$TMP"
chmod 644 "$TMP"
mv -f "$TMP" "$WEBAPPS/$APP.war"

echo "→ Waiting for Tomcat to start version $VERSION"
for _ in $(seq 1 30); do
  if curl -fsS "http://localhost:8080/$APP/health" 2>/dev/null | grep -q "\"version\":\"$VERSION\""; then
    curl -fsS "http://localhost:8080/$APP/health"; echo
    echo "✓ $APP $VERSION is live: http://<SERVER2_PUBLIC_IP>:8080/$APP/"
    exit 0
  fi
  sleep 2
done
echo "✗ Version $VERSION did not come up. Check the Tomcat log:"
echo "    sudo journalctl -u tomcat10 -n 100 --no-pager      (Ubuntu package)"
echo "    sudo tail -n 100 $CATALINA_BASE/logs/catalina.out  (tarball install)"
exit 1
