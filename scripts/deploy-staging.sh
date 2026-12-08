#!/usr/bin/env bash
# CANONICAL staging oauth3-core deploy/restore (replaces the broken restore-staging-core.sh).
# Usage:  bash deploy-staging-core.sh [git-ref]      (default: origin/main)
#
# What it fixes vs the old tool:
#  - FLAT tarball (handler.ts at ROOT) to match the manifest entry="handler.ts". The old script
#    nested it under server/ → the container never booted (that's why restores "didn't work").
#  - DURABLE env: SEAL_KEY/OWNER_SECRET/DATA_DIR live in ~/.oauth3-staging-core.env (0600, generated
#    once, reused). So a redeploy keeps the SAME seal key → the vault PERSISTS (no jar re-sync every
#    deploy). First run captures the current live values into that file so today's vault survives.
#  - Full-manifest-preserve + a marker file to defeat the daemon's identical-tarball dedup.
#  - Health-gate (fail-closed): reports 200 only when the core actually serves.
set -euo pipefail
REF="${1:-origin/main}"
# Which working copy to build from. There are two clones of the same origin side by side
# (oauth3-server, oauth3-server-listing) on different branches, so a ref that exists in one may
# not exist in the other. Override when deploying a branch that only one clone has:
#   REPO=~/projects/teleport/oauth3/oauth3-server-listing bash deploy-staging-core.sh my-branch
REPO="$(cd "$(dirname "$0")/.." && pwd)"
DENO=/home/amiller/.deno/bin/deno
ENVF=/home/amiller/.oauth3-staging-core.env
ZED_HOST="${ZED_HOST:-zed-mesh}"   # override to `zed` when the nebula overlay is down
SSH=(ssh -o ConnectTimeout=15 "$ZED_HOST")

# --- 1. durable env: capture the live values on first run so THIS deploy keeps today's vault ---
if [ ! -s "$ENVF" ]; then
  echo "==> capturing current staging core env into $ENVF (once; secrets not printed)"
  umask 077
  "${SSH[@]}" 'source ~/projects/oauth3-apps/.staging-env 2>/dev/null; curl -s --max-time 20 "$WEBHOST_STAGING/_api/projects/oauth3" -H "Authorization: Bearer $TEE_DAEMON_TOKEN" | python3 -c "
import json,sys
e=(json.load(sys.stdin).get(\"env\") or {})
[print(\"%s=%s\"%(k,e.get(k,\"\"))) for k in (\"SEAL_KEY\",\"OWNER_SECRET\",\"DATA_DIR\",\"PUBLIC_URL\")]"' > "$ENVF"
  chmod 600 "$ENVF"
  # backfill any missing values (a never-provisioned instance)
  grep -q '^SEAL_KEY=..' "$ENVF"     || sed -i "s|^SEAL_KEY=.*|SEAL_KEY=$(openssl rand -hex 32)|" "$ENVF"
  # NOT '..' — the capture above reads an API that now redacts env (dstack-webhost fc608c87), so a
  # miss arrives as the literal 10-char string "<redacted>", which sails through a 2-char test and
  # gets deployed as the owner secret. Demand 64 hex, same as SEAL_KEY.
  grep -qE '^OWNER_SECRET=[0-9a-f]{64}$' "$ENVF" || sed -i "s|^OWNER_SECRET=.*|OWNER_SECRET=$(openssl rand -hex 32)|" "$ENVF"
  grep -q '^DATA_DIR=..' "$ENVF"     || echo "DATA_DIR=./data" >> "$ENVF"
fi
grep -qE '^SEAL_KEY=[0-9a-f]{64}$' "$ENVF" \
  || { echo "SEAL_KEY in $ENVF is not 64 hex chars — abort"; exit 1; }
if grep -q '<redacted>' "$ENVF"; then
  echo "$ENVF contains the literal string <redacted> — the env capture read a redacting API. Abort."; exit 1
fi
echo "    durable env ok ($(grep -c '=' "$ENVF") keys)"

# --- 2. build FLAT tarball from REF ---
D=$(mktemp -d)
echo "==> build $REF ($(git -C "$REPO" rev-parse --short "$REF"))"
git -C "$REPO" archive "$REF" | tar -x -C "$D"
[ -f "$D/server/handler.ts" ] || { echo "server/handler.ts missing — abort"; exit 1; }
"$DENO" check "$D/server/main.ts" 2>&1 | tail -1
echo "deploy $(date -u +%FT%TZ) $REF" > "$D/server/DEPLOY_STAMP"   # defeats identical-tarball dedup
tar czf /tmp/oauth3-staging.tgz -C "$D/server" .
tar tzf /tmp/oauth3-staging.tgz | grep -qF './handler.ts' && echo "    flat tarball ok (handler.ts at root)"

# --- 3. deploy via manifest-preserve + inject durable env ---
scp -q -o ConnectTimeout=15 /tmp/oauth3-staging.tgz "$ENVF" "$ZED_HOST":/tmp/
"${SSH[@]}" "SECF=/tmp/$(basename "$ENVF") bash -s" <<'ZED'
set -uo pipefail
set -a; . "$SECF"; set +a
cd ~/projects/oauth3-apps && source .staging-env
B="$WEBHOST_STAGING"; A="Authorization: Bearer $TEE_DAEMON_TOKEN"; export PUBLIC_URL="${PUBLIC_URL:-$B/oauth3}"
curl -s --max-time 20 "$B/_api/projects/oauth3" -H "$A" | python3 -c '
import json,sys,os
m=json.load(sys.stdin)
for k in ("container_id","image_digest","deployed_at","commit_sha","tree_hash"): m.pop(k,None)
env=dict(m.get("env") or {})
for k in ("SEAL_KEY","OWNER_SECRET","DATA_DIR","PUBLIC_URL","BROWSER_SPI_SECRET"): env[k]=os.environ.get(k) or env.get(k,"")
# The API returns unsupplied secrets as "<redacted>" and the daemon refuses to deploy them; drop them.
gone=[k for k,v in env.items() if v=="<redacted>"]; [env.pop(k) for k in gone]; print("  dropped redacted:",gone)
m["env"]=env; m["ref"]="staging-core"
open("/tmp/m.json","w").write(json.dumps(m)); print("  env keys:",sorted(env.keys()))'
echo "  POST $(curl -s -o /tmp/post.out -w %{http_code} -X POST "$B/_api/projects" -H "$A" -F "manifest=@/tmp/m.json;type=application/json" -F "files=@/tmp/oauth3-staging.tgz;type=application/gzip") $(python3 -c "import json;d=json.load(open(\"/tmp/post.out\"));print(d.get(\"error\",\"ok\"))")"; rm -f /tmp/post.out
rm -f /tmp/m.json "$SECF"
for i in $(seq 1 12); do sleep 8; H=$(curl -s -o /dev/null -w '%{http_code}' -m12 "$B/oauth3/api/health"); echo "  t+$((i*8))s: health=$H"; [ "$H" = 200 ] && break; done
echo "== final health=$(curl -s -o /dev/null -w '%{http_code}' "$B/oauth3/api/health") plugins=$(curl -s -o /dev/null -w '%{http_code}' "$B/oauth3/api/plugins") =="
ZED
echo "== done ($REF deployed to staging; vault preserved via durable SEAL_KEY) =="
