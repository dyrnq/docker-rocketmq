# docker-rocketmq

Apache RocketMQ docker images.

Images: <https://hub.docker.com/r/dyrnq/rocketmq>

```bash
docker pull dyrnq/rocketmq:5.5.1            # jdk 8
docker pull dyrnq/rocketmq:5.5.1-jdk21      # jdk 21
docker pull dyrnq/rocketmq:5.5.1-jdk25      # jdk 25
```

## Contents

- [Features](#features)
- [Image tags](#image-tags)
- [Quick start](#quick-start)
- [Runtime environment variables](#runtime-environment-variables)
  - [`JAVA_TOOL_OPTIONS` breaks the broker of a jdk 8 image](#java_tool_options-breaks-the-broker-of-a-jdk-8-image)
- [Logs](#logs)
- [Three things to know](#three-things-to-know)
  - [1. The broker of the releases before 5.3.2 does not start on jdk 15+ by default](#1-the-broker-of-the-releases-before-532-does-not-start-on-jdk-15-by-default)
  - [2. The gc log goes to /dev/shm, which is 64MB in a container by default](#2-the-gc-log-goes-to-devshm-which-is-64mb-in-a-container-by-default)
  - [3. The image sets no default heap size](#3-the-image-sets-no-default-heap-size)
- [Choosing a version and a jdk](#choosing-a-version-and-a-jdk)
- [Build and release](#build-and-release)
- [End to end test](#end-to-end-test)
- [Known issues](#known-issues)
- [References](#references)

## Features

* the `TZ` environment variable is honoured, `Asia/Shanghai` by default
* the java process is pid 1 of the container (started with `exec`, so `SIGINT` reaches the jvm directly)
* `gosu` is used to step down from root
* default user `rocketmq`, uid and gid are both 3000
* `ROCKETMQ_HOME=/opt/rocketmq`
* works on jdk 8, 21 and 25: the changes the old releases need on jdk 9+ are applied while the image is built
* the client of 4.9.1 and 4.9.2 never ending (upstream bug apache/rocketmq#3923) is fixed in the image
* the logs can be put on stdout by mounting a configuration, see [logs](#logs)

## Image tags

Every RocketMQ release is built on four base images, the suffix of the tag tells them apart:

| Tag | Base image | Notes |
| --- | --- | --- |
| `:<version>` | `dyrnq/openjdk8:jdk8u512-b09-debian` | **the bare version tag is the jdk 8 build on debian** |
| `:latest` | the same | points to the version in the `latest` file (5.5.1 at the moment) |
| `:<version>-jdk8` | the same | the same image as `:<version>` |
| `:<version>-jdk8-noble` | `eclipse-temurin:8u512-b09-jdk-noble` | jdk 8 on ubuntu noble |
| `:<version>-jdk21` | `eclipse-temurin:21.0.13_9-jdk-noble` | jdk 21 |
| `:<version>-jdk21-noble` | the same | the same image as `:<version>-jdk21` |
| `:<version>-jdk25` | `eclipse-temurin:25.0.5_8-jdk-noble` | jdk 25 |
| `:<version>-jdk25-noble` | the same | the same image as `:<version>-jdk25` |

Size (amd64, compressed layers, measured):

| Tag | Size |
| --- | --- |
| `5.5.1` | 559 MB |
| `5.5.1-jdk8-noble` | 484 MB |
| `5.5.1-jdk21` | 589 MB |
| `5.5.1-jdk25` | 524 MB |

The jdk makes almost no difference in size, the RocketMQ distribution (~100MB) is the bigger part.

The published images hold `linux/amd64` and `linux/arm64`; only amd64 has been tested by the CI.

## Quick start

```bash
docker network create rmq

# name server
docker run -d --name rmqnamesrv --network rmq dyrnq/rocketmq:5.5.1 mqnamesrv

# broker
docker run -d --name rmqbroker --network rmq \
  -e JAVA_OPT_EXT="-Xms4g -Xmx4g" \
  dyrnq/rocketmq:5.5.1 mqbroker -n rmqnamesrv:9876

# a client, in the same network
docker run --rm --network rmq dyrnq/rocketmq:5.5.1 \
  mqadmin clusterList -n rmqnamesrv:9876
```

To pass a full broker configuration, write it into `broker.conf` and name the file with `-c` — **the broker only reads its configuration file when it is given one**:

```bash
docker run -d --name rmqbroker --network rmq \
  -e JAVA_OPT_EXT="-Xms4g -Xmx4g" \
  dyrnq/rocketmq:5.5.1 \
  sh -c 'printf "namesrvAddr=%s\n" "rmqnamesrv:9876" >> $ROCKETMQ_HOME/conf/broker.conf && exec mqbroker -c $ROCKETMQ_HOME/conf/broker.conf'
```

> RocketMQ does not read an environment variable like `NAMESRV_ADDR`, it is only a variable the examples above use to build the command. What reaches the broker is the `-n` argument or the `namesrvAddr` of `broker.conf`.

## Runtime environment variables

| Variable | Default | What it does |
| --- | --- | --- |
| `TZ` | `Asia/Shanghai` | the time zone |
| `JAVA_OPT_EXT` | empty | appended to the jvm options of the broker and the name server, **the heap size and the jvm flags go here** |
| `JAVA_TOOL_OPTIONS` | empty | read by the jvm itself, **the clients get it**, the broker and the name server get it too |

The difference matters: `runbroker.sh` and `runserver.sh` honour `JAVA_OPT_EXT`, but `tools.sh` (the `mqadmin` clients) does not, so the clients need `JAVA_TOOL_OPTIONS` to receive jvm options.

### `JAVA_TOOL_OPTIONS` breaks the broker of a jdk 8 image

Two facts, both easy to check:

* the jvm reads `JAVA_TOOL_OPTIONS` itself and says so **before** the version line:
  ```
  $ JAVA_TOOL_OPTIONS=-Xmx512m java -version
  Picked up JAVA_TOOL_OPTIONS: -Xmx512m
  openjdk version "1.8.0_442"
  ```
* the `runbroker.sh` of the releases from 4.9.3 on reads the jdk version from the **first line** of `java -version` — it gets the warning instead of a number, the comparison fails and the script takes its jdk 9 branch, which passes `-Xlog:gc*:file=...` to a jvm that has never heard of it:
  ```
  Unrecognized option: -Xlog:gc*:file=/dev/shm/rmq_srv_gc_%p_%t.log:time,tags:filecount=5,filesize=30M
  Error: Could not create the Java Virtual Machine.
  ```

The broker does not start. The name server does — its `runserver.sh` reads the version out of the whole output and is not affected.

**Put the jvm flags of the broker into `JAVA_OPT_EXT`, not into `JAVA_TOOL_OPTIONS`.** `JAVA_OPT_EXT` ends up on the command line, and that is where the jdk 8 launcher honours `-XX:+IgnoreUnrecognizedVMOptions` — the copy in `JAVA_TOOL_OPTIONS` is ignored by it. The version detection does not read the command line either, so `JAVA_OPT_EXT` cannot break it.

`JAVA_TOOL_OPTIONS` is for the clients: `tools.sh` does not read `JAVA_OPT_EXT`, so the `mqadmin` needs `JAVA_TOOL_OPTIONS` to get any jvm option at all.

The same warning is printed for `_JAVA_OPTIONS`, so a variable of that name in the environment breaks the broker of a jdk 8 image in the same way; `JDK_JAVA_OPTIONS` is unknown to jdk 8 and cannot do this.

## Logs

**The logs of RocketMQ do not go to stdout.** The logback configuration of every release defines a `STDOUT` appender, but no logger uses it: the loggers of RocketMQ have `additivity="false"` and hang on their own file appenders, so a container says nothing but the line the startup class prints with `System.out`.

```
$ docker logs rmqnamesrv
The Name Server boot success. serializeType=JSON, address 0.0.0.0:9876
```

The logs are in the files of the container:

```bash
docker exec rmqbroker tail -f /home/rocketmq/logs/rocketmqlogs/broker.log
```

Mounting a configuration that uses the `STDOUT` appender puts the logs on stdout as well, **the file logs stay where they are**. `logback-console.sh` of this repository does that to a configuration of a release:

```bash
# take the configuration out of the image and put the console on it
docker run --rm --entrypoint sh dyrnq/rocketmq:5.5.1 \
    -c 'cat $ROCKETMQ_HOME/conf/rmq.namesrv.logback.xml' > namesrv.xml
./logback-console.sh namesrv.xml > namesrv-console.xml

# and mount it over the one of the container
docker run -d --name rmqnamesrv --network rmq \
    -v $PWD/namesrv-console.xml:/opt/rocketmq/conf/rmq.namesrv.logback.xml:ro \
    dyrnq/rocketmq:5.5.1 mqnamesrv

$ docker logs rmqnamesrv
2026-12-23 10:17:08 INFO main - rocketmqHome=/opt/rocketmq
2026-12-23 10:17:08 INFO main - kvConfigPath=/home/rocketmq/namesrv/kvConfig.json
...
```

The name of the configuration depends on the release:

| Release | Name server | Broker |
| --- | --- | --- |
| 4.x and 5.0.0 | `conf/logback_namesrv.xml` | `conf/logback_broker.xml` |
| 5.1.0 and later | `conf/rmq.namesrv.logback.xml` | `conf/rmq.broker.logback.xml` |

Two things about it:

* **the console appender goes on the loggers, not only on the root logger.** Every logger of RocketMQ has `additivity="false"`, so a console appender that only the root logger uses never sees a line.
* **the appenders are not touched.** An `AsyncAppender` takes one appender only, a second one is ignored with a warning, and that warning makes logback print its whole configuration status to stdout. The console appender is therefore attached to the loggers, where more than one is allowed.

The clients (`mqadmin`) are a special case: the configuration of the 5.x releases has no `STDOUT` appender, it logs to the console with `CustomConsoleAppender` already, so `logback-console.sh` leaves it alone.

The time zone of the log lines is not the time zone of the container: the pattern of the file logs is written as `GMT+8` and the one of the console of the releases from 5.0.0 on as well, so they always show the time of China. The console of the 4.x releases follows the `TZ` of the container, but its colons are escaped (`02\:37\:02`).

## Three things to know

### 1. The broker of the releases before 5.3.2 does not start on jdk 15+ by default

Every release passes `-XX:-UseBiasedLocking` in `runbroker.sh` (deprecated in jdk 15, removed in 18). The jvm does not ignore an unknown `-XX` option, it refuses to start:

```
Unrecognized VM option 'UseBiasedLocking'
Error: Could not create the Java Virtual Machine.
```

Upstream ships `-XX:+IgnoreUnrecognizedVMOptions` with the releases from **5.3.2** on, the older ones do not have it and this image does not add it (changing the behaviour of a release is not its business). So:

| RocketMQ release | does `mqbroker` start on jdk 21 / 25 without help | `mqnamesrv` |
| --- | --- | --- |
| 4.8.0, 4.9.0 | no, it needs `-XX:+IgnoreUnrecognizedVMOptions` | yes |
| 4.9.1 - 5.3.1 | no, it needs `-XX:+IgnoreUnrecognizedVMOptions` | yes |
| 5.3.2 - 5.5.1 | yes, the release ships the option itself | yes |

When you run a 4.x or a 5.0 - 5.3.1 release on a jdk 21 / 25 image, **pass the option yourself** — into `JAVA_OPT_EXT`, which ends up on the command line of the jvm:

```bash
docker run -d --name rmqbroker --network rmq \
  -e JAVA_OPT_EXT="-Xms4g -Xmx4g -XX:+IgnoreUnrecognizedVMOptions" \
  dyrnq/rocketmq:4.9.8-jdk21 mqbroker -n rmqnamesrv:9876
```

(The jdk 8 images have no problem here, `-XX:-UseBiasedLocking` is a known option on jdk 8.)

`JAVA_TOOL_OPTIONS` would give the jvm the same flag, but on a jdk 8 image it breaks the version detection of the broker — see [`JAVA_TOOL_OPTIONS` breaks the broker of a jdk 8 image](#java_tool_options-breaks-the-broker-of-a-jdk-8-image).

The broker scripts of 4.8.0 and 4.9.0 also lack the jdk dependent branch for the gc log options. With the option above `-Xloggc:` degrades to `-Xlog:gc:` and `-XX:+PrintGCDetails` and friends are ignored, so **the gc log is less detailed than it is from 4.9.3 on**. Use 4.9.3 or later, or add `-Xlog:gc*:file=...` to `JAVA_OPT_EXT` yourself.

### 2. The gc log goes to /dev/shm, which is 64MB in a container by default

The `choose_gc_log_directory()` of the release scripts writes the gc log to `/dev/shm` as soon as that directory exists (it always does in a container), while the log rotation is configured for 5 files of 30MB, and **the `/dev/shm` of a container is 64MB by default**:

```
$ docker run --rm eclipse-temurin:21-jre-noble df -h /dev/shm
shm              64M     0   64M   0% /dev/shm
```

Once it is full the jvm complains about the log file rotation and drops the gc log — **the process keeps running, but the gc log is gone**, which is not what you want while you are debugging.

Give the container a bigger shared memory:

```bash
docker run --rm --shm-size=1g ...
```

In docker compose that is `shm_size: "1gb"`.

### 3. The image sets no default heap size

The release scripts hardcode `-server -Xms8g -Xmx8g` (broker) and `-server -Xms4g -Xmx4g` (name server), the image removes those lines while it is built — a fixed heap of 8GB does not start on a small machine and is too conservative on a big one.

So **the image sets no default heap**, without `JAVA_OPT_EXT` the jvm works the size out itself — jdk 10 and later look at the memory limit of the container and take a quarter of it, jdk 8 takes a quarter of the memory of the machine:

```
# jdk 21, a host with 128GB of memory and no limit on the container
MaxHeapSize = 32178700288   # 30 GB !
# jdk 21, docker run -m 512m
MaxHeapSize = 134217728     # 128 MB
```

On a big machine without a limit the broker believes it may take 30GB, and it either gets killed by the oom killer or eats the memory of the host. **Always set the heap in production**:

```bash
-e JAVA_OPT_EXT="-Xms4g -Xmx4g"
```

`-XX:MaxRAMPercentage=50` and the like work as well, but writing the size down is more predictable.

## Choosing a version and a jdk

The code of a RocketMQ release is the same no matter which jdk it runs on, the difference is the jvm. **A newer jdk is usually the better one**, for these reasons:

* **the same gc, a better implementation**. The `choose_gc_options()` of RocketMQ 4.9.3 and later and of all the 5.x releases picks **G1 on every jdk 8 and later** (cms is only kept for jdk older than 8), 4.8.0 and 4.9.0 hardcode `UseG1GC` as well. But **G1 is an experimental feature on jdk 8** (it became production ready with jdk 9), so the jdk 21 and 25 images run the mature implementation: better pause prediction, steadier with big heaps, the same options perform better. jdk 21 also has the generational zgc to choose from.
* **a stronger jit**: the escape analysis and the inlining of C2 are clearly better on 21 and 25 than on 8, and the commitlog path of RocketMQ is cpu bound.
* **it knows the container better**: jdk 10 and later are container aware by default and jdk 21 supports cgroup v2 properly, so the heap and the number of cpus are right in kubernetes (jdk 8 gets them wrong often).
* **it is still maintained**: jdk 21 is an lts until 2029 and jdk 25 is an lts until 2033, the public updates of oracle jdk 8 ended in 2022.

The price:

* the old releases need patches on jdk 9 and later (this image already takes care of `java.ext.dirs`, of the class path and of the reflection of netty; `-XX:-UseBiasedLocking` is **not** taken care of, see [thing 1](#1-the-broker-of-the-releases-before-532-does-not-start-on-jdk-15-by-default)). Those patches make the release run, they do not make it run well — **use a 5.x release for a new deployment**.
* the netty 4.0.x of 4.8.0 prints `A terminally deprecated method in sun.misc.Unsafe has been called` on jdk 23 and later (jdk 21 does not), it is a warning only.
* the images are all about the same size (see the table above), the jdk does not cost you anything in storage.

Recommendations:

| Case | Advice |
| --- | --- |
| a new deployment | `5.5.1-jdk21` or `5.5.1-jdk25` |
| an old release and no fuss | `4.9.8` (the jdk 8 line, no extra environment variable needed) |
| a 4.x release on a new jdk | `4.9.8-jdk21`, **with `JAVA_OPT_EXT=-XX:+IgnoreUnrecognizedVMOptions`** |

## Build and release

The build script is `buildx.sh`:

```bash
# build locally and load it into docker (a single architecture)
./buildx.sh --load --repo e2e --base eclipse-temurin:21.0.13_9-jdk-noble \
    --version 5.5.1 --platforms linux/amd64 --tag rocketmq-e2e:5.5.1

# push to docker hub (amd64 and arm64)
./buildx.sh --push true --repo dyrnq --base eclipse-temurin:21.0.13_9-jdk-noble --version 5.5.1
```

`--base` picks the base image and with it the tags (see [image tags](#image-tags)). The content of the `latest` file decides which version gets the `:latest` tag.

The two workflows have different jobs:

| Workflow | Trigger | What it does |
| --- | --- | --- |
| `.github/workflows/ci.yml` | `push` and manual | 25 releases times 4 base images, 100 jobs, **it builds and pushes nothing**, every job runs the e2e test |
| `.github/workflows/docker.yml` | **manual only** | builds and pushes to docker hub |

`docker.yml` deliberately has no `push` trigger: a release costs money and takes a tag, it only happens when somebody asks for it.

## End to end test

`e2e.sh` starts one name server and one broker, sends a message with the `mqadmin` client of the image under test and reads it back:

```bash
./e2e.sh rocketmq-e2e:5.5.1 5.5.1
```

It checks that the name server answers, that the broker registered itself, that the broker reports the expected version, that the message was accepted (`SEND_OK`), that the message comes back unchanged, and that **every client container ends on its own** (the client of 4.9.1 and 4.9.2 that never ended was caught by exactly that assertion).

It checks one more thing at the end: a name server that runs with a mounted logback configuration writes its logs to stdout **and** still writes the file logs (see [logs](#logs)).

## Known issues

* **the client of 4.9.1 and 4.9.2 never ends**, upstream bug apache/rocketmq#3923, fixed in 4.9.3. The images of those two releases replace `DefaultMQProducerImpl$1` (the thread factory of the housekeeping service) inside the client jar with one that marks the thread as a daemon, so `mqadmin` ends after it printed its result. **Use 4.9.3 or later if you can.**
* **the gc log of 4.8.0 and 4.9.0 on jdk 21 and later is less detailed than the one of 4.9.3 and later** (see [thing 1](#1-the-broker-of-the-releases-before-532-does-not-start-on-jdk-15-by-default)).
* **`/dev/shm` runs out of space** (see [thing 2](#2-the-gc-log-goes-to-devshm-which-is-64mb-in-a-container-by-default)).
* **`docker logs` is empty**, the logs of the broker and the name server are in the files of the container, see [logs](#logs).

## References

* <https://github.com/apache/rocketmq>
* <https://github.com/apache/rocketmq-docker>
* <https://github.com/dyrnq/docker-rocketmq-example>
