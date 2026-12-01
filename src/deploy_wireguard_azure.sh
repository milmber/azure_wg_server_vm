#!/usr/bin/env bash

set -eo pipefail

if ! command -v az >/dev/null 2>&1; then
  echo "Azure CLI ('az') is required. Install it from https://aka.ms/InstallAzureCLI." >&2
  exit 1
fi
if ! command -v scp >/dev/null 2>&1; then
  echo "OpenSSH 'scp' is required to download the WireGuard client configurations." >&2
  exit 1
fi

if ! az account show --only-show-errors >/dev/null 2>&1; then
  echo "You are not signed in to Azure. Starting 'az login'..."
  az login --only-show-errors
fi

template_file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/wireguard-arm-template.json"
if [[ ! -f "$template_file" ]]; then
  echo "ARM template not found: $template_file" >&2
  exit 1
fi

key_default="$HOME/.ssh/id_rsa.pub"
read -r -p "Public SSH key file [$key_default]: " key_file
key_file="${key_file:-$key_default}"
key_file="${key_file/#\~/$HOME}"
if [[ ! -r "$key_file" ]]; then
  echo "Cannot read public SSH key file: $key_file" >&2
  exit 1
fi

IFS= read -r ssh_public_key < "$key_file" || true
ssh_public_key="${ssh_public_key%$'\r'}"
if [[ ! "$ssh_public_key" =~ ^(ssh-|ecdsa-|sk-) ]] || [[ "$ssh_public_key" != *" "* ]]; then
  echo "The file does not appear to contain a valid SSH public key: $key_file" >&2
  exit 1
fi

private_key_default="${key_file%.pub}"
read -r -p "Private SSH key file [$private_key_default]: " private_key_file
private_key_file="${private_key_file:-$private_key_default}"
private_key_file="${private_key_file/#\~/$HOME}"
if [[ ! -r "$private_key_file" ]]; then
  echo "Cannot read private SSH key file: $private_key_file" >&2
  exit 1
fi

detected_ip=""
if command -v curl >/dev/null 2>&1; then
  detected_ip="$(curl -4fsS --max-time 5 https://api.ipify.org 2>/dev/null || true)"
fi

is_ipv4_cidr() {
  local input="$1"
  local address="$input"
  local prefix=""
  local octet
  local -a octets

  if [[ "$input" == */* ]]; then
    [[ "$input" != */*/* ]] || return 1
    address="${input%%/*}"
    prefix="${input#*/}"
    [[ "$prefix" =~ ^[0-9]{1,2}$ ]] || return 1
    (( 10#$prefix <= 32 )) || return 1
  fi

  [[ "$address" =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1
  IFS='.' read -r -a octets <<< "$address"
  for octet in "${octets[@]}"; do
    (( 10#$octet <= 255 )) || return 1
  done
}

if [[ -n "$detected_ip" ]] && ! is_ipv4_cidr "$detected_ip"; then
  detected_ip=""
fi
if [[ -z "$detected_ip" ]]; then
  echo "Could not automatically detect your public IPv4 address; enter it manually."
fi

while :; do
  if [[ -n "$detected_ip" ]]; then
    read -r -p "Source IPv4 address or CIDR [$detected_ip]: " source_ip
    source_ip="${source_ip:-$detected_ip}"
  else
    read -r -p "Source IPv4 address or CIDR: " source_ip
  fi

  if is_ipv4_cidr "$source_ip"; then
    break
  fi
  echo "Enter a valid IPv4 address, optionally followed by a CIDR prefix (for example, 203.0.113.10/32)." >&2
done

if [[ "$source_ip" != */* ]]; then
  source_ip="$source_ip/32"
fi

locations="$(az account list-locations \
  --query "[?metadata.regionType=='Physical'].[name, metadata.geographyGroup]" \
  --output tsv \
  --only-show-errors)"

uk_regions=()
us_regions=()
europe_regions=()
south_africa_regions=()
all_regions=()
while IFS=$'\t' read -r region geography; do
  [[ -n "$region" ]] || continue
  # Azure may report southafricawest as physical even though it rejects resource groups there.
  [[ "$region" != "southafricawest" ]] || continue
  case "$geography" in
    UK|'United Kingdom') uk_regions+=("$region") ;;
    US|'United States') us_regions+=("$region") ;;
    Europe) europe_regions+=("$region") ;;
    Africa)
      if [[ "$region" == southafrica* ]]; then
        south_africa_regions+=("$region")
      fi
      ;;
  esac
done <<< "$locations"

print_regions() {
  local heading="$1"
  shift
  local regions=("$@")
  if (( ${#regions[@]} > 0 )); then
    printf '%s: %s\n' "$heading" "${regions[*]}"
    all_regions+=("${regions[@]}")
  else
    printf '%s: (no available regions returned by Azure)\n' "$heading"
  fi
}

print_regions "UK" "${uk_regions[@]}"
print_regions "US" "${us_regions[@]}"
print_regions "Poland / Europe" "${europe_regions[@]}"
print_regions "South Africa" "${south_africa_regions[@]}"
if (( ${#all_regions[@]} == 0 )); then
  echo "Azure returned no regions in the requested geographies for this account." >&2
  exit 1
fi

while :; do
  read -r -p "Azure region (enter the region name): " location
  for region in "${all_regions[@]}"; do
    if [[ "$location" == "$region" ]]; then
      break 2
    fi
  done
  echo "Choose one of the region names listed above." >&2
done

if ! command -v python3 >/dev/null 2>&1; then
  echo "Python 3 is required to format Azure VM SKU availability results." >&2
  exit 1
fi

read -r -p "VM SKU prefix to search for [Standard_B]: " sku_prefix
sku_prefix="${sku_prefix:-Standard_B}"
if [[ ! "$sku_prefix" =~ ^[A-Za-z0-9_]+$ ]]; then
  echo "VM SKU prefix may contain only letters, numbers, and underscores." >&2
  exit 1
fi

echo "Checking '$sku_prefix' VM sizes in '$location'..."
sku_json="$(az vm list-skus \
  --location "$location" \
  --resource-type virtualMachines \
  --query "[?starts_with(name, '$sku_prefix')].[name, restrictions]" \
  --output json \
  --only-show-errors)"
sku_rows="$(python3 -c '
import json
import sys

location = sys.argv[1].lower()
for name, restrictions in json.load(sys.stdin):
    status = "Available"
    notes = []
    for restriction in restrictions or []:
        kind = restriction.get("type", "")
        reason = restriction.get("reasonCode", "Restricted")
        info = restriction.get("restrictionInfo") or {}
        restricted_locations = {
            value.lower()
            for value in ((restriction.get("values") or []) + (info.get("locations") or []))
        }
        if location not in restricted_locations:
            continue
        if kind == "Zone":
            zones = ", ".join(info.get("zones", []))
            notes.append(f"zone restricted ({zones}; {reason})" if zones else f"zone restricted ({reason})")
        else:
            notes.append(f"unavailable ({reason})")
    if notes:
        status = "; ".join(notes)
    print(f"{name}\t{status}")
' "$location" <<< "$sku_json")"

listed_skus=()
while IFS=$'\t' read -r sku availability; do
  [[ -n "$sku" ]] || continue
  printf '  %-28s %s\n' "$sku" "$availability"
  listed_skus+=("$sku")
done <<< "$sku_rows"

default_vm_size=""
if [[ "$sku_prefix" == "Standard_B" ]]; then
  default_vm_size="Standard_B1ms"
  default_sku_found=0
  for sku in "${listed_skus[@]}"; do
    if [[ "$sku" == "$default_vm_size" ]]; then
      default_sku_found=1
      break
    fi
  done
  if (( default_sku_found == 0 )); then
    printf '  %-28s %s\n' "$default_vm_size" "Not reported by Azure for this region/subscription"
    listed_skus+=("$default_vm_size")
  fi
elif (( ${#listed_skus[@]} > 0 )); then
  default_vm_size="${listed_skus[0]}"
else
  echo "Azure returned no VM sizes with the '$sku_prefix' prefix in this region." >&2
  exit 1
fi

while :; do
  read -r -p "VM size [$default_vm_size]: " vm_size
  vm_size="${vm_size:-$default_vm_size}"
  for sku in "${listed_skus[@]}"; do
    if [[ "$vm_size" == "$sku" ]]; then
      break 2
    fi
  done
  echo "Choose one of the '$sku_prefix' VM sizes listed above." >&2
done

deployment_name="wireguard-$(date -u +%Y%m%d%H%M%S)"
echo "Deploying WireGuard resources to '$location' with VM size '$vm_size'..."
deployment_outputs="$(az deployment sub create \
  --name "$deployment_name" \
  --location "$location" \
  --template-file "$template_file" \
  --parameters \
    "Deployment_SSH_PublicKey=$ssh_public_key" \
    "Deployment_Source_IP=$source_ip" \
    "Deployment_VM_Size=$vm_size" \
  --query "{resourceGroup: properties.outputs.resourceGroupName.value, sshUser: properties.outputs.wgServerUser.value, publicIP: properties.outputs.wgServerPublicIP.value}" \
  --output json \
  --only-show-errors)"
deployment_values="$(python3 -c '
import json
import sys

outputs = json.load(sys.stdin)
keys = ("resourceGroup", "sshUser", "publicIP")
values = [outputs.get(key) for key in keys]
if any(not isinstance(value, str) or not value for value in values):
    sys.exit("Deployment completed without returning the resource group, SSH user, and public IP.")
print("\t".join(values))
' <<< "$deployment_outputs")"
IFS=$'\t' read -r resource_group_name ssh_user public_ip <<< "$deployment_values"

printf 'Resource group: %s\nSSH user: %s\nPublic IP: %s\n' \
  "$resource_group_name" "$ssh_user" "$public_ip"

client_config_dir="$PWD/client-configs"
mkdir -p "$client_config_dir"
chmod 700 "$client_config_dir"
umask 077
echo "Downloading WireGuard client configurations to '$client_config_dir'..."
if ! scp -i "$private_key_file" \
  -o ConnectTimeout=10 \
  -o StrictHostKeyChecking=accept-new \
  "${ssh_user}@${public_ip}:/home/wg/client_*_*.conf" \
  "$client_config_dir/"; then
  echo "Failed to download client configurations. Check SSH connectivity and the selected private key." >&2
  exit 1
fi
echo "Client configurations downloaded successfully."
