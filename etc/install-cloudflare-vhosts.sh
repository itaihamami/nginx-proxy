#!/bin/sh
# Run inside nginx-proxy using the files staged by deploy-cloudflare-vhosts.sh.
set -eu
LC_ALL=C
export LC_ALL

work=$1
vhosts=/etc/nginx/vhost.d
active=/etc/nginx/conf.d/default.conf
marker='# Managed by deploy-cloudflare-vhosts.sh.'
bootstrap_marker='# Staging only. Rendered from the existing Cloudflare config and published IP lists.'
range_include='include /var/lib/cloudflare/trusted-proxies.conf;'
changed=no
swapped=no
complete=no
pending=''

fail() {
    printf 'cloudflare-vhosts: %s\n' "$*" >&2
    exit 1
}

case "$work" in
    /tmp/cloudflare-vhosts.*) ;;
    *) fail 'Unexpected deployment work directory.' ;;
esac
case "${work#/tmp/cloudflare-vhosts.}" in
    ''|*[!a-zA-Z0-9]*) fail 'Unexpected deployment work directory.' ;;
esac
[ -d "$work" ] && [ ! -L "$work" ] || fail 'Deployment work directory is missing.'

# Replace a config atomically on its destination filesystem.
publish() {
    pending=$(mktemp "$(dirname -- "$2")/.cloudflare-vhost.XXXXXX")
    install -m 644 "$1" "$pending"
    mv -fT -- "$pending" "$2"
    pending=''
}

cleanup() {
    if [ -n "$pending" ]; then rm -f -- "$pending"; fi
    if [ "$complete" = no ] && [ "$changed" = yes ]; then
        while IFS= read -r host; do
            if [ -f "$work/previous/$host" ]; then
                publish "$work/previous/$host" "$vhosts/$host"
            else
                rm -f -- "$vhosts/$host"
            fi
        done < "$work/changed-hosts"
        if [ "$swapped" = yes ] && cmp -s "$active" "$work/check/default.conf"; then
            publish "$work/previous.conf" "$active"
            nginx -t && nginx -s reload || true
        elif ! cmp -s "$active" "$work/previous.conf"; then
            printf '%s\n' 'cloudflare-vhosts: docker-gen changed the live config during rollback; check nginx before reloading.' >&2
        fi
    fi
    rm -rf -- "$work"
}

trap cleanup EXIT
trap 'exit 1' HUP INT TERM

# Lock the existing volume directory so two deployments cannot overlap.
exec 9< "$vhosts"
flock -n 9 || fail 'Another vhost deployment is running.'
if [ -e /etc/nginx/conf.d/cloudflare.conf ]; then
    fail 'The global Cloudflare override is loaded. Select the base Compose configuration first.'
fi

# Accept exact DNS names only, never paths, regexes, or wildcards.
awk '
    { sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, ""); }
    /^#/ || /^$/ { next }
    {
        count = split($0, labels, /\./)
        if (length($0) > 253 || count < 2) exit 1
        for (i = 1; i <= count; i++)
            if (length(labels[i]) > 63 ||
                labels[i] !~ /^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/) exit 1
        print
    }
' "$work/hosts.txt" > "$work/desired" || fail 'Invalid hostname in the Cloudflare vhost list.'
sort -u "$work/desired" -o "$work/desired"

# Recognize the original staging prototype without adopting arbitrary vhost files.
is_bootstrap() {
    [ "$(sed -n '1p' "$1")" = "$bootstrap_marker" ] || return 1
    sed '1d; /^set_real_ip_from [0-9A-Fa-f:.][0-9A-Fa-f:.]*\/[0-9][0-9]*;$/d' "$1" |
        cmp -s - "$work/rules-without-ranges"
}

sed "\|^$range_include\$|d" "$work/cloudflare.conf" > "$work/rules-without-ranges"
cp "$work/desired" "$work/targets"
for path in "$vhosts"/*; do
    [ -f "$path" ] && [ ! -L "$path" ] || continue
    if [ "$(sed -n '1p' "$path")" = "$marker" ]; then
        host=${path##*/}
        case "$host" in
            ''|*[!a-z0-9.-]*) fail 'Unexpected managed file name.' ;;
        esac
        printf '%s\n' "$host" >> "$work/targets"
    fi
done
sort -u "$work/targets" -o "$work/targets"
[ -s "$work/targets" ] || { printf '%s\n' 'No Cloudflare vhosts to deploy.'; exit 0; }

mkdir "$work/previous" "$work/rendered" "$work/check"
: > "$work/changed-hosts"
while IFS= read -r host; do
    path="$vhosts/$host"
    [ ! -L "$path" ] || fail "Refusing to replace symlink: $host"
    if [ -e "$path" ]; then
        [ -f "$path" ] || fail "Not a regular vhost file: $host"
        if [ "$(sed -n '1p' "$path")" != "$marker" ] && ! is_bootstrap "$path"; then
            fail "Existing vhost is not managed by this command: $host"
        fi
        cp -p "$path" "$work/previous/$host"
    fi
done < "$work/targets"

if [ -s "$work/desired" ]; then
    sh "$work/cloudflare-entrypoint.sh" --refresh-only "$work"
    while IFS= read -r host; do
        {
            printf '%s\n' "$marker"
            # The exact-match glob preserves nginx-proxy's default vhost if present.
            printf '%s\n' 'include /etc/nginx/vhost.d/defaul[t];'
            awk -v marker="$range_include" -v list="$work/trusted-proxies.conf" '
                $0 == marker {
                    while ((getline row < list) > 0) if (row !~ /^#/) print row
                    count++
                    next
                }
                { print }
                END { if (count != 1) exit 1 }
            ' "$work/cloudflare.conf"
        } > "$work/rendered/$host"
    done < "$work/desired"
fi

cp -p "$active" "$work/previous.conf"
while IFS= read -r host; do
    if [ -f "$work/rendered/$host" ]; then
        cmp -s "$work/rendered/$host" "$vhosts/$host" && continue
        printf '%s\n' "$host" >> "$work/changed-hosts"
        changed=yes
        publish "$work/rendered/$host" "$vhosts/$host"
    else
        printf '%s\n' "$host" >> "$work/changed-hosts"
        changed=yes
        rm -- "$vhosts/$host"
    fi
done < "$work/targets"

# nginx-proxy sets RESOLVERS during startup, after the container environment is read.
for entry in /proc/[0-9]*/comm; do
    if IFS= read -r process < "$entry" && [ "$process" = docker-gen ]; then
        RESOLVERS=$(tr '\000' '\n' < "${entry%/comm}/environ" | sed -n 's/^RESOLVERS=//p')
        export RESOLVERS
        break
    fi
done
docker-gen /app/nginx.tmpl "$work/check/default.conf"
while IFS= read -r host; do
    grep -Fq "include $vhosts/$host;" "$work/check/default.conf" ||
        fail "The proxy has no generated vhost for $host. Start that site and retry."
done < "$work/desired"

# Permit changes only to the per-host include and its default fallback.
without_managed_includes() {
    awk '
        FILENAME == ARGV[1] { hosts[$0] = 1; next }
        $1 == "server_name" { host = $2; sub(/;$/, "", host) }
        $1 == "include" && (host in hosts) &&
            ($2 == "/etc/nginx/vhost.d/" host ";" || $2 == "/etc/nginx/vhost.d/default;") { next }
        NF
    ' "$work/targets" "$1"
}
without_managed_includes "$work/previous.conf" > "$work/baseline"
without_managed_includes "$work/check/default.conf" > "$work/candidate"
cmp -s "$work/baseline" "$work/candidate" ||
    fail 'Generated config contains changes outside the selected vhosts.'

if [ "$changed" = no ] && cmp -s "$active" "$work/check/default.conf"; then
    complete=yes
    printf '%s\n' 'Cloudflare vhosts are already up to date.'
    exit 0
fi

for file in /etc/nginx/conf.d/*.conf; do
    if [ "$file" != "$active" ]; then cp -p "$file" "$work/check/"; fi
done
awk -v candidate="$work/check/*.conf" '
    /include \/etc\/nginx\/conf.d\/\*.conf;/ {
        sub(/\/etc\/nginx\/conf.d\/\*.conf/, candidate)
        count++
    }
    { print }
    END { if (count != 1) exit 1 }
' /etc/nginx/nginx.conf > "$work/nginx.conf"
nginx -t -c "$work/nginx.conf"
cmp -s "$active" "$work/previous.conf" || fail 'docker-gen changed the running config. Run the deployment again.'

changed=yes
publish "$work/check/default.conf" "$active"
swapped=yes
nginx -t
nginx -s reload
complete=yes
printf '%s\n' 'Cloudflare vhost deployment loaded.'
