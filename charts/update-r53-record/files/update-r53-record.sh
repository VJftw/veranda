#!/usr/bin/env bash
# Points $SUBDOMAIN.$HOSTED_ZONE_NAME and its wildcard at the current public IP.
set -Eeuo pipefail

name="$SUBDOMAIN.$HOSTED_ZONE_NAME"

ip="$(curl --ipv4 --fail --silent --show-error --max-time 20 https://ifconfig.me/ip)"
if ! [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
  echo "not an IPv4 address: ${ip:0:80}" >&2
  exit 1
fi

# Assigned on their own, so that a failed AWS call stops the script.
zones="$(aws route53 list-hosted-zones-by-name --dns-name "$HOSTED_ZONE_NAME." \
  --query "HostedZones[?Name == '$HOSTED_ZONE_NAME.'].Id" --output text)"
if [[ -z "$zones" || "$zones" == None ]]; then
  echo "no hosted zone called $HOSTED_ZONE_NAME" >&2
  exit 1
fi

for zone in $zones; do
  current="$(aws route53 list-resource-record-sets --hosted-zone-id "$zone" \
    --query "ResourceRecordSets[?Name == '$name.' && Type == 'A'].ResourceRecords[].Value" --output text)"

  if [[ "$current" == "$ip" ]]; then
    echo "$name is up to date ($ip)"
    continue
  fi

  echo "updating $name to $ip (was: ${current:-nothing})"
  record='{"Action": "UPSERT", "ResourceRecordSet": {"Name": "%s", "Type": "A", "TTL": 300, "ResourceRecords": [{"Value": "%s"}]}}'
  # shellcheck disable=SC2059
  changes="$(printf "$record, $record" "$name" "$ip" "*.$name" "$ip")"
  aws route53 change-resource-record-sets --hosted-zone-id "$zone" --change-batch "{\"Changes\": [$changes]}" \
    --query ChangeInfo.Status --output text
done
