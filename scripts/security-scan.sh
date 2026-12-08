#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
PROJECT_ROOT=$(cd -- "$SCRIPT_DIR/.." && pwd)
PROJECT_JDK=${PROJECT_JDK:-"$HOME/.sdkman/candidates/java/21.0.8-tem"}
OUT=${OUT:-"$PROJECT_ROOT/target/security-evidence"}
TRIVY_IMAGE=${TRIVY_IMAGE:-aquasec/trivy:latest}
TRIVY_CACHE=${TRIVY_CACHE:-"$HOME/.cache/trivy"}
TRIVY_DB_REPOSITORY=${TRIVY_DB_REPOSITORY:-mirror.gcr.io/aquasec/trivy-db:2}
TRIVY_JAVA_DB_REPOSITORY=${TRIVY_JAVA_DB_REPOSITORY:-mirror.gcr.io/aquasec/trivy-java-db:1}
TRIVY_TIMEOUT=${TRIVY_TIMEOUT:-90m}
SERVICES=(invoiceflow-api invoiceflow-notifications)

usage() {
  cat <<'EOF'
Usage: ./scripts/security-scan.sh <before|after|compare>

  before   Scan Java dependencies and both container images before migration.
  after    Repeat scans with the same vulnerability databases, then compare.
  compare  Regenerate CVE comparisons from existing before/after reports.

Optional environment variables:
  OUT           Report directory (default: target/security-evidence)
  PROJECT_JDK   Java 21+ home for Maven (default: SDKMAN Java 21)
  TRIVY_IMAGE   Trivy Docker image (default: aquasec/trivy:latest)
  TRIVY_CACHE   Trivy database cache (default: ~/.cache/trivy)
  TRIVY_DB_REPOSITORY   Vulnerability database (default: mirror.gcr.io/aquasec/trivy-db:2)
  TRIVY_JAVA_DB_REPOSITORY   Java database (default: mirror.gcr.io/aquasec/trivy-java-db:1)
  TRIVY_TIMEOUT   Database and scan timeout (default: 90m)
  NVD_API_KEY   Required for before and after scans; never written to reports.
EOF
}

fail() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

require_file() {
  [[ -s "$1" ]] || fail "Missing or empty report: $1"
}

run_owasp() {
  local phase=$1
  local report_dir="$OUT/owasp-$phase"
  local log="$OUT/owasp-$phase.log"
  local update_args=()

  if [[ "$phase" == after ]]; then
    update_args=(-DautoUpdate=false)
  fi

  printf '\n==> OWASP Dependency-Check (%s)\n' "$phase"
  if ! JAVA_HOME="$PROJECT_JDK" PATH="$PROJECT_JDK/bin:$PATH" \
    mvn org.owasp:dependency-check-maven:13.0.0:aggregate \
    -DnvdApiKey="$NVD_API_KEY" \
    -Dformat=ALL \
    -Dodc.outputDirectory="$report_dir" \
    -DfailBuildOnCVSS=11 \
    "${update_args[@]}" >"$log" 2>&1; then
    fail "OWASP scan failed. See $log"
  fi
  require_file "$report_dir/dependency-check-report.json"
}

trivy_docker() {
  docker run --rm \
    -e GODEBUG=http2client=0 \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "$TRIVY_CACHE:/root/.cache/" \
    "$TRIVY_IMAGE" "$@"
}

run_trivy() {
  local phase=$1
  local service report
  local database_args=()

  if [[ "$phase" == after ]]; then
    database_args=(--skip-db-update --skip-java-db-update)
  else
    docker pull "$TRIVY_IMAGE"
  fi

  for service in "${SERVICES[@]}"; do
    printf '\n==> Build %s:%s\n' "$service" "$phase"
    docker build --build-arg "SERVICE=$service" --tag "$service:$phase" "$PROJECT_ROOT"

    report="$OUT/trivy-$service-$phase.json"
    printf '\n==> Trivy scan %s:%s\n' "$service" "$phase"
    if ! trivy_docker --timeout "$TRIVY_TIMEOUT" image --quiet --scanners vuln --format json \
      --db-repository "$TRIVY_DB_REPOSITORY" \
      --java-db-repository "$TRIVY_JAVA_DB_REPOSITORY" \
      "${database_args[@]}" "$service:$phase" >"$report"; then
      rm -f "$report"
      fail "Trivy scan failed for $service:$phase"
    fi
    require_file "$report"
  done
}

compare_reports() {
  local label=$1
  local before_json=$2
  local after_json=$3
  local filter=$4
  local prefix=$5
  local before_list="$OUT/$prefix-before.txt"
  local after_list="$OUT/$prefix-after.txt"
  local introduced="$OUT/$prefix-introduced.txt"
  local resolved="$OUT/$prefix-resolved.txt"

  require_file "$before_json"
  require_file "$after_json"
  jq -r "$filter" "$before_json" | sort -u >"$before_list"
  jq -r "$filter" "$after_json" | sort -u >"$after_list"
  comm -13 "$before_list" "$after_list" >"$introduced"
  comm -23 "$before_list" "$after_list" >"$resolved"

  printf '%-24s %4s before, %4s after, %4s introduced, %4s resolved\n' \
    "$label" \
    "$(wc -l <"$before_list")" \
    "$(wc -l <"$after_list")" \
    "$(wc -l <"$introduced")" \
    "$(wc -l <"$resolved")"
}

compare_all() {
  local service
  printf '\n==> CVE comparison\n'
  compare_reports \
    'OWASP dependencies' \
    "$OUT/owasp-before/dependency-check-report.json" \
    "$OUT/owasp-after/dependency-check-report.json" \
    '.dependencies[]?.vulnerabilities[]?.name' \
    owasp

  for service in "${SERVICES[@]}"; do
    compare_reports \
      "Trivy $service" \
      "$OUT/trivy-$service-before.json" \
      "$OUT/trivy-$service-after.json" \
      '.Results[]?.Vulnerabilities[]?.VulnerabilityID' \
      "trivy-$service"
  done
  printf '\nEvidence: %s\n' "$OUT"
}

MODE=${1:-}
case "$MODE" in
  -h|--help)
    usage
    exit 0
    ;;
  before|after)
    [[ -n "${NVD_API_KEY:-}" ]] || fail 'Set NVD_API_KEY in this terminal first.'
    [[ -x "$PROJECT_JDK/bin/java" ]] || fail "Java not found at $PROJECT_JDK"
    for command in mvn docker jq; do
      command -v "$command" >/dev/null || fail "Required command not found: $command"
    done
    mkdir -p "$OUT" "$TRIVY_CACHE"
    cd "$PROJECT_ROOT"

    if [[ "$MODE" == after ]]; then
      require_file "$OUT/owasp-before/dependency-check-report.json"
      for service in "${SERVICES[@]}"; do
        require_file "$OUT/trivy-$service-before.json"
      done
    fi

    run_owasp "$MODE"
    run_trivy "$MODE"
    if [[ "$MODE" == after ]]; then
      compare_all
    else
      printf '\nBaseline complete. Evidence: %s\n' "$OUT"
    fi
    ;;
  compare)
    command -v jq >/dev/null || fail 'Required command not found: jq'
    compare_all
    ;;
  '')
    usage >&2
    exit 2
    ;;
  *)
    fail "Unknown mode: $MODE. Use before, after, or compare."
    ;;
esac
