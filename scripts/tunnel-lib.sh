TUNNEL_STATE=/tmp/tunnel
mkdir -p "$TUNNEL_STATE"

is_pid_alive() {
  local pid="$1"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && ! ps -p "$pid" -o stat= 2>/dev/null | grep -q 'Z'
}

tunnel_mode() { cat "$TUNNEL_STATE/mode_$1" 2>/dev/null || echo bore; }
tunnel_mode_set() { printf '%s' "$2" > "$TUNNEL_STATE/mode_$1"; }
tunnel_fails() { cat "$TUNNEL_STATE/fail_$1" 2>/dev/null || echo 0; }
tunnel_fails_set() { printf '%s' "$2" > "$TUNNEL_STATE/fail_$1"; }
tunnel_failwin() { cat "$TUNNEL_STATE/failwin_$1" 2>/dev/null || echo 0; }
tunnel_failwin_set() { printf '%s' "$2" > "$TUNNEL_STATE/failwin_$1"; }
tunnel_pid_set() { printf '%s' "$2" > "$TUNNEL_STATE/pid_$1"; }
tunnel_pid_get() { cat "$TUNNEL_STATE/pid_$1" 2>/dev/null || true; }
tunnel_url_set() { printf '%s' "$2" > "$TUNNEL_STATE/url_$1"; }
tunnel_url_get() { cat "$TUNNEL_STATE/url_$1" 2>/dev/null || true; }

start_bore() {
  local svc="$1" port="$2"
  local log="/tmp/bore-${port}.log"
  rm -f "$log"
  bore local "$port" --to bore.pub > "$log" 2>&1 &
  local pid=$!
  local url=""
  for i in $(seq 1 10); do
    if ! is_pid_alive "$pid"; then break; fi
    url=$(grep -oE 'bore\.pub:[0-9]+' "$log" 2>/dev/null | head -1 || true)
    [ -n "$url" ] && break
    sleep 1
  done
  if [ -n "$url" ] && is_pid_alive "$pid"; then
    echo "::add-mask::http://$url" >&2
    tunnel_pid_set "$svc" "$pid"
    tunnel_url_set "$svc" "http://$url"
    printf '%s:%s\n' "$pid" "http://$url"
    return 0
  fi
  kill "$pid" 2>/dev/null || true
  pkill -f "bore local $port" 2>/dev/null || true
  tail -3 "$log" 1>&2 || true
  return 1
}

start_pinggy() {
  local svc="$1" port="$2"
  local log="/tmp/pinggy-${port}.log"
  rm -f "$log"
  nohup ssh -p 443 -T \
    -o StrictHostKeyChecking=no \
    -o UserKnownHostsFile=/dev/null \
    -o ExitOnForwardFailure=yes \
    -o ConnectTimeout=15 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=3 \
    -R 0:localhost:$port \
    a.pinggy.io "u:Host:localhost:$port" > "$log" 2>&1 < /dev/null &
  local pid=$!
  local url=""
  for i in $(seq 1 25); do
    if ! is_pid_alive "$pid"; then break; fi
    url=$(grep -oE 'https://[a-zA-Z0-9.-]+\.(pinggy-free\.link|free\.pinggy\.net|pinggy\.link|pinggy\.online)' "$log" 2>/dev/null | head -1 || true)
    [ -n "$url" ] && break
    sleep 1
  done
  if [ -n "$url" ] && is_pid_alive "$pid"; then
    echo "::add-mask::$url" >&2
    tunnel_pid_set "$svc" "$pid"
    tunnel_url_set "$svc" "$url"
    printf '%s:%s\n' "$pid" "$url"
    return 0
  fi
  kill "$pid" 2>/dev/null || true
  pkill -f "localhost:$port" 2>/dev/null || true
  tail -5 "$log" 1>&2 || true
  return 1
}

start_tunnel() {
  local svc="$1" port="$2"
  local mode res now count
  mode=$(tunnel_mode "$svc")
  if [ "$mode" = "bore" ]; then
    if res=$(start_bore "$svc" "$port"); then
      tunnel_fails_set "$svc" 0
      tunnel_failwin_set "$svc" 0
      printf '%s\n' "$res"
      return 0
    fi
    now=$(date +%s)
    count=$(tunnel_fails "$svc")
    if [ "$count" -eq 0 ] || [ $((now - $(tunnel_failwin "$svc"))) -gt 1800 ]; then
      tunnel_failwin_set "$svc" "$now"
      count=1
    else
      count=$((count + 1))
    fi
    tunnel_fails_set "$svc" "$count"
    echo "⚠️ bore failed for :$port ($count/3 in 30m)" >&2
    if [ "$count" -ge 3 ]; then
      echo "🔁 bore failed 3x within 30m for :$port — switching to Pinggy for this run" >&2
      tunnel_mode_set "$svc" "pinggy"
    else
      return 1
    fi
  fi
  if res=$(start_pinggy "$svc" "$port"); then
    printf '%s\n' "$res"
    return 0
  fi
  return 1
}

start_tunnel_retry() {
  local svc="$1" port="$2" tries="${3:-4}" i=1 res
  while [ "$i" -le "$tries" ]; do
    if res=$(start_tunnel "$svc" "$port"); then
      printf '%s\n' "$res"
      return 0
    fi
    echo "⏳ Tunnel for :$port not ready (attempt $i/$tries)" >&2
    i=$((i + 1))
    sleep 3
  done
  return 1
}