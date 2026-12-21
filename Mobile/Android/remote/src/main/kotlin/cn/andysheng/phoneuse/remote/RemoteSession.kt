package cn.andysheng.phoneuse.remote

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.channels.ReceiveChannel
import java.util.ArrayDeque
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledExecutorService
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.locks.ReentrantLock
import kotlin.concurrent.thread
import kotlin.concurrent.withLock

/** An authenticated connection to a Mac. */
class RemoteSession internal constructor(
    private val connection: RemoteMessageConnection,
    /**
     * The host as the Mac describes itself now. It differs from the saved host when the Mac was
     * renamed or its port or addresses changed; callers save it for the next connection.
     */
    val host: RemoteHost,
    /** `RemoteFeature` values the Mac takes; empty for Macs from before features were listed. */
    val features: Set<String>,
) {
    sealed class Event {
        class Message(val message: ServerMessage) : Event()
        class Video(val packet: RemoteVideoPacket) : Event()
        class Audio(val packet: RemoteAudioPacket) : Event()
        class Screenshot(val screenshot: RemoteScreenshot) : Event()
    }

    val hostName: String get() = host.hostName

    private val channel = Channel<Event>(Channel.UNLIMITED)

    /** Server messages until the connection ends; closes with the error when it fails. */
    val events: ReceiveChannel<Event> get() = channel

    /** Decoded video straight from the network reader, bypassing `events`. */
    @Volatile var videoHandler: ((RemoteVideoPacket) -> Unit)? = null

    /** Audio packets straight from the network reader, like `videoHandler`. */
    @Volatile var audioHandler: ((RemoteAudioPacket) -> Unit)? = null

    private val outbox = RemoteOutbox(connection)
    private val closed = AtomicBoolean(false)
    @Volatile private var failure: RemoteError? = null
    @Volatile private var lastReceived = System.nanoTime()
    private var heartbeat: ScheduledExecutorService? = null

    internal fun start() {
        thread(name = "phoneuse-remote-reader", isDaemon = true, priority = Thread.MAX_PRIORITY) { read() }
        // The Mac answers every ping, so a link that went quiet is gone: Wi-Fi dropped or the Mac
        // slept. Without this, a dead TCP connection would look connected for hours.
        heartbeat = Executors.newSingleThreadScheduledExecutor { Thread(it, "phoneuse-remote-heartbeat").apply { isDaemon = true } }
            .also { it.scheduleWithFixedDelay(::beat, HEARTBEAT_SECONDS, HEARTBEAT_SECONDS, TimeUnit.SECONDS) }
    }

    private fun beat() {
        val silent = (System.nanoTime() - lastReceived) / 1_000_000_000
        if (silent >= SILENCE_LIMIT_SECONDS) {
            failure = RemoteError.Closed()
            connection.close()
            return
        }
        post(ClientMessage.Ping(monotonicMicros()))
    }

    private fun read() {
        try {
            while (!closed.get()) {
                val message = connection.receive()
                lastReceived = System.nanoTime()
                when (message) {
                    is RemoteMessageConnection.Message.Json -> {
                        val decoded = ServerMessage.decode(message.data) ?: continue
                        channel.trySend(Event.Message(decoded))
                        if (decoded is ServerMessage.Error && decoded.fatal) throw RemoteError.Closed()
                    }
                    is RemoteMessageConnection.Message.Binary -> dispatch(message.data)
                }
            }
            channel.close()
        } catch (e: Throwable) {
            channel.close(if (closed.get()) null else failure ?: RemoteError.from(e))
        } finally {
            heartbeat?.shutdownNow()
            outbox.finish()
            connection.close()
        }
    }

    private fun dispatch(data: ByteArray) {
        when (data.firstOrNull()?.toInt()) {
            RemoteVideoPacket.KIND, RemoteVideoPacket.TAGGED_KIND -> {
                val packet = RemoteVideoPacket.decode(data)
                videoHandler?.invoke(packet) ?: channel.trySend(Event.Video(packet))
            }
            RemoteAudioPacket.KIND -> {
                val packet = RemoteAudioPacket.decode(data)
                audioHandler?.invoke(packet) ?: channel.trySend(Event.Audio(packet))
            }
            RemoteScreenshot.KIND -> channel.trySend(Event.Screenshot(RemoteScreenshot.decode(data)))
            else -> Unit
        }
    }

    /** Sends `message` after every message sent or posted before it. */
    suspend fun send(message: ClientMessage) = outbox.send(message.encode())

    /**
     * Queues `message` without waiting, keeping the order of posted messages, such as touches.
     * Consecutive pending touch-move updates coalesce so dragging never lags behind.
     */
    fun post(message: ClientMessage) {
        val coalesce = message is ClientMessage.Touch && message.phase == RemoteTouchPhase.MOVED
        outbox.post(message.encode(), if (coalesce) "touch.moved" else null)
    }

    fun close() {
        if (!closed.compareAndSet(false, true)) return
        videoHandler = null
        audioHandler = null
        heartbeat?.shutdownNow()
        outbox.finish()
        connection.close()
        channel.close()
    }

    companion object {
        private const val HEARTBEAT_SECONDS = 4L
        private const val SILENCE_LIMIT_SECONDS = 15L

        /** Microseconds on this device's monotonic clock, as `ping` carries them. */
        fun monotonicMicros(): Long = System.nanoTime() / 1000
    }
}

/**
 * Sends a connection's messages one at a time, in the order they were queued, on a thread of its
 * own. Separate threads writing directly may reach the network in any order, which would let a
 * touch's end overtake its start.
 */
internal class RemoteOutbox(private val connection: RemoteMessageConnection) {
    private class Item(val json: ByteArray, val coalesceKey: String?, val sent: CompletableDeferred<Unit>?)

    private val lock = ReentrantLock()
    private val available = lock.newCondition()
    private val queue = ArrayDeque<Item>()
    private var finished = false

    init {
        thread(name = "phoneuse-remote-writer", isDaemon = true, priority = Thread.MAX_PRIORITY) { run() }
    }

    /**
     * Queues a message without waiting for it. When `coalesceKey` is set and the last still-queued
     * message shares it, the newer message replaces it so high-rate updates never build a backlog.
     */
    fun post(json: ByteArray, coalesceKey: String? = null) {
        enqueue(Item(json, coalesceKey, null))
    }

    /** Queues a message and waits until the network has taken it, after everything queued before. */
    suspend fun send(json: ByteArray) {
        val sent = CompletableDeferred<Unit>()
        if (!enqueue(Item(json, null, sent))) throw RemoteError.Closed()
        sent.await()
    }

    /** Sends what is queued, then stops taking messages. */
    fun finish() = lock.withLock {
        finished = true
        available.signalAll()
    }

    private fun enqueue(item: Item): Boolean = lock.withLock {
        if (finished) return false
        val last = queue.peekLast()
        if (item.coalesceKey != null && last != null && last.coalesceKey == item.coalesceKey && last.sent == null) {
            queue.pollLast()
        }
        queue.addLast(item)
        available.signal()
        true
    }

    private fun run() {
        var failure: RemoteError? = null
        while (true) {
            val item = lock.withLock {
                while (queue.isEmpty() && !finished) available.await()
                queue.pollFirst()
            } ?: break
            if (failure != null) {
                item.sent?.completeExceptionally(failure)
                continue
            }
            try {
                connection.send(RemoteMessageConnection.Message.Json(item.json))
                item.sent?.complete(Unit)
            } catch (e: Throwable) {
                failure = RemoteError.from(e)
                item.sent?.completeExceptionally(failure)
            }
        }
    }
}
