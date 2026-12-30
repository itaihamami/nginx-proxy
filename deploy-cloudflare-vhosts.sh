#!/bin/sh
set -eu

if [ "$#" -gt 1 ]; then
    printf '%s\n' 'Usage: sh deploy-cloudflare-vhosts.sh [hostname-list]' >&2
    exit 2
fi

proxy_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
hosts=${1:-"$proxy_dir/etc/cloudflare-vhosts.txt"}
if [ ! -f "$hosts" ] || [ ! -r "$hosts" ]; then
    printf '%s\n' 'Cannot read the Cloudflare hostname list.' >&2
    exit 1
fi
case "$hosts" in
    /*) ;;
    *) hosts=$PWD/$hosts ;;
esac
cd "$proxy_dir"

# Stage inputs in the running proxy without changing its mounts or entrypoint.
work_dir=$(docker compose exec -T nginx-proxy mktemp -d /tmp/cloudflare-vhosts.XXXXXX)
cleanup() {
    docker compose exec -T nginx-proxy rm -rf -- "$work_dir" >/dev/null
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

docker compose cp "$hosts" "nginx-proxy:$work_dir/hosts.txt"
docker compose cp etc/cloudflare.conf "nginx-proxy:$work_dir/cloudflare.conf"
docker compose cp etc/cloudflare-entrypoint.sh "nginx-proxy:$work_dir/cloudflare-entrypoint.sh"
# The installer owns cleanup once it can start writing and rolling back vhosts.
trap - EXIT HUP INT TERM
exec docker compose exec -T nginx-proxy sh -s -- "$work_dir" < etc/install-cloudflare-vhosts.sh
