# Intel AI for Enterprise Inference - CPU Optimization Guide

## Overview

Enterprise Inference uses **NRI (Node Resource Interface) CPU Balloons** to provide intelligent, NUMA-aware CPU allocation for LLM serving workloads. This advanced resource management system supports tensor parallelism, data parallelism, and ensures physical core allocation for optimal inference performance.

**Key Features:**
- **Dynamic CPU Balloons**: Allocates physical CPU cores to model serving pods
- **NUMA-Aware**: Distributes TP workers across NUMA nodes for optimal memory bandwidth
- **Tensor Parallelism Support**: TP1, TP2, TP4, TP8 configurations
- **Data Parallelism**: Multiple replicas with independent CPU allocations
- **Physical Cores Only**: Filters hyperthreads to prevent vLLM misdetection
- **Fail-Fast Validation**: Pre-deployment checks to prevent resource conflicts

---

## Architecture

### NRI CPU Balloons

The system uses composite balloon types that provide NUMA-aware CPU allocation:

**Available Balloon Types:**
- `vllm-balloon-tp1`: Single NUMA node (e.g., 32 cores from NUMA0)
- `vllm-balloon-tp2`: Two NUMA nodes (e.g., 16 cores NUMA0 + 16 cores NUMA1)
- `vllm-balloon-tp4`: Four NUMA nodes (8 cores each)
- `vllm-balloon-tp8`: Eight NUMA nodes (4 cores each)

**How It Works:**
1. Model deployment specifies CPU cores and tensor parallel size
2. Pre-deployment validation checks available CPUs
3. Helm deployment requests CPUs with balloon annotation
4. NRI allocates physical cores from appropriate NUMA nodes
5. Container sees only physical cores (hyperthreads filtered)

---

## Model Configuration

### Model Benchmark Config

Models are configured in `core/inventory/metadata/vars/model_benchmark_config.yml`:

```yaml
model_cpu_requirements:
  "meta-llama/Llama-3.1-8B-Instruct":
    optimal_cpu_cores: 32              # Physical cores per replica
    min_cpu_cores: 16                  # Minimum for acceptable performance
    parallelism:
      tensor_parallel_size: 2          # Requires 2 NUMA nodes
      pipeline_parallel_size: 1        # Usually 1 for LLM inference
      data_parallel_size: 2            # Number of replicas
    memory:
      min_memory_gb: 32                # Minimum memory per replica
      optimal_memory_gb: 48            # Optimal memory per replica
    executor_backend: "mp"             # "mp" for multiprocessing
```

**Key Parameters:**
- `optimal_cpu_cores`: Number of physical cores per replica (must be divisible by TP size)
- `tensor_parallel_size`: Number of NUMA nodes to use (1, 2, 4, or 8)
- `data_parallel_size`: Number of replicas to deploy
- `memory`: Memory requirements per replica

### Reserved CPU Config

Infrastructure components reserve CPUs dynamically based on deployment profile:

```yaml
# core/inventory/metadata/vars/reserved_cpu_config.yml
deployment_profiles:
  minimal:
    total_reserved_cpus: 8       # Kubernetes + CoreDNS
  standard:
    total_reserved_cpus: 12      # + Keycloak + APISIX + GenAI Gateway
  observability:
    total_reserved_cpus: 16      # + Prometheus + Grafana
  full:
    total_reserved_cpus: 20      # + Istio + Ceph
```

**Calculation:**
```
reserved_per_numa = total_reserved_cpus / num_numa_nodes
```

Example: 12 CPUs / 4 NUMA nodes = 3 CPUs reserved per NUMA node

---

## Deployment

### Pre-Deployment Validation

The system automatically validates CPU availability before deployment:

```bash
# Validation runs automatically during deployment
# Manual validation:
cd /home/general/ei-dev/core
./lib/models/validate-cpu-requirements.sh "llama-8b,qwen-1.7b" "c"
```

**Validation Checks:**
1. **Total CPU Availability**: `required <= (total - already_allocated - reserved)`
2. **NUMA Node Count**: `max_tp_size <= total_numa_nodes`
3. **Minimum Workload CPUs**: `(total - reserved) >= 16`

**Validation Output:**
```
[INFO] ==============================================================
[INFO] CPU Requirement Pre-Flight Validation
[INFO] ==============================================================
[INFO] Detecting cluster topology...
[SUCCESS] Detected: 192 CPUs, 4 NUMA nodes
[INFO] Deployment profile: standard
[INFO] Reserved CPUs for components: 12

[INFO] Analyzing model requirements...
[INFO] --------------------------------------------------------------
[INFO]   llama-8b (meta-llama/Llama-3.1-8B-Instruct)
[INFO]     - CPU cores per replica: 32
[INFO]     - Replicas: 2
[INFO]     - Total CPUs: 64 (32 x 2)
[INFO]     - Tensor Parallel (TP): 2
[INFO]     - Requires 2 NUMA nodes per replica (balanced)
[INFO] --------------------------------------------------------------
[INFO] Total model CPUs needed: 64

[INFO] Checking currently allocated CPUs from NRI balloons...
[INFO] Already allocated CPUs: 0

[INFO] ==============================================================
[INFO] Validation Summary
[INFO] ==============================================================
[INFO] System Configuration:
[INFO]   Total CPUs: 192
[INFO]   NUMA Nodes: 4

[INFO] Resource Allocation:
[INFO]   Already Allocated (existing models): 0 CPUs
[INFO]   Reserved (components): 12 CPUs
[INFO]   Requested (new models): 64 CPUs
[INFO]   Total Required: 76 CPUs
[INFO]   Available: 192 CPUs (192 - 0 allocated)
[INFO]   Spare: 116 CPUs

[SUCCESS] ✅ Validation PASSED - Sufficient resources available
[SUCCESS] Deployment can proceed
```

### Model Deployment

Models are deployed via the main orchestrator:

```bash
cd /home/general/ei-dev/core
bash inference-stack-deploy.sh

# Select models to deploy
# System automatically:
# 1. Validates CPU requirements
# 2. Calculates CPU doubling (cores * 2)
# 3. Applies balloon annotation
# 4. Deploys via Helm with correct resource requests
```

**CPU Doubling Explained:**

With `hideHyperthreads: true`, the NRI balloon policy filters hyperthread siblings. To get the correct number of physical cores:

- **Issue**: Requesting 32 CPUs allocates 16 physical + 16 HT siblings, then filters to 16 physical
- **Solution**: Request double CPUs: `cpu: {{ model_optimal_cpu_cores * 2 }}`
- **Result**: Requesting 64 CPUs → allocates 32 physical + 32 HT → filters to expose 32 physical cores to container

**Why `hideHyperthreads: true` is required:**
- With `false`: vLLM detects hyperthreads as physical cores (incorrect)
- With `true`: NRI filters HT siblings, exposes only physical cores to container

---

## Verification

### Check NRI Balloon Policy

```bash
# Verify NRI daemon is running
kubectl get pods -n kube-system | grep nri-resource-policy

# Expected output:
# nri-resource-policy-xxxxx   1/1   Running   0   5d

# Check NRI logs
kubectl logs -n kube-system -l app.kubernetes.io/name=nri-resource-policy -f
```

### Check Model CPU Allocation

```bash
# Get model pod name
kubectl get pods -n default | grep llama

# Check CPU allocation from container perspective
kubectl exec <model-pod> -- cat /proc/self/status | grep Cpus_allowed_list

# Expected output (32 physical cores):
# Cpus_allowed_list:  12-43

# Check balloon allocation
kubectl exec -n kube-system <nri-pod> -- \
  nri-resource-policy-cli show balloons

# Verify vLLM detection
kubectl logs <model-pod> | grep "Detected"

# Expected output:
# INFO: Detected 32 CPU cores
```

### Verify NUMA Distribution

For TP=2 models, verify cores are balanced across NUMA nodes:

```bash
# Check NUMA affinity
kubectl exec <model-pod> -- numactl --show

# Expected for TP=2 with 32 cores:
# policy: default
# preferred node: current
# cpubind: 0 1  (cores from NUMA 0 and 1)
# membind: 0 1  (memory from NUMA 0 and 1)
```

---

## Multi-Model Deployment Example

**System:** 192 physical cores, 4 NUMA nodes (48 cores per NUMA)

**Deployed Models:**
1. Llama 3.1 8B (TP=2, replicas=2): 32 cores × 2 = 64 cores
2. Llama 3.2 3B (TP=2, replicas=1): 32 cores × 1 = 32 cores
3. Qwen 1.7B (TP=1, replicas=1): 32 cores × 1 = 32 cores
4. Qwen 4B (TP=2, replicas=1): 20 cores × 1 = 20 cores

**Total Allocation:**
- Models: 148 cores (77% utilization)
- Reserved: 12 cores
- Available: 32 cores

**CPU Assignments (no overlaps):**
- Reserved: CPUs 0-11
- Llama 8B replica-0: CPUs 12-43 (16 NUMA0 + 16 NUMA1)
- Llama 8B replica-1: CPUs 44-75 (16 NUMA2 + 16 NUMA3)
- Llama 3B: CPUs 76-107 (16 NUMA0 + 16 NUMA1)
- Qwen 1.7B: CPUs 108-139 (32 NUMA2)
- Qwen 4B: CPUs 140-159 (10 NUMA2 + 10 NUMA3)

---

## Troubleshooting

### Problem: Model uses hyperthreads (CPUs 192-383)

**Symptoms:**
```bash
kubectl logs <model-pod> | grep "Detected"
# Shows: Detected 64 CPU cores (should be 32)
```

**Cause:** `hideHyperthreads: false` or CPU request not doubled

**Fix:**
```bash
# Verify gen-balloon-types.py has hideHyperthreads: true
cat core/roles/nri_cpu_balloons/files/gen-balloon-types.py | grep hideHyperthreads

# Should show: hideHyperthreads: true

# Verify playbook doubles CPU request
grep "model_optimal_cpu_cores.*\* 2" core/playbooks/deploy-inference-models.yml

# Redeploy NRI balloon policy
cd core/kubespray
ansible-playbook -i inventory/ei-cluster/hosts.yaml \
  playbooks/deploy-cpu-optimization.yml

# Restart model pods
kubectl rollout restart deployment <model-deployment>
```

### Problem: Only half expected cores allocated

**Symptoms:**
```bash
kubectl exec <model-pod> -- cat /proc/self/status | grep Cpus_allowed_list
# Shows: Cpus_allowed_list: 12-27 (16 cores, expected 32)
```

**Cause:** CPU request not doubled with `hideHyperthreads: true`

**Fix:**
```bash
# Update playbook to double CPU request
vi core/playbooks/deploy-inference-models.yml

# Find:
--set cpu="{{ model_optimal_cpu_cores }}"

# Change to:
--set cpu="{{ (model_optimal_cpu_cores | int * 2) }}"

# Redeploy model
bash core/inference-stack-deploy.sh
# Select: 2) Update Existing Deployment
```

### Problem: Model pods stuck in Pending

**Symptoms:**
```bash
kubectl get pods
# Shows: model-pod   0/1   Pending   0   5m
```

**Diagnosis:**
```bash
kubectl describe pod <model-pod>

# Check events for:
# - "Insufficient cpu"
# - "Topology Affinity Error"
# - "NRI rejection"
```

**Common Causes:**
1. **Insufficient CPUs**: Total required exceeds available
2. **Topology Manager rejection**: `restricted` policy requires exact NUMA fit
3. **NRI balloon not available**: NRI daemon not running

**Fix:**
```bash
# Check available CPUs
./core/lib/models/validate-cpu-requirements.sh "model-name" "c"

# Scale down other models or use larger instance
# Or reduce TP size in model_benchmark_config.yml

# Check NRI daemon
kubectl get pods -n kube-system | grep nri-resource-policy
```

### Problem: Validation shows wrong available CPUs

**Symptoms:**
```
[INFO] Available: 192 CPUs (should show ~44 CPUs with 4 models deployed)
```

**Cause:** Not querying NRI for current allocations

**Fix:** Ensure you're using the latest validation script with `get_allocated_cpus_from_nri()` function

```bash
# Check script version
grep "get_allocated_cpus_from_nri" core/lib/models/validate-cpu-requirements.sh

# If not found, update from repository
git pull origin main

# Or manually copy from core/ to core/kubespray/
cp core/lib/models/validate-cpu-requirements.sh \
   core/kubespray/lib/models/
```

### Problem: Model name not recognized in validation

**Symptoms:**
```
[WARNING] Unknown model name: cpu-qwen3-1-7b, skipping
```

**Cause:** Model name variant not in MODEL_ID_MAP

**Fix:**
```bash
# Add to validation script
vi core/lib/models/validate-cpu-requirements.sh

# Add entry to MODEL_ID_MAP (around line 40):
["cpu-qwen3-1-7b"]="Qwen/Qwen3-1.7B"

# Copy to kubespray
cp core/lib/models/validate-cpu-requirements.sh \
   core/kubespray/lib/models/
```

---

## Performance Considerations

### NUMA Affinity

**Impact:** Cross-NUMA memory access is 3-4x slower than local access

**Optimization:**
- TP workers split across NUMA nodes use local NUMA memory
- Each worker has dedicated memory bandwidth
- TP=2 on 2 NUMA nodes: 2× memory bandwidth vs TP=2 on 1 NUMA

### Hyperthread Filtering

**Why Physical Cores Only:**
- Physical cores provide better inference performance
- Hyperthreads share execution resources (ALU, FPU)
- vLLM optimized for physical cores, not SMT siblings

**Performance Impact:**
- Physical cores: ~100% throughput
- With hyperthreads: ~60-70% throughput (resource contention)

### Memory Bandwidth

**NUMA Memory Controllers:**
- Each NUMA node has dedicated memory controllers
- TP=2 on 2 NUMA nodes: 2× memory bandwidth
- Critical for large batch sizes and long sequences

**Best Practices:**
- Match TP size to NUMA node count (TP=2 for 2+ NUMA systems)
- Avoid cross-NUMA allocations when possible
- Use TP=1 for small models (<7B parameters)
- Use TP=2 for medium models (7-13B parameters)
- Use TP=4+ for large models (30B+ parameters)

---

## Configuration Files Reference

### Core Files

**Model Configuration:**
- `core/inventory/metadata/vars/model_benchmark_config.yml` - Model CPU/memory requirements

**Reserved CPUs:**
- `core/inventory/metadata/vars/reserved_cpu_config.yml` - Component CPU reservations

**Balloon Generation:**
- `core/roles/nri_cpu_balloons/files/gen-balloon-types.py` - Generates TP1/TP2/TP4/TP8 configs

**Validation:**
- `core/lib/models/validate-cpu-requirements.sh` - Pre-flight validation

**Model Config Parser:**
- `core/lib/models/get-model-helm-overrides.sh` - Extracts model settings

**Deployment:**
- `core/playbooks/deploy-inference-models.yml` - Model deployment orchestration
- `core/playbooks/deploy-cpu-optimization.yml` - NRI balloon deployment
- `core/playbooks/tasks/load-model-config.yml` - Model config loader

### File Synchronization

**CRITICAL:** Two copies of files must stay in sync:
- Source: `core/roles/nri_cpu_balloons/files/`
- Target: `core/kubespray/roles/nri_cpu_balloons/files/`

Always edit source first, then copy to target:

```bash
# Edit source
vi core/roles/nri_cpu_balloons/files/gen-balloon-types.py

# Copy to kubespray
cp core/roles/nri_cpu_balloons/files/gen-balloon-types.py \
   core/kubespray/roles/nri_cpu_balloons/files/
```

---

## Advanced Debugging

### NRI Daemon Logs

```bash
# Check NRI daemon logs
kubectl logs -n kube-system -l app.kubernetes.io/name=nri-resource-policy -f

# Look for:
# - "Allocated balloon" (successful allocation)
# - "Failed to allocate" (allocation failure)
# - "Released balloon" (pod deletion)
```

### NRI Configuration

```bash
# Dump NRI configuration
kubectl exec -n kube-system <nri-pod> -- \
  cat /etc/nri-resource-policy/nri-resource-policy.cfg

# Check balloon types
kubectl exec -n kube-system <nri-pod> -- \
  nri-resource-policy-cli show balloons --verbose

# Verify CPU topology
kubectl exec -n kube-system <nri-pod> -- \
  lscpu | grep -E "NUMA|CPU\(s\)|Thread"
```

### Model Pod CPU Sets

```bash
# Check cgroup cpuset
kubectl exec <model-pod> -- cat /sys/fs/cgroup/cpuset/cpuset.cpus

# Check allowed CPUs
kubectl exec <model-pod> -- cat /proc/self/status | grep Cpus_allowed_list

# Check NUMA policy
kubectl exec <model-pod> -- numactl --show
```

---

## Summary

**CPU optimization provides:**
- **NUMA-aware allocation** for optimal memory bandwidth
- **Physical cores only** for maximum inference performance
- **Tensor parallelism support** (TP1/TP2/TP4/TP8)
- **Data parallelism support** (multiple replicas)
- **Pre-deployment validation** to prevent resource conflicts
- **Dynamic resource management** for multi-model deployments

**Key Takeaways:**
- Always use physical cores (hideHyperthreads: true)
- Match TP size to NUMA node count for best performance
- Use validation script before deployment
- Monitor CPU allocation with verification commands
- Keep source and kubespray files in sync

For additional help, see:
- [Multi-Node Deployment Guide](multi-node-deployment.md)
- [Model Configuration Guide](model-configuration.md)
- [Inventory Design Guide](inventory-design-guide.md)
