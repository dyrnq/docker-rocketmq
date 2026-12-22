/*
 * Licensed to the Apache Software Foundation (ASF) under one or more
 * contributor license agreements.  See the NOTICE file distributed with
 * this work for additional information regarding copyright ownership.
 * The ASF licenses this file to You under the Apache License, Version 2.0
 * (the "License"); you may not use this file except in compliance with
 * the License.  You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

package org.apache.rocketmq.client.impl.producer;

import java.util.concurrent.ThreadFactory;

/**
 * The thread factory of the housekeeping service of the producer.
 *
 * The releases 4.9.1 and 4.9.2 of rocketmq start the thread of the service
 * without the daemon flag, so the jvm of a client never ends, because only
 * the producer that started the service shuts its executor down. The release
 * 4.9.3 fixed it, see apache/rocketmq#3923.
 *
 * This class replaces the anonymous class of the same name of the client jar,
 * so its name and its shape have to stay the same.
 */
class DefaultMQProducerImpl$1 implements ThreadFactory {

    // the field and the constructor of the class that is replaced
    final DefaultMQProducerImpl this$0;

    DefaultMQProducerImpl$1(DefaultMQProducerImpl outer) {
        this.this$0 = outer;
    }

    @Override
    public Thread newThread(Runnable r) {
        // the thread is a daemon, so the jvm of a client can end
        Thread thread = new Thread(r, "RequestHouseKeepingService");
        thread.setDaemon(true);
        return thread;
    }
}
