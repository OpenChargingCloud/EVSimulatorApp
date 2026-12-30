package cloud.charging.v2g.evcc

import kotlin.test.Test
import kotlin.test.assertEquals

/** The unit of -20's time stamps, and what this car makes of a station that stamps seconds. The same
 *  cases as the C# `SeccTimeTests`; the session corpus holds the bytes. */
class SeccTimeTest {

    private val seconds: ULong      = 1_767_225_600u          // 2026-01-01T00:00:00Z
    private val microseconds: ULong = 1_767_225_600_700_123u  // a moment between two seconds

    @Test
    fun `each header is stamped in microseconds and later than the one before`() {
        val context = SessionContext { microseconds }         // a clock that stands still
        val stamps  = listOf(context.toCommonHeader().timeStamp, context.toDcHeader().timeStamp,
                             context.toAcHeader().timeStamp,     context.toCommonHeader().timeStamp)
        assertEquals(List(4) { microseconds + it.toULong() }, stamps)
    }

    @Test
    fun `a clock set back does not pull the stamps back`() {
        var now     = microseconds
        val context = SessionContext { now }
        context.toCommonHeader()
        now -= 5_000_000u
        assertEquals(microseconds + 1u, context.toCommonHeader().timeStamp)
    }

    @Test
    fun `a stamp is read in the unit it makes sense in`() {
        for ((stamp, expected) in listOf(
                microseconds     to microseconds,
                seconds          to seconds * 1_000_000u,
                seconds + 3_600u to (seconds + 3_600u) * 1_000_000u,     // seconds, an hour ahead
                1_800_000_000uL  to 1_800_000_000uL,                     // half an hour since the station started
                0uL              to 0uL,
                ULong.MAX_VALUE  to ULong.MAX_VALUE))
            assertEquals(expected, SeccTime.microseconds(stamp, microseconds), "stamp $stamp")

        assertEquals(100uL, SeccTime.microseconds(100u, 0u), "a car without a clock takes it as the standard has it")
    }
}
