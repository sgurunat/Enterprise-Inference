#!/bin/bash
# Copyright (C) 2025-2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

###############################################################################
# Script: compute_reserved_cpus_advanced.sh
# Description: Advanced CPU reservation calculation for Enterprise Inference
#              Replaces hardcoded 8 CPU reservation with component-based logic
# Usage: ./compute_reserved_cpus_advanced.sh [OPTIONS]
#
# Options:
#   --profile <name>       Use predefined profile (minimal|standard|observability|full)
#   --total <number>       Manually specify total reserved CPUs (legacy mode)
#   --strategy <method>    balanced|concentrated|first_node
#   --help                 Show this help message
#
# Environment Variables:
#   RESERVATION_PROFILE    Deployment profile (default: standard)
#   NUMA_STRATEGY          NUMA distribution strategy (default: balanced)
#   HT_STRATEGY            Hyperthreading strategy (default: balanced)
###############################################################################

set -euo pipefail

# Default values
RESERVATION_PROFILE="${RESERVATION_PROFILE:-standard}"
NUMA_STRATEGY="${NUMA_STRATEGY:-balanced}"
HT_STRATEGY="${HT_STRATEGY:-balanced}"
TOTAL_RESERVED=""
HELP=false

# Profile definitions (matching reserved_cpu_config.yml)
declare -A PROFILE_CPUS=(
    ["minimal"]=6
    ["standard"]=8
    ["observability"]=11
    ["full"]=15
)

# Color definitions (handle missing TERM gracefully)
if [ -t 1 ] && command -v tput >/dev/null 2>&1 && tput colors >/dev/null 2>&1; then
    readonly RED=$(tput setaf 1 2>/dev/null || echo "")
    readonly GREEN=$(tput setaf 2 2>/dev/null || echo "")
    readonly YELLOW=$(tput setaf 3 2>/dev/null || echo "")
    readonly BLUE=$(tput setaf 4 2>/dev/null || echo "")
    readonly NC=$(tput sgr0 2>/dev/null || echo "")
else
    readonly RED=""
    readonly GREEN=""
    readonly YELLOW=""
    readonly BLUE=""
    readonly NC=""
fi

###############################################################################
# Functions
###############################################################################

log_info() {
    echo "${BLUE}[INFO]${NC} $*" >&2
}

log_success() {
    echo "${GREEN}[SUCCESS]${NC} $*" >&2
}

log_warning() {
    echo "${YELLOW}[WARNING]${NC} $*" >&2
}

log_error() {
    echo "${RED}[ERROR]${NC} $*" >&2
}

show_help() {
    cat << EOF
Advanced CPU Reservation Calculator for Enterprise Inference

Usage: $0 [OPTIONS]

Options:
    --profile <name>       Use predefined profile:
                            - minimal: 6 CPUs (core services only)
                            - standard: 8 CPUs (core + auth) [default]
                            - observability: 11 CPUs (standard + monitoring)
                            - full: 15 CPUs (all components)

    --total <number>       Manually specify total reserved CPUs (legacy mode)

    --strategy <method>    NUMA distribution strategy:
                            - balanced: Distribute evenly across NUMA nodes [default]
                            - concentrated: Use fewer NUMA nodes
                            - first_node: Reserve from first NUMA only

    --ht-strategy <method> Hyperthreading handling:
                            - balanced: Mix physical and HT cores [default]
                            - physical_first: Prefer physical cores
                            - physical_only: Use only physical cores

    --help                 Show this help message

Environment Variables:
    RESERVATION_PROFILE    Deployment profile (default: standard)
    NUMA_STRATEGY          NUMA distribution strategy (default: balanced)
    HT_STRATEGY            Hyperthreading strategy (default: balanced)

Output:
    NRI_RESERVED_CPU_LIST=<comma-separated CPU IDs>

Examples:
    # Use standard profile (8 CPUs)
    $0 --profile standard

    # Use full deployment profile (15 CPUs)
    $0 --profile full

    # Legacy mode with manual total
    $0 --total 12

    # Concentrated strategy to leave more NUMA nodes free
    $0 --profile observability --strategy concentrated

EOF
}

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --profile)
                RESERVATION_PROFILE="$2"
                shift 2
                ;;
            --total)
                TOTAL_RESERVED="$2"
                shift 2
                ;;
            --strategy)
                NUMA_STRATEGY="$2"
                shift 2
                ;;
            --ht-strategy)
                HT_STRATEGY="$2"
                shift 2
                ;;
            --help)
                HELP=true
                shift
                ;;
            *)
                log_error "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done
}

# Detect system topology
detect_topology() {
    local total_numa
    local threads_per_core
    local total_cpus

    total_numa=$(lscpu | awk -F: '/NUMA node\(s\):/{print $2}' | tr -d ' ')
    if [[ -z "$total_numa" ]]; then
        log_error "Failed to detect NUMA nodes from lscpu"
        exit 1
    fi

    threads_per_core=$(lscpu | awk '/Thread.*per core:/{print $4}')
    [[ -n "$threads_per_core" ]] || threads_per_core=1

    # Get PHYSICAL cores only (excluding hyperthreading)
    local logical_cpus
    logical_cpus=$(lscpu | grep "^CPU(s):" | head -1 | awk '{print $2}')
    total_cpus=$((logical_cpus / threads_per_core))

    echo "$total_numa $threads_per_core $total_cpus"
}

# Determine total reserved CPUs
determine_total_reserved() {
    local total_numa=$1
    local total_cpus=$2
    local reserved_cpus

    if [[ -n "$TOTAL_RESERVED" ]]; then
        # Manual override (legacy mode)
        reserved_cpus=$TOTAL_RESERVED
        log_info "Using manually specified reservation: ${reserved_cpus} CPUs"
    elif [[ -n "${PROFILE_CPUS[$RESERVATION_PROFILE]:-}" ]]; then
        # Use profile
        reserved_cpus=${PROFILE_CPUS[$RESERVATION_PROFILE]}
        log_info "Using profile '${RESERVATION_PROFILE}': ${reserved_cpus} CPUs"
    else
        log_error "Unknown profile: ${RESERVATION_PROFILE}"
        log_error "Valid profiles: ${!PROFILE_CPUS[*]}"
        exit 1
    fi

    # Validation: Minimum 4 CPUs
    if [[ $reserved_cpus -lt 4 ]]; then
        log_warning "Reserved CPUs ($reserved_cpus) below minimum (4), adjusting to 4"
        reserved_cpus=4
    fi

    # Validation: Maximum 25% of total CPUs
    local max_reserved=$((total_cpus * 25 / 100))
    if [[ $reserved_cpus -gt $max_reserved ]]; then
        log_error "Reserved CPUs ($reserved_cpus) exceeds 25% of total ($max_reserved)"
        exit 1
    fi

    # Validation: At least 16 CPUs must remain for workloads
    local workload_cpus=$((total_cpus - reserved_cpus))
    if [[ $workload_cpus -lt 16 ]]; then
        log_error "Insufficient CPUs remaining for workloads: $workload_cpus (minimum 16 required)"
        exit 1
    fi

    # Round to multiple of 2 for NUMA alignment
    reserved_cpus=$(( (reserved_cpus + 1) / 2 * 2 ))

    echo "$reserved_cpus"
}

# Select CPUs based on strategy
select_reserved_cpus() {
    local total_reserved=$1
    local total_numa=$2
    local threads_per_core=$3

    local ht_enabled=false
    [[ "$threads_per_core" -eq 2 ]] && ht_enabled=true

    local cpus_per_numa=$(( (total_reserved + total_numa - 1) / total_numa ))
    local out=""

    case $NUMA_STRATEGY in
        balanced)
            # Distribute evenly across all NUMA nodes
            select_balanced_cpus "$cpus_per_numa" "$total_numa" "$ht_enabled"
            ;;
        concentrated)
            # Concentrate on fewer NUMA nodes
            select_concentrated_cpus "$total_reserved" "$total_numa" "$ht_enabled"
            ;;
        first_node)
            # Reserve from first NUMA node only
            select_first_node_cpus "$total_reserved" "$ht_enabled"
            ;;
        *)
            log_error "Unknown NUMA strategy: $NUMA_STRATEGY"
            exit 1
            ;;
    esac
}

# Balanced NUMA selection
select_balanced_cpus() {
    local cpus_per_numa=$1
    local total_numa=$2
    local ht_enabled=$3

    local out=""

    for i in $(seq 0 $((total_numa - 1))); do
        local line
        line=$(lscpu | grep "NUMA node$i CPU" | cut -d: -f2 | xargs)
        if [[ -z "$line" ]]; then
            log_error "Failed to read NUMA node$i CPU list from lscpu"
            exit 1
        fi

        # Parse CPU list
        IFS=',' read -ra segments <<< "$line"
        declare -a all_cpus=()
        for seg in "${segments[@]}"; do
            seg=$(echo "$seg" | xargs)
            if [[ "$seg" == *"-"* ]]; then
                IFS='-' read -r start end <<< "$seg"
                for ((c=start; c<=end; c++)); do
                    all_cpus+=("$c")
                done
            else
                all_cpus+=("$seg")
            fi
        done

        # Sort CPUs
        IFS=$'\n' sorted=($(printf '%s\n' "${all_cpus[@]}" | sort -n))
        unset IFS

        local total_cpus_in_numa=${#sorted[@]}
        local selected=()

        if [[ "$ht_enabled" == true ]] && [[ "$total_cpus_in_numa" -ge $((cpus_per_numa * 2)) ]]; then
            # Handle hyperthreading based on strategy
            local half=$((total_cpus_in_numa / 2))
            local physical_half=("${sorted[@]:0:$half}")
            local ht_half=("${sorted[@]:$half:$half}")

            case $HT_STRATEGY in
                balanced)
                    # Mix physical and HT cores
                    local reserve_from_physical=$(( (cpus_per_numa + 1) / 2 ))
                    local reserve_from_ht=$(( cpus_per_numa - reserve_from_physical ))

                    for ((j=0; j<reserve_from_physical && j<${#physical_half[@]}; j++)); do
                        selected+=("${physical_half[$j]}")
                    done
                    for ((j=0; j<reserve_from_ht && j<${#ht_half[@]}; j++)); do
                        selected+=("${ht_half[$j]}")
                    done
                    ;;
                physical_first)
                    # Prefer physical cores
                    for ((j=0; j<cpus_per_numa && j<${#physical_half[@]}; j++)); do
                        selected+=("${physical_half[$j]}")
                    done
                    # Fill remainder from HT if needed
                    local remaining=$((cpus_per_numa - ${#selected[@]}))
                    for ((j=0; j<remaining && j<${#ht_half[@]}; j++)); do
                        selected+=("${ht_half[$j]}")
                    done
                    ;;
                physical_only)
                    # Only physical cores
                    for ((j=0; j<cpus_per_numa && j<${#physical_half[@]}; j++)); do
                        selected+=("${physical_half[$j]}")
                    done
                    ;;
                *)
                    log_error "Unknown HT strategy: $HT_STRATEGY"
                    exit 1
                    ;;
            esac
        else
            # No hyperthreading or insufficient CPUs, take from beginning
            selected=("${sorted[@]:0:$cpus_per_numa}")
        fi

        # Sort selected CPUs and append
        IFS=$'\n' selected_sorted=($(printf '%s\n' "${selected[@]}" | sort -n))
        unset IFS
        for cpu in "${selected_sorted[@]}"; do
            out="${out}${cpu},"
        done
    done

    out="${out%,}"
    if [[ -z "$out" ]]; then
        log_error "Failed to compute reserved CPU list (empty result)"
        exit 1
    fi
    echo "$out"
}

# Concentrated NUMA selection
select_concentrated_cpus() {
    local total_reserved=$1
    local total_numa=$2
    local ht_enabled=$3

    # Use maximum 2 NUMA nodes for reservation
    local numa_to_use=$(( total_numa < 2 ? total_numa : 2 ))
    local cpus_per_numa=$(( (total_reserved + numa_to_use - 1) / numa_to_use ))

    local out=""

    for i in $(seq 0 $((numa_to_use - 1))); do
        local line
        line=$(lscpu | grep "NUMA node$i CPU" | cut -d: -f2 | xargs)
        if [[ -z "$line" ]]; then
            log_error "Failed to read NUMA node$i CPU list"
            exit 1
        fi

        # Same CPU selection logic as balanced
        IFS=',' read -ra segments <<< "$line"
        declare -a all_cpus=()
        for seg in "${segments[@]}"; do
            seg=$(echo "$seg" | xargs)
            if [[ "$seg" == *"-"* ]]; then
                IFS='-' read -r start end <<< "$seg"
                for ((c=start; c<=end; c++)); do
                    all_cpus+=("$c")
                done
            else
                all_cpus+=("$seg")
            fi
        done

        IFS=$'\n' sorted=($(printf '%s\n' "${all_cpus[@]}" | sort -n))
        unset IFS

        local selected=("${sorted[@]:0:$cpus_per_numa}")

        IFS=$'\n' selected_sorted=($(printf '%s\n' "${selected[@]}" | sort -n))
        unset IFS
        for cpu in "${selected_sorted[@]}"; do
            out="${out}${cpu},"
        done
    done

    out="${out%,}"
    echo "$out"
}

# First node NUMA selection
select_first_node_cpus() {
    local total_reserved=$1
    local ht_enabled=$2

    local line
    line=$(lscpu | grep "NUMA node0 CPU" | cut -d: -f2 | xargs)
    if [[ -z "$line" ]]; then
        log_error "Failed to read NUMA node0 CPU list"
        exit 1
    fi

    # Parse and select CPUs from first NUMA node
    IFS=',' read -ra segments <<< "$line"
    declare -a all_cpus=()
    for seg in "${segments[@]}"; do
        seg=$(echo "$seg" | xargs)
        if [[ "$seg" == *"-"* ]]; then
            IFS='-' read -r start end <<< "$seg"
            for ((c=start; c<=end; c++)); do
                all_cpus+=("$c")
            done
        else
            all_cpus+=("$seg")
        fi
    done

    IFS=$'\n' sorted=($(printf '%s\n' "${all_cpus[@]}" | sort -n))
    unset IFS

    local selected=("${sorted[@]:0:$total_reserved}")

    IFS=$'\n' selected_sorted=($(printf '%s\n' "${selected[@]}" | sort -n))
    unset IFS

    local out=""
    for cpu in "${selected_sorted[@]}"; do
        out="${out}${cpu},"
    done

    out="${out%,}"
    echo "$out"
}

###############################################################################
# Main execution
###############################################################################

main() {
    parse_args "$@"

    if [[ "$HELP" == true ]]; then
        show_help
        exit 0
    fi

    log_info "Enterprise Inference Advanced CPU Reservation Calculator"
    log_info "=========================================================="

    # Detect topology
    read -r total_numa threads_per_core total_cpus <<< "$(detect_topology)"
    log_info "System topology: ${total_numa} NUMA nodes, ${total_cpus} CPUs, ${threads_per_core} threads/core"

    # Determine total reserved
    total_reserved=$(determine_total_reserved "$total_numa" "$total_cpus")
    log_info "Total reserved CPUs: ${total_reserved}"

    # Select CPUs
    reserved_cpu_list=$(select_reserved_cpus "$total_reserved" "$total_numa" "$threads_per_core")

    # Output result
    log_success "Reserved CPU list computed successfully"
    log_info "Strategy: ${NUMA_STRATEGY}, HT Strategy: ${HT_STRATEGY}"
    echo "NRI_RESERVED_CPU_LIST=${reserved_cpu_list}"
}

main "$@"
