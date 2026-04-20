#!/bin/bash
# Copyright (C) 2025-2026 Intel Corporation
# SPDX-License-Identifier: Apache-2.0

###############################################################################
# Script: get-model-helm-overrides.sh
# Description: Generate Helm --set overrides from model_benchmark_config.yml
#              This is the SINGLE SOURCE OF TRUTH for model CPU/TP configuration
# Usage: get_model_helm_overrides "meta-llama/Llama-3.1-8B-Instruct"
###############################################################################

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="${SCRIPT_DIR}/../../inventory/metadata/vars/model_benchmark_config.yml"

# Color definitions
readonly RED=$(tput setaf 1 2>/dev/null || echo '')
readonly GREEN=$(tput setaf 2 2>/dev/null || echo '')
readonly YELLOW=$(tput setaf 3 2>/dev/null || echo '')
readonly BLUE=$(tput setaf 4 2>/dev/null || echo '')
readonly NC=$(tput sgr0 2>/dev/null || echo '')

###############################################################################
# Function: get_model_helm_overrides
# Description: Extract model config from YAML and generate Helm --set flags
# Arguments:
#   $1 - model_id (e.g., "meta-llama/Llama-3.1-8B-Instruct")
# Returns:
#   Prints Helm --set flags to stdout
#   Exports variables for use in other scripts
###############################################################################
get_model_helm_overrides() {
    local model_id="$1"

    if [[ -z "$model_id" ]]; then
        echo "${RED}[ERROR]${NC} Model ID is required" >&2
        return 1
    fi

    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo "${RED}[ERROR]${NC} Config file not found: $CONFIG_FILE" >&2
        return 1
    fi

    # Check if Python is available for YAML parsing
    if ! command -v python3 &> /dev/null; then
        echo "${YELLOW}[WARNING]${NC} Python3 not found, using fallback defaults" >&2
        return 2
    fi

    # Detect NUMA topology for fallback calculation
    local numa_nodes=1
    local cpus_per_numa=96
    local reserved_cpus_per_numa=2

    if [[ -f /sys/devices/system/node/online ]]; then
        # Count NUMA nodes
        numa_nodes=$(lscpu | grep "NUMA node(s):" | awk '{print $3}')
        numa_nodes=${numa_nodes:-1}

        # Get PHYSICAL cores only (excluding hyperthreading)
        local logical_cpus
        local threads_per_core
        logical_cpus=$(lscpu | grep "^CPU(s):" | head -1 | awk '{print $2}')
        threads_per_core=$(lscpu | grep "Thread(s) per core:" | awk '{print $4}')

        # If threads_per_core not found, assume 1 (no hyperthreading)
        threads_per_core=${threads_per_core:-1}

        # Calculate physical cores
        local physical_cores=$((logical_cpus / threads_per_core))

        # Calculate physical cores per NUMA
        cpus_per_numa=$((physical_cores / numa_nodes))

        # Calculate reserved CPUs per NUMA (assume balanced distribution)
        # Default to 2 per NUMA if not specified
        reserved_cpus_per_numa=2
    fi

    # Calculate fallback: 1 NUMA node worth of cores minus reserved
    local fallback_cpus=$((cpus_per_numa - reserved_cpus_per_numa))

    # Parse YAML using Python
    local config_json
    config_json=$(python3 - "$model_id" "$fallback_cpus" <<'PYTHON_SCRIPT'
import sys
import yaml
import json

try:
    model_id = sys.argv[1]
    fallback_cpus = int(sys.argv[2])

    with open('/home/general/ei-dev/core/inventory/metadata/vars/model_benchmark_config.yml', 'r') as f:
        config = yaml.safe_load(f)

    model_reqs = config.get('model_cpu_requirements', {})

    if model_id in model_reqs:
        model_config = model_reqs[model_id]
        result = {
            'optimal_cpu_cores': model_config.get('optimal_cpu_cores', 0),
            'tensor_parallel_size': model_config.get('parallelism', {}).get('tensor_parallel_size', 1),
            'pipeline_parallel_size': model_config.get('parallelism', {}).get('pipeline_parallel_size', 1),
            'data_parallel_size': model_config.get('parallelism', {}).get('data_parallel_size', 1),
            'min_memory_gb': model_config.get('memory', {}).get('min_memory_gb', 16),
            'optimal_memory_gb': model_config.get('memory', {}).get('optimal_memory_gb', 32),
            'executor_backend': model_config.get('executor_backend', 'mp'),
            'found_in_config': True
        }
        print(json.dumps(result))
    else:
        # Model not found in config - use 1 NUMA node fallback strategy
        sys.stderr.write(f"WARNING: Model '{model_id}' not found in benchmark config\n")
        sys.stderr.write(f"WARNING: Using fallback strategy: 1 NUMA node = {fallback_cpus} cores (TP=1)\n")
        result = {
            'optimal_cpu_cores': fallback_cpus,
            'tensor_parallel_size': 1,  # Single NUMA node
            'pipeline_parallel_size': 1,
            'data_parallel_size': 1,
            'min_memory_gb': 16,
            'optimal_memory_gb': 32,
            'executor_backend': 'mp',
            'found_in_config': False
        }
        print(json.dumps(result))
except Exception as e:
    sys.stderr.write(f"ERROR: Failed to parse config: {str(e)}\n")
    sys.exit(1)
PYTHON_SCRIPT
)

    if [[ -z "$config_json" ]]; then
        echo "${RED}[ERROR]${NC} Failed to parse model configuration" >&2
        return 1
    fi

    # Extract values using jq or Python
    if command -v jq &> /dev/null; then
        OPTIMAL_CPU_CORES=$(echo "$config_json" | jq -r '.optimal_cpu_cores')
        TENSOR_PARALLEL_SIZE=$(echo "$config_json" | jq -r '.tensor_parallel_size')
        PIPELINE_PARALLEL_SIZE=$(echo "$config_json" | jq -r '.pipeline_parallel_size')
        DATA_PARALLEL_SIZE=$(echo "$config_json" | jq -r '.data_parallel_size')
        OPTIMAL_MEMORY_GB=$(echo "$config_json" | jq -r '.optimal_memory_gb')
        EXECUTOR_BACKEND=$(echo "$config_json" | jq -r '.executor_backend')
    else
        # Fallback to Python
        OPTIMAL_CPU_CORES=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['optimal_cpu_cores'])")
        TENSOR_PARALLEL_SIZE=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['tensor_parallel_size'])")
        PIPELINE_PARALLEL_SIZE=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['pipeline_parallel_size'])")
        DATA_PARALLEL_SIZE=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['data_parallel_size'])")
        OPTIMAL_MEMORY_GB=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['optimal_memory_gb'])")
        EXECUTOR_BACKEND=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin)['executor_backend'])")
    fi

    # Export for use in other scripts
    export MODEL_OPTIMAL_CPU_CORES="$OPTIMAL_CPU_CORES"
    export MODEL_TENSOR_PARALLEL_SIZE="$TENSOR_PARALLEL_SIZE"
    export MODEL_PIPELINE_PARALLEL_SIZE="$PIPELINE_PARALLEL_SIZE"
    export MODEL_DATA_PARALLEL_SIZE="$DATA_PARALLEL_SIZE"
    export MODEL_OPTIMAL_MEMORY_GB="$OPTIMAL_MEMORY_GB"
    export MODEL_EXECUTOR_BACKEND="$EXECUTOR_BACKEND"

    # Generate dynamic balloon annotation
    local balloon_annotation="vllm-balloon-tp${TENSOR_PARALLEL_SIZE}"
    export MODEL_BALLOON_ANNOTATION="$balloon_annotation"

    # Print Helm --set flags
    echo "--set optimal_cpu_cores=${OPTIMAL_CPU_CORES}"
    echo "--set tensor_parallel_size=${TENSOR_PARALLEL_SIZE}"
    echo "--set pipeline_parallel_size=${PIPELINE_PARALLEL_SIZE}"
    echo "--set data_parallel_size=${DATA_PARALLEL_SIZE}"
    echo "--set memory=${OPTIMAL_MEMORY_GB}Gi"
    echo "--set cpu=${OPTIMAL_CPU_CORES}"
    echo "--set cpu_balloon_annotation=${balloon_annotation}"

    # Check if model was found in config
    local found_in_config
    if command -v jq &> /dev/null; then
        found_in_config=$(echo "$config_json" | jq -r '.found_in_config // "true"')
    else
        found_in_config=$(echo "$config_json" | python3 -c "import sys, json; print(json.load(sys.stdin).get('found_in_config', True))")
    fi

    # Log configuration
    if [[ "$found_in_config" == "true" ]]; then
        echo "${GREEN}[SUCCESS]${NC} Model configuration loaded from benchmark database:" >&2
    else
        echo "${YELLOW}[FALLBACK]${NC} Model not in benchmark config - using 1 NUMA node strategy:" >&2
    fi
    echo "${BLUE}[INFO]${NC}   Model: ${model_id}" >&2
    echo "${BLUE}[INFO]${NC}   CPU Cores: ${OPTIMAL_CPU_CORES}" >&2
    echo "${BLUE}[INFO]${NC}   Tensor Parallel: ${TENSOR_PARALLEL_SIZE}" >&2
    echo "${BLUE}[INFO]${NC}   Pipeline Parallel: ${PIPELINE_PARALLEL_SIZE}" >&2
    echo "${BLUE}[INFO]${NC}   Memory: ${OPTIMAL_MEMORY_GB}Gi" >&2
    echo "${BLUE}[INFO]${NC}   Balloon Annotation: ${balloon_annotation}" >&2
    if [[ "$found_in_config" == "false" ]]; then
        echo "${YELLOW}[INFO]${NC}   Strategy: 1 NUMA node (${cpus_per_numa} cores - ${reserved_cpus_per_numa} reserved)" >&2
    fi
}

# If script is executed directly (not sourced), run the function
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [[ $# -lt 1 ]]; then
        echo "Usage: $0 <model_id>" >&2
        echo "Example: $0 'meta-llama/Llama-3.1-8B-Instruct'" >&2
        exit 1
    fi
    get_model_helm_overrides "$1"
fi
