IP="$(curl -4 -s ifconfig.me)"
hcloud firewall describe nixppr-fw -o json \
  | jq --arg ip "$IP/32" '.rules | map(if .port == "22" then .source_ips = [$ip] else . end)' \
  | hcloud firewall replace-rules nixppr-fw --rules-file -
