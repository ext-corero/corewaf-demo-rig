#!/usr/bin/env bash
# publish-deployment.sh — the rig's stand-in for CI/CD deployment publishing
# (RIG_LAUNCH=loader). Publishes what the System Loader reads, to the rig's
# deployment-plane registry (a local registry:2 on the rig host by default):
#
#   <registry>/<deployment_ns>/<service>:current          every service bundle
#                                                         (orchestrator package push)
#   <registry>/<deployment_ns>/zone-<zone>-seed:current   the zone, as Terraform's
#   <registry>/<deployment_ns>/zone-<zone>-seed:<release> tf-apply pushes it (oras);
#                                                         :<release> is the dns
#                                                         service's asset ref
#
# Images stay on the image registry (ECR). Re-run after editing a service or
# the zone, then `qemu/rig-qemu stack <node>` (or `systemctl reload
# corewaf-system-loader` in the guest) to pick the change up.
#
# Env: RIG_DEPLOYMENT_REGISTRY (default 192.168.150.1:5055), RIG_DEPLOYMENT_NS,
# RIG_RELEASE, RIG_LOADER_ORCHESTRATOR_IMAGE (an orchestrator with package push).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REG="${RIG_DEPLOYMENT_REGISTRY:-192.168.150.1:5055}"
NS="${RIG_DEPLOYMENT_NS:-io.corewaf.ghcr/deployments/rig-demo}"
RELEASE="${RIG_RELEASE:-0.0.1}"
ZONE="${RIG_DOMAIN:-rig.internal}"
OIMG="${RIG_LOADER_ORCHESTRATOR_IMAGE:-corewaf/orchestrator:loader-dev}"
log() { printf '[publish] %s\n' "$*"; }

command -v oras >/dev/null || { echo "oras not found (qemu/rig-qemu prep installs it)" >&2; exit 1; }
docker image inspect "$OIMG" >/dev/null 2>&1 || { echo "orchestrator image $OIMG not found on this host — build it from the orchestrator repo" >&2; exit 1; }

# The local deployment registry (persistent volume; plain HTTP, rig-only).
if [[ "$REG" == 192.168.* || "$REG" == 127.* || "$REG" == localhost* ]]; then
    if ! docker inspect rig-deploy-registry >/dev/null 2>&1; then
        log "starting the local deployment registry on $REG"
        docker run -d --name rig-deploy-registry --restart unless-stopped \
            -p "$REG:5000" -v rig-deploy-registry:/var/lib/registry registry:2 >/dev/null
    fi
    docker start rig-deploy-registry >/dev/null 2>&1 || true
    for _ in $(seq 1 30); do curl -fs "http://$REG/v2/" >/dev/null && break; sleep 1; done
    curl -fs "http://$REG/v2/" >/dev/null || { echo "registry at $REG not answering" >&2; exit 1; }
fi

# Service bundles: everything any role runs.
mapfile -t services < <(grep -hv '^\s*\(#\|$\)' "$HERE"/services/roles/* | sort -u)
for svc in "${services[@]}"; do
    log "bundle $svc -> $REG/$NS/$svc:current"
    docker run --rm --network host -v "$HERE/services/$svc:/svc:ro" "$OIMG" \
        package push --manifest /svc/service.json --ref "$REG/$NS/$svc:current" \
        --plain-http --no-sign >/dev/null
done

# The zone artifact, shaped exactly like tf-apply's (single plain layer).
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
cp "$HERE/seed/$ZONE.zone" "$tmp/$ZONE.zone"
for tag in current "$RELEASE"; do
    log "zone -> $REG/$NS/zone-$ZONE-seed:$tag"
    (cd "$tmp" && oras push --plain-http --artifact-type application/vnd.corewaf.dns.zone \
        "$REG/$NS/zone-$ZONE-seed:$tag" "$ZONE.zone:application/vnd.corewaf.dns.zone" >/dev/null)
done
log "done: ${#services[@]} bundles + zone on $REG/$NS"
