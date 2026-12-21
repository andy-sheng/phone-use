package cn.andysheng.phoneuse.remote

/** A Mac this client has paired with. */
data class RemoteHost(
    val hostID: String,
    val hostName: String,
    /** The Mac's marketing name or model identifier (see `RemoteMacKind`); null from older Macs. */
    val hostModel: String? = null,
    val port: Int,
    /** Addresses to try besides Bonjour, such as LAN and Tailscale addresses. */
    val addresses: List<String>,
    /**
     * The address the user typed to pair, tried along with the Mac's own. Without a port it
     * follows the Mac's current port; with one (a router forwarding another port) it keeps it.
     */
    val enteredAddress: RemoteAddress? = null,
    /** Epoch milliseconds. */
    val pairedAt: Long = System.currentTimeMillis(),
) {
    /** The Mac's product line, from its model or else its name. */
    val macKind: RemoteMacKind? get() = RemoteMacKind.of(hostModel, hostName)

    /**
     * This host with the details a Mac sent when a client connected. Values that are missing or
     * implausible keep what was saved.
     */
    fun updated(hostName: String, port: Int?, addresses: List<String>, model: String? = null): RemoteHost = copy(
        hostName = if (hostName.isNotEmpty()) hostName.take(100) else this.hostName,
        hostModel = RemoteMacKind.cleanModel(model) ?: hostModel,
        port = if (port != null && port in 1..65535) port else this.port,
        addresses = if (addresses.isNotEmpty() && addresses.size <= 16 && addresses.all(RemotePairing::isAddress)) addresses
                    else this.addresses,
    )
}

/**
 * A Mac's address as typed: `192.168.1.5:52345`, `mac.tailnet.ts.net:52345`,
 * `[fd7a:115c:a1e0::1]:52345`, or any of them without a port.
 */
data class RemoteAddress(val host: String, val port: Int?) {
    /** The address with this port, or the given one when it has none, as someone would type it. */
    fun formatted(defaultPort: Int? = null): String = format(host, port ?: defaultPort)

    override fun toString(): String = formatted()

    companion object {
        fun parse(input: String): RemoteAddress? {
            var text = input.trim()
            var portText: String? = null
            if (text.startsWith("[")) {
                val close = text.indexOf(']')
                if (close < 0) return null
                val rest = text.substring(close + 1)
                if (rest.isNotEmpty()) {
                    if (!rest.startsWith(":")) return null
                    portText = rest.substring(1)
                }
                text = text.substring(1, close)
                if (!text.contains(':')) return null
            } else if (text.count { it == ':' } == 1) {
                val colon = text.indexOf(':')
                portText = text.substring(colon + 1)
                text = text.substring(0, colon)
            }
            if (!RemotePairing.isAddress(text) || text.startsWith(".") || text.startsWith("-")) return null
            if (portText == null) return RemoteAddress(text, null)
            if (portText.isEmpty() || !portText.all { it in '0'..'9' } || portText.length > 5) return null
            val port = portText.toInt()
            return if (port in 1..65535) RemoteAddress(text, port) else null
        }

        fun format(host: String, port: Int?): String = when {
            port == null -> host
            host.contains(':') -> "[$host]:$port"
            else -> "$host:$port"
        }
    }
}

/** A Mac's product line, which the client shows as its icon. */
enum class RemoteMacKind {
    MAC_BOOK, IMAC, MAC_MINI, MAC_STUDIO, MAC_PRO;

    companion object {
        private val lines = listOf("macbook" to MAC_BOOK, "imac" to IMAC, "macmini" to MAC_MINI,
                                   "macstudio" to MAC_STUDIO, "macpro" to MAC_PRO)
        private val imacWord = Regex("(?<![a-z])imac")

        /**
         * The line a Mac's model names: its marketing name ("MacBook Pro (14-inch, 2023)") or its
         * model identifier ("MacBookAir10,1"). Identifiers of newer Macs ("Mac15,3") give null.
         */
        fun ofModel(model: String): RemoteMacKind? {
            val compact = compact(model)
            return lines.firstOrNull { compact.startsWith(it.first) }?.second
        }

        /** A guess from a computer name such as "Andy's MacBook Air" or "Andy的Mac mini". */
        fun ofComputerName(name: String): RemoteMacKind? {
            val compact = compact(name)
            return when {
                compact.contains("macbook") -> MAC_BOOK
                // "iMac" must start a word, so "Mimi Mac Pro" stays a Mac Pro; "iMac Pro" is an iMac.
                imacWord.containsMatchIn(name.lowercase()) -> IMAC
                compact.contains("macmini") -> MAC_MINI
                compact.contains("macstudio") -> MAC_STUDIO
                compact.contains("macpro") -> MAC_PRO
                else -> null
            }
        }

        /** The line the Mac's model names, otherwise a guess from its name. */
        fun of(model: String?, name: String): RemoteMacKind? = model?.let(::ofModel) ?: ofComputerName(name)

        /** A model as received from a Mac: trimmed and bounded, null when empty. */
        fun cleanModel(model: String?): String? = model?.trim()?.takeIf { it.isNotEmpty() }?.take(100)

        private fun compact(text: String): String = text.lowercase().filterNot { it.isWhitespace() }
    }
}

/** Columns and rows for showing several device pictures at once, every cell shaped like the pictures. */
data class RemoteGrid(val columns: Int, val rows: Int) {
    /** The largest cell `aspect` times as tall as wide whose grid fits a `width` × `height` area. */
    fun cell(width: Double, height: Double, spacing: Double = 0.0, aspect: Double): Pair<Double, Double> {
        val usable = usable(aspect)
        val across = (width - spacing * (columns - 1)) / columns
        val down = (height - spacing * (rows - 1)) / rows
        val cellWidth = maxOf(0.0, minOf(across, down / usable))
        return cellWidth to cellWidth * usable
    }

    companion object {
        /** The grid that shows `count` pictures at the largest size; of equally good grids, fewer columns win. */
        fun fitting(count: Int, aspect: Double, width: Double, height: Double, spacing: Double = 0.0): RemoteGrid {
            val n = maxOf(count, 1)
            var best = RemoteGrid(1, n)
            var bestWidth = -1.0
            for (columns in 1..n) {
                val grid = RemoteGrid(columns, (n + columns - 1) / columns)
                val cellWidth = grid.cell(width, height, spacing, aspect).first
                if (cellWidth > bestWidth + maxOf(kotlin.math.abs(bestWidth), 1.0) * 1e-9) {
                    best = grid
                    bestWidth = cellWidth
                }
            }
            return best
        }

        /**
         * How many of `count` pictures fit at once with cells at least `minimumWidth` wide; a page
         * shows that many. Always at least one.
         */
        fun pageCapacity(count: Int, aspect: Double, width: Double, height: Double, spacing: Double = 0.0,
                         minimumWidth: Double): Int {
            val n = maxOf(count, 1)
            fun fits(shown: Int): Boolean =
                fitting(shown, aspect, width, height, spacing).cell(width, height, spacing, aspect).first >= minimumWidth
            if (fits(n)) return n
            // Fewer pictures never make the largest cell smaller, so the count that fits is a bound.
            var low = 1
            var high = n - 1
            while (low < high) {
                val middle = (low + high + 1) / 2
                if (fits(middle)) low = middle else high = middle - 1
            }
            return low
        }

        private fun usable(aspect: Double): Double = if (aspect.isFinite() && aspect > 0) aspect else 1.0
    }
}
