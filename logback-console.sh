#!/usr/bin/env bash
#
# Put the logs of RocketMQ on stdout.
#
# The logback configuration of every release defines a STDOUT appender, but
# no logger uses it: the loggers of RocketMQ have additivity="false" and hang
# on their own file appenders, so a container writes nothing but the line the
# startup class prints with System.out. This script attaches the STDOUT
# appender to every logger and to the root logger of a configuration.
#
# The appenders themselves are not touched, the file logs are still written.
#
#   usage: logback-console.sh <logback.xml> [output.xml]
#
# The result goes to stdout when no output file is given.
#
# The configuration of a release is found under $ROCKETMQ_HOME/conf, the name
# depends on the release:
#
#   4.x    logback_broker.xml   logback_namesrv.xml   logback_tools.xml
#   5.x    rmq.broker.logback.xml   rmq.namesrv.logback.xml   rmq.tools.logback.xml
#
set -Eeo pipefail

if [ $# -lt 1 ]; then
    echo "usage: ${0} <logback.xml> [output.xml]" >&2
    exit 2
fi

in="${1}"
out="${2:-/dev/stdout}"

if [ ! -f "${in}" ]; then
    echo "${0}: ${in} is not a file" >&2
    exit 2
fi

awk -v script="${0}" '
    { line[NR] = $0 }

    END {
        # the configuration of the client of the releases has no STDOUT
        # appender, it logs to the console with its own appender already
        has_stdout = 0
        for (i = 1; i <= NR; i++) {
            if (line[i] ~ /<appender name="STDOUT"/) { has_stdout = 1 }
        }
        if (!has_stdout) {
            print script ": " FILENAME " has no STDOUT appender, it is left alone" > "/dev/stderr"
            for (i = 1; i <= NR; i++) { print line[i] }
            exit 0
        }

        in_appender = 0
        in_logger = 0
        in_root = 0
        for (i = 1; i <= NR; i++) {
            l = line[i]

            # the definition of an appender: the appender-refs in there must
            # not be touched, an AsyncAppender takes one appender only
            if (l ~ /^[[:space:]]*<appender[ >]/) { in_appender = 1 }
            if (l ~ /^[[:space:]]*<\/appender>/)  { in_appender = 0 }

            # a logger and the root logger: their appender-refs get the console
            if (l ~ /^[[:space:]]*<logger[ >]/)  { in_logger = 1 }
            if (l ~ /^[[:space:]]*<\/logger>/)   { in_logger = 0 }
            if (l ~ /^[[:space:]]*<root[ >]/)    { in_root = 1 }
            if (l ~ /^[[:space:]]*<\/root>/)     { in_root = 0 }

            print l

            if (in_appender || !(in_logger || in_root)) { continue }
            if (l ~ /ref="STDOUT"/) { continue }
            if (l !~ /^[[:space:]]*<appender-ref/) { continue }
            # the console appender goes on its own line, with the indent of
            # the appender-ref it belongs to
            indent = l
            sub(/<appender-ref.*/, "", indent)
            print indent "<appender-ref ref=\"STDOUT\"/>"
        }
    }
' "${in}" > "${out}"
