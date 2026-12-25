#!/bin/bash
set -e

CI_MODE=${CI:-false}

if [ "$CI_MODE" = "true" ]; then
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
else
    RED='\033[0;31m' GREEN='\033[0;32m' YELLOW='\033[1;33m' BLUE='\033[0;34m' NC='\033[0m'
fi

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

CONTAINER="slurm"

# Slurm clients block indefinitely when a daemon is gone (e.g. sacctmgr retries
# forever without munge), which would hang the suite instead of failing it.
# `timeout` runs inside the container, so this works on hosts without coreutils.
EXEC_TIMEOUT=${EXEC_TIMEOUT:-60}
dexec() { docker exec "$CONTAINER" timeout "$EXEC_TIMEOUT" "$@"; }
dexec_t() { local t=$1; shift; docker exec "$CONTAINER" timeout "$t" "$@"; }

print_header() { echo -e "${BLUE}================================${NC}\n${BLUE}$1${NC}\n${BLUE}================================${NC}"; }
print_test() { echo -e "${YELLOW}[TEST]${NC} $1"; TESTS_RUN=$((TESTS_RUN + 1)); }
print_pass() { echo -e "${GREEN}[PASS]${NC} $1"; TESTS_PASSED=$((TESTS_PASSED + 1)); }
print_fail() { echo -e "${RED}[FAIL]${NC} $1"; TESTS_FAILED=$((TESTS_FAILED + 1)); }
print_info() { echo -e "${BLUE}[INFO]${NC} $1"; }

test_container_running() {
    print_test "Container is running..."
    if docker compose ps "$CONTAINER" 2>/dev/null | grep -q "Up"; then
        print_pass "Container is running"
    else
        print_fail "Container is not running"
        return 1
    fi
}

test_version_match() {
    print_test "Slurm version matches build arg..."
    ACTUAL=$(dexec scontrol version 2>/dev/null | head -1 | awk '{print $2}')
    if [ -z "${EXPECTED_VERSION:-}" ] || [ "$EXPECTED_VERSION" = "unknown" ]; then
        print_pass "No expected version available (no .env) - running v${ACTUAL}"
        return 0
    elif [ "$ACTUAL" = "$EXPECTED_VERSION" ]; then
        print_pass "Container runs Slurm $ACTUAL as configured"
    else
        print_fail "Expected Slurm $EXPECTED_VERSION, container has $ACTUAL"
        return 1
    fi
}

# Guards the setpriv privilege-drop in docker-entrypoint.sh: a silently
# un-dropped daemon would pass every functional test while running as root.
test_daemon_privileges() {
    print_test "Daemon privilege dropping..."
    PSOUT=$(dexec bash -c "ps -eo comm=,user=" 2>/dev/null)
    BAD=""
    for pair in munged:munge slurmdbd:slurm slurmctld:slurm slurmrestd:slurmrest; do
        proc=${pair%%:*}; want=${pair##*:}
        got=$(echo "$PSOUT" | awk -v p="$proc" '$1==p {print $2; exit}')
        [ "$got" = "$want" ] || BAD="$BAD $proc(user=${got:-absent},want=$want)"
    done
    if [ -z "$BAD" ]; then
        print_pass "munged/slurmdbd/slurmctld/slurmrestd run as their designated users"
    else
        print_fail "Wrong process owner(s):$BAD"
        return 1
    fi
}

test_munge_auth() {
    print_test "MUNGE authentication..."
    if dexec bash -c "munge -n | unmunge" >/dev/null 2>&1; then
        print_pass "MUNGE authentication works"
    else
        print_fail "MUNGE authentication failed"
        return 1
    fi
}

test_mysql_connection() {
    print_test "MySQL database connection..."
    if dexec bash -c "echo 'SELECT 1' | mysql -u\${MYSQL_USER} -p\${MYSQL_PASSWORD} 2>/dev/null" >/dev/null; then
        print_pass "MySQL connection successful"
    else
        print_fail "MySQL connection failed"
        return 1
    fi
}

test_slurmdbd() {
    print_test "slurmdbd daemon..."
    if dexec sacctmgr list cluster -n 2>/dev/null | grep -q "linux"; then
        print_pass "slurmdbd responding, cluster registered"
    else
        print_fail "slurmdbd not responding or cluster not registered"
        return 1
    fi
}

test_slurmctld() {
    print_test "slurmctld daemon..."
    if dexec scontrol ping >/dev/null 2>&1; then
        print_pass "slurmctld responding"
    else
        print_fail "slurmctld not responding"
        return 1
    fi
}

test_compute_nodes() {
    print_test "Compute nodes availability..."
    NODE_COUNT=$(dexec sinfo -N -h 2>/dev/null | wc -l)
    if [ "$NODE_COUNT" -eq 3 ]; then
        print_pass "3 compute nodes available"
    else
        print_fail "Expected 3 compute nodes, found $NODE_COUNT"
        return 1
    fi
}

test_nodes_idle() {
    print_test "Compute nodes idle state..."
    IDLE_NODES=$(dexec sinfo -h -o "%T" 2>/dev/null | grep -c "idle" || echo "0")
    if [ "$IDLE_NODES" -ge 1 ]; then
        print_pass "Nodes in idle state ($IDLE_NODES partitions)"
    else
        print_fail "No nodes in idle state"
        dexec sinfo 2>/dev/null || true
        return 1
    fi
}

test_partition() {
    print_test "Partition configuration..."
    if dexec sinfo -h 2>/dev/null | grep -q "normal"; then
        print_pass "Partition 'normal' exists"
    else
        print_fail "Partition 'normal' not found"
        return 1
    fi
}

test_job_submission() {
    print_test "Job submission..."
    JOB_ID=$(dexec bash -c "cd /data && sbatch --wrap='hostname' 2>&1" | sed -n 's/.*Submitted batch job \([0-9][0-9]*\).*/\1/p')
    if [ -n "$JOB_ID" ]; then
        print_info "  Job ID: $JOB_ID"
        for i in $(seq 1 30); do
            JOB_STATE=$(dexec squeue -j "$JOB_ID" -h -o "%T" 2>/dev/null || echo "COMPLETED")
            [ "$JOB_STATE" = "COMPLETED" ] || [ -z "$JOB_STATE" ] && break
            sleep 1
        done
        print_pass "Job submitted (ID: $JOB_ID)"
    else
        print_fail "Job submission failed"
        return 1
    fi
}

test_job_execution() {
    print_test "Job execution and output..."
    OUTPUT=$(dexec_t 120 bash -c "cd /data && sbatch --wrap='echo SUCCESS_TEST_\$SLURM_JOB_ID' --wait 2>&1 && sleep 2 && cat slurm-*.out | grep SUCCESS_TEST" 2>/dev/null || echo "")
    if echo "$OUTPUT" | grep -q "SUCCESS_TEST"; then
        print_pass "Job executed with output"
    else
        print_fail "Job execution failed"
        return 1
    fi
}

test_job_accounting() {
    print_test "Job accounting..."
    if dexec sacct -n --format=JobID -X 2>/dev/null | grep -q "[0-9]"; then
        print_pass "Job accounting works"
    else
        print_fail "No jobs in accounting"
        return 1
    fi
}

test_resource_tracking() {
    print_test "Resource tracking (jobacct_gather/linux)..."
    JOB_OUTPUT=$(dexec_t 120 bash -c "sbatch --wrap='sleep 8' --wait" 2>&1)
    JOB_ID=$(echo "$JOB_OUTPUT" | sed -n 's/.*Submitted batch job \([0-9][0-9]*\).*/\1/p')
    if [ -z "$JOB_ID" ]; then
        print_fail "Could not submit resource tracking job"
        return 1
    fi
    sleep 3
    MAX_RSS=$(dexec sacct -j "$JOB_ID.batch" -n -o MaxRSS 2>/dev/null | tr -d '[:space:]')
    if [ -n "$MAX_RSS" ] && [ "$MAX_RSS" != "0" ]; then
        print_pass "Resource tracking works (MaxRSS: $MAX_RSS)"
    else
        print_fail "No resource usage recorded (MaxRSS: '$MAX_RSS')"
        dexec sacct -j "$JOB_ID" -o JobID,MaxRSS,State 2>/dev/null || true
        return 1
    fi
}

test_multi_node_job() {
    print_test "Multi-node job allocation..."
    JOB_OUTPUT=$(dexec_t 120 bash -c "srun -N 2 hostname" 2>&1 || echo "FAILED")
    OUTPUT_LINES=$(echo "$JOB_OUTPUT" | grep -v "^$" | wc -l)
    if [ "$OUTPUT_LINES" -eq 2 ]; then
        print_pass "Multi-node job ran on 2 nodes"
    else
        print_fail "Multi-node job failed"
        print_info "  Output: $JOB_OUTPUT"
        return 1
    fi
}

test_rest_api() {
    print_test "REST API (slurmrestd)..."

    # Auto-detect API version from Slurm version. Each release ships a rolling
    # window of data_parser/openapi versions, so try newest first.
    # `scontrol version` prints e.g. "slurm 26.11.1"; awk/cut keeps this portable
    # (BSD grep on macOS has no -P, which silently defaulted the version)
    SLURM_VER=$(dexec scontrol version 2>/dev/null | head -1 | awk '{print $2}' | cut -d. -f1,2)
    [ -n "$SLURM_VER" ] || SLURM_VER="26.11"
    case "$SLURM_VER" in
        25.05) API_VERSIONS="v0.0.42" ;;
        25.11) API_VERSIONS="v0.0.44 v0.0.43 v0.0.42" ;;
        26.05) API_VERSIONS="v0.0.45 v0.0.44 v0.0.43" ;;
        26.11) API_VERSIONS="v0.0.46 v0.0.45 v0.0.44 v0.0.43" ;;
        *)     API_VERSIONS="v0.0.46 v0.0.45 v0.0.44 v0.0.43" ;;
    esac

    for API_VERSION in $API_VERSIONS; do
        if dexec curl -sf --unix-socket /var/run/slurmrestd/slurmrestd.socket \
            "http://localhost/slurm/${API_VERSION}/ping" >/dev/null 2>&1; then
            API_VERSION_USED="$API_VERSION"
            print_pass "REST API responding (${API_VERSION})"
            return 0
        fi
    done

    print_fail "REST API not responding (tried: ${API_VERSIONS})"
    return 1
}

# Exercises auth/jwt end to end: mint a token, then reach slurmrestd over its
# TCP listener (the published 6820 path) instead of the unix socket's ident auth.
test_rest_tcp_jwt() {
    print_test "REST API over TCP with JWT (6820)..."
    if [ -z "${API_VERSION_USED:-}" ]; then
        print_fail "No usable API version from unix-socket test"
        return 1
    fi
    # NOTE: `scontrol token` takes keyword args (`lifespan=`, `username=`),
    # NOT getopt-style flags — `-t`/`-l` are rejected with "invalid option".
    TOKEN=$(dexec scontrol token username=slurm lifespan=60 2>/dev/null \
        | sed -n 's/^SLURM_JWT=//p')
    if [ -z "$TOKEN" ]; then
        print_fail "Could not mint JWT via scontrol token"
        return 1
    fi
    if dexec curl -sf -m 15 -H "Authorization: Bearer ${TOKEN}" \
        "http://localhost:6820/slurm/${API_VERSION_USED}/ping" >/dev/null 2>&1; then
        print_pass "JWT accepted over TCP 6820 (${API_VERSION_USED})"
    else
        print_fail "JWT auth or TCP listener on 6820 failed"
        return 1
    fi
}

test_ssh_listen() {
    print_test "SSH daemon listening..."
    OK=""
    if dexec bash -c "echo >/dev/tcp/127.0.0.1/22" 2>/dev/null; then OK=yes; fi
    if [ -n "$OK" ] && ! bash -c "echo >/dev/tcp/localhost/${SSH_HOST_PORT:-2222}" 2>/dev/null; then
        OK=""
    fi
    if [ -n "$OK" ]; then
        print_pass "sshd up on 22 (container) and 2222 (host)"
    else
        print_fail "sshd not listening on 22 (container) or 2222 (host)"
        return 1
    fi
}

main() {
    if [ -f .env ]; then
        SLURM_VERSION=$(grep SLURM_VERSION .env | cut -d= -f2)
    else
        SLURM_VERSION=$(dexec scontrol version 2>/dev/null | head -1 | awk '{print $2}')
        [ -n "$SLURM_VERSION" ] || SLURM_VERSION="unknown"
    fi
    EXPECTED_VERSION="${SLURM_VERSION:-unknown}"

    print_header "Slurm Docker Test Suite (v${SLURM_VERSION})"
    echo ""

    test_container_running || true
    test_version_match || true
    test_munge_auth || true
    test_daemon_privileges || true
    test_mysql_connection || true
    test_slurmdbd || true
    test_slurmctld || true
    test_compute_nodes || true
    test_nodes_idle || true
    test_partition || true
    test_job_submission || true
    test_job_execution || true
    test_job_accounting || true
    test_resource_tracking || true
    test_multi_node_job || true
    test_rest_api || true
    test_rest_tcp_jwt || true
    test_ssh_listen || true

    echo ""
    print_header "Test Summary"
    echo -e "Run: ${BLUE}$TESTS_RUN${NC}  Passed: ${GREEN}$TESTS_PASSED${NC}  Failed: ${RED}$TESTS_FAILED${NC}"
    echo ""

    if [ $TESTS_FAILED -eq 0 ]; then
        echo -e "${GREEN}All tests passed${NC}"
        [ "$CI_MODE" = "true" ] && echo "::notice title=Tests::All $TESTS_RUN tests passed"
        exit 0
    else
        echo -e "${RED}$TESTS_FAILED test(s) failed${NC}"
        [ "$CI_MODE" = "true" ] && echo "::error title=Tests::$TESTS_FAILED/$TESTS_RUN failed"
        exit 1
    fi
}

main
