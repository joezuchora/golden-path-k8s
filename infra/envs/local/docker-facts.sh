#!/usr/bin/env bash
# docker-facts.sh <workload-cluster>: Terraform external data source (D-122). Prints the kind network's /16 prefix and the
# workload cluster control plane's address on it, which kind doesn't expose, as JSON.
set -euo pipefail
sub="$(docker network inspect kind --format '{{range .IPAM.Config}}{{.Subnet}} {{end}}' | tr ' ' '\n' | grep -E '^[0-9.]+/16$' | head -1)"
ip="$(docker inspect "$1-control-plane" --format '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}')"
[ -n "$sub" ] || { echo "the kind network has no IPv4 /16 subnet; see docs/getting-started.md (subnet clashes)" >&2; exit 1; }
[ -n "$ip" ] || { echo "no address for $1-control-plane on the kind network" >&2; exit 1; }
printf '{"prefix":"%s","ip":"%s"}\n' "$(echo "$sub" | cut -d. -f1-2)" "$ip"
