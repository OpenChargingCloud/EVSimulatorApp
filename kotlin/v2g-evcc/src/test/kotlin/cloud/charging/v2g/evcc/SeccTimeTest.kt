package cloud.charging.v2g.evcc

import cloud.charging.v2g.tp.MessageSet
import cloud.charging.v2g.iso20.common.Authorization
import cloud.charging.v2g.iso20.common.AuthorizationReq
import cloud.charging.v2g.iso20.common.AuthorizationSetupReq
import cloud.charging.v2g.iso20.common.AuthorizationSetupRes
import cloud.charging.v2g.iso20.common.CommonMessagesCodec
import cloud.charging.v2g.iso20.common.MessageHeaderType
import cloud.charging.v2g.iso20.common.ResponseCode
import cloud.charging.v2g.iso20.common.SessionSetupReq
import cloud.charging.v2g.iso20.common.SessionSetupRes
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

    /** What the car stamps on its first three messages at a station whose clock says [station]. */
    private fun opening(station: ULong, car: ULong, paused: ResumableSession? = null): List<ULong> {
        val header = MessageHeaderType(ByteArray(8) { 0x22 }, station, null)
        fun res(message: Any) = ScriptedStation.framed(MessageSet.Iso20CommonMessages, CommonMessagesCodec.encodeAny(message))
        val script = ScriptedStation(
            ScriptedStation.sapOk(),
            res(SessionSetupRes(header, ResponseCode.OK_NewSessionEstablished, "DE*ABC*E1")),
            res(AuthorizationSetupRes(header, ResponseCode.OK, listOf(Authorization.EIM), false,
                                      cloud.charging.v2g.iso20.common.EIM_ASResAuthorizationModeType(), null)))
        SapHandshake.runEvccSide(script.stream, ProtocolVariant.Iso15118_20, PowerMode.Dc)
        // The script ends there, so the car stops waiting for the answer to its third message.
        runCatching { Evcc20Dc(script.stream, { car }, pollDelay = { }).apply { resumeFrom(paused) }.run() }
        return script.sessionRequestPayloads().map {
            when (val message = CommonMessagesCodec.decodeAny(it)) {
                is SessionSetupReq       -> message.header.timeStamp
                is AuthorizationSetupReq -> message.header.timeStamp
                is AuthorizationReq      -> message.header.timeStamp
                else                     -> error("unexpected $message")
            }
        }
    }

    @Test
    fun `the car stamps in the station's time after its first message`() {
        val switchedOn = 5_000_000uL                          // a station that counts from its own start
        val ahead      = microseconds + 3_600_000_000uL
        assertEquals(listOf(microseconds, switchedOn + 1u, switchedOn + 2u), opening(switchedOn, microseconds))
        assertEquals(listOf(microseconds, ahead + 1u, ahead + 2u),           opening(ahead, microseconds))
        assertEquals(listOf(0uL, microseconds + 1u, microseconds + 2u),      opening(microseconds, 5_000_000u),
                     "a car whose clock was never set says so with zero")
        assertEquals(switchedOn, opening(switchedOn, microseconds, ResumableSession(
            ByteArray(8) { 0x22 }, null, 2u, switchedOn.toLong() - microseconds.toLong())).first(),
                     "a resumed session knows the station's time already")
    }

    @Test
    fun `the station's time runs on with the car's clock and never back`() {
        var now     = microseconds
        val context = SessionContext { now }
        context.toOpeningHeader()
        context.synchronize(5_000_000u, joined = false)
        now += 2_000_000u
        assertEquals(7_000_000uL, context.toDcHeader().timeStamp)
        now -= 60_000_000u
        assertEquals(7_000_001uL, context.toDcHeader().timeStamp)
    }

    @Test
    fun `a joined session does not go back, a new one may`() {
        for ((joined, next) in listOf(true to 5_000_001uL, false to 4_999_001uL)) {
            val context = SessionContext { microseconds }
            context.seccOffset = 5_000_000L - microseconds.toLong()
            assertEquals(5_000_000uL, context.toOpeningHeader().timeStamp)
            context.synchronize(4_999_000u, joined)           // the station's clock is slower
            assertEquals(next, context.toCommonHeader().timeStamp)
        }
    }

    @Test
    fun `a stamp that is no time leaves the car on its own clock`() {
        val context = SessionContext { microseconds }
        context.toOpeningHeader()
        context.synchronize(ULong.MAX_VALUE, joined = false)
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
