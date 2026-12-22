#!/usr/bin/env bash
#
# Minimal RocketMQ end-to-end smoke test.
#
# Brings up one name server and one broker from the image under test and moves
# a single message through them with the mqadmin client that ships in the very
# same image.
#
#   usage: e2e.sh <image> [rocketmq-version]
#
set -Eeo pipefail

IMAGE="${1:-}"
if [ -z "${IMAGE}" ]; then
    echo "usage: ${0} <image> [rocketmq-version]" >&2
    exit 2
fi
VERSION="${2:-}"

ID="$$"
NET="rmq-e2e-net-${ID}"
NAMESRV_C="rmq-e2e-namesrv-${ID}"
BROKER_C="rmq-e2e-broker-${ID}"
NAMESRV="${NAMESRV_C}:9876"
BROKER_NAME="broker-a"
CLUSTER="DefaultCluster"
TOPIC="RMQ_E2E_TOPIC_${ID}"
GROUP="RMQ_E2E_GROUP_${ID}"
BODY="rocketmq-e2e-${ID}"

# the distributed images ask for a 4G heap, the runner does not need that
JAVA_OPTS="-Xms512m -Xmx512m -Xmn128m -XX:MaxDirectMemorySize=1g -XX:+IgnoreUnrecognizedVMOptions"

log() { echo "[e2e] $*"; }
fail() { echo "[e2e] FAIL: $*" >&2; exit 1; }

cleanup() {
    rc=$?
    docker rm -f "${BROKER_C}" "${NAMESRV_C}" >/dev/null 2>&1 || true
    docker ps -aq --filter "label=e2e=${ID}" | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network rm "${NET}" >/dev/null 2>&1 || true
    exit "${rc}"
}
trap cleanup EXIT

# run the mqadmin client from the image under test
admin() {
    timeout 180 docker run --rm --label "e2e=${ID}" --network "${NET}" "${IMAGE}" mqadmin "$@"
}

# everything the containers said, so that a failure explains itself
dump_state() {
    echo "[e2e] ----- name server state -----" >&2
    docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}' "${NAMESRV_C}" >&2 2>&1 || true
    echo "[e2e] ----- name server logs -----" >&2
    docker logs --tail 40 "${NAMESRV_C}" >&2 2>&1 || true
    echo "[e2e] ----- broker state -----" >&2
    docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}' "${BROKER_C}" >&2 2>&1 || true
    echo "[e2e] ----- broker logs -----" >&2
    docker logs --tail 80 "${BROKER_C}" >&2 2>&1 || true
    echo "[e2e] ----- broker.conf -----" >&2
    docker exec "${BROKER_C}" tail -5 /opt/rocketmq/conf/broker.conf >&2 2>&1 || true
    echo "[e2e] ----- cluster list -----" >&2
    admin clusterList -n "${NAMESRV}" >&2 2>&1 || true
}

# the container died before it became ready
container_gone() {
    [ "$(docker inspect -f '{{.State.Running}}' "${BROKER_C}" 2>/dev/null || echo false)" != "true" ]
}

# wait until the given check succeeds, at most $2 seconds
wait_for() {
    local what="$1" timeout="$2" check="$3"
    local deadline=$(( SECONDS + timeout ))
    while [ "${SECONDS}" -lt "${deadline}" ]; do
        if "${check}"; then
            log "${what} is ready"
            return 0
        fi
        sleep 3
    done
    fail "${what} was not ready after ${timeout}s"
}

# the name server answers as soon as it prints the cluster list header
namesrv_ready() {
    local out
    out="$(admin clusterList -n "${NAMESRV}" 2>&1 || true)"
    grep -qF "#Cluster Name" <<<"${out}"
}

# the broker shows up in the cluster list once it registered itself
broker_ready() {
    local out
    out="$(admin clusterList -n "${NAMESRV}" 2>&1 || true)"
    grep -qF "${BROKER_NAME}" <<<"${out}"
}

log "network ${NET}"
docker network create "${NET}" >/dev/null

log "starting the name server"
docker run -d --name "${NAMESRV_C}" --network "${NET}" \
    -e JAVA_OPT_EXT="${JAVA_OPTS}" \
    "${IMAGE}" mqnamesrv >/dev/null

wait_for "name server" 180 namesrv_ready

log "starting the broker"
# the broker only reads a configuration file when it is told to, so the name
# server address has to be written into that file and passed with -c
docker run -d --name "${BROKER_C}" --network "${NET}" \
    -e NAMESRV_ADDR="${NAMESRV}" \
    -e JAVA_OPT_EXT="${JAVA_OPTS}" \
    "${IMAGE}" \
    sh -c 'printf "namesrvAddr=%s\n" "${NAMESRV_ADDR}" >> "${ROCKETMQ_HOME}/conf/broker.conf" && exec mqbroker -c "${ROCKETMQ_HOME}/conf/broker.conf"' >/dev/null

# a broker that dies is not a broker that is slow to start
deadline=$(( SECONDS + 240 ))
while [ "${SECONDS}" -lt "${deadline}" ]; do
    if broker_ready; then
        log "broker is ready"
        break
    fi
    if container_gone; then
        dump_state
        fail "the broker container stopped before it registered itself"
    fi
    sleep 3
done
if ! broker_ready; then
    dump_state
    fail "the broker did not register itself within 240s"
fi

if [ -n "${VERSION}" ]; then
    # the broker reports its version as V5_5_1
    expected="V${VERSION//./_}"
    cluster_out="$(admin clusterList -n "${NAMESRV}" 2>&1 || true)"
    if ! grep -qF "${expected}" <<<"${cluster_out}"; then
        echo "${cluster_out}"
        fail "the broker does not report the expected version ${expected}"
    fi
    log "the broker reports ${expected}"
fi

log "creating the topic ${TOPIC}"
topic_out="$(admin updateTopic -n "${NAMESRV}" -t "${TOPIC}" -c "${CLUSTER}" -r 8 2>&1 || true)"
if ! grep -qF "success" <<<"${topic_out}"; then
    # not fatal, the broker creates the topic on demand when it is written to
    echo "${topic_out}"
    log "updateTopic failed, falling back to the automatic topic creation"
fi

log "sending a message to ${TOPIC}"
send_out="$(admin sendMessage -n "${NAMESRV}" -t "${TOPIC}" -p "${BODY}" 2>&1 || true)"
if ! grep -qF "SEND_OK" <<<"${send_out}"; then
    echo "${send_out}"
    dump_state
    fail "sendMessage did not report SEND_OK"
fi
broker="$(awk '$3 == "SEND_OK" { print $1; exit }' <<<"${send_out}")"
queue="$(awk '$3 == "SEND_OK" { print $2; exit }' <<<"${send_out}")"
log "the message was accepted by ${broker} queue ${queue}"

log "consuming the message back"
consume_out="$(admin consumeMessage -n "${NAMESRV}" -t "${TOPIC}" -g "${GROUP}" \
    -b "${broker}" -i "${queue}" -o 0 -c 1 2>&1 || true)"
if ! grep -qF "${BODY}" <<<"${consume_out}"; then
    echo "${consume_out}"
    dump_state
    fail "the message body was not found in the consume output"
fi

log "the body came back: ${BODY}"
log "E2E PASSED"
