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
CONSOLE_C="rmq-e2e-console-${ID}"
NAMESRV="${NAMESRV_C}:9876"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORK="$(mktemp -d)"
BROKER_NAME="broker-a"
CLUSTER="DefaultCluster"
TOPIC="RMQ_E2E_TOPIC_${ID}"
GROUP="RMQ_E2E_GROUP_${ID}"
BODY="rocketmq-e2e-${ID}"
CLIENT_OUT=""

# the distributed images ask for a 4G heap, the runner does not need that
JAVA_OPTS="-Xms512m -Xmx512m -Xmn128m -XX:MaxDirectMemorySize=1g -XX:+IgnoreUnrecognizedVMOptions"
# the jvm options of java 8 are unknown to java 9 and later, so the jvm is
# asked to ignore the ones it does not know; the tool options are read before
# the ones of the command line, so they also reach the client, which does not
# read JAVA_OPT_EXT
TOOL_OPTS="-XX:+IgnoreUnrecognizedVMOptions"

log() { echo "[e2e] $*"; }
fail() { echo "[e2e] FAIL: $*" >&2; exit 1; }

cleanup() {
    rc=$?
    docker rm -f "${BROKER_C}" "${NAMESRV_C}" "${CONSOLE_C}" >/dev/null 2>&1 || true
    docker ps -aq --filter "label=e2e=${ID}" | xargs -r docker rm -f >/dev/null 2>&1 || true
    docker network rm "${NET}" >/dev/null 2>&1 || true
    rm -rf "${WORK}"
    exit "${rc}"
}
trap cleanup EXIT

# the last words of a container, so that the start up can be watched
show_log() {
    local name="$1" lines="${2:-30}"
    echo "[e2e] ----- the log of ${name} -----"
    docker logs --tail "${lines}" "${name}" 2>&1 || true
}

# the threads of a container that does not end on its own, so that a stuck
# client says where it is stuck
dump_stack() {
    local name="$1" pid
    # the client is started by a shell script, so the jvm has to be looked for
    # and not the shell that runs it
    pid="$(docker exec "${name}" sh -c 'for f in /proc/[0-9]*/cmdline; do c=$(tr "\0" " " < "$f" 2>/dev/null); case "$c" in *java*rocketmq.tools.command*) echo "${f#/proc/}" | cut -d/ -f1; break;; esac; done' 2>/dev/null | head -1 || true)"
    echo "[e2e] ----- the threads of ${name} -----" >&2
    if [ -n "${pid}" ]; then
        docker exec "${name}" jstack "${pid}" 2>&1 | tr -d '\0' >&2 || true
    else
        echo "[e2e] ----- no client process found in ${name} -----" >&2
    fi
    echo "[e2e] ----- the processes of ${name} -----" >&2
    docker exec "${name}" ps aux >&2 2>&1 || true
    echo "[e2e] ----- the log of the client of ${name} -----" >&2
    docker exec "${name}" sh -c 'tail -n 30 /home/rocketmq/logs/rocketmqlogs/*.log 2>/dev/null' >&2 2>&1 || true
}

# run the mqadmin client from the image under test
# the client runs detached and is waited for, because a client that hangs
# would keep the pipe of a command substitution open and the wait would never
# end
admin() {
    local out name cid rc
    out="$(mktemp)"
    name="rmq-e2e-admin-${ID}-${RANDOM}"
    cid="$(docker run -d --name "${name}" --label "e2e=${ID}" --network "${NET}" \
        -e JAVA_TOOL_OPTIONS="${TOOL_OPTS}" "${IMAGE}" mqadmin "$@")"
    # the client gets a minute to end on its own, and it is looked at and
    # stopped when it does not
    rc=0
    timeout 60 docker wait "${cid}" > /dev/null 2>&1 || rc=$?
    if [ "${rc}" -eq 124 ]; then
        echo "[e2e] the client did not end within 60s" >&2
        dump_stack "${name}"
        docker kill "${name}" > /dev/null 2>&1 || true
        sleep 3
    fi
    docker logs "${name}" > "${out}" 2>&1 || true
    docker rm -f "${name}" > /dev/null 2>&1 || true
    # the output of a client that was stopped can hold a null byte
    tr -d '\0' < "${out}"
    rm -f "${out}"
}

# everything the containers said, so that a failure explains itself
dump_state() {
    echo "[e2e] ----- name server state -----" >&2
    docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}' "${NAMESRV_C}" >&2 2>&1 || true
    echo "[e2e] ----- name server logs -----" >&2
    docker logs --tail 40 "${NAMESRV_C}" >&2 2>&1 || true
    echo "[e2e] ----- client output -----" >&2
    echo "${CLIENT_OUT}" >&2
    echo "[e2e] ----- broker state -----" >&2
    docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}' "${BROKER_C}" >&2 2>&1 || true
    echo "[e2e] ----- broker logs -----" >&2
    docker logs --tail 80 "${BROKER_C}" >&2 2>&1 || true
    echo "[e2e] ----- broker.conf -----" >&2
    docker exec "${BROKER_C}" tail -5 /opt/rocketmq/conf/broker.conf >&2 2>&1 || true
}

# the state of the name server that runs with the console configuration
dump_console() {
    echo "[e2e] ----- name server with the console configuration -----" >&2
    docker inspect -f 'status={{.State.Status}} exit={{.State.ExitCode}} error={{.State.Error}}' "${CONSOLE_C}" >&2 2>&1 || true
    docker logs --tail 20 "${CONSOLE_C}" >&2 2>&1 || true
}

# the container died before it became ready
container_gone() {
    [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null || echo false)" != "true" ]
}

# the name server answers as soon as it prints the cluster list header
namesrv_ready() {
    CLIENT_OUT="$(admin clusterList -n "${NAMESRV}" || true)"
    grep -qF "#Cluster Name" <<<"${CLIENT_OUT}"
}

# the broker shows up in the cluster list once it registered itself
broker_ready() {
    local out
    out="$(admin clusterList -n "${NAMESRV}" || true)"
    grep -qF "${BROKER_NAME}" <<<"${out}"
}

log "network ${NET}"
docker network create "${NET}" >/dev/null

log "starting the name server"
docker run -d --name "${NAMESRV_C}" --network "${NET}" \
    -e JAVA_OPT_EXT="${JAVA_OPTS}" \
    -e JAVA_TOOL_OPTIONS="${TOOL_OPTS}" \
    "${IMAGE}" mqnamesrv >/dev/null

# a name server that dies is not a name server that is slow to start
deadline=$(( SECONDS + 180 ))
started=0
while [ "${SECONDS}" -lt "${deadline}" ]; do
    if namesrv_ready; then
        started=1
        break
    fi
    if container_gone "${NAMESRV_C}"; then
        dump_state
        fail "the name server container stopped before it answered"
    fi
    sleep 3
done
if [ "${started}" -ne 1 ]; then
    dump_state
    fail "the name server did not answer within 180s"
fi
log "name server is ready"
show_log "${NAMESRV_C}" 20


log "starting the broker"
# the broker only reads a configuration file when it is told to, so the name
# server address has to be written into that file and passed with -c
docker run -d --name "${BROKER_C}" --network "${NET}" \
    -e NAMESRV_ADDR="${NAMESRV}" \
    -e JAVA_OPT_EXT="${JAVA_OPTS}" \
    -e JAVA_TOOL_OPTIONS="${TOOL_OPTS}" \
    "${IMAGE}" \
    sh -c 'printf "namesrvAddr=%s\n" "${NAMESRV_ADDR}" >> "${ROCKETMQ_HOME}/conf/broker.conf" && exec mqbroker -c "${ROCKETMQ_HOME}/conf/broker.conf"' >/dev/null

# a broker that dies is not a broker that is slow to start
deadline=$(( SECONDS + 240 ))
registered=0
while [ "${SECONDS}" -lt "${deadline}" ]; do
    if broker_ready; then
        registered=1
        break
    fi
    if container_gone "${BROKER_C}"; then
        dump_state
        fail "the broker container stopped before it registered itself"
    fi
    sleep 3
done
if [ "${registered}" -ne 1 ]; then
    dump_state
    fail "the broker did not register itself within 240s"
fi
log "broker is ready"
show_log "${BROKER_C}" 30

if [ -n "${VERSION}" ]; then
    # the broker reports its version as V5_5_1
    expected="V${VERSION//./_}"
    cluster_out="$(admin clusterList -n "${NAMESRV}" || true)"
    if ! grep -qF "${expected}" <<<"${cluster_out}"; then
        echo "${cluster_out}"
        fail "the broker does not report the expected version ${expected}"
    fi
    log "the broker reports ${expected}"
fi

log "creating the topic ${TOPIC}"
topic_out="$(admin updateTopic -n "${NAMESRV}" -t "${TOPIC}" -c "${CLUSTER}" -r 8 || true)"
if ! grep -qF "success" <<<"${topic_out}"; then
    # not fatal, the broker creates the topic on demand when it is written to
    echo "${topic_out}"
    log "updateTopic failed, falling back to the automatic topic creation"
fi

log "sending a message to ${TOPIC}"
send_out="$(admin sendMessage -n "${NAMESRV}" -t "${TOPIC}" -p "${BODY}" || true)"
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
    -b "${broker}" -i "${queue}" -o 0 -c 1 || true)"
if ! grep -qF "${BODY}" <<<"${consume_out}"; then
    echo "${consume_out}"
    dump_state
    fail "the message body was not found in the consume output"
fi

log "the body came back: ${BODY}"

# The logs of RocketMQ do not go to stdout: the logback configuration of the
# releases defines a STDOUT appender that no logger uses. Mounting a
# configuration that uses it puts the logs on stdout, and the file logs are
# still written. This is checked here, because it is the way to see what a
# container is doing without going into it.
log "checking that the logs can be put on stdout"

# the name of the configuration depends on the release, so the image is asked
info="$(docker run --rm --entrypoint sh "${IMAGE}" -c \
    'echo "${ROCKETMQ_HOME}"; ls "${ROCKETMQ_HOME}/conf/"' 2>/dev/null || true)"
rocketmq_home="$(head -1 <<<"${info}")"
conf_name="$(tail -n +2 <<<"${info}" | tr -s '[:space:]' '\n' \
    | grep -i logback | grep -i namesrv | head -1 || true)"
if [ -z "${rocketmq_home}" ] || [ -z "${conf_name}" ]; then
    dump_state
    fail "the image has no logback configuration for the name server"
fi
log "the logback configuration of the name server is ${conf_name}"

docker run --rm --entrypoint sh "${IMAGE}" -c \
    "cat \"${rocketmq_home}/conf/${conf_name}\"" > "${WORK}/${conf_name}"
if [ ! -s "${WORK}/${conf_name}" ]; then
    fail "the logback configuration of the image is empty"
fi
"${SCRIPT_DIR}/logback-console.sh" "${WORK}/${conf_name}" "${WORK}/${conf_name}.console"

docker run -d --name "${CONSOLE_C}" --label "e2e=${ID}" --network "${NET}" \
    -e JAVA_OPT_EXT="${JAVA_OPTS}" \
    -e JAVA_TOOL_OPTIONS="${TOOL_OPTS}" \
    -v "${WORK}/${conf_name}.console:${rocketmq_home}/conf/${conf_name}:ro" \
    "${IMAGE}" mqnamesrv >/dev/null

# the name server writes its configuration when it starts, so the logs are on
# stdout a moment later
deadline=$(( SECONDS + 120 ))
on_stdout=0
while [ "${SECONDS}" -lt "${deadline}" ]; do
    if docker logs "${CONSOLE_C}" 2>&1 | grep -qE '^[0-9]{4}-[0-9]{2}-[0-9]{2} '; then
        on_stdout=1
        break
    fi
    if container_gone "${CONSOLE_C}"; then
        dump_state
        dump_console
        fail "the name server with the console configuration stopped before it logged"
    fi
    sleep 3
done
if [ "${on_stdout}" -ne 1 ]; then
    dump_console
    fail "the logs did not reach stdout"
fi
log "the logs are on stdout"
show_log "${CONSOLE_C}" 5

# the file logs are not lost by that
file_log=""
for path in /home/rocketmq/logs/rocketmqlogs/namesrv.log /root/logs/rocketmqlogs/namesrv.log; do
    if docker exec "${CONSOLE_C}" test -s "${path}" 2>/dev/null; then
        file_log="${path}"
        break
    fi
done
if [ -z "${file_log}" ]; then
    fail "the file log of the name server is missing"
fi
log "the file logs are still written: ${file_log}"

log "E2E PASSED"
