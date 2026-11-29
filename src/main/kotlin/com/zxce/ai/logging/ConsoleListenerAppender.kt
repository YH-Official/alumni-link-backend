package com.zxce.ai.logging

import ch.qos.logback.core.OutputStreamAppender

/**
 * 日志回返
 *
 * @since 2023-12-25 11:42
 */
class ConsoleListenerAppender<E> : OutputStreamAppender<E>() {
    override fun start() {
        outputStream = CoreLogging.outputStream
        super.start()
    }
}