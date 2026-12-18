#!/usr/bin/env bash
# Minimal reproduction without Kubernetes: agentgateway (built from source at
# AGW_REF) in front of a fake endpoint picker that reads the request and
# answers ImmediateResponse(429) after DELAY, as the EPP does when a queued
# request's TTL expires. Run 2026-12-18 (D-0226): 3 s and 9 s -> 429 at 3.0 /
# 9.0 s; 10 s and 12 s -> 500 "external processing failed" at 10.0 s, the
# gateway logging "failed to initialize extproc client: ... upstream call
# timeout" and the fake EPP seeing its stream cancelled at 10.0 s.
# Needs: git, cargo (toolchain from agentgateway's rust-toolchain.toml), go, curl.
set -euo pipefail
cd "$(dirname "$0")"
AGW_REF=${AGW_REF:-v1.8.1}
W=${W:-$(mktemp -d)}
[ -d "$W/agw" ] || git clone -q --depth 1 --branch "$AGW_REF" https://github.com/agentgateway/agentgateway.git "$W/agw"
(cd "$W/agw" && cargo build -q --bin agentgateway)
go build -o "$W/fakeepp" .
# agentgateway writes a generated session key into the config file it reads
# when SESSION_KEY is unset: run a copy, so this directory stays unchanged.
cp agentgateway.yaml "$W/agentgateway.yaml"
IPV6_ENABLED=false "$W/agw/target/debug/agentgateway" -f "$W/agentgateway.yaml" > "$W/agw.log" 2>&1 & AGW=$!
trap 'kill $AGW ${EPP:-} 2>/dev/null || true' EXIT
sleep 3
for d in 3s 9s 10s 12s; do
  "$W/fakeepp" -delay "$d" > "$W/epp-$d.log" 2>&1 & EPP=$!
  sleep 1
  r=$(curl -s -w ' code=%{http_code} t=%{time_total}' -X POST localhost:8081/v1/chat/completions \
        -H 'content-type: application/json' -d '{"model":"m","messages":[{"role":"user","content":"hi"}]}')
  echo "delay $d: $r"
  kill $EPP; wait $EPP 2>/dev/null || true
done
grep 'upstream call timeout' "$W/agw.log" | head -2 || true
