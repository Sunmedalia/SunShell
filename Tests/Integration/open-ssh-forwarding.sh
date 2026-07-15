#!/bin/bash
set -euo pipefail

for tool in /usr/bin/ssh /usr/bin/ssh-keygen /usr/sbin/sshd /usr/bin/curl /usr/bin/python3; do
  [[ -x "$tool" ]] || { echo "missing integration dependency: $tool"; exit 0; }
done

root="$(mktemp -d "${TMPDIR:-/tmp}/taskshell-forwarding.XXXXXX")"
pids=()
cleanup() {
  for pid in "${pids[@]:-}"; do kill "$pid" 2>/dev/null || true; done
  wait 2>/dev/null || true
  rm -rf "$root"
}
trap cleanup EXIT INT TERM

free_port() {
  /usr/bin/python3 - <<'PY'
import socket
s=socket.socket(); s.bind(('127.0.0.1',0)); print(s.getsockname()[1]); s.close()
PY
}

wait_http() {
  local url="$1"; shift
  for _ in {1..40}; do
    if /usr/bin/curl --fail --silent --max-time 1 "$@" "$url" | grep -q 'taskshell-forward-ok'; then return 0; fi
    sleep 0.1
  done
  echo "forward did not become reachable: $url" >&2
  return 1
}

chmod 700 "$root"
/usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$root/host_key"
/usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$root/client_key"
cp "$root/client_key.pub" "$root/authorized_keys"
chmod 600 "$root/authorized_keys" "$root/client_key"

ssh_port="$(free_port)"
cat > "$root/sshd_config" <<EOF
Port $ssh_port
ListenAddress 127.0.0.1
HostKey $root/host_key
PidFile $root/sshd.pid
AuthorizedKeysFile $root/authorized_keys
StrictModes no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
AuthenticationMethods publickey
AllowTcpForwarding yes
GatewayPorts no
PermitTunnel no
UsePAM no
LogLevel ERROR
EOF

/usr/sbin/sshd -t -f "$root/sshd_config"
/usr/sbin/sshd -D -e -f "$root/sshd_config" >"$root/sshd.log" 2>&1 &
sshd_pid="$!"
pids+=("$sshd_pid")
sleep 0.3
kill -0 "$sshd_pid"

mkdir "$root/www"
printf 'taskshell-forward-ok\n' > "$root/www/index.html"
target_port="$(free_port)"
/usr/bin/python3 -m http.server "$target_port" --bind 127.0.0.1 --directory "$root/www" >"$root/http.log" 2>&1 &
pids+=("$!")

common=(-N -T -i "$root/client_key" -p "$ssh_port"
  -o BatchMode=yes -o ExitOnForwardFailure=yes -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null -o ControlMaster=no -o ControlPath=none)
destination="$(id -un)@127.0.0.1"

local_port="$(free_port)"
/usr/bin/ssh "${common[@]}" -L "127.0.0.1:$local_port:127.0.0.1:$target_port" "$destination" \
  >"$root/local.log" 2>&1 &
pids+=("$!")
wait_http "http://127.0.0.1:$local_port/"

socks_port="$(free_port)"
/usr/bin/ssh "${common[@]}" -D "127.0.0.1:$socks_port" "$destination" \
  >"$root/socks.log" 2>&1 &
pids+=("$!")
wait_http "http://127.0.0.1:$target_port/" --socks5-hostname "127.0.0.1:$socks_port"

remote_port="$(free_port)"
/usr/bin/ssh "${common[@]}" -R "127.0.0.1:$remote_port:127.0.0.1:$target_port" "$destination" \
  >"$root/remote.log" 2>&1 &
pids+=("$!")
wait_http "http://127.0.0.1:$remote_port/"

conflict_port="$(free_port)"
/usr/bin/python3 -m http.server "$conflict_port" --bind 127.0.0.1 --directory "$root/www" >"$root/conflict-server.log" 2>&1 &
pids+=("$!")
sleep 0.2
set +e
/usr/bin/ssh "${common[@]}" -L "127.0.0.1:$conflict_port:127.0.0.1:$target_port" "$destination" \
  >"$root/conflict.log" 2>&1
status=$?
set -e
[[ $status -ne 0 ]] || { echo "expected occupied port to fail" >&2; exit 1; }

echo "OpenSSH local, remote, SOCKS and occupied-port integration checks passed."
