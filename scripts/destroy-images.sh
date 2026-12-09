#!/usr/bin/env bash
# ==============================================================================
# Multi-Cloud Golden Image Destroy & Lifecycle Cleanup Script
# Safely deregisters/deletes Packer-managed images, backing snapshots, and
# optional orphaned temporary build resources across AWS, GCP, and Azure.
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

CLOUD="all"
DRY_RUN="false"
AUTO_APPROVE="false"
FROM_MANIFEST="false"
INCLUDE_ORPHANED_TEMP="false"
IMAGE_NAME=""
IMAGE_VERSION=""
KEEP_LATEST=0

AWS_REGIONS=""
GCP_PROJECT="${GCP_PROJECT_ID:-}"
AZURE_SUBSCRIPTION="${AZURE_SUBSCRIPTION_ID:-}"
AZURE_RG=""
AZURE_GALLERY=""
AZURE_IMAGE_DEF=""

usage() {
    cat << 'EOF'
Usage: destroy-images.sh [OPTIONS]

Safely destroy Packer-generated golden images and backing resources across AWS, GCP, and Azure.

Options:
  --cloud <aws|gcp|azure|all>    Target cloud provider (default: all)
  --dry-run                      Preview resources to be deleted without making changes
  --yes                          Skip interactive confirmation (required for non-interactive destroy)
  --from-manifest                Destroy only exact artifacts listed in local manifest-*.json files
  --image-name <name>            Filter by exact golden image Name (tag/name)
  --version <semver>             Filter by image Version tag/label (e.g., 1.0.0)
  --keep-latest <N>              Retain the newest N matching images per target (default: 0)
  --include-orphaned-temp        Also delete orphaned temporary Packer VMs/disks/temp RGs
  --aws-regions <r1,r2>          Comma-separated AWS regions (default: from packer/vars/aws.pkrvars.hcl)
  --gcp-project <project-id>     GCP project ID (default: from GCP_PROJECT_ID or gcp.pkrvars.hcl)
  --azure-subscription <sub-id>  Azure subscription ID (default: from env or azure.pkrvars.hcl)
  --azure-rg <resource-group>    Azure resource group (default: from azure.pkrvars.hcl)
  --azure-gallery <name>         Azure Compute Gallery name (default: from azure.pkrvars.hcl)
  --azure-image-def <name>       Azure Image Definition name (default: from azure.pkrvars.hcl)
  -h, --help                     Show this help message
EOF
}

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_err() {
    printf '[ERROR] %s\n' "$*" >&2
}

require_cmd() {
    local cmd="$1"
    if ! command -v "${cmd}" >/dev/null 2>&1; then
        log_err "Required command '${cmd}' not found in PATH."
        return 1
    fi
}

parse_hcl_string() {
    local file="$1"
    local key="$2"
    if [[ ! -f "${file}" ]]; then
        return 0
    fi
    awk -v k="${key}" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
            sub(/^[^=]*=[[:space:]]*"/, "", $0)
            sub(/".*$/, "", $0)
            print $0
            exit
        }
    ' "${file}"
}

parse_hcl_list() {
    local file="$1"
    local key="$2"
    if [[ ! -f "${file}" ]]; then
        return 0
    fi
    awk -v k="${key}" '
        $0 ~ "^[[:space:]]*" k "[[:space:]]*=" {
            in_list = 1
        }
        in_list {
            line = $0
            while (match(line, /"[^"]+"/)) {
                val = substr(line, RSTART + 1, RLENGTH - 2)
                print val
                line = substr(line, RSTART + RLENGTH)
            }
            if ($0 ~ /\]/) {
                in_list = 0
                exit
            }
        }
    ' "${file}"
}

load_defaults_from_tfvars() {
    local aws_vars="${REPO_ROOT}/packer/vars/aws.pkrvars.hcl"
    local gcp_vars="${REPO_ROOT}/packer/vars/gcp.pkrvars.hcl"
    local azure_vars="${REPO_ROOT}/packer/vars/azure.pkrvars.hcl"

    if [[ -z "${AWS_REGIONS}" ]]; then
        local primary_region
        local extra_regions
        primary_region="$(parse_hcl_string "${aws_vars}" "aws_region")"
        extra_regions="$(parse_hcl_list "${aws_vars}" "aws_ami_regions")"
        AWS_REGIONS="$(printf '%s\n%s\n' "${primary_region}" "${extra_regions}" | awk 'NF && !seen[$0]++' | paste -sd ',' -)"
    fi

    if [[ -z "${GCP_PROJECT}" ]]; then
        GCP_PROJECT="$(parse_hcl_string "${gcp_vars}" "gcp_project_id")"
    fi

    if [[ -z "${AZURE_SUBSCRIPTION}" ]]; then
        AZURE_SUBSCRIPTION="$(parse_hcl_string "${azure_vars}" "azure_subscription_id")"
    fi
    if [[ -z "${AZURE_RG}" ]]; then
        AZURE_RG="$(parse_hcl_string "${azure_vars}" "azure_resource_group")"
    fi
    if [[ -z "${AZURE_GALLERY}" ]]; then
        AZURE_GALLERY="$(parse_hcl_string "${azure_vars}" "azure_gallery_name")"
    fi
    if [[ -z "${AZURE_IMAGE_DEF}" ]]; then
        AZURE_IMAGE_DEF="$(parse_hcl_string "${azure_vars}" "azure_image_definition_name")"
    fi
}

confirm_execution() {
    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "Running in DRY-RUN mode. No cloud resources will be modified or deleted."
        return 0
    fi

    if [[ "${AUTO_APPROVE}" == "true" ]]; then
        return 0
    fi

    if [[ ! -t 0 ]]; then
        log_err "Refusing destructive run in non-interactive mode without --yes or --dry-run."
        exit 1
    fi

    printf '\n[WARNING] This will PERMANENTLY DESTROY matching golden images in: %s\n' "${CLOUD}"
    printf '          Image name filter : %s\n' "${IMAGE_NAME:-<any>}"
    printf '          Version filter    : %s\n' "${IMAGE_VERSION:-<any>}"
    printf '          Keep latest       : %s\n' "${KEEP_LATEST}"
    printf '          Clean temp build  : %s\n\n' "${INCLUDE_ORPHANED_TEMP}"
    read -r -p "Type 'DESTROY' to confirm: " reply
    if [[ "${reply}" != "DESTROY" ]]; then
        log_info "Aborted by user."
        exit 0
    fi
}

destroy_aws_from_manifest() {
    local manifest="${REPO_ROOT}/manifest-amazon-ebs.json"
    if [[ ! -f "${manifest}" ]]; then
        log_warn "[AWS] Manifest file not found at ${manifest}; skipping."
        return 0
    fi

    local artifact_entries
    artifact_entries="$(jq -r '.builds[].artifact_id // empty' "${manifest}")"
    if [[ -z "${artifact_entries}" ]]; then
        log_info "[AWS] No artifact IDs found in ${manifest}."
        return 0
    fi

    # AWS manifest artifact_id format: us-east-1:ami-0123456789abcdef0,us-west-2:ami-...
    while IFS= read -r entry; do
        IFS=',' read -r -a pairs <<< "${entry}"
        for pair in "${pairs[@]}"; do
            local region="${pair%%:*}"
            local ami_id="${pair##*:}"
            if [[ -z "${region}" || -z "${ami_id}" ]]; then
                continue
            fi
            deregister_aws_ami "${region}" "${ami_id}"
        done
    done <<< "${artifact_entries}"
}

deregister_aws_ami() {
    local region="$1"
    local ami_id="$2"

    local img_json
    img_json="$(aws ec2 describe-images --region "${region}" --image-ids "${ami_id}" --output json 2>/dev/null || echo '{"Images":[]}')"
    local count
    count="$(printf '%s' "${img_json}" | jq '.Images | length')"
    if [[ "${count}" -eq 0 ]]; then
        log_warn "[AWS:${region}] AMI ${ami_id} not found (already deregistered)."
        return 0
    fi

    local name
    local snapshots
    name="$(printf '%s' "${img_json}" | jq -r '.Images[0].Name // "unknown"')"
    snapshots="$(printf '%s' "${img_json}" | jq -r '.Images[0].BlockDeviceMappings[]?.Ebs.SnapshotId // empty')"

    if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY-RUN][AWS:${region}] Would deregister AMI ${ami_id} (${name}) and delete snapshots: ${snapshots:-none}"
        return 0
    fi

    log_info "[AWS:${region}] Deregistering AMI ${ami_id} (${name})..."
    aws ec2 deregister-image --region "${region}" --image-id "${ami_id}"

    for snap_id in ${snapshots}; do
        log_info "[AWS:${region}] Deleting backing EBS snapshot ${snap_id}..."
        aws ec2 delete-snapshot --region "${region}" --snapshot-id "${snap_id}" || \
            log_warn "[AWS:${region}] Could not delete snapshot ${snap_id} (may be shared or in use)."
    done
}

destroy_aws() {
    require_cmd aws
    require_cmd jq

    if [[ "${FROM_MANIFEST}" == "true" ]]; then
        destroy_aws_from_manifest
        return 0
    fi

    local regions_list=()
    IFS=',' read -r -a regions_list <<< "${AWS_REGIONS:-us-east-1}"

    for region in "${regions_list[@]}"; do
        [[ -z "${region}" ]] && continue
        log_info "[AWS:${region}] Searching for Packer-managed AMIs..."

        local filters=("Name=tag:ManagedBy,Values=Packer-GitHub-Actions")
        if [[ -n "${IMAGE_NAME}" ]]; then
            filters+=("Name=name,Values=${IMAGE_NAME}")
        fi
        if [[ -n "${IMAGE_VERSION}" ]]; then
            filters+=("Name=tag:Version,Values=${IMAGE_VERSION}")
        fi

        local images_json
        images_json="$(aws ec2 describe-images --region "${region}" --owners self --filters "${filters[@]}" --output json)"

        local target_ids
        target_ids="$(printf '%s' "${images_json}" | jq -r --argjson keep "${KEEP_LATEST}" '
            (.Images // [])
            | sort_by(.CreationDate)
            | reverse
            | .[$keep:]
            | .[].ImageId
        ')"

        if [[ -z "${target_ids}" ]]; then
            log_info "[AWS:${region}] No matching AMIs to destroy (keep_latest=${KEEP_LATEST})."
        else
            while IFS= read -r ami_id; do
                [[ -z "${ami_id}" ]] && continue
                deregister_aws_ami "${region}" "${ami_id}"
            done <<< "${target_ids}"
        fi

        if [[ "${INCLUDE_ORPHANED_TEMP}" == "true" ]]; then
            local orphan_instances
            orphan_instances="$(aws ec2 describe-instances \
                --region "${region}" \
                --filters "Name=tag:Name,Values=Packer Builder" "Name=instance-state-name,Values=pending,running,stopping,stopped" \
                --query 'Reservations[].Instances[].InstanceId' \
                --output text)"
            for inst_id in ${orphan_instances}; do
                if [[ "${DRY_RUN}" == "true" ]]; then
                    log_info "[DRY-RUN][AWS:${region}] Would terminate orphaned Packer builder instance ${inst_id}"
                else
                    log_info "[AWS:${region}] Terminating orphaned Packer builder instance ${inst_id}..."
                    aws ec2 terminate-instances --region "${region}" --instance-ids "${inst_id}" >/dev/null
                fi
            done
        fi
    done
}

destroy_gcp_from_manifest() {
    local manifest="${REPO_ROOT}/manifest-googlecompute.json"
    if [[ ! -f "${manifest}" ]]; then
        log_warn "[GCP] Manifest file not found at ${manifest}; skipping."
        return 0
    fi

    local img_names
    img_names="$(jq -r '.builds[].artifact_id // empty' "${manifest}")"
    if [[ -z "${img_names}" ]]; then
        log_info "[GCP] No artifact IDs found in ${manifest}."
        return 0
    fi

    while IFS= read -r img_name; do
        [[ -z "${img_name}" ]] && continue
        if [[ "${DRY_RUN}" == "true" ]]; then
            log_info "[DRY-RUN][GCP:${GCP_PROJECT}] Would delete image ${img_name}"
        else
            log_info "[GCP:${GCP_PROJECT}] Deleting image ${img_name}..."
            gcloud compute images delete "${img_name}" --project="${GCP_PROJECT}" --quiet
        fi
    done <<< "${img_names}"
}

destroy_gcp() {
    require_cmd gcloud
    require_cmd jq

    if [[ -z "${GCP_PROJECT}" || "${GCP_PROJECT}" == "my-gcp-golden-image-project" ]]; then
        log_err "[GCP] Valid GCP project ID is required (--gcp-project, GCP_PROJECT_ID, or packer/vars/gcp.pkrvars.hcl)."
        return 1
    fi

    if [[ "${FROM_MANIFEST}" == "true" ]]; then
        destroy_gcp_from_manifest
        return 0
    fi

    log_info "[GCP:${GCP_PROJECT}] Searching for Packer-managed Compute images..."
    local filter="labels.managed_by=packer_github_actions"
    if [[ -n "${IMAGE_NAME}" ]]; then
        local normalized_name
        normalized_name="$(printf '%s' "${IMAGE_NAME}" | tr '[:upper:].' '[:lower:]-')"
        filter="${filter} AND name=${normalized_name}"
    fi
    if [[ -n "${IMAGE_VERSION}" ]]; then
        local normalized_ver
        normalized_ver="$(printf '%s' "${IMAGE_VERSION}" | tr '[:upper:].' '[:lower:]-')"
        filter="${filter} AND labels.version=${normalized_ver}"
    fi

    local images_json
    images_json="$(gcloud compute images list --project="${GCP_PROJECT}" --filter="${filter}" --format=json)"

    local target_names
    target_names="$(printf '%s' "${images_json}" | jq -r --argjson keep "${KEEP_LATEST}" '
        sort_by(.creationTimestamp)
        | reverse
        | .[$keep:]
        | .[].name
    ')"

    if [[ -z "${target_names}" ]]; then
        log_info "[GCP:${GCP_PROJECT}] No matching Compute images to destroy (keep_latest=${KEEP_LATEST})."
    else
        while IFS= read -r img_name; do
            [[ -z "${img_name}" ]] && continue
            if [[ "${DRY_RUN}" == "true" ]]; then
                log_info "[DRY-RUN][GCP:${GCP_PROJECT}] Would delete Compute image ${img_name}"
            else
                log_info "[GCP:${GCP_PROJECT}] Deleting Compute image ${img_name}..."
                gcloud compute images delete "${img_name}" --project="${GCP_PROJECT}" --quiet
            fi
        done <<< "${target_names}"
    fi

    if [[ "${INCLUDE_ORPHANED_TEMP}" == "true" ]]; then
        local instances_json
        instances_json="$(gcloud compute instances list --project="${GCP_PROJECT}" --filter="name~'^packer-'" --format=json)"
        while IFS=$'\t' read -r inst_name inst_zone; do
            [[ -z "${inst_name}" ]] && continue
            inst_zone="${inst_zone##*/}"
            if [[ "${DRY_RUN}" == "true" ]]; then
                log_info "[DRY-RUN][GCP:${GCP_PROJECT}] Would delete orphaned Packer VM ${inst_name} (zone: ${inst_zone})"
            else
                log_info "[GCP:${GCP_PROJECT}] Deleting orphaned Packer VM ${inst_name} (zone: ${inst_zone})..."
                gcloud compute instances delete "${inst_name}" --project="${GCP_PROJECT}" --zone="${inst_zone}" --quiet
            fi
        done < <(printf '%s' "${instances_json}" | jq -r '.[] | [.name, .zone] | @tsv')

        local disks_json
        disks_json="$(gcloud compute disks list --project="${GCP_PROJECT}" --filter="name~'^packer-' AND -users:*" --format=json)"
        while IFS=$'\t' read -r disk_name disk_zone; do
            [[ -z "${disk_name}" ]] && continue
            disk_zone="${disk_zone##*/}"
            if [[ "${DRY_RUN}" == "true" ]]; then
                log_info "[DRY-RUN][GCP:${GCP_PROJECT}] Would delete unattached Packer disk ${disk_name} (zone: ${disk_zone})"
            else
                log_info "[GCP:${GCP_PROJECT}] Deleting unattached Packer disk ${disk_name} (zone: ${disk_zone})..."
                gcloud compute disks delete "${disk_name}" --project="${GCP_PROJECT}" --zone="${disk_zone}" --quiet
            fi
        done < <(printf '%s' "${disks_json}" | jq -r '.[] | [.name, .zone] | @tsv')
    fi
}

destroy_azure_from_manifest() {
    local manifest="${REPO_ROOT}/manifest-azure-arm.json"
    if [[ ! -f "${manifest}" ]]; then
        log_warn "[Azure] Manifest file not found at ${manifest}; skipping."
        return 0
    fi

    local artifact_ids
    artifact_ids="$(jq -r '.builds[].artifact_id // empty' "${manifest}")"
    if [[ -z "${artifact_ids}" ]]; then
        log_info "[Azure] No artifact IDs found in ${manifest}."
        return 0
    fi

    while IFS= read -r resource_id; do
        [[ -z "${resource_id}" ]] && continue
        if [[ "${DRY_RUN}" == "true" ]]; then
            log_info "[DRY-RUN][Azure] Would delete resource ${resource_id}"
        else
            log_info "[Azure] Deleting resource ${resource_id}..."
            az resource delete --ids "${resource_id}"
        fi
    done <<< "${artifact_ids}"
}

destroy_azure() {
    require_cmd az
    require_cmd jq

    if [[ -n "${AZURE_SUBSCRIPTION}" && "${AZURE_SUBSCRIPTION}" != "00000000-0000-0000-0000-000000000000" ]]; then
        az account set --subscription "${AZURE_SUBSCRIPTION}"
    fi

    if [[ "${FROM_MANIFEST}" == "true" ]]; then
        destroy_azure_from_manifest
        return 0
    fi

    if [[ -z "${AZURE_RG}" ]]; then
        log_err "[Azure] Azure resource group is required (--azure-rg or packer/vars/azure.pkrvars.hcl)."
        return 1
    fi

    # 1. Azure Compute Gallery (Shared Image Gallery) image versions
    if [[ -n "${AZURE_GALLERY}" && -n "${AZURE_IMAGE_DEF}" ]]; then
        if az sig image-definition show --resource-group "${AZURE_RG}" --gallery-name "${AZURE_GALLERY}" --gallery-image-definition "${AZURE_IMAGE_DEF}" >/dev/null 2>&1; then
            log_info "[Azure:${AZURE_RG}] Searching Compute Gallery '${AZURE_GALLERY}/${AZURE_IMAGE_DEF}'..."
            local sig_json
            sig_json="$(az sig image-version list \
                --resource-group "${AZURE_RG}" \
                --gallery-name "${AZURE_GALLERY}" \
                --gallery-image-definition "${AZURE_IMAGE_DEF}" \
                --output json)"

            local sig_versions
            sig_versions="$(printf '%s' "${sig_json}" | jq -r \
                --arg name "${IMAGE_NAME}" \
                --arg ver "${IMAGE_VERSION}" \
                --argjson keep "${KEEP_LATEST}" '
                [ .[]
                  | select((.tags.ManagedBy // "") == "Packer-GitHub-Actions")
                  | select($name == "" or (.tags.Name // "") == $name)
                  | select($ver == "" or .name == $ver or (.tags.Version // "") == $ver)
                ]
                | sort_by(.publishingProfile.publishedDate // "")
                | reverse
                | .[$keep:]
                | .[].name
            ')"

            if [[ -z "${sig_versions}" ]]; then
                log_info "[Azure:${AZURE_RG}] No matching Compute Gallery versions to destroy (keep_latest=${KEEP_LATEST})."
            else
                while IFS= read -r ver_name; do
                    [[ -z "${ver_name}" ]] && continue
                    if [[ "${DRY_RUN}" == "true" ]]; then
                        log_info "[DRY-RUN][Azure:${AZURE_RG}] Would delete Compute Gallery version ${AZURE_GALLERY}/${AZURE_IMAGE_DEF}/${ver_name}"
                    else
                        log_info "[Azure:${AZURE_RG}] Deleting Compute Gallery version ${AZURE_GALLERY}/${AZURE_IMAGE_DEF}/${ver_name}..."
                        az sig image-version delete \
                            --resource-group "${AZURE_RG}" \
                            --gallery-name "${AZURE_GALLERY}" \
                            --gallery-image-definition "${AZURE_IMAGE_DEF}" \
                            --gallery-image-version "${ver_name}"
                    fi
                done <<< "${sig_versions}"
            fi
        else
            log_info "[Azure:${AZURE_RG}] Compute Gallery definition '${AZURE_GALLERY}/${AZURE_IMAGE_DEF}' not found; skipping gallery cleanup."
        fi
    fi

    # 2. Classic Azure Managed Images tagged by Packer
    if az group show --name "${AZURE_RG}" >/dev/null 2>&1; then
        log_info "[Azure:${AZURE_RG}] Searching for Packer-managed Managed Images..."
        local img_json
        img_json="$(az image list --resource-group "${AZURE_RG}" --output json)"

        local img_ids
        img_ids="$(printf '%s' "${img_json}" | jq -r \
            --arg name "${IMAGE_NAME}" \
            --arg ver "${IMAGE_VERSION}" \
            --argjson keep "${KEEP_LATEST}" '
            [ .[]
              | select((.tags.ManagedBy // "") == "Packer-GitHub-Actions")
              | select($name == "" or .name == $name)
              | select($ver == "" or (.tags.Version // "") == $ver)
            ]
            | sort_by(.name)
            | reverse
            | .[$keep:]
            | .[].id
        ')"

        if [[ -z "${img_ids}" ]]; then
            log_info "[Azure:${AZURE_RG}] No matching Managed Images to destroy (keep_latest=${KEEP_LATEST})."
        else
            while IFS= read -r img_id; do
                [[ -z "${img_id}" ]] && continue
                if [[ "${DRY_RUN}" == "true" ]]; then
                    log_info "[DRY-RUN][Azure:${AZURE_RG}] Would delete Managed Image ${img_id}"
                else
                    log_info "[Azure:${AZURE_RG}] Deleting Managed Image ${img_id}..."
                    az image delete --ids "${img_id}"
                fi
            done <<< "${img_ids}"
        fi
    else
        log_info "[Azure] Resource group '${AZURE_RG}' does not exist; skipping Managed Image cleanup."
    fi

    # 3. Orphaned temporary Packer resource groups
    if [[ "${INCLUDE_ORPHANED_TEMP}" == "true" ]]; then
        local temp_rgs
        temp_rgs="$(az group list --query "[?starts_with(name, 'rg-packer-temp-')].name" -o tsv)"
        for temp_rg in ${temp_rgs}; do
            if [[ "${DRY_RUN}" == "true" ]]; then
                log_info "[DRY-RUN][Azure] Would delete orphaned temporary resource group ${temp_rg}"
            else
                log_info "[Azure] Deleting orphaned temporary resource group ${temp_rg}..."
                az group delete --name "${temp_rg}" --yes --no-wait
            fi
        done
    fi
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --cloud)
                CLOUD="$2"
                shift 2
                ;;
            --dry-run)
                DRY_RUN="true"
                shift
                ;;
            --yes)
                AUTO_APPROVE="true"
                shift
                ;;
            --from-manifest)
                FROM_MANIFEST="true"
                shift
                ;;
            --include-orphaned-temp)
                INCLUDE_ORPHANED_TEMP="true"
                shift
                ;;
            --image-name)
                IMAGE_NAME="$2"
                shift 2
                ;;
            --version)
                IMAGE_VERSION="$2"
                shift 2
                ;;
            --keep-latest)
                KEEP_LATEST="$2"
                shift 2
                ;;
            --aws-regions)
                AWS_REGIONS="$2"
                shift 2
                ;;
            --gcp-project)
                GCP_PROJECT="$2"
                shift 2
                ;;
            --azure-subscription)
                AZURE_SUBSCRIPTION="$2"
                shift 2
                ;;
            --azure-rg)
                AZURE_RG="$2"
                shift 2
                ;;
            --azure-gallery)
                AZURE_GALLERY="$2"
                shift 2
                ;;
            --azure-image-def)
                AZURE_IMAGE_DEF="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                log_err "Unknown option: $1"
                usage
                exit 1
                ;;
        esac
    done

    case "${CLOUD}" in
        aws|gcp|azure|all) ;;
        *)
            log_err "Invalid --cloud value '${CLOUD}'. Must be one of: aws, gcp, azure, all."
            exit 1
            ;;
    esac

    if ! [[ "${KEEP_LATEST}" =~ ^[0-9]+$ ]]; then
        log_err "--keep-latest must be a non-negative integer."
        exit 1
    fi
}

main() {
    parse_args "$@"
    load_defaults_from_tfvars
    confirm_execution

    local exit_code=0

    if [[ "${CLOUD}" == "all" || "${CLOUD}" == "aws" ]]; then
        destroy_aws || exit_code=1
    fi
    if [[ "${CLOUD}" == "all" || "${CLOUD}" == "gcp" ]]; then
        destroy_gcp || exit_code=1
    fi
    if [[ "${CLOUD}" == "all" || "${CLOUD}" == "azure" ]]; then
        destroy_azure || exit_code=1
    fi

    if [[ "${exit_code}" -ne 0 ]]; then
        log_err "One or more cloud destroy operations encountered errors."
        exit "${exit_code}"
    fi

    log_info "Destroy/cleanup workflow completed successfully."
}

main "$@"
