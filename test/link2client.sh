#!/usr/bin/env bash
# Turn a vless:// link into an Xray client config with a SOCKS port on 127.0.0.1:1080.
# Usage: link2client.sh '<vless link>' [connect-to-address] [ca-file] [alpn-override]
set -euo pipefail
link=$1 connect=${2:-} ca=${3:-} alpn_override=${4:-}
rest=${link#vless://}; rest=${rest%%#*}
id=${rest%%@*}; hostport=${rest#*@}; hostport=${hostport%%\?*}
host=${hostport%:*}; port=${hostport##*:}
query=${rest#*\?}
urldecode() { local s=${1//+/ }; printf '%b' "${s//%/\\x}"; }
param() { # print the decoded value of a query parameter, fail if it is absent
  local p kv
  IFS='&' read -ra kv <<<"$query"
  for p in "${kv[@]}"; do
    if [[ ${p%%=*} == "$1" ]]; then urldecode "${p#*=}"; return 0; fi
  done
  return 1
}
sni=$(param sni || true); hosthdr=$(param host || true); path=$(param path); mode=$(param mode); alpn=${alpn_override:-$(param alpn)}; fp=$(param fp)
enc=$(param encryption || echo none)
jq -n --arg id "$id" --arg addr "${connect:-$host}" --argjson port "$port" --arg sni "$sni" --arg hh "$hosthdr" \
      --arg path "$path" --arg mode "$mode" --arg alpn "$alpn" --arg fp "$fp" --arg ca "$ca" --arg host "$host" --arg enc "$enc" '
{
  log: {loglevel: "warning"},
  inbounds: [{listen: "127.0.0.1", port: 1080, protocol: "socks", settings: {udp: true}}],
  outbounds: [{
    protocol: "vless",
    settings: {vnext: [{address: $addr, port: $port, users: [{id: $id, encryption: $enc}]}]},
    streamSettings: {
      network: "xhttp", security: "tls",
      tlsSettings: ({serverName: (if $sni != "" then $sni else $host end), fingerprint: $fp, alpn: ($alpn|split(","))}
                    + (if $ca != "" then {certificates: [{usage: "verify", certificateFile: $ca}]} else {} end)),
      xhttpSettings: ({path: $path, mode: $mode} + (if $hh != "" then {host: $hh} else {} end))
    }
  }]
}'
