package ai.keex.flashlights_client

/** Monotonic clock bounds shared with the iOS/Mac wire contract. No wall clock. */
internal data class LiveTapClock(val receiverMinusHost: Double, val uncertainty: Double, val measuredAt: Double) {
    fun hostBounds(now: Double): ClosedFloatingPointRange<Double> {
        require(listOf(receiverMinusHost, uncertainty, measuredAt, now).all { it.isFinite() })
        require(measuredAt >= 0 && now >= measuredAt && now - measuredAt <= 5.0)
        require(uncertainty in 0.0..0.020)
        val center = now - receiverMinusHost
        require(center - uncertainty >= 0)
        return (center - uncertainty)..(center + uncertainty)
    }
    companion object {
        fun measure(sent: Double, hostReceived: Double, hostSent: Double, received: Double): LiveTapClock {
            require(listOf(sent, hostReceived, hostSent, received).all { it.isFinite() && it >= 0 })
            require(received >= sent && received - sent <= .250 && hostSent >= hostReceived)
            val low = sent - hostReceived
            val high = received - hostSent
            require(high >= low)
            val uncertainty = (high - low) / 2 + .0001
            require(uncertainty <= .020)
            return LiveTapClock((low + high) / 2, uncertainty, received)
        }
    }
}

/** Source-position lookup, not a wall-clock/tap-count animation. Hardware callers
 * must supply a fresh native presented-audio position and blackout on its loss. */
internal class LiveTapLightPlan(frames: List<Pair<Double, Double>>, private val sourceEnd: Double) {
    private val frames = frames.toList()
    init {
        require(sourceEnd.isFinite() && sourceEnd > 0 && frames.isNotEmpty())
        frames.forEachIndexed { index, frame ->
            require(frame.first.isFinite() && frame.first in 0.0..sourceEnd)
            require(frame.second.isFinite() && frame.second in 0.0..1.0)
            require(index == 0 || frame.first > frames[index - 1].first)
        }
    }
    fun levelAt(source: Double): Double {
        if (!source.isFinite() || source < frames.first().first || source >= sourceEnd) return 0.0
        var low = 0
        var high = frames.size
        while (low < high) {
            val mid = (low + high) ushr 1
            if (frames[mid].first <= source) low = mid + 1 else high = mid
        }
        return frames[low - 1].second
    }
}

/** A native sample is evidence only for the current output generation. A stopped,
 * stale, future, or uncertain sample must never hold a previous bright level. */
internal data class LiveTapPresentedSample(
    val generation: Long,
    val sourceSeconds: Double,
    val sampledAt: Double,
    val uncertainty: Double,
    val playing: Boolean,
) {
    fun lightLevel(plan: LiveTapLightPlan, currentGeneration: Long, now: Double): Double {
        if (!playing || generation != currentGeneration ||
            !now.isFinite() || !sampledAt.isFinite() || sampledAt < 0 ||
            now < sampledAt || now - sampledAt > .050 ||
            !uncertainty.isFinite() || uncertainty !in 0.0..0.020) return 0.0
        return plan.levelAt(sourceSeconds)
    }
}
