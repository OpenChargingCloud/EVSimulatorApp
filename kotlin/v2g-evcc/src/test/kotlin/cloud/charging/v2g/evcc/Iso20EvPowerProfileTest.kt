package cloud.charging.v2g.evcc

import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

import cloud.charging.v2g.iso20.common.ChargingScheduleType
import cloud.charging.v2g.iso20.common.MessageHeaderType
import cloud.charging.v2g.iso20.common.PowerScheduleEntryListType
import cloud.charging.v2g.iso20.common.PowerScheduleEntryType
import cloud.charging.v2g.iso20.common.PowerScheduleType
import cloud.charging.v2g.iso20.common.Processing
import cloud.charging.v2g.iso20.common.RationalNumberType
import cloud.charging.v2g.iso20.common.ResponseCode
import cloud.charging.v2g.iso20.common.ScheduleExchangeRes
import cloud.charging.v2g.iso20.common.ScheduleTupleType
import cloud.charging.v2g.iso20.common.Scheduled_SEResControlModeType

/**
 * The port of the C# `Iso20EvPowerProfileTests`: the anchor in SECC microseconds, the slots followed
 * and capped, zero outside the schedule. The session corpus pins the bytes; these pin the rules, so a
 * divergence shows up as a rule and not only as a differing frame.
 */
class Iso20EvPowerProfileTest {

    private val now: ULong = 1_767_225_600u   // 2026-01-01T00:00:00Z

    private fun kw(kw: Int) = RationalNumberType(3, kw.toShort())

    private fun slot(seconds: UInt, power: RationalNumberType,
                     l2: RationalNumberType? = null, l3: RationalNumberType? = null) =
        PowerScheduleEntryType(seconds, power, l2, l3)

    private fun offer(anchorSeconds: ULong, vararg slots: PowerScheduleEntryType) =
        ScheduleExchangeRes(
            MessageHeaderType(ByteArray(8), now, null), ResponseCode.OK, Processing.Finished, false,
            null,
            Scheduled_SEResControlModeType(listOf(
                ScheduleTupleType(7u,
                    ChargingScheduleType(
                        PowerScheduleType(anchorSeconds * 1000u, null, null, PowerScheduleEntryListType(slots.toList())),
                        null, null),
                    null))))

    @Test
    fun `the anchor is the station's TimeStamp in microseconds`() {
        val profile = Iso20EvPowerProfile.build(offer(now - 60u, slot(3600u, kw(22))), now, dynamic = false)

        assertEquals(now * 1_000_000u, profile.timeAnchor)
        assertEquals(7u, profile.scheduled_EVPPTControlMode!!.selectedScheduleTupleID)
    }

    @Test
    fun `it follows the slots from now, capped at each`() {
        val entries = Iso20EvPowerProfile.build(offer(now - 600u, slot(3600u, kw(22)), slot(3600u, kw(5))),
                                                now, dynamic = false).eVPowerProfileEntries.eVPowerProfileEntry

        assertEquals(listOf(3000u, 3600u), entries.map { it.duration })
        assertEquals(Iso20EvPowerProfile.targetPower, entries[0].power)
        assertEquals(kw(5), entries[1].power)
    }

    @Test
    fun `before the schedule starts it projects zero`() {
        val entries = Iso20EvPowerProfile.build(offer(now + 30u, slot(600u, kw(22))), now, dynamic = false)
            .eVPowerProfileEntries.eVPowerProfileEntry

        assertEquals(listOf(30u, 600u), entries.map { it.duration })
        assertEquals(0.0, Iso20EvPowerProfile.watts(entries[0].power))
    }

    @Test
    fun `a schedule that has ended leaves one zero entry`() {
        val entries = Iso20EvPowerProfile.build(offer(0u, slot(3600u, RationalNumberType(0, 100))), now, dynamic = false)
            .eVPowerProfileEntries.eVPowerProfileEntry

        assertEquals(1, entries.size)
        assertEquals(0.0, Iso20EvPowerProfile.watts(entries[0].power))
    }

    @Test
    fun `a per-phase slot caps the total at three times its weakest phase`() {
        assertEquals(3_000.0, Iso20EvPowerProfile.watts(Iso20EvPowerProfile.capped(slot(3600u, kw(11), kw(1), kw(11)))))
        assertEquals(0.0,     Iso20EvPowerProfile.watts(Iso20EvPowerProfile.capped(slot(3600u, kw(11), kw(11), null))))
    }

    @Test
    fun `dynamic mode keeps the car's own curve, anchored in SECC time`() {
        val profile = Iso20EvPowerProfile.build(offer(now, slot(60u, kw(1))), now, dynamic = true)

        assertEquals(now * 1_000_000u, profile.timeAnchor)
        assertNull(profile.scheduled_EVPPTControlMode)
        assertNotNull(profile.dynamic_EVPPTControlMode)
        assertEquals(Iso20EvPowerProfile.targetPower, profile.eVPowerProfileEntries.eVPowerProfileEntry.single().power)
    }

    /** The offer above with a `DischargingSchedule` beside the charging one. */
    private fun offerWithDischarge(anchorSeconds: ULong, charging: PowerScheduleEntryType,
                                   vararg discharging: PowerScheduleEntryType): ScheduleExchangeRes {
        val base  = offer(anchorSeconds, charging)
        val tuple = base.scheduled_SEResControlMode!!.scheduleTuple[0].copy(
            dischargingSchedule = ChargingScheduleType(
                PowerScheduleType(anchorSeconds * 1000u, null, null, PowerScheduleEntryListType(discharging.toList())),
                null, null))
        return ScheduleExchangeRes(base.header, base.responseCode, base.eVSEProcessing, base.goToPause,
                                   base.dynamic_SEResControlMode, Scheduled_SEResControlModeType(listOf(tuple)))
    }

    /**
     * The port of C#'s `ADischargingCarFollowsTheDischargingSchedule_HeldToEachSlot`: a car giving back
     * projects negative entries, each held to the discharging slot it falls in (`[V2G20-1559]`): 20 kW
     * asked of a schedule that allows 11 kW, then 30 kW, then 5 kW is -11, -20 and -5 kW, and nothing past
     * the schedule's end. The loop's setpoint is the slot active now.
     */
    @Test
    fun aDischargingCarFollowsTheDischargingScheduleHeldToEachSlot() {
        val offer   = offerWithDischarge(now, slot(3600u, kw(22)), slot(600u, kw(-11)), slot(600u, kw(-30)), slot(600u, kw(-5)))
        val profile = Iso20EvPowerProfile.build(offer, now, dynamic = false, dischargeW = 20_000.0)
        val entries = profile.eVPowerProfileEntries.eVPowerProfileEntry

        assertEquals(listOf(-11_000.0, -20_000.0, -5_000.0), entries.map { Iso20EvPowerProfile.watts(it.power) })
        assertEquals(listOf(600u, 600u, 600u), entries.map { it.duration })
        assertEquals(11_000.0, Iso20EvPowerProfile.dischargeGranted(
            offer.scheduled_SEResControlMode!!.scheduleTuple[0].dischargingSchedule!!.powerSchedule, now, 20_000.0))
    }

    /** The port of C#'s `TowardZero_NeverRoundsADischargePastItsBound`: -11 111.7 W goes out as
     *  -11 111 W, nearer zero, where [Iso20EvPowerProfile.fromWatts] would have gone to -11 112 W. */
    @Test
    fun towardZeroNeverRoundsADischargePastItsBound() {
        assertEquals(-11_111.0, Iso20EvPowerProfile.watts(Iso20EvPowerProfile.towardZero(-11_111.7)))
        val large = Iso20EvPowerProfile.watts(Iso20EvPowerProfile.towardZero(-123_456.9))
        assertTrue(large >= -123_456.9 && large < -123_000.0, "was $large")
    }
}
