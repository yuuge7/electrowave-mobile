package com.example.electrowave_mobile

/**
 * Decides, frame by frame, what "Skip silence" leaves of a track: none of the
 * silence before the first sound, and at most half a second of any later one.
 *
 * The bundled libmpv is built without a silence filter, so this runs while a
 * copy is rendered for playback instead.
 */
class SilenceCutter(rate: Int) {
    private companion object {
        /** -50 dB: well below any music, above tape and vinyl noise floors. */
        const val THRESHOLD = 0.0031622776601683794
    }

    private val longest = rate / 2
    private var quiet = 0

    /** Whether there was any sound so far. */
    var heard = false
        private set

    /** Whether to keep a frame whose loudest channel is at [amplitude]. */
    fun keep(amplitude: Double): Boolean {
        if (amplitude > THRESHOLD) {
            heard = true
            quiet = 0
            return true
        }
        if (!heard || quiet >= longest) return false
        quiet++
        return true
    }
}
